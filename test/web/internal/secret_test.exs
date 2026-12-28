defmodule Web.Internal.SecretTest do
  # The secrets in the reports of the processes and in the text of the
  # errors: see `Web.Internal.Secret`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Internal.Secret

  @hidden "[REDACTED]"
  @marker "S3CR3T"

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
        {"X-API-Key", "secret"},
        {"api-key", ["secret"]},
        {"x-auth-token", "secret"},
        {"accept", "text/plain"}
      ]

      assert Secret.term(fields) == [
               {"Authorization", @hidden},
               {"cookie", [@hidden, @hidden]},
               {"Proxy-Authorization", @hidden},
               {"SET-COOKIE", @hidden},
               {"X-API-Key", @hidden},
               {"api-key", [@hidden]},
               {"x-auth-token", @hidden},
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

    test "replaces the password in each value of a header field with a URL, in each case" do
      fields = [
        {"Location", "https://user:secret@example.com/"},
        {"content-location", ["//user:secret@example.com/", "/path"]},
        {"REFERER", ["https://example.com/" | "https://u:secret@h/"]},
        {"location", {"https://u:secret@h/"}},
        {"location", "https://example.com/"}
      ]

      assert Secret.term(fields) == [
               {"Location", "https://user:#{@hidden}@example.com/"},
               {"content-location", ["//user:#{@hidden}@example.com/", "/path"]},
               {"REFERER", ["https://example.com/" | "https://u:#{@hidden}@h/"]},
               {"location", {"https://u:secret@h/"}},
               {"location", "https://example.com/"}
             ]

      headers = Web.Headers.new([{"location", "https://u:secret@h/"}, {"accept", "*/*"}])
      assert Secret.term(headers).data["location"] == ["https://u:#{@hidden}@h/"]
      assert Secret.term(headers).data["accept"] == ["*/*"]
    end

    test "keeps a request with no options and a response with no URL" do
      for struct <- [%Web.Request{options: nil}, %Web.Response{url: nil}] do
        assert Secret.term(struct) == struct
        assert inspect(struct) =~ "nil"
      end

      assert Secret.request(%Web.Request{options: nil}) == %Web.Request{options: nil}
      assert Secret.response(%Web.Response{url: nil}) == %Web.Response{url: nil}
    end

    test "replaces the password in a request and in a response, and in their headers" do
      request =
        Web.Request.new("https://example.com/",
          referrer: "https://u:secret@example.com/",
          headers: [{"referer", "https://u:secret@example.com/"}]
        )

      hidden = Secret.term(request)
      assert hidden.referrer == "https://u:#{@hidden}@example.com/"
      assert hidden.options[:referrer] == "https://u:#{@hidden}@example.com/"
      assert hidden.headers.data["referer"] == ["https://u:#{@hidden}@example.com/"]
      refute inspect(hidden, structs: false) =~ "secret"

      response = %{Web.Response.redirect("https://u:secret@h/") | url: "https://u:secret@h/a"}
      hidden = Secret.term(response)
      assert hidden.url == "https://u:#{@hidden}@h/a"
      assert hidden.headers.data["location"] == ["https://u:#{@hidden}@h/"]
      refute inspect(hidden, structs: false) =~ "secret"
    end

    # Audit L-26: the inspect output of a request showed its body.
    test "replaces the body of a request and of a response, and keeps a body that is nil" do
      for body <- [
            "password=#{@marker}",
            Web.Blob.new(["password=#{@marker}"]),
            Web.FormData.append(Web.FormData.new(), "password", @marker),
            Web.Uint8Array.from("password=#{@marker}"),
            Web.ReadableStream.from(["password=#{@marker}"])
          ] do
        request =
          Web.Request.new("https://example.com/", method: "POST", body: body, duplex: "half")

        response = Web.Response.new(body)

        for struct <- [request, response] do
          refute inspect(struct, limit: :infinity, printable_limit: :infinity) =~ @marker
          refute inspect(Secret.term(struct), structs: false, limit: :infinity) =~ @marker
        end

        assert Secret.request(request).body_source in [nil, @hidden]
      end

      request = Web.Request.new("https://example.com/")
      assert Secret.request(request) == request
      assert Secret.response(%Web.Response{url: ""}) == %Web.Response{url: ""}
      assert Web.await(Web.Response.text(Web.Response.new(@marker))) == @marker
    end

    property "an inspect of a request and a response has no byte of the body" do
      check all(
              body <- string(:alphanumeric, min_length: 1),
              kind <- member_of([:binary, :blob, :view, :chunk])
            ) do
        marker = "<" <> body <> ">"

        value =
          case kind do
            :binary -> marker
            :blob -> Web.Blob.new([marker])
            :view -> Web.Uint8Array.from(marker)
            :chunk -> Web.ReadableStream.from([marker])
          end

        for struct <- [
              Web.Request.new("https://example.com/", method: "PUT", body: value, duplex: "half"),
              Web.Response.new(value)
            ] do
          refute inspect(struct, limit: :infinity, printable_limit: :infinity) =~ marker
        end
      end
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
      for name <- [
            "api-key",
            "authorization",
            "cookie",
            "proxy-authorization",
            "set-cookie",
            "x-api-key",
            "x-auth-token"
          ],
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

    test "href/1 keeps the text of a valid URL with no password" do
      for text <- ["HTTPS://Example.COM", "https://user@example.com/a/../b", " ws://h "] do
        assert Secret.href(text) == text
      end
    end

    test "replace the password after a tab or a newline in the scheme or in the slashes" do
      for {text, shown} <- [
            {"ht\ttp://u:secret@h:x/", "ht\ttp://u:#{@hidden}@h:x/"},
            {"ws:/\n/u:secret@h:x", "ws:/\n/u:#{@hidden}@h:x"},
            {"/\t/u:secret@h/", "/\t/u:#{@hidden}@h/"},
            {"\r//u:secret@h/", "\r//u:#{@hidden}@h/"}
          ] do
        assert Secret.href(text) == shown
        assert Secret.text(text) == shown
      end
    end

    test "the authority of a scheme that is not special goes past a backslash" do
      for {text, shown} <- [
            {"foo://a\\b:secret@h:x/", "foo://a\\b:#{@hidden}@h:x/"},
            {"//a\\b:secret@h/", "//a\\b:#{@hidden}@h/"},
            {"HTTP://u:secret@h:x\\a:b@c", "HTTP://u:#{@hidden}@h:x\\a:b@c"}
          ] do
        assert Secret.text(text) == shown
      end
    end

    # A URL with the password `@marker`, and with tabs and newlines that
    # the URL parser removes. The port of the second text is not valid: the
    # URL parser refuses it, unless the authority goes past it. `text/1`
    # must hide the same password.
    property "show no password that the URL parser finds, also in a text that it refuses" do
      check all(
              {valid, invalid} <- url_texts(),
              breaks <- list_of({integer(0..80), member_of(["\t", "\n", "\r"])}, max_length: 3),
              base <- member_of([nil, "http://b/", "foo://b/"]),
              max_runs: 500
            ) do
        valid = break(valid, breaks)
        invalid = break(invalid, breaks)

        case Web.URL.parse(valid, base) do
          %Web.URL{password: password} when password != "" ->
            assert password =~ @marker

            for shown <- [Secret.href(valid), Secret.text(invalid), Secret.href(invalid)] do
              refute unbroken(shown) =~ @marker
            end

          _no_password ->
            :ok
        end
      end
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

  # The text of a URL with a valid port, and the same text with a port
  # that is not valid.
  defp url_texts do
    gen all(
          scheme <- member_of(["http:", "HTTPS:", "ws:", "wss:", "ftp:", "foo:", "web+x:", ""]),
          slashes <- member_of(["", "/", "//", "\\\\", "/\\", "///"]),
          user <- one_of([string(?a..?z, max_length: 3), member_of(["a\\b", "\\"])]),
          extra <- string([?a..?z, ?@, ?:, ?%], max_length: 3),
          host <- member_of(["example.com", "h", "[::1]", "1.2.3.4"]),
          port <- member_of(["", ":80", ":8080"]),
          tail <- member_of(["", "/", "/a@b", "\\x@y", "?q@r", "#f@g", "/c:d@e"])
        ) do
      start = scheme <> slashes <> user <> ":" <> @marker <> extra <> "@" <> host
      {start <> port <> tail, start <> ":99999" <> tail}
    end
  end

  defp break(text, breaks) do
    Enum.reduce(breaks, text, fn {index, char}, text ->
      index = min(index, byte_size(text))
      <<head::binary-size(^index), rest::binary>> = text
      head <> char <> rest
    end)
  end

  defp unbroken(text), do: String.replace(text, ["\t", "\n", "\r"], "")
end
