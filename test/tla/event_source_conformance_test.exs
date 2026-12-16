defmodule Web.TLA.EventSourceConformanceTest do
  # Compares the real `Web.EventSource` with the specification
  # `tla/EventSource.tla`.
  #
  # The test makes a random list of commands. It does each command on a real
  # event source, with a test server, and on the specification. Then it
  # lets the specification do the steps that the process does with no
  # command (the stop after a close), and waits for the events and the
  # requests that the specification gave. Then it compares the ready state,
  # the connection, the last event ID string, the count of failed attempts,
  # the time of the wait, the events, and the headers Last-Event-ID of the
  # requests.
  #
  # The first response sets the reconnection time to 15000 ms, one unit of
  # the specification. The end of the wait is a command: the test sends the
  # message of the timer, and does not wait for time. The test sets the
  # longest wait of the backoff to 4 units, and the largest size of an event
  # to 100 bytes. Thus it does not run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.EventSource
  alias Web.Test.EventStreamServer, as: Server
  alias Web.Test.SpecModel

  @constants [
    {~s(Ids = {"", "a"}), ~s(Ids = {"", "a", "b"})},
    {"MaxFetches = 3", "MaxFetches = 1000"},
    {"MaxEvents = 3", "MaxEvents = 1000"},
    {"Cap = 2", "Cap = 4"}
  ]

  # The reconnection time, and the settings: see above.
  @unit 15_000
  @max_backoff 4 * @unit
  @max_event_size 100

  # The steps that the process does with no command.
  @internal [{"HandleClose", []}]

  # Each response has `connection: close`: a network error on a connection
  # that the client used before would be a new attempt of the fetch layer.
  @stream [{"content-type", "text/event-stream"}, {"connection", "close"}]

  defp command do
    frequency([
      {4, tuple({constant(:message), member_of(["", "a", "b", :none])})},
      {2, tuple({constant(:no_data), member_of(["", "a", "b"])})},
      {3, constant(:respond_ok)},
      {1, constant(:respond_bad)},
      {4, constant(:network_error)},
      {2, constant(:body_end)},
      {1, constant(:body_error)},
      {1, constant(:too_large)},
      {5, constant(:timer)},
      {1, constant(:close)},
      {1, constant(:holder_stop)}
    ])
  end

  setup do
    put_setting(:event_source_max_backoff, @max_backoff)
    put_setting(:event_source_max_event_size, @max_event_size)
  end

  defp put_setting(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, key, previous)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  property "the event source does each step as the specification permits" do
    port = Server.start(self())

    check all(commands <- list_of(command(), max_length: 30), max_runs: 200) do
      system = start_system(port)

      try do
        model = SpecModel.start("EventSource", @constants)
        {model, system} = step(:respond_ok, model, system)

        Enum.reduce(commands, {model, system}, fn command, {model, system} ->
          step(command, model, system)
        end)
      after
        stop_system(system)
      end
    end
  end

  defp step(command, model, system) do
    model = command |> run(model, system) |> SpecModel.settle(@internal)
    system = sync(system, model)
    assert_same_state(model, system, command)
    {model, system}
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  # A holder process makes the event source. The test process adds the
  # listeners, and gets each event.
  defp start_system(port) do
    test = self()
    run = make_ref()
    path = "/run-#{System.unique_integer([:positive])}"

    holder =
      spawn(fn ->
        send(test, {run, EventSource.new("http://127.0.0.1:#{port}#{path}")})

        receive do
          :stop -> :ok
        end
      end)

    source =
      receive do
        {^run, source} -> source
      end

    for type <- ["open", "message", "error"] do
      EventSource.add_event_listener(source, type, fn event ->
        send(test, {run, :event, event.type, Map.get(event, :last_event_id, "")})
      end)
    end

    system = %{
      run: run,
      path: path,
      holder: holder,
      source: source,
      monitor: Process.monitor(source.address),
      conn: nil,
      events: [],
      requests: [],
      alive: true
    }

    receive_request(system)
  end

  defp stop_system(system) do
    EventSource.close(system.source)
    send(system.holder, :stop)
  end

  defp receive_request(system) do
    path = system.path
    assert_receive {:event_stream_request, conn, %{target: ^path} = request}
    header = Map.get(request.headers, "last-event-id", "")
    %{system | conn: conn, requests: system.requests ++ [header]}
  end

  defp run(:respond_ok, model, system) do
    if_enabled(model, "RespondOk", [], fn ->
      :ok = Server.respond(system.conn, 200, @stream)
      :ok = Server.chunk(system.conn, "retry: #{@unit}\n")
    end)
  end

  defp run(:respond_bad, model, system) do
    if_enabled(model, "RespondBad", [], fn -> Server.reply(system.conn, 404, @stream) end)
  end

  defp run(:network_error, model, system) do
    if_enabled(model, "NetworkError", [], fn -> Server.drop(system.conn) end)
  end

  defp run({:message, id}, model, system) do
    if_enabled(model, "Message", [id_value(id)], fn ->
      :ok = Server.chunk(system.conn, [id_field(id), "data: x\n\n"])
    end)
  end

  # A block with no data, then a block with data: the event of the second
  # block tells the test that the process read the two.
  defp run({:no_data, id}, model, system) do
    if SpecModel.enabled?(model, "NoData", [id]) do
      model = SpecModel.step!(model, "NoData", [id])

      if_enabled(model, "Message", ["none"], fn ->
        :ok = Server.chunk(system.conn, [id_field(id), "\ndata: y\n\n"])
      end)
    else
      model
    end
  end

  defp run(:body_end, model, system) do
    if_enabled(model, "BodyEnd", [], fn -> Server.finish(system.conn) end)
  end

  defp run(:body_error, model, system) do
    if_enabled(model, "BodyEnd", [], fn -> Server.drop(system.conn) end)
  end

  # A line of more than `@max_event_size` bytes.
  defp run(:too_large, model, system) do
    if_enabled(model, "TooLarge", [], fn ->
      :ok = Server.chunk(system.conn, ["data: ", :binary.copy("x", @max_event_size), "\n"])
    end)
  end

  # The end of the wait. A timer that came already is in the mailbox.
  defp run(:timer, model, system) do
    if_enabled(model, "Timeout", [], fn ->
      {:waiting, timer} = :sys.get_state(system.source.address).conn

      if :erlang.cancel_timer(timer),
        do: send(system.source.address, {:timeout, timer, :reconnect})
    end)
  end

  defp run(:close, model, system) do
    if_enabled(model, "Close", [], fn -> EventSource.close(system.source) end)
  end

  defp run(:holder_stop, model, system) do
    if_enabled(model, "HolderStops", [], fn -> send(system.holder, :stop) end)
  end

  defp if_enabled(model, action, args, fun) do
    if SpecModel.enabled?(model, action, args) do
      fun.()
      SpecModel.step!(model, action, args)
    else
      model
    end
  end

  defp id_value(:none), do: "none"
  defp id_value(id), do: id

  defp id_field(:none), do: ""
  defp id_field(id), do: "id: #{id}\n"

  # Waits for the events, the requests, and the stop that the specification
  # gave.
  defp sync(system, model) do
    expected = model |> SpecModel.get("events") |> Enum.map(&List.to_tuple/1)
    system = receive_events(system, length(expected))
    expected_requests = length(SpecModel.get(model, "requests"))
    system = receive_requests(system, expected_requests)

    if SpecModel.get(model, "phase") == "stopped" and system.alive do
      ref = system.monitor
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      %{system | alive: false}
    else
      system
    end
  end

  defp receive_events(system, count) when length(system.events) >= count, do: system

  defp receive_events(system, count) do
    run = system.run
    assert_receive {^run, :event, type, id}
    receive_events(%{system | events: system.events ++ [{type, id}]}, count)
  end

  defp receive_requests(system, count) when length(system.requests) >= count, do: system
  defp receive_requests(system, count), do: system |> receive_request() |> receive_requests(count)

  # The real state, after the process did its work. A call to the process
  # comes after the step that it does now.
  defp real_state(system) do
    if system.alive do
      state = :sys.get_state(system.source.address)
      {phase(state.conn), state.last_event_id, state.failures, wait(state.conn)}
    else
      {"stopped", nil, nil, nil}
    end
  end

  # The time of the wait, in units: the rest of the timer is at most one
  # unit shorter than its time.
  defp wait({:waiting, timer}), do: div(:erlang.read_timer(timer) + @unit - 1, @unit)
  defp wait(_conn), do: nil

  defp phase({:fetching, _pid, _ref}), do: "fetching"
  defp phase({:reading, _read}), do: "reading"
  defp phase({:waiting, _timer}), do: "waiting"
  defp phase(:none), do: "idle"

  defp ready(0), do: "connecting"
  defp ready(1), do: "open"
  defp ready(2), do: "closed"

  defp assert_same_state(model, system, command) do
    {phase, last_event_id, failures, wait} = real_state(system)
    run = system.run
    refute_received {^run, :event, _type, _id}

    expected = %{
      ready: SpecModel.get(model, "ready"),
      phase: SpecModel.get(model, "phase"),
      events: model |> SpecModel.get("events") |> Enum.map(&List.to_tuple/1),
      requests: model |> SpecModel.get("requests") |> Enum.map(&hd/1)
    }

    actual = %{
      ready: ready(EventSource.ready_state(system.source)),
      phase: phase,
      events: system.events,
      requests: system.requests
    }

    assert actual == expected, "after #{inspect(command)}"

    if last_event_id do
      assert last_event_id == SpecModel.get(model, "lastId"), "after #{inspect(command)}"
      assert failures == SpecModel.get(model, "failures"), "after #{inspect(command)}"
    end

    if wait do
      assert wait == SpecModel.get(model, "wait"), "after #{inspect(command)}"
    end
  end
end
