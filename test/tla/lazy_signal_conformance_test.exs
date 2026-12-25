defmodule Web.TLA.LazySignalConformanceTest do
  # Compares the process of the signal of a real `Web.Request` with the
  # specification `tla/LazySignal.tla`.
  #
  # The first property makes a random list of commands. A command is the
  # operation of a copy of the struct in a different process (a listener),
  # a read of a copy, the stop of a copy, the signal E of
  # `Web.AbortSignal.any/1`, or the abort of the source. The test does each
  # command on the real system and on the specification, and it compares the
  # two states. An operation of a copy is one call of the real code: the
  # specification does all the steps of the copy and of the process of the
  # signal.
  #
  # The second property lets copies do their operations at the same time,
  # while the source aborts. The test cannot control the steps of the
  # processes, thus it checks the properties of the specification on the
  # results: one process, and each listener that a copy added before it
  # saw the abort runs.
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

  @copies ["c1", "c2", "c3"]
  @config [
    {~s(Copies = {"c1", "c2"}), ~s(Copies = {"c1", "c2", "c3"})},
    {"MaxGen = 2", "MaxGen = 3"}
  ]

  defp command do
    copy = member_of(@copies)

    frequency([
      {6, tuple({constant(:op), copy})},
      {3, tuple({constant(:read), copy})},
      {2, tuple({constant(:stop), copy})},
      {2, constant(:make_e)},
      {2, constant(:abort)}
    ])
  end

  property "the signal does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 12), max_runs: 100) do
      run_commands(commands)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the signal does the steps of known lists of commands as the specification permits" do
    for commands <- [
          # The process stops with its last copy, and a different copy
          # starts a new one.
          [{:op, "c1"}, {:stop, "c1"}, {:op, "c2"}, :abort],
          # The signal E is made before the process of the signal.
          [:make_e, {:op, "c1"}, {:op, "c2"}, :abort],
          # An operation after the abort starts a process that stops at once.
          [:abort, {:op, "c1"}, {:read, "c2"}],
          # A copy that stops removes its listener only.
          [{:op, "c1"}, {:op, "c2"}, {:stop, "c2"}, :abort]
        ] do
      run_commands(commands)
    end
  end

  # Copies do their operations at the same time, and the test aborts the
  # source at a random moment between them. A copy that reads the signal
  # not aborted after its operation added its listener before the abort:
  # its listener must run.
  property "copies that start the process at the same time get one process" do
    check all(count <- integer(2..6), abort_at <- integer(0..6), max_runs: 50) do
      controller = AbortController.new()
      signal = Web.Request.new("https://example.com/", signal: controller.signal).signal
      test = self()

      copies =
        for index <- 1..count do
          spawn_link(fn ->
            receive do
              :go -> :ok
            end

            listener = fn -> send(test, {:fired, index}) end
            EventTarget.add_event_listener(signal, "abort", listener)

            send(
              test,
              {:done, index, LazyProcess.whereis(signal), AbortSignal.aborted?(signal)}
            )

            receive do
              :stop -> :ok
            end
          end)
        end

      Enum.each(copies, &send(&1, :go))
      if abort_at < count, do: wait_done(abort_at)
      :ok = AbortController.abort(controller, :why)
      results = for index <- 1..count, do: receive_done(index)

      # The copies that found the signal not aborted after their operation
      # used one process, and their listeners ran one time each.
      before = for {index, pid, false} <- results, do: {index, pid}
      assert before |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() <= 1

      for {index, _pid} <- before do
        assert_received {:fired, ^index}
        refute_received {:fired, ^index}
      end

      # Each process stops: the source aborted.
      for {_index, pid, _aborted} <- results, is_pid(pid), do: assert_down(pid)
      assert LazyProcess.await_stop(signal) == :ok
      Enum.each(copies, &send(&1, :stop))
      flush_fired()
    end
  end

  defp wait_done(0), do: :ok

  defp wait_done(count) do
    assert_receive {:done, _index, _pid, _aborted} = message
    send(self(), {:early, message})
    wait_done(count - 1)
  end

  defp receive_done(index) do
    receive do
      {:early, {:done, ^index, pid, aborted}} -> {index, pid, aborted}
      {:done, ^index, pid, aborted} -> {index, pid, aborted}
    after
      2_000 -> flunk("the copy #{index} did not end its operation")
    end
  end

  defp flush_fired do
    receive do
      {:fired, _index} -> flush_fired()
    after
      0 -> :ok
    end
  end

  defp run_commands(commands) do
    system = start_system()
    model = SpecModel.start("LazySignal", @config)

    try do
      Enum.reduce(commands, model, fn command, model ->
        model = command |> run(model, system) |> follow_expire(system)
        assert_same_state(model, system)
        model
      end)
    after
      stop_system(system)
    end
  end

  # ---------------------------------------------------------------------------
  # The real system: the copies, and the maker of the signal E. A table keeps
  # the real process of each process of the specification.
  # ---------------------------------------------------------------------------

  defp start_system do
    test = self()
    controller = AbortController.new()
    signal = Web.Request.new("https://example.com/", signal: controller.signal).signal
    copies = Map.new(@copies, &{&1, spawn(fn -> copy(&1, signal, test) end)})
    table = :ets.new(:lazy_signal_processes, [:public])

    %{controller: controller, signal: signal, copies: copies, table: table}
  end

  defp stop_system(system) do
    for pid <- Map.values(system.copies), do: Process.exit(pid, :kill)

    case maker(system) do
      nil -> :ok
      {maker, _e} -> Process.exit(maker, :kill)
    end

    :ets.delete(system.table)
  end

  defp copy(name, signal, test) do
    receive do
      {:op, from} ->
        EventTarget.add_event_listener(signal, "abort", fn -> send(test, {:event, "L", name}) end)
        send(from, {:reply, self(), LazyProcess.whereis(signal)})

      {:read, from} ->
        reply =
          {AbortSignal.aborted?(signal), AbortSignal.reason(signal), AbortSignal.onabort(signal)}

        send(from, {:reply, self(), reply})
    end

    copy(name, signal, test)
  end

  defp request(system, name, request) do
    pid = system.copies[name]
    send(pid, {request, self()})

    receive do
      {:reply, ^pid, reply} -> reply
    after
      2_000 -> flunk("the copy #{name} gave no reply to #{inspect(request)}")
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
      [{:maker, maker, e}] -> {maker, e}
      [] -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # One command, on the real system and on the specification
  # ---------------------------------------------------------------------------

  defp run({:op, name}, model, system) do
    state = SpecModel.to_map(model)

    if name in state["live"] and state["pc"][name] == "idle" do
      started = started(state)
      reply = request(system, name, :op)

      model =
        model
        |> SpecModel.step!("Begin", [name])
        |> SpecModel.settle(copy_actions(name))

      state = SpecModel.to_map(model)
      assert state["pc"][name] == "done"

      # A new process of the specification: the real copy found it.
      Enum.each(started(state) -- started, &record(system, state, &1, reply))
      model
    else
      model
    end
  end

  defp run({:read, name}, model, system) do
    if name in SpecModel.get(model, "live") do
      before = LazyProcess.whereis(system.signal)
      aborted = SpecModel.get(model, "src") == "aborted"
      reason = if aborted, do: :why

      assert request(system, name, :read) == {aborted, reason, nil}
      # A read starts no process.
      assert LazyProcess.whereis(system.signal) == before
    end

    model
  end

  defp run({:stop, name}, model, system) do
    if name in SpecModel.get(model, "live") do
      pid = system.copies[name]
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
      SpecModel.step!(model, "CopyStop", [name])
    else
      model
    end
  end

  defp run(:make_e, model, system) do
    if SpecModel.enabled?(model, "MakeE") do
      {maker, e} = start_maker(system.controller.signal)
      :ets.insert(system.table, {:maker, maker, e})
      SpecModel.step!(model, "MakeE")
    else
      model
    end
  end

  defp run(:abort, model, system) do
    if SpecModel.enabled?(model, "Abort") do
      state = SpecModel.to_map(model)
      fired = state["fired"]

      marked =
        for gen <- gens(state), at(state, "pstate", gen) == "run", do: real_pid(system, gen)

      monitors = Enum.map(marked, &Process.monitor/1)

      assert AbortController.abort(system.controller, :why) == :ok
      model = model |> SpecModel.step!("Abort") |> SpecModel.settle([{"Fire", []}])
      state = SpecModel.to_map(model)

      # The listeners ran in this process before the abort returned, in the
      # sequence of the dependent signals.
      events = events()
      names = for {:event, "L", name} <- events, into: MapSet.new(), do: name
      assert names == MapSet.difference(state["fired"], fired)

      expected = Enum.reject(state["log"], &(&1 == "L" and names == MapSet.new()))
      assert events |> Enum.map(&elem(&1, 1)) |> Enum.dedup() == expected

      # The marked processes stop after their event.
      for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})
      model
    else
      model
    end
  end

  defp record(system, state, gen, reply) do
    if alive?(state, gen) do
      assert is_pid(reply)
      :ets.insert(system.table, {gen, reply})
    else
      assert reply == nil
    end
  end

  # The maker of the signal E keeps it, with a listener that tells the test.
  # The listener starts the process of E.
  defp start_maker(source) do
    test = self()

    maker =
      spawn(fn ->
        e = AbortSignal.any([source])
        EventTarget.add_event_listener(e, "abort", fn -> send(test, {:event, "E"}) end)
        send(test, {:e, LazyProcess.whereis(e)})
        Process.sleep(:infinity)
      end)

    assert_receive {:e, e}
    assert is_pid(e)
    {maker, e}
  end

  defp copy_actions(name) do
    ready = for gen <- 1..length(@copies), do: {"Ready", [gen]}

    Enum.map(~w(Look Start), &{&1, [name]}) ++
      ready ++ Enum.map(~w(Keep Add Release), &{&1, [name]})
  end

  defp events do
    receive do
      {:event, _type, _name} = event -> [event | events()]
      {:event, _type} = event -> [event | events()]
    after
      0 -> []
    end
  end

  # A process with no use stops, and a process with a use does not stop.
  defp follow_expire(model, system) do
    model
    |> SpecModel.to_map()
    |> gens()
    |> Enum.reduce(model, fn gen, model ->
      if SpecModel.enabled?(model, "Expire", [gen]) do
        assert_down(real_pid(system, gen))
        SpecModel.step!(model, "Expire", [gen])
      else
        model
      end
    end)
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)

    assert AbortSignal.aborted?(system.controller.signal) == (state["src"] == "aborted")

    alive = for gen <- gens(state), alive?(state, gen), do: gen
    assert length(alive) <= 1

    Enum.each(started(state), &assert_same_process(state, system, &1))

    if state["src"] == "open" do
      expected = state["deps"]

      Poll.eventually(fn -> real_deps(system, state) == expected end,
        message: fn ->
          "the source has the dependent signals #{inspect(real_deps(system, state))}, " <>
            "and the specification has #{inspect(expected)}"
        end
      )
    end

    # A process that stopped does not start again: only a stop needs a wait.
    with {_maker, e} <- maker(system) do
      if state["e"] in ["run", "aborted"],
        do: assert(Process.alive?(e), "the process of E stopped: #{inspect(state)}"),
        else: assert_down(e)
    end
  end

  defp assert_same_process(state, system, gen) do
    pid = real_pid(system, gen)

    if alive?(state, gen) do
      assert LazyProcess.whereis(system.signal) == pid
      # The process gets the stop of a copy a short time later.
      Poll.eventually(fn ->
        real = :sys.get_state(pid)
        real.keepers == %{} and owner_names(system, real) == at(state, "listeners", gen)
      end)
    else
      if pid, do: assert_down(pid)
    end
  end

  defp owner_names(system, real) do
    owners = Listeners.owners(real.listeners)
    for {name, pid} <- system.copies, MapSet.member?(owners, pid), into: MapSet.new(), do: name
  end

  # The dependent signals of the source, as the numbers of the specification.
  defp real_deps(system, state) do
    e = maker(system)

    for pid <- Signals.dependents(system.controller.signal) do
      if e && pid == elem(e, 1),
        do: 0,
        else: Enum.find(started(state), &(real_pid(system, &1) == pid))
    end
  end

  defp gens(state), do: state["pstate"] |> indexed() |> Map.keys()
  defp started(state), do: for({gen, value} <- indexed(state["pstate"]), value != "none", do: gen)
  defp alive?(state, gen), do: at(state, "pstate", gen) in ["init", "run", "aborted"]

  defp at(state, variable, gen), do: indexed(state[variable])[gen]

  # A function with the domain 1..n can come as a list.
  defp indexed(list) when is_list(list),
    do: list |> Enum.with_index(1) |> Map.new(fn {v, i} -> {i, v} end)

  defp indexed(map), do: map
end
