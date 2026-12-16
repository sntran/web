defmodule Web.FetchNghttp2Test do
  # The interoperation of the HTTP/2 connection of `Web.fetch/2` with
  # nghttp2: the server is the module `http2` of Node.js, see
  # `test/support/nghttp2/server.js`. The tests have the tag `:nghttp2`:
  # the test helper excludes them on a machine that has no Node.js 14 or
  # later.
  #
  # The tests change the settings and start the connection pools again,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  @moduletag :nghttp2

  @server Path.expand("../support/nghttp2/server.js", __DIR__)
  @ssl_directory Path.expand("../support/ssl", __DIR__)

  alias Web.Test.HTTP2ScriptServer, as: ScriptServer

  @mebibyte 1_048_576

  # The window that the client gives the server for each stream.
  @window 4 * @mebibyte

  # The body of the route `/bytes` of the server: the byte at the position
  # `i` is `rem(i, 251)`.
  @cycle for byte <- 0..250, into: <<>>, do: <<byte>>

  setup_all do
    node = System.find_executable("node") || raise "The program `node` is not on this machine."

    # The standard error of the server is the standard error of the tests:
    # a message of Node.js shows in the output of the run.
    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        {:line, 1_024},
        args: [@server]
      ])

    # The server writes one line when its two ports are open.
    receive do
      {^port, {:data, {:eol, "ports " <> ports}}} ->
        [plain, secure] = ports |> String.split() |> Enum.map(&String.to_integer/1)
        on_exit(fn -> stop_server(port, plain) end)
        %{plain: "http://127.0.0.1:#{plain}", secure: "https://localhost:#{secure}"}

      {^port, {:exit_status, status}} ->
        raise "The server of Node.js stopped with the status #{status}."
    after
      30_000 -> raise "The server of Node.js did not write its ports."
    end
  end

  # Closes the standard input of the server: the server then stops, and the
  # operating system closes its connections. The function waits for that
  # close, thus no server stays after the tests. The port can be closed
  # already: it closes when the process of `setup_all` stops.
  defp stop_server(port, plain) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    case :gen_tcp.connect({127, 0, 0, 1}, plain, [:binary, active: true]) do
      {:ok, socket} -> assert_receive {:tcp_closed, ^socket}, 10_000
      {:error, :econnrefused} -> :ok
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

  # Sets the HTTP versions, trusts the certificate authority of the server,
  # and starts the pools again. The functions for the end of a test run in
  # the opposite sequence: the pools start again after the settings are
  # restored.
  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # After a test, the server must have no error of the protocol in its
  # log: a frame of the client that nghttp2 refuses, a stream that stops
  # with an error that the test did not make, or a GOAWAY frame of the
  # client with an error code. The function runs before the settings are
  # restored. An error that comes after this examination, for example when
  # the pools stop, is in the log of the next test.
  defp expect_no_server_error(base) do
    on_exit(fn -> assert json(get(base <> "/log")) == [] end)
  end

  defp get(url, options \\ []), do: await(fetch(url, options))
  defp text(response), do: await(Response.text(response))
  defp json(response), do: await(Response.json(response))

  defp post(url, body, options \\ []),
    do: get(url, Keyword.merge([method: "POST", body: body], options))

  defp hex(digest), do: Base.encode16(digest, case: :lower)

  # The answer of the route `/digest` for a request body. `length` is the
  # header field `content-length` that the server got: the size of a body
  # of a known length, and `nil` for a body from a stream.
  defp digest(body, length \\ :known) do
    %{
      "size" => byte_size(body),
      "sha256" => hex(:crypto.hash(:sha256, body)),
      "length" => if(length == :known, do: Integer.to_string(byte_size(body)))
    }
  end

  # The size and the SHA-256 digest of a response body. The digest comes
  # from the chunks: a failure does not print the bytes of the body.
  defp measure(response) do
    {size, hash} =
      Enum.reduce(response.body, {0, :crypto.hash_init(:sha256)}, fn chunk, {size, hash} ->
        bytes = Uint8Array.to_binary(chunk)
        {size + byte_size(bytes), :crypto.hash_update(hash, bytes)}
      end)

    {size, hex(:crypto.hash_final(hash))}
  end

  # The size and the digest of the body of `/bytes` with `size` bytes.
  defp expected(size) do
    body = @cycle |> :binary.copy(div(size, 251) + 1) |> binary_part(0, size)
    {size, hex(:crypto.hash(:sha256, body))}
  end

  defp unique, do: System.unique_integer([:positive])

  # The modes of the client. Each one has the key of its base URL, the
  # setting `:http_protocols`, the protocol that the server sees, the
  # sizes of the request bodies from memory, and the sizes of the response
  # bodies. A large body is only in the modes that show a different fact.
  @modes [
    %{
      name: "the shared connection with no TLS",
      base: :plain,
      protocols: [:http2],
      protocol: "h2c",
      requests: [5, 65_535, 65_536, 8 * @mebibyte],
      responses: [
        0,
        1,
        16_384,
        65_535,
        65_536,
        2 * @mebibyte,
        5 * @mebibyte + 1,
        48 * @mebibyte
      ]
    },
    %{
      name: "the shared connection with TLS",
      base: :secure,
      protocols: [:http2],
      protocol: "h2",
      requests: [5, 65_536],
      responses: [0, 1, 16_384, 65_535, 65_536, 48 * @mebibyte]
    },
    %{
      name: "the shared connection from the pool with TLS and ALPN",
      base: :secure,
      protocols: [:http1, :http2],
      protocol: "h2",
      requests: [5, 65_536, 8 * @mebibyte],
      responses: [0, 1, 65_536, 5 * @mebibyte + 1]
    }
  ]

  for mode <- @modes do
    describe mode.name do
      setup context do
        use_protocols(unquote(mode.protocols))
        base = Map.fetch!(context, unquote(mode.base))
        expect_no_server_error(base)
        %{base: base}
      end

      test "uses HTTP/2: the server sees the protocol #{mode.protocol}", %{base: base} do
        response = get(base <> "/protocol")
        assert {response.status, response.status_text} == {200, ""}
        assert text(response) == unquote(mode.protocol)
      end

      test "sends a GET request with its header fields", %{base: base} do
        response = get(base <> "/small")
        assert {response.status, response.ok} == {200, true}
        assert Headers.get(response.headers, "content-type") == "text/plain"
        assert text(response) == "ok"

        headers = [{"x-custom", "value"}, {"authorization", "Bearer secret"}]
        [scheme, authority] = String.split(base, "://")

        # The second request and the third one use the dynamic table of
        # HPACK.
        for _request <- 1..3 do
          fields = json(get(base <> "/fields?q=1", headers: headers))

          assert %{
                   ":method" => "GET",
                   ":path" => "/fields?q=1",
                   ":scheme" => ^scheme,
                   ":authority" => ^authority,
                   "x-custom" => "value",
                   "authorization" => "Bearer secret",
                   "user-agent" => "web/" <> _version
                 } = fields

          refute Map.has_key?(fields, "connection")
        end
      end

      # RFC 9218: the option `priority` is the header field `priority`.
      test "sends the priority of a request as a header field", %{base: base} do
        for {priority, field} <- [{"high", "u=1"}, {"low", "u=5"}, {"auto", nil}] do
          fields = json(get(base <> "/fields", priority: priority))
          assert fields["priority"] == field
        end

        assert json(get(base <> "/fields"))["priority"] == nil
      end

      test "gives a response with no body: HEAD, 204, and 304", %{base: base} do
        response = get(base <> "/small", method: "HEAD")
        assert {response.status, Headers.get(response.headers, "content-length")} == {200, "2"}
        assert text(response) == ""

        for status <- [204, 304] do
          response = get(base <> "/status?code=#{status}")
          assert {response.status, response.body} == {status, nil}
        end

        response = get(base <> "/no-such-route")
        assert {response.status, text(response)} == {404, "not found"}
      end

      test "gives a response with many header fields", %{base: base} do
        response = get(base <> "/many-fields?count=500")

        assert Enum.map(0..499, &Headers.get(response.headers, "x-field-#{&1}")) ==
                 Enum.map(0..499, &"value-#{&1}")

        assert text(response) == "many fields"
      end

      # A frame has 16,384 bytes at most. HPACK makes each byte of a value 5
      # bits or more, thus each of these header blocks is larger than a
      # frame.
      test "sends and gets a header block that needs CONTINUATION frames", %{base: base} do
        value = String.duplicate("v", 7_000)
        headers = for index <- 1..6, do: {"x-long-#{index}", value}
        fields = json(get(base <> "/fields", headers: headers))
        assert Enum.all?(1..6, &(fields["x-long-#{&1}"] == value))

        response = get(base <> "/large-head")

        for index <- 0..19 do
          assert Headers.get(response.headers, "x-large-#{index}") ==
                   String.duplicate(<<?a + index>>, 2_000)
        end

        assert text(response) == "large head"
      end

      test "sends and gets cookies", %{base: base} do
        response = get(base <> "/cookies", headers: [{"cookie", "x=1; y=2"}])
        assert Headers.get_set_cookie(response.headers) == ["a=1", "b=2"]
        assert text(response) == "x=1; y=2"
      end

      test "follows a redirect", %{base: base} do
        response = get(base <> "/redirect?status=302&to=/small")

        assert {response.status, response.redirected, response.url} ==
                 {200, true, base <> "/small"}

        assert text(response) == "ok"

        # The status 307 keeps the method and the body.
        body = :rand.bytes(1_000)
        response = post(base <> "/redirect?status=307&to=/digest", body)
        assert {response.redirected, json(response)} == {true, digest(body)}
      end

      test "ignores a trailer section, and an interim response", %{base: base} do
        response = get(base <> "/trailers")
        assert Headers.get(response.headers, "trailer") == "x-check"
        refute Headers.has(response.headers, "x-check")
        assert text(response) == "with trailers"

        response = get(base <> "/hints")
        assert {response.status, Headers.has(response.headers, "link")} == {200, false}
        assert text(response) == "after the hints"
      end

      # The first window of flow control of a stream has 65,535 bytes: a
      # larger body waits for WINDOW_UPDATE frames of the server. The
      # request has the header field `content-length` for each size.
      for size <- mode.requests do
        test "sends a request body of #{size} bytes from memory", %{base: base} do
          body = :rand.bytes(unquote(size))
          assert json(post(base <> "/digest", body)) == digest(body)
        end
      end

      test "sends a request body from a stream", %{base: base} do
        # A chunk that is smaller than a frame, and chunks that are larger
        # than the first window.
        chunks = [:rand.bytes(10) | for(_chunk <- 1..12, do: :rand.bytes(100_000))]
        stream = ReadableStream.from(chunks)

        assert json(post(base <> "/digest", stream, duplex: "half")) ==
                 digest(IO.iodata_to_binary(chunks), nil)
      end

      # A body that is larger than the windows of flow control of the client
      # needs WINDOW_UPDATE frames of the client. At the end of the body of
      # 48 MiB, nghttp2 can have a window of 0: it then stops the stream
      # with RST_STREAM and NO_ERROR, and sends no END_STREAM flag. That end
      # depends on the time, thus the test after these makes it each time.
      for size <- mode.responses do
        test "gives a response body of #{size} bytes", %{base: base} do
          response = get(base <> "/bytes?size=#{unquote(size)}")
          assert response.status == 200
          assert measure(response) == expected(unquote(size))
        end
      end

      # A request holds one window of a body at most while its reader does
      # not read. The server sends a second body of the same size in that
      # time: after it, the server had the time to fill the window of the
      # first stream. On the shared connection, the second request uses the
      # connection of the first: the reader that does not read does not
      # stop it.
      test "holds one window of a body that no reader takes, and then gives each byte",
           %{base: base} do
        size = 3 * @window
        session = text(get(base <> "/session"))
        promise = fetch(base <> "/bytes?size=#{size}")
        slow = await(promise)

        assert measure(get(base <> "/bytes?size=#{size}")) == expected(size)

        if unquote(mode.protocols == [:http2]),
          do: assert(text(get(base <> "/session")) == session)

        assert ScriptServer.held(promise) <= @window
        assert measure(slow) == expected(size)
      end

      # RFC 9113, section 8.1: a server can send a RST_STREAM frame with
      # NO_ERROR after a complete response. Here the server sends each byte
      # of the body, then that frame, and no END_STREAM flag. The header
      # field `content-length` shows that the body is complete.
      test "gives a complete response body that ends with RST_STREAM and NO_ERROR",
           %{base: base} do
        response = get(base <> "/bytes?size=100000&end=reset")
        assert response.status == 200
        assert measure(response) == expected(100_000)
      end

      test "rejects when the server resets the stream before the response head", %{base: base} do
        for {code, name} <- [{2, :internal_error}, {11, :enhance_your_calm}] do
          error = catch_exit(get(base <> "/reset?code=#{code}"))
          assert %TypeError{message: "fetch failed", cause: cause} = error
          assert cause == {:http2, {:server_closed_request, name}}
        end
      end

      # RFC 9113, section 8.7: the server did not process a stream that it
      # refuses, thus the request can go again. A server that refuses each
      # attempt gets a limited number of attempts. Node.js cannot send a
      # GOAWAY frame that refuses the first stream of a connection: the
      # tests of that refusal use a server of the tests.
      test "sends a request 3 times at most when the server refuses each stream",
           %{base: base} do
        id = unique()
        error = catch_exit(get(base <> "/reset?code=7&id=#{id}"))
        assert %TypeError{message: "fetch failed", cause: cause} = error
        assert cause == {:http2, {:server_closed_request, :refused_stream}}
        assert text(get(base <> "/count?id=#{id}")) == "3"
      end

      test "gives the error of a stream that the server resets in the body", %{base: base} do
        response = get(base <> "/reset-in-body")
        assert response.status == 200

        error = catch_exit(text(response))
        assert %TypeError{message: "The response body is not complete.", cause: cause} = error
        assert cause == {:http2, {:server_closed_request, :internal_error}}
      end

      # The body of `/session` and of `/goaway` is the number of the
      # connection at the server. After its GOAWAY frame, the server does not
      # answer the close of a TLS connection. The end of the response must
      # not wait for that answer: `:ssl.close/1` only waits 5,000 ms.
      test "uses a new connection after a GOAWAY frame of the server", %{base: base} do
        session = text(get(base <> "/session"))
        {time, goaway} = :timer.tc(fn -> text(get(base <> "/goaway")) end, :millisecond)
        assert time < 2_500

        # The requests of a shared connection use one connection. A
        # connection of the pool goes back to the pool after the end of the
        # response: the subsequent request can be on a new connection.
        if unquote(mode.protocols == [:http2]), do: assert(goaway == session)

        refute text(get(base <> "/session")) == goaway
      end

      # The checks below are for a connection that the requests share.
      if mode.protocols == [:http2] do
        # The server answers the requests of a group only when it has as many
        # open streams of the group as it permits on a connection
        # (SETTINGS_MAX_CONCURRENT_STREAMS), or each stream that the group
        # did not get yet. Thus the client must use each stream that the
        # server permits, and the other requests must wait for a stream.
        test "runs more requests than the server permits at the same time", %{base: base} do
          path = "/barrier?group=#{unique()}&total=100&index="

          answers =
            1..100
            |> Task.async_stream(&json(get(base <> path <> "#{&1}")),
              max_concurrency: 100,
              timeout: 30_000
            )
            |> Enum.map(fn {:ok, answer} -> answer end)

          # Each request gets its own response.
          assert Enum.map(answers, & &1["index"]) == Enum.map(1..100, &Integer.to_string/1)
          # The requests after the first group waited for a stream.
          assert answers |> Enum.map(& &1["round"]) |> Enum.max() > 1
        end

        test "resets the stream of an abort in the body, and keeps the connection", %{base: base} do
          session = text(get(base <> "/session"))
          name = unique()
          controller = AbortController.new()
          response = get(base <> "/open?name=#{name}", signal: controller.signal)
          reader = ReadableStream.get_reader(response.body)
          assert %{value: chunk, done: false} = await(ReadableStreamDefaultReader.read(reader))
          assert Uint8Array.to_binary(chunk) == "first"

          AbortController.abort(controller, :stop)
          assert catch_exit(await(ReadableStreamDefaultReader.read(reader))) == :stop

          # The response of `/closed` waits until the server has the end of
          # the stream: a RST_STREAM frame with the code CANCEL (8), on a
          # connection that stays open.
          assert json(get(base <> "/closed?name=#{name}")) == %{"code" => 8, "open" => true}
          assert text(get(base <> "/session")) == session
        end
      end
    end
  end

  describe "the setting [:http1] with TLS" do
    setup do
      use_protocols([:http1])
      :ok
    end

    # The client sends no ALPN, and the server uses HTTP/1.1 on the port
    # that has HTTP/2 for the other tests.
    test "uses HTTP/1.1 on the port of HTTP/2", %{secure: base} do
      response = get(base <> "/protocol")
      assert {response.status, response.status_text} == {200, "OK"}
      assert text(response) == "http/1.1"
    end
  end
end
