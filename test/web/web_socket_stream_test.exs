defmodule Web.WebSocketStreamTest do
  # The tests of `Web.WebSocketStream` with the scripted server of
  # `Web.TestWebSocketServer`.
  use ExUnit.Case, async: true

  alias Web.Internal.WebSocket, as: Engine
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.LazyProcess
  alias Web.Test.Signals
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocketError
  alias Web.WebSocketStream
  alias Web.WritableStream
  alias Web.WritableStreamDefaultWriter, as: Writer

  doctest Web.WebSocketStream

  setup do
    server = Server.start()
    %{server: server, url: server.url <> "/stream"}
  end

  defp connect(url, options \\ []) do
    stream = WebSocketStream.new(url, options)
    assert_receive {:web_socket_request, conn, head}
    {stream, conn, head}
  end

  defp open(url, options \\ [], extra \\ []) do
    {stream, conn, head} = connect(url, options)
    :ok = Server.send_bytes(conn, Server.response(head, extra))
    assert {:fulfilled, info} = Web.Promise.wait(stream.opened)
    {stream, conn, info}
  end

  defp read(reader), do: Web.await(Reader.read(reader))

  defp close_frame(code, reason \\ ""), do: Server.frame(0x8, <<code::16, reason::binary>>)

  # The engine has the monitor when this returns: see `Web.Test.Signals`.
  defp monitor(stream), do: Signals.monitor(stream.address)

  describe "new/2" do
    test "opens the connection with the subprotocol and the extensions", %{url: url} do
      {stream, conn, head} = connect(url, protocols: ["a", "b"])
      assert Server.header(head, "sec-websocket-protocol") == "a, b"
      assert stream.url == url

      extra = [
        {"Sec-WebSocket-Protocol", "a"},
        {"Sec-WebSocket-Extensions", "permessage-deflate; client_max_window_bits=10"}
      ]

      :ok = Server.send_bytes(conn, Server.response(head, extra))
      assert {:fulfilled, info} = Web.Promise.wait(stream.opened)
      assert %{protocol: "a", extensions: "permessage-deflate; client_max_window_bits=10"} = info
      assert %ReadableStream{} = info.readable
      assert %WritableStream{} = info.writable
    end

    test "rejects the two promises when the connection fails", %{url: url} do
      {stream, conn, _head} = connect(url)
      :ok = Server.close_conn(conn)

      assert {:rejected, %WebSocketError{close_code: nil, reason: ""}} =
               Web.Promise.wait(stream.opened)

      assert {:rejected, %WebSocketError{close_code: 1006, reason: ""} = error} =
               Web.Promise.wait(stream.closed)

      assert error.name == "WebSocketError"
    end

    test "checks the options" do
      assert_raise Web.TypeError, fn ->
        WebSocketStream.new("ws://127.0.0.1:1", protocols: "a")
      end

      assert_raise Web.TypeError, fn ->
        WebSocketStream.new("ws://127.0.0.1:1", protocols: [:a])
      end

      assert_raise Web.TypeError, fn -> WebSocketStream.new("ws://127.0.0.1:1", signal: :x) end

      assert_raise Web.TypeError, fn ->
        WebSocketStream.new("ws://127.0.0.1:1", Process.get(:no_key, :x))
      end

      assert %Web.DOMException{name: "SyntaxError"} =
               catch_error(WebSocketStream.new("ws://127.0.0.1:1", %{protocols: ["a", "A"]}))

      assert %Web.DOMException{name: "SyntaxError"} =
               catch_error(WebSocketStream.new("ws://127.0.0.1:1/#x"))
    end

    # A crash report or a log can have the inspect output of the handle.
    test "the inspect output has [REDACTED] in the place of the password", %{url: url} do
      url = String.replace(url, "ws://", "ws://user:s3cret@")
      stream = WebSocketStream.new(url)

      assert inspect(stream) =~ ~s(url: "ws://user:[REDACTED]@)
      refute inspect(stream) =~ "s3cret"
      assert stream.url == url
      WebSocketStream.close(stream)
    end
  end

  describe "the signal" do
    test "a signal that aborted rejects the promises with its reason, with no connection" do
      controller = Web.AbortController.new()
      Web.AbortController.abort(controller, :stop)
      stream = WebSocketStream.new("ws://127.0.0.1:1", signal: controller.signal)
      assert stream.address == nil
      assert Web.Promise.wait(stream.opened) == {:rejected, :stop}
      assert Web.Promise.wait(stream.closed) == {:rejected, :stop}
      assert WebSocketStream.close(stream) == :ok
    end

    test "an abort during the handshake fails the connection", %{url: url} do
      controller = Web.AbortController.new()
      {stream, conn, _head} = connect(url, signal: controller.signal)
      ref = monitor(stream)
      Web.AbortController.abort(controller, :stop)
      assert Web.Promise.wait(stream.opened) == {:rejected, :stop}
      assert Web.Promise.wait(stream.closed) == {:rejected, :stop}
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      assert_receive {:client_closed, ^conn}
    end

    test "an abort after the open has no effect", %{url: url} do
      controller = Web.AbortController.new()
      {stream, conn, _info} = open(url, signal: controller.signal)
      Web.AbortController.abort(controller, :stop)
      :ok = Server.send_bytes(conn, close_frame(1000))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      :ok = Server.close_conn(conn)
      assert {:fulfilled, %{close_code: 1000, reason: ""}} = Web.Promise.wait(stream.closed)
    end

    # Before the fix, the algorithm stayed on the signal until the abort,
    # or until the process that made the stream stopped (audit M-11).
    test "the abort algorithm leaves the signal at the open", %{url: url} do
      controller = Web.AbortController.new()
      {stream, conn, head} = connect(url, signal: controller.signal)
      assert algorithms(controller.signal, 1, 0) == 1
      :ok = Server.send_bytes(conn, Server.response(head))
      assert {:fulfilled, _info} = Web.Promise.wait(stream.opened)
      assert algorithms(controller.signal, 0, 1_000) == 0
      WebSocketStream.close(stream)
    end

    test "the abort algorithm leaves the signal when the handshake fails", %{url: url} do
      controller = Web.AbortController.new()
      {stream, conn, _head} = connect(url, signal: controller.signal)
      :ok = Server.close_conn(conn)
      assert {:rejected, %WebSocketError{}} = Web.Promise.wait(stream.opened)
      assert algorithms(controller.signal, 0, 1_000) == 0
    end

    test "a handle after the end of the handshake leaves the signal at once", %{url: url} do
      controller = Web.AbortController.new()
      signal = controller.signal
      {stream, _conn, _info} = open(url)
      algorithm = {Engine, :abort_handshake, [stream.address, stream.cells]}

      assert {:ok, handle} =
               Web.AbortSignal.__add_algorithm__(signal, algorithm, stream.address, make_ref())

      # A handle with different cells, and a handle that is not a handle,
      # have no effect.
      :ok = Engine.watch_handshake(stream.address, :atomics.new(1, []), handle)
      :ok = Engine.watch_handshake(stream.address, stream.cells, :handle)
      _state = :sys.get_state(stream.address)
      assert algorithms(signal, 1, 0) == 1

      :ok = Engine.watch_handshake(stream.address, stream.cells, handle)
      assert algorithms(signal, 0, 1_000) == 0
      WebSocketStream.close(stream)
    end
  end

  # The number of algorithms of the signal, when the signal handled the
  # casts of the engine.
  defp algorithms(signal, expected, attempts) do
    size = algorithm_count(LazyProcess.state(signal))

    if size != expected and attempts > 0,
      do: algorithms(signal, expected, attempts - 1),
      else: size
  end

  # A signal with no algorithm has no process.
  defp algorithm_count(nil), do: 0
  defp algorithm_count(state), do: :gb_trees.size(state.algorithms)

  describe "the readable side" do
    test "gives one chunk for each message", %{url: url} do
      {_stream, conn, info} = open(url)
      reader = ReadableStream.get_reader(info.readable)

      :ok =
        Server.send_bytes(conn, [
          Server.frame(0x1, "text"),
          Server.frame(0x2, <<1, 2>>),
          Server.frame(0x1, "a", fin: false),
          Server.frame(0x0, "b")
        ])

      assert read(reader) == %{value: "text", done: false}
      assert %{value: %Web.Uint8Array{} = bytes, done: false} = read(reader)
      assert Web.Uint8Array.to_binary(bytes) == <<1, 2>>
      assert read(reader) == %{value: "ab", done: false}
    end

    test "reads a message from the network only when the stream wants a chunk", %{url: url} do
      {stream, conn, info} = open(url)
      # The queue of the readable side has space for one chunk.
      assert ReadableStream.get_desired_size(info.readable.controller_pid) == 1
      reader = ReadableStream.get_reader(info.readable)
      frames = for n <- 1..5, do: Server.frame(0x1, Integer.to_string(n))
      :ok = Server.send_bytes(conn, frames)
      assert read(reader) == %{value: "1", done: false}

      # The stream keeps one message, and the process has no pull: the other
      # frames stay in the decoder or in the socket.
      state = wait_full(stream, info.readable)
      assert state.stream.pull == nil
      assert ReadableStream.get_desired_size(state.stream.readable) == 0

      for n <- 2..5, do: assert(read(reader) == %{value: Integer.to_string(n), done: false})
    end

    # L-18: a pull of a different process took the end of the pull of the
    # readable stream.
    test "a pull of a process that is not the readable stream has no effect", %{url: url} do
      {stream, conn, info} = open(url)
      pull = :sys.get_state(stream.address).stream.pull
      send(stream.address, {:web_stream_pull, make_ref(), self()})
      assert :sys.get_state(stream.address).stream.pull == pull

      reader = ReadableStream.get_reader(info.readable)
      :ok = Server.send_bytes(conn, Server.frame(0x1, "text"))
      assert read(reader) == %{value: "text", done: false}
    end

    test "a cancel with a WebSocketError sends its code and reason", %{url: url} do
      {stream, conn, info} = open(url)
      error = WebSocketError.new("", close_code: 4000, reason: "cancel")
      Web.await(ReadableStream.cancel(info.readable, error))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<4000::16, "cancel">>}}
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "late"), close_frame(4000, "ok")])
      :ok = Server.close_conn(conn)
      assert {:fulfilled, %{close_code: 4000, reason: "ok"}} = Web.Promise.wait(stream.closed)
    end

    test "a cancel with a different reason sends no code", %{url: url} do
      {_stream, conn, info} = open(url)
      Web.await(ReadableStream.cancel(info.readable, :other))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
    end

    test "a cancel with an error of the server sends no code", %{url: url} do
      {_stream, conn, info} = open(url)
      error = WebSocketError.__new__("", close_code: 1006, reason: "")
      Web.await(ReadableStream.cancel(info.readable, error))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
    end
  end

  # The queue of the readable side is full: the stream does not pull. Then
  # the state of the process after it handled its messages: no pull, and no
  # read.
  defp wait_full(stream, readable) do
    if ReadableStream.get_desired_size(readable.controller_pid) > 0,
      do: wait_full(stream, readable),
      else: wait_idle(stream)
  end

  defp wait_active(stream) do
    if :sys.get_state(stream.address).active, do: :ok, else: wait_active(stream)
  end

  defp wait_idle(stream) do
    state = :sys.get_state(stream.address)
    if state.stream.pull == nil and state.active == false, do: state, else: wait_idle(stream)
  end

  describe "the writable side" do
    test "sends one message for each chunk", %{url: url} do
      {_stream, conn, info} = open(url)
      writer = WritableStream.get_writer(info.writable)
      assert Web.await(Writer.write(writer, "text")) == :ok
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: "text", masked: true}}
      Web.await(Writer.write(writer, Web.Uint8Array.from(<<1>>)))
      assert_receive {:client_frame, ^conn, %{opcode: 0x2, payload: <<1>>}}
      Web.await(Writer.write(writer, Web.ArrayBuffer.new(<<2>>)))
      assert_receive {:client_frame, ^conn, %{opcode: 0x2, payload: <<2>>}}
      Web.await(Writer.write(writer, <<"a", 255>>))
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: "a�"}}
    end

    test "rejects a chunk that is not a string or bytes", %{url: url} do
      {_stream, _conn, info} = open(url)
      writer = WritableStream.get_writer(info.writable)
      assert {:rejected, %Web.TypeError{}} = Web.Promise.wait(Writer.write(writer, 42))
    end

    test "rejects a resizable buffer and a view of one", %{url: url} do
      buffer = Web.ArrayBuffer.new("ab", max_byte_length: 4)

      # The rejection errors the writable side: each chunk has its own socket.
      for chunk <- [buffer, Web.Uint8Array.new(buffer)] do
        {_stream, _conn, info} = open(url)
        writer = WritableStream.get_writer(info.writable)

        assert {:rejected,
                %Web.TypeError{message: "The chunk cannot be a resizable ArrayBuffer."}} =
                 Web.Promise.wait(Writer.write(writer, chunk))
      end
    end

    test "a close of the writable side closes the socket", %{url: url} do
      {stream, conn, info} = open(url)
      writer = WritableStream.get_writer(info.writable)
      Web.await(Writer.write(writer, "last"))
      Web.await(Writer.close(writer))
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: "last"}}
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      :ok = Server.send_bytes(conn, close_frame(1000))
      :ok = Server.close_conn(conn)
      assert {:fulfilled, %{close_code: 1000}} = Web.Promise.wait(stream.closed)
    end

    test "an abort with a WebSocketError sends its code and reason", %{url: url} do
      {_stream, conn, info} = open(url)
      error = WebSocketError.new("", close_code: 3000, reason: "abort")
      Web.await(WritableStream.abort(info.writable, error))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<3000::16, "abort">>}}
    end

    test "a write after the close starts sends nothing", %{url: url} do
      {stream, conn, info} = open(url)
      writer = WritableStream.get_writer(info.writable)
      :ok = WebSocketStream.close(stream)
      assert Web.await(Writer.write(writer, "late")) == :ok
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      refute_received {:client_frame, ^conn, %{opcode: 0x1}}
    end
  end

  describe "the close" do
    test "a clean close closes the readable side and errors the writable side", %{url: url} do
      {stream, conn, info} = open(url)
      reader = ReadableStream.get_reader(info.readable)
      writer = WritableStream.get_writer(info.writable)
      :ok = WebSocketStream.close(stream, close_code: 3000, reason: "bye")
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<3000::16, "bye">>}}
      :ok = Server.send_bytes(conn, close_frame(3000, "ok"))
      :ok = Server.close_conn(conn)
      assert Web.Promise.wait(stream.closed) == {:fulfilled, %{close_code: 3000, reason: "ok"}}
      # The process closed the readable side: the reader gets the end with
      # no pull.
      assert {:fulfilled, _closed} = Web.Promise.wait(Reader.closed(reader))
      assert read(reader) == %{value: nil, done: true}

      assert {:rejected, %Web.DOMException{name: "InvalidStateError"}} =
               Web.Promise.wait(Writer.write(writer, "x"))
    end

    test "a close that is not clean errors the two sides", %{url: url} do
      {stream, conn, info} = open(url)
      reader = ReadableStream.get_reader(info.readable)
      writer = WritableStream.get_writer(info.writable)
      :ok = Server.close_conn(conn)

      assert {:rejected, %WebSocketError{close_code: 1006} = error} =
               Web.Promise.wait(stream.closed)

      assert {:rejected, ^error} = Web.Promise.wait(Reader.read(reader))
      assert {:rejected, ^error} = Web.Promise.wait(Writer.write(writer, "x"))
    end

    test "a failure during a pull ends the pull", %{url: url} do
      {stream, conn, info} = open(url)
      reader = ReadableStream.get_reader(info.readable)
      pending = Reader.read(reader)
      :ok = Server.send_bytes(conn, Server.frame(0x3, ""))
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1002::16>>}}
      assert {:rejected, %WebSocketError{close_code: 1006}} = Web.Promise.wait(stream.closed)
      assert {:rejected, %WebSocketError{}} = Web.Promise.wait(pending)
    end

    test "the server first: the messages before the close frame stay", %{url: url} do
      {stream, conn, info} = open(url)
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "a"), close_frame(1001, "away")])
      reader = ReadableStream.get_reader(info.readable)
      assert read(reader) == %{value: "a", done: false}
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1001::16>>}}
      :ok = Server.close_conn(conn)
      assert Web.Promise.wait(stream.closed) == {:fulfilled, %{close_code: 1001, reason: "away"}}
      assert read(reader) == %{value: nil, done: true}
    end

    test "a clean close keeps the chunks of the queue", %{url: url} do
      {stream, conn, info} = open(url)
      :ok = Server.send_bytes(conn, Server.frame(0x1, "queued"))
      # The queue is full: the stream does not pull, and the process reads
      # no frame. The close makes the process read again.
      _state = wait_full(stream, info.readable)
      :ok = WebSocketStream.close(stream)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "dropped"), close_frame(1000)])
      :ok = Server.close_conn(conn)
      assert {:fulfilled, %{close_code: 1000}} = Web.Promise.wait(stream.closed)
      reader = ReadableStream.get_reader(info.readable)
      assert read(reader) == %{value: "queued", done: false}
      assert read(reader) == %{value: nil, done: true}
    end

    test "a write at the stop of the process completes", %{url: url} do
      {stream, conn, info} = open(url)
      writer = WritableStream.get_writer(info.writable)
      engine = stream.address
      # The engine gets the close of the connection before the write. The
      # socket sends the close only after the engine asked for bytes.
      wait_active(stream)
      true = :erlang.suspend_process(engine)
      :ok = Server.close_conn(conn)
      wait_message(engine, &match?({:tcp_closed, _socket}, &1))
      write = Writer.write(writer, "late")
      wait_message(engine, &match?({:"$gen_call", _from, {:write, _cells, _opcode, _bytes}}, &1))
      true = :erlang.resume_process(engine)
      assert Web.Promise.wait(write) == {:fulfilled, :ok}
      assert {:rejected, %WebSocketError{close_code: 1006}} = Web.Promise.wait(stream.closed)
    end

    test "a close during the handshake fails the connection", %{url: url} do
      {stream, conn, _head} = connect(url)
      :ok = WebSocketStream.close(stream, close_code: 1000)
      assert {:rejected, %WebSocketError{}} = Web.Promise.wait(stream.opened)
      assert {:rejected, %WebSocketError{close_code: 1006}} = Web.Promise.wait(stream.closed)
      assert_receive {:client_closed, ^conn}
    end

    test "checks the close info" do
      stream = WebSocketStream.new("ws://127.0.0.1:1")
      Web.Promise.wait(stream.closed)

      assert %Web.DOMException{name: "InvalidAccessError"} =
               catch_error(WebSocketStream.close(stream, close_code: 1001))

      assert %Web.DOMException{name: "SyntaxError"} =
               catch_error(WebSocketStream.close(stream, reason: :binary.copy("a", 124)))

      for code <- [-1, 65_536, "1000"] do
        assert_raise Web.TypeError, fn -> WebSocketStream.close(stream, close_code: code) end
      end

      assert_raise Web.TypeError, fn -> WebSocketStream.close(stream, :x) end
      assert WebSocketStream.close(stream, %{close_code: 3000.7}) == :ok
    end

    test "the stop of the holder closes the socket", %{url: url} do
      test = self()

      holder =
        spawn(fn ->
          send(test, {:stream, WebSocketStream.new(url)})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:stream, stream}
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      ref = monitor(stream)
      _state = wait_open(stream)
      send(holder, :stop)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      :ok = Server.send_bytes(conn, [Server.frame(0x1, "dropped"), close_frame(1000)])
      :ok = Server.close_conn(conn)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    end

    test "Web.using/2 closes the socket", %{url: url} do
      require Web
      {stream, conn, _info} = open(url)

      Web.using used <- stream do
        assert used.url == url
      end

      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      assert Web.Symbol.Protocol.symbol(stream, :iterator, []) == :unsupported
    end
  end

  # Waits until the mailbox of the process has a message that the function
  # accepts.
  defp wait_message(pid, fun) do
    {:messages, messages} = Process.info(pid, :messages)
    if Enum.any?(messages, fun), do: :ok, else: wait_message(pid, fun)
  end

  defp wait_open(stream) do
    state = :sys.get_state(stream.address)
    if state.phase == :open, do: state, else: wait_open(stream)
  end
end
