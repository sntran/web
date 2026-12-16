defmodule Web.Internal.SecretTest do
  # The secrets in the reports of the processes and in the text of the
  # errors: see `Web.Internal.Secret`.
  use ExUnit.Case, async: true

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Internal.Secret

  @hidden "[REDACTED]"

  describe "term/1" do
    test "replaces the password of a URL, and keeps the user name" do
      url = Web.URL.new("wss://user:secret@example.com:8443/path?q#f")
      hidden = Secret.term(url)
      assert hidden.password == @hidden
      assert hidden.username == "user"
      assert Web.URL.href(hidden) == "wss://user:#{@hidden}@example.com:8443/path?q#f"
    end

    test "keeps a URL with no password" do
      for text <- ["ws://example.com/", "ws://user@example.com/"] do
        url = Web.URL.new(text)
        assert Secret.term(url) == url
      end
    end

    test "replaces the password in the URL of a handle" do
      socket = %Web.WebSocket{
        address: self(),
        url: "ws://user:secret@example.com/",
        protocols: [],
        cells: nil
      }

      assert Secret.term(socket).url == "ws://user:#{@hidden}@example.com/"

      stream = %Web.WebSocketStream{
        address: self(),
        url: "ws://user:secret@example.com/",
        opened: nil,
        closed: nil,
        cells: nil
      }

      assert Secret.term(stream).url == "ws://user:#{@hidden}@example.com/"

      source = %Web.EventSource{
        address: self(),
        url: "http://user:secret@example.com/",
        with_credentials: false,
        ready: nil
      }

      assert Secret.term(source).url == "http://user:#{@hidden}@example.com/"
    end

    test "replaces the values of the header fields with credentials, in each case" do
      fields = [
        {"Authorization", "Basic c2VjcmV0"},
        {"cookie", ["a=secret", "b=secret"]},
        {"Proxy-Authorization", "Basic c2VjcmV0"},
        {"SET-COOKIE", "id=secret"},
        {"accept", "text/plain"}
      ]

      assert Secret.term(fields) == [
               {"Authorization", @hidden},
               {"cookie", [@hidden, @hidden]},
               {"Proxy-Authorization", @hidden},
               {"SET-COOKIE", @hidden},
               {"accept", "text/plain"}
             ]

      headers = Web.Headers.new([{"authorization", "secret"}, {"accept", "*/*"}])
      refute inspect(Secret.term(headers), structs: false) =~ "secret"
      assert Secret.term(headers).data["accept"] == ["*/*"]
    end

    test "examines the terms in maps, tuples, structs, and improper lists" do
      url = Web.URL.new("ws://user:secret@example.com/")

      term = %{
        key: {1, [url | url], %{url => {"cookie", "secret"}}},
        other: {"name that is longer than nineteen bytes", url},
        pid: self()
      }

      hidden = Secret.term(term)
      refute inspect(hidden, structs: false) =~ "secret"
      assert hidden.pid == self()
      assert {"name that is longer than nineteen bytes", %Web.URL{}} = hidden.other
    end

    test "examines a pair of a name with credentials and a different value" do
      url = Web.URL.new("ws://user:secret@example.com/")
      assert {"cookie", %Web.URL{password: @hidden}} = Secret.term({"cookie", url})
    end

    test "replaces the set-cookie field of the dynamic table of HPACK" do
      # A literal with incremental indexing and a new name (RFC 7541,
      # section 6.2.1): the decoder keeps the field in its table.
      value = "id=secret"
      block = <<0x40, 10, "set-cookie", byte_size(value), value::binary>>
      assert {:ok, [{"set-cookie", ^value}], decoder} = HPACK.decode(block, HPACK.decoder())
      assert HPACK.entries(decoder) == [{"set-cookie", value}]

      hidden = Secret.term(decoder)
      refute inspect(hidden, structs: false) =~ "secret"
      assert HPACK.entries(hidden) == [{"set-cookie", @hidden}]
    end
  end

  describe "the Inspect output of a handle" do
    test "has the fixed text in the place of the password, and a URL that is not text stays" do
      socket = %Web.WebSocket{address: self(), url: "ws://u:secret@h/", protocols: [], cells: nil}
      assert inspect(socket) =~ ~s(url: "ws://u:#{@hidden}@h/")
      refute inspect(socket) =~ "secret"

      for handle <- [
            %{socket | url: nil},
            %Web.WebSocketStream{address: nil, url: nil, opened: nil, closed: nil, cells: nil},
            %Web.EventSource{address: nil, url: nil, with_credentials: false, ready: nil}
          ] do
        assert Secret.term(handle) == handle
        assert inspect(handle) =~ "url: nil"
      end
    end
  end

  describe "field_value/2 and shown/1" do
    test "field_value/2 gives the fixed text for each field with credentials" do
      for name <- ["authorization", "cookie", "proxy-authorization", "set-cookie"],
          value <- ["secret\n", %{token: "secret"}] do
        assert Secret.field_value(name, value) == inspect(@hidden)
      end

      assert Secret.field_value("x-test", "a\nb") == ~s("a\\nb")
      assert Secret.field_value("x-test", %{token: "secret"}) == "a map"
    end

    test "shown/1 gives the type of a term that can have a secret" do
      for {term, text} <- [
            {URI.parse("https://u:secret@h/"), "a struct URI"},
            {"https://u:secret@h/", "a bitstring"},
            {<<1::1>>, "a bitstring"},
            {~c"https://u:secret@h/", "a list"},
            {%{"authorization" => "secret"}, "a map"},
            {{"cookie", "secret"}, "a tuple"},
            {123, "123"},
            {:url, ":url"},
            {self(), inspect(self())}
          ] do
        assert Secret.shown(term) == text
      end
    end
  end

  describe "format_status/1" do
    test "examines each value of the status" do
      url = Web.URL.new("ws://user:secret@example.com/")
      status = %{state: %{url: url}, message: {:go, url}, reason: {:failed, url}, log: []}
      hidden = Secret.format_status(status)
      refute inspect(hidden) =~ "secret"
      assert Map.keys(hidden) == Map.keys(status)
    end
  end

  describe "href/1 and text/1" do
    test "replace the password of a URL text" do
      assert Secret.href("ws://user:secret@example.com/") == "ws://user:#{@hidden}@example.com/"
      assert Secret.href("ws://example.com/") == "ws://example.com/"
    end

    test "replace the password of a text that is not a valid URL" do
      for {text, shown} <- [
            {"wss://user:secret@host:99999/", "wss://user:#{@hidden}@host:99999/"},
            {"  http:\\\\u:secret@h:x/a@b", "  http:\\\\u:#{@hidden}@h:x/a@b"},
            {"ws://a@b:secret@host:-1?x@y", "ws://a@b:#{@hidden}@host:-1?x@y"},
            {"ws://u:p:secret@[::1/#", "ws://u:#{@hidden}@[::1/#"},
            {"ws:u:secret@host:99999", "ws:u:#{@hidden}@host:99999"}
          ] do
        assert Web.URL.parse(text) == nil
        assert Secret.href(text) == shown
        assert Secret.text(text) == shown
      end
    end

    test "keep a text with no password" do
      for text <- ["ws://user@host:99999/", "ws://host:99999/a:b@c", "", "1ws://x", "::"] do
        assert Secret.text(text) == text
      end
    end
  end
end
