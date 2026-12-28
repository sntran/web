defmodule Web.FetchSchemeTest do
  # The steps "scheme fetch" of the Fetch Standard for the schemes that need
  # no network: `data:`, and each scheme that the library does not fetch.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1, fetch: 1, fetch: 2]

  alias Web.Dispatcher.Scheme
  alias Web.Headers
  alias Web.Response

  defp body(response), do: to_string(await(Response.bytes(response)))

  defp network_error(promise) do
    assert %Web.TypeError{message: "fetch failed" <> detail} = catch_exit(await(promise))
    detail
  end

  describe "data:" do
    # Some vectors of `fetch/data-urls/resources/data-urls.json` of WPT. The
    # WPT files `fetch/data-urls/processing.any.js` and `base64.any.js` run
    # all of them.
    @vectors [
      {"data:,X", "text/plain;charset=US-ASCII", "X"},
      {"data:,X#X", "text/plain;charset=US-ASCII", "X"},
      {"data:,%FF", "text/plain;charset=US-ASCII", <<255>>},
      {"data:text/plain,X", "text/plain", "X"},
      {"data:text/plain ,X", "text/plain", "X"},
      {"data:text/plain%20,X", "text/plain%20", "X"},
      {"data:text/plain\f,X", "text/plain%0c", "X"},
      {"data:IMAGE/gif,%C2%B1", "image/gif", <<0xC2, 0xB1>>},
      {"data:;x=x;charset=x,X", "text/plain;x=x;charset=x", "X"},
      {"data:;base64,WA", "text/plain;charset=US-ASCII", "X"},
      {"data:x/x;base64;base64,WA", "x/x", "X"},
      {"data:x/x;base64;charset=x,WA", "x/x;charset=x", "WA"},
      {"data:x/x;base64 ,WA", "x/x", "X"},
      {"data:x/x;  BASE64,WA", "x/x", "X"},
      {"data:x/x;base64=x,WA", "x/x;base64=x", "WA"},
      {"data:x;base64=x,WA", "text/plain;charset=US-ASCII", "WA"},
      {"data:;base64,W%20A", "text/plain;charset=US-ASCII", "X"},
      {"data:;base64,W%0CA", "text/plain;charset=US-ASCII", "X"},
      {"data:text/html;charset=x;charset=y,X", "text/html;charset=x", "X"},
      {"data:x;base64,WA", "text/plain;charset=US-ASCII", "X"},
      {"data:x/x;base64,YQ==", "x/x", "a"},
      {"data:x/x;base64,YR==", "x/x", "a"},
      {"data:x/x;base64,Y Q = =", "x/x", "a"}
    ]

    test "gives the MIME type and the body of the steps data: URL processor" do
      for {input, mime_type, bytes} <- @vectors do
        response = await(fetch(input))

        assert {input, Headers.get(response.headers, "content-type"), body(response)} ==
                 {input, mime_type, bytes}

        assert {response.status, response.status_text, response.type} == {200, "OK", "basic"}
        # The serialized URL, with no fragment.
        assert response.url ==
                 input |> Web.URL.new() |> Web.URL.href() |> String.split("#") |> hd()
      end
    end

    test "a URL with no comma, or a body that is not base64, gives a network error" do
      for input <- [
            "data:",
            "data:text/html",
            "data:;base64,W",
            "data:;base64,W===",
            "data:;base64,WA=A",
            "data:;base64,WA-_",
            "data:;BASE64,=WA"
          ] do
        assert network_error(fetch(input)) == ": the data: URL is not valid"
      end
    end

    property "a body in base64 or in percent-encoding gives its bytes" do
      check all(
              bytes <- binary(max_length: 40),
              type <- member_of(["", "text/plain", "application/octet-stream;x=y"]),
              spaces <- string([?\s], max_length: 2)
            ) do
        expected_type = if type == "", do: "text/plain;charset=US-ASCII", else: type

        response = await(fetch("data:#{type};#{spaces}base64,#{Base.encode64(bytes)}"))
        assert body(response) == bytes
        assert Headers.get(response.headers, "content-type") == expected_type

        encoded = for <<byte <- bytes>>, into: "", do: "%" <> Base.encode16(<<byte>>)
        response = await(fetch("data:#{type}," <> encoded))
        assert body(response) == bytes
      end
    end

    test "the method, the body, and the headers of the request have no effect" do
      response = await(fetch("data:,X", method: "POST", body: "ignored", headers: %{"a" => "b"}))
      assert body(response) == "X"
    end

    # "If [...] request's method is `HEAD` [...], set internalResponse's body
    # to null". The body does not match integrity metadata then: "If
    # response's body is null, then run processBodyError".
    test "the method HEAD gives a response with no body" do
      response = await(fetch("data:text/plain,X", method: "HEAD"))

      assert {response.status, response.status_text, response.body} == {200, "OK", nil}
      assert Headers.get(response.headers, "content-type") == "text/plain"
      assert body(response) == ""

      integrity = "sha256-" <> Base.encode64(:crypto.hash(:sha256, "X"))
      assert body(await(fetch("data:,X", integrity: integrity))) == "X"

      assert network_error(fetch("data:,X", method: "HEAD", integrity: integrity)) ==
               ": the response body does not match the integrity metadata"
    end

    test "an aborted signal rejects with its reason" do
      signal = Web.AbortSignal.abort(:stop)

      assert catch_exit(await(fetch("data:,X", signal: signal))) == :stop
      assert catch_exit(await(fetch("file:///etc/hosts", signal: signal))) == :stop
    end
  end

  test "file: and each other scheme that the library does not fetch give a network error" do
    for {input, scheme} <- [
          {"about:blank", "about:"},
          {"about:blank#top", "about:"},
          {"about:config", "about:"},
          {"file:///etc/hosts", "file:"},
          {"ftp://example.com/file", "ftp:"},
          {"ws://example.com/", "ws:"},
          {"foo://example.com/", "foo:"},
          {"mailto:a@example.com", "mailto:"}
        ] do
      assert network_error(fetch(input)) ==
               ": the library cannot fetch a URL with the scheme #{inspect(scheme)}"

      # The cause of the `TypeError` is the failure of the dispatcher.
      assert %Web.TypeError{cause: {:scheme_not_supported, ^scheme}} =
               catch_exit(await(fetch(input)))
    end
  end

  # The Fetch Standard has no tcp: scheme and no rclone remote. A URL of a
  # user with such a scheme must not open a connection to a host and port
  # that the user selects. For a connection of TCP, use `Web.connect/2`.
  test "a tcp: URL and a remote of rclone give a network error and open no socket" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    for {input, scheme} <- [
          {"tcp://127.0.0.1:1", "tcp:"},
          {"tcp://127.0.0.1:#{port}/", "tcp:"},
          {"remote:path", "remote:"},
          {"remote:127.0.0.1:#{port}/path", "remote:"}
        ] do
      promise = fetch(input, method: "POST", body: "data")

      assert %Web.TypeError{message: "fetch failed" <> _detail, cause: cause} =
               catch_exit(await(promise))

      assert {input, cause} == {input, {:scheme_not_supported, scheme}}
    end

    # A connection that a fetch opened is in the queue of the listener:
    # an accept with no wait gets it.
    assert :gen_tcp.accept(listener, 0) == {:error, :timeout}
    :gen_tcp.close(listener)
  end

  test "the dispatcher of the steps scheme fetch gives a result for a request" do
    request = Web.Request.new("data:,X")
    assert {:ok, %Response{status: 200}} = Scheme.fetch(request)

    request = Web.Request.new("file:///etc/hosts")
    assert {:error, {:scheme_not_supported, "file:"}} = Scheme.fetch(request)
  end
end
