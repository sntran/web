defmodule Web.TLA.AcquisitionConformanceTest do
  # Compares the acquisitions of a real `Web.CountingGovernor` with the
  # specification `tla/Acquisition.tla`.
  #
  # The test makes a random list of commands: a call of the owner, a release
  # of a token, the stop of the owner, and the stop and the new start of the
  # governor. The test does each command on the real processes and on the
  # specification, and it compares the two states: the tokens in use, the
  # queue, and the promise of each call.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortableGovernor
  alias Web.CountingGovernor
  alias Web.Governor
  alias Web.GovernorToken
  alias Web.Promise
  alias Web.Test.Poll
  alias Web.Test.SpecModel

  @calls 4
  @size 2
  @config [{"Calls = 3", "Calls = #{@calls}"}, {"Size = 1", "Size = #{@size}"}]

  # The steps that the processes do with no command.
  @steps [{"Take", []}] ++
           for(
             name <-
               ~w(TakeBack DropWaiter ReadToken ReadGovernorStop StopPromise ReadPromiseStop),
             i <- 1..@calls,
             do: {name, [i]}
           )

  defp command do
    frequency([
      {6, tuple({constant(:call), member_of([:acquire, :abortable])})},
      {4, tuple({constant(:release), integer(1..@calls)})},
      {1, constant(:release_other)},
      {1, constant(:stop_owner)},
      {1, constant(:stop_governor)},
      {1, constant(:restart)}
    ])
  end

  property "an acquisition does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 16), max_runs: 150) do
      run_commands(commands)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "an acquisition does the steps of known lists of commands as the specification permits" do
    call = {:call, :acquire}

    for commands <- [
          [call, call, call, call, {:release, 1}, {:release, 2}, {:release, 3}],
          [call, call, call, :stop_owner, :release_other],
          [call, call, call, :stop_governor, call],
          [call, :stop_governor, :restart, call, call, call, {:release, 1}, {:release, 2}]
        ] do
      run_commands(commands)
    end
  end

  defp run_commands(commands) do
    system = start_system()
    model = SpecModel.start("Acquisition", @config)

    Enum.reduce(commands, {model, system}, fn command, {model, system} ->
      {model, system} = run(command, model, system)
      assert_same_state(model, system)
      {model, system}
    end)
    |> then(fn {_model, system} -> stop_system(system) end)
  end

  # ---------------------------------------------------------------------------
  # The real system: a governor with a name, and two owners
  # ---------------------------------------------------------------------------

  defp start_system do
    name = :"#{__MODULE__}#{System.unique_integer([:positive])}"
    pid = start_governor(name)
    governor = CountingGovernor.get(name)
    other = spawn(fn -> owner(governor, []) end)
    %{status: :fulfilled} = ask(other, {:call, :acquire}) |> hd() |> settled()
    %{governor: governor, pid: pid, owner: spawn(fn -> owner(governor, []) end), other: other}
  end

  defp start_governor(name) do
    {:ok, pid} = CountingGovernor.start_link(capacity: @size, name: name)
    Process.unlink(pid)
    pid
  end

  defp stop_system(system) do
    for pid <- [system.owner, system.other, system.pid], do: stop(pid)
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
  end

  defp settled(promise) do
    {status, value} = Promise.wait(promise)
    %{status: status, value: value}
  end

  # The owner has a list of its promises, the first call first.
  defp owner(governor, promises) do
    receive do
      {from, {:call, form}} ->
        promise = acquire(form, governor)
        # A rejection has no report: this promise handles it.
        Promise.then(promise, & &1, & &1)
        promises = promises ++ [promise]
        send(from, {self(), promises})
        owner(governor, promises)

      {from, {:release, index}} ->
        {:fulfilled, token} = promises |> Enum.at(index - 1) |> Promise.peek()
        send(from, {self(), GovernorToken.release(token)})
        owner(governor, promises)
    end
  end

  defp acquire(:acquire, governor), do: Governor.acquire(governor)

  defp acquire(:abortable, governor),
    do: AbortableGovernor.acquire_abortable(governor).promise

  defp ask(pid, command) do
    send(pid, {self(), command})
    assert_receive {^pid, answer}, 2_000
    answer
  end

  # ---------------------------------------------------------------------------
  # One command, on the real system and on the specification
  # ---------------------------------------------------------------------------

  defp run({:call, _form} = command, model, system) do
    step("Call", [], model, system, fn ->
      Map.put(system, :promises, ask(system.owner, command))
    end)
  end

  defp run({:release, index} = command, model, system) do
    step("Release", [index], model, system, fn ->
      :ok = ask(system.owner, command)
      system
    end)
  end

  defp run(:release_other, model, system) do
    step("ReleaseOther", [], model, system, fn ->
      :ok = ask(system.other, {:release, 1})
      system
    end)
  end

  defp run(:stop_owner, model, system) do
    step("StopOwner", [], model, system, fn ->
      stop(system.owner)
      system
    end)
  end

  defp run(:stop_governor, model, system) do
    step("StopGovernor", [], model, system, fn ->
      stop(system.pid)
      system
    end)
  end

  defp run(:restart, model, system) do
    step("RestartGovernor", [], model, system, fn ->
      %{system | pid: start_governor(system.governor.pid)}
    end)
  end

  defp step(action, args, model, system, fun) do
    if SpecModel.enabled?(model, action, args) do
      {model |> SpecModel.step!(action, args) |> SpecModel.settle(@steps), fun.()}
    else
      {model, system}
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system) do
    expected = %{
      held: model |> SpecModel.get("held") |> Enum.count(),
      queue: model |> SpecModel.get("queue") |> length(),
      promises: model |> promises()
    }

    Poll.eventually(fn -> real_state(system) == expected end)

    # Each token went to the first call in the queue.
    grants = SpecModel.get(model, "grants")
    assert grants == Enum.sort(grants)
  end

  # The specification releases a token of a promise: the promise keeps its
  # outcome.
  defp promises(model) do
    states = SpecModel.get(model, "promise")

    for i <- 1..SpecModel.get(model, "called")//1 do
      case Enum.at(states, i - 1) do
        "released" -> "token"
        state -> state
      end
    end
  end

  defp real_state(system) do
    {held, queue} =
      if Process.alive?(system.pid) do
        state = :sys.get_state(system.pid)
        {state.in_use, map_size(state.waiting)}
      else
        {0, 0}
      end

    promises =
      for promise <- Map.get(system, :promises, []) do
        case Promise.peek(promise) do
          :pending -> "pending"
          :released -> "stopped"
          {:fulfilled, %GovernorToken{}} -> "token"
          {:rejected, %Web.TypeError{}} -> "rejected"
        end
      end

    %{held: held, queue: queue, promises: promises}
  end
end
