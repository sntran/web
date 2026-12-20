defmodule Web.TLA.AbortTimeoutsConformanceTest do
  # Compares the real signals of `Web.AbortSignal.timeout/1` and the real
  # server of `Web.Internal.AbortTimeouts` with the specification
  # `tla/AbortTimeouts.tla`.
  #
  # The test process is the maker. The times of the timeouts are long: the
  # timers do not end during the test. The test sends the message of a
  # timer to the server itself, when the clock of the specification permits
  # it. A timeout that the test makes at the clock c of the specification,
  # with the time ms, has the real time (c + ms) * @unit: thus the sequence
  # of the real end times is the sequence of the end times of the
  # specification. Each listener waits until the test lets it continue:
  # thus the test sets when an abort is complete. No time limit and no
  # sleep is in the test.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortSignal
  alias Web.EventTarget
  alias Web.Internal.AbortTimeouts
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
      {1, tuple({constant(:drop), member_of([1, 2])})}
    ])
  end

  property "the server aborts the timeouts in the sequence that the specification permits" do
    check all(commands <- list_of(command(), max_length: 16), max_runs: 300) do
      world = %{signals: %{}, servers: [], running: %{}, events: []}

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
  end

  defp run({:make, ms}, model, world) do
    t = map_size(world.signals) + 1

    if SpecModel.enabled?(model, "Make", [t, ms]) do
      clock = SpecModel.get(model, "clock")
      signal = AbortSignal.timeout((clock + ms) * @unit)
      test = self()

      EventTarget.add_event_listener(signal, "abort", fn ->
        send(test, {:event, t, self()})

        receive do
          :continue -> :ok
        end
      end)

      server = Process.get({AbortTimeouts, :server})

      world = %{
        world
        | signals: Map.put(world.signals, t, signal),
          servers: Enum.uniq([server | world.servers])
      }

      {SpecModel.step!(model, "Make", [t, ms]), world}
    else
      {model, world}
    end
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
      {_key, timeout} = entry(server, world.signals[t])
      send(server, {:timeout, timeout.timer, :end})
      _state = :sys.get_state(server)
      {SpecModel.step!(model, "Fire", [t]), world}
    else
      {model, world}
    end
  end

  # The listener of timeout t continues: the process of the abort stops.
  defp run({:finish, t}, model, world) do
    if SpecModel.enabled?(model, "Stop", [t]) do
      {helper, running} = Map.fetch!(world.running, t)

      down? = fn message -> match?({:DOWN, ^running, :process, ^helper, _}, message) end
      Signals.after_message(server(), down?, fn -> send(helper, :continue) end)

      {SpecModel.step!(model, "Stop", [t]), %{world | running: Map.delete(world.running, t)}}
    else
      {model, world}
    end
  end

  # The signal of timeout t has no use and stops with no abort.
  defp run({:drop, t}, model, world) do
    if SpecModel.enabled?(model, "Drop", [t]) do
      pid = world.signals[t].pid

      down? = fn message -> match?({:DOWN, _ref, :process, ^pid, _reason}, message) end
      Signals.after_message(server(), down?, fn -> Process.exit(pid, :kill) end)

      {SpecModel.step!(model, "Drop", [t]), world}
    else
      {model, world}
    end
  end

  # The step of the server after each message: the specification does it
  # with the action Check. When it starts an abort, the listener of that
  # timeout runs in a new process.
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
      for {t, signal} <- world.signals, do: assert_same_entry(Enum.at(state, t - 1), real, signal)

      case SpecModel.get(model, "running") do
        0 -> assert real.running == nil
        t -> assert real.running == elem(world.running[t], 1)
      end
    else
      # The server stopped when it had no timeout and no abort.
      for server <- world.servers, do: refute(Process.alive?(server))
    end

    for {t, signal} <- world.signals, do: assert_same_signal(Enum.at(state, t - 1), signal)
  end

  defp assert_same_entry("pending", real, signal),
    do: assert({_key, %{ended: false}} = entry(real, signal))

  defp assert_same_entry("ended", real, signal),
    do: assert({_key, %{ended: true}} = entry(real, signal))

  defp assert_same_entry(_other, real, signal), do: assert(entry(real, signal) == nil)

  defp assert_same_signal("dropped", signal), do: refute(Process.alive?(signal.pid))

  defp assert_same_signal(aborted, signal) when aborted in ["aborting", "stopped"],
    do: assert(AbortSignal.aborted?(signal))

  defp assert_same_signal(_waits, signal), do: refute(AbortSignal.aborted?(signal))

  defp server, do: Process.get({AbortTimeouts, :server})

  # The timeout of the signal in the server, or nil.
  defp entry(server, signal) when is_pid(server), do: entry(:sys.get_state(server), signal)

  defp entry(state, signal) do
    state.timeouts
    |> :gb_trees.to_list()
    |> Enum.find(fn {_key, timeout} -> timeout.controller.signal.pid == signal.pid end)
  end

  # The listeners continue, and the signals that wait stop: the servers
  # then stop.
  defp stop_all(world) do
    for {_t, {helper, _running}} <- world.running, do: send(helper, :continue)
    for {_t, signal} <- world.signals, do: Process.exit(signal.pid, :kill)

    for server <- world.servers do
      monitor = Process.monitor(server)
      assert_receive {:DOWN, ^monitor, :process, ^server, _reason}, 2_000
    end
  end
end
