defmodule Web.TLA.LazyAnyConformanceTest do
  # Compares the signal of `Web.AbortSignal.any/1` with two sources with the
  # specification `tla/LazyAny.tla` (audit M-11).
  #
  # The property makes a random list of commands. A command is the add of a
  # listener by a copy of the signal L of `any/1` in a different process,
  # the remove of that listener, a read of L, the signal E of `any/1` with
  # the same sources, or the abort of a source. The test does each command
  # on the real system and on the specification, and it compares the two
  # states.
  #
  # The specification has the sources in the sequence of their references:
  # "a" is the source with the smaller reference. The test gives the sources
  # to `any/1` in a random sequence, and to E in the other sequence.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.EventTarget
  alias Web.Internal.EventTarget.Listeners
  alias Web.Test.LazyProcess
  alias Web.Test.Poll
  alias Web.Test.Signals
  alias Web.Test.SpecModel

  @sources ["a", "b"]
  @reasons %{"a" => :a, "b" => :b}
  @max_gen 4
  @config [{"MaxGen = 2", "MaxGen = #{@max_gen}"}]

  defp command do
    frequency([
      {5, constant(:op)},
      {3, constant(:remove)},
      {3, constant(:read)},
      {2, constant(:make_e)},
      {2, tuple({constant(:abort), member_of(@sources)})}
    ])
  end

  property "the signal does each step as the specification permits" do
    check all(
            commands <- list_of(command(), max_length: 12),
            swap <- boolean(),
            max_runs: 200
          ) do
      run_commands(commands, swap)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the signal does the steps of known lists of commands as the specification permits" do
    for commands <- [
          # The reason of the first abort stays after the second abort.
          [:op, {:abort, "a"}, :read, {:abort, "b"}, :read],
          [:op, {:abort, "b"}, :read, {:abort, "a"}, :read],
          # The event fires at L before E, also when the process of E
          # started first.
          [:make_e, :op, {:abort, "b"}, :read],
          # An operation after the abort starts a process that stops at
          # once. The other source then has no process.
          [{:abort, "a"}, :read, :op, :make_e, {:abort, "b"}, :read],
          [{:abort, "b"}, :op, :read, :make_e],
          # The process of L with no use stops, and the next operation
          # starts a new process.
          [:op, :remove, :read, :op],
          [:op, :remove, :op, :make_e, {:abort, "a"}, :remove, :op]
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
      send(test, {:mark, LazyProcess.state(l).aborted})
    end)

    d_pid = LazyProcess.whereis(d)
    true = :erlang.suspend_process(d_pid)
    spawn(fn -> send(test, {:aborted, AbortController.abort(a, :first)}) end)

    # The state of a changes before the abort of a marks D. The abort of a
    # waits for D, which is suspended.
    Poll.eventually(fn -> AbortSignal.aborted?(a.signal) end)
    assert AbortController.abort(b, :second) == :ok
    assert_received {:mark, {:aborted, :first}}

    true = :erlang.resume_process(d_pid)
    assert_receive {:aborted, :ok}
    assert AbortSignal.reason(l) == :first
    refute_received {:mark, _again}
  end

  defp run_commands(commands, swap) do
    system = start_system(swap)

    try do
      Enum.reduce(commands, SpecModel.start("LazyAny", @config), fn command, model ->
        model = command |> run(model, system) |> SpecModel.settle(unused_actions())
        assert_same_state(model, system)
        model
      end)
    after
      stop_system(system)
    end
  end

  # ---------------------------------------------------------------------------
  # The real system: the copy of L, and the maker of the signal E. A table
  # keeps the real process of each process of the specification.
  # ---------------------------------------------------------------------------

  defp start_system(swap) do
    test = self()

    [a, b] = Enum.sort_by([AbortController.new(), AbortController.new()], & &1.signal.ref)
    signals = if swap, do: [b.signal, a.signal], else: [a.signal, b.signal]
    l = AbortSignal.any(signals)
    copy = spawn(fn -> copy(l, test) end)

    %{
      sources: %{"a" => a, "b" => b},
      e_sources: Enum.reverse(signals),
      l: l,
      copy: copy,
      table: :ets.new(:lazy_any_processes, [:public])
    }
  end

  defp stop_system(system) do
    Process.exit(system.copy, :kill)
    with {maker, _pid} <- maker(system), do: Process.exit(maker, :kill)
    :ets.delete(system.table)
  end

  # The copy of L. Its listener reads the reason of the process of L, which
  # the abort of a source marked: the process is alive while the event
  # runs.
  defp copy(l, test) do
    copy_loop(l, fn -> send(test, {:event, "L", LazyProcess.state(l).aborted}) end)
  end

  defp copy_loop(l, listener) do
    receive do
      {:op, from} ->
        EventTarget.add_event_listener(l, "abort", listener)
        send(from, {:reply, self(), LazyProcess.whereis(l)})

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

  # ---------------------------------------------------------------------------
  # One command, on the real system and on the specification
  # ---------------------------------------------------------------------------

  defp run(:op, model, system) do
    if SpecModel.enabled?(model, "Want") do
      reply = request(system, :op)
      model = model |> SpecModel.step!("Want") |> SpecModel.settle(start_actions())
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
    before = LazyProcess.whereis(system.l)
    first = first_source(SpecModel.to_map(model))

    assert AbortSignal.aborted?(system.l) == (first != nil)
    assert AbortSignal.reason(system.l) == @reasons[first]

    # A read starts no process.
    assert LazyProcess.whereis(system.l) == before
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
      before = SpecModel.to_map(model)
      assert AbortController.abort(system.sources[source], @reasons[source]) == :ok

      model =
        model
        |> SpecModel.step!("Abort", [source])
        |> SpecModel.settle([{"See", [source]}, {"Mark", [source]}])

      assert_events(SpecModel.to_map(model), before, source)

      # Each marked process, and the process of the source, stop when the
      # steps end.
      SpecModel.settle(model, [{"AbortEnd", [source]}])
    else
      model
    end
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

  # A process with no use stops.
  defp unused_actions,
    do: Enum.map(gens(), &{"Expire", [&1]}) ++ Enum.map(@sources, &{"SourceStop", [&1]})

  # The maker of the signal E keeps it, with a listener that tells the test.
  # The listener starts the process of E.
  defp start_maker(sources) do
    test = self()

    maker =
      spawn(fn ->
        e = AbortSignal.any(sources)
        EventTarget.add_event_listener(e, "abort", fn -> send(test, {:event, "E"}) end)
        send(test, {:e, self(), LazyProcess.whereis(e)})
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
    for {:event, "L", aborted} <- events do
      assert aborted == {:aborted, @reasons[at(state, "preason", listener)]}
    end
  end

  defp events do
    receive do
      {:event, _signal, _aborted} = event -> [event | events()]
      {:event, _signal} = event -> [event | events()]
    after
      0 -> []
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)
    Enum.each(@sources, &assert_same_source(state, system, &1))
    assert_same_process(state, system)

    with {_maker, pid} when is_pid(pid) <- maker(system) do
      if state["e"] == "run", do: assert(Process.alive?(pid)), else: assert_down(pid)
    end
  end

  defp assert_same_source(state, system, source) do
    signal = system.sources[source].signal
    assert AbortSignal.aborted?(signal) == state["order"][source] > 0

    if state["alive"][source] do
      expected = state["deps"][source]

      # A source removes a dependent signal that stopped when it gets the
      # message of the stop.
      Poll.eventually(fn -> real_deps(system, state, signal) == expected end,
        message: fn ->
          "the source #{source} has the dependent signals " <>
            "#{inspect(real_deps(system, state, signal))}, and the specification has " <>
            inspect(expected)
        end
      )
    else
      assert LazyProcess.await_stop(signal) == :ok
    end
  end

  defp assert_same_process(state, system) do
    case for gen <- gens(), at(state, "pstate", gen) == "run", do: gen do
      [] ->
        assert LazyProcess.await_stop(system.l) == :ok

      [gen] ->
        pid = real_pid(system, gen)
        assert LazyProcess.whereis(system.l) == pid
        real = :sys.get_state(pid)
        assert real.keepers == %{}
        assert Listeners.owners(real.listeners) == MapSet.new([system.copy])
    end
  end

  # The dependent signals of the source, as the numbers of the specification.
  defp real_deps(system, state, signal) do
    e = maker(system)

    for pid <- Signals.dependents(signal) do
      if e && pid == elem(e, 1),
        do: 0,
        else: Enum.find(started(state), &(real_pid(system, &1) == pid))
    end
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  # The source that aborted first: FirstSource of the specification.
  defp first_source(state) do
    @sources
    |> Enum.filter(&(state["order"][&1] > 0))
    |> Enum.min_by(&state["order"][&1], fn -> nil end)
  end

  defp gens, do: Enum.to_list(1..@max_gen)
  defp started(state), do: for(gen <- gens(), at(state, "pstate", gen) != "none", do: gen)
  defp at(state, variable, gen), do: indexed(state[variable])[gen]

  # A function with the domain 1..n can come as a list.
  defp indexed(list) when is_list(list),
    do: list |> Enum.with_index(1) |> Map.new(fn {v, i} -> {i, v} end)

  defp indexed(map), do: map
end
