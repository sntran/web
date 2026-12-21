defmodule Web.Security.WebSocketTest do
  # The reproductions of the security audit of `Web.WebSocket`,
  # `Web.WebSocketStream`, and `Web.EventSource`. The attacker is the
  # server: a raw `gen_tcp` server in the test, or the scripted server of
  # `Web.Test.EventStreamServer`.
  #
  # Each test asserts the safe behavior: it fails on the code of the
  # audit. The message of each failure gives the measured numbers.
  #
  # The tests measure the memory of the VM and change the settings, thus
  # they do not run at the same time as other tests.
  use ExUnit.Case, async: false

  import Bitwise

  alias Web.EventSource
  alias Web.Internal.WebSocket.Frame
  alias Web.Test.EventStreamServer
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket

  @kib 1_024
  @mib 1_048_576
  @stream [{"content-type", "text/event-stream"}]

  # ---------------------------------------------------------------------------
  # The memory and the settings
  # ---------------------------------------------------------------------------

  # The size of the binaries that the process keeps after a garbage
  # collection, in bytes. Each binary counts one time.
  defp kept_binaries(pid) do
    true = :erlang.garbage_collect(pid)
    {:binary, binaries} = Process.info(pid, :binary)
    binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  # The size of the process after a garbage collection, in bytes.
  defp process_memory(pid) do
    true = :erlang.garbage_collect(pid)
    {:memory, memory} = Process.info(pid, :memory)
    memory
  end

  defp put_setting(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)
    on_exit(fn -> restore_setting(key, previous) end)
  end

  # Removes the setting for the test: the default applies.
  defp default_setting(key) do
    previous = Application.fetch_env(:web, key)
    Application.delete_env(:web, key)
    on_exit(fn -> restore_setting(key, previous) end)
  end

  defp restore_setting(key, {:ok, previous}), do: Application.put_env(:web, key, previous)
  defp restore_setting(key, :error), do: Application.delete_env(:web, key)

  # ---------------------------------------------------------------------------
  # The raw WebSocket server
  # ---------------------------------------------------------------------------

  # A listener on 127.0.0.1. The options go to the listen socket, for
  # example a small `recbuf`. The test process owns the sockets: they
  # close when the test stops.
  defp listen(options \\ []) do
    base = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
    {:ok, listener} = :gen_tcp.listen(0, base ++ options)
    {:ok, port} = :inet.port(listener)
    {listener, "ws://127.0.0.1:#{port}/"}
  end

  # Makes a socket, accepts its connection, and sends the status 101 with
  # the extra header fields. Returns the socket and the server side of the
  # connection after the event `open`. The engine stops at the end of the
  # test.
  defp open(listener, url, extra \\ []) do
    test = self()
    socket = WebSocket.new(url)
    engine = socket.address
    on_exit(fn -> Process.exit(engine, :kill) end)

    for type <- ["open", "message", "error", "close"] do
      WebSocket.add_event_listener(socket, type, fn event ->
        send(test, {:ws, type, Map.get(event, :data)})
      end)
    end

    {:ok, server} = :gen_tcp.accept(listener, 5_000)
    head = read_head(server, "")
    :ok = :gen_tcp.send(server, Server.response(head, extra))
    assert_receive {:ws, "open", _data}, 5_000
    {socket, server}
  end

  defp read_head(server, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, _rest] ->
        head

      [_partial] ->
        {:ok, data} = :gen_tcp.recv(server, 0, 5_000)
        read_head(server, buffer <> data)
    end
  end

  # Reads the frames of the client until the pong with the payload
  # `marker`. The engine decodes the frames in their sequence: after this
  # pong, it decoded each frame that the server sent before the ping.
  # Returns `:pong`, or `{:failed, payload}` when the client sent a close
  # frame first: then the client failed the connection.
  defp await_pong(server, marker, buffer \\ "") do
    case client_frame(buffer) do
      {:ok, 0xA, ^marker, _rest} ->
        :pong

      {:ok, 0x8, payload, _rest} ->
        {:failed, payload}

      {:ok, _opcode, _payload, rest} ->
        await_pong(server, marker, rest)

      :more ->
        case :gen_tcp.recv(server, 0, 5_000) do
          {:ok, data} -> await_pong(server, marker, buffer <> data)
          {:error, reason} -> {:failed, reason}
        end
    end
  end

  defp client_frame(<<first, 1::1, size::7, rest::binary>>) do
    {size, rest} =
      case size do
        126 -> with <<size::16, rest::binary>> <- rest, do: {size, rest}
        127 -> with <<size::64, rest::binary>> <- rest, do: {size, rest}
        size -> {size, rest}
      end

    case rest do
      <<key::binary-size(4), payload::binary-size(^size), rest::binary>> ->
        {:ok, first &&& 0x0F, Frame.mask(payload, key), rest}

      _short ->
        :more
    end
  end

  defp client_frame(_buffer), do: :more

  # ---------------------------------------------------------------------------
  # WebSocket
  # ---------------------------------------------------------------------------

  describe "finding WS-1: the pongs of a server that does not read" do
    # RFC 6455, section 5.5.3, lets a client send one pong for the last
    # ping when it did not send the pongs of the earlier pings.
    test "the pongs that wait for a server that does not read have a limit" do
      results = for count <- [100_000, 200_000], do: pongs_that_wait(count)

      for {count, queued, memory, status} <- results do
        assert queued < 1_000,
               "#{count} pings of 2 bytes (#{2 * count} bytes): #{queued} pongs wait " <>
                 "in the writer (status #{status}), and the writer has #{memory} bytes. " <>
                 "All results: #{inspect(results)}"
      end
    end
  end

  # The server does not read: its receive buffer is small. The writer
  # sends one pong at a time, and it stops in `gen_tcp.send/2` when the
  # buffers are full. The engine continues to read the pings. A different
  # process sends the pings: a client that stops its reads also stops
  # that process, and then the message "done" does not come.
  defp pongs_that_wait(count) do
    {listener, url} = listen(recbuf: 4 * @kib)
    {socket, server} = open(listener, url)
    writer = :sys.get_state(socket.address).conn.pid
    pings = :binary.copy(Server.frame(0x9, ""), count)
    sender = spawn(fn -> :gen_tcp.send(server, [pings, Server.frame(0x1, "done")]) end)

    receive do
      {:ws, "message", "done"} -> :ok
    after
      5_000 -> :reads_stopped
    end

    {:message_queue_len, queued} = Process.info(writer, :message_queue_len)
    {:status, status} = Process.info(writer, :status)
    memory = process_memory(writer)
    Process.exit(sender, :kill)
    Process.exit(socket.address, :kill)
    :gen_tcp.close(server)
    :gen_tcp.close(listener)
    {count, queued, memory, status}
  end

  describe "finding WS-2: a fragment keeps the read buffer of the socket" do
    test "the limit of the message size also limits the memory of a fragmented message" do
      put_setting(:web_socket_max_message_size, 64 * @kib)
      results = for chunks <- [32, 64], do: fragment_buffers(chunks)

      for {chunks, sent, counted, kept} <- results do
        assert kept < 4 * 64 * @kib,
               "#{chunks} chunks of 64 KiB (#{sent} bytes), each with a fragment of 65 bytes " <>
                 "and pong frames: the message has #{counted} bytes (the limit is 64 KiB), " <>
                 "and the engine keeps #{kept} bytes of binaries. " <>
                 "All results: #{inspect(results)}"
      end
    end
  end

  # Each chunk has a continuation fragment of 65 bytes, and pong frames
  # (the client ignores them) to 64 KiB. The payload of the fragment is a
  # sub-binary of the bytes of the read: the VM copies only a part of 64
  # bytes or less.
  defp fragment_buffers(chunks) do
    {listener, url} = listen()
    {socket, server} = open(listener, url)
    fragment = Server.frame(0x0, :binary.copy("a", 65), fin: false)
    pong = Server.frame(0xA, :binary.copy("p", 125))
    padding = :binary.copy(pong, div(64 * @kib - byte_size(fragment), byte_size(pong)))
    chunk = fragment <> padding

    :ok = :gen_tcp.send(server, Server.frame(0x1, "a", fin: false))
    for _ <- 1..chunks, do: :ok = :gen_tcp.send(server, chunk)
    :ok = :gen_tcp.send(server, Server.frame(0x9, "marker"))

    # A client that fails the connection keeps no message.
    {counted, kept} =
      case await_pong(server, "marker") do
        :pong -> {:sys.get_state(socket.address).message.size, kept_binaries(socket.address)}
        {:failed, _reason} -> {0, 0}
      end

    Process.exit(socket.address, :kill)
    :gen_tcp.close(server)
    :gen_tcp.close(listener)
    {chunks, chunks * byte_size(chunk), counted, kept}
  end

  describe "finding WS-3: empty fragments" do
    test "empty continuation fragments do not grow the memory with no limit" do
      results = for count <- [100_000, 200_000], do: empty_fragments(count)

      for {count, sent, counted, memory} <- results do
        assert memory < sent,
               "#{count} empty fragments (#{sent} bytes): the message has #{counted} " <>
                 "bytes, and the engine has #{memory} bytes. All results: #{inspect(results)}"
      end
    end
  end

  defp empty_fragments(count) do
    {listener, url} = listen()
    {socket, server} = open(listener, url)
    before = process_memory(socket.address)

    :ok = :gen_tcp.send(server, Server.frame(0x1, "a", fin: false))
    :ok = :gen_tcp.send(server, :binary.copy(<<0x00, 0x00>>, count))
    :ok = :gen_tcp.send(server, Server.frame(0x9, "marker"))

    # A client that fails the connection keeps no message.
    {counted, memory} =
      case await_pong(server, "marker") do
        :pong ->
          memory = process_memory(socket.address) - before
          {:sys.get_state(socket.address).message.size, memory}

        {:failed, _reason} ->
          {0, 0}
      end

    Process.exit(socket.address, :kill)
    :gen_tcp.close(server)
    :gen_tcp.close(listener)
    {count, 2 * count, counted, memory}
  end

  describe "finding WS-4: the compression context of each connection" do
    test "a connection with permessage-deflate and no send does not keep a deflate context" do
      count = 32

      # The system memory of the VM changes also for the work of other
      # processes: for example, a process of an earlier test that deletes
      # its ETS table. Thus one round can give a wrong result, for example
      # less system memory after the connections with no extension. A
      # deflate context for each connection costs more than 200 KiB in
      # each round, thus the test keeps the lowest result of three rounds.
      rounds =
        for _round <- 1..3 do
          plain = system_memory_of(count, [])
          deflate = system_memory_of(count, [{"Sec-WebSocket-Extensions", "permessage-deflate"}])
          {plain, deflate, div(deflate - plain, count)}
        end

      each = rounds |> Enum.map(&elem(&1, 2)) |> Enum.min()

      assert each < 64 * @kib,
             "#{count} connections, for each round the bytes of system memory with no " <>
               "extension, with permessage-deflate, and more for each connection: " <>
               inspect(rounds)
    end
  end

  # The system memory of the VM with no binaries (it has the memory of
  # zlib) for `count` open connections, with the extra header fields of
  # the response.
  defp system_memory_of(count, extra) do
    {listener, url} = listen()
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    before = :erlang.memory(:system) - :erlang.memory(:binary)
    opened = for _ <- 1..count, do: open(listener, url, extra)
    used = :erlang.memory(:system) - :erlang.memory(:binary) - before

    for {socket, server} <- opened do
      ref = Process.monitor(socket.address)
      Process.exit(socket.address, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      :gen_tcp.close(server)
    end

    :gen_tcp.close(listener)
    used
  end

  describe "finding WS-5: a frame that comes one byte at a time" do
    test "the pieces of a frame that is not complete cost no more memory than their bytes" do
      count = 20_000
      {listener, url} = listen(nodelay: true)
      {socket, server} = open(listener, url)
      engine = socket.address
      :ok = :gen_tcp.send(server, <<0x82, 127, @mib::64>>)
      before = process_memory(engine)

      # The server sends the next byte when the engine got the message of
      # the socket with the byte before: each read has one byte.
      1 = :erlang.trace(engine, true, [:receive])
      for _ <- 1..count, do: send_one_byte(server, engine)
      :erlang.trace(engine, false, [:receive])
      memory = process_memory(engine) - before

      assert memory < 4 * count,
             "A frame of 1 MiB, #{count} bytes of its payload in #{count} reads: " <>
               "the engine has #{memory} bytes more"
    end
  end

  defp send_one_byte(server, engine) do
    :ok = :gen_tcp.send(server, "b")

    receive do
      {:trace, ^engine, :receive, {:tcp, _port, _data}} -> :ok
    after
      5_000 -> flunk("The engine did not read.")
    end
  end

  describe "finding L-3: interim responses before the status 101" do
    # Before, the connector of the handshake read the response with the
    # time that stayed. A read with the time 0 gives the bytes that the
    # socket has: a server that sent interim responses with no gap kept
    # the handshake until it stopped. Now the connector examines the time
    # before each read.
    @limit 300
    @late 2_000
    @stop 10 * @limit

    test "a flood of interim responses ends the handshake at the limit" do
      put_setting(:receive_timeout, :infinity)
      put_setting(:headers_timeout, @limit)
      {listener, url} = listen()
      test = self()

      interims =
        :binary.copy(
          "HTTP/1.1 103 Early Hints\r\nlink: </a.css>; rel=preload; as=style\r\n\r\n" <>
            "HTTP/1.1 100 Continue\r\n\r\n",
          50
        )

      spawn_link(fn ->
        {:ok, server} = :gen_tcp.accept(listener, 5_000)
        head = read_head(server, "")
        stop = System.monotonic_time(:millisecond) + @stop
        send(test, {:flood, flood(server, interims, Server.response(head), stop)})
      end)

      started = System.monotonic_time(:millisecond)
      socket = WebSocket.new(url)
      engine = socket.address
      on_exit(fn -> Process.exit(engine, :kill) end)
      1 = :erlang.trace(engine, true, [:receive])

      for type <- ["open", "close"] do
        WebSocket.add_event_listener(socket, type, fn event -> send(test, {:ws, type, event}) end)
      end

      receive do
        {:ws, "close", event} ->
          time = System.monotonic_time(:millisecond) - started
          assert_receive {:flood, flood}, @stop + 5_000
          assert event.code == 1006
          assert_received {:trace, ^engine, :receive, {_ref, {:error, :headers_timeout}}}
          assert time >= @limit and time < @late
          assert {:closed, blocks} = flood
          assert blocks > 0

        {:ws, "open", _event} ->
          time = System.monotonic_time(:millisecond) - started
          assert_receive {:flood, flood}, 5_000

          flunk(
            "The handshake opened after #{time} ms. The server sent " <>
              "#{inspect(flood)} blocks of 100 interim responses."
          )
      after
        @stop + 5_000 -> flunk("The handshake did not end.")
      end
    end
  end

  # Sends `data` again and again, as fast as the client reads it, until
  # the client closes the connection, or until `stop`. At `stop`, the
  # server sends `last`. Returns `{:closed, count}` or `{:final, count}`,
  # with the count of the sends of `data`.
  defp flood(socket, data, last, stop, count \\ 0) do
    cond do
      System.monotonic_time(:millisecond) > stop ->
        _result = :gen_tcp.send(socket, last)
        {:final, count}

      :gen_tcp.send(socket, data) == :ok ->
        flood(socket, data, last, stop, count + 1)

      true ->
        {:closed, count}
    end
  end

  # ---------------------------------------------------------------------------
  # EventSource
  # ---------------------------------------------------------------------------

  # Makes an event source whose connection is open. The listeners send each
  # event to the test process.
  defp open_source do
    test = self()
    port = EventStreamServer.start(test)
    source = EventSource.new("http://127.0.0.1:#{port}/stream")
    engine = source.address
    on_exit(fn -> Process.exit(engine, :kill) end)

    for type <- ["open", "message", "error"] do
      EventSource.add_event_listener(source, type, fn event ->
        send(test, {:es, type, Map.get(event, :data)})
      end)
    end

    assert_receive {:event_stream_request, conn, _request}
    :ok = EventStreamServer.respond(conn, 200, @stream)
    assert_receive {:es, "open", _data}
    {source, conn}
  end

  # The largest memory of the process (its heap and its binaries) at the
  # start of each garbage collection while the function runs, in bytes.
  defp memory_peak(pid, fun) do
    1 = :erlang.trace(pid, true, [:garbage_collection])
    fun.()
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
    :erlang.trace(pid, false, [:garbage_collection])
    collect_peak(pid, 0)
  end

  defp collect_peak(pid, peak) do
    receive do
      {:trace, ^pid, kind, info} when kind in [:gc_minor_start, :gc_major_start] ->
        words =
          info[:heap_size] + info[:old_heap_size] + info[:mbuf_size] +
            info[:bin_vheap_size] + info[:bin_old_vheap_size]

        collect_peak(pid, max(peak, words * :erlang.system_info(:wordsize)))

      {:trace, ^pid, _kind, _info} ->
        collect_peak(pid, peak)
    after
      0 -> peak
    end
  end

  # The end of the event, then one more event. A limit can also fail the
  # connection: then the event `error` comes.
  defp end_and_wait(conn) do
    :ok = EventStreamServer.chunk(conn, "\n\ndata: done\n\n")

    receive do
      {:es, "message", "done"} -> :done
      {:es, "error", _data} -> :error
    after
      10_000 -> flunk("No event after the attack.")
    end
  end

  describe "finding ES-1: an event with no end" do
    # The limit is a setting with the default 64 MiB: the tests set a
    # smaller limit. A limit of 4 MiB does not stop the data of the second
    # test.
    setup do
      put_setting(:event_source_max_event_size, 4 * @mib)
    end

    test "a line with no end does not grow the memory with no limit" do
      {source, conn} = open_source()
      chunks = 1_152
      piece = :binary.copy("a", 64 * @kib)

      peak =
        memory_peak(source.address, fn ->
          :ok = EventStreamServer.chunk(conn, "data: ")
          for _ <- 1..chunks, do: :ok = EventStreamServer.chunk(conn, piece)
          end_and_wait(conn)
        end)

      assert peak < 64 * @mib,
             "A line of #{chunks * 64 * @kib} bytes with no line end: " <>
               "the event source has #{peak} bytes at its peak"
    end

    test "the data buffer of one event costs no more memory than its bytes" do
      results =
        for count <- [200_000, 400_000] do
          {source, conn} = open_source()
          lines = :binary.copy("data:x\n", count)
          :ok = EventStreamServer.chunk(conn, lines)
          :ok = EventStreamServer.chunk(conn, "id: marker\n")
          await_id(source.address, "marker")
          memory = process_memory(source.address) + kept_binaries(source.address)
          EventSource.close(source)
          {count, byte_size(lines), memory}
        end

      for {count, sent, memory} <- results do
        assert memory < sent,
               "#{count} lines `data:x` (#{sent} bytes) and no blank line: " <>
                 "the event source has #{memory} bytes. All results: #{inspect(results)}"
      end
    end
  end

  # Examines the state of the event source until the parser read the
  # field `id`, or until the connection is not open.
  defp await_id(pid, id) do
    case :sys.get_state(pid).conn do
      {:reading, %{parser: %{id: ^id}}} -> :ok
      {:reading, _read} -> await_id(pid, id)
      _not_reading -> :ok
    end
  end

  describe "finding ES-2: the field retry with very many digits" do
    @tag :capture_log
    test "a field retry with very many digits does not stop the event source" do
      {source, conn} = open_source()
      ref = Process.monitor(source.address)

      times =
        for digits <- [250_000, 1_000_000] do
          start = System.monotonic_time(:millisecond)
          :ok = EventStreamServer.chunk(conn, ["retry: ", :binary.copy("9", digits), "\n"])
          :ok = EventStreamServer.chunk(conn, "data: next\n\n")
          assert_receive {:es, "message", "next"}, 10_000
          {digits, System.monotonic_time(:millisecond) - start}
        end

      :ok = EventStreamServer.chunk(conn, ["retry: ", :binary.copy("9", 1_300_000), "\n"])
      :ok = EventStreamServer.chunk(conn, "data: next\n\n")

      result =
        receive do
          {:es, "message", "next"} -> :alive
          {:DOWN, ^ref, :process, _pid, reason} -> {:stopped, reason}
        after
          10_000 -> :no_event
        end

      assert result == :alive,
             "A field retry of 1300000 digits: #{inspect(result, limit: 3)}, and the " <>
               "ready state is #{EventSource.ready_state(source)}. " <>
               "The time of the earlier fields (digits, ms): #{inspect(times)}"
    end
  end

  describe "finding ES-3: the field retry with the value 0" do
    test "the reconnection time has a minimum" do
      # The test helper sets the minimum to 0: this test uses the default.
      default_setting(:event_source_min_reconnection_time)
      test = self()
      port = EventStreamServer.start(test)
      source = EventSource.new("http://127.0.0.1:#{port}/stream")
      engine = source.address
      on_exit(fn -> Process.exit(engine, :kill) end)
      reconnects = 4

      times =
        for _ <- 0..reconnects do
          assert_receive {:event_stream_request, conn, _request}, 10_000
          time = System.monotonic_time(:millisecond)
          :ok = EventStreamServer.reply(conn, 200, @stream, "retry: 0\n\n")
          time
        end

      elapsed = List.last(times) - hd(times)
      EventSource.close(source)

      assert elapsed >= reconnects * 250,
             "#{reconnects} reconnections in #{elapsed} ms with `retry: 0`"
    end
  end

  # BR-10 of the audit of the resources of the BEAM: the same defect as
  # ES-2, with a larger field.
  describe "finding BR-10: a field retry with two million digits" do
    @tag :capture_log
    test "a field retry with two million digits does not stop the event source" do
      port = EventStreamServer.start(self())
      test = self()

      source =
        EventSource.new("http://127.0.0.1:#{port}/stream")
        |> EventSource.add_event_listener("open", fn _event -> send(test, :open) end)
        |> EventSource.add_event_listener("message", fn event ->
          send(test, {:message, event.data})
        end)

      monitor = Process.monitor(source.address)
      assert_receive {:event_stream_request, conn, _request}
      :ok = EventStreamServer.respond(conn, 200, [{"content-type", "text/event-stream"}])
      assert_receive :open

      digits = String.duplicate("9", 2_100_000)
      :ok = EventStreamServer.chunk(conn, "retry: " <> digits <> "\n\ndata: after\n\n")

      receive do
        {:message, data} ->
          assert data == "after"
          assert EventSource.close(source) == :ok

        {:DOWN, ^monitor, :process, _pid, reason} ->
          flunk(
            "The event source stopped with #{inspect(reason, limit: 3, printable_limit: 40)}. " <>
              "Its ready state stays #{EventSource.ready_state(source)}."
          )
      after
        5_000 -> flunk("The event source gave no message after the field retry")
      end
    end
  end
end
