defmodule Web.TLA.WebLocksConformanceTest do
  # Compares the real lock manager (`Web.Internal.LockManager`) with the
  # specification `tla/WebLocks.tla`.
  #
  # The test makes a random list of commands: requests, aborts of a signal,
  # stops of a client, ends of a callback, and stops of a callback process.
  # It does each command on the real lock manager and on the specification.
  # After each command it lets the specification do its steps with no
  # command, and waits until the real lock manager has the same held locks
  # and the same queue, the same count of the shared locks, and the same
  # requests for each client. Then it compares the callbacks that run, the
  # callback processes that stopped, and the outcomes of the promises. Thus
  # the real system keeps the invariants of the specification: one holder
  # of an exclusive lock, no shared lock with an exclusive lock, the grant
  # order, the count of the shared locks, and the requests of each client.
  #
  # Each run uses a new name, thus other tests that request locks do not
  # change the result.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Test.Signals
  alias Web.Test.SpecModel

  # The steps of the specification that come with no command.
  @internal [{"MGrant", []}] ++
              for(c <- ["c1", "c2"], a <- ["MRequest", "MClientDown"], do: {a, [c]}) ++
              for(
                r <- ["r1", "r2", "r3"],
                a <- ["MSignal", "MCallback", "XKilled", "XNil"],
                do: {a, [r]}
              )

  # The configuration of `tla/WebLocks.cfg`: "r1" (with a signal) and "r2"
  # (shared) of the client "c1", and "r3" of the client "c2".
  @plain %{
    replace: nil,
    requests: ["r1", "r2", "r3"],
    clients: %{"r1" => "c1", "r2" => "c1", "r3" => "c2"},
    options: %{"r1" => [], "r2" => [mode: "shared"], "r3" => []}
  }

  # Two shared requests of two clients: the count of the shared locks goes
  # up to 2, and the stop of "c2" ends two requests.
  @two_shared %{
    replace: [
      {~s(Shared = {"r2"}), ~s(Shared = {"r1", "r2"})},
      {~s(SecondClient = {"r3"}), ~s(SecondClient = {"r2", "r3"})}
    ],
    requests: ["r1", "r2", "r3"],
    clients: %{"r1" => "c1", "r2" => "c2", "r3" => "c2"},
    options: %{"r1" => [mode: "shared"], "r2" => [mode: "shared"], "r3" => []}
  }

  @steal %{
    replace: [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {"Steal = {}", ~s(Steal = {"r3"})}
    ],
    requests: ["r1", "r3"],
    clients: %{"r1" => "c1", "r3" => "c2"},
    options: %{"r1" => [], "r3" => [steal: true]}
  }

  @if_available %{
    replace: [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r2", "r3"})},
      {"IfAvailable = {}", ~s(IfAvailable = {"r2"})}
    ],
    requests: ["r2", "r3"],
    clients: %{"r2" => "c1", "r3" => "c2"},
    options: %{"r2" => [mode: "shared", if_available: true], "r3" => []}
  }

  defp command(config) do
    one_of([
      tuple({constant(:request), member_of(config.requests)}),
      tuple({constant(:finish), member_of(config.requests)}),
      constant({:abort, "r1"}),
      constant({:stop, "c2"}),
      constant({:crash, "r3"})
    ])
  end

  property "the lock manager does each step as the specification permits" do
    check_config(@plain)
  end

  property "two shared locks and a stop of a client with two requests do each step as permitted" do
    check_config(@two_shared)
  end

  property "a steal does each step as the specification permits" do
    check_config(@steal)
  end

  property "a request with if_available does each step as the specification permits" do
    check_config(@if_available)
  end

  defp check_config(config) do
    check all(commands <- list_of(command(config), max_length: 14), max_runs: 100) do
      system = start_system(config)

      try do
        Enum.reduce(commands, {SpecModel.start("WebLocks", config.replace), system}, fn
          command, {model, system} ->
            {model, system} = run(command, model, system)
            model = SpecModel.settle(model, @internal)
            system = settle(model, system)
            {model, system}
        end)
      after
        stop_system(system)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  defp start_system(config) do
    run = make_ref()
    clients = Map.new(["c1", "c2"], &{&1, spawn(fn -> receive(do: (:stop -> :ok)) end)})
    controller = Web.AbortController.new()

    # A callback process, and a client, is a request when the mode and the
    # client tell it.
    ids =
      Map.new(config.requests, fn r ->
        mode = Keyword.get(config.options[r], :mode, "exclusive")
        {{client_id(clients[config.clients[r]]), mode}, r}
      end)

    %{
      run: run,
      name: "conformance-#{System.unique_integer([:positive])}",
      config: config,
      clients: clients,
      controller: controller,
      ids: ids,
      promises: %{},
      pids: %{}
    }
  end

  # The stop of the clients ends each request of the run: the lock manager
  # then keeps no request and no monitor of the run.
  defp stop_system(system) do
    Enum.each(system.clients, fn {_c, pid} -> Process.exit(pid, :kill) end)
    Enum.each(system.pids, fn {_r, {pid, _monitor}} -> Process.exit(pid, :kill) end)
    clients = Map.values(system.clients)
    assert await_clean(system.name, clients, 100_000)
  end

  defp await_clean(name, clients, tries) do
    state = :sys.get_state(Web.Internal.LockManager)

    clean =
      not Enum.any?(clients, &is_map_key(state.clients, &1)) and
        not Enum.any?(state.index, fn
          {_ref, {:held, lock_name}} -> lock_name == name
          {_ref, place} -> elem(place, 1).name == name
        end)

    if clean or tries == 0, do: clean, else: await_clean(name, clients, tries - 1)
  end

  defp client(system, r), do: system.config.clients[r]

  defp client_id(pid), do: pid |> :erlang.pid_to_list() |> List.to_string()

  defp run({:request, r}, model, system) do
    if SpecModel.enabled?(model, "Request", [r]) do
      options = system.config.options[r]
      options = if r == "r1", do: [signal: system.controller.signal] ++ options, else: options
      test = self()
      run = system.run

      callback = fn
        nil ->
          :no_lock

        _lock ->
          send(test, {run, :started, r, self()})

          receive do
            {^run, :finish} -> :done
          end
      end

      # The request of a client: the test sends it, thus the request comes
      # to the lock manager before the next call of the test.
      promise =
        Web.Promise.with_owner(system.clients[client(system, r)], fn ->
          Web.LockManager.request(system.name, options, callback)
        end)

      {SpecModel.step!(model, "Request", [r]), put_in(system.promises[r], promise)}
    else
      {model, system}
    end
  end

  defp run({:abort, r}, model, system) do
    if SpecModel.enabled?(model, "Abort", [r]) do
      Web.AbortController.abort(system.controller, :abort_r1)
      {SpecModel.step!(model, "Abort", [r]), system}
    else
      {model, system}
    end
  end

  defp run({:stop, c}, model, system) do
    if SpecModel.enabled?(model, "ClientStop", [c]) do
      Process.exit(system.clients[c], :kill)
      {SpecModel.step!(model, "ClientStop", [c]), system}
    else
      {model, system}
    end
  end

  defp run({:finish, r}, model, system) do
    if SpecModel.enabled?(model, "XEnd", [r]) do
      {pid, _monitor} = system.pids[r]
      send(pid, {system.run, :finish})
      {SpecModel.step!(model, "XEnd", [r]), system}
    else
      {model, system}
    end
  end

  defp run({:crash, r}, model, system) do
    if SpecModel.enabled?(model, "Crash", [r]) do
      {pid, _monitor} = system.pids[r]
      Process.exit(pid, :kill)
      {SpecModel.step!(model, "Crash", [r]), system}
    else
      {model, system}
    end
  end

  # Waits until the real system is in the state of the specification, and
  # compares the two.
  defp settle(model, system) do
    phase = SpecModel.get(model, "phase")
    system = Enum.reduce(system.config.requests, system, &wait_start(&2, &1, phase[&1]))

    # No other callback started.
    receive do
      {run, :started, r, _pid} when run == system.run ->
        flunk("the callback of #{r} started, and the specification gives #{phase[r]}")
    after
      0 -> :ok
    end

    known = SpecModel.get(model, "known")

    expected = %{
      held: model |> SpecModel.get("held") |> MapSet.new(),
      pending: SpecModel.get(model, "queue"),
      shared: SpecModel.get(model, "shared"),
      known: Map.new(["c1", "c2"], &{&1, MapSet.new(known[&1])})
    }

    assert await_state(expected, system, 100_000) == expected

    alive = SpecModel.get(model, "alive")
    outcome = SpecModel.get(model, "outcome")

    for r <- system.config.requests,
        alive[client(system, r)],
        do: assert_outcome(system, r, outcome[r])

    Enum.reduce(system.config.requests, system, &assert_stopped(&2, &1, phase[&1]))
  end

  # A callback that runs in the specification runs in the real system.
  defp wait_start(system, r, "run") when not is_map_key(system.pids, r) do
    run = system.run

    receive do
      {^run, :started, ^r, pid} -> put_in(system.pids[r], {pid, Signals.monitor(pid)})
    end
  end

  defp wait_start(system, _r, _phase), do: system

  # A callback process that ended in the specification stops.
  defp assert_stopped(system, r, phase) when phase in ["end", "dead"] do
    case Map.pop(system.pids, r) do
      {{pid, monitor}, pids} ->
        assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
        %{system | pids: pids}

      {nil, _pids} ->
        system
    end
  end

  defp assert_stopped(system, _r, _phase), do: system

  defp assert_outcome(system, r, "none") do
    if promise = system.promises[r], do: assert(Web.Promise.peek(promise) == :pending)
  end

  defp assert_outcome(system, r, expected) do
    assert kind(Web.Promise.wait(system.promises[r])) == expected
  end

  defp kind({:fulfilled, _value}), do: "fulfilled"
  defp kind({:rejected, :abort_r1}), do: "aborted"
  defp kind({:rejected, _reason}), do: "rejected"

  # The held locks and the queue of the name, as the specification names
  # them, the count of the shared locks of the name, and the requests that
  # the lock manager keeps for each client. The lock manager takes the
  # messages of each process in their sequence, thus a query comes after the
  # commands of the test. The stop of a process comes from that process: the
  # query asks again until the lock manager has it.
  defp await_state(expected, system, tries) do
    state = lock_state(system)
    if state == expected or tries == 0, do: state, else: await_state(expected, system, tries - 1)
  end

  defp lock_state(system) do
    %{held: held, pending: pending} = Web.await(Web.LockManager.query())
    id = &Map.fetch!(system.ids, {&1.client_id, &1.mode})
    state = :sys.get_state(Web.Internal.LockManager)

    %{
      held: held |> Enum.filter(&(&1.name == system.name)) |> MapSet.new(id),
      pending: pending |> Enum.filter(&(&1.name == system.name)) |> Enum.map(id),
      shared: state.held |> Map.get(system.name, %{shared: 0}) |> Map.fetch!(:shared),
      known: Map.new(system.clients, fn {c, pid} -> {c, known(state, pid, system.ids)} end)
    }
  end

  # The requests that the lock manager keeps for the client `pid`, as the
  # specification names them.
  defp known(state, pid, ids) do
    case Map.fetch(state.clients, pid) do
      {:ok, {_monitor, refs}} ->
        MapSet.new(refs, fn ref ->
          request = request(state, Map.fetch!(state.index, ref), ref)
          Map.fetch!(ids, {client_id(request.client), request.mode})
        end)

      :error ->
        MapSet.new()
    end
  end

  defp request(state, {:held, name}, ref), do: state.held[name].locks[ref]
  defp request(_state, place, _ref), do: elem(place, 1)
end
