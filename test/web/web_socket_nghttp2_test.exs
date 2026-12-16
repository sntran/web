defmodule Web.WebSocketNghttp2Test do
  # The interoperation of a WebSocket on a tunnel of the extended CONNECT
  # (RFC 8441) with nghttp2: the server is the module `http2` of Node.js,
  # see the route `/ws/echo` of `test/support/nghttp2/server.js`. The
  # tests have the tag `:nghttp2`: the test helper excludes them on a
  # machine that has no Node.js 14 or later.
  #
  # The tests change the settings and start the connection pools again,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  @moduletag :nghttp2

  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.WebSocket
  alias Web.WebSocketStream
  alias Web.WritableStream
  alias Web.WritableStreamDefaultWriter, as: Writer

  @server Path.expand("../support/nghttp2/server.js", __DIR__)
  @ssl_directory Path.expand("../support/ssl", __DIR__)

  setup_all do
    {connect, connect_close} = start_server(["--connect"])
    {plain, plain_close} = start_server([])

    on_exit(fn ->
      connect_close.()
      plain_close.()
    end)

    %{
      h2c: "ws://127.0.0.1:#{connect.plain}",
      h2: "wss://localhost:#{connect.secure}",
      base: "http://127.0.0.1:#{connect.plain}",
      no_connect: "wss://localhost:#{plain.secure}",
      no_connect_base: "http://127.0.0.1:#{plain.plain}"
    }
  end

  # Starts a server of Node.js. Returns its ports, and the function that
  # stops it: the standard input of the server closes, and the function
  # waits for the close of its connections.
  defp start_server(arguments) do
    node = System.find_executable("node") || raise "The program `node` is not on this machine."

    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        {:line, 1_024},
        args: [@server | arguments]
      ])

    receive do
      {^port, {:data, {:eol, "ports " <> ports}}} ->
        [plain, secure] = ports |> String.split() |> Enum.map(&String.to_integer/1)
        {%{plain: plain, secure: secure}, fn -> stop_server(port, plain) end}

      {^port, {:exit_status, status}} ->
        raise "The server of Node.js stopped with the status #{status}."
    after
      30_000 -> raise "The server of Node.js did not write its ports."
    end
  end

  # A connection that the stop of the server resets also tells that the
  # server stopped.
  defp stop_server(port, plain) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    case :gen_tcp.connect({127, 0, 0, 1}, plain, [:binary, active: true]) do
      {:ok, socket} -> assert_receive {:tcp_closed, ^socket}, 10_000
      {:error, reason} when reason in [:econnrefused, :econnreset] -> :ok
    end
  end

  setup context do
    use_protocols([:http2])

    # The two servers have no error of the protocol in their log after a
    # test. The pools start again first: the request of the log has a new
    # connection.
    on_exit(fn ->
      restart_pools()
      assert json(context.base <> "/log") == []
      assert json(context.no_connect_base <> "/log") == []
    end)

    :ok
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
  # and starts the pools again: each test has new connections.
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

  defp json(url), do: url |> fetch() |> await() |> Response.json() |> await()

  # The status, and the protocol of the connection as the server sees it.
  defp protocol(url) do
    response = url |> fetch() |> await()
    {response.status, response |> Response.text() |> await()}
  end

  defp listen(socket) do
    test = self()

    Enum.reduce(["open", "message", "error", "close"], socket, fn type, socket ->
      WebSocket.add_event_listener(socket, type, fn event -> send(test, {:event, type, event}) end)
    end)
  end

  # A socket after its event `open`, and the first message of the server:
  # the transport, with the parameter `hello`.
  defp open(url, protocols \\ []) do
    socket = url |> WebSocket.new(protocols) |> listen()
    assert_receive {:event, "open", _open}, 10_000
    assert_receive {:event, "message", %{data: transport}}, 10_000
    {socket, transport}
  end

  defp echo(socket, data) do
    WebSocket.send(socket, data)
    assert_receive {:event, "message", %{data: echo}}, 10_000
    echo
  end

  # The messages of a socket, and the closing handshake of the client. The
  # server records a stream that ended with no reset: the code 0.
  defp check_echo(base, url, transport) do
    name = "#{transport}-#{System.unique_integer([:positive])}"
    {socket, ^transport} = open("#{url}/ws/echo?hello&name=#{name}", ["chat", "other"])
    assert WebSocket.protocol(socket) == "chat"
    assert echo(socket, "text") == "text"
    assert echo(socket, "") == ""

    WebSocket.binary_type(socket, "arraybuffer")
    bytes = :crypto.strong_rand_bytes(70_000)
    assert %Web.ArrayBuffer{} = buffer = echo(socket, Web.Uint8Array.from(bytes))
    assert Web.ArrayBuffer.data(buffer) == bytes

    large = :binary.copy("x", 1_048_576)
    assert echo(socket, large) == large

    WebSocket.close(socket, 1000, "done")
    assert_receive {:event, "close", %{was_clean: true, code: 1000, reason: "done"}}, 10_000
    assert json("#{base}/tunnel/closed?name=#{name}") == %{"code" => 0, "open" => true}
  end

  describe "a WebSocket on a tunnel of nghttp2" do
    test "ws: on HTTP/2 with prior knowledge", context do
      check_echo(context.base, context.h2c, "h2c")
    end

    test "wss: on TLS with ALPN h2", context do
      check_echo(context.base, context.h2, "h2")
    end

    test "the ping of the server gets a pong", context do
      {socket, "h2c"} = open("#{context.h2c}/ws/echo?hello&ping=abc")
      assert_receive {:event, "message", %{data: "pong abc"}}, 10_000
      WebSocket.close(socket)
      assert_receive {:event, "close", %{was_clean: true, code: 1005}}, 10_000
    end

    test "the closing handshake of the server", context do
      socket = WebSocket.new("#{context.h2c}/ws/echo?close=4000&reason=bye") |> listen()
      assert_receive {:event, "open", _open}, 10_000
      assert_receive {:event, "close", %{was_clean: true, code: 4000, reason: "bye"}}, 10_000
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "a WebSocketStream", context do
      stream = WebSocketStream.new("#{context.h2}/ws/echo")
      assert {:fulfilled, info} = Web.Promise.wait(stream.opened)
      writer = WritableStream.get_writer(info.writable)
      reader = ReadableStream.get_reader(info.readable)

      for index <- 1..20 do
        assert await(Writer.write(writer, "message #{index}")) == :ok
      end

      for index <- 1..20 do
        assert await(Reader.read(reader)) == %{value: "message #{index}", done: false}
      end

      :ok = WebSocketStream.close(stream, close_code: 3000, reason: "bye")
      assert {:fulfilled, %{close_code: 3000, reason: "bye"}} = Web.Promise.wait(stream.closed)
    end

    test "a 401 gives one new request with the credentials of the URL", context do
      auth = URI.encode_www_form(Base.encode64("us@er:pa:ss"))

      for {url, transport} <- [{context.h2c, "h2c"}, {context.no_connect, "http/1.1"}] do
        url = String.replace(url, "://", "://us%40er:pa%3Ass@")
        {socket, ^transport} = open("#{url}/ws/echo?hello&auth=#{auth}")
        assert echo(socket, "in") == "in"
        WebSocket.close(socket, 1000)
        assert_receive {:event, "close", %{was_clean: true, code: 1000}}, 10_000
      end
    end

    test "a second 401 fails the connection", context do
      for url <- [context.h2c, context.no_connect] do
        url = String.replace(url, "://", "://foo:wrong@")
        _socket = WebSocket.new("#{url}/ws/echo?auth=Zm9vOmJhcg%3D%3D") |> listen()
        assert_receive {:event, "error", _error}, 10_000
        assert_receive {:event, "close", %{was_clean: false, code: 1006}}, 10_000
      end
    end

    # A browser uses an HTTP/2 connection of the origin that is open: the
    # first fetch makes the shared connection, and the WebSocket after it
    # uses a tunnel on it.
    test "[:http1, :http2]: wss: uses a tunnel after a fetch of the origin", context do
      use_protocols([:http1, :http2])
      {first, "http/1.1"} = open("#{context.h2}/ws/echo?hello")
      WebSocket.close(first, 1000)
      assert_receive {:event, "close", %{was_clean: true, code: 1000}}, 10_000

      https = String.replace(context.h2, "wss:", "https:")
      assert {200, "h2"} = protocol(https <> "/protocol")
      {socket, "h2"} = open("#{context.h2}/ws/echo?hello")
      assert echo(socket, "mixed") == "mixed"
      WebSocket.close(socket, 1000)
      assert_receive {:event, "close", %{was_clean: true, code: 1000}}, 10_000
    end

    test "wss: a server with no extended CONNECT gets HTTP/1.1", context do
      {socket, "http/1.1"} = open("#{context.no_connect}/ws/echo?hello", "chat")
      assert WebSocket.protocol(socket) == "chat"
      large = :binary.copy("y", 1_048_576)
      assert echo(socket, large) == large
      WebSocket.close(socket, 1000)
      assert_receive {:event, "close", %{was_clean: true, code: 1000}}, 10_000
    end
  end
end
