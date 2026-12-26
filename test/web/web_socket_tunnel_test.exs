defmodule Web.WebSocketTunnelTest do
  # A WebSocket on a tunnel of the extended CONNECT (RFC 8441): the setting
  # `:http_protocols` selects the transport, a server with no extended
  # CONNECT gets HTTP/1.1, and a tunnel that the server did not process
  # gets one new attempt. A 401 for a URL with credentials gives one new
  # tunnel with `Authorization`, and a bad port gives no tunnel. See
  # `Web.Internal.WebSocket.Connection` and `tla/WebSocketTunnel.tla`.
  #
  # The server is the test: see `Web.Test.HTTP2ScriptServer`. The test
  # gets each frame of the client, and sends each frame of the server. The
  # tests do not wait for a time: see `settle/2`.
  #
  # The tests change the settings of the application, thus they do not run
  # at the same time as other tests.
  use ExUnit.Case, async: false

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Internal.WebSocket.Connection
  alias Web.Internal.WebSocket.Deflate
  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Handshake
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.HTTP2ScriptServer, as: Server
  alias Web.Test.Signals
  alias Web.TestProxy
  alias Web.TestWebSocketServer, as: WebSocketServer
  alias Web.WebSocket
  alias Web.WebSocketStream
  alias Web.WritableStream
  alias Web.WritableStreamDefaultWriter, as: Writer

  @connect [enable_connect_protocol: true]

  # The window of a stream of the client.
  @window 4_194_304

  setup do
    set_env(:proxy, nil)
    use_protocols([:http2])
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

  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # A server, and the context of a test.
  defp start(settings \\ @connect, options \\ []) do
    {server, port} = Server.start(settings, options)

    %{
      server: server,
      port: port,
      url: "ws://localhost:#{port}/chat",
      origin: {:http, "localhost", port}
    }
  end

  defp listen(socket) do
    test = self()

    Enum.reduce(["open", "message", "error", "close"], socket, fn type, socket ->
      WebSocket.add_event_listener(socket, type, fn event -> send(test, {:event, type, event}) end)
    end)
  end

  defp assert_failed do
    assert_receive {:event, "error", _error}, 5_000
    assert_receive {:event, "close", %{was_clean: false, code: 1006}}, 5_000
  end

  # The fields of the HEADERS frame of the extended CONNECT on the stream
  # `id`. The frame has no END_STREAM flag. A new connection needs a new
  # decoder: see `new_connection/0`.
  defp connect_fields(id) do
    assert_receive {:frame, {:headers, ^id, block, false, true, _priority, _padding}}, 5_000
    decoder = Process.get(:decoder) || HPACK.decoder()
    {:ok, fields, decoder} = HPACK.decode(block, decoder)
    Process.put(:decoder, decoder)
    fields
  end

  # The connection before closed: the next one starts with a new decoder.
  defp new_connection do
    assert_receive :client_closed, 5_000
    Process.delete(:decoder)
  end

  # A WebSocket that the server opened with the status 200 on the stream 1.
  defp open(context, fields \\ [], protocols \\ []) do
    socket = WebSocket.new(context.url, protocols) |> listen()
    _fields = connect_fields(1)
    Server.head(context.server, 1, [{":status", "200"} | fields])
    assert_receive {:event, "open", _open}, 5_000
    socket
  end

  # A frame of the server on the stream 1.
  defp server_frame(context, opcode, payload, end_stream? \\ false) do
    bytes = WebSocketServer.frame(opcode, payload)
    Server.frames(context.server, Server.data(1, bytes, end_stream?))
  end

  # The next frame of the client on the stream `id`: its opcode, and its
  # payload with no mask. The bytes of the DATA frames that come before
  # the end of the frame stay for the next call.
  defp client_frame(id) do
    buffer = Process.get({:buffer, id}, "")

    case decode(buffer) do
      {:ok, frame, rest} ->
        Process.put({:buffer, id}, rest)
        frame

      :more ->
        assert_receive {:frame, {:data, ^id, data, false, _padding}}, 5_000
        Process.put({:buffer, id}, buffer <> data)
        client_frame(id)
    end
  end

  # A frame of a client always has a mask (RFC 6455, section 5.3).
  defp decode(<<_head::4, opcode::4, 1::1, 127::7, size::64, key::binary-4, rest::binary>>),
    do: payload(opcode, size, key, rest)

  defp decode(<<_head::4, opcode::4, 1::1, 126::7, size::16, key::binary-4, rest::binary>>),
    do: payload(opcode, size, key, rest)

  defp decode(<<_head::4, opcode::4, 1::1, size::7, key::binary-4, rest::binary>>)
       when size < 126,
       do: payload(opcode, size, key, rest)

  defp decode(_buffer), do: :more

  defp payload(opcode, size, key, rest) do
    case rest do
      <<payload::binary-size(^size), rest::binary>> ->
        {:ok, {opcode, Frame.mask(payload, key)}, rest}

      _short ->
        :more
    end
  end

  defp mux(context), do: Server.connection(context.port)

  # Makes the client and the test up to date, with these facts in their
  # sequence: the connection handled each frame of the server, the engine
  # handled each message of the connection, the connection handled each
  # message of the engine, and the test has each frame that the client
  # sent before.
  defp settle(context, engine) do
    Server.ping(context.server)
    _state = :sys.get_state(engine)
    _state = :sys.get_state(mux(context))
    Server.ping(context.server)
  end

  # The connection has no tunnel.
  defp assert_no_tunnel(context) do
    state = :sys.get_state(mux(context))
    assert state.entries == %{}
    assert state.conn.streams == %{}
  end

  # The connection of HTTP/1.1 that the server got, and the head of its
  # request.
  defp http1_request do
    assert_receive {:http1, socket, bytes}, 5_000
    {socket, read_head(socket, bytes)}
  end

  defp read_head(socket, bytes) do
    if String.contains?(bytes, "\r\n\r\n") do
      bytes
    else
      {:ok, more} = :gen_tcp.recv(socket, 0, 5_000)
      read_head(socket, bytes <> more)
    end
  end

  # The URL of the context, with credentials.
  defp credentials_url(context, userinfo \\ "foo:bar"),
    do: "ws://#{userinfo}@localhost:#{context.port}/chat"

  @authorization {"authorization", "Basic Zm9vOmJhcg=="}

  # The fields of the first tunnel have no `Authorization`. The server
  # answers 401, and the client resets the stream.
  defp unauthorized(context, id) do
    fields = connect_fields(id)
    refute List.keymember?(fields, "authorization", 0)
    Server.head(context.server, id, [{":status", "401"}, {"www-authenticate", "Basic"}])
    assert_receive {:frame, {:rst_stream, ^id, :cancel}}, 5_000
  end

  # A WebSocket of another process, the holder, which stops at the message
  # `:stop`.
  defp holder(url) do
    test = self()

    holder =
      spawn(fn ->
        send(test, {:socket, WebSocket.new(url)})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:socket, socket}
    {holder, socket}
  end

  describe "the choice of the transport" do
    test "[:http1] uses HTTP/1.1, also when the origin has a shared HTTP/2 connection" do
      use_protocols([:http1])
      context = start(@connect, connections: 2)
      mux = mux(context)
      Server.ping(context.server)
      assert Multiplex.lookup(context.origin) == mux

      socket = WebSocket.new(context.url) |> listen()
      {conn, head} = http1_request()
      assert head =~ ~r"\AGET /chat HTTP/1\.1\r\n"

      :ok =
        :gen_tcp.send(conn, [WebSocketServer.response(head), WebSocketServer.frame(0x1, "h1")])

      assert_receive {:event, "open", _open}, 5_000
      assert_receive {:event, "message", %{data: "h1"}}, 5_000
      assert WebSocket.ready_state(socket) == WebSocket.open()
      Server.ping(context.server)
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
    end

    test "[:http2] opens a tunnel with the extended CONNECT" do
      context = start()
      socket = WebSocket.new(context.url <> "?room=1", ["a", "b"]) |> listen()

      assert connect_fields(1) == [
               {":method", "CONNECT"},
               {":protocol", "websocket"},
               {":scheme", "http"},
               {":authority", "localhost:#{context.port}"},
               {":path", "/chat?room=1"},
               {"user-agent", HTTP.user_agent()},
               {"sec-websocket-version", "13"},
               {"sec-websocket-protocol", "a, b"},
               {"sec-websocket-extensions", Deflate.offer()},
               {"pragma", "no-cache"},
               {"cache-control", "no-cache"}
             ]

      assert WebSocket.ready_state(socket) == WebSocket.connecting()
      Server.head(context.server, 1, [{":status", "200"}, {"sec-websocket-protocol", "b"}])
      assert_receive {:event, "open", _open}, 5_000
      assert WebSocket.protocol(socket) == "b"
      assert WebSocket.extensions(socket) == ""

      server_frame(context, 0x1, "down")
      assert_receive {:event, "message", %{data: "down", origin: origin}}, 5_000
      assert origin == "ws://localhost:#{context.port}"
      WebSocket.send(socket, "up")
      assert client_frame(1) == {0x1, "up"}
    end

    test "[:http1, :http2] uses HTTP/1.1 when the origin has no shared HTTP/2 connection" do
      use_protocols([:http1, :http2])
      context = start()
      _socket = WebSocket.new(context.url) |> listen()
      {conn, head} = http1_request()
      :ok = :gen_tcp.send(conn, WebSocketServer.response(head))
      assert_receive {:event, "open", _open}, 5_000
      assert Multiplex.lookup(context.origin) == nil
    end

    test "[:http1, :http2] opens a tunnel on the shared HTTP/2 connection of the origin" do
      use_protocols([:http1, :http2])
      context = start()
      mux = mux(context)
      Server.ping(context.server)

      socket = open(context)
      state = :sys.get_state(mux)
      assert [%{kind: :tunnel, pid: owner}] = Map.values(state.entries)
      assert owner == socket.address
      server_frame(context, 0x1, "mixed")
      assert_receive {:event, "message", %{data: "mixed"}}, 5_000
    end

    test "the setting :proxy applies to the connection of the tunnel" do
      context = start()
      authority = "origin.test:#{context.port}"
      proxy = TestProxy.start(routes: %{authority => {{127, 0, 0, 1}, context.port}})
      set_env(:proxy, http: proxy.url, https: "http://127.0.0.1:1")

      _socket = WebSocket.new("ws://#{authority}/chat") |> listen()
      fields = connect_fields(1)
      assert {":authority", authority} in fields
      assert [connect] = TestProxy.heads(proxy)
      assert connect =~ ~r"\ACONNECT origin\.test:\d+ HTTP/1\.1\r\n"
      Server.head(context.server, 1, [{":status", "200"}])
      assert_receive {:event, "open", _open}, 5_000
      assert is_pid(Multiplex.lookup({:http, "origin.test", context.port}))
    end
  end

  describe "a server with no extended CONNECT" do
    test "SETTINGS_ENABLE_CONNECT_PROTOCOL 0 gives HTTP/1.1 on a new connection" do
      context = start([enable_connect_protocol: false], connections: 2)
      socket = WebSocket.new(context.url, "a") |> listen()
      {conn, head} = http1_request()
      assert head =~ ~r"\AGET /chat HTTP/1\.1\r\n"
      assert WebSocketServer.header(head, "sec-websocket-protocol") == "a"
      assert WebSocketServer.header(head, "upgrade") == "websocket"

      :ok =
        :gen_tcp.send(conn, [
          WebSocketServer.response(head, [{"Sec-WebSocket-Protocol", "a"}]),
          WebSocketServer.frame(0x1, "fallback")
        ])

      assert_receive {:event, "open", _open}, 5_000
      assert_receive {:event, "message", %{data: "fallback"}}, 5_000
      assert WebSocket.protocol(socket) == "a"

      # The HTTP/2 connection got no request.
      Server.ping(context.server)
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
      assert_no_tunnel(context)
    end
  end

  describe "the handshake" do
    test "the time limit of the response fails the connection, and resets the stream" do
      set_env(:receive_timeout, 50)
      context = start()
      _socket = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(1)
      assert_failed()
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
    end

    test "a status that is not 200 fails the connection, and resets the stream" do
      context = start()

      for {status, id} <- [{"403", 1}, {"201", 3}] do
        _socket = WebSocket.new(context.url) |> listen()
        _fields = connect_fields(id)
        Server.head(context.server, id, [{":status", status}])
        assert_failed()
        assert_receive {:frame, {:rst_stream, ^id, :cancel}}, 5_000
      end
    end

    test "a subprotocol that the client did not offer fails the connection" do
      context = start()
      _socket = WebSocket.new(context.url, "a") |> listen()
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "200"}, {"sec-websocket-protocol", "b"}])
      assert_failed()
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
    end

    test "a reset of the stream fails the connection, with no new tunnel" do
      context = start()
      _socket = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(1)
      Server.frames(context.server, [{:rst_stream, 1, :internal_error}])
      assert_failed()
      Server.settle(context.server, context.port, [])
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
      assert_no_tunnel(context)
    end

    test "a refused stream gets one new tunnel" do
      context = start()
      socket = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(1)
      Server.frames(context.server, [{:rst_stream, 1, :refused_stream}])
      fields = connect_fields(3)
      assert {":protocol", "websocket"} in fields
      Server.head(context.server, 3, [{":status", "200"}])
      assert_receive {:event, "open", _open}, 5_000
      Server.frames(context.server, Server.data(3, WebSocketServer.frame(0x1, "again"), false))
      assert_receive {:event, "message", %{data: "again"}}, 5_000
      WebSocket.send(socket, "up")
      assert client_frame(3) == {0x1, "up"}
    end

    test "a second refusal fails the connection" do
      context = start()
      _socket = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(1)
      Server.frames(context.server, [{:rst_stream, 1, :refused_stream}])
      _fields = connect_fields(3)
      Server.frames(context.server, [{:rst_stream, 3, :refused_stream}])
      assert_failed()
      Server.settle(context.server, context.port, [])
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
      assert_no_tunnel(context)
    end

    test "a GOAWAY on a new connection gives a new tunnel on a new connection" do
      context = start(@connect, connections: 2)
      socket = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(1)
      first = mux(context)
      Server.frames(context.server, [{:goaway, 0, :no_error, ""}])
      new_connection()

      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "200"}])
      assert_receive {:event, "open", _open}, 5_000
      assert mux(context) != first
      WebSocket.send(socket, "new")
      assert client_frame(1) == {0x1, "new"}
    end

    test "a GOAWAY after an open tunnel gives the next tunnel a new connection" do
      context = start(@connect, connections: 2)
      first = open(context)
      second = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(3)

      # The server did not process the stream 3: it is `:unprocessed`. The
      # new connection starts when the first connection closed.
      Server.frames(context.server, [{:goaway, 1, :no_error, ""}])
      WebSocket.close(first)
      assert client_frame(1) == {0x8, ""}
      server_frame(context, 0x8, <<1000::16>>, true)
      assert_receive {:event, "close", %{target: ^first, was_clean: true}}, 5_000
      new_connection()

      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "200"}])
      assert_receive {:event, "open", %{target: ^second}}, 5_000
      WebSocket.send(second, "next")
      assert client_frame(1) == {0x1, "next"}
    end

    test "[:http1, :http2]: the new attempt uses HTTP/1.1 when the connection went away" do
      use_protocols([:http1, :http2])
      context = start(@connect, connections: 2)
      _mux = mux(context)
      Server.ping(context.server)
      _socket = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(1)
      Server.frames(context.server, [{:goaway, 0, :no_error, ""}])

      {conn, head} = http1_request()
      :ok = :gen_tcp.send(conn, WebSocketServer.response(head))
      assert_receive {:event, "open", _open}, 5_000
    end
  end

  describe "a bad port" do
    test "fails the connection with no tunnel and no connect" do
      {listener, port} = WebSocketServer.bad_port_listener()
      socket = WebSocket.new("ws://127.0.0.1:#{port}/chat") |> listen()
      ref = Process.monitor(socket.address)

      # The failure comes at once: the events can come before `listen/1`
      # adds the listeners.
      if WebSocket.ready_state(socket) == WebSocket.connecting(), do: assert_failed()
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
      assert WebSocket.ready_state(socket) == WebSocket.closed()
      assert Multiplex.lookup({:http, "127.0.0.1", port}) == nil
      assert :gen_tcp.accept(listener, 0) == {:error, :timeout}
    end

    test "the connector gives the error :bad_port, also for [:http1, :http2]" do
      for protocols <- [[:http2], [:http1, :http2], [:http1]] do
        set_env(:http_protocols, protocols)
        conn = Connection.start(Handshake.url!("wss://localhost:10080/"), [])
        assert %{ref: ref, socket: nil} = conn
        assert_receive {^ref, {:error, :bad_port}}, 5_000
        :ok = Connection.close(conn)
      end
    end
  end

  describe "the credentials of the URL" do
    test "a 401 gives one new tunnel with Authorization" do
      context = start()
      socket = WebSocket.new(credentials_url(context)) |> listen()
      unauthorized(context, 1)

      fields = connect_fields(3)
      assert {":authority", "localhost:#{context.port}"} in fields
      assert List.last(fields) == @authorization
      Server.head(context.server, 3, [{":status", "200"}])
      assert_receive {:event, "open", _open}, 5_000
      WebSocket.send(socket, "up")
      assert client_frame(3) == {0x1, "up"}
    end

    test "the user and the password are percent-decoded" do
      context = start()
      _socket = WebSocket.new(credentials_url(context, "us%40er:p%3Ass")) |> listen()
      unauthorized(context, 1)
      fields = connect_fields(3)
      assert {"authorization", "Basic " <> Base.encode64("us@er:p:ss")} in fields
    end

    test "a second 401 fails the connection, with no third tunnel" do
      context = start()
      _socket = WebSocket.new(credentials_url(context)) |> listen()
      unauthorized(context, 1)
      assert @authorization in connect_fields(3)
      Server.head(context.server, 3, [{":status", "401"}])
      assert_failed()
      assert_receive {:frame, {:rst_stream, 3, :cancel}}, 5_000
      Server.settle(context.server, context.port, [])
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
      assert_no_tunnel(context)
    end

    test "a 401 for a URL with no credentials fails the connection, with no new tunnel" do
      context = start()
      _socket = WebSocket.new(context.url) |> listen()
      unauthorized(context, 1)
      assert_failed()
      Server.settle(context.server, context.port, [])
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
    end

    test "the new tunnel keeps the timer and the number of attempts" do
      context = start()
      conn = Connection.start(Handshake.url!(credentials_url(context)), [])
      _fields = connect_fields(1)
      timer = conn.timer
      assert is_reference(timer)
      tag = conn.tunnel.tag
      Server.head(context.server, 1, [{":status", "401"}])
      assert_receive {^tag, {:response, 401, _headers} = message}, 5_000

      assert {:unknown, conn} = Connection.event(conn, {tag, message})
      assert conn.timer == timer
      assert conn.attempts == 1
      assert conn.authentication
      assert @authorization in connect_fields(3)
      :ok = Connection.close(conn)
      assert_receive {:frame, {:rst_stream, 3, :cancel}}, 5_000
    end

    test "a refused stream after the 401 keeps Authorization in the new attempt" do
      context = start()
      _socket = WebSocket.new(credentials_url(context)) |> listen()
      unauthorized(context, 1)
      assert @authorization in connect_fields(3)
      Server.frames(context.server, [{:rst_stream, 3, :refused_stream}])
      assert @authorization in connect_fields(5)
      Server.head(context.server, 5, [{":status", "200"}])
      assert_receive {:event, "open", _open}, 5_000
    end

    test "a 401 after a refused stream gives the authentication fetch" do
      context = start()
      _socket = WebSocket.new(credentials_url(context)) |> listen()
      _fields = connect_fields(1)
      Server.frames(context.server, [{:rst_stream, 1, :refused_stream}])
      unauthorized(context, 3)
      assert @authorization in connect_fields(5)
      Server.head(context.server, 5, [{":status", "200"}])
      assert_receive {:event, "open", _open}, 5_000
    end

    test "[:http1, :http2]: HTTP/1.1 after the 401 has Authorization" do
      use_protocols([:http1, :http2])
      context = start(@connect, connections: 2)
      _mux = mux(context)
      Server.ping(context.server)
      _socket = WebSocket.new(credentials_url(context)) |> listen()
      _fields = connect_fields(1)

      # The connection goes away before the 401: the new request uses
      # HTTP/1.1.
      Server.frames(context.server, [{:goaway, 1, :no_error, ""}])
      Server.head(context.server, 1, [{":status", "401"}])
      {conn, head} = http1_request()
      assert WebSocketServer.header(head, "authorization") == "Basic Zm9vOmJhcg=="
      :ok = :gen_tcp.send(conn, WebSocketServer.response(head))
      assert_receive {:event, "open", _open}, 5_000
    end
  end

  describe "the stop of the process of the connection" do
    test "before the response gives one new tunnel, and a second stop fails" do
      context = start()
      conn = Connection.start(Handshake.url!(context.url), [])
      _fields = connect_fields(1)

      timer = conn.timer
      assert is_reference(timer)
      down = {:DOWN, conn.tunnel.tag, :process, conn.tunnel.pid, :noproc}
      assert {:unknown, conn} = Connection.event(conn, down)
      assert conn.attempts == 2
      # The new attempt keeps the timer of the response.
      assert conn.timer == timer
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      _fields = connect_fields(3)

      down = {:DOWN, conn.tunnel.tag, :process, conn.tunnel.pid, :normal}
      assert {{:error, {:down, :normal}}, conn} = Connection.event(conn, down)
      :ok = Connection.close(conn)
      assert_receive {:frame, {:rst_stream, 3, :cancel}}, 5_000
    end

    test "after the response fails the connection" do
      context = start()
      conn = Connection.start(Handshake.url!(context.url), [])
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "200"}])
      tag = conn.tunnel.tag
      assert_receive {^tag, message}, 5_000
      assert {{:open, result}, conn} = Connection.event(conn, {tag, message})
      assert result == %{protocol: "", extensions: nil, rest: ""}

      down = {:DOWN, tag, :process, conn.tunnel.pid, :normal}
      assert {{:error, {:down, :normal}}, conn} = Connection.event(conn, down)
      assert conn.attempts == 1
      :ok = Connection.close(conn)
      assert_receive {:frame, {:data, 1, "", true, _padding}}, 5_000
    end

    test "has no timer of the response when the two time limits are :infinity" do
      set_env(:receive_timeout, :infinity)
      set_env(:headers_timeout, :infinity)
      context = start()
      conn = Connection.start(Handshake.url!(context.url), [])
      assert conn.timer == nil
      _fields = connect_fields(1)
      :ok = Connection.close(conn)
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
    end

    # The shorter setting gives the timer and the reason of the error. An
    # interim response gives no message of the tunnel: the timer stays.
    test "the timer has the time and the reason of the shorter setting" do
      for {receive_timeout, headers_timeout, reason} <- [
            {:infinity, 100, :headers_timeout},
            {60_000, 100, :headers_timeout},
            {100, 60_000, :timeout},
            {100, :infinity, :timeout}
          ] do
        set_env(:receive_timeout, receive_timeout)
        set_env(:headers_timeout, headers_timeout)
        # Each server is a new connection, with a new decoder.
        Process.delete(:decoder)
        context = start()
        conn = Connection.start(Handshake.url!(context.url), [])
        _fields = connect_fields(1)
        timer = conn.timer
        tag = conn.tunnel.tag
        Server.head(context.server, 1, [{":status", "103"}])
        Server.ping(context.server)
        _state = :sys.get_state(mux(context))

        assert_receive {:timeout, ^timer, {Connection, ^reason} = message}, 5_000
        refute_received {^tag, _message}
        assert {{:error, ^reason}, conn} = Connection.event(conn, {:timeout, timer, message})
        assert conn.timer == nil
        :ok = Connection.close(conn)
        assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
        Server.stop(context.server)
      end
    end

    test "the time limit of the response head fails the connection after an interim response" do
      set_env(:receive_timeout, :infinity)
      set_env(:headers_timeout, 100)
      context = start()
      _socket = WebSocket.new(context.url) |> listen()
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "103"}])
      assert_failed()
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
    end

    test "a message of an old tunnel has no meaning" do
      context = start()
      conn = Connection.start(Handshake.url!(context.url), [])
      _fields = connect_fields(1)
      old = conn.tunnel.tag
      down = {:DOWN, old, :process, conn.tunnel.pid, :noproc}
      assert {:unknown, conn} = Connection.event(conn, down)
      assert {:unknown, ^conn} = Connection.event(conn, {old, {:response, 200, []}})
      :ok = Connection.close(conn)
    end
  end

  describe "an open tunnel" do
    test "carries the messages, the pings, and the pongs" do
      context = start()
      socket = open(context)
      server_frame(context, 0x1, "text")
      assert_receive {:event, "message", %{data: "text"}}, 5_000
      server_frame(context, 0x9, "ping")
      assert client_frame(1) == {0xA, "ping"}
      WebSocket.send(socket, "a")
      WebSocket.send(socket, "b")
      assert client_frame(1) == {0x1, "a"}
      assert client_frame(1) == {0x1, "b"}
    end

    test "uses permessage-deflate" do
      context = start()
      socket = open(context, [{"sec-websocket-extensions", "permessage-deflate"}])
      assert WebSocket.extensions(socket) == "permessage-deflate"
      bytes = WebSocketServer.frame(0x1, WebSocketServer.deflate("packed"), rsv: 4)
      Server.frames(context.server, Server.data(1, bytes, false))
      assert_receive {:event, "message", %{data: "packed"}}, 5_000
    end

    test "bufferedAmount counts the bytes until the connection sent them" do
      context = start()
      socket = open(context)
      payload = :binary.copy("b", 100_000)
      WebSocket.send(socket, payload)
      WebSocket.send(socket, "c")

      # The windows of the server have 65,535 bytes: the rest waits.
      settle(context, socket.address)
      assert WebSocket.buffered_amount(socket) == 100_001

      # The windows for the first frame only: it has 14 bytes of head.
      more = 100_014 - 65_535
      Server.frames(context.server, [{:window_update, 0, more}, {:window_update, 1, more}])
      assert client_frame(1) == {0x1, payload}
      settle(context, socket.address)
      assert WebSocket.buffered_amount(socket) == 1

      Server.frames(context.server, [{:window_update, 0, 7}, {:window_update, 1, 7}])
      assert client_frame(1) == {0x1, "c"}
      settle(context, socket.address)
      assert WebSocket.buffered_amount(socket) == 0
    end

    test "the reads give the credit of the stream to the server" do
      context = start()
      socket = open(context)
      # The first window of the connection of the client.
      assert_received {:frame, {:window_update, 0, _increment}}

      Server.frames(context.server, [
        {:window_update, 0, 2_000_000},
        {:window_update, 1, 2_000_000}
      ])

      # 5 MiB: more than the window of the stream.
      message = :binary.copy("m", 1_048_576)
      bytes = :binary.copy(WebSocketServer.frame(0x1, message), 5)
      Server.send_body(context.server, Server.windows(), 1, bytes, false)
      for _index <- 1..5, do: assert_receive({:event, "message", %{data: ^message}}, 10_000)

      WebSocket.send(socket, message)
      assert client_frame(1) == {0x1, message}
    end

    test "a WebSocketStream with no reads holds one window of the stream" do
      context = start()
      stream = WebSocketStream.new(context.url)
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "200"}])
      assert {:fulfilled, info} = Web.Promise.wait(stream.opened)

      # Four frames of 1 MiB: the window of the stream.
      message = :binary.copy("w", 1_048_566)
      frame = WebSocketServer.frame(0x2, message)
      assert byte_size(frame) == 1_048_576
      Server.frames(context.server, Server.data(1, :binary.copy(frame, 4), false))
      settle(context, stream.address)
      assert :sys.get_state(mux(context)).conn.streams[1].receive_window == 0
      refute_received {:frame, {:window_update, 1, _increment}}

      reader = ReadableStream.get_reader(info.readable)

      for _index <- 1..4 do
        assert %{value: value, done: false} = Web.await(Reader.read(reader))
        assert Web.Uint8Array.to_binary(value) == message
      end

      settle(context, stream.address)
      assert_received {:frame, {:window_update, 1, _increment}}
      assert :sys.get_state(mux(context)).conn.streams[1].receive_window == @window
    end

    test "a GOAWAY of the server does not stop the tunnel" do
      context = start()
      socket = open(context)
      Server.frames(context.server, [{:goaway, 1, :no_error, ""}])
      server_frame(context, 0x1, "still")
      assert_receive {:event, "message", %{data: "still"}}, 5_000
      assert Multiplex.lookup(context.origin) == nil
      WebSocket.send(socket, "here")
      assert client_frame(1) == {0x1, "here"}

      WebSocket.close(socket)
      assert client_frame(1) == {0x8, ""}
      server_frame(context, 0x8, <<1000::16>>, true)
      assert_receive {:event, "close", %{was_clean: true, code: 1000}}, 5_000
      assert_receive {:frame, {:data, 1, "", true, _padding}}, 5_000
      assert_receive :client_closed, 5_000
    end

    test "an error of the protocol sends the close frame, then ends the tunnel" do
      context = start()
      _socket = open(context)
      # The opcode 0x3 is reserved.
      server_frame(context, 0x3, "")
      assert client_frame(1) == {0x8, <<1002::16>>}

      # The close comes when the close frame left, before the timer of the
      # engine (2 seconds).
      assert_receive {:event, "close", %{was_clean: false, code: 1006}}, 1_000
      assert_receive {:frame, {:data, 1, "", true, _padding}}, 5_000
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
    end

    test "a message larger than the limit fails the connection with 1009" do
      set_env(:web_socket_max_message_size, 10)
      context = start()
      _socket = open(context)
      server_frame(context, 0x1, "eleven char")
      assert client_frame(1) == {0x8, <<1009::16>>}
      assert_receive {:event, "close", %{was_clean: false, code: 1006}}, 5_000
      assert_receive {:frame, {:data, 1, "", true, _padding}}, 5_000
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
    end

    test "a write of a WebSocketStream completes when the connection sent the bytes" do
      context = start()
      stream = WebSocketStream.new(context.url)
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "200"}])
      assert {:fulfilled, info} = Web.Promise.wait(stream.opened)
      writer = WritableStream.get_writer(info.writable)

      # The windows of the server have 65,535 bytes: the write waits.
      payload = :binary.copy("s", 100_000)
      write = Writer.write(writer, payload)
      settle(context, stream.address)
      assert Web.Promise.peek(write) == :pending
      Server.frames(context.server, [{:window_update, 0, 100_000}, {:window_update, 1, 100_000}])
      assert client_frame(1) == {0x1, payload}
      assert Web.await(write) == :ok
    end

    test "a reset of the stream closes the connection with 1006" do
      context = start()
      _socket = open(context)
      Server.frames(context.server, [{:rst_stream, 1, :internal_error}])
      assert_receive {:event, "close", %{was_clean: false, code: 1006}}, 5_000
    end
  end

  describe "the closing handshake" do
    test "of the client ends the stream with no reset" do
      context = start()
      socket = open(context)
      ref = Process.monitor(socket.address)
      WebSocket.close(socket, 1000, "bye")
      assert client_frame(1) == {0x8, <<1000::16, "bye">>}
      server_frame(context, 0x8, <<1000::16>>, true)
      assert_receive {:event, "close", %{was_clean: true, code: 1000}}, 5_000
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 5_000
      assert_receive {:frame, {:data, 1, "", true, _padding}}, 5_000
      Server.ping(context.server)
      refute_received {:frame, {:rst_stream, 1, _code}}
      assert_no_tunnel(context)
    end

    test "of the server ends the stream with no reset" do
      context = start()
      socket = open(context)
      ref = Signals.monitor(socket.address)
      server_frame(context, 0x8, <<1001::16, "away">>)
      assert client_frame(1) == {0x8, <<1001::16>>}
      Server.frames(context.server, [{:data, 1, "", true, nil}])
      assert_receive {:event, "close", %{was_clean: true, code: 1001, reason: "away"}}, 5_000
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 5_000
      assert_receive {:frame, {:data, 1, "", true, _padding}}, 5_000
      Server.ping(context.server)
      refute_received {:frame, {:rst_stream, 1, _code}}
      assert_no_tunnel(context)
    end
  end

  describe "the holder" do
    test "a stop during the handshake resets the stream" do
      context = start()
      {holder, socket} = holder(context.url)
      _fields = connect_fields(1)
      ref = Signals.monitor(socket.address)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 5_000
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "a stop of an open socket starts the closing handshake" do
      context = start()
      {holder, socket} = holder(context.url)
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "200"}])
      settle(context, socket.address)
      assert WebSocket.ready_state(socket) == WebSocket.open()

      ref = Signals.monitor(socket.address)
      send(holder, :stop)
      assert client_frame(1) == {0x8, ""}
      server_frame(context, 0x8, <<1000::16>>, true)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 5_000
      assert_receive {:frame, {:data, 1, "", true, _padding}}, 5_000
      Server.ping(context.server)
      refute_received {:frame, {:rst_stream, 1, _code}}
    end
  end
end
