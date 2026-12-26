defmodule Web.FetchRequestFieldsTest do
  # The header fields of the caller of `Web.fetch/2` that change the
  # framing or the connection of a request: `Content-Length`,
  # `Transfer-Encoding`, `Connection`, `Keep-Alive`, `Upgrade`, `Expect`,
  # and `Host`. The rules are the rules of undici: see
  # `Web.Dispatcher.HTTP.Fields`, and `tla/RequestFraming.tla`.
  #
  # The HTTP/2 tests change the settings of the application, thus the tests
  # do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Test.HTTP2ScriptServer
  alias Web.Test.Pools
  alias Web.Test.RequestServer

  # A pool of one connection for the origin of the server: the second
  # request of a test waits for the connection of the first request. When
  # that connection went back to the pool, the second request uses it. The
  # pool has no idle time: a slow test does not see a new connection.
  defp one_connection(port) do
    {:ok, _pool} = Pools.start_link({:http, "127.0.0.1", port}, 1, :infinity)
    "http://127.0.0.1:#{port}"
  end

  defp text(promise), do: promise |> await() |> Response.text() |> await()

  defp rejection(promise) do
    assert %TypeError{message: "fetch failed" <> _detail} = error = catch_exit(await(promise))
    error.cause
  end

  defp values(fields, name), do: for({^name, value} <- fields, do: value)

  # A body from a stream with these pieces.
  defp stream(pieces), do: ReadableStream.from(Stream.map(pieces, & &1))

  describe "Content-Length on HTTP/1.1" do
    test "with the length of a body of known length goes one time" do
      base = one_connection(RequestServer.start())

      headers = [{"content-length", "5"}, {"Content-Length", "05"}]
      assert text(fetch(base <> "/a", method: "POST", headers: headers, body: "hello")) == "/a"

      assert_receive {:request, 1, request}
      assert {values(request.fields, "content-length"), request.body} == {["5"], "hello"}
    end

    test "that is not the length of a body of known length makes no connection" do
      base = one_connection(RequestServer.start())

      for {value, body} <- [{"0", "hello"}, {"4", "hello"}, {"6", "hello"}, {"1", ""}] do
        promise =
          fetch(base <> "/", method: "POST", headers: [{"content-length", value}], body: body)

        assert rejection(promise) == :content_length_mismatch
      end

      refute_received {:accepted, _number}
    end

    test "with no body can be only 0" do
      base = one_connection(RequestServer.start())

      assert text(fetch(base <> "/zero", headers: [{"content-length", "0"}])) == "/zero"
      assert_receive {:request, 1, request}
      assert values(request.fields, "content-length") == ["0"]

      for method <- ["GET", "POST", "DELETE"] do
        promise = fetch(base <> "/", method: method, headers: [{"content-length", "5"}])
        assert rejection(promise) == :content_length_mismatch
      end

      refute_received {:request, _number, _request}
    end

    test "that is not a decimal number, or two values that are not the same, make no connection" do
      base = one_connection(RequestServer.start())

      for values <- [["abc"], ["-1"], ["1,1"], ["5", "6"]] do
        headers = for value <- values, do: {"content-length", value}
        promise = fetch(base <> "/", method: "POST", headers: headers, body: "hello")
        assert rejection(promise) == {:invalid_request_header, "content-length"}
      end

      refute_received {:accepted, _number}
    end

    test "frames a body from a stream with no chunked coding" do
      base = one_connection(RequestServer.start())

      promise =
        fetch(base <> "/stream",
          method: "POST",
          headers: [{"content-length", "6"}],
          body: stream(["abc", "", "def"]),
          duplex: "half"
        )

      assert text(promise) == "/stream"
      assert_receive {:request, 1, request}

      assert {values(request.fields, "content-length"),
              values(request.fields, "transfer-encoding"), request.body} ==
               {["6"], [], "abcdef"}
    end

    test "fails a body from a stream with more or fewer bytes, and closes its connection" do
      base = one_connection(RequestServer.start())

      cases = [
        {"more bytes", "3", ["ab", "cdef"]},
        {"fewer bytes", "6", ["ab", "cd"]},
        {"no bytes", "1", []}
      ]

      for {{name, value, pieces}, number} <- Enum.with_index(cases, 1) do
        promise =
          fetch(base <> "/",
            method: "POST",
            headers: [{"content-length", value}],
            body: stream(pieces),
            duplex: "half"
          )

        assert {name, rejection(promise)} == {name, :content_length_mismatch}

        # The server did not get a complete request, and the connection
        # closed: it did not go back to the pool.
        assert_receive {:accepted, ^number}
        assert_receive {:closed, ^number}
        refute_received {:request, _number, _request}
      end

      # The next request uses a new connection.
      assert text(fetch(base <> "/next")) == "/next"
      assert_receive {:request, 4, %{target: "/next"}}
    end
  end

  describe "the fields that fetch refuses" do
    test "Transfer-Encoding, Keep-Alive, Upgrade, and Expect make no connection" do
      base = one_connection(RequestServer.start())

      for {name, value} <- [
            {"Transfer-Encoding", "chunked"},
            {"transfer-encoding", "gzip"},
            {"Keep-Alive", "timeout=5"},
            {"Upgrade", "websocket"},
            {"Expect", "100-continue"}
          ],
          body <- [nil, "hello"] do
        promise = fetch(base <> "/", method: "POST", headers: [{name, value}], body: body)
        assert rejection(promise) == {:invalid_request_header, String.downcase(name)}
      end

      refute_received {:accepted, _number}
    end

    test "Connection can be only close or keep-alive" do
      base = one_connection(RequestServer.start())

      for value <- ["upgrade", "close, upgrade", "te", "keep-alive, x"] do
        promise = fetch(base <> "/", headers: [{"connection", value}])
        assert rejection(promise) == {:invalid_request_header, "connection"}
      end

      refute_received {:accepted, _number}
    end
  end

  describe "Connection on HTTP/1.1" do
    test "with close, the connection does not go back to the pool" do
      base = one_connection(RequestServer.start())

      assert text(fetch(base <> "/a", headers: [{"Connection", "Close"}])) == "/a"
      assert_receive {:request, 1, request}
      assert values(request.fields, "connection") == ["Close"]
      assert_receive {:closed, 1}

      assert text(fetch(base <> "/b")) == "/b"
      assert_receive {:request, 2, %{target: "/b"}}
    end

    test "with keep-alive, the connection goes back to the pool" do
      base = one_connection(RequestServer.start())

      assert text(fetch(base <> "/a", headers: [{"connection", "keep-alive"}])) == "/a"
      assert text(fetch(base <> "/b")) == "/b"

      assert_receive {:request, 1, %{target: "/a"}}
      assert_receive {:request, 1, %{target: "/b"}}
      refute_received {:accepted, 2}
    end
  end

  describe "Host" do
    test "of the caller goes to the server of the same origin" do
      base = one_connection(RequestServer.start())

      assert text(fetch(base <> "/a", headers: [{"host", "service.internal"}])) == "/a"
      assert_receive {:request, 1, request}
      assert values(request.fields, "host") == ["service.internal"]
    end

    # Audit L-4: the server got `host: a.example` and `host: b.example`.
    test "two fields, or a value that is not a host, reject with no connection" do
      base = one_connection(RequestServer.start())

      two =
        Headers.new()
        |> Headers.append("host", "a.example")
        |> Headers.append("host", "b.example")

      for headers <- [[{"host", "a.example"}, {"host", "b.example"}], two, [{"host", "a.com/x"}]] do
        assert rejection(fetch(base <> "/a", headers: headers)) ==
                 {:invalid_request_header, "host"}
      end

      refute_received {:accepted, _count}
      assert text(fetch(base <> "/b", headers: [{"host", "[::1]:8080"}])) == "/b"
      assert_receive {:request, 1, request}
      assert values(request.fields, "host") == ["[::1]:8080"]
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP/2
  # ---------------------------------------------------------------------------

  describe "on HTTP/2" do
    setup do
      use_protocols([:http2])
      {server, port} = HTTP2ScriptServer.start()
      %{server: server, url: "http://localhost:#{port}/"}
    end

    # The header fields of the HEADERS frame of the first request.
    defp request_fields do
      assert_receive {:frame, {:headers, 1, block, _end_stream?, true, _priority, _padding}},
                     5_000

      {:ok, fields, _table} = HPACK.decode(block, HPACK.decoder())
      fields
    end

    # The bytes of the DATA frames of the stream, to the END_STREAM flag or
    # to a RST_STREAM frame.
    defp request_data(data \\ "") do
      receive do
        {:frame, {:data, 1, bytes, true, _padding}} -> {:end_stream, data <> bytes}
        {:frame, {:data, 1, bytes, false, _padding}} -> request_data(data <> bytes)
        {:frame, {:rst_stream, 1, code}} -> {{:rst_stream, code}, data}
      after
        5_000 -> flunk("no end of the stream")
      end
    end

    test "Content-Length of a body from a stream is the sum of the DATA", context do
      promise =
        fetch(context.url,
          method: "POST",
          headers: [{"content-length", "6"}],
          body: stream(["abc", "def"]),
          duplex: "half"
        )

      assert values(request_fields(), "content-length") == ["6"]
      assert request_data() == {:end_stream, "abcdef"}

      HTTP2ScriptServer.head(context.server, 1, [{":status", "200"}], true)
      assert %Response{status: 200} = await(promise)
    end

    for {name, pieces} <- [{"more", ["ab", "cdef"]}, {"fewer", ["ab"]}] do
      test "a body from a stream with #{name} bytes resets its stream", context do
        promise =
          fetch(context.url,
            method: "POST",
            headers: [{"content-length", "3"}],
            body: stream(unquote(pieces)),
            duplex: "half"
          )

        assert values(request_fields(), "content-length") == ["3"]
        assert {{:rst_stream, :cancel}, "ab"} = request_data()
        assert rejection(promise) == :content_length_mismatch
      end
    end

    test "the connection-specific fields do not go, and TE goes only with trailers", context do
      headers = [
        {"connection", "close"},
        {"proxy-connection", "keep-alive"},
        {"te", "trailers"},
        {"x-a", "1"}
      ]

      promise = fetch(context.url, headers: headers)
      fields = request_fields()
      names = for {name, _value} <- fields, do: name

      refute "connection" in names
      refute "proxy-connection" in names
      assert values(fields, "te") == ["trailers"]
      assert values(fields, "x-a") == ["1"]

      HTTP2ScriptServer.head(context.server, 1, [{":status", "204"}], true)
      assert %Response{status: 204} = await(promise)
    end

    test "fetch refuses the same fields as on HTTP/1.1", context do
      for {name, value} <- [
            {"transfer-encoding", "chunked"},
            {"keep-alive", "timeout=5"},
            {"upgrade", "h2c"},
            {"expect", "100-continue"},
            {"connection", "upgrade"},
            {"host", "a.com/x"}
          ] do
        assert rejection(fetch(context.url, headers: [{name, value}])) ==
                 {:invalid_request_header, name}
      end

      promise = fetch(context.url, headers: [{"te", "gzip"}])
      refute "te" in for({name, _value} <- request_fields(), do: name)
      HTTP2ScriptServer.head(context.server, 1, [{":status", "204"}], true)
      assert %Response{status: 204} = await(promise)
    end
  end

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  # Sets the HTTP versions, and starts the pools again. The functions for
  # the end of a test run in the opposite sequence: the pools start again
  # after the setting is restored.
  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end
end
