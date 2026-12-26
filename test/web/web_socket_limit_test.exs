defmodule Web.WebSocketLimitTest do
  # The size limit of a message from the server: the setting
  # `web_socket_max_message_size`. The tests change the setting, thus they
  # do not run at the same time as other tests.
  use ExUnit.Case, async: false

  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket
  alias Web.WebSocketError
  alias Web.WebSocketStream

  @mib 1_048_576

  setup do
    server = Server.start()
    %{url: server.url <> "/limit"}
  end

  defp set_limit(value) do
    previous = Application.fetch_env(:web, :web_socket_max_message_size)
    Application.put_env(:web, :web_socket_max_message_size, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, :web_socket_max_message_size, previous)
        :error -> Application.delete_env(:web, :web_socket_max_message_size)
      end
    end)
  end

  defp listen(socket) do
    test = self()

    Enum.reduce(["open", "message", "error", "close"], socket, fn type, socket ->
      WebSocket.add_event_listener(socket, type, fn event -> send(test, {:event, type, event}) end)
    end)
  end

  # A connection of the scripted server, with the extension of the
  # response.
  defp open(url, extension \\ nil) do
    socket = url |> WebSocket.new() |> listen()
    assert_receive {:web_socket_request, conn, head}
    extra = if extension, do: [{"Sec-WebSocket-Extensions", extension}], else: []
    :ok = Server.send_bytes(conn, Server.response(head, extra))
    assert_receive {:event, "open", _open}
    {socket, conn}
  end

  # The client failed the connection with the status code 1009.
  defp assert_too_big(conn) do
    assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1009::16>>}}, 5_000
    assert_receive {:event, "error", _error}
    assert_receive {:event, "close", %{was_clean: false, code: 1006}}
    refute_received {:event, "message", _message}
  end

  # The output of a context of the server for each text, with the last
  # four bytes only in the last output: one compressed fragment for each
  # text.
  defp deflate_parts(texts) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
    parts = for text <- texts, do: IO.iodata_to_binary(:zlib.deflate(z, text, :sync))
    :zlib.close(z)
    {first, [last]} = Enum.split(parts, -1)
    first ++ [binary_part(last, 0, byte_size(last) - 4)]
  end

  # The compressed fragments as frames: RSV1 on the first frame, and FIN on
  # the last.
  defp fragments(opcode, parts) do
    count = length(parts)

    for {part, index} <- Enum.with_index(parts, 1) do
      Server.frame(if(index == 1, do: opcode, else: 0x0), part,
        fin: index == count,
        rsv: if(index == 1, do: 4, else: 0)
      )
    end
  end

  # The largest size of the binaries of the process at the start of each
  # garbage collection while the function runs, in bytes.
  defp binary_peak(pid, fun) do
    1 = :erlang.trace(pid, true, [:garbage_collection])
    fun.()
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
    collect_peak(pid, 0)
  end

  defp collect_peak(pid, peak) do
    receive do
      {:trace, ^pid, kind, info} when kind in [:gc_minor_start, :gc_major_start] ->
        size =
          (info[:bin_vheap_size] + info[:bin_old_vheap_size]) * :erlang.system_info(:wordsize)

        collect_peak(pid, max(peak, size))

      {:trace, ^pid, _kind, _info} ->
        collect_peak(pid, peak)
    after
      0 -> peak
    end
  end

  describe "Web.WebSocket" do
    test "a frame header over the limit fails the connection, with no payload", %{url: url} do
      set_limit(10)
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, <<0x82, 11>>)
      assert_too_big(conn)
    end

    test "the default limit refuses the header of a frame of 2^62 bytes", %{url: url} do
      {_socket, conn} = open(url)
      :ok = Server.send_bytes(conn, <<0x81, 127, 0::1, 2 ** 62::63>>)
      assert_too_big(conn)
    end

    test "fragments that pass the limit fail at the header of the fragment", %{url: url} do
      set_limit(10)
      {_socket, conn} = open(url)

      :ok =
        Server.send_bytes(conn, [
          Server.frame(0x1, "hello", fin: false),
          Server.frame(0x9, "a ping between the fragments"),
          Server.frame(0x0, "abc", fin: false),
          <<0x80, 3>>
        ])

      assert_receive {:client_frame, ^conn, %{opcode: 0xA}}
      assert_too_big(conn)
    end

    test "compressed fragments that pass the limit after the inflate", %{url: url} do
      set_limit(1_000)
      {_socket, conn} = open(url, "permessage-deflate")
      parts = deflate_parts([:binary.copy("a", 600), :binary.copy("b", 600)])
      assert Enum.all?(parts, &(byte_size(&1) < 100))
      :ok = Server.send_bytes(conn, fragments(0x1, parts))
      assert_too_big(conn)
    end

    test "a compressed message of 1 GiB stops at the limit, and the socket keeps little more",
         %{url: url} do
      limit = 4 * @mib
      set_limit(limit)
      {socket, conn} = open(url, "permessage-deflate")
      # 1 MiB of DEFLATE data that inflates to 1 GiB.
      data = Server.deflate_zeros(64)
      assert byte_size(data) < @mib + 50_000

      peak =
        binary_peak(socket.address, fn ->
          :ok = Server.send_bytes(conn, Server.frame(0x2, data, rsv: 4))
          assert_too_big(conn)
        end)

      assert peak < 3 * limit
    end

    test "a message of exactly the limit is a message", %{url: url} do
      set_limit(10)
      {socket, conn} = open(url)

      # A text counts its UTF-8 bytes: 5 characters, 10 bytes.
      :ok = Server.send_bytes(conn, Server.frame(0x1, "ééééé"))
      assert_receive {:event, "message", %{data: "ééééé"}}

      WebSocket.binary_type(socket, "arraybuffer")

      :ok =
        Server.send_bytes(conn, [
          Server.frame(0x2, "abcd", fin: false),
          Server.frame(0x0, "efghij")
        ])

      assert_receive {:event, "message", %{data: %Web.ArrayBuffer{} = buffer}}
      assert Web.ArrayBuffer.data(buffer) == "abcdefghij"

      # A control frame is not a message, and the messages of the client
      # have no limit.
      ping = :binary.copy("p", 125)
      :ok = Server.send_bytes(conn, Server.frame(0x9, ping))
      assert_receive {:client_frame, ^conn, %{opcode: 0xA, payload: ^ping}}
      text = :binary.copy("c", 1_000)
      :ok = WebSocket.send(socket, text)
      assert_receive {:client_frame, ^conn, %{opcode: 0x1, payload: ^text}}

      # 6 characters, 11 bytes.
      :ok = Server.send_bytes(conn, Server.frame(0x1, "ééééé!"))
      assert_too_big(conn)
    end

    test "a compressed message of exactly the limit is a message", %{url: url} do
      set_limit(1_000)
      {_socket, conn} = open(url, "permessage-deflate")
      text = :binary.copy("a", 1_000)
      :ok = Server.send_bytes(conn, Server.frame(0x1, Server.deflate(text), rsv: 4))
      assert_receive {:event, "message", %{data: ^text}}

      parts = deflate_parts([:binary.copy("a", 600), :binary.copy("b", 400)])
      :ok = Server.send_bytes(conn, fragments(0x1, parts))
      expected = :binary.copy("a", 600) <> :binary.copy("b", 400)
      assert_receive {:event, "message", %{data: ^expected}}
    end

    test "the default limit is 64 MiB", %{url: url} do
      {socket, conn} = open(url, "permessage-deflate")
      WebSocket.binary_type(socket, "arraybuffer")
      # 64 MiB, then 80 MiB, of zero bytes.
      :ok = Server.send_bytes(conn, Server.frame(0x2, Server.deflate_zeros(4), rsv: 4))
      assert_receive {:event, "message", %{data: buffer}}, 5_000
      assert Web.ArrayBuffer.byte_length(buffer) == 64 * @mib
      :ok = Server.send_bytes(conn, Server.frame(0x2, Server.deflate_zeros(5), rsv: 4))
      assert_too_big(conn)
    end

    test ":infinity has no limit", %{url: url} do
      set_limit(:infinity)
      {socket, conn} = open(url, "permessage-deflate")
      WebSocket.binary_type(socket, "arraybuffer")
      :ok = Server.send_bytes(conn, Server.frame(0x2, Server.deflate_zeros(5), rsv: 4))
      assert_receive {:event, "message", %{data: buffer}}, 5_000
      assert Web.ArrayBuffer.byte_length(buffer) == 80 * @mib
    end

    test "a setting that is not valid raises at new/2", %{url: url} do
      for value <- [0, -1, 1.5, "1024", nil, :none] do
        set_limit(value)
        message = ~r/web_socket_max_message_size .* got: #{Regex.escape(inspect(value))}/
        assert_raise ArgumentError, message, fn -> WebSocket.new(url) end
        assert_raise ArgumentError, message, fn -> WebSocketStream.new(url) end
        signal = Web.AbortSignal.abort()
        assert_raise ArgumentError, message, fn -> WebSocketStream.new(url, signal: signal) end
      end

      refute_received {:web_socket_request, _conn, _head}
    end
  end

  describe "Web.WebSocketStream" do
    test "a message over the limit rejects closed with a WebSocketError", %{url: url} do
      set_limit(10)
      stream = WebSocketStream.new(url)
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert {:fulfilled, info} = Web.Promise.wait(stream.opened)
      reader = ReadableStream.get_reader(info.readable)

      :ok = Server.send_bytes(conn, Server.frame(0x1, "0123456789"))
      assert Web.await(Reader.read(reader)) == %{value: "0123456789", done: false}
      pending = Reader.read(reader)
      :ok = Server.send_bytes(conn, <<0x81, 11>>)

      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: <<1009::16>>}}

      assert {:rejected, %WebSocketError{close_code: 1006} = error} =
               Web.Promise.wait(stream.closed)

      assert {:rejected, ^error} = Web.Promise.wait(pending)
    end
  end
end
