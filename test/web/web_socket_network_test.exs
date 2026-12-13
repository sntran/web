defmodule Web.WebSocketNetworkTest do
  # The connection of `Web.WebSocket`: TLS, the proxy tunnel, the time
  # limits, and the bad ports. The tests change the settings
  # `:tls_options`, `:proxy`, `:connect_timeout`, and `:receive_timeout`,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false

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

    test "receive_timeout: :infinity has no limit" do
      set_env(:receive_timeout, :infinity)
      server = Server.start()
      _socket = WebSocket.new(server.url) |> listen()
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:event, "open", _open}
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
end
