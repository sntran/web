defmodule Web.TLA.AbortSignalConformanceTest do
  # Compares the signal of a real `Web.AbortController` with the
  # specification `tla/AbortSignal.tla`: its state, its process, and the
  # store of the aborts.
  #
  # The test makes a random list of commands. It does each command on a real
  # signal and on the specification, and it compares the two states. A
  # command does its steps to their end. Thus the test does not control the
  # steps of the start of a process and of the store: the last property lets
  # processes wait for the abort while a different process aborts.
  #
  # The test stops the store of the node, and controls its sweeps. Thus it
  # cannot run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.EventTarget
  alias Web.Internal.AbortStore
  alias Web.Internal.EventTarget.Listeners
  alias Web.Test.LazyProcess
  alias Web.Test.Poll
  alias Web.Test.SpecModel

  @clients [:c1, :c2]

  # The linger time 0: the end time of a reason passes at once.
  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, 0)
    stop_sweeps()

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :linger),
        else: Application.put_env(:web, :linger, previous)

      # A sweep now, and the sweeps start again.
      send(AbortStore, {:sweep, :sys.get_state(AbortStore).timer})
    end)
  end

  # The store does a sweep only for the message with its timer: a new timer
  # stops the sweeps.
  defp stop_sweeps, do: :sys.replace_state(AbortStore, &%{&1 | timer: make_ref()})

  defp command do
    client = member_of(@clients)

    frequency([
      {8, tuple({constant(:wait), client, member_of([:subscribe, :listen, :algorithm])})},
      {4, tuple({constant(:leave), client})},
      {1, tuple({constant(:client_stop), client})},
      {2, constant(:forge)},
      {2, constant(:abort)},
      {2, constant(:ask)},
      {2, constant(:run_end)},
      {1, constant(:aborter_stop)},
      {2, constant(:sweep)},
      {1, constant(:store_stop)},
      {1, constant(:store_start)}
    ])
  end

  property "the signal does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 16), max_runs: 300) do
      run_commands(commands)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the signal does the steps of known lists of commands as the specification permits" do
    listen = {:wait, :c1, :listen}

    for commands <- [
          # No process at the abort, and a wait after the abort.
          [:abort, :sweep, {:wait, :c1, :subscribe}],
          [listen, {:leave, :c1}, :abort, listen],
          # The process gets the abort of the store when the aborter stops.
          [{:wait, :c1, :subscribe}, {:wait, :c2, :listen}, :abort, :aborter_stop, :sweep],
          [listen, :abort, :ask, :sweep, {:wait, :c2, :subscribe}, :run_end, :sweep],
          [listen, :abort, :ask, :aborter_stop, listen],
          # An abort with no store has the default reason.
          [listen, :store_stop, :abort, :ask, :run_end, :store_start],
          [:store_stop, :abort, :store_start, listen],
          # The reason of the store goes away when the store stops.
          [listen, :abort, :store_stop, :ask, :run_end]
        ] do
      run_commands(commands)
    end
  end

  # The processes start to wait while a different process aborts: each one
  # that waits gets the abort, and each other one knows that the signal
  # aborted.
  property "each process that waits at the time of the abort gets it" do
    check all(
            kinds <- list_of(member_of([:subscribe, :listen, :algorithm]), length: 1..4),
            first <- integer(0..4),
            max_runs: 100
          ) do
      controller = AbortController.new()
      test = self()

      clients =
        for kind <- kinds do
          spawn_link(fn ->
            receive do: (:go -> :ok)
            outcome = wait(controller.signal, kind, test)
            send(test, {:waits, self()})
            if outcome != :aborted and kind == :subscribe, do: receive_abort(outcome, test)
            send(test, {:outcome, self(), kind, outcome == :aborted})
            receive do: (:stop -> :ok)
          end)
        end

      {early, late} = Enum.split(clients, first)
      Enum.each(early, &send(&1, :go))
      for pid <- Enum.take(early, 1), do: assert_receive({:waits, ^pid})
      Enum.each(late, &send(&1, :go))
      assert AbortController.abort(controller, :why) == :ok

      for {pid, kind} <- Enum.zip(clients, kinds) do
        assert_receive {:outcome, ^pid, ^kind, refused?}, 2_000
        # `add_event_listener/4` does not tell that the signal aborted.
        if refused?, do: assert(AbortSignal.aborted?(controller.signal))
        if not refused? and kind != :listen, do: assert_receive({:told, ^pid})
      end

      assert LazyProcess.await_stop(controller.signal) == :ok
      Enum.each(clients, &send(&1, :stop))
      flush()
    end
  end

  defp receive_abort(subscription, test) do
    {:error, :aborted, :why} = AbortSignal.receive_abort(subscription, 2_000, true)
    send(test, {:told, self()})
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The real system: the clients, and the process that aborts the signal
  # ---------------------------------------------------------------------------

  defp run_commands(commands) do
    system = start_system()

    try do
      Enum.reduce(commands, SpecModel.start("AbortSignal"), fn command, model ->
        model = command |> run(model, system) |> settle()
        assert_same_state(model, system)
        model
      end)
    after
      for pid <- [system.aborter | Map.values(system.clients)], do: Process.exit(pid, :kill)
      if Process.whereis(AbortStore) == nil, do: start_store()
    end
  end

  defp start_store do
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, AbortStore)
    stop_sweeps()
  end

  defp start_system do
    controller = AbortController.new()
    test = self()
    clients = Map.new(@clients, &{&1, spawn(fn -> client(controller.signal, nil, test) end)})
    aborter = spawn(fn -> aborter(controller, nil) end)
    %{controller: controller, signal: controller.signal, clients: clients, aborter: aborter}
  end

  # A client waits for the abort, or not.
  defp client(signal, waits, test) do
    receive do
      {{:wait, kind}, from} ->
        case wait(signal, kind, test) do
          :aborted ->
            send(from, {:reply, self(), :aborted})
            client(signal, nil, test)

          wait ->
            send(from, {:reply, self(), :ok})
            client(signal, {kind, wait}, test)
        end

      {:leave, from} ->
        case waits do
          {:subscribe, subscription} -> AbortSignal.unsubscribe(subscription)
          {:listen, listener} -> EventTarget.remove_event_listener(signal, "abort", listener)
          {:algorithm, handle} -> AbortSignal.__remove_algorithm__(handle)
        end

        send(from, {:reply, self(), :ok})
        client(signal, nil, test)

      # How the client waits, and if it has the message of the abort.
      {:state, from} ->
        ref = signal.ref
        {:messages, messages} = Process.info(self(), :messages)
        told? = Enum.any?(messages, &match?({:abort, ^ref, _reason}, &1))
        send(from, {:reply, self(), {waits && elem(waits, 0), told?}})
        client(signal, waits, test)
    end
  end

  defp wait(signal, :subscribe, _test) do
    case AbortSignal.subscribe(signal) do
      {:ok, subscription} -> subscription
      {:error, :aborted} -> :aborted
    end
  end

  defp wait(signal, :listen, _test) do
    # A function of this client: the same function is the same listener.
    client = self()
    listener = fn -> client end
    EventTarget.add_event_listener(signal, "abort", listener)
    listener
  end

  defp wait(signal, :algorithm, test) do
    algorithm = {Kernel, :send, [test, {:told, self()}]}

    case AbortSignal.__add_algorithm__(signal, algorithm, self(), make_ref()) do
      {:ok, handle} -> handle
      :aborted -> :aborted
    end
  end

  # The process that aborts does the steps of `Web.AbortController.abort/2`
  # one at a time. See `Web.Internal.SignalProcess.run_abort/1`.
  defp aborter(controller, state) do
    receive do
      {:abort, from} ->
        {:ok, pid} =
          AbortStore.abort(controller.signal.ref, controller.key, :my_reason, self())

        send(from, {:reply, self(), pid})
        aborter(controller, pid)

      {:ask, from} ->
        {:ok, [{_signal, ^state, _algorithms, done}]} =
          GenServer.call(state, {:abort_steps, self()})

        send(from, {:reply, self(), :ok})
        aborter(controller, {state, done})

      {:run_end, from} ->
        {pid, done} = state
        GenServer.cast(pid, {:abort_done, done})
        send(from, {:reply, self(), :ok})
        aborter(controller, nil)
    end
  end

  defp request(pid, request) do
    send(pid, {request, self()})

    receive do
      {:reply, ^pid, reply} -> reply
    after
      2_000 -> flunk("no reply to #{inspect(request)}")
    end
  end

  # ---------------------------------------------------------------------------
  # One command, on the real signal and on the specification
  # ---------------------------------------------------------------------------

  defp run({:wait, client, kind}, model, system) do
    if SpecModel.enabled?(model, "Begin", [client]) do
      reply = request(system.clients[client], {:wait, kind})

      model =
        model
        |> SpecModel.step!("Begin", [client])
        |> SpecModel.settle([
          {"Start", [client]},
          {"Join", [client]},
          {"Ready", []},
          {"Add", [client]}
        ])

      assert_reply(kind, reply, SpecModel.get(model, "pc")[to_string(client)])
      model
    else
      model
    end
  end

  defp run({:leave, client}, model, system) do
    if SpecModel.enabled?(model, "Leave", [client]) do
      assert request(system.clients[client], :leave) == :ok
      SpecModel.step!(model, "Leave", [client])
    else
      model
    end
  end

  defp run({:client_stop, client}, model, system) do
    if SpecModel.enabled?(model, "ClientStop", [client]) do
      pid = system.clients[client]
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
      SpecModel.step!(model, "ClientStop", [client])
    else
      model
    end
  end

  # A message of a process that is not the store.
  defp run(:forge, model, system) do
    if SpecModel.enabled?(model, "Forge") do
      send(LazyProcess.whereis(system.signal), {:signal_aborted, self()})
      SpecModel.step!(model, "Forge")
    else
      model
    end
  end

  defp run(:abort, model, system) do
    if SpecModel.enabled?(model, "Call") do
      expected = LazyProcess.whereis(system.signal)
      assert request(system.aborter, :abort) == expected

      model
      |> SpecModel.step!("Call")
      |> SpecModel.settle([
        {"Claim", []},
        {"Write", []},
        {"Tell", []},
        {"Alone", []},
        {"AloneLook", []}
      ])
    else
      model
    end
  end

  defp run(:ask, model, system) do
    if SpecModel.enabled?(model, "Ask") do
      assert request(system.aborter, :ask) == :ok
      SpecModel.step!(model, "Ask")
    else
      model
    end
  end

  defp run(:run_end, model, system) do
    if SpecModel.enabled?(model, "RunEnd") do
      assert request(system.aborter, :run_end) == :ok
      SpecModel.step!(model, "RunEnd")
    else
      model
    end
  end

  defp run(:aborter_stop, model, system) do
    if SpecModel.enabled?(model, "AborterStop") do
      monitor = Process.monitor(system.aborter)
      Process.exit(system.aborter, :kill)
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
      SpecModel.step!(model, "AborterStop")
    else
      model
    end
  end

  # The sweep comes after the end time of the reason. It does not remove a
  # reason when the specification does not permit it.
  defp run(:sweep, model, system) do
    if SpecModel.get(model, "store") == "idle" do
      with [{_flag, _reason, end_time, _order}] <- :ets.lookup(AbortStore, system.signal.ref),
           do: pass_time(end_time)

      send(AbortStore, {:sweep, :sys.get_state(AbortStore).timer})
      stop_sweeps()
      if SpecModel.enabled?(model, "Sweep"), do: SpecModel.step!(model, "Sweep"), else: model
    else
      model
    end
  end

  defp run(:store_stop, model, _system) do
    if SpecModel.enabled?(model, "StoreStop") do
      :ok = Supervisor.terminate_child(Web.Supervisor, AbortStore)
      SpecModel.step!(model, "StoreStop")
    else
      model
    end
  end

  defp run(:store_start, model, _system) do
    if SpecModel.enabled?(model, "StoreStart") do
      start_store()
      SpecModel.step!(model, "StoreStart")
    else
      model
    end
  end

  defp pass_time(end_time) do
    if System.monotonic_time(:millisecond) > end_time, do: :ok, else: pass_time(end_time)
  end

  # The steps of the process of the signal, which it does with no command.
  defp settle(model), do: SpecModel.settle(model, [{"Mark", []}, {"Unused", []}, {"End", []}])

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)
    signal = system.signal
    aborted? = state["flag"] == "aborted"

    assert AbortSignal.aborted?(signal) == aborted?

    assert AbortSignal.reason(signal) ==
             (cond do
                not aborted? -> nil
                state["row"] -> :my_reason
                true -> AbortSignal.default_reason()
              end)

    if state["proc"] == "none" do
      assert LazyProcess.await_stop(signal) == :ok
    else
      users = expected_users(state, system)

      # The process gets each stop of a client a short time later.
      Poll.eventually(fn -> users(system) == users end,
        message: fn ->
          "the signal has the users #{inspect(users(system))}, and the specification has " <>
            inspect(state)
        end
      )

      real = LazyProcess.state(signal)
      assert real.keepers == %{}
      assert real.aborted != nil == (state["proc"] == "marked")
      assert real.steps != nil == state["held"]
    end

    for client <- state["live"] do
      with {:subscribe, told?} <- client_state(system, client),
           do: assert(told? == client in state["told"])
    end
  end

  defp client_state(system, client),
    do: request(system.clients[String.to_existing_atom(client)], :state)

  # The process of a signal that aborted keeps its algorithms in the steps
  # for the aborter: a client with an algorithm is then not a user of the
  # process any more. The process also takes a new listener until it stops:
  # the DOM Standard permits a listener on a signal that aborted.
  defp expected_users(%{"proc" => "marked"} = state, system) do
    for client <- state["live"],
        {kind, _told?} = client_state(system, client),
        kind == :listen or (kind == :subscribe and client in state["users"]),
        into: MapSet.new(),
        do: client
  end

  defp expected_users(state, _system), do: state["users"]

  # The clients that wait on the process of the signal.
  defp users(system) do
    case LazyProcess.state(system.signal) do
      nil ->
        MapSet.new()

      real ->
        pids =
          Map.keys(real.subscribers) ++
            Map.keys(real.algorithm_owners) ++ MapSet.to_list(Listeners.owners(real.listeners))

        for {name, pid} <- system.clients, pid in pids, into: MapSet.new(), do: to_string(name)
    end
  end

  # `add_event_listener/4` does not tell that the signal aborted.
  defp assert_reply(:listen, _reply, outcome), do: assert(outcome in ["wait", "done"])
  defp assert_reply(_kind, reply, "wait"), do: assert(reply == :ok)
  defp assert_reply(_kind, reply, "done"), do: assert(reply == :aborted)
end
