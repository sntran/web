defmodule Web.TLA.ListenerSignalConformanceTest do
  # Compares the abort algorithms of the listeners with a signal with the
  # specification `tla/ListenerSignal.tla` (audit M-11).
  #
  # The signal S is the lazy signal of `Web.AbortSignal.any/1` with one
  # source. The target "t1" is a target of `Web.EventTarget.new/0`, whose
  # listener belongs to its adders. The target "t2" is a port of a message
  # channel: its listener stays until a process removes it. The adders
  # "p1" and "p2" are processes that add the same listener with S.
  #
  # The property makes a random list of commands: an add, a remove by a
  # different process, the stop of an adder, the stop of a target, the
  # abort, and the end of the linger time of the process of S. The test
  # does each command on the real system and on the specification. Then
  # the specification does the steps that the processes do with no command
  # (the messages to S and to the stores), and the test compares the two
  # states.
  #
  # The command `:add` does the three steps of an add in one command, with
  # `Web.EventTarget.add_event_listener/4`. The commands `:algorithm`,
  # `:listener`, and `:check` do the steps one at a time, as
  # `Web.EventTarget.__add__/4` does them: the add of the algorithm, the
  # add of the listener with the handle, and the read of S after the add.
  # Thus the abort can come between two steps, and an adder can stop in an
  # add: after the add of its algorithm, or after the add of its listener
  # and before its read of S. The store reads S at the add of the listener.
  #
  # The test sets the linger time for the application. Thus it cannot run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.EventTarget
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.MessageTarget
  alias Web.Test.Signals
  alias Web.Test.SpecModel

  @procs ["p1", "p2"]
  @targets ["t1", "t2"]
  @types %{"t1" => "x", "t2" => "message"}
  @max_adds 4
  @linger 15
  @config [{"MaxAdds = 1", "MaxAdds = #{@max_adds}"}]

  # The steps that the processes do with no command.
  @messages ["SignalCast", "SignalDown", "StoreDown", "RunAlgorithm", "AbortEnd"]

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :linger),
        else: Application.put_env(:web, :linger, previous)
    end)
  end

  # The callback of each adder: the same function in each process.
  @doc false
  def listener(_event), do: :ok

  defp command do
    proc = member_of(@procs)
    target = member_of(@targets)

    frequency([
      {6, tuple({constant(:add), proc, target})},
      {3, tuple({constant(:algorithm), proc, target})},
      {3, tuple({constant(:listener), proc})},
      {2, tuple({constant(:check), proc})},
      {3, tuple({constant(:remove), target})},
      {2, tuple({constant(:kill), proc})},
      {2, tuple({constant(:stop), target})},
      {1, constant(:abort)},
      {2, constant(:wait)}
    ])
  end

  property "the signal and the targets do each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 14), max_runs: 200) do
      run_commands(commands)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the signal and the targets do the steps of known lists of commands" do
    for commands <- [
          # A listener that two adders added stays after the stop of the
          # first adder, and the abort removes it.
          [{:add, "p1", "t1"}, {:add, "p2", "t1"}, {:kill, "p1"}, :abort],
          # The stop of the two adders removes the listener and the
          # algorithm, and the process of S stops.
          [{:add, "p1", "t1"}, {:add, "p2", "t1"}, {:kill, "p1"}, {:kill, "p2"}, :wait],
          # The stop of a target with its listener removes the algorithm.
          [{:add, "p1", "t2"}, {:kill, "p1"}, {:stop, "t2"}, :wait, {:add, "p2", "t1"}],
          # An add to a target that stopped: the algorithm goes away.
          [{:stop, "t1"}, {:add, "p1", "t1"}, :wait, {:add, "p2", "t2"}, :abort],
          # A remove, and a new add with a new process of S.
          [{:add, "p1", "t1"}, {:remove, "t1"}, :wait, {:add, "p1", "t1"}, :abort],
          # An add after the abort adds nothing.
          [:abort, {:add, "p1", "t1"}, {:add, "p2", "t2"}],
          # S aborts after the add of the algorithm, and before the add of
          # the listener. The adder stops before its read of S: the store
          # reads S, and adds no listener.
          [{:algorithm, "p1", "t2"}, :abort, {:listener, "p1"}, {:kill, "p1"}],
          # The same with two adders of the listener of a target of new/0:
          # the second adder does not keep a listener of the first one.
          [
            {:algorithm, "p1", "t1"},
            {:algorithm, "p2", "t1"},
            :abort,
            {:listener, "p1"},
            {:listener, "p2"},
            {:kill, "p1"}
          ],
          # An adder that stops after the add of the listener, before its
          # read: the algorithm removes the listener at the abort.
          [{:algorithm, "p1", "t2"}, {:listener, "p1"}, {:kill, "p1"}, :abort],
          # An adder that stops after the add of the algorithm: the
          # algorithm stays until the abort.
          [{:algorithm, "p1", "t2"}, {:kill, "p1"}, {:add, "p2", "t2"}, :abort],
          # The three steps, with the abort before the read of S.
          [{:algorithm, "p1", "t1"}, {:listener, "p1"}, :abort, {:check, "p1"}]
        ] do
      run_commands(commands)
    end
  end

  defp run_commands(commands) do
    system = start_system()
    model = SpecModel.start("ListenerSignal", @config)

    try do
      Enum.reduce(commands, model, fn command, model ->
        model = follow(model, system)
        model = command |> run(model, system) |> settle()
        model = follow(model, system)
        assert_same_state(model, system, command)
        model
      end)
    after
      stop_system(system)
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  defp start_system do
    test = self()
    owner = spawn(fn -> owner(test) end)
    assert_receive {:controller, ^owner, controller}
    signal = AbortSignal.any([controller.signal])

    t1 = EventTarget.new()
    channel = Web.MessageChannel.new()
    {:ok, store} = MessageTarget.call(channel.port1, :store)
    adders = Map.new(@procs, fn name -> {name, spawn(fn -> adder() end)} end)

    %{
      owner: owner,
      controller: controller,
      signal: signal,
      targets: %{"t1" => t1, "t2" => channel.port1},
      ports: [channel.port1, channel.port2],
      stores: %{"t1" => t1.pid, "t2" => store},
      adders: adders,
      names:
        adders
        |> Map.new(fn {name, pid} -> {pid, name} end)
        |> Map.merge(%{t1.pid => "t1", store => "t2"})
    }
  end

  # The owner of the source of S.
  defp owner(test) do
    send(test, {:controller, self(), AbortController.new()})

    receive do
      :stop -> :ok
    end
  end

  # An adder: it adds the listener with S, and tells the test. It also does
  # the steps of an add one at a time, as `Web.EventTarget.__add__/4` does
  # them, and keeps the add that it does in `add`.
  defp adder(add \\ nil) do
    receive do
      {:add, target, type, signal, from} ->
        target =
          EventTarget.add_event_listener(target, type, &__MODULE__.listener/1, signal: signal)

        send(from, {:added, self(), target})
        adder(add)

      {:algorithm, store, type, signal, from} ->
        token = make_ref()
        algorithm = {Store, :remove_listener, [store, token]}

        add =
          with false <- AbortSignal.aborted?(signal),
               {:ok, handle} <- AbortSignal.__add_algorithm__(signal, algorithm, store, token) do
            %{store: store, type: type, signal: signal, handle: handle}
          else
            _aborted -> nil
          end

        send(from, {:step, self()})
        adder(add)

      {:listener, from} ->
        request = {:add, add.type, &__MODULE__.listener/1, %{signal: add.signal}, add.handle}

        add =
          case Store.request(add.store, request, :exists) do
            {:added, _id} ->
              add

            _aborted_or_exists ->
              :ok = AbortSignal.__remove_algorithm__(add.handle)
              nil
          end

        send(from, {:step, self()})
        adder(add)

      {:check, from} ->
        {_pid, token} = add.handle
        if AbortSignal.aborted?(add.signal), do: Store.remove_listener(add.store, token)
        send(from, {:step, self()})
        adder()
    end
  end

  defp stop_system(system) do
    Enum.each(Map.values(system.adders), &Process.exit(&1, :kill))
    Enum.each(system.ports, &Web.MessagePort.close/1)
    Process.exit(system.stores["t1"], :kill)
    send(system.owner, :stop)
  end

  # ---------------------------------------------------------------------------
  # One command, on the real system and on the specification
  # ---------------------------------------------------------------------------

  defp run({:add, proc, target}, model, system) do
    state = SpecModel.to_map(model)

    # The test adds no listener to a port that closed: the add then has no
    # process of a target.
    if SpecModel.enabled?(model, "AddAlgorithm", [proc, target]) and
         (target == "t1" or state["talive"][target]) do
      pid = system.adders[proc]
      send(pid, {:add, system.targets[target], @types[target], system.signal, self()})
      assert_receive {:added, ^pid, _target}, 2_000

      model
      |> SpecModel.step!("AddAlgorithm", [proc, target])
      |> step_if("AddListener", [proc])
      |> step_if("Check", [proc])
    else
      model
    end
  end

  defp run({:algorithm, proc, target}, model, system) do
    if SpecModel.enabled?(model, "AddAlgorithm", [proc, target]) do
      step(system, proc, {:algorithm, system.stores[target], @types[target], system.signal})
      SpecModel.step!(model, "AddAlgorithm", [proc, target])
    else
      model
    end
  end

  defp run({:listener, proc}, model, system) do
    if SpecModel.enabled?(model, "AddListener", [proc]) do
      step(system, proc, :listener)
      SpecModel.step!(model, "AddListener", [proc])
    else
      model
    end
  end

  defp run({:check, proc}, model, system) do
    if SpecModel.enabled?(model, "Check", [proc]) do
      step(system, proc, :check)
      SpecModel.step!(model, "Check", [proc])
    else
      model
    end
  end

  defp run({:remove, target}, model, system) do
    if SpecModel.enabled?(model, "Remove", [target]) do
      EventTarget.remove_event_listener(
        system.targets[target],
        @types[target],
        &__MODULE__.listener/1
      )

      SpecModel.step!(model, "Remove", [target])
    else
      model
    end
  end

  defp run({:kill, proc}, model, system) do
    if SpecModel.enabled?(model, "Kill", [proc]) do
      state = SpecModel.to_map(model)
      pid = system.adders[proc]

      kill(pid, state["talive"]["t1"] and proc in state["lown"]["t1"], system)
      SpecModel.step!(model, "Kill", [proc])
    else
      model
    end
  end

  defp run({:stop, "t1"}, model, system) do
    if SpecModel.enabled?(model, "StopTarget", ["t1"]) do
      pid = system.stores["t1"]
      Process.exit(pid, :kill)
      assert_down(pid)
      SpecModel.step!(model, "StopTarget", ["t1"])
    else
      model
    end
  end

  defp run({:stop, "t2"}, model, system) do
    if SpecModel.enabled?(model, "StopTarget", ["t2"]) do
      pid = system.stores["t2"]
      monitor = Process.monitor(pid)
      Enum.each(system.ports, &Web.MessagePort.close/1)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
      SpecModel.step!(model, "StopTarget", ["t2"])
    else
      model
    end
  end

  defp run(:abort, model, system) do
    if SpecModel.enabled?(model, "Abort") do
      pid = AbortSignal.__listener_pid__(system.signal)
      monitor = pid && Process.monitor(pid)
      assert AbortController.abort(system.controller, :stop) == :ok

      # The process of S stops when the steps of the abort end.
      if pid, do: assert_receive({:DOWN, ^monitor, :process, ^pid, _reason}, 2_000)
      SpecModel.step!(model, "Abort")
    else
      model
    end
  end

  # The process of S with no use stops after the linger time.
  defp run(:wait, model, system) do
    if SpecModel.enabled?(model, "Expire") do
      case AbortSignal.__listener_pid__(system.signal) do
        nil -> :ok
        pid -> assert_down(pid)
      end

      SpecModel.step!(model, "Expire")
    else
      model
    end
  end

  # The store of t1 monitors the adder of its listener: the test waits until
  # the store handled the stop.
  defp kill(pid, true, system) do
    down? = &match?({:DOWN, _ref, :process, ^pid, _reason}, &1)
    Signals.after_message(system.stores["t1"], down?, fn -> Process.exit(pid, :kill) end)
  end

  defp kill(pid, false, _system) do
    Process.exit(pid, :kill)
    assert_down(pid)
  end

  # One step of an add of an adder.
  defp step(system, proc, step) do
    pid = system.adders[proc]

    message =
      case step do
        {:algorithm, store, type, signal} -> {:algorithm, store, type, signal, self()}
        step -> {step, self()}
      end

    send(pid, message)
    assert_receive {:step, ^pid}, 2_000
  end

  defp step_if(model, action, args) do
    if SpecModel.enabled?(model, action, args),
      do: SpecModel.step!(model, action, args),
      else: model
  end

  # The specification does each step of the messages that wait.
  defp settle(model) do
    case Enum.find(
           pending(SpecModel.to_map(model)),
           &SpecModel.enabled?(model, elem(&1, 0), elem(&1, 1))
         ) do
      nil -> model
      {action, args} -> model |> SpecModel.step!(action, args) |> settle()
    end
  end

  defp pending(state) do
    Enum.flat_map(@messages, fn
      "SignalCast" -> Enum.map(state["casts"], &{"SignalCast", [&1]})
      "SignalDown" -> Enum.map(state["downs"], &{"SignalDown", [&1]})
      "StoreDown" -> Enum.map(state["sdowns"], &{"StoreDown", &1})
      "RunAlgorithm" -> Enum.map(state["running"], &{"RunAlgorithm", [&1]})
      "AbortEnd" -> [{"AbortEnd", []}]
    end)
  end

  # The process of S with no use can stop at each time: the specification
  # does the step when the real process stopped.
  defp follow(model, system) do
    if SpecModel.get(model, "proc") == "run" and SpecModel.enabled?(model, "Expire") and
         AbortSignal.__listener_pid__(system.signal) == nil,
       do: SpecModel.step!(model, "Expire"),
       else: model
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  # S and the stores get their messages at different times: each attempt
  # reads the state of the processes again, with calls.
  defp assert_same_state(model, system, command) do
    expected = expected_state(model)
    real = until_same(expected, system, 10_000)

    assert same?(expected, real),
           "after #{inspect(command)}, the specification has #{inspect(expected)}, " <>
             "the real system has #{inspect(real)}"
  end

  defp until_same(expected, system, attempts) do
    real = real_state(system)

    if same?(expected, real) or attempts == 0,
      do: real,
      else: until_same(expected, system, attempts - 1)
  end

  defp expected_state(model) do
    state = SpecModel.to_map(model)
    tokens = MapSet.new(state["algs"], & &1["tok"])

    %{
      aborted: state["aborted"],
      process: state["proc"] == "run",
      # The process of S with no use can stop at each time.
      expire: SpecModel.enabled?(model, "Expire"),
      talive: state["talive"],
      listeners:
        for t <- @targets, state["talive"][t], into: %{} do
          token = state["ltok"][t]

          listener =
            if token != ["none", 0],
              do: %{owners: Enum.sort(state["lown"][t]), held: MapSet.member?(tokens, token)}

          {t, listener}
        end,
      algorithms: state["algs"] |> Enum.map(& &1["owner"]) |> Enum.sort(),
      monitors: state["mons"] |> Enum.to_list() |> Enum.sort()
    }
  end

  defp real_state(system) do
    pid = AbortSignal.__listener_pid__(system.signal)
    signal = pid && get_state(pid)
    tokens = if signal, do: signal.algorithm_tokens, else: %{}
    talive = Map.new(@targets, &{&1, Process.alive?(system.stores[&1])})

    %{
      aborted: AbortSignal.aborted?(system.signal),
      process: signal != nil,
      talive: talive,
      listeners:
        for t <- @targets, talive[t], into: %{} do
          {t, real_listener(system, get_state(system.stores[t]), pid, tokens)}
        end,
      algorithms: tokens |> Map.values() |> Enum.map(&name(system, elem(&1, 1))) |> Enum.sort(),
      monitors:
        if(signal, do: signal.monitors, else: %{})
        |> Map.keys()
        |> Enum.map(&name(system, &1))
        |> Enum.sort()
    }
  end

  defp real_listener(_system, nil, _pid, _tokens), do: :stopped

  defp real_listener(system, store, pid, tokens) do
    case Map.values(store.listeners.entries) do
      [] ->
        nil

      [entry] ->
        {watch_pid, token} = entry.watch

        %{
          owners: entry.owners |> Enum.map(&name(system, &1)) |> Enum.sort(),
          held: watch_pid == pid and Map.has_key?(tokens, token)
        }
    end
  end

  defp same?(expected, real) do
    process? = real.process == expected.process or expected.expire

    process? and real.aborted == expected.aborted and real.talive == expected.talive and
      real.listeners == expected.listeners and real.algorithms == expected.algorithms and
      real.monitors == expected.monitors
  end

  defp get_state(pid) do
    :sys.get_state(pid)
  catch
    :exit, _reason -> nil
  end

  defp name(system, pid), do: Map.get(system.names, pid, inspect(pid))
end
