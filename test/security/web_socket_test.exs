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

  @stream [{"content-type", "text/event-stream"}]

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
