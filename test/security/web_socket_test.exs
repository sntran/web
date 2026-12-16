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

  alias Web.EventSource
  alias Web.Test.EventStreamServer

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
    # The limit is a setting with the default `:infinity`: the tests set
    # it. A limit of 4 MiB does not stop the data of the second test.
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
