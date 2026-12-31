defmodule Web.WebSocketServerTest do
  # A WebSocket that a handler accepts: `Web.WebSocket.new/2` and
  # `Web.WebSocketStream.new/2` with the request of the handler. See
  # `tla/WebSocketServer.tla`. `Web.Test.WebSock` is the process of the
  # connection: a test controls each step of it. The last tests use Bandit
  # and the WebSocket client of the library.
  #
  # The tests change settings of the application, thus they do not run at the
  # same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  import ExUnit.CaptureLog

  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Server
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.BanditServer
  alias Web.Test.PlugAdapter
  alias Web.Test.Poll
  alias Web.Test.Processes
  alias Web.Test.WebSock
  alias Web.WritableStreamDefaultWriter, as: Writer

  @key Base.encode64("0123456789abcdef")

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

  # Sends each event of the socket to the test, as `{:event, type, event}`.
  defp listen(socket, test) do
    for type <- ["open", "message", "error", "close"] do
      WebSocket.add_event_listener(socket, type, &send(test, {:event, type, &1}))
    end

    socket
  end

  # A handler that accepts a socket with the listeners of `listen/2`, and
  # sends the test the socket, the engine, and its own process.
  defp accept(protocols \\ []) do
    test = self()

    fn request, _event ->
      socket = request |> WebSocket.new(protocols) |> listen(test)
      send(test, {:handler, self(), socket, request})
      socket
    end
  end

  # A handler that accepts a stream.
  defp accept_stream(options \\ []) do
    test = self()

    fn request, _event ->
      stream = WebSocketStream.new(request, options)
      send(test, {:handler, self(), stream, request})
      stream
    end
  end

  # An open connection of `handler`.
  defp open(handler) do
    sock = WebSock.start(handler)
    assert_receive {:sock, ^sock, {:conn, conn}}
    assert conn.state == :upgraded
    assert conn.halted
    assert_receive {:handler, h, socket, request}
    WebSock.open(sock)

    %{
      sock: sock,
      socket: socket,
      request: request,
      conn: conn,
      h: h,
      monitors: Enum.map([sock, h, socket.address], &Process.monitor/1)
    }
  end

  # Waits until the engine knows that the connection is open.
  defp await_open(%{socket: %WebSocketStream{} = stream}), do: await(stream.opened)
  defp await_open(_state), do: assert_receive({:event, "open", _event})

  # Each process of the connection stopped: C, H, and the engine.
  defp assert_ended(%{monitors: monitors}) do
    for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})
  end

  # The response to a request that is refused, with `handler`.
  defp refused(handler, options) do
    sock = WebSock.start(handler, options)
    assert_receive {:sock, ^sock, {:conn, conn}}
    assert conn.halted
    assert conn.state == :sent
    {conn.status, Map.new(conn.resp_headers), conn.resp_body}
  end

  # The error that the constructor raised in the handler.
  defp constructor_error(options, protocols \\ []) do
    test = self()

    handler = fn request, _event ->
      send(test, {:error, catch_error(WebSocket.new(request, protocols))})
      Response.new("rescued")
    end

    sock = WebSock.start(handler, options)
    assert_receive {:sock, ^sock, {:conn, %{status: 200, resp_body: "rescued"}}}
    assert_received {:error, error}
    error
  end

  # ---------------------------------------------------------------------------
  # The opening handshake
  # ---------------------------------------------------------------------------

  describe "the opening handshake" do
    test "a socket of the request opens with the response 101" do
      %{sock: sock, socket: socket, conn: conn, request: request} = open(accept())

      assert_receive {:event, "open", %Web.Event{type: "open", is_trusted: true}}
      assert WebSocket.ready_state(socket) == WebSocket.open()
      assert WebSocket.url(socket) == "ws://app.example/chat"
      assert WebSocket.protocol(socket) == ""
      assert WebSocket.extensions(socket) == ""
      assert Plug.Conn.get_resp_header(conn, "sec-websocket-protocol") == []
      refute AbortSignal.aborted?(request.signal)
      assert Process.alive?(sock)
    end

    test "the socket is CONNECTING until the server sent the response" do
      sock = WebSock.start(accept())
      assert_receive {:sock, ^sock, {:conn, _conn}}
      assert_receive {:handler, _pid, socket, _request}
      assert WebSocket.ready_state(socket) == WebSocket.connecting()
      refute_received {:event, _type, _event}
      WebSock.open(sock)
      assert_receive {:event, "open", _event}
    end

    test "the subprotocol is the first one of the client that the handler has" do
      for {offered, supported, protocol} <- [
            {"b, a", ["a", "b"], "b"},
            {" ,x,\ta ,", ["a"], "a"},
            {"A", ["a"], ""},
            {"x", ["a"], ""},
            {"a", [], ""},
            {nil, ["a"], ""}
          ] do
        sock = WebSock.start(accept(supported), headers: [{"sec-websocket-protocol", offered}])
        assert_receive {:sock, ^sock, {:conn, conn}}
        assert_receive {:handler, _pid, socket, _request}
        WebSock.open(sock)
        assert_receive {:event, "open", _event}
        assert WebSocket.protocol(socket) == protocol

        assert Plug.Conn.get_resp_header(conn, "sec-websocket-protocol") ==
                 if(protocol == "", do: [], else: [protocol])
      end
    end

    test "the subprotocols of the handler have the checks of the constructor" do
      assert %DOMException{name: "SyntaxError"} = constructor_error([], ["a", "a"])
      assert %DOMException{name: "SyntaxError"} = constructor_error([], ["a b"])
      assert %Web.TypeError{} = constructor_error([], :a)
    end

    test "a request that does not ask for a WebSocket gets the status 426" do
      for options <- [
            [headers: [{"upgrade", nil}]],
            [headers: [{"upgrade", "h2c"}]],
            [headers: [{"upgrade", "web socket"}]],
            [headers: [{"connection", nil}]],
            [headers: [{"connection", "keep-alive"}]],
            [conn: &%{&1 | method: "POST"}],
            [conn: &Plug.Test.put_http_protocol(&1, :"HTTP/1.0")],
            [conn: &Plug.Test.put_http_protocol(&1, :"HTTP/2")]
          ] do
        assert {426, headers, body} = refused(accept(), options)
        assert body =~ "does not ask for a WebSocket"
        assert %{"upgrade" => "websocket", "connection" => "Upgrade"} = headers
        assert headers["content-type"] == "text/plain; charset=utf-8"
        assert %Web.TypeError{message: ^body} = constructor_error(options)
      end
    end

    # RFC 6455, section 4.4.
    test "a different version of the protocol gets the status 426 with the version" do
      for version <- [nil, "8", "13, 13"] do
        options = [headers: [{"sec-websocket-version", version}]]
        assert {426, headers, _body} = refused(accept(), options)
        assert %{"sec-websocket-version" => "13", "upgrade" => "websocket"} = headers
      end
    end

    test "a bad key and a bad list of subprotocols get the status 400" do
      for {name, value} <- [
            {"sec-websocket-key", nil},
            {"sec-websocket-key", "not base64"},
            {"sec-websocket-key", Base.encode64("short")},
            {"sec-websocket-key", @key <> ", " <> @key},
            {"sec-websocket-protocol", "a b"}
          ] do
        assert {400, _headers, body} = refused(accept(), headers: [{name, value}])
        assert String.downcase(body) =~ name
      end
    end

    test "the case of the fields has no effect" do
      sock =
        WebSock.start(accept(), headers: [{"connection", "UPGRADE"}, {"upgrade", "WebSocket"}])

      assert_receive {:sock, ^sock, {:conn, %{state: :upgraded}}}
    end

    test "a request that did not come from a server is a TypeError" do
      request = Request.new("https://app.example/chat")

      for fun <- [&WebSocket.new/1, &WebSocketStream.new/1] do
        assert_raise Web.TypeError, ~r/did not come from a server/, fn -> fun.(request) end
      end
    end

    test "a clone, and a request that is made from the request, make a socket" do
      test = self()

      for copy <- [&Request.clone/1, &Request.new/1, &Request.new(&1, headers: &1.headers)] do
        handler = fn request, _event ->
          request = copy.(request)
          request = if is_tuple(request), do: elem(request, 1), else: request
          request |> WebSocket.new() |> listen(test)
        end

        sock = WebSock.start(handler)
        assert_receive {:sock, ^sock, {:conn, %{state: :upgraded}}}
        WebSock.open(sock)
        assert_receive {:event, "open", _event}
      end
    end

    test "a promise of a socket is a response also" do
      test = self()

      handler = fn request, _event ->
        Promise.new(fn resolve, _reject -> resolve.(listen(WebSocket.new(request), test)) end)
      end

      sock = WebSock.start(handler)
      assert_receive {:sock, ^sock, {:conn, %{state: :upgraded}}}
      WebSock.open(sock)
      assert_receive {:event, "open", _event}
    end
  end

  # ---------------------------------------------------------------------------
  # The origin
  # ---------------------------------------------------------------------------

  describe "the origin of the page" do
    defp permitted?(url, origin, options \\ []) do
      handler = [handler: accept()] ++ options
      sock = WebSock.start(handler, url: url, headers: [{"origin", origin}])
      assert_receive {:sock, ^sock, {:conn, conn}}

      case conn do
        %{state: :upgraded} ->
          true

        %{status: 403, resp_body: body} ->
          assert body == "The origin of the page is not permitted."
          false
      end
    end

    test "the origin has the host and the port of the request" do
      for {url, origin, result} <- [
            {"http://app.example/", nil, true},
            {"http://app.example/", "http://app.example", true},
            {"https://app.example/", "https://app.example", true},
            {"http://app.example:4000/", "http://app.example:4000", true},
            {"http://[::1]:4000/", "http://[::1]:4000", true},
            # A proxy ends the TLS connection.
            {"http://app.example/", "https://app.example", true},
            {"http://app.example:443/", "https://app.example", true},
            {"http://app.example:8443/", "https://app.example:8443", true},
            # A page that a person in the network can change.
            {"https://app.example/", "http://app.example", false},
            {"http://app.example/", "https://evil.example", false},
            {"http://app.example/", "https://app.example.evil.example", false},
            {"http://app.example/", "https://sub.app.example", false},
            {"http://app.example/", "http://app.example:8080", false},
            {"http://app.example:8080/", "https://app.example", false},
            {"http://app.example/", "https://app.example:8443", false},
            {"http://app.example/", "null", false},
            {"http://app.example/", "", false},
            # Not the serialized form of an origin.
            {"http://app.example/", "http://app.example/", false},
            {"http://app.example/", "http://APP.example", false},
            {"http://app.example/", "http://user@app.example", false},
            {"http://app.example/", "http://app.example, http://app.example", false}
          ] do
        assert {url, origin, permitted?(url, origin)} == {url, origin, result}
      end
    end

    test "the setting web_socket_origins permits more origins" do
      set_env(:web_socket_origins, ["https://other.example", "null"])
      assert permitted?("http://app.example/", "https://other.example")
      assert permitted?("http://app.example/", "null")
      assert permitted?("http://app.example/", "http://app.example")
      refute permitted?("http://app.example/", "http://other.example")

      set_env(:web_socket_origins, :all)
      assert permitted?("http://app.example/", "https://evil.example")
    end

    test "a setting that is not a list of origins raises" do
      for value <- [
            nil,
            "https://a.example",
            ["https://a.example/"],
            ["a.example"],
            [:all],
            ["*"]
          ] do
        set_env(:web_socket_origins, value)
        assert %ArgumentError{message: message} = constructor_error([])
        assert message =~ ":web_socket_origins"
      end
    end

    test "a setting of the idle time that is not valid raises" do
      for value <- [0, -1, 1.5, nil] do
        set_env(:web_socket_idle_timeout, value)
        assert %ArgumentError{message: message} = constructor_error([])
        assert message =~ ":web_socket_idle_timeout"
      end
    end

    test "the constructor throws a SecurityError that tells the setting" do
      error = constructor_error(headers: [{"origin", "https://evil.example"}])
      assert %DOMException{name: "SecurityError", message: message} = error
      assert message =~ ":web_socket_origins"
      refute message =~ "evil"
    end
  end

  # ---------------------------------------------------------------------------
  # The options of the plug
  # ---------------------------------------------------------------------------

  describe "the options of the plug" do
    # The options that the server gets for a socket of `handler`.
    defp limits(handler) do
      %{sock: sock} = state = open(handler)
      assert_receive {:sock, ^sock, {:options, options}}
      await_open(state)
      WebSock.close(sock)
      assert_ended(state)
      {options[:timeout], options[:max_fragmented_message_size], options[:max_frame_size]}
    end

    test "each handler has its own idle time and largest message" do
      set_env(:web_socket_idle_timeout, 50_000)

      for accept <- [&accept/0, &accept_stream/0] do
        assert limits(accept.()) == {50_000, 67_108_864, 67_108_878}
        options = [web_socket_idle_timeout: 7_000, web_socket_max_message_size: 100]
        assert limits([handler: accept.()] ++ options) == {7_000, 100, 114}
        # An option has no effect on the other options.
        assert limits(handler: accept.(), web_socket_max_message_size: :infinity) ==
                 {50_000, 0, 0}
      end
    end

    # A plug can give options that `Web.init/1` did not examine.
    test "Web.call/2 takes the options of each request" do
      test = self()

      handler = fn request, _event ->
        send(test, {:error, catch_error(WebSocket.new(request))})
        Response.new("rescued")
      end

      for {key, value} <- [
            web_socket_idle_timeout: 0,
            web_socket_max_message_size: nil,
            web_socket_origins: ["https://a.example/"]
          ] do
        conn = Plug.Test.conn(:get, "http://app.example/chat")
        conn = Enum.reduce(WebSock.headers(), conn, &put_field/2)
        assert Web.call(conn, [{:handler, handler}, {key, value}]).resp_body == "rescued"
        assert_received {:error, %ArgumentError{message: message}}
        assert message =~ "The option #{inspect(key)} of the plug Web must be"
      end
    end

    defp put_field({name, value}, conn), do: Plug.Conn.put_req_header(conn, name, value)

    test "the origins of the option have precedence over the setting" do
      permitted? = &permitted?("http://app.example/", "https://other.example", &1)

      refute permitted?.([])
      assert permitted?.(web_socket_origins: ["https://other.example"])
      assert permitted?.(web_socket_origins: :all)
      set_env(:web_socket_origins, :all)
      assert permitted?.([])
      refute permitted?.(web_socket_origins: [])
    end
  end

  # ---------------------------------------------------------------------------
  # The response of the handler
  # ---------------------------------------------------------------------------

  describe "the response of the handler" do
    test "a socket of a different request, or of a client, is a TypeError" do
      sock = WebSock.start(accept())
      assert_receive {:handler, _pid, other, _request}
      client = WebSocket.new("ws://127.0.0.1:1/")

      for socket <- [other, client] do
        second = WebSock.start(fn _request, _event -> socket end)
        assert_receive {:sock, ^second, {:raised, %Web.TypeError{message: message}}}
        assert message =~ "not a WebSocket of this request"
      end

      # The first request is not changed.
      WebSock.open(sock)
      assert_receive {:event, "open", _event}
    end

    test "a socket that waits for the response of its own request is a TypeError" do
      test = self()

      handler = fn request, _event ->
        socket = request |> WebSocket.new() |> listen(test)
        send(test, {:made, self(), socket})
        receive do: (:continue -> socket)
      end

      sock = WebSock.start(handler)
      assert_receive {:made, h, other}
      second = WebSock.start(fn _request, _event -> other end)
      assert_receive {:sock, ^second, {:raised, %Web.TypeError{}}}

      send(h, :continue)
      assert_receive {:sock, ^sock, {:conn, %{state: :upgraded}}}
      WebSock.open(sock)
      assert_receive {:event, "open", _event}
    end

    test "a socket that the handler closed is a TypeError" do
      test = self()

      handler = fn request, _event ->
        socket = request |> WebSocket.new() |> listen(test)
        monitor = Process.monitor(socket.address)
        WebSocket.close(socket)
        assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
        socket
      end

      sock = WebSock.start(handler)
      assert_receive {:sock, ^sock, {:raised, %Web.TypeError{}}}
      assert_received {:event, "error", _event}
      assert_received {:event, "close", %{code: 1006, was_clean: false}}
    end

    test "a stream whose signal aborted is a TypeError" do
      for signal <- [AbortSignal.abort(:gone)] do
        sock = WebSock.start(accept_stream(signal: signal))
        assert_receive {:sock, ^sock, {:raised, %Web.TypeError{}}}
      end
    end

    test "a different response ends the socket with no event" do
      test = self()

      handler = fn request, _event ->
        socket = request |> WebSocket.new() |> listen(test)
        send(test, {:monitor, socket.address})
        Response.new("no", status: 403)
      end

      sock = WebSock.start(handler)
      assert_receive {:monitor, engine}
      monitor = Process.monitor(engine)
      assert_receive {:sock, ^sock, {:conn, %{status: 403}}}
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
      refute_received {:event, _type, _event}
    end

    test "a server that cannot do the upgrade gives a clear error, and the socket closes" do
      test = self()
      handler = fn request, _event -> request |> WebSocket.new() |> listen(test) end

      for {change, module, text} <- [
            {&PlugAdapter.conn(&1, []), Web.TypeError, "only with the server Bandit"},
            {&not_supported/1, ArgumentError, "not supported"}
          ] do
        sock = WebSock.start(handler, conn: change)
        assert_receive {:sock, ^sock, {:raised, error}}
        assert %{__struct__: ^module, message: message} = error
        assert message =~ text
        assert_receive {:event, "error", _event}
        assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      end
    end

    # Bandit with the option `websocket_options: [enabled: false]`.
    defp not_supported(conn) do
      Plug.Conn.register_before_send(conn, fn _conn ->
        raise ArgumentError, "upgrade to websocket not supported by Bandit.Adapter"
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # The messages
  # ---------------------------------------------------------------------------

  describe "the messages" do
    test "an event message for each message of the client" do
      %{sock: sock, socket: socket} = open(accept())
      WebSocket.binary_type(socket, "arraybuffer")
      WebSock.frame(sock, {"é", opcode: :text})
      WebSock.frame(sock, {<<0, 255>>, opcode: :binary})

      assert_receive {:event, "message", %Web.MessageEvent{data: "é", origin: origin}}
      assert origin == "ws://app.example"
      assert_receive {:event, "message", %Web.MessageEvent{data: %ArrayBuffer{} = data}}
      assert ArrayBuffer.data(data) == <<0, 255>>
    end

    test "send/2 gives the message to the server, and bufferedAmount goes to 0" do
      %{sock: sock, socket: socket} = open(accept())
      assert_receive {:event, "open", _event}
      WebSocket.send(socket, "text")
      WebSocket.send(socket, Uint8Array.from(<<1, 2>>))
      assert_receive {:sock, ^sock, {:push, {:text, "text"}}}
      assert_receive {:sock, ^sock, {:push, {:binary, <<1, 2>>}}}
      Poll.eventually(fn -> WebSocket.buffered_amount(socket) == 0 end)
    end

    test "a stream reads and writes the messages" do
      %{sock: sock, socket: stream} = open(accept_stream(protocols: ["a"]))
      %{readable: readable, writable: writable, protocol: ""} = await(stream.opened)
      reader = ReadableStream.get_reader(readable)
      writer = WritableStream.get_writer(writable)

      WebSock.frame(sock, {"one", opcode: :text})
      WebSock.frame(sock, {<<2>>, opcode: :binary})
      assert await(Reader.read(reader)) == %{value: "one", done: false}
      assert %{value: %Uint8Array{} = bytes, done: false} = await(Reader.read(reader))
      assert Uint8Array.to_binary(bytes) == <<2>>

      await(Writer.write(writer, "answer"))
      assert_receive {:sock, ^sock, {:push, {:text, "answer"}}}
      await(Writer.write(writer, Uint8Array.from(<<3>>)))
      assert_receive {:sock, ^sock, {:push, {:binary, <<3>>}}}
    end

    test "a message that is larger than the limit closes the connection with 1009" do
      set_env(:web_socket_max_message_size, 4)
      state = open(accept())
      %{sock: sock} = state
      WebSock.frame(sock, {"1234", opcode: :text})
      assert_receive {:event, "message", %{data: "1234"}}
      WebSock.frame(sock, {"12345", opcode: :text})
      assert_receive {:sock, ^sock, {:close, 1009}}
      WebSock.close(sock)
      assert_receive {:event, "error", _event}
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      assert_ended(state)

      # The server stops a larger frame at its header.
      assert_receive {:sock, ^sock, {:options, options}}
      assert options[:max_frame_size] == 18
      assert options[:max_fragmented_message_size] == 4
      assert options[:compress] == false
    end

    test "the limit :infinity gives the server no limit" do
      set_env(:web_socket_max_message_size, :infinity)
      set_env(:web_socket_idle_timeout, :infinity)
      %{sock: sock} = open(accept())
      assert_receive {:sock, ^sock, {:options, options}}
      assert options[:max_frame_size] == 0
      assert options[:max_fragmented_message_size] == 0
      assert options[:timeout] == :infinity
      WebSock.frame(sock, {"text", opcode: :text})
      assert_receive {:event, "message", %{data: "text"}}
    end
  end

  # ---------------------------------------------------------------------------
  # The backpressure: the callbacks in the test process
  # ---------------------------------------------------------------------------

  # The state of the callbacks: the test process is the process of the
  # connection, and the messages of the engine are in its mailbox before the
  # call. `engine` is a process that sends each message to the test.
  defp server(options \\ []) do
    test = self()
    engine = spawn_link(fn -> forward(test) end)

    upgrade =
      Map.merge(
        %{engine: engine, ref: make_ref(), limit: 100_000, idle_timeout: 60_000},
        Map.new(options)
      )

    {:ok, state} = Server.init(Server.new(upgrade, nil))
    ref = upgrade.ref
    assert_receive {:engine, {^ref, :open}}
    state
  end

  defp forward(test) do
    receive do
      message ->
        send(test, {:engine, message})
        forward(test)
    end
  end

  # A message for the state in the mailbox of the test process.
  defp mail(state, message), do: send(self(), {state.ref, message})

  # A write of the handler: the test gets `{tag, :ok}` when it is complete.
  defp write(state, bytes) do
    tag = make_ref()
    mail(state, {:send, {:binary, bytes}, {:reply, {self(), tag}}})
    tag
  end

  defp bytes(size), do: :binary.copy("a", size)

  describe "the callback handle_in/2" do
    test "returns at once when the queue has at most 64 KiB" do
      state = server()
      assert {:ok, state} = Server.handle_in({bytes(65_000), opcode: :binary}, state)
      refute_received {:engine, _message}

      # The engine gets one message for each read.
      ref = state.ref
      {:ok, state} = Server.handle_info({ref, :read}, state)
      assert_receive {:engine, {^ref, {:message, 2, _bytes}}}
      {:ok, state} = Server.handle_info({ref, :read}, state)
      {:ok, state} = Server.handle_in({"a", opcode: :text}, state)
      assert_receive {:engine, {^ref, {:message, 1, "a"}}}
      assert {:ok, %{size: 0}} = Server.handle_in({"b", opcode: :text}, state) |> put_size(ref)
      refute_received {:engine, _message}
    end

    # The queue is empty after one more read.
    defp put_size({:ok, state}, ref), do: Server.handle_info({ref, :read}, state)

    test "waits for a read of the engine when the queue has more" do
      state = server()
      ref = state.ref
      mail(state, :read)
      assert {:ok, state} = Server.handle_in({bytes(70_000), opcode: :binary}, state)
      assert state.size == 0
      assert_receive {:engine, {^ref, {:message, 2, _bytes}}}

      {:ok, state} = Server.handle_in({bytes(60_000), opcode: :binary}, state)
      {:ok, state} = Server.handle_in({"b", opcode: :binary}, state)
      mail(state, :read)
      assert {:ok, state} = Server.handle_in({bytes(60_000), opcode: :binary}, state)
      assert :queue.len(state.queue) == 2
    end

    test "holds the messages of the handler until a read" do
      state = server()
      first = write(state, "1")
      second = write(state, "2")
      mail(state, :read)

      assert {:push, messages, state} = Server.handle_in({bytes(70_000), opcode: :binary}, state)
      assert messages == [{:binary, "1"}, {:binary, "2"}]
      assert_received {^first, :ok}
      assert_received {^second, :ok}
      assert %{held: [], held_size: 0} = state
    end

    test "returns the messages of the handler after a short time" do
      state = server()
      done = write(state, "1")
      assert {:push, [binary: "1"], state} = Server.handle_in(large(), state)
      assert_received {^done, :ok}

      # Only the first message of a wait starts the time.
      write(state, "2")
      write(state, "3")
      assert {:push, [binary: "2", binary: "3"], _state} = Server.handle_in(large(), state)
    end

    defp large, do: {bytes(70_000), opcode: :binary}

    test "returns when the messages of the handler have more than 64 KiB" do
      state = server()
      ref = state.ref
      first = write(state, bytes(60_000))
      second = write(state, bytes(60_000))
      last = write(state, "last")
      assert {:push, [_first, _second], state} = Server.handle_in(large(), state)
      assert_received {^first, :ok}

      # The second message is complete after the server sent it.
      refute_received {^second, :ok}
      assert_received {^ref, {:sent, steps}}
      refute_received {^last, :ok}
      assert {:ok, state} = Server.handle_info({ref, {:sent, steps}}, state)
      assert_received {^second, :ok}

      # A wait also does these steps.
      third = make_ref()
      mail(state, {:sent, [{:reply, {self(), third}}]})
      mail(state, :read)
      assert {:push, [binary: "last"], _state} = Server.handle_in({"b", opcode: :text}, state)
      assert_received {^third, :ok}
    end

    test "returns after a time with no message of the engine, to see a lost connection" do
      state = server(idle_timeout: 2)
      assert {:ok, %{size: size}} = Server.handle_in(large(), state)
      assert size > 65_536
    end

    test "waits only for a read when the queue has two times the limit" do
      state = server(limit: 40_000)
      {:ok, state} = Server.handle_in({bytes(40_000), opcode: :binary}, state)
      big = write(state, bytes(70_000))
      mail(state, :read)

      # The queue of three messages is full: the large write does not end the
      # wait. The read makes a place.
      state = %{state | size: state.size + 40_000}
      assert {:push, [_big], state} = Server.handle_in({bytes(40_000), opcode: :binary}, state)
      refute_received {^big, :ok}
      assert_received {_ref, {:sent, [_step]}}
      assert :queue.len(state.queue) == 1
    end

    test "closes with 1008 when a full queue has no read in the idle time" do
      state = server(limit: 40_000, idle_timeout: 2)
      {:ok, state} = Server.handle_in({bytes(40_000), opcode: :binary}, state)
      write(state, "1")
      state = %{state | size: state.size + 40_000}

      assert {:stop, :normal, {1008, text}, state} =
               Server.handle_in({bytes(40_000), opcode: :binary}, state)

      assert text == "The server did not read the messages."
      assert %{code: 1008} = state
      assert :queue.is_empty(state.queue)
    end

    test "a close of the handler ends the wait, with the messages before it" do
      state = server(idle_timeout: :infinity, limit: :infinity)
      write(state, "1")
      write(state, "2")
      mail(state, {:close, {3000, "end"}})

      assert {:stop, :normal, {3000, "end"}, [binary: "1", binary: "2"], _state} =
               Server.handle_in(large(), state)
    end

    test "the stop of the engine ends the wait, and closes the connection" do
      for {reason, code} <- [normal: 1001, shutdown: 1001, killed: 1011] do
        state = server()
        send(self(), {:DOWN, state.monitor, :process, state.engine, reason})
        assert {:stop, :normal, ^code, _state} = Server.handle_in(large(), state)
        down = {:DOWN, state.monitor, :process, state.engine, reason}
        assert {:stop, :normal, ^code, _state} = Server.handle_info(down, state)
      end
    end

    test "a message larger than the limit stops the connection" do
      state = server(limit: 3)

      assert {:stop, :normal, 1009, %{code: 1009}} =
               Server.handle_in({"1234", opcode: :text}, state)

      assert {:ok, _state} = Server.handle_in({"123", opcode: :text}, state)
    end
  end

  describe "the pings" do
    test "two pings go in the idle time" do
      state = server(idle_timeout: 2)
      ref = state.ref
      assert_receive {^ref, :ping}
      assert {:push, {:ping, ""}, _state} = Server.handle_info({ref, :ping}, state)
      assert_receive {^ref, :ping}
    end

    test "no ping goes with the idle time :infinity" do
      state = server(idle_timeout: :infinity)
      assert {:ok, ^state} = Server.handle_info(:other, state)
      refute_received {_ref, :ping}
    end

    # The number of the full collections that `fun` starts in a new process.
    defp collections(fun) do
      test = self()

      pid =
        spawn_link(fn ->
          receive do: (:start -> fun.())
          send(test, {:done, self()})
          receive do: (:stop -> :ok)
        end)

      1 = :erlang.trace(pid, true, [:garbage_collection])
      send(pid, :start)
      assert_receive {:done, ^pid}
      marker = :erlang.trace_delivered(pid)
      assert_receive {:trace_delivered, ^pid, ^marker}
      send(pid, :stop)
      count(pid, 0)
    end

    defp count(pid, number) do
      receive do
        {:trace, ^pid, :gc_major_start, _info} -> count(pid, number + 1)
      after
        0 -> number
      end
    end

    test "only the first pong after a ping starts a collection" do
      state = server(idle_timeout: :infinity)
      {:push, _ping, pinged} = Server.handle_info({state.ref, :ping}, state)
      pong = {"", opcode: :pong}

      assert collections(fn -> {:ok, ^state} = Server.handle_control(pong, state) end) == 0

      assert collections(fn ->
               {:ok, ^state} = Server.handle_control(pong, pinged)
               {:ok, ^state} = Server.handle_control(pong, state)
             end) == 1

      # The server answers a ping of the client.
      ping = {"", opcode: :ping}
      assert collections(fn -> {:ok, ^pinged} = Server.handle_control(ping, pinged) end) == 0
    end
  end

  # ---------------------------------------------------------------------------
  # The end of the connection
  # ---------------------------------------------------------------------------

  describe "the end of the connection" do
    test "the close frame of the client is a clean close" do
      state = open(accept())
      WebSock.close(state.sock)
      assert_receive {:event, "close", event}
      assert %{code: 1005, reason: "", was_clean: true} = event
      refute_received {:event, "error", _event}
      assert WebSocket.ready_state(state.socket) == WebSocket.closed()
      assert_ended(state)
    end

    test "the client answers the close of the handler" do
      for {arguments, detail, code} <- [
            {[], {1000, ""}, 1000},
            {[3000, "end"], {3000, "end"}, 3000}
          ] do
        %{sock: sock, socket: socket} = state = open(accept())
        assert_receive {:event, "open", _event}
        WebSocket.send(socket, "last")
        apply(WebSocket, :close, [socket | arguments])
        assert WebSocket.ready_state(socket) == WebSocket.closing()
        WebSocket.send(socket, "not sent")
        assert_receive {:sock, ^sock, {:push, {:text, "last"}}}
        assert_receive {:sock, ^sock, {:close, ^detail}}
        refute_received {:event, "close", _event}
        WebSock.close(sock)
        assert_receive {:event, "close", %{code: ^code, was_clean: true}}
        assert_ended(state)
        refute_received {:sock, ^sock, {:push, _message}}
      end
    end

    test "a client that does not answer the close gets a limit" do
      set_env(:web_socket_idle_timeout, 20)
      %{sock: sock, socket: socket} = open(accept())
      assert_receive {:event, "open", _event}
      WebSocket.close(socket, 3000)
      assert_receive {:sock, ^sock, {:close, {3000, ""}}}
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      WebSock.lose(sock, :timeout)
    end

    test "a client gets 30 s for its close frame with the idle time :infinity" do
      set_env(:web_socket_idle_timeout, :infinity)
      %{sock: sock, socket: socket} = state = open(accept())
      assert_receive {:event, "open", _event}
      WebSocket.close(socket)
      assert_receive {:sock, ^sock, {:close, _detail}}
      %{timer: {timer, :closing}} = :sys.get_state(socket.address)
      assert Process.read_timer(timer) in 25_000..30_000
      # A message that the engine does not know has no effect.
      send(socket.address, :other)
      WebSock.close(sock)
      assert_receive {:event, "close", %{code: 1000, was_clean: true}}
      assert_ended(state)
    end

    test "a connection that ends with no close frame gives the code 1006" do
      for {reason, error?} <- [
            {{:error, :closed}, false},
            {:shutdown, false},
            {:timeout, true},
            {{:error, :econnreset}, true},
            {{:error, "Received unsupported RSV flags"}, true}
          ] do
        state = open(accept())
        assert_receive {:event, "open", _event}
        WebSock.lose(state.sock, reason)
        assert_receive {:event, "close", %{code: 1006, was_clean: false}}
        Poll.eventually(fn -> AbortSignal.aborted?(state.request.signal) end)
        assert_ended(state)
        if error?, do: assert_received({:event, "error", _event})
        refute_received {:event, "error", _event}
      end
    end

    test "the messages before the close frame come before the event close" do
      # The queue of the connection has the messages: the engine asks for
      # one message at a time.
      state = open(accept())
      for n <- 1..200, do: WebSock.frame(state.sock, {"#{n}", opcode: :text})
      WebSock.close(state.sock)
      assert_receive {:event, "close", _event}
      {:messages, messages} = Process.info(self(), :messages)
      texts = for {:event, "message", event} <- messages, do: event.data
      assert texts == Enum.map(1..200, &"#{&1}")
      assert_ended(state)
    end

    test "a stream keeps the messages before the close frame for its reader" do
      test = self()

      handler = fn request, event ->
        stream = WebSocketStream.new(request)
        {promise, resolve, _reject} = Promise.with_resolvers()
        ExtendableEvent.wait_until(event, promise)
        send(test, {:handler, self(), stream, request})
        send(test, {:resolve, resolve})
        stream
      end

      state = open(handler)
      assert_receive {:resolve, resolve}
      %{readable: readable} = await(state.socket.opened)
      for n <- 1..3, do: WebSock.frame(state.sock, {"#{n}", opcode: :text})
      WebSock.close(state.sock)
      assert %{close_code: 1005, reason: ""} = await(state.socket.closed)
      reader = ReadableStream.get_reader(readable)
      for n <- 1..3, do: assert(await(Reader.read(reader)) == %{value: "#{n}", done: false})
      assert await(Reader.read(reader)) == %{value: nil, done: true}
      resolve.(nil)
      assert_ended(state)
    end

    test "a lost connection rejects the streams and the promise closed" do
      state = open(accept_stream())
      %{readable: readable} = await(state.socket.opened)
      WebSock.lose(state.sock, {:error, :closed})
      assert {:rejected, %WebSocketError{close_code: 1006}} = Promise.wait(state.socket.closed)
      reader = ReadableStream.get_reader(readable)
      assert {:rejected, %WebSocketError{}} = Promise.wait(Reader.read(reader))
      assert_ended(state)
    end

    test "close/2 of a stream sends the code" do
      %{sock: sock, socket: stream} = state = open(accept_stream())
      await(stream.opened)
      WebSocketStream.close(stream, %{close_code: 3001, reason: "end"})
      assert_receive {:sock, ^sock, {:close, {3001, "end"}}}
      WebSock.close(sock)
      assert %{close_code: 3001} = await(stream.closed)
      assert_ended(state)
    end

    test "a queue with no reader closes the connection, and tells the handler" do
      set_env(:web_socket_max_message_size, 40_000)
      set_env(:web_socket_idle_timeout, 100)
      %{sock: sock, socket: stream} = state = open(accept_stream())
      await(stream.opened)
      for _n <- 1..6, do: WebSock.frame(sock, {bytes(40_000), opcode: :binary})
      assert_receive {:sock, ^sock, {:close, {1008, _text}}}
      WebSock.close(sock)
      assert %{close_code: 1008} = await(stream.closed)
      assert_ended(state)
    end
  end

  describe "the stop of a process" do
    test "the engine stops: the client gets the code 1011" do
      %{sock: sock, socket: socket} = state = open(accept())
      assert_receive {:event, "open", _event}
      Process.exit(socket.address, :kill)
      assert_receive {:sock, ^sock, {:close, 1011}}
      WebSock.close(sock)
      assert_ended(state)
    end

    test "the process of the handler stops: the client gets the code of the reason" do
      for {reason, code} <- [
            {:kill, 1011},
            {:a_fault, 1011},
            {:shutdown, 1001},
            {{:shutdown, :end_of_the_node}, 1001}
          ],
          handler <- [accept(), accept_stream()] do
        %{sock: sock, h: h} = state = open(handler)
        await_open(state)
        Process.exit(h, reason)
        assert_receive {:sock, ^sock, {:close, {^code, ""}}}
        WebSock.close(sock)
        assert_ended(state)
        refute_received {:event, "close", _event}
      end
    end

    test "the process of the connection stops: the event close comes" do
      state = open(accept())
      assert_receive {:event, "open", _event}
      Process.exit(state.sock, :kill)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      assert_ended(state)
    end

    test "the process of the connection stops before the response 101" do
      state = WebSock.start(accept())
      assert_receive {:sock, ^state, {:conn, _conn}}
      assert_receive {:handler, h, socket, _request}
      monitor = Process.monitor(h)
      Process.exit(state, :kill)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      assert WebSocket.ready_state(socket) == WebSocket.closed()
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    end

    test "a close before the response 101 closes the connection after it" do
      sock = WebSock.start(accept())
      assert_receive {:sock, ^sock, {:conn, _conn}}
      assert_receive {:handler, _h, socket, _request}
      WebSocket.close(socket)
      assert_receive {:event, "error", _event}
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      WebSock.open(sock)
      assert_receive {:sock, ^sock, {:close, 1001}}
      refute_received {:event, "open", _event}
      WebSock.close(sock)
    end
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  # A handler that sends each message back. The reader gives the control to
  # other processes a random number of times.
  defp echo(yields) do
    fn request, event ->
      stream = WebSocketStream.new(request)

      loop =
        Promise.new(fn resolve, _reject ->
          %{readable: readable, writable: writable} = await(stream.opened)
          reader = ReadableStream.get_reader(readable)
          writer = WritableStream.get_writer(writable)
          echo_loop(reader, writer, Stream.cycle(yields))
          resolve.(nil)
        end)

      # The end of the connection rejects a read or a write.
      ExtendableEvent.wait_until(event, Promise.catch(loop, fn _end -> nil end))
      stream
    end
  end

  defp echo_loop(reader, writer, yields) do
    for _n <- 1..Enum.at(yields, 0)//1, do: :erlang.yield()

    case await(Reader.read(reader)) do
      %{done: true} ->
        :ok

      %{value: value} ->
        await(Writer.write(writer, value))
        echo_loop(reader, writer, Stream.drop(yields, 1))
    end
  end

  property "each message of the client comes back, in the same sequence" do
    check all(
            sizes <- list_of(one_of([integer(0..200), integer(20_000..90_000)]), max_length: 12),
            yields <- list_of(integer(0..50), min_length: 1, max_length: 4),
            max_runs: 60
          ) do
      sock = WebSock.start(echo(yields))
      assert_receive {:sock, ^sock, {:conn, %{state: :upgraded}}}
      WebSock.open(sock)
      monitor = Process.monitor(sock)

      messages =
        for {size, n} <- Enum.with_index(sizes) do
          kind = if rem(n, 2) == 0, do: :binary, else: :text
          {kind, "#{n}:" <> bytes(size)}
        end

      for {kind, bytes} <- messages, do: WebSock.frame(sock, {bytes, opcode: kind})

      for message <- messages do
        assert_receive {:sock, ^sock, {:push, answer}}
        assert answer == message
      end

      WebSock.close(sock)
      assert_receive {:DOWN, ^monitor, :process, _pid, {:shutdown, :local_closed}}
    end
  end

  # ---------------------------------------------------------------------------
  # Bandit
  # ---------------------------------------------------------------------------

  test "no process stays after the end of the connection" do
    set_env(:linger, 10)
    tracked = Processes.track()

    for handler <- [accept(), echo([1])],
        finish <- [&WebSock.close/1, &WebSock.lose(&1, :shutdown)] do
      sock = WebSock.start(handler)
      assert_receive {:sock, ^sock, {:conn, %{state: :upgraded}}}
      WebSock.open(sock)
      WebSock.frame(sock, {"text", opcode: :text})
      finish.(sock)
    end

    Processes.assert_stopped(tracked)
  end

  describe "with Bandit" do
    defp serve(handler, options \\ []) do
      server =
        start_supervised!(
          {BanditServer, [plug: {Web, handler}, port: 0, startup_log: false] ++ options}
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      port
    end

    test "the client of the library and a handler exchange messages" do
      port = serve(accept(["chat.v2"]))
      test = self()

      client = WebSocket.new("ws://localhost:#{port}/chat", ["chat.v1", "chat.v2"])

      for type <- ["open", "message", "close"],
          do: WebSocket.add_event_listener(client, type, &send(test, {:client, type, &1}))

      assert_receive {:client, "open", _event}
      assert_receive {:event, "open", _event}
      assert_receive {:handler, h, socket, _request}
      monitors = Enum.map([h, socket.address], &Process.monitor/1)
      assert WebSocket.protocol(client) == "chat.v2"
      assert WebSocket.extensions(client) == ""

      WebSocket.send(client, "é")
      assert_receive {:event, "message", %{data: "é"}}
      WebSocket.send(socket, "answer")
      assert_receive {:client, "message", %{data: "answer"}}

      WebSocket.close(socket, 3000, "end")
      assert_receive {:client, "close", %{code: 3000, reason: "end", was_clean: true}}
      assert_receive {:event, "close", %{code: 3000, was_clean: true}}
      for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})
    end

    test "the client closes" do
      port = serve(accept())
      client = WebSocket.new("ws://localhost:#{port}/")
      # The event of the server can come first.
      test = self()
      WebSocket.add_event_listener(client, "open", &send(test, {:client, &1}))
      assert_receive {:client, _event}
      WebSocket.close(client, 3000, "end")
      assert_receive {:event, "close", %{code: 1005, reason: "", was_clean: true}}
    end

    # The bytes of an opening handshake.
    defp request(port, fields \\ []) do
      fields = Map.merge(WebSock.headers(), Map.new(fields))
      lines = for {name, value} <- fields, do: [name, ": ", value, "\r\n"]
      ["GET /chat HTTP/1.1\r\nhost: localhost:#{port}\r\n", lines, "\r\n"]
    end

    defp tcp(port) do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      socket
    end

    # The head and the body of a response.
    defp response(socket, bytes \\ "") do
      case String.split(bytes, "\r\n\r\n", parts: 2) do
        [head, rest] ->
          length =
            case Regex.run(~r/content-length: (\d+)/, head) do
              [_all, digits] -> String.to_integer(digits)
              nil -> 0
            end

          if byte_size(rest) >= length, do: {head, rest}, else: more(socket, bytes)

        _short ->
          more(socket, bytes)
      end
    end

    defp more(socket, bytes) do
      {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
      response(socket, bytes <> data)
    end

    test "a request that is refused leaves the connection open for the next one" do
      port = serve(accept())
      socket = tcp(port)

      :ok = :gen_tcp.send(socket, request(port, [{"origin", "https://evil.example"}]))

      assert {"HTTP/1.1 403 " <> _head, "The origin of the page is not permitted."} =
               response(socket)

      :ok = :gen_tcp.send(socket, request(port, [{"sec-websocket-version", "8"}]))
      assert {"HTTP/1.1 426 " <> head, _body} = response(socket)
      assert head =~ "sec-websocket-version: 13\r\n"

      :ok = :gen_tcp.send(socket, request(port, [{"origin", "http://localhost:#{port}"}]))
      assert {"HTTP/1.1 101 " <> _head, ""} = response(socket)
      assert_receive {:event, "open", _event}

      :ok = :gen_tcp.send(socket, Frame.encode(1, "text"))
      assert_receive {:event, "message", %{data: "text"}}
      :gen_tcp.close(socket)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
    end

    test "a frame that is not valid gives the event error" do
      port = serve(accept())
      socket = tcp(port)
      :ok = :gen_tcp.send(socket, request(port))
      assert {"HTTP/1.1 101 " <> _head, ""} = response(socket)
      assert_receive {:event, "open", _event}

      log =
        capture_log(fn ->
          # A text frame with bytes that are not UTF-8.
          :ok = :gen_tcp.send(socket, <<1::1, 0::3, 1::4, 1::1, 1::7, 0::32, 255>>)
          assert_receive {:event, "error", _event}
          assert_receive {:event, "close", %{code: 1006}}
        end)

      assert {:ok, <<0x88, 2, 1007::16>>} = :gen_tcp.recv(socket, 4, 5_000)
      refute log =~ "FunctionClauseError"
    end

    test "a message that is too large fails the connection at its header" do
      set_env(:web_socket_max_message_size, 1000)

      # One frame, and a message of two fragments. The bytes do not come.
      for frames <- [
            <<0x82, 0xFE, 2000::16, 0::32>>,
            [
              <<0x02, 0xFE, 900::16, 0::32>>,
              bytes(900),
              <<0x80, 0xFE, 900::16, 0::32>>,
              bytes(900)
            ]
          ] do
        port = serve(accept())
        socket = tcp(port)
        :ok = :gen_tcp.send(socket, request(port))
        assert {"HTTP/1.1 101 " <> _head, ""} = response(socket)
        assert_receive {:event, "open", _event}

        capture_log(fn ->
          :ok = :gen_tcp.send(socket, frames)
          assert_receive {:event, "error", _event}
          assert_receive {:event, "close", %{code: 1006, was_clean: false}}
        end)

        assert {:ok, <<0x88, 2, 1009::16>>} = :gen_tcp.recv(socket, 4, 5_000)
      end
    end

    test "a client that gives no bytes gets a ping, and then the end" do
      set_env(:web_socket_idle_timeout, 200)
      port = serve(accept())
      socket = tcp(port)
      :ok = :gen_tcp.send(socket, request(port))
      assert {"HTTP/1.1 101 " <> _head, rest} = response(socket)
      ping = rest <> if(rest == "", do: elem(:gen_tcp.recv(socket, 2, 5_000), 1), else: "")
      assert <<0x89, 0, _more::binary>> = ping
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
    end

    defp heap(pid), do: pid |> Process.info(:total_heap_size) |> elem(1)

    test "the option of the idle time closes only the sockets of its handler" do
      port = serve(handler: accept(), web_socket_idle_timeout: 200)
      socket = tcp(port)
      :ok = :gen_tcp.send(socket, request(port))
      assert {"HTTP/1.1 101 " <> _head, _rest} = response(socket)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
    end

    # A process with a link to the process of the handler, such as a Task.
    @tag :capture_log
    test "a fault in a process of the handler gives the client the code 1011" do
      test = self()

      port =
        serve(fn request, _event ->
          socket = WebSocket.new(request)
          game = spawn_link(fn -> receive do: (:fault -> raise("a fault of the game")) end)
          WebSocket.onopen(socket, fn _event -> send(test, {:game, game}) end)
        end)

      client = WebSocket.new("ws://localhost:#{port}/")
      WebSocket.add_event_listener(client, "close", &send(test, {:client, &1}))
      assert_receive {:game, game}
      send(game, :fault)
      assert_receive {:client, %{code: 1011, reason: "", was_clean: true}}
    end

    # The size of the heap with no garbage.
    defp live(pid) do
      true = :erlang.garbage_collect(pid)
      heap(pid)
    end

    # A connection waits most of the time. Each of its processes then keeps
    # little more than its own data.
    test "a connection that waits gives its garbage back" do
      port = serve(accept())
      socket = tcp(port)
      :ok = :gen_tcp.send(socket, request(port))
      assert {"HTTP/1.1 101 " <> _head, ""} = response(socket)
      assert_receive {:event, "open", _event}
      assert_receive {:handler, h, %{address: engine}, _request}

      # The process of the handler waits until the end of the connection.
      assert Poll.eventually(fn -> Process.info(h, :status) == {:status, :waiting} end)
      assert heap(h) <= 2 * live(h)

      # After some messages: the process of the connection when the client
      # answers a ping, and the engine after a time with no message.
      %{conn: %{socket: c, ref: ref}} = :sys.get_state(engine)
      sizes = for pid <- [c, engine], do: {pid, live(pid)}

      for number <- 1..50 do
        text = "message #{number}"
        :ok = :gen_tcp.send(socket, Frame.encode(1, text))
        assert_receive {:event, "message", %{data: ^text}}
      end

      send(c, {ref, :ping})
      assert {:ok, <<0x89, 0>>} = :gen_tcp.recv(socket, 2, 5_000)
      :ok = :gen_tcp.send(socket, Frame.encode(10, ""))
      for {pid, size} <- sizes, do: assert(Poll.eventually(fn -> heap(pid) <= 2 * size end))
      :ok = :gen_tcp.send(socket, Frame.encode(1, "last"))
      assert_receive {:event, "message", %{data: "last"}}
    end

    test "a server without the upgrade gives the status 500, and the socket closes" do
      port = serve(accept(), websocket_options: [enabled: false])
      socket = tcp(port)

      log =
        capture_log(fn ->
          :ok = :gen_tcp.send(socket, request(port))
          assert {"HTTP/1.1 500 " <> _head, ""} = response(socket)
          assert_receive {:event, "close", %{code: 1006}}
        end)

      assert log =~ "upgrade to websocket not supported"
    end

    test "the stop of the server closes the socket" do
      options = [plug: {Web, accept()}, port: 0, startup_log: false]
      server = start_supervised!(Supervisor.child_spec({BanditServer, options}, id: :server))
      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      test = self()
      client = WebSocket.new("ws://localhost:#{port}/")

      for type <- ["open", "close"],
          do: WebSocket.add_event_listener(client, type, &send(test, {:client, type, &1}))

      assert_receive {:client, "open", _event}
      assert_receive {:event, "open", _event}
      :ok = stop_supervised(:server)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}

      # Bandit sends this code at its stop.
      assert_receive {:client, "close", %{code: 1000, was_clean: true}}
    end
  end
end
