defmodule Web.TLA.LazyAnyConformanceTest do
  # Compares the signal of `Web.AbortSignal.any/1` with two sources with the
  # specification `tla/LazyAny.tla` (audit M-11).
  #
  # The property makes a random list of commands. A command is the add of a
  # listener by a copy of the signal L of `any/1` in a different process,
  # the remove of that listener, a read of L, the signal E of `any/1` with
  # the same sources, the abort of a source, the stop of the owner of a
  # source, the end of the linger time of a row in the store of the
  # reasons, or the end of the linger time of the process of L. The test
  # does each command on the real system and on the specification, and it
  # compares the two states.
  #
  # The specification has the sources in the sequence of their pids: "a" is
  # the source with the smaller pid. The test gives the sources to `any/1`
  # in a random sequence, and to E in the other sequence.
  #
  # The store of the reasons removes a row only for the command that ends
  # its linger time: the test stops the sweeps of the store at each other
  # time. Thus the test knows each row of the store.
  #
  # The test sets the linger time for the application. Thus it cannot run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.AbortSignal.Reasons
  alias Web.EventTarget
  alias Web.Internal.EventTarget.Listeners
  alias Web.Test.Poll
  alias Web.Test.Signals
  alias Web.Test.SpecModel

  @sources ["a", "b"]
  @reasons %{"a" => :a, "b" => :b}
  @max_gen 4
  @linger 15
  @config [{"MaxGen = 2", "MaxGen = #{@max_gen}"}]

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)

    store = Process.whereis(Reasons)
    stop_sweeps(store)

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:web, :linger)
      else
        Application.put_env(:web, :linger, previous)
      end

      # A sweep now, and the sweeps start again.
      send(store, {:sweep, :sys.get_state(store)})
    end)
  end

  # The store does a sweep only for the message with its timer: a new
  # timer stops the sweeps.
  defp stop_sweeps(store), do: :sys.replace_state(store, fn _timer -> make_ref() end)

  defp sweep(store) do
    send(store, {:sweep, :sys.get_state(store)})
    stop_sweeps(store)
  end

  defp command do
    source = member_of(@sources)

    frequency([
      {5, constant(:op)},
      {3, constant(:remove)},
      {3, constant(:read)},
      {2, constant(:make_e)},
      {3, tuple({constant(:abort), source})},
      {2, tuple({constant(:stop), source})},
      {2, tuple({constant(:expire), source})},
      {2, constant(:wait)}
    ])
  end

  property "the signal does each step as the specification permits" do
    check all(
            commands <- list_of(command(), max_length: 12),
            swap <- boolean(),
            max_runs: 60
          ) do
      run_commands(commands, swap)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the signal does the steps of known lists of commands as the specification permits" do
    for commands <- [
          # The reason of the first abort stays after the second abort.
          [:op, {:abort, "a"}, :read, {:abort, "b"}, :read],
          # The event fires at L before E, also when the process of E
          # started first.
          [:make_e, :op, {:abort, "b"}, :read],
          # A source that stopped with no abort: L reads as aborted, with
          # the default reason, and an operation starts no process.
          [{:stop, "a"}, :read, :op, :make_e, {:abort, "b"}, :read],
          # After the linger time of the row of the first abort, the reason
          # is the default reason, also after a later abort.
          [{:abort, "a"}, {:expire, "a"}, :read, {:abort, "b"}, :read],
          # An abort before the stop of a different source: the reason of
          # the abort.
          [{:abort, "b"}, {:stop, "a"}, :read, {:expire, "b"}, :read],
          # The process of L with no use stops, and the next operation
          # starts a new process.
          [:op, :remove, :wait, {:stop, "b"}, :read, :op],
          [:op, :remove, :wait, :op, :make_e, {:abort, "a"}, :remove, :op]
        ],
        swap <- [false, true] do
      run_commands(commands, swap)
    end
  end

  # The specification finds the bug "mark_given_reason" only when two
  # sources abort at the same time. The test makes that sequence: the abort
  # of source a waits for a dependent signal D that goes before L, and then
  # the abort of source b marks L first. L must take the reason of a.
  test "the process of L takes the reason of the first abort, also when a later abort marks it" do
    test = self()
    [a, b] = [AbortController.new(), AbortController.new()]
    d = AbortSignal.any([a.signal])
    EventTarget.add_event_listener(d, "abort", fn -> :ok end)
    l = AbortSignal.any([a.signal, b.signal])

    EventTarget.add_event_listener(l, "abort", fn ->
      send(test, {:mark, Reasons.get(l.ref, AbortSignal.__listener_pid__(l))})
    end)

    d_pid = AbortSignal.__listener_pid__(d)
    true = :erlang.suspend_process(d_pid)
    spawn(fn -> send(test, {:aborted, AbortController.abort(a, :first)}) end)

    # The row of a is in the store before the abort of a marks D. The row
    # stays: the abort of a waits for D, which is suspended.
    Poll.eventually(fn -> Reasons.member?(a.signal.ref, a.signal.pid) end)
    assert AbortController.abort(b, :second) == :ok
    assert_received {:mark, :first}

    true = :erlang.resume_process(d_pid)
    assert_receive {:aborted, :ok}
    assert AbortSignal.reason(l) == :first
  end

  defp run_commands(commands, swap) do
    system = start_system(swap)
    model = SpecModel.start("LazyAny", @config)

    try do
      Enum.reduce(commands, model, fn command, model ->
        model = follow(model, system)
        model = run(command, model, system)
        model = follow(model, system)
        assert_same_state(model, system)
        model
      end)
    after
      stop_system(system)
    end
  end

  # ---------------------------------------------------------------------------
  # The real system: the owners of the sources, the copy of L, and the maker
  # of the signal E. A table keeps the real process of each process of the
  # specification.
  # ---------------------------------------------------------------------------

  defp start_system(swap) do
    test = self()
    owners = for _ <- @sources, do: spawn(fn -> owner(test) end)

    controllers =
      for owner <- owners do
        assert_receive {:controller, ^owner, controller}
        {owner, controller}
      end

    [{owner_a, a}, {owner_b, b}] = Enum.sort_by(controllers, fn {_owner, c} -> c.signal.pid end)
    signals = if swap, do: [b.signal, a.signal], else: [a.signal, b.signal]
    l = AbortSignal.any(signals)
    copy = spawn(fn -> copy(l, test) end)

    %{
      sources: %{"a" => a, "b" => b},
      owners: %{"a" => owner_a, "b" => owner_b},
      e_sources: Enum.reverse(signals),
      l: l,
      copy: copy,
      table: :ets.new(:lazy_any_processes, [:public])
    }
  end

  defp owner(test) do
    send(test, {:controller, self(), AbortController.new()})

    receive do
      :stop -> :ok
    end
  end

  defp stop_system(system) do
    pids = [system.copy | Map.values(system.owners)]

    pids =
      case maker(system) do
        nil -> pids
        {maker, _pid} -> [maker | pids]
      end

    Enum.each(pids, &Process.exit(&1, :kill))
    :ets.delete(system.table)
  end

  # The copy of L. Its listener reads the reason of the process of L, which
  # the abort of a source marked: the process is alive while the event
  # runs.
  defp copy(l, test) do
    listener = fn ->
      send(test, {:event, "L", Reasons.get(l.ref, AbortSignal.__listener_pid__(l))})
    end

    copy_loop(l, listener)
  end

  defp copy_loop(l, listener) do
    receive do
      {:op, from} ->
        EventTarget.add_event_listener(l, "abort", listener)
        send(from, {:reply, self(), AbortSignal.__listener_pid__(l)})

      {:remove, from} ->
        EventTarget.remove_event_listener(l, "abort", listener)
        send(from, {:reply, self(), :ok})
    end

    copy_loop(l, listener)
  end

  defp request(system, request) do
    pid = system.copy
    send(pid, {request, self()})

    receive do
      {:reply, ^pid, reply} -> reply
    after
      2_000 -> flunk("the copy gave no reply to #{inspect(request)}")
    end
  end

  defp real_pid(system, gen) do
    case :ets.lookup(system.table, gen) do
      [{^gen, pid}] -> pid
      [] -> nil
    end
  end

  defp maker(system) do
    case :ets.lookup(system.table, :maker) do
      [{:maker, maker, pid}] -> {maker, pid}
      [] -> nil
    end
  end

  defp source_pid(system, source), do: system.sources[source].signal.pid
  defp source_ref(system, source), do: system.sources[source].signal.ref

  # ---------------------------------------------------------------------------
  # One command, on the real system and on the specification
  # ---------------------------------------------------------------------------

  defp run(:op, model, system) do
    if SpecModel.enabled?(model, "Want") do
      reply = request(system, :op)

      # A process of L with no use can stop before the operation: the copy
      # then starts a new one.
      model =
        model
        |> follow(system)
        |> SpecModel.step!("Want")
        |> SpecModel.settle(start_actions())

      record(system, SpecModel.to_map(model), reply)
      model
    else
      model
    end
  end

  defp run(:remove, model, system) do
    if SpecModel.enabled?(model, "Remove") do
      assert request(system, :remove) == :ok
      SpecModel.step!(model, "Remove")
    else
      model
    end
  end

  defp run(:read, model, system) do
    before = AbortSignal.__listener_pid__(system.l)
    expected = read_reason(SpecModel.to_map(model))
    aborted = AbortSignal.aborted?(system.l)
    reason = AbortSignal.reason(system.l)
    again = AbortSignal.reason(system.l)

    assert aborted == (expected != "none")
    assert reason == value(expected)
    assert again == reason

    # A read starts no process.
    if before == nil, do: assert(AbortSignal.__listener_pid__(system.l) == nil)
    model
  end

  defp run(:make_e, model, system) do
    if SpecModel.enabled?(model, "MakeE") do
      {maker, pid} = start_maker(system.e_sources)
      :ets.insert(system.table, {:maker, maker, pid})
      model = model |> SpecModel.step!("MakeE") |> SpecModel.settle([{"EAdd", []}])
      assert is_pid(pid) == (SpecModel.get(model, "e") == "run")
      model
    else
      model
    end
  end

  defp run({:abort, source}, model, system) do
    if SpecModel.enabled?(model, "Abort", [source]) do
      state = SpecModel.to_map(model)
      live = for gen <- gens(), alive?(state, gen), do: real_pid(system, gen)
      e = if state["e"] == "run", do: [elem(maker(system), 1)], else: []
      pids = [source_pid(system, source) | live ++ e]
      monitors = Enum.map(pids, &{&1, Process.monitor(&1)})

      assert AbortController.abort(system.sources[source], @reasons[source]) == :ok

      model =
        model
        |> SpecModel.step!("Abort", [source])
        |> SpecModel.settle([{"Mark", [source]}])

      assert_events(SpecModel.to_map(model), state, source)
      model = SpecModel.step!(model, "AbortEnd", [source])

      # The source and each marked process stop when the steps end.
      for {pid, monitor} <- monitors do
        assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
      end

      model
    else
      model
    end
  end

  defp run({:stop, source}, model, system) do
    if SpecModel.enabled?(model, "StopUnused", [source]) do
      pid = source_pid(system, source)
      monitor = Process.monitor(pid)
      send(system.owners[source], :stop)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
      SpecModel.step!(model, "StopUnused", [source])
    else
      model
    end
  end

  # The test waits until the end time of the row, and then the store does
  # a sweep.
  defp run({:expire, source}, model, system) do
    if SpecModel.enabled?(model, "RowExpire", [source]) do
      key = {source_ref(system, source), source_pid(system, source)}

      [{^key, _reason, end_time, _order}] = :ets.lookup(Reasons, key)
      pass_time(end_time)
      sweep(Process.whereis(Reasons))
      refute Reasons.member?(elem(key, 0), elem(key, 1))

      # The sweep also removes each other row whose end time passed.
      Enum.reduce(@sources, model, &follow_row(&2, system, &1))
    else
      model
    end
  end

  # The process of L with no use stops after the linger time.
  defp run(:wait, model, system) do
    Enum.reduce(gens(), model, fn gen, model ->
      if SpecModel.enabled?(model, "Expire", [gen]) do
        assert_down(real_pid(system, gen))
        SpecModel.step!(model, "Expire", [gen])
      else
        model
      end
    end)
  end

  defp follow_row(model, system, source) do
    if SpecModel.get(model, "row")[source] != 0 and
         not Reasons.member?(source_ref(system, source), source_pid(system, source)),
       do: SpecModel.step!(model, "RowExpire", [source]),
       else: model
  end

  # The real copy found the process of the specification, or no process
  # when the process found a source aborted and stopped.
  defp record(system, %{"use" => "listener", "lgen" => gen}, reply) do
    assert is_pid(reply)
    if real_pid(system, gen) == nil, do: :ets.insert(system.table, {gen, reply})
    assert real_pid(system, gen) == reply
  end

  defp record(_system, %{"use" => "none"}, reply), do: assert(reply == nil)

  defp start_actions do
    [{"Start", []}, {"Join", []}] ++
      Enum.map(gens(), &{"InitAdd", [&1]}) ++ [{"Got", []}]
  end

  # The maker of the signal E keeps it, with a listener that tells the test.
  # The listener starts the process of E.
  defp start_maker(sources) do
    test = self()

    maker =
      spawn(fn ->
        e = AbortSignal.any(sources)
        EventTarget.add_event_listener(e, "abort", fn -> send(test, {:event, "E"}) end)
        send(test, {:e, self(), AbortSignal.__listener_pid__(e)})
        Process.sleep(:infinity)
      end)

    assert_receive {:e, ^maker, pid}
    {maker, pid}
  end

  # The listeners ran in this process before the abort returned, in the
  # sequence of the marks. The process of L has the listener of the copy
  # only when the copy has a listener on it.
  defp assert_events(state, before, source) do
    events = events()
    listener = if before["use"] == "listener", do: before["lgen"]

    expected =
      Enum.reject(state["log"][source], fn event ->
        event == "L" and listener not in state["marked"][source]
      end)

    assert Enum.map(events, &elem(&1, 1)) == expected

    # The process of L has the reason of the first abort.
    for {:event, "L", reason} <- events do
      assert reason == value(at(state, "preason", listener))
    end
  end

  defp events do
    receive do
      {:event, _signal, _reason} = event -> [event | events()]
      {:event, _signal} = event -> [event | events()]
    after
      0 -> []
    end
  end

  # A process of L with no use stops after the linger time, at each time:
  # the model does the step when the real process stopped.
  defp follow(model, system) do
    Enum.reduce(gens(), model, fn gen, model ->
      pid = real_pid(system, gen)

      if at(SpecModel.to_map(model), "pstate", gen) == "run" and pid != nil and
           not Process.alive?(pid),
         do: SpecModel.step!(model, "Expire", [gen]),
         else: model
    end)
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  defp pass_time(end_time) do
    if System.monotonic_time(:millisecond) > end_time, do: :ok, else: pass_time(end_time)
  end

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)
    Enum.each(@sources, &assert_same_source(state, system, &1))

    entries = Enum.map(@sources, &Reasons.entry(source_ref(system, &1), source_pid(system, &1)))

    with [{order_a, _}, {order_b, _}] <- entries do
      assert order_a < order_b == state["row"]["a"] < state["row"]["b"]
    end

    assert_same_process(model, state, system)

    with {_maker, pid} when is_pid(pid) <- maker(system) do
      assert Process.alive?(pid) == state["e"] in ["init", "run", "aborted"]
    end
  end

  defp assert_same_source(state, system, source) do
    pid = source_pid(system, source)
    assert Process.alive?(pid) == state["alive"][source]

    case Reasons.entry(source_ref(system, source), pid) do
      nil -> assert state["row"][source] == 0
      {_order, reason} -> assert reason == value(state["why"][source])
    end

    # A source removes a dependent signal that stopped when it gets the
    # message of the stop.
    if state["alive"][source] do
      expected = state["deps"][source]

      Poll.eventually(fn -> real_deps(system, state, source) == expected end,
        message: fn ->
          "the source #{source} has the dependent signals " <>
            "#{inspect(real_deps(system, state, source))}, and the specification has " <>
            inspect(expected)
        end
      )
    end
  end

  defp assert_same_process(model, state, system) do
    live = for gen <- gens(), alive?(state, gen), do: gen
    real = AbortSignal.__listener_pid__(system.l)

    case live do
      [] ->
        assert real == nil

      [gen] ->
        pid = real_pid(system, gen)

        # A process with no use can stop at each time.
        if SpecModel.enabled?(model, "Expire", [gen]),
          do: assert(real in [pid, nil]),
          else: assert(real == pid)

        if real != nil and Process.alive?(real) do
          real_state = :sys.get_state(real)
          assert real_state.keepers == %{}
          listener = state["use"] == "listener" and state["lgen"] == gen
          assert MapSet.member?(Listeners.owners(real_state.listeners), system.copy) == listener
        end
    end
  end

  # The dependent signals of the source, as the numbers of the specification.
  defp real_deps(system, state, source) do
    e = maker(system)

    for dependent <- Signals.dependents(source_pid(system, source)) do
      if e && dependent.pid == elem(e, 1),
        do: 0,
        else: Enum.find(started(state), &(real_pid(system, &1) == dependent.pid))
    end
  end

  # The reason that a read of L gives in the state: ReadReason of the
  # specification.
  defp read_reason(state) do
    no_row = Enum.filter(@sources, &(not state["alive"][&1] and state["row"][&1] == 0))
    rows = Enum.filter(@sources, &(state["row"][&1] != 0))

    cond do
      no_row != [] -> "default"
      rows != [] -> state["why"][Enum.min_by(rows, &state["row"][&1])]
      true -> "none"
    end
  end

  defp value("none"), do: nil
  defp value("default"), do: AbortSignal.default_reason()
  defp value(source), do: Map.fetch!(@reasons, source)

  defp gens, do: Enum.to_list(1..@max_gen)
  defp started(state), do: for(gen <- gens(), at(state, "pstate", gen) != "none", do: gen)
  defp alive?(state, gen), do: at(state, "pstate", gen) in ["init", "run", "aborted"]

  defp at(state, variable, gen), do: indexed(state[variable])[gen]

  # A function with the domain 1..n can come as a list.
  defp indexed(list) when is_list(list),
    do: list |> Enum.with_index(1) |> Map.new(fn {v, i} -> {i, v} end)

  defp indexed(map), do: map
end
