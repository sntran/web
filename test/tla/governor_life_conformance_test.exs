defmodule Web.TLA.GovernorLifeConformanceTest do
  # Compares the process of a real `Web.CountingGovernor` of `new/1` with
  # the specification `tla/GovernorLife.tla`.
  #
  # The first property makes a random list of commands: an acquisition, a
  # release, or an abort of a caller, and the stop of a caller. Each caller
  # is a process with a copy of the governor. The test does each command on
  # the real processes and on the specification, and it compares the two
  # states: the process of the governor, the callers with a token, and the
  # queue.
  #
  # The second property lets the callers use the governor at the same time.
  # The test cannot control the steps of the processes, thus it checks the
  # properties of the specification on the results: the limit, a token for
  # each acquisition, and no process at the end.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortableGovernor
  alias Web.CountingGovernor
  alias Web.GovernorToken
  alias Web.Promise
  alias Web.Test.LazyProcess
  alias Web.Test.Poll
  alias Web.Test.SpecModel

  @callers ["a", "b", "c", "d"]
  @commands 24
  @config [
    {~s(Callers = {"a", "b", "c"}), ~s(Callers = {"a", "b", "c", "d"})},
    {"Calls = 1", "Calls = #{@commands}"},
    {"MaxGen = 3", "MaxGen = #{@commands}"}
  ]
  # The steps that the processes do with no command.
  @steps for(name <- ~w(Look Start Call), caller <- @callers, do: {name, [caller]}) ++
           for(name <- ~w(Ready Stop), g <- 1..@commands, do: {name, [g]})

  defp command do
    tuple({
      frequency([
        {6, constant("Begin")},
        {5, constant("Release")},
        {2, constant("Abort")},
        {1, constant("CallerStop")}
      ]),
      member_of(@callers)
    })
  end

  property "the process of a governor does each step as the specification permits" do
    check all(
            size <- integer(0..2),
            commands <- list_of(command(), max_length: @commands),
            max_runs: 100
          ) do
      governor = CountingGovernor.new(size)
      callers = Map.new(@callers, &{&1, spawn(fn -> caller(governor, nil) end)})
      model = SpecModel.start("GovernorLife", [{"Size = 1", "Size = #{size}"} | @config])

      Enum.reduce(commands, {model, %{}}, fn {action, name}, {model, pids} ->
        if SpecModel.enabled?(model, action, [name]) do
          run(action, callers[name])
          model = model |> SpecModel.step!(action, [name]) |> SpecModel.settle(@steps)
          {model, assert_same_state(model, governor, callers, pids)}
        else
          {model, pids}
        end
      end)

      for {_name, pid} <- callers, do: stop(pid)
      assert LazyProcess.await_stop(governor) == :ok
    end
  end

  property "the callers that use a governor at the same time keep the limit" do
    check all(
            size <- integer(1..3),
            callers <- list_of(list_of(member_of([:release, :abort]), max_length: 12), length: 4),
            max_runs: 40
          ) do
      governor = CountingGovernor.new(size)
      in_use = :atomics.new(1, signed: true)

      callers
      |> Enum.map(
        &Task.async(fn ->
          Enum.map(&1, fn end_of -> use_governor(governor, in_use, end_of) end)
        end)
      )
      |> Task.await_many(10_000)
      |> List.flatten()
      |> Enum.each(&assert &1 == :aborted or &1 in 1..size)

      assert LazyProcess.await_stop(governor) == :ok
    end
  end

  # One acquisition: the number of the tokens in use, or `:aborted`.
  defp use_governor(governor, in_use, end_of) do
    acquisition = AbortableGovernor.acquire_abortable(governor)
    if end_of == :abort, do: acquisition.abort.()

    case Promise.wait(acquisition.promise) do
      {:fulfilled, token} ->
        count = :atomics.add_get(in_use, 1, 1)
        :atomics.sub(in_use, 1, 1)
        :ok = GovernorToken.release(token)
        count

      {:rejected, %Web.DOMException{name: "AbortError"}} when end_of == :abort ->
        :aborted
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  defp caller(governor, acquisition) do
    receive do
      {from, "Begin"} ->
        acquisition = AbortableGovernor.acquire_abortable(governor)
        send(from, {self(), :ok})
        caller(governor, acquisition)

      {from, "Release"} ->
        {:fulfilled, token} = Promise.wait(acquisition.promise)
        send(from, {self(), GovernorToken.release(token)})
        caller(governor, nil)

      {from, "Abort"} ->
        send(from, {self(), acquisition.abort.()})
        {:rejected, _reason} = Promise.wait(acquisition.promise)
        caller(governor, nil)
    end
  end

  defp run("CallerStop", pid), do: stop(pid)

  defp run(command, pid) do
    send(pid, {self(), command})
    assert_receive {^pid, :ok}, 2_000
  end

  defp stop(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  # `pids` has the real process for each process of the specification: a
  # process that stopped does not come back.
  defp assert_same_state(model, governor, callers, pids) do
    expected = expected(model)

    Poll.eventually(fn -> real_state(governor, callers) == expected end,
      message: fn ->
        "the real state is #{inspect(real_state(governor, callers))}, and the " <>
          "specification has #{inspect(expected)}"
      end
    )

    case {LazyProcess.whereis(governor), SpecModel.get(model, "key")} do
      {nil, _stopped} ->
        pids

      {pid, g} ->
        pids = Map.put_new(pids, g, pid)
        assert pids[g] == pid
        assert pids |> Map.values() |> Enum.uniq() |> length() == map_size(pids)
        pids
    end
  end

  defp expected(model) do
    g = SpecModel.get(model, "key")

    if g != 0 and Enum.at(SpecModel.get(model, "pstate"), g - 1) == "run" do
      %{
        held: model |> SpecModel.get("held") |> Enum.at(g - 1) |> Enum.sort(),
        queue: model |> SpecModel.get("queue") |> Enum.at(g - 1)
      }
    end
  end

  defp real_state(governor, callers) do
    names = Map.new(callers, fn {name, pid} -> {pid, name} end)

    with %{} = state <- LazyProcess.state(governor) do
      {:monitors, monitors} = Process.info(LazyProcess.whereis(governor) || self(), :monitors)
      held = for {:process, pid} <- monitors, name = names[pid], do: name
      waiting = for ref <- :queue.to_list(state.queue), waiter = state.waiting[ref], do: waiter

      %{
        held: Enum.sort(held),
        queue: Enum.map(waiting, &names[&1.holder])
      }
    end
  end
end
