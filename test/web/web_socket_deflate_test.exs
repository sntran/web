defmodule Web.WebSocketDeflateTest do
  # The extension `permessage-deflate` (RFC 7692) of `Web.WebSocket`: with
  # the scripted server for each byte, and with Bandit for a real server.
  use ExUnit.Case, async: true

  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket
  alias Web.WebSocketStream

  defp listen(socket) do
    test = self()

    Enum.reduce(["open", "message", "error", "close"], socket, fn type, socket ->
      WebSocket.add_event_listener(socket, type, fn event -> send(test, {:event, type, event}) end)
    end)
  end

  # A connection of the scripted server with the extension of the response.
  defp open(url, extension) do
    socket = url |> WebSocket.new() |> listen()
    assert_receive {:web_socket_request, conn, head}

    assert Server.header(head, "sec-websocket-extensions") ==
             "permessage-deflate; client_max_window_bits"

    extra = if extension, do: [{"Sec-WebSocket-Extensions", extension}], else: []
    :ok = Server.send_bytes(conn, Server.response(head, extra))
    assert_receive {:event, "open", _open}
    {socket, conn}
  end

  defp server_inflate do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, -15)
    z
  end

  defp inflate(z, data), do: IO.iodata_to_binary(:zlib.inflate(z, data <> <<0, 0, 0xFF, 0xFF>>))

  defp assert_failed(conn, code) do
    expected = <<code::16>>
    assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ^expected}}
    assert_receive {:event, "error", _error}
    assert_receive {:event, "close", %{was_clean: false, code: 1006}}
  end

  describe "the scripted server" do
    setup do
      %{url: Server.start().url <> "/deflate"}
    end

    test "the client compresses each message, with the context of the earlier ones", %{url: url} do
      {socket, conn} = open(url, "permessage-deflate")
      text = :binary.copy("compress me ", 50)
      WebSocket.send(socket, text)
      WebSocket.send(socket, text)
      WebSocket.send(socket, Web.Uint8Array.from(<<1, 2, 3>>))
      z = server_inflate()

      assert_receive {:client_frame, ^conn, %{rsv: 4, opcode: 0x1, fin: true, payload: first}}
      assert_receive {:client_frame, ^conn, %{rsv: 4, opcode: 0x1, payload: second}}
      assert_receive {:client_frame, ^conn, %{rsv: 4, opcode: 0x2, payload: third}}
      assert byte_size(second) < byte_size(first)
      assert inflate(z, first) == text
      assert inflate(z, second) == text
      assert inflate(z, third) == <<1, 2, 3>>
    end

    # The deflate context of zlib has approximately 256 KiB: a connection
    # that sends no message does not keep one.
    test "the deflate context comes with the first message", %{url: url} do
      {socket, conn} = open(url, "permessage-deflate")
      assert %{deflate: {:unused, 15}} = :sys.get_state(socket.address).deflate
      WebSocket.send(socket, "first")
      assert_receive {:client_frame, ^conn, %{rsv: 4, payload: payload}}
      assert inflate(server_inflate(), payload) == "first"
      assert %{deflate: deflate} = :sys.get_state(socket.address).deflate
      assert is_reference(deflate)
    end

    test "client_no_context_takeover: each message has a new context", %{url: url} do
      {socket, conn} = open(url, "permessage-deflate; client_no_context_takeover")
      text = :binary.copy("compress me ", 50)
      WebSocket.send(socket, text)
      WebSocket.send(socket, text)
      assert_receive {:client_frame, ^conn, %{rsv: 4, payload: first}}
      assert_receive {:client_frame, ^conn, %{rsv: 4, payload: ^first}}
      assert inflate(server_inflate(), first) == text
    end

    test "client_max_window_bits=8: the client sends no compressed message", %{url: url} do
      {socket, conn} = open(url, "permessage-deflate; client_max_window_bits=8")
      WebSocket.send(socket, "plain")
      assert_receive {:client_frame, ^conn, %{rsv: 0, payload: "plain"}}
    end

    test "with no extension in the response, the client compresses nothing", %{url: url} do
      {socket, conn} = open(url, nil)
      assert WebSocket.extensions(socket) == ""
      WebSocket.send(socket, "plain")
      assert_receive {:client_frame, ^conn, %{rsv: 0, payload: "plain"}}
    end

    test "decompresses the messages of the server, also in fragments", %{url: url} do
      {_socket, conn} = open(url, "permessage-deflate; server_no_context_takeover")
      data = Server.deflate("hello server")
      <<part1::binary-size(3), part2::binary>> = data

      :ok =
        Server.send_bytes(conn, [
          Server.frame(0x1, data, rsv: 4),
          Server.frame(0x1, part1, rsv: 4, fin: false),
          Server.frame(0x9, "between"),
          Server.frame(0x0, part2),
          Server.frame(0x1, "not compressed")
        ])

      assert_receive {:event, "message", %{data: "hello server"}}
      assert_receive {:event, "message", %{data: "hello server"}}
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: "between"}}
      assert_receive {:event, "message", %{data: "not compressed"}}
    end

    test "a server window of 9 bits", %{url: url} do
      {_socket, conn} = open(url, "permessage-deflate; server_max_window_bits=9")
      text = :crypto.strong_rand_bytes(3_000) |> Base.encode64()
      :ok = Server.send_bytes(conn, Server.frame(0x1, Server.deflate(text, 9), rsv: 4))
      assert_receive {:event, "message", %{data: ^text}}
    end

    test "a compressed text that is not UTF-8 fails with 1007", %{url: url} do
      {_socket, conn} = open(url, "permessage-deflate")
      :ok = Server.send_bytes(conn, Server.frame(0x1, Server.deflate(<<"a", 255>>), rsv: 4))
      assert_failed(conn, 1007)
    end

    test "data that is not valid DEFLATE fails with 1002", %{url: url} do
      {_socket, conn} = open(url, "permessage-deflate")
      :ok = Server.send_bytes(conn, Server.frame(0x2, <<0xFF, 0xFF, 0xFF, 0xFF>>, rsv: 4))
      assert_failed(conn, 1002)
    end

    test "RSV1 on a continuation frame fails with 1002", %{url: url} do
      {_socket, conn} = open(url, "permessage-deflate")
      data = Server.deflate("abc")

      :ok =
        Server.send_bytes(conn, [
          Server.frame(0x1, data, rsv: 4, fin: false),
          Server.frame(0x0, "", rsv: 4)
        ])

      assert_failed(conn, 1002)
    end

    test "RSV1 on a control frame fails with 1002", %{url: url} do
      {_socket, conn} = open(url, "permessage-deflate")
      :ok = Server.send_bytes(conn, Server.frame(0x9, "", rsv: 4))
      assert_failed(conn, 1002)
    end

    test "a parameter that is not valid fails the connection", %{url: url} do
      for extension <- [
            "permessage-deflate; client_max_window_bits=7",
            "permessage-deflate; server_max_window_bits",
            "permessage-deflate; foo",
            "permessage-deflate, permessage-deflate"
          ] do
        socket = url |> WebSocket.new() |> listen()
        assert_receive {:web_socket_request, conn, head}

        :ok =
          Server.send_bytes(
            conn,
            Server.response(head, [{"Sec-WebSocket-Extensions", extension}])
          )

        assert_receive {:event, "error", _error}
        assert_receive {:event, "close", %{code: 1006}}
        assert WebSocket.extensions(socket) == ""
      end
    end

    test "the compressed message of a WebSocketStream", %{url: url} do
      stream = WebSocketStream.new(url)
      assert_receive {:web_socket_request, conn, head}
      extra = [{"Sec-WebSocket-Extensions", "permessage-deflate"}]
      :ok = Server.send_bytes(conn, Server.response(head, extra))

      assert {:fulfilled, %{readable: readable, extensions: "permessage-deflate"}} =
               Web.Promise.wait(stream.opened)

      :ok = Server.send_bytes(conn, Server.frame(0x2, Server.deflate(<<9, 9>>), rsv: 4))
      reader = Web.ReadableStream.get_reader(readable)
      %{value: value} = Web.await(Web.ReadableStreamDefaultReader.read(reader))
      assert Web.Uint8Array.to_binary(value) == <<9, 9>>
    end
  end

  describe "Bandit" do
    defp bandit_open(server, protocols \\ []) do
      socket = (server.url <> "/echo") |> WebSocket.new(protocols) |> listen()
      wait_open(socket)
      socket
    end

    # Bandit answers at once: the event open can fire before `listen/1`
    # adds the listener (see "Listeners" in `Web.WebSocket`). A socket that
    # is CONNECTING after `listen/1` fires the event later. The event of an
    # earlier socket of the test can stay in the mailbox: the target tells
    # the socket.
    defp wait_open(socket) do
      if WebSocket.ready_state(socket) == WebSocket.connecting(),
        do: assert_receive({:event, "open", %{target: ^socket}}, 5_000)

      assert WebSocket.ready_state(socket) == WebSocket.open()
    end

    test "echoes the compressed messages of each type" do
      server = Server.start_bandit()
      socket = bandit_open(server)
      assert WebSocket.extensions(socket) =~ "permessage-deflate"

      big = :binary.copy("0123456789", 30_000)
      WebSocket.send(socket, "hello")
      WebSocket.send(socket, big)
      WebSocket.send(socket, Web.ArrayBuffer.new(<<0, 1, 2>>))
      WebSocket.send(socket, Web.Blob.new(["blob"]))

      assert_receive {:event, "message", %{data: "hello", origin: origin}}
      assert origin == server.url
      assert_receive {:event, "message", %{data: ^big}}
      assert_receive {:event, "message", %{data: %Web.Blob{} = blob}}
      assert Web.await(Web.Blob.bytes(blob)) |> Web.Uint8Array.to_binary() == <<0, 1, 2>>
      assert_receive {:event, "message", %{data: %Web.Blob{} = blob}}
      assert Web.await(Web.Blob.text(blob)) == "blob"
    end

    test "with no compression" do
      socket = bandit_open(Server.start_bandit(compress: false))
      assert WebSocket.extensions(socket) == ""
      WebSocket.binary_type(socket, "arraybuffer")
      WebSocket.send(socket, Web.Uint8Array.from(<<7>>))
      assert_receive {:event, "message", %{data: %Web.ArrayBuffer{} = buffer}}
      assert Web.ArrayBuffer.data(buffer) == <<7>>
    end

    test "the subprotocol of the server" do
      socket = bandit_open(Server.start_bandit(protocol: "chat"), ["chat", "other"])
      assert WebSocket.protocol(socket) == "chat"
    end

    test "answers a ping, and gets the messages in sequence" do
      socket = bandit_open(Server.start_bandit())
      WebSocket.send(socket, "ping")
      assert_receive {:event, "message", %{data: "pinged"}}
      WebSocket.send(socket, "many 50")

      for n <- 1..50 do
        expected = Integer.to_string(n)
        assert_receive {:event, "message", %{data: ^expected}}
      end
    end

    test "the closing handshake of the client and of the server" do
      socket = bandit_open(Server.start_bandit())
      # The close event has the code of the close frame of the server:
      # Bandit answers with 1000.
      WebSocket.close(socket, 3001, "done")
      assert_receive {:event, "close", %{was_clean: true, code: 1000, reason: ""}}

      socket = bandit_open(Server.start_bandit())
      WebSocket.send(socket, "close 4001 server done")
      assert_receive {:event, "close", %{was_clean: true, code: 4001, reason: "server done"}}

      socket = bandit_open(Server.start_bandit())
      WebSocket.send(socket, "close")
      assert_receive {:event, "close", close}
      assert {close.was_clean, close.code} == {true, 1000}
      assert WebSocket.ready_state(socket) == WebSocket.closed()
    end

    test "a WebSocketStream echoes each chunk" do
      server = Server.start_bandit()
      stream = WebSocketStream.new(server.url <> "/echo", protocols: [])
      assert {:fulfilled, info} = Web.Promise.wait(stream.opened)
      writer = Web.WritableStream.get_writer(info.writable)
      reader = Web.ReadableStream.get_reader(info.readable)
      Web.await(Web.WritableStreamDefaultWriter.write(writer, "text"))
      Web.await(Web.WritableStreamDefaultWriter.write(writer, Web.Uint8Array.from(<<5>>)))
      assert %{value: "text"} = Web.await(Web.ReadableStreamDefaultReader.read(reader))
      assert %{value: bytes} = Web.await(Web.ReadableStreamDefaultReader.read(reader))
      assert Web.Uint8Array.to_binary(bytes) == <<5>>
      :ok = WebSocketStream.close(stream, close_code: 1000, reason: "end")
      assert Web.Promise.wait(stream.closed) == {:fulfilled, %{close_code: 1000, reason: ""}}
    end
  end
end
