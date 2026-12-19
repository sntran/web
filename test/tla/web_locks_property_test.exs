defmodule Web.TLA.WebLocksPropertyTest do
  # Checks the invariants of `tla/WebLocks.tla` on the real lock manager
  # (`Web.Internal.LockManager`), with more clients, names, and requests
  # than the conformance test, and with signals that two or more requests
  # share.
  #
  # A run does random commands: requests of three clients for two names,
  # in each mode, with one of two signals or with no signal; the end of a
  # callback; the abort of a signal; the stop of a client; and the stop of
  # a callback process. After the end or the stop of a callback, the test
  # waits until the lock manager releases its lock. After each command, the
  # test takes a snapshot of the state of the lock manager
  # (`:sys.get_state/1`, between two messages), waits until each callback
  # of a held lock starts or stops, and checks:
  #
  #   * OneExclusiveHolder and NoSharedWithExclusive for each name;
  #   * SharedCount: the count of the shared locks of a name is the count
  #     of its held shared locks;
  #   * ClientIndex: the requests that the lock manager keeps for a client
  #     are the requests of that client that wait, hold a lock, or got
  #     `nil`;
  #   * the links of each queue go from its first request to its last
  #     request in the two directions, and each request that waits for a
  #     signal is in the requests of that signal;
  #   * ManagerRuns: the lock manager is the same process.
  #
  # At the end, each client stops, and the lock manager keeps no request
  # of the run. No callback whose promise an abort rejected runs: the
  # abort of a request that the abort of an earlier request granted has no
  # effect, as an abort after the grant.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @manager Web.Internal.LockManager

  defp command do
    frequency([
      {6,
       tuple({
         constant(:request),
         integer(0..2),
         frequency([{3, constant("a")}, {1, constant("b")}]),
         member_of(["exclusive", "shared"]),
         member_of([nil, 0, 1])
       })},
      {2, tuple({constant(:finish), integer(0..20)})},
      {1, tuple({constant(:abort), integer(0..1)})},
      {1, tuple({constant(:stop), integer(0..2)})},
      {1, tuple({constant(:crash), integer(0..20)})}
    ])
  end

  property "the lock manager keeps the invariants of the specification" do
    check all(commands <- list_of(command(), max_length: 40), max_runs: 300) do
      system = start_system()

      try do
        system = Enum.reduce(commands, system, &(&2 |> run(&1) |> check_invariants()))
        finish(system)
      after
        Enum.each(system.clients, &Process.exit(&1, :kill))
        Enum.each(system.running, fn {_id, pid} -> Process.exit(pid, :kill) end)
      end
    end
  end

  defp start_system do
    run = System.unique_integer([:positive])

    %{
      run: run,
      names: %{"a" => "property-#{run}-a", "b" => "property-#{run}-b"},
      clients: for(_index <- 0..2, do: spawn(fn -> receive(do: (:stop -> :ok)) end)),
      stopped: MapSet.new(),
      controllers: [Web.AbortController.new(), Web.AbortController.new()],
      aborted: MapSet.new(),
      manager: Process.whereis(@manager),
      promises: %{},
      rejected: %{},
      running: %{},
      ran: MapSet.new(),
      seen: MapSet.new(),
      next: 0
    }
  end

  # ---------------------------------------------------------------------------
  # The commands
  # ---------------------------------------------------------------------------

  defp run(system, {:request, client, name, mode, signal}) do
    pid = Enum.at(system.clients, client)

    if MapSet.member?(system.stopped, pid) do
      system
    else
      id = system.next
      test = self()
      run = system.run
      options = [mode: mode] ++ signal_option(system, signal)

      # The message has the run: a callback of an earlier run can start
      # after the end of that run.
      callback = fn _lock ->
        send(test, {:started, run, id, self()})

        receive do
          :finish -> :done
        end
      end

      promise =
        Web.Promise.with_owner(pid, fn ->
          Web.LockManager.request(system.names[name], options, callback)
        end)

      %{system | next: id + 1, promises: Map.put(system.promises, id, promise)}
    end
  end

  defp run(system, {:finish, index}) do
    system = started(system)

    case pick(system.running, index) do
      {id, pid} ->
        send(pid, :finish)
        await_release(pid)
        %{system | running: Map.delete(system.running, id)}

      nil ->
        system
    end
  end

  defp run(system, {:abort, index}) do
    Web.AbortController.abort(Enum.at(system.controllers, index), {:abort, system.run})
    %{system | aborted: MapSet.put(system.aborted, index)}
  end

  defp run(system, {:stop, client}) do
    pid = Enum.at(system.clients, client)
    Process.exit(pid, :kill)
    %{system | stopped: MapSet.put(system.stopped, pid)}
  end

  defp run(system, {:crash, index}) do
    system = started(system)

    case pick(system.running, index) do
      {id, pid} ->
        Process.exit(pid, :kill)
        await_release(pid)
        %{system | running: Map.delete(system.running, id)}

      nil ->
        system
    end
  end

  defp signal_option(_system, nil), do: []
  defp signal_option(system, index), do: [signal: Enum.at(system.controllers, index).signal]

  defp pick(running, _index) when running == %{}, do: nil
  defp pick(running, index), do: running |> Enum.sort() |> Enum.at(rem(index, map_size(running)))

  # The callbacks that started since the last command.
  defp started(%{run: run} = system) do
    receive do
      {:started, ^run, id, pid} -> started(start(system, id, pid))
    after
      0 -> system
    end
  end

  defp start(system, id, pid) do
    %{
      system
      | running: Map.put(system.running, id, pid),
        ran: MapSet.put(system.ran, id),
        seen: MapSet.put(system.seen, pid)
    }
  end

  # The test waits until each callback process of a held lock starts its
  # callback or stops. Thus the next command knows all the callbacks that
  # run.
  defp await_started(%{run: run} = system, pids) do
    Enum.reduce(pids, system, fn pid, system ->
      if MapSet.member?(system.seen, pid) do
        system
      else
        monitor = Process.monitor(pid)

        receive do
          {:started, ^run, id, ^pid} ->
            Process.demonitor(monitor, [:flush])
            start(system, id, pid)

          {:DOWN, ^monitor, :process, ^pid, _reason} ->
            %{system | seen: MapSet.put(system.seen, pid)}
        after
          10_000 -> flunk("the callback process did not start its callback")
        end
      end
    end)
  end

  # The callback process stops (the stop of its client can have stopped
  # it already), and then the lock manager releases its lock. The test
  # asks for the state of the lock manager until the lock is not held.
  defp await_release(pid) do
    monitor = Process.monitor(pid)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      10_000 -> flunk("the callback process did not stop")
    end

    assert await(fn -> not holds?(:sys.get_state(@manager), pid) end, 100_000),
           "the lock manager did not release the lock"
  end

  defp holds?(state, pid) do
    Enum.any?(state.held, fn {_name, group} ->
      Enum.any?(group.locks, fn {_ref, lock} -> lock.pid == pid end)
    end)
  end

  defp await(fun, tries) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> await(fun, tries - 1)
    end
  end

  # ---------------------------------------------------------------------------
  # The invariants
  # ---------------------------------------------------------------------------

  defp check_invariants(system) do
    assert Process.whereis(@manager) == system.manager, "the lock manager stopped"
    state = :sys.get_state(@manager)
    names = Map.values(system.names)

    mine =
      for {ref, place} <- state.index, name(state, place) in names, into: %{}, do: {ref, place}

    Enum.each(names, &check_name(state, mine, &1))
    Enum.each(system.clients, &check_client(state, mine, &1, system))
    pids = for {ref, {:held, name}} <- mine, do: state.held[name].locks[ref].pid

    system
    |> handle_rejections()
    |> await_started(pids)
  end

  # The lock manager rejected the promises of this command before the
  # snapshot. The test awaits each rejected promise: thus the stop of its
  # client gives no report of a rejection that no code handled.
  defp handle_rejections(system) do
    rejected =
      for {id, promise} <- system.promises, match?({:rejected, _}, Web.Promise.peek(promise)) do
        {:rejected, _reason} = Web.Promise.wait(promise)
        id
      end

    %{
      system
      | promises: Map.drop(system.promises, rejected),
        rejected: Map.merge(system.rejected, Map.take(system.promises, rejected))
    }
  end

  defp name(_state, {:held, name}), do: name
  defp name(_state, place), do: elem(place, 1).name

  defp request(state, ref, {:held, name}), do: state.held[name].locks[ref]
  defp request(_state, _ref, place), do: elem(place, 1)

  defp check_name(state, mine, name) do
    case Map.fetch(state.held, name) do
      {:ok, %{locks: locks, shared: shared}} ->
        modes = locks |> Map.values() |> Enum.map(& &1.mode)
        assert locks != %{}
        assert shared == Enum.count(modes, &(&1 == "shared")), "SharedCount"

        if "exclusive" in modes,
          do: assert(modes == ["exclusive"], "OneExclusiveHolder and NoSharedWithExclusive")

        held = for {ref, {:held, ^name}} <- mine, do: ref
        assert Enum.sort(Map.keys(locks)) == Enum.sort(held)

      :error ->
        refute Enum.any?(mine, &match?({_ref, {:held, ^name}}, &1))
    end

    queued = for {ref, {:queued, %{name: ^name}, _previous, _next}} <- mine, do: ref
    assert Enum.sort(links(state, name)) == Enum.sort(queued)

    for ref <- queued do
      {:queued, request, _previous, _next} = state.index[ref]

      case request.subscription do
        %{type: :abort_signal, ref: signal} -> assert is_map_key(state.signals[signal], ref)
        _none -> :ok
      end
    end
  end

  # The references of a queue from its first request, with a check of each
  # link in the two directions.
  defp links(state, name) do
    case Map.fetch(state.queues, name) do
      {:ok, {first, last}} -> links(state.index, first, nil, last, [])
      :error -> []
    end
  end

  defp links(index, ref, previous, last, acc) do
    {:queued, _request, ^previous, next} = Map.fetch!(index, ref)

    case next do
      nil ->
        assert ref == last
        Enum.reverse([ref | acc])

      next ->
        links(index, next, ref, last, [ref | acc])
    end
  end

  # ClientIndex: the requests that the lock manager keeps for a client. A
  # client whose stop the lock manager got has no entry, and its held locks
  # stay until the stops of their callback processes.
  defp check_client(state, mine, client, system) do
    refs = for {ref, place} <- mine, request(state, ref, place).client == client, do: ref

    case Map.fetch(state.clients, client) do
      {:ok, {_monitor, known}} ->
        assert Enum.sort(MapSet.to_list(known)) == Enum.sort(refs), "ClientIndex"

      :error ->
        assert refs == [] or MapSet.member?(system.stopped, client), "ClientIndex"
    end
  end

  # ---------------------------------------------------------------------------
  # The end of a run
  # ---------------------------------------------------------------------------

  # A callback whose promise an abort rejected did not run. Then each
  # client stops: the lock manager then keeps no request of the run.
  defp finish(system) do
    system = started(system)
    reason = {:abort, system.run}

    for {id, promise} <- system.rejected, Web.Promise.peek(promise) == {:rejected, reason} do
      refute MapSet.member?(system.ran, id), "the callback of an aborted request ran"
    end

    Enum.each(system.clients, &Process.exit(&1, :kill))
    assert await_clean(Map.values(system.names), system.clients, 100_000)
    assert Process.whereis(@manager) == system.manager, "the lock manager stopped"
    flush_down()
  end

  # The monitor messages of the promises that the test awaited, and the
  # messages of the callbacks of the run.
  defp flush_down do
    receive do
      {:DOWN, _monitor, :process, _pid, _reason} -> flush_down()
      {:started, _run, _id, _pid} -> flush_down()
    after
      0 -> :ok
    end
  end

  defp await_clean(names, clients, tries) do
    await(
      fn ->
        state = :sys.get_state(@manager)

        not Enum.any?(clients, &is_map_key(state.clients, &1)) and
          not Enum.any?(state.index, fn {_ref, place} -> name(state, place) in names end)
      end,
      tries
    )
  end
end
