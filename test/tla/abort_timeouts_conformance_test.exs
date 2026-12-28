defmodule Web.TLA.AbortTimeoutsConformanceTest do
  # Compares the real server of `Web.Internal.AbortTimeouts` with the
  # specification `tla/AbortTimeouts.tla`.
  #
  # The test process is the maker of the signals. A process of the test takes
  # the place of the process of each signal: it adds the timeout to the
  # server, and tells the test when the server starts the abort. The abort
  # is complete when the test lets that process answer. Thus the test sets
  # the sequence of all the steps.
  #
  # The times of the timeouts are long: the timers do not end during the
  # test. The test sends the message of a timer to the server itself, when
  # the clock of the specification permits it. A timeout that the test makes
  # at the clock c of the specification, with the time ms, has the end time
  # (c + ms) * @unit from the start: thus the sequence of the real end times
  # is the sequence of the end times of the specification. No sleep is in
  # the test.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortSignal
  alias Web.Internal.AbortTimeouts
  alias Web.Internal.LazyStream
  alias Web.Test.Signals
  alias Web.Test.SpecModel

  # A time of the specification, in milliseconds.
  @unit 1_000_000_000

  defp command do
    frequency([
      {3, tuple({constant(:make), member_of([1, 2])})},
      {2, constant(:tick)},
      {4, tuple({constant(:fire), member_of([1, 2])})},
      {3, tuple({constant(:finish), member_of([1, 2])})},
      {5, tuple({constant(:add), member_of([1, 2])})},
      {2, tuple({constant(:drop), member_of([1, 2])})},
      {2, tuple({constant(:replace), member_of([1, 2])})}
    ])
  end

  property "the server aborts the timeouts in the sequence that the specification permits" do
    check all(commands <- list_of(command(), max_length: 16), max_runs: 300) do
      run_commands(commands)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the server does the steps of known lists of commands as the specification permits" do
    for commands <- [
          # The second timeout ends first, and waits for the first one.
          [{:make, 1}, {:make, 1}, {:add, 1}, {:add, 2}] ++
            [:tick, {:fire, 2}, {:fire, 1}, {:finish, 1}, {:finish, 2}],
          # The first timeout has no process, or loses it.
          [{:make, 1}, {:make, 1}, {:add, 2}, :tick, {:fire, 2}, {:finish, 2}],
          [{:make, 1}, {:make, 2}, {:add, 1}, {:add, 2}, :tick, :tick] ++
            [{:fire, 2}, {:drop, 1}, {:finish, 2}],
          # A new process of the same signal, also before the server knows
          # the stop of the old one, and also with a new server.
          [{:make, 2}, {:add, 1}, {:replace, 1}, :tick, :tick, {:fire, 1}, {:finish, 1}],
          [{:make, 2}, {:add, 1}, {:drop, 1}, {:add, 1}, :tick, :tick, {:fire, 1}, {:finish, 1}],
          # A timeout during the abort of a different one.
          [{:make, 1}, {:add, 1}, :tick, {:fire, 1}, {:make, 1}, {:add, 2}] ++
            [:tick, {:fire, 2}, {:finish, 1}, {:finish, 2}]
        ] do
      run_commands(commands)
    end
  end

  # The first timeouts of one maker, in processes that run at the same time:
  # one server gets all of them.
  test "one server gets the first timeouts that come at the same time" do
    for _round <- 1..100 do
      parent = self()

      {maker, signals} =
        Task.await(
          Task.async(fn -> {self(), for(_ <- 1..6, do: AbortSignal.timeout(60_000))} end)
        )

      clients =
        for signal <- signals do
          spawn_link(fn ->
            receive do: (:go -> :ok)
            {:ok, _subscription} = AbortSignal.subscribe(signal)
            send(parent, {:subscribed, self()})
            receive do: (:stop -> :ok)
          end)
        end

      Enum.each(clients, &send(&1, :go))
      for client <- clients, do: assert_receive({:subscribed, ^client}, 5_000)

      server = LazyStream.whereis({AbortTimeouts, maker})
      assert :gb_trees.size(:sys.get_state(server).timeouts) == 6

      monitor = Process.monitor(server)
      Enum.each(clients, &send(&1, :stop))
      assert_receive {:DOWN, ^monitor, :process, ^server, _reason}, 5_000
    end
  end

  defp run_commands(commands) do
    world = %{
      start: System.monotonic_time(:millisecond),
      signals: %{},
      processes: %{},
      servers: [],
      running: %{},
      events: []
    }

    {model, world} =
      Enum.reduce(commands, {SpecModel.start("AbortTimeouts"), world}, fn command,
                                                                          {model, world} ->
        {model, world} = run(command, model, world)
        {model, world} = settle(model, world)
        assert_same_state(model, world)
        {model, world}
      end)

    assert world.events == SpecModel.get(model, "log")
    stop_all(world)
  end

  defp run({:make, ms}, model, world) do
    t = map_size(world.signals) + 1

    if SpecModel.enabled?(model, "Make", [t, ms]) do
      clock = SpecModel.get(model, "clock")

      # The end time of the signal is the end time of the specification.
      %AbortSignal{kind: {:timeout, _end_time, number, maker}} = signal = AbortSignal.timeout(0)
      end_time = world.start + (clock + ms) * @unit
      signal = %{signal | kind: {:timeout, end_time, number, maker}}
      {SpecModel.step!(model, "Make", [t, ms]), put_in(world.signals[t], signal)}
    else
      {model, world}
    end
  end

  # The signal gets a process.
  defp run({:add, t}, model, world) do
    if SpecModel.enabled?(model, "Add", [t]),
      do: {SpecModel.step!(model, "Add", [t]), start_process(world, t)},
      else: {model, world}
  end

  defp run(:tick, model, world) do
    if SpecModel.enabled?(model, "Tick"),
      do: {SpecModel.step!(model, "Tick"), world},
      else: {model, world}
  end

  # The time of timeout t ended: the test sends the message of its timer.
  defp run({:fire, t}, model, world) do
    if SpecModel.enabled?(model, "Fire", [t]) do
      server = server()
      {_key, timeout} = entry(server, world.processes[t])
      send(server, {:timeout, timeout.timer, :end})
      _state = :sys.get_state(server)
      {SpecModel.step!(model, "Fire", [t]), world}
    else
      {model, world}
    end
  end

  # The abort of timeout t is complete: the process that aborts stops.
  defp run({:finish, t}, model, world) do
    if SpecModel.enabled?(model, "Stop", [t]) do
      {helper, running} = Map.fetch!(world.running, t)

      down? = fn message -> match?({:DOWN, ^running, :process, ^helper, _}, message) end
      Signals.after_message(server(), down?, fn -> send(world.processes[t], :continue) end)

      {SpecModel.step!(model, "Stop", [t]), %{world | running: Map.delete(world.running, t)}}
    else
      {model, world}
    end
  end

  # The process of the signal of timeout t has no use and stops with no
  # abort.
  defp run({:drop, t}, model, world) do
    if SpecModel.enabled?(model, "Drop", [t]) do
      stop_process(world.processes[t])

      model = model |> SpecModel.step!("Drop", [t]) |> SpecModel.step!("Down", [t])
      {model, %{world | processes: Map.delete(world.processes, t)}}
    else
      {model, world}
    end
  end

  # The process of the signal stops, and a new process adds the timeout
  # before the server knows the stop. The new process adds the timeout
  # before the stop of the old one: the server sees the same sequence of
  # messages.
  defp run({:replace, t}, model, world) do
    if SpecModel.enabled?(model, "Drop", [t]) and
         SpecModel.enabled?(SpecModel.step!(model, "Drop", [t]), "Add", [t]) do
      old = world.processes[t]
      world = start_process(world, t)
      stop_process(old)

      model =
        model
        |> SpecModel.step!("Drop", [t])
        |> SpecModel.step!("Add", [t])
        |> SpecModel.step!("Down", [t])

      {model, world}
    else
      {model, world}
    end
  end

  # The process that takes the place of the process of the signal.
  defp start_process(world, t) do
    test = self()
    signal = world.signals[t]

    pid =
      spawn(fn ->
        :ok = AbortTimeouts.add(signal)
        send(test, {:added, self()})

        receive do
          {:"$gen_call", {aborter, _tag} = from, {:abort_steps, _aborter}} ->
            send(test, {:event, t, aborter})

            receive do
              :continue -> GenServer.reply(from, :already)
            end
        end
      end)

    assert_receive {:added, ^pid}, 2_000

    %{
      world
      | processes: Map.put(world.processes, t, pid),
        servers: Enum.uniq([server() | world.servers])
    }
  end

  defp stop_process(pid) do
    down? = fn message -> match?({:DOWN, _ref, :process, ^pid, _reason}, message) end
    Signals.after_message(server(), down?, fn -> Process.exit(pid, :kill) end)
  end

  # The step of the server after each message: the specification does it
  # with the action Check. When it starts an abort, a new process asks the
  # process of the signal for the steps of the abort.
  defp settle(model, world) do
    if SpecModel.enabled?(model, "Check") do
      before = SpecModel.get(model, "running")
      model = SpecModel.step!(model, "Check")

      case SpecModel.get(model, "running") do
        ^before ->
          settle(model, world)

        t ->
          assert_receive {:event, ^t, helper}, 2_000
          running = :sys.get_state(server()).running

          settle(model, %{
            world
            | running: Map.put(world.running, t, {helper, running}),
              events: world.events ++ [t]
          })
      end
    else
      {model, world}
    end
  end

  # The state of the real server is the state of the specification.
  defp assert_same_state(model, world) do
    refute_received {:event, _t, _helper}
    state = SpecModel.get(model, "state")

    if SpecModel.get(model, "up") do
      real = :sys.get_state(server())
      for {t, pid} <- world.processes, do: assert_same_entry(Enum.at(state, t - 1), real, pid)

      # The server has no timeout of an old process.
      assert :gb_trees.size(real.timeouts) == Enum.count(state, &(&1 in ["pending", "ended"]))

      case SpecModel.get(model, "running") do
        0 -> assert real.running == nil
        t -> assert real.running == elem(world.running[t], 1)
      end
    else
      # The server stopped when it had no timeout and no abort.
      for server <- world.servers, do: refute(Process.alive?(server))
    end
  end

  defp assert_same_entry("pending", real, pid),
    do: assert({_key, %{ended: false}} = entry(real, pid))

  defp assert_same_entry("ended", real, pid),
    do: assert({_key, %{ended: true}} = entry(real, pid))

  defp assert_same_entry(_other, real, pid), do: assert(entry(real, pid) == nil)

  defp server, do: LazyStream.whereis({AbortTimeouts, self()})

  # The timeout of the process `pid` in the server, or nil.
  defp entry(server, pid) when is_pid(server), do: entry(:sys.get_state(server), pid)

  defp entry(state, pid) do
    state.timeouts
    |> :gb_trees.to_list()
    |> Enum.find(fn {{_end_time, _number, process}, _timeout} -> process == pid end)
  end

  # The processes of the signals stop: the servers then stop.
  defp stop_all(world) do
    for {_t, pid} <- world.processes, do: Process.exit(pid, :kill)

    for server <- world.servers do
      monitor = Process.monitor(server)
      assert_receive {:DOWN, ^monitor, :process, ^server, _reason}, 2_000
    end
  end
end
