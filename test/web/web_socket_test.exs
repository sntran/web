defmodule Web.WebSocketTest do
  # The tests of `Web.WebSocket` with the scripted server of
  # `Web.TestWebSocketServer`: the test gives each byte of the handshake
  # and of the frames of the server, and gets each frame of the client.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.Dispatcher.HTTP
  alias Web.Test.Signals
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket

  doctest Web.WebSocket
  doctest Web.CloseEvent
  doctest Web.WebSocketError

  setup do
    server = Server.start()
    %{server: server, url: server.url <> "/chat?room=1"}
  end

  # Adds a listener for each type: it sends the event, and the ready state
  # in the listener, to the test process.
  defp listen(socket, types \\ ["open", "message", "error", "close"]) do
    test = self()

    Enum.reduce(types, socket, fn type, socket ->
      WebSocket.add_event_listener(socket, type, fn event ->
        send(test, {:event, event.type, event, WebSocket.ready_state(event.target)})
      end)
    end)
  end

  defp connect(url, protocols \\ []) do
    socket = url |> WebSocket.new(protocols) |> listen()
    assert_receive {:web_socket_request, conn, head}
    {socket, conn, head}
  end

  defp open(url, protocols \\ [], extra \\ []) do
    {socket, conn, head} = connect(url, protocols)
    :ok = Server.send_bytes(conn, Server.response(head, extra))
    assert_receive {:event, "open", _event, 1}
    {socket, conn}
  end

  # The engine has the monitor when this returns: see `Web.Test.Signals`.
  defp monitor(socket), do: Signals.monitor(socket.address)

  defp stopped(ref) do
    assert_receive {:DOWN, ^ref, :process, _pid, reason}
    reason
  end

  # The events of a failed connection: `error`, then `close` with 1006.
  defp assert_failed do
    assert_receive {:event, "error", _error, 3}
    assert_receive {:event, "close", close, 3}
    assert {close.was_clean, close.code, close.reason} == {false, 1006, ""}
  end

  defp close_frame(code, reason \\ ""), do: Server.frame(0x8, <<code::16, reason::binary>>)

  describe "new/2" do
    test "sends the request of the Standard", %{url: url} do
      {_socket, _conn, head} = connect(url, ["chat", "superchat"])
      [line | _fields] = String.split(head, "\r\n")
      assert line == "GET /chat?room=1 HTTP/1.1"

      key = Server.header(head, "sec-websocket-key")
      assert byte_size(Base.decode64!(key)) == 16
      assert Server.header(head, "host") == URI.parse(url).host <> ":#{URI.parse(url).port}"
      assert Server.header(head, "upgrade") == "websocket"
      assert Server.header(head, "connection") == "Upgrade"
      assert Server.header(head, "sec-websocket-version") == "13"
      assert Server.header(head, "sec-websocket-protocol") == "chat, superchat"

      assert Server.header(head, "sec-websocket-extensions") ==
               "permessage-deflate; client_max_window_bits"

      assert Server.header(head, "user-agent") == HTTP.user_agent()
      assert Server.header(head, "pragma") == "no-cache"
      assert Server.header(head, "cache-control") == "no-cache"
      assert Server.header(head, "origin") == nil
      assert Server.header(head, "cookie") == nil
      assert Server.header(head, "accept-encoding") == nil
    end

    test "sends a new key for each connection", %{url: url} do
      {_first, _conn, first} = connect(url)
      {_second, _conn, second} = connect(url)

      refute Server.header(first, "sec-websocket-key") ==
               Server.header(second, "sec-websocket-key")
    end

    test "sends no field Sec-WebSocket-Protocol with no subprotocol", %{url: url} do
      {_socket, _conn, head} = connect(url)
      assert Server.header(head, "sec-websocket-protocol") == nil
    end

    test "changes http: to ws: and https: to wss:", %{server: server} do
      socket = WebSocket.new("http://127.0.0.1:#{server.port}/a")
      assert WebSocket.url(socket) == "ws://127.0.0.1:#{server.port}/a"
      assert WebSocket.url(WebSocket.new("https://127.0.0.1:1/b")) == "wss://127.0.0.1:1/b"
      assert WebSocket.url(WebSocket.new(Web.URL.new("ws://127.0.0.1:1"))) == "ws://127.0.0.1:1/"
    end

    test "throws a SyntaxError for a URL that the Standard refuses" do
      for url <- [
            "ws://foo bar.com/",
            "ftp://example.com/",
            "mailto:example@example.org",
            "about:blank",
            "ws://example.com/#",
            "ws://example.com/#test",
            "#test",
            nil
          ] do
        assert_raise Web.DOMException, fn -> WebSocket.new(url) end
        assert %Web.DOMException{name: "SyntaxError"} = catch_error(WebSocket.new(url))
      end
    end

    test "throws a SyntaxError for a subprotocol that is not valid" do
      for protocols <- [["echo", "eCho"], "a b", [""], ["é"], ["a,b"], ["x", "x"]] do
        assert %Web.DOMException{name: "SyntaxError"} =
                 catch_error(WebSocket.new("ws://127.0.0.1:1", protocols))
      end
    end

    test "raises a TypeError for subprotocols that are not strings" do
      assert_raise Web.TypeError, fn -> WebSocket.new("ws://127.0.0.1:1", [:chat]) end
      assert_raise Web.TypeError, fn -> WebSocket.new("ws://127.0.0.1:1", dynamic(7)) end
    end

    # A crash report or a log can have the inspect output of the handle.
    test "the inspect output has [REDACTED] in the place of the password", %{url: url} do
      url = String.replace(url, "ws://", "ws://user:s3cret@")
      socket = WebSocket.new(url)

      assert inspect(socket) =~ ~s(url: "ws://user:[REDACTED]@)
      refute inspect(socket) =~ "s3cret"
      assert WebSocket.url(socket) == url
      WebSocket.close(socket)
    end
  end

  describe "the handshake" do
    test "opens the connection, with the subprotocol and the extensions", %{url: url} do
      {socket, _conn} =
        open(url, ["a", "b"], [
          {"Sec-WebSocket-Protocol", "b"},
          {"Sec-WebSocket-Extensions", "permessage-deflate; server_no_context_takeover"}
        ])

      assert WebSocket.protocol(socket) == "b"
      assert WebSocket.extensions(socket) == "permessage-deflate; server_no_context_takeover"
      assert WebSocket.ready_state(socket) == WebSocket.open()
    end

    test "has no subprotocol and no extension before the open", %{url: url} do
      {socket, _conn, _head} = connect(url, ["a"])
      assert {WebSocket.protocol(socket), WebSocket.extensions(socket)} == {"", ""}
      assert WebSocket.ready_state(socket) == WebSocket.connecting()
    end

    test "fails for each response that RFC 6455 refuses", %{url: url} do
      responses = [
        {"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", []},
        {"HTTP/1.1 302 Found\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n", []},
        {:no_upgrade, []},
        {:upgrade, [{"Upgrade", "h2c"}]},
        {:no_connection, []},
        {:connection, [{"Connection", "keep-alive"}]},
        {:accept, [{"Sec-WebSocket-Accept", "AAAAAAAAAAAAAAAAAAAAAAAAAAA="}]},
        {:accept, [{"Sec-WebSocket-Accept", "x"}, {"Sec-WebSocket-Accept", "y"}]},
        {:response, [{"Sec-WebSocket-Extensions", "x-webkit-deflate-frame"}]},
        {:response, [{"Sec-WebSocket-Extensions", ""}]},
        {:response, [{"Sec-WebSocket-Protocol", "chat"}]},
        {"HTTP/1.1 101 Switching Protocols\r\nUpgrade websocket\r\n\r\n", []}
      ]

      for {response, extra} <- responses do
        {socket, conn, head} = connect(url)
        ref = monitor(socket)
        :ok = Server.send_bytes(conn, response_bytes(response, head, extra))
        assert_failed()
        assert stopped(ref) == :normal
        assert WebSocket.ready_state(socket) == WebSocket.closed()
      end
    end

    test "fails when the server selects no subprotocol or a different one", %{url: url} do
      for extra <- [[], [{"Sec-WebSocket-Protocol", ""}], [{"Sec-WebSocket-Protocol", "c"}]] do
        {_socket, conn, head} = connect(url, ["a", "b"])
        :ok = Server.send_bytes(conn, Server.response(head, extra))
        assert_failed()
      end
    end

    test "fails when the server closes before the response", %{url: url} do
      {_socket, conn, _head} = connect(url)
      :ok = Server.close_conn(conn)
      assert_failed()
    end

    test "fails when no server listens" do
      # The connect fails at once: the events can come before a listener.
      socket = WebSocket.new("ws://127.0.0.1:1/")
      ref = monitor(socket)
      assert stopped(ref) in [:normal, :noproc]
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "keeps the frames that come with the response", %{url: url} do
      {_socket, conn, head} = connect(url)
      :ok = Server.send_bytes(conn, [Server.response(head), Server.frame(0x1, "first")])
      assert_receive {:event, "open", _open, 1}
      assert_receive {:event, "message", %{data: "first"}, 1}
    end

    test "passes over an interim response before the 101 response", %{url: url} do
      {socket, conn, head} = connect(url)
      :ok = Server.send_bytes(conn, ["HTTP/1.1 100 Continue\r\n\r\n", Server.response(head)])
      assert_receive {:event, "open", _open, 1}
      assert WebSocket.ready_state(socket) == WebSocket.open()
    end

    test "accepts each part of the response in a different packet", %{url: url} do
      {_socket, conn, head} = connect(url)

      for byte <- :binary.bin_to_list(IO.iodata_to_binary(Server.response(head))) do
        :ok = Server.send_bytes(conn, <<byte>>)
      end

      assert_receive {:event, "open", _open, 1}
    end
  end

  defp response_bytes(:no_upgrade, head, _extra) do
    head
    |> Server.response()
    |> IO.iodata_to_binary()
    |> String.replace("Upgrade: websocket\r\n", "")
  end

  defp response_bytes(:no_connection, head, _extra) do
    head
    |> Server.response()
    |> IO.iodata_to_binary()
    |> String.replace("Connection: Upgrade\r\n", "")
  end

  defp response_bytes(:upgrade, head, extra) do
    head
    |> Server.response(extra)
    |> IO.iodata_to_binary()
    |> String.replace("Upgrade: websocket\r\n", "")
  end

  defp response_bytes(:connection, head, extra) do
    head
    |> Server.response(extra)
    |> IO.iodata_to_binary()
    |> String.replace("Connection: Upgrade\r\n", "")
  end

  defp response_bytes(:accept, head, extra) do
    head
    |> Server.response(extra)
    |> IO.iodata_to_binary()
    |> String.replace(~r/Sec-WebSocket-Accept: [^\r]+=\r\n/, "", global: false)
  end

  defp response_bytes(:response, head, extra), do: Server.response(head, extra)
  defp response_bytes(bytes, _head, _extra), do: bytes

  describe "messages" do
    test "fire the event message with the data and the origin", %{url: url, server: server} do
      {socket, conn} = open(url)
      :ok = Server.send_bytes(conn, Server.frame(0x1, "héllo"))
      assert_receive {:event, "message", event, 1}
      assert %Web.MessageEvent{data: "héllo", origin: origin, is_trusted: true} = event
      assert origin == "ws://127.0.0.1:#{server.port}"
      assert event.target == socket
    end

    test "give a binary message as a Blob or an ArrayBuffer", %{url: url} do
      {socket, conn} = open(url)
      assert WebSocket.binary_type(socket) == "blob"
      :ok = Server.send_bytes(conn, Server.frame(0x2, <<1, 2, 255>>))
      assert_receive {:event, "message", %{data: %Web.Blob{} = blob}, 1}
      assert Web.Blob.to_binary(blob) == <<1, 2, 255>>

      assert WebSocket.binary_type(socket, "arraybuffer") == socket
      assert WebSocket.binary_type(WebSocket.binary_type(socket, "text"), "x") == socket
      assert WebSocket.binary_type(socket) == "arraybuffer"
      assert WebSocket.binary_type(WebSocket.binary_type(socket, "blob")) == "blob"
      WebSocket.binary_type(socket, "arraybuffer")
      :ok = Server.send_bytes(conn, Server.frame(0x2, <<3>>))
      assert_receive {:event, "message", %{data: %Web.ArrayBuffer{} = buffer}, 1}
      assert Web.ArrayBuffer.data(buffer) == <<3>>
    end

    test "join the fragments, with control frames between them", %{url: url} do
      {_socket, conn} = open(url)

      frames = [
        Server.frame(0x1, "a", fin: false),
        Server.frame(0x9, "ping data"),
        Server.frame(0x0, "b", fin: false),
        Server.frame(0xA, "pong"),
        Server.frame(0x0, "c")
      ]

      :ok = Server.send_bytes(conn, frames)
      assert_receive {:event, "message", %{data: "abc"}, 1}
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: "ping data", masked: true}}
    end

    # A message is one binary: each fragment appends a copy of its bytes.
    # The payload of a frame is a part of the read of the socket.
    test "a fragmented message keeps no read of the socket", %{url: url} do
      {socket, conn} = open(url)
      padding = :binary.copy(Server.frame(0xA, :binary.copy("p", 125)), 400)

      :ok =
        Server.send_bytes(conn, [
          Server.frame(0x1, :binary.copy("a", 100), fin: false),
          padding,
          Server.frame(0x9, "marker")
        ])

      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: "marker"}}
      %{message: message} = :sys.get_state(socket.address)
      assert message.size == 100
      assert message.data == :binary.copy("a", 100)
      assert :binary.referenced_byte_size(message.data) < 1_000

      :ok = Server.send_bytes(conn, [Server.frame(0x0, :binary.copy("b", 100)), padding])
      assert_receive {:event, "message", %{data: data}, 1}
      assert data == :binary.copy("a", 100) <> :binary.copy("b", 100)
      assert :binary.referenced_byte_size(data) < 1_000
    end

    test "a message in one frame of a large read is a copy", %{url: url} do
      {_socket, conn} = open(url)
      padding = :binary.copy(Server.frame(0xA, :binary.copy("p", 125)), 400)
      text = :binary.copy("t", 100)
      :ok = Server.send_bytes(conn, [Server.frame(0x1, text), padding])
      assert_receive {:event, "message", %{data: ^text = data}, 1}
      assert :binary.referenced_byte_size(data) == 100
    end

    test "empty fragments do not change the message", %{url: url} do
      {socket, conn} = open(url)
      empty = :binary.copy(Server.frame(0x0, "", fin: false), 10_000)
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "a", fin: false), empty])
      :ok = Server.send_bytes(conn, Server.frame(0x9, "marker"))
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: "marker"}}
      %{message: message} = :sys.get_state(socket.address)
      assert {message.data, message.size} == {"a", 1}
      :ok = Server.send_bytes(conn, [empty, Server.frame(0x0, "b")])
      assert_receive {:event, "message", %{data: "ab"}, 1}
    end

    test "accept a character of UTF-8 across two fragments", %{url: url} do
      {_socket, conn} = open(url)
      <<first, rest::binary>> = "€"
      frames = [Server.frame(0x1, <<?a, first>>, fin: false), Server.frame(0x0, rest)]
      :ok = Server.send_bytes(conn, frames)
      assert_receive {:event, "message", %{data: "a€"}, 1}
    end

    test "accept the long form of each length", %{url: url} do
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, Server.frame(0x1, "short", length: :long))
      assert_receive {:event, "message", %{data: "short"}, 1}

      for size <- [125, 126, 65_535, 65_536] do
        data = :binary.copy("x", size)
        :ok = Server.send_bytes(conn, Server.frame(0x1, data))
        assert_receive {:event, "message", %{data: ^data}, 1}
      end
    end

    test "fire no event after the close starts", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket)
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "late"), close_frame(1000)])
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", %{was_clean: true}, 3}
      refute_received {:event, "message", _event, _state}
    end
  end

  describe "errors of the protocol" do
    # Each frame fails the connection: the client sends a close frame with
    # the code, then the events error and close come.
    @errors [
      {"a masked frame", 1002, {0x1, "x", mask: <<1, 2, 3, 4>>}},
      {"RSV2", 1002, {0x1, "x", rsv: 2}},
      {"RSV3", 1002, {0x1, "x", rsv: 1}},
      {"RSV1 with no extension", 1002, {0x1, "x", rsv: 4}},
      {"a reserved opcode", 1002, {0x3, "x", []}},
      {"a reserved control opcode", 1002, {0xB, "x", []}},
      {"a fragmented ping", 1002, {0x9, "x", fin: false}},
      {"a ping of 126 bytes", 1002, {0x9, :binary.copy("x", 126), []}},
      {"a continuation with no message", 1002, {0x0, "x", []}},
      {"a close frame of one byte", 1002, {0x8, "x", []}},
      {"a close code that is not valid", 1002, {0x8, <<1005::16>>, []}},
      {"a close code of 2999", 1002, {0x8, <<2999::16>>, []}},
      {"a close reason that is not UTF-8", 1007, {0x8, <<1000::16, 255>>, []}},
      {"a text that is not UTF-8", 1007, {0x1, <<255>>, []}},
      {"a text that ends in a part of a character", 1007, {0x1, <<0xE2, 0x82>>, []}}
    ]

    for {name, code, frame} <- @errors do
      @frame frame
      @code code
      test "#{name} fails the connection with #{code}", %{url: url} do
        {socket, conn} = open(url)
        {opcode, payload, options} = @frame
        :ok = Server.send_bytes(conn, Server.frame(opcode, payload, options))
        expected = <<@code::16>>
        assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ^expected}}
        assert_receive {:client_closed, ^conn}
        assert_failed()
        assert WebSocket.ready_state(socket) == WebSocket.closed()
      end
    end

    test "a data frame in a fragmented message fails the connection", %{url: url} do
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "a", fin: false), Server.frame(0x1, "b")])
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1002::16>>}}
      assert_failed()
    end

    test "a 64-bit length with the most significant bit fails the connection", %{url: url} do
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, <<0x81, 127, 0x80, 0::56>>)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1002::16>>}}
      assert_failed()
    end

    test "a text that is not UTF-8 fails at its first bad fragment", %{url: url} do
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, Server.frame(0x1, <<?a, 0xC0, 0x80>>, fin: false))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1007::16>>}}
      assert_failed()
    end

    test "closes after a time when the writer cannot send the close frame", %{url: url} do
      {socket, conn} = open(url)
      # The writer waits as for a slow peer: the test stops it.
      writer = :sys.get_state(socket.address).conn.pid
      :ok = :erlang.suspend_process(writer) |> then(fn true -> :ok end)
      :ok = Server.send_bytes(conn, Server.frame(0x3, ""))
      timer = wait_timer(socket, :flush)
      send(socket.address, {:timeout, timer, :flush})
      assert_failed()
      assert_receive {:client_closed, ^conn}
      refute_received {:client_frame, ^conn, _frame}
    end

    test "sends no more frame after a failure", %{url: url} do
      {socket, conn} = open(url)
      :ok = Server.send_bytes(conn, [Server.frame(0x3, ""), Server.frame(0x9, "ping")])
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      assert_failed()
      refute_received {:client_frame, ^conn, %{opcode: 0xA}}
      assert WebSocket.buffered_amount(socket) == 0
    end
  end

  describe "the closing handshake" do
    test "close/3 sends the code and the reason, and waits for the server", %{url: url} do
      {socket, conn} = open(url)
      assert WebSocket.close(socket, 3000, "done") == :ok
      assert WebSocket.ready_state(socket) == WebSocket.closing()
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<3000::16, "done">>}}

      ref = monitor(socket)
      :ok = Server.send_bytes(conn, close_frame(3001, "bye"))
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", event, 3}
      assert %Web.CloseEvent{was_clean: true, code: 3001, reason: "bye", is_trusted: true} = event
      refute_received {:event, "error", _event, _state}
      assert stopped(ref) == :normal
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "close/1 sends a close frame with no payload", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      :ok = Server.send_bytes(conn, Server.frame(0x8, ""))
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", %{was_clean: true, code: 1005, reason: ""}, 3}
    end

    test "a reason with no code sends the code 1000", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket, nil, "only")
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1000::16, "only">>}}
    end

    test "a second close has no effect", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket, 1000)
      :ok = WebSocket.close(socket, 3000)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1000::16>>}}
      # A frame that is not valid makes the client close the connection after
      # its frames: thus the test knows each frame of the client.
      :ok = Server.send_bytes(conn, Server.frame(0x3, ""))
      assert_receive {:client_closed, ^conn}
      refute_received {:client_frame, ^conn, %{opcode: 0x8}}
    end

    test "the server first: the client sends the code back", %{url: url} do
      {socket, conn} = open(url)
      :ok = Server.send_bytes(conn, close_frame(4001, "going"))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<4001::16>>}}
      assert WebSocket.ready_state(socket) == WebSocket.closing()
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", %{was_clean: true, code: 4001, reason: "going"}, 3}
    end

    test "the server first with no code: the client sends no code", %{url: url} do
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, Server.frame(0x8, ""))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", %{was_clean: true, code: 1005}, 3}
    end

    # The two at the same time. The engine stops until the two messages are
    # in its mailbox, in a known sequence.
    test "the two at the same time, close/3 first: one close frame", %{url: url} do
      {socket, conn} = open(url)
      true = :erlang.suspend_process(socket.address)
      :ok = WebSocket.close(socket, 3000)
      :ok = Server.send_bytes(conn, close_frame(1000))
      wait_message(socket.address, &match?({:tcp, _socket, _data}, &1))
      true = :erlang.resume_process(socket.address)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<3000::16>>}}
      end_linger(socket)
      assert_receive {:event, "close", %{was_clean: true, code: 1000}, 3}
      assert_receive {:client_closed, ^conn}
      refute_received {:client_frame, ^conn, %{opcode: 0x8}}
    end

    test "the two at the same time, the server first: one close frame", %{url: url} do
      {socket, conn} = open(url)
      true = :erlang.suspend_process(socket.address)
      :ok = Server.send_bytes(conn, close_frame(1001))
      wait_message(socket.address, &match?({:tcp, _socket, _data}, &1))
      :ok = WebSocket.close(socket, 3000)
      true = :erlang.resume_process(socket.address)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1001::16>>}}
      end_linger(socket)
      assert_receive {:event, "close", %{was_clean: true, code: 1001}, 3}
      assert_receive {:client_closed, ^conn}
      refute_received {:client_frame, ^conn, %{opcode: 0x8}}
    end

    test "closes the connection when the server does not close it", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      :ok = Server.send_bytes(conn, close_frame(1000))
      timer = wait_timer(socket, :linger)
      send(socket.address, {:timeout, timer, :linger})
      assert_receive {:event, "close", %{was_clean: true, code: 1000}, 3}
      assert_receive {:client_closed, ^conn}
    end

    # Bandit closes its side of the TCP connection directly after its close
    # frame: RFC 6455, section 5.5.1, tells the client to answer it.
    test "answers the close frame of a server that closes its side directly", %{url: url} do
      {socket, conn} = open(url)
      # The writer waits as for a slow peer: the test stops it.
      writer = :sys.get_state(socket.address).conn.pid
      true = :erlang.suspend_process(writer)
      :ok = Server.send_last(conn, close_frame(3000))
      _timer = wait_timer(socket, :linger)
      refute :sys.get_state(socket.address).active
      refute_received {:event, "close", _event, _state}
      true = :erlang.resume_process(writer)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<3000::16>>}}
      assert_receive {:event, "close", %{was_clean: true, code: 3000}, 3}
      assert_receive {:client_closed, ^conn}
    end

    test "closes the connection when the server sends no close frame", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      timer = wait_timer(socket, :closing)
      send(socket.address, {:timeout, timer, :closing})
      assert_receive {:event, "close", %{was_clean: false, code: 1006}, 3}
      refute_received {:event, "error", _event, _state}
      assert_receive {:client_closed, ^conn}
    end

    test "a close of the server with no close frame has the code 1006", %{url: url} do
      {socket, conn} = open(url)
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", %{was_clean: false, code: 1006, reason: ""}, 3}
      refute_received {:event, "error", _event, _state}
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "a close during the connect fails the connection", %{url: url} do
      {socket, conn, head} = connect(url)
      :ok = WebSocket.close(socket, 1000, "x")
      assert WebSocket.ready_state(socket) == WebSocket.closing()
      assert_failed()
      assert_receive {:client_closed, ^conn}
      refute_received {:event, "open", _event, _state}
      :ok = Server.send_bytes(conn, Server.response(head))
    end

    test "has no effect after the close", %{url: url} do
      {socket, conn, _head} = connect(url)
      ref = monitor(socket)
      :ok = Server.close_conn(conn)
      assert_failed()
      assert stopped(ref) == :normal
      assert WebSocket.close(socket, 1000) == :ok
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "checks the code and the reason" do
      socket = WebSocket.new("ws://127.0.0.1:1/")

      for code <- [0, 500, 999, 1001, 1005, 2999, 5000, 0x10000 + 1000, -1] do
        assert %Web.DOMException{name: "InvalidAccessError"} =
                 catch_error(WebSocket.close(socket, code))
      end

      assert %Web.DOMException{name: "SyntaxError"} =
               catch_error(WebSocket.close(socket, 1000, :binary.copy("a", 124)))

      assert %Web.DOMException{name: "SyntaxError"} =
               catch_error(WebSocket.close(socket, 1000, :binary.copy("é", 62)))

      assert_raise Web.TypeError, fn -> WebSocket.close(socket, "1000") end
      assert_raise Web.TypeError, fn -> WebSocket.close(socket, 1000, :reason) end
    end

    test "clamps the code and rounds it to the even integer", %{url: url} do
      for {code, expected} <- [{3000.5, 3000}, {3001.5, 3002}, {2999.6, 3000}, {3000.4, 3000}] do
        {socket, conn} = open(url)
        :ok = WebSocket.close(socket, code)
        assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<^expected::16>>}}
      end

      socket = WebSocket.new("ws://127.0.0.1:1/")

      assert %Web.DOMException{name: "InvalidAccessError"} =
               catch_error(WebSocket.close(socket, 1.0e9))

      assert %Web.DOMException{name: "InvalidAccessError"} =
               catch_error(WebSocket.close(socket, -5.0))

      # The check gets the code after the clamp.
      assert catch_error(WebSocket.close(socket, 70_000)).message =~ ~r/: 65535$/
      assert catch_error(WebSocket.close(socket, -5)).message =~ ~r/: 0$/
    end

    test "sends the reason as UTF-8, with U+FFFD for bytes that are not UTF-8", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket, 1000, <<"a", 255>>)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1000::16, "a�">>}}
    end
  end

  # The timer of the process, after the frames that the server sent.
  # Ends the wait for the close of the server, after the writer sent each
  # frame: the client then closes the connection after its frames.
  defp end_linger(socket) do
    timer = wait_timer(socket, :linger)
    wait_writer(:sys.get_state(socket.address).conn.pid)
    send(socket.address, {:timeout, timer, :linger})
  end

  defp wait_writer(pid) do
    case Process.info(pid, [:message_queue_len, :current_function]) do
      [message_queue_len: 0, current_function: {_module, :write_loop, 4}] -> :ok
      _busy -> wait_writer(pid)
    end
  end

  defp wait_timer(socket, kind) do
    case :sys.get_state(socket.address) do
      %{timer: {timer, ^kind}} -> timer
      _other -> wait_timer(socket, kind)
    end
  end

  describe "send/2" do
    test "sends a text message and a binary message, each in one masked frame", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.send(socket, "hello")

      assert_receive {:client_frame, ^conn,
                      %{fin: true, rsv: 0, opcode: 0x1, payload: "hello"} = f1}

      :ok = WebSocket.send(socket, Web.Uint8Array.from(<<1, 2>>))
      assert_receive {:client_frame, ^conn, %{opcode: 0x2, payload: <<1, 2>>} = f2}
      :ok = WebSocket.send(socket, Web.ArrayBuffer.new(<<3>>))
      assert_receive {:client_frame, ^conn, %{opcode: 0x2, payload: <<3>>}}
      :ok = WebSocket.send(socket, Web.Blob.new(["blob"]))
      assert_receive {:client_frame, ^conn, %{opcode: 0x2, payload: "blob"}}
      :ok = WebSocket.send(socket, Web.File.new(["file"], "f.txt"))
      assert_receive {:client_frame, ^conn, %{opcode: 0x2, payload: "file"}}
      :ok = WebSocket.send(socket, "")
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: ""}}
      assert f1.masked and f2.masked
      refute f1.key == f2.key
    end

    test "sends U+FFFD for bytes that are not UTF-8", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.send(socket, <<"a", 255, "b">>)
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: "a�b"}}
    end

    test "throws an InvalidStateError in the state CONNECTING", %{url: url} do
      {socket, _conn, _head} = connect(url)

      assert %Web.DOMException{name: "InvalidStateError"} =
               catch_error(WebSocket.send(socket, "early"))

      assert WebSocket.buffered_amount(socket) == 0
    end

    test "raises a TypeError for data of a different type", %{url: url} do
      {socket, _conn} = open(url)
      assert_raise Web.TypeError, fn -> WebSocket.send(socket, Process.get(:no_key, 42)) end
    end

    test "raises a TypeError for a resizable buffer and a view of one", %{url: url} do
      {socket, conn} = open(url)
      buffer = Web.ArrayBuffer.new("ab", max_byte_length: 4)

      for data <- [buffer, Web.Uint8Array.new(buffer)] do
        assert_raise Web.TypeError,
                     "The data cannot be a resizable ArrayBuffer, or a view of one.",
                     fn ->
                       WebSocket.send(socket, data)
                     end
      end

      :ok = WebSocket.send(socket, Web.ArrayBuffer.transfer_to_fixed_length(buffer))
      assert_receive {:client_frame, ^conn, %{opcode: 0x2, payload: "ab"}}
    end

    test "counts the bytes until they left the process", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.send(socket, "héllo")
      assert WebSocket.buffered_amount(socket) in [0, 6]
      assert_receive {:client_frame, ^conn, %{payload: "héllo"}}
      _state = :sys.get_state(socket.address)
      wait_buffered(socket, 0)
    end

    test "keeps the bytes in bufferedAmount after the close starts", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket)
      :ok = WebSocket.send(socket, "late")
      assert WebSocket.buffered_amount(socket) == 4
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      :ok = Server.send_bytes(conn, close_frame(1000))
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", _event, 3}
      :ok = WebSocket.send(socket, Web.Uint8Array.from("ab"))
      assert WebSocket.buffered_amount(socket) == 6
      refute_received {:client_frame, ^conn, %{opcode: 0x1}}
    end

    test "sends no message after the close frame of the server", %{url: url} do
      {socket, conn} = open(url)
      :ok = Server.send_bytes(conn, close_frame(1000))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      :ok = WebSocket.send(socket, "late")
      _state = :sys.get_state(socket.address)
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", _event, 3}
      refute_received {:client_frame, ^conn, %{opcode: 0x1}}
      assert WebSocket.buffered_amount(socket) == 4
    end
  end

  # L-18: the engine took the requests of each process. A process that had
  # only its pid (from the children of `Web.HandleSupervisor`) sent frames
  # with any opcode, a close frame with the code 1006, and made
  # `bufferedAmount` 18446744073709551570.
  describe "the requests of a process with no handle" do
    test "have no effect", %{url: url} do
      {socket, conn} = open(url)
      engine = socket.address

      for message <- [
            {:send, 1, "x"},
            {:send, make_ref(), 1, "forged"},
            {:send, socket.cells, 3, "reserved opcode"},
            {:send, socket.cells, 1, :not_bytes},
            {:close, make_ref(), <<1006::16>>},
            {:close, <<1006::16>>},
            {:fail, make_ref()},
            :fail
          ],
          do: GenServer.cast(engine, message)

      send(engine, {:web_run_task, make_ref()})
      assert {:timeout, _call} = catch_exit(GenServer.call(engine, :hello, 0))

      assert {:timeout, _call} =
               catch_exit(GenServer.call(engine, {:write, make_ref(), 1, "x"}, 0))

      _state = :sys.get_state(engine)

      assert WebSocket.ready_state(socket) == 1
      assert WebSocket.buffered_amount(socket) == 0
      # The first frame of the client after the requests is the frame of
      # `send/2`.
      :ok = WebSocket.send(socket, "real")
      assert_receive {:client_frame, ^conn, frame}
      assert {frame.opcode, frame.payload} == {0x1, "real"}
      wait_buffered(socket, 0)
    end

    # A process that has the handle can send the message with no add to
    # `bufferedAmount`: the cell stays at 0.
    test "do not make bufferedAmount less than 0", %{url: url} do
      {socket, conn} = open(url)
      GenServer.cast(socket.address, {:send, socket.cells, 1, "abcd"})
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: "abcd"}}
      wait_writer(:sys.get_state(socket.address).conn.pid)
      assert WebSocket.buffered_amount(socket) == 0
    end
  end

  defp wait_buffered(socket, amount) do
    if WebSocket.buffered_amount(socket) == amount do
      :ok
    else
      _state = :sys.get_state(socket.address)
      wait_buffered(socket, amount)
    end
  end

  describe "listeners" do
    test "a listener that raises goes to the log, and the socket continues", %{url: url} do
      {socket, conn} = open(url)

      log =
        capture_log(fn ->
          WebSocket.onmessage(socket, fn _event -> raise "listener failed" end)
          :ok = Server.send_bytes(conn, [Server.frame(0x1, "one"), Server.frame(0x1, "two")])
          assert_receive {:event, "message", %{data: "one"}, 1}
          assert_receive {:event, "message", %{data: "two"}, 1}
        end)

      assert log =~ "listener failed"
      assert WebSocket.ready_state(socket) == WebSocket.open()
    end

    test "the event handlers get and set the callbacks", %{url: url} do
      socket = WebSocket.new(url)
      test = self()
      callback = fn event -> send(test, {:handler, event.type}) end

      for {get, put} <- [
            {&WebSocket.onopen/1, &WebSocket.onopen/2},
            {&WebSocket.onmessage/1, &WebSocket.onmessage/2},
            {&WebSocket.onerror/1, &WebSocket.onerror/2},
            {&WebSocket.onclose/1, &WebSocket.onclose/2}
          ] do
        assert get.(socket) == nil
        assert put.(socket, callback) == socket
        assert get.(socket) == callback
      end

      assert_raise Web.TypeError, fn -> WebSocket.onopen(socket, dynamic(:callback)) end
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:handler, "open"}
      assert WebSocket.onopen(socket, nil) == socket
      assert WebSocket.onopen(socket) == nil
    end

    test "dispatch_event/2 and remove_event_listener/4 act on the listeners", %{url: url} do
      socket = WebSocket.new(url)
      test = self()
      callback = fn event -> send(test, {:custom, event.type}) end
      assert WebSocket.add_event_listener(socket, "custom", callback) == socket
      assert {^socket, true} = WebSocket.dispatch_event(socket, Web.Event.new("custom"))
      assert_received {:custom, "custom"}
      assert WebSocket.remove_event_listener(socket, "custom", callback) == socket
      assert {^socket, true} = WebSocket.dispatch_event(socket, Web.Event.new("custom"))
      refute_received {:custom, "custom"}
    end

    test "a listener can send and close its socket", %{url: url} do
      {socket, conn} = open(url)

      WebSocket.onmessage(socket, fn event ->
        :ok = WebSocket.send(event.target, "echo " <> event.data)
        :ok = WebSocket.close(event.target, 1000)
      end)

      :ok = Server.send_bytes(conn, [Server.frame(0x1, "a"), Server.frame(0x1, "b")])
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: "echo a"}}
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1000::16>>}}
      refute_received {:event, "message", %{data: "b"}, _state}
    end
  end

  describe "lifetime" do
    test "the stop of the holder during the connect closes the connection", %{url: url} do
      test = self()

      holder =
        spawn(fn ->
          send(test, {:socket, WebSocket.new(url)})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:socket, socket}
      assert_receive {:web_socket_request, conn, _head}
      ref = monitor(socket)
      send(holder, :stop)
      assert stopped(ref) == :normal
      assert_receive {:client_closed, ^conn}
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "the stop of the holder of an open socket starts the closing handshake", %{url: url} do
      test = self()

      holder =
        spawn(fn ->
          socket = WebSocket.new(url)
          WebSocket.onclose(socket, fn _event -> send(test, :close_event) end)
          send(test, {:socket, socket})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:socket, socket}
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      ref = monitor(socket)
      wait_open(socket)
      send(holder, :stop)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      assert WebSocket.ready_state(socket) == WebSocket.closing()
      :ok = Server.send_bytes(conn, close_frame(1000))
      :ok = Server.close_conn(conn)
      assert stopped(ref) == :normal
      refute_received :close_event
    end

    test "Web.using/2 closes the socket", %{url: url} do
      require Web
      {socket, conn} = open(url)

      Web.using used <- socket do
        assert WebSocket.ready_state(used) == WebSocket.open()
      end

      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      assert Web.Symbol.Protocol.symbol(socket, :iterator, []) == :unsupported
    end
  end

  describe "the connection" do
    test "a stop of the connector before the response fails the connection", %{url: url} do
      {socket, _conn, _head} = connect(url)
      connector = :sys.get_state(socket.address).conn.pid
      Process.exit(connector, :kill)
      assert_failed()
    end

    test "a stop of the writer closes the connection with 1006", %{url: url} do
      {socket, conn} = open(url)
      writer = :sys.get_state(socket.address).conn.pid
      Process.exit(writer, :kill)
      assert_receive {:event, "close", %{was_clean: false, code: 1006}, 3}
      refute_received {:event, "error", _event, _state}
      assert_receive {:client_closed, ^conn}
    end

    test "an error of the socket closes the connection with 1006", %{url: url} do
      {socket, _conn} = open(url)
      tcp = :sys.get_state(socket.address).conn.socket
      send(socket.address, {:tcp_error, tcp, :etimedout})
      assert_receive {:event, "close", %{was_clean: false, code: 1006}, 3}
    end

    test "a write that fails closes the connection, and the bytes stay", %{url: url} do
      {socket, _conn} = open(url)
      tcp = :sys.get_state(socket.address).conn.socket
      # The socket closes with no message to the engine: the next write
      # fails.
      :ok = :gen_tcp.close(tcp)
      :ok = WebSocket.send(socket, "lost")
      assert_receive {:event, "close", %{was_clean: false, code: 1006}, 3}
      assert WebSocket.buffered_amount(socket) == 4
    end

    test "a message of a different process has no effect", %{url: url} do
      {socket, conn} = open(url)
      send(socket.address, :unknown_message)
      :ok = Server.send_bytes(conn, Server.frame(0x1, "still open"))
      assert_receive {:event, "message", %{data: "still open"}, 1}
    end

    test "a close between the response and the open fails the connection", %{url: url} do
      {socket, conn, head} = connect(url)
      # The engine stops until the result of the handshake is in its
      # mailbox. Then close/3 changes the state first.
      true = :erlang.suspend_process(socket.address)
      :ok = Server.send_bytes(conn, Server.response(head))

      wait_message(socket.address, fn message ->
        match?({_ref, {:open, _socket, _result}}, message)
      end)

      :ok = WebSocket.close(socket)
      true = :erlang.resume_process(socket.address)
      assert_failed()
      refute_received {:event, "open", _event, _state}
      assert_receive {:client_closed, ^conn}
    end

    test "the bytes after the close frame of the server go", %{url: url} do
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, close_frame(1000))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "late"), Server.frame(0x3, "")])
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", %{was_clean: true, code: 1000}, 3}
      refute_received {:event, "message", _event, _state}
    end

    # RFC 6455, section 5.5.3: a client that did not send the pong of a
    # ping can send one pong for the last ping. The writer stops here, as
    # for a server that does not read.
    test "the writer has one pong: the pings that come while it waits get one pong",
         %{url: url} do
      {socket, conn} = open(url)
      writer = :sys.get_state(socket.address).conn.pid
      true = :erlang.suspend_process(writer)
      payloads = for n <- 1..4, do: :binary.copy(Integer.to_string(n), 100)
      pings = for payload <- payloads, do: Server.frame(0x9, payload)
      :ok = Server.send_bytes(conn, [pings, Server.frame(0x1, "after")])
      assert_receive {:event, "message", %{data: "after"}, 1}

      assert {:next, last} = :sys.get_state(socket.address).pong
      assert last == List.last(payloads)
      # The pong that waits is a copy: it does not keep the read.
      assert :binary.referenced_byte_size(last) == 100
      assert Process.info(writer, :message_queue_len) == {:message_queue_len, 1}

      true = :erlang.resume_process(writer)
      [first, _second, _third, fourth] = payloads
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: ^first}}
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: ^fourth}}
      refute_received {:client_frame, ^conn, %{opcode: 0xA}}
      await_pong(socket, nil)

      # A ping after the notice of the pong gets its pong at once.
      :ok = Server.send_bytes(conn, Server.frame(0x9, "5"))
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: "5"}}
    end

    test "after its close frame, the ping that waits gets no pong", %{url: url} do
      {socket, conn} = open(url)
      writer = :sys.get_state(socket.address).conn.pid
      true = :erlang.suspend_process(writer)
      :ok = Server.send_bytes(conn, [Server.frame(0x9, "1"), Server.frame(0x9, "2")])
      await_pong(socket, {:next, "2"})
      :ok = WebSocket.close(socket)
      true = :erlang.resume_process(writer)
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: "1"}}
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      await_pong(socket, nil)
      refute_received {:client_frame, ^conn, %{opcode: 0xA}}
      :ok = Server.send_bytes(conn, close_frame(1000))
      :ok = Server.close_conn(conn)
      assert_receive {:event, "close", %{was_clean: true}, 3}
    end

    test "sends no pong after its close frame", %{url: url} do
      {socket, conn} = open(url)
      :ok = WebSocket.close(socket)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      # The frame that is not valid makes the client close the connection
      # after each frame that it sends.
      :ok = Server.send_bytes(conn, [Server.frame(0x9, "ping"), Server.frame(0x3, "")])
      assert_receive {:client_closed, ^conn}
      refute_received {:client_frame, ^conn, %{opcode: 0xA}}
      assert_failed()
    end
  end

  # Waits until the pong of the engine has the value.
  defp await_pong(socket, pong) do
    if :sys.get_state(socket.address).pong != pong, do: await_pong(socket, pong)
  end

  # Waits until the mailbox of the process has a message that the function
  # accepts.
  defp wait_message(pid, fun) do
    {:messages, messages} = Process.info(pid, :messages)
    if Enum.any?(messages, fun), do: :ok, else: wait_message(pid, fun)
  end

  describe "Web.CloseEvent" do
    test "converts the code as an unsigned short" do
      assert Web.CloseEvent.new("close", code: 65_537).code == 1
      assert Web.CloseEvent.new("close", code: -1).code == 65_535
      assert Web.CloseEvent.new("close", code: 1000.9).code == 1000
      assert Web.CloseEvent.new("close", reason: <<255>>).reason == "\uFFFD"
      assert_raise Web.TypeError, fn -> Web.CloseEvent.new("close", code: "1000") end
      assert_raise Web.TypeError, fn -> Web.CloseEvent.new("close", reason: 1) end
    end
  end

  # A dispatcher that fails each request with a WebSocketError.
  defmodule ErrorDispatcher do
    @moduledoc false
    @behaviour Web.Dispatcher

    def fetch(_request), do: {:error, Web.WebSocketError.new("closed", close_code: 4000)}
  end

  describe "Web.WebSocketError" do
    test "is a DOMException: fetch rejects with it as with a DOMException" do
      request = %{Web.Request.new("mock://error") | dispatcher: ErrorDispatcher}

      assert %Web.WebSocketError{message: "closed", close_code: 4000} =
               catch_exit(Web.await(Web.fetch(request)))
    end

    test "raise/2, and the checks of the options" do
      assert_raise Web.WebSocketError, "x", fn -> raise Web.WebSocketError, message: "x" end
      error = catch_error(raise Web.WebSocketError, message: "y", close_code: 3000, reason: "r")
      assert {error.close_code, error.reason} == {3000, "r"}
      assert Web.WebSocketError.new().message == ""
      # `[EnforceRange] unsigned short`: the integer part of a number.
      assert Web.WebSocketError.new("", close_code: 3000.7).close_code == 3000
      assert Web.WebSocketError.new("", %{reason: <<255>>}).reason == "\uFFFD"

      assert %Web.DOMException{name: "SyntaxError"} =
               catch_error(Web.WebSocketError.new("", reason: :binary.copy("a", 124)))

      for init <- [[close_code: 70_000], [close_code: "1000"], [reason: 1], :x] do
        assert_raise Web.TypeError, fn ->
          Web.WebSocketError.new("", Process.get(:no_key, init))
        end
      end
    end

    test "a clone keeps the fields" do
      error = Web.WebSocketError.new("m", close_code: 3000, reason: "r")
      assert Web.structured_clone(error) == error
    end
  end

  defp wait_open(socket) do
    if WebSocket.ready_state(socket) == WebSocket.open() do
      :ok
    else
      _state = :sys.get_state(socket.address)
      wait_open(socket)
    end
  end
end
