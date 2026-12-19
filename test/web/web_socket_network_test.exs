defmodule Web.WebSocketNetworkTest do
  # The connection of `Web.WebSocket`: TLS, the proxy tunnel, the time
  # limits, the bad ports, and the credentials of the URL. The tests
  # change the settings `:tls_options`, `:proxy`, `:connect_timeout`, and
  # `:receive_timeout`, thus they do not run at the same time as other
  # tests.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Web.TestProxy
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket
  alias Web.WebSocketError
  alias Web.WebSocketStream

  @ssl_directory Path.expand("../support/ssl", __DIR__)
  @tls [
    certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
    keyfile: Path.join(@ssl_directory, "test_server_key.pem")
  ]

  setup do
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:proxy, nil)
    :ok
  end

  defp set_env(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, key, previous)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  defp listen(socket) do
    test = self()

    Enum.reduce(["open", "message", "error", "close"], socket, fn type, socket ->
      WebSocket.add_event_listener(socket, type, fn event -> send(test, {:event, type, event}) end)
    end)
  end

  # The head of a request, with no blank line at its end.
  defp read_head(server, head) do
    case :binary.split(head, "\r\n\r\n") do
      [head, ""] ->
        head

      [_partial] ->
        {:ok, byte} = :gen_tcp.recv(server, 1, 5_000)
        read_head(server, head <> byte)
    end
  end

  # Sends the parts, with a pause of `gap` milliseconds after each part.
  # The client sends no byte after its request: the read is the pause,
  # and it sees the close of the client. The result is `:sent`, or
  # `:closed` when the client closed the connection.
  defp pace(_socket, [], _gap), do: :sent

  defp pace(socket, [part | rest], gap) do
    with :ok <- :gen_tcp.send(socket, part),
         {:error, :timeout} <- :gen_tcp.recv(socket, 0, gap) do
      pace(socket, rest, gap)
    else
      {:error, _closed} -> :closed
    end
  end

  defp assert_failed do
    assert_receive {:event, "error", _error}
    assert_receive {:event, "close", %{was_clean: false, code: 1006}}
  end

  # A socket that fails at once: the events can come before `listen/1`
  # adds the listeners. A socket that is CONNECTING after `listen/1` fires
  # the events later. At the end, the process of the socket stopped.
  defp assert_failed_at_once(socket) do
    ref = Process.monitor(socket.address)
    if WebSocket.ready_state(socket) == WebSocket.connecting(), do: assert_failed()
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    assert WebSocket.ready_state(socket) == WebSocket.closed()
    refute_received {:event, "open", _open}
  end

  @unauthorized "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"test\"\r\n" <>
                  "Content-Length: 0\r\n\r\n"

  # A 401 with `Connection: close`: the connection takes no more requests.
  @unauthorized_close "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n" <>
                        "Content-Length: 0\r\n\r\n"

  # A URL with credentials for the server.
  defp url(server, userinfo, path \\ "/"),
    do: "ws://#{userinfo}@127.0.0.1:#{server.port}#{path}"

  # The second request, after the 401 of the server to the first request,
  # on the same connection. The first request has no `Authorization`.
  defp authentication_request(response \\ @unauthorized) do
    assert_receive {:web_socket_request, conn, head}
    assert Server.header(head, "authorization") == nil
    :ok = Server.respond(conn, response)
    assert_receive {:web_socket_request, ^conn, head}
    {conn, head}
  end

  # The second request on a new connection: the client closes the
  # connection of the 401.
  defp new_connection_request(response) do
    assert_receive {:web_socket_request, first, head}
    assert Server.header(head, "authorization") == nil
    :ok = Server.send_bytes(first, response)
    assert_receive {:client_closed, ^first}
    assert_receive {:web_socket_request, second, head}
    assert second != first
    {second, head}
  end

  # The number of the connections of the client to a server of
  # `Server.start(accepts: true)`. The test connects one more time: the
  # server accepts the connections in their sequence, thus each message of
  # an accept before the accept of the test is a connection of the client.
  defp connections(server) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, server.port, [])
    {:ok, port} = :inet.port(socket)
    count = count_accepts(port, 0)
    :ok = :gen_tcp.close(socket)
    count
  end

  defp count_accepts(port, count) do
    receive do
      {:web_socket_accept, ^port} -> count
      {:web_socket_accept, _port} -> count_accepts(port, count + 1)
    after
      5_000 -> flunk("The server did not accept the connection of the test.")
    end
  end

  # The socket opens with the response of the server to the request, and
  # no other connection came.
  defp assert_open(conn, head) do
    :ok = Server.send_bytes(conn, Server.response(head))
    assert_receive {:event, "open", _open}
    refute_received {:web_socket_request, _conn, _head}
  end

  describe "TLS" do
    test "wss: offers only http/1.1 with ALPN, and checks the certificate" do
      server = Server.start(tls: @tls ++ [alpn_preferred_protocols: ["h2", "http/1.1"]])
      socket = WebSocket.new("wss://localhost:#{server.port}/secure") |> listen()
      assert_receive {:web_socket_alpn, conn, {:ok, "http/1.1"}}
      assert_receive {:web_socket_request, ^conn, head}
      assert head =~ ~r"\AGET /secure HTTP/1\.1\r\n"
      assert Server.header(head, "host") == "localhost:#{server.port}"
      :ok = Server.send_bytes(conn, [Server.response(head), Server.frame(0x1, "secret")])
      assert_receive {:event, "open", _open}
      assert_receive {:event, "message", %{data: "secret", origin: origin}}
      assert origin == "wss://localhost:#{server.port}"
      WebSocket.send(socket, "back")
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: "back"}}
    end

    # The TLS client and server log the alert as a notice.
    @tag :capture_log
    test "a certificate that the client does not trust fails the connection" do
      set_env(:tls_options, [])
      server = Server.start(tls: @tls)
      _socket = WebSocket.new("wss://localhost:#{server.port}/") |> listen()
      assert_failed()
      assert_receive {:web_socket_tls_error, _conn, _reason}
    end

    test "Bandit on TLS with compression" do
      server = Server.start_bandit(tls: @tls)
      socket = WebSocket.new("wss://localhost:#{server.port}/echo") |> listen()

      # Bandit answers at once: the event open can fire before `listen/1`
      # adds the listener. A socket that is CONNECTING after `listen/1`
      # fires the event later.
      if WebSocket.ready_state(socket) == WebSocket.connecting(),
        do: assert_receive({:event, "open", %{target: ^socket}}, 5_000)

      assert WebSocket.ready_state(socket) == WebSocket.open()
      assert WebSocket.extensions(socket) =~ "permessage-deflate"
      WebSocket.send(socket, :binary.copy("tls ", 1000))
      assert_receive {:event, "message", %{data: data}}
      assert data == :binary.copy("tls ", 1000)
    end
  end

  describe "a proxy" do
    test "ws: uses a tunnel through the proxy of http:" do
      server = Server.start()
      authority = "origin.test:#{server.port}"
      proxy = TestProxy.start(routes: %{authority => {{127, 0, 0, 1}, server.port}})
      set_env(:proxy, http: proxy.url, https: "http://127.0.0.1:1")

      socket = WebSocket.new("ws://#{authority}/tunnel?q") |> listen()
      assert_receive {:web_socket_request, conn, head}
      assert [connect] = TestProxy.heads(proxy)
      assert connect =~ ~r"\ACONNECT origin\.test:\d+ HTTP/1\.1\r\n"
      # In the tunnel, the request has the origin form.
      assert head =~ ~r"\AGET /tunnel\?q HTTP/1\.1\r\n"
      assert Server.header(head, "host") == authority
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:event, "open", _open}
      WebSocket.send(socket, "through")
      assert_receive {:client_frame, ^conn, %{payload: "through"}}
    end

    test "wss: uses a tunnel through the proxy of https:" do
      server = Server.start(tls: @tls)
      authority = "localhost:#{server.port}"
      proxy = TestProxy.start(routes: %{authority => {{127, 0, 0, 1}, server.port}})
      set_env(:proxy, http: "http://127.0.0.1:1", https: proxy.url)

      _socket = WebSocket.new("wss://#{authority}/") |> listen()
      assert_receive {:web_socket_request, conn, head}
      assert [connect] = TestProxy.heads(proxy)
      assert connect =~ "CONNECT #{authority} HTTP/1.1\r\n"
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:event, "open", _open}
    end

    test "ws: with no proxy for http: connects directly" do
      server = Server.start()
      proxy = TestProxy.start()
      set_env(:proxy, https: proxy.url)
      _socket = WebSocket.new(server.url) |> listen()
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:event, "open", _open}
      assert TestProxy.heads(proxy) == []
    end

    test "a refusal of the proxy fails the connection" do
      proxy = TestProxy.start(refuse: true)
      set_env(:proxy, proxy.url)
      socket = WebSocket.new("ws://origin.test/") |> listen()
      ref = Process.monitor(socket.address)

      # The refusal can come before `listen/1` adds the listeners: then the
      # events do not go to them. A socket that is CONNECTING after
      # `listen/1` fires the events later.
      if WebSocket.ready_state(socket) == WebSocket.connecting(), do: assert_failed()

      assert_receive {:DOWN, ^ref, :process, _pid, reason}
      assert reason in [:normal, :noproc]
      assert WebSocket.ready_state(socket) == WebSocket.closed()
      assert [_connect] = TestProxy.heads(proxy)
    end

    test "a setting that is not valid fails the connection" do
      # The connection fails at once: the events can come before a
      # listener.
      set_env(:proxy, :not_valid)
      server = Server.start()
      socket = WebSocket.new(server.url)
      ref = Process.monitor(socket.address)
      assert_receive {:DOWN, ^ref, :process, _pid, reason}
      assert reason in [:normal, :noproc]
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end
  end

  describe "the time limits" do
    test "receive_timeout: the response of the handshake must come in time" do
      set_env(:receive_timeout, 20)
      server = Server.start()
      _socket = WebSocket.new(server.url) |> listen()
      assert_receive {:web_socket_request, conn, _head}
      assert_failed()
      assert_receive {:client_closed, ^conn}
    end

    # The server sends interim responses, and then the final head one byte
    # at a time, with a pause after each part. With a new time for each
    # part, each part comes in time, and the handshake opens. The time
    # starts at the send of the request: the test reads the clock before
    # the request.
    test "headers_timeout: the parts of the response do not start the time again" do
      set_env(:receive_timeout, :infinity)
      set_env(:headers_timeout, 300)
      listen = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
      {:ok, listener} = :gen_tcp.listen(0, listen)
      {:ok, port} = :inet.port(listener)
      start = System.monotonic_time(:millisecond)
      socket = WebSocket.new("ws://127.0.0.1:#{port}") |> listen()
      :erlang.trace(socket.address, true, [:receive])
      {:ok, server} = :gen_tcp.accept(listener, 5_000)
      head = read_head(server, "")

      interim = List.duplicate("HTTP/1.1 102 Processing\r\n\r\n", 3)
      final = for <<byte <- IO.iodata_to_binary(Server.response(head))>>, do: <<byte>>
      # The client closes the connection before the last part.
      assert pace(server, interim ++ final, 50) == :closed
      assert System.monotonic_time(:millisecond) - start >= 300

      assert_failed()
      assert_received {:trace, _engine, :receive, {_ref, {:error, :headers_timeout}}}
      refute_received {:event, "open", _open}
      :gen_tcp.close(listener)
    end

    test "headers_timeout: a setting that is not valid raises at new/2" do
      server = Server.start()

      for value <- [0, -1, 1.5, "300", nil, :none] do
        set_env(:headers_timeout, value)
        message = ~r/headers_timeout .* got: #{Regex.escape(inspect(value))}/
        assert_raise ArgumentError, message, fn -> WebSocket.new(server.url) end
        assert_raise ArgumentError, message, fn -> WebSocketStream.new(server.url) end
        signal = Web.AbortSignal.abort()

        assert_raise ArgumentError, message, fn ->
          WebSocketStream.new(server.url, signal: signal)
        end
      end

      refute_received {:web_socket_request, _conn, _head}
    end

    # The response has the shorter of the two limits: with the two at
    # `:infinity`, it has no limit.
    test "receive_timeout and headers_timeout at :infinity: no limit" do
      set_env(:receive_timeout, :infinity)
      set_env(:headers_timeout, :infinity)
      server = Server.start()
      _socket = WebSocket.new(server.url) |> listen()
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:event, "open", _open}
    end

    # The server answers the handshake, and then does not read. The bytes
    # of one send of TCP go to a queue, also when they are more than the
    # buffers: the send of the second message waits, and fails at the
    # limit.
    test "send_timeout: a server that does not read fails the connection" do
      set_env(:send_timeout, 100)
      listen = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
      {:ok, listener} = :gen_tcp.listen(0, listen)
      {:ok, port} = :inet.port(listener)
      socket = WebSocket.new("ws://127.0.0.1:#{port}") |> listen()
      {:ok, server} = :gen_tcp.accept(listener, 5_000)
      :ok = :gen_tcp.send(server, server |> read_head("") |> Server.response())
      assert_receive {:event, "open", _open}

      message = :binary.copy("a", 32 * 1024 * 1024)
      :ok = WebSocket.send(socket, message)
      :ok = WebSocket.send(socket, message)

      # The connection closes with no closing handshake: a close of the
      # socket, as RFC 6455 gives for the code 1006.
      assert_receive {:event, "close", %{was_clean: false, code: 1006}}, 5_000
      assert WebSocket.ready_state(socket) == WebSocket.closed()
      :gen_tcp.close(listener)
    end

    test "connect_timeout: the answer of the proxy must come in time" do
      set_env(:connect_timeout, 20)
      proxy = TestProxy.start(answer: :none)
      set_env(:proxy, proxy.url)
      _socket = WebSocket.new("ws://origin.test/") |> listen()
      assert_failed()
    end
  end

  describe "a bad port" do
    test "fails the connection with no connect; the constructor does not raise" do
      {listener, port} = Server.bad_port_listener()
      socket = WebSocket.new("ws://127.0.0.1:#{port}/") |> listen()
      assert_failed_at_once(socket)
      assert :gen_tcp.accept(listener, 0) == {:error, :timeout}
    end

    test "rejects opened and closed of a WebSocketStream, with no connect" do
      {listener, port} = Server.bad_port_listener()
      stream = WebSocketStream.new("wss://127.0.0.1:#{port}/")

      assert {:rejected, %WebSocketError{close_code: nil, reason: ""}} =
               Web.Promise.wait(stream.opened)

      assert {:rejected, %WebSocketError{close_code: 1006, reason: ""}} =
               Web.Promise.wait(stream.closed)

      assert :gen_tcp.accept(listener, 0) == {:error, :timeout}
    end

    test "a proxy: the check is for the port of the URL" do
      proxy = TestProxy.start()
      set_env(:proxy, proxy.url)
      socket = WebSocket.new("ws://origin.test:6000/") |> listen()
      assert_failed_at_once(socket)
      assert TestProxy.heads(proxy) == []
    end

    test "a proxy: the check is not for the port of the proxy" do
      {listener, port} = Server.bad_port_listener()
      :ok = :gen_tcp.close(listener)
      server = Server.start()
      authority = "origin.test:#{server.port}"
      proxy = TestProxy.start(port: port, routes: %{authority => {{127, 0, 0, 1}, server.port}})
      set_env(:proxy, proxy.url)

      _socket = WebSocket.new("ws://#{authority}/") |> listen()
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:event, "open", _open}
      assert [_connect] = TestProxy.heads(proxy)
    end
  end

  describe "the credentials of the URL" do
    test "a 401 gives one new request with Authorization, on the same connection" do
      server = Server.start(accepts: true)
      socket = WebSocket.new(url(server, "foo:bar", "/auth?q")) |> listen()
      {conn, head} = authentication_request()
      assert head =~ ~r"\AGET /auth\?q HTTP/1\.1\r\n"
      assert Server.header(head, "host") == "127.0.0.1:#{server.port}"
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
      assert WebSocket.url(socket) == url(server, "foo:bar", "/auth?q")
      WebSocket.send(socket, "in")
      assert_receive {:client_frame, ^conn, %{payload: "in"}}
      assert connections(server) == 1
    end

    test "a 401 with a body of a Content-Length: the same connection" do
      server = Server.start(accepts: true)
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      assert_receive {:web_socket_request, conn, _head}
      body = :binary.copy("x", 65_536)
      head = "HTTP/1.1 401 Unauthorized\r\nContent-Length: #{byte_size(body)}\r\n\r\n"

      # The body comes in two parts: the client reads all of it.
      :ok = Server.respond(conn, [head, binary_part(body, 0, 100)])
      :ok = Server.send_bytes(conn, binary_part(body, 100, byte_size(body) - 100))
      assert_receive {:web_socket_request, ^conn, head}
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
      assert connections(server) == 1
    end

    test "a 401 with a chunked body: the same connection" do
      server = Server.start(accepts: true)
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      assert_receive {:web_socket_request, conn, _head}

      head = "HTTP/1.1 401 Unauthorized\r\nTransfer-Encoding: chunked\r\n\r\n"
      :ok = Server.respond(conn, [head, "5\r\nhello\r\n"])
      :ok = Server.send_bytes(conn, "6\r\n world\r\n0\r\n\r\n")
      assert_receive {:web_socket_request, ^conn, head}
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
      assert connections(server) == 1
    end

    test "a 401 with Connection: close: a new connection" do
      server = Server.start()
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      {conn, head} = new_connection_request(@unauthorized_close)
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
    end

    test "a 401 of HTTP/1.0: a new connection" do
      server = Server.start()
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()

      {conn, head} =
        new_connection_request("HTTP/1.0 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")

      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
    end

    test "a 401 with a body that ends at the close: a new connection" do
      server = Server.start()
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      {conn, head} = new_connection_request("HTTP/1.1 401 Unauthorized\r\n\r\nno length")
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
    end

    test "a 401 with a body larger than 64 KiB: a new connection" do
      server = Server.start()

      # The Content-Length tells the size: the client reads no byte of the
      # body.
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()

      {conn, head} =
        new_connection_request("HTTP/1.1 401 Unauthorized\r\nContent-Length: 65537\r\n\r\n")

      assert_open(conn, head)

      # A chunked body: the client reads until the body is larger than the
      # limit.
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      chunk = :binary.copy("x", 32_768)
      piece = ["8000\r\n", chunk, "\r\n"]

      {conn, head} =
        new_connection_request([
          "HTTP/1.1 401 Unauthorized\r\nTransfer-Encoding: chunked\r\n\r\n",
          piece,
          piece,
          "1\r\nx\r\n"
        ])

      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
    end

    test "bytes after the body of the 401: a new connection" do
      server = Server.start()
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      {conn, head} = new_connection_request([@unauthorized, "HTTP/1.1 200 OK\r\n"])
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
    end

    test "the server closes the connection during the body of the 401: a new connection" do
      server = Server.start(accepts: true)
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      assert_receive {:web_socket_request, first, _head}

      # A part of the body, and the close.
      half = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 10\r\n\r\nhalf"
      :ok = Server.send_bytes(first, half)
      :ok = Server.close_conn(first)
      assert_receive {:web_socket_request, second, head}
      assert second != first
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(second, head)
      assert connections(server) == 2
    end

    test "a 401 with a body that is not valid: a new connection" do
      server = Server.start()
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      head = "HTTP/1.1 401 Unauthorized\r\nTransfer-Encoding: chunked\r\n\r\n"
      {conn, head} = new_connection_request([head, "zz\r\n"])
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)
    end

    test "the server closes the connection after the 401: one new connection" do
      server = Server.start(accepts: true)
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      assert_receive {:web_socket_request, first, _head}

      # The server sends the 401 and closes the connection at once: the
      # client sends the new request on the connection of the 401, and its
      # response does not come.
      true = :erlang.suspend_process(first.pid)
      :ok = Server.send_bytes(first, @unauthorized)
      :ok = Server.close_conn(first)
      true = :erlang.resume_process(first.pid)

      assert_receive {:web_socket_request, second, head}
      assert second != first
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(second, head)
      assert connections(server) == 2
    end

    test "the server closes the connection after the 401 and the new one: the connection fails" do
      server = Server.start(accepts: true)
      socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      ref = Process.monitor(socket.address)
      assert_receive {:web_socket_request, first, _head}
      true = :erlang.suspend_process(first.pid)
      :ok = Server.send_bytes(first, @unauthorized)
      :ok = Server.close_conn(first)
      true = :erlang.resume_process(first.pid)

      # The new connection closes before the response: no third connection.
      assert_receive {:web_socket_request, second, _head}
      assert second != first
      :ok = Server.close_conn(second)
      assert_failed()
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      refute_received {:web_socket_request, _conn, _head}
      assert connections(server) == 2
    end

    test "the server closes the connection after a part of the second response: no new request" do
      server = Server.start(accepts: true)
      socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      ref = Process.monitor(socket.address)
      {conn, _head} = authentication_request()
      true = :erlang.suspend_process(conn.pid)
      :ok = Server.send_bytes(conn, "HTTP/1.1 101 Switching")
      :ok = Server.close_conn(conn)
      true = :erlang.resume_process(conn.pid)
      assert_failed()
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      refute_received {:web_socket_request, _conn, _head}
      assert connections(server) == 1
    end

    test "receive_timeout: the body of the 401 must come in time" do
      set_env(:receive_timeout, 200)
      server = Server.start(accepts: true)
      socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      ref = Process.monitor(socket.address)
      assert_receive {:web_socket_request, conn, _head}

      # A part of the body, and no more: the time limit fails the
      # connection, with no new request.
      :ok = Server.send_bytes(conn, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 10\r\n\r\nhalf")
      assert_failed()
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      assert_receive {:client_closed, ^conn}
      refute_received {:web_socket_request, _conn, _head}
      assert connections(server) == 1
    end

    test "the user and the password are percent-decoded" do
      server = Server.start()

      for {userinfo, decoded} <- [
            {"us%40er:p%3Ass%20w%c3%a9", "us@er:p:ss w\u00e9"},
            {"user", "user:"},
            {":pass", ":pass"},
            {"a%zz:%4", "a%zz:%4"}
          ] do
        socket = WebSocket.new(url(server, userinfo)) |> listen()
        {conn, head} = authentication_request()
        assert Server.header(head, "authorization") == "Basic " <> Base.encode64(decoded)
        :ok = Server.send_bytes(conn, Server.response(head))
        assert_receive {:event, "open", %{target: ^socket}}
        WebSocket.close(socket)
      end
    end

    test "a second 401 fails the connection, with no third request" do
      server = Server.start(accepts: true)
      socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      ref = Process.monitor(socket.address)
      {conn, _head} = authentication_request()
      :ok = Server.send_bytes(conn, @unauthorized)
      assert_failed()
      assert_receive {:client_closed, ^conn}
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      refute_received {:web_socket_request, _conn, _head}
      assert connections(server) == 1
    end

    test "a 401 for a URL with no credentials fails the connection, with no new request" do
      server = Server.start()
      socket = WebSocket.new(server.url) |> listen()
      ref = Process.monitor(socket.address)
      assert_receive {:web_socket_request, conn, _head}
      :ok = Server.send_bytes(conn, @unauthorized)
      assert_failed()
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      refute_received {:web_socket_request, _conn, _head}
    end

    test "a status that is not 401 gives no new request" do
      server = Server.start()
      socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      ref = Process.monitor(socket.address)
      assert_receive {:web_socket_request, conn, _head}
      :ok = Server.send_bytes(conn, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
      assert_failed()
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      refute_received {:web_socket_request, _conn, _head}
    end

    test "a proxy: the new request goes on the same tunnel of the proxy" do
      server = Server.start()
      authority = "origin.test:#{server.port}"
      proxy = TestProxy.start(routes: %{authority => {{127, 0, 0, 1}, server.port}})
      set_env(:proxy, proxy.url)

      _socket = WebSocket.new("ws://foo:bar@#{authority}/") |> listen()
      {conn, head} = authentication_request()
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)

      # The credentials of the URL are for the server, not for the proxy.
      assert [connect] = TestProxy.heads(proxy)
      assert connect =~ "CONNECT #{authority} HTTP/1.1\r\n"
      refute connect =~ ~r"authorization"i
    end

    test "a proxy: after a 401 with Connection: close, the new request goes on a new tunnel" do
      server = Server.start()
      authority = "origin.test:#{server.port}"
      proxy = TestProxy.start(routes: %{authority => {{127, 0, 0, 1}, server.port}})
      set_env(:proxy, proxy.url)

      _socket = WebSocket.new("ws://foo:bar@#{authority}/") |> listen()
      {conn, head} = new_connection_request(@unauthorized_close)
      assert Server.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      assert_open(conn, head)

      assert [first, second] = TestProxy.heads(proxy)

      for connect <- [first, second] do
        assert connect =~ "CONNECT #{authority} HTTP/1.1\r\n"
        refute connect =~ ~r"authorization"i
      end
    end

    test "receive_timeout: one time limit for the two requests" do
      set_env(:receive_timeout, 1_000)
      server = Server.start(accepts: true)
      _socket = WebSocket.new(url(server, "foo:bar")) |> listen()
      assert_receive {:web_socket_request, first, _head}
      start = System.monotonic_time(:millisecond)

      # The 401 comes 700 ms after the first request: the time limit is
      # not a wait for a different process.
      Process.send_after(self(), :late, 700)
      assert_receive :late, 2_000
      :ok = Server.respond(first, @unauthorized)
      assert_receive {:web_socket_request, ^first, _head}
      assert_failed()

      # The time limit ends 1000 ms after the first request. With a new
      # time limit for the second request, it ends 1700 ms after the first
      # request at the earliest. The bound leaves 500 ms for a busy
      # machine.
      assert System.monotonic_time(:millisecond) - start < 1_500
      assert connections(server) == 1
    end

    test "no log and no error has the password" do
      server = Server.start()

      log =
        capture_log(fn ->
          stream = WebSocketStream.new(url(server, "foo:s3cret-pw"))
          {conn, _head} = authentication_request()
          :ok = Server.send_bytes(conn, @unauthorized)
          assert {:rejected, opened} = Web.Promise.wait(stream.opened)
          assert {:rejected, closed} = Web.Promise.wait(stream.closed)
          refute inspect({opened, closed}) =~ "s3cret"
        end)

      refute log =~ "s3cret"
      refute log =~ Base.encode64("foo:s3cret-pw")
    end
  end
end
