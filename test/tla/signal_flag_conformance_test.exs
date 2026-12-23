defmodule Web.TLA.SignalFlagConformanceTest do
  # Compares the signal of a request that the plug `Web` serves with the
  # specification `tla/SignalFlag.tla`.
  #
  # The first property makes a random list of commands: a subscription of a
  # user (a process that has the request), a read of the signal, the stop of
  # the process of the conn (the abort), a complete response (the end), and
  # the end of the promise of `wait_until/2`, which lets the watcher stop.
  # The test does each command on a real exchange and on the specification,
  # and it compares the two states.
  #
  # The second property lets the users subscribe at the same time as the end
  # of the exchange. The test cannot control the steps of the processes,
  # thus it checks the properties of the specification on the results.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortSignal
  alias Web.ExtendableEvent
  alias Web.Test.PlugAdapter
  alias Web.Test.Poll
  alias Web.Test.Processes
  alias Web.Test.SpecModel

  @users ["u1", "u2", "u3"]
  @config [{~s(Users = {"u1", "u2"}), ~s(Users = {"u1", "u2", "u3"})}]

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, 50)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :linger),
        else: Application.put_env(:web, :linger, previous)
    end)
  end

  defp command do
    frequency([
      {6, tuple({constant(:subscribe), member_of(@users)})},
      {3, tuple({constant(:read), member_of(@users)})},
      {2, constant(:abort)},
      {1, constant(:end)},
      {2, constant(:stop)}
    ])
  end

  property "the signal does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 10), max_runs: 100) do
      run_commands(commands)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the signal does the steps of known lists of commands as the specification permits" do
    for commands <- [
          [{:subscribe, "u1"}, {:subscribe, "u2"}, :abort, {:subscribe, "u3"}, :stop],
          [:abort, {:subscribe, "u1"}, :stop, {:subscribe, "u2"}, {:read, "u3"}],
          [:end, {:subscribe, "u1"}, :stop, {:subscribe, "u2"}, {:read, "u3"}],
          [{:subscribe, "u1"}, :end, {:subscribe, "u2"}, :stop, {:subscribe, "u3"}]
        ] do
      run_commands(commands)
    end
  end

  property "each user that subscribes at the time of the end gets the right result" do
    check all(
            abort? <- boolean(),
            stop? <- boolean(),
            first <- integer(0..3),
            max_runs: 100
          ) do
      system = start_system()
      {before, later} = Enum.split(@users, first)
      Enum.each(before, &send(system.users[&1], :subscribe))
      if abort?, do: Process.exit(system.conn, :kill), else: send(system.handler, :respond)
      if stop?, do: send(system.handler, :respond)
      if stop?, do: system.settle.()
      Enum.each(later, &send(system.users[&1], :subscribe))

      for name <- @users do
        assert_receive {:result, ^name, result, _aborted?}, 2_000

        if abort? do
          # A user with a subscription gets the abort.
          if result == :open, do: assert_receive({:told, ^name, true}, 2_000)
          Poll.eventually(fn -> read(system, name) end)
          assert result in [:open, :aborted]
        else
          assert result in [:open, :never]
          refute read(system, name)
        end
      end

      refute_received {:told, _name, _aborted?}
      stop_system(system)
    end
  end

  defp run_commands(commands) do
    system = start_system()
    model = SpecModel.start("SignalFlag", @config)

    try do
      Enum.reduce(commands, model, fn command, model ->
        model = run(command, model, system)
        assert_same_state(model, system)
        model
      end)
    after
      stop_system(system)
    end
  end

  # ---------------------------------------------------------------------------
  # The real system: the exchange, and the users
  # ---------------------------------------------------------------------------

  defp start_system do
    test = self()
    tracked = Processes.track()

    fun = fn request, event ->
      {promise, resolve, _reject} = Web.Promise.with_resolvers()
      ExtendableEvent.wait_until(event, promise)
      send(test, {:request, self(), request.signal, fn -> resolve.(:done) end})

      receive do
        :respond -> Web.Response.new("")
      end
    end

    conn =
      spawn(fn -> :get |> Plug.Test.conn("/", nil) |> PlugAdapter.conn([]) |> Web.call(fun) end)

    assert_receive {:request, handler, signal, settle}, 2_000
    [%{pid: watcher}] = elem(signal.lazy, 1)
    assert signal_processes(tracked) == []

    %{
      tracked: tracked,
      conn: conn,
      handler: handler,
      watcher: watcher,
      settle: settle,
      users: Map.new(@users, &{&1, spawn(fn -> user(&1, signal, test) end)})
    }
  end

  # Each process of the exchange stops, and the signal too.
  defp stop_system(system) do
    for {_name, pid} <- system.users, do: Process.exit(pid, :kill)
    send(system.handler, :respond)
    system.settle.()
    Processes.assert_stopped(system.tracked)
  end

  defp user(name, signal, test) do
    receive do
      :subscribe ->
        case AbortSignal.subscribe(signal) do
          {:ok, %{type: :abort_signal} = subscription} ->
            send(test, {:result, name, :open, AbortSignal.aborted?(signal)})
            wait_abort(subscription, name, signal, test)

          {:ok, %{type: :token}} ->
            send(test, {:result, name, :never, AbortSignal.aborted?(signal)})
            user(name, signal, test)

          {:error, :aborted} ->
            send(test, {:result, name, :aborted, AbortSignal.aborted?(signal)})
            user(name, signal, test)
        end

      {:read, from} ->
        send(from, {:read, name, AbortSignal.aborted?(signal)})
        user(name, signal, test)
    end
  end

  # The user has a subscription: it answers the reads, until the abort.
  defp wait_abort(%{ref: ref} = subscription, name, signal, test) do
    receive do
      {:abort, ^ref, _reason} ->
        send(test, {:told, name, AbortSignal.aborted?(signal)})
        AbortSignal.unsubscribe(subscription)
        user(name, signal, test)

      {:read, from} ->
        send(from, {:read, name, AbortSignal.aborted?(signal)})
        wait_abort(subscription, name, signal, test)
    end
  end

  defp read(system, name) do
    send(system.users[name], {:read, self()})
    assert_receive {:read, ^name, aborted?}, 2_000
    aborted?
  end

  defp signal_processes(tracked) do
    Enum.filter(Processes.list(tracked), fn pid ->
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} -> dictionary[:"$initial_call"] == {AbortSignal, :init, 1}
        nil -> false
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # One command, on the real system and on the specification
  # ---------------------------------------------------------------------------

  defp run({:subscribe, name}, model, system) do
    if SpecModel.enabled?(model, "Ask", [name]) do
      model =
        model
        |> SpecModel.step!("Ask", [name])
        |> SpecModel.settle(Enum.map(~w(Answer TakeAnswer Subscribe ReadFlag), &{&1, [name]}))

      send(system.users[name], :subscribe)
      assert_receive {:result, ^name, result, aborted?}, 2_000
      assert Atom.to_string(result) == SpecModel.get(model, "pc")[name]
      assert aborted? == SpecModel.get(model, "flag")
      model
    else
      model
    end
  end

  defp run({:read, name}, model, system) do
    assert read(system, name) == SpecModel.get(model, "flag")
    model
  end

  # The process of the conn stops: the abort, and the end of the exchange.
  defp run(:abort, model, system) do
    if SpecModel.enabled?(model, "Abort") do
      users = for {name, "open"} <- SpecModel.get(model, "pc"), do: name

      model =
        model
        |> SpecModel.step!("Abort")
        |> SpecModel.step!("End")
        |> SpecModel.settle([{"AbortSignal", []} | Enum.map(@users, &{"Told", [&1]})])

      Process.exit(system.conn, :kill)
      # The user reads the signal as aborted when it gets the abort.
      for name <- users, do: assert_receive({:told, ^name, true}, 2_000)
      Poll.eventually(fn -> read(system, "u1") end)
      model
    else
      model
    end
  end

  defp run(:end, model, system) do
    if SpecModel.enabled?(model, "End") do
      ref = Process.monitor(system.conn)
      send(system.handler, :respond)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000
      # The watcher answers after the message of the end of the exchange,
      # which the process of the conn sent before its stop.
      SpecModel.step!(model, "End")
    else
      model
    end
  end

  defp run(:stop, model, system) do
    if SpecModel.enabled?(model, "Stop") do
      ref = Process.monitor(system.watcher)
      send(system.handler, :respond)
      system.settle.()
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000
      SpecModel.step!(model, "Stop")
    else
      model
    end
  end

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)
    assert Process.alive?(system.watcher) == (state["w"] != "stopped")
    refute_received {:told, _name, _aborted?}

    case state["signal"] do
      "none" -> assert signal_processes(system.tracked) == []
      # The signal with a subscription stays. With none, it can stop.
      "open" -> if "open" in Map.values(state["pc"]), do: assert_one_signal(system)
      "aborted" -> Poll.eventually(fn -> signal_processes(system.tracked) == [] end)
    end
  end

  defp assert_one_signal(system), do: assert([_pid] = signal_processes(system.tracked))
end
