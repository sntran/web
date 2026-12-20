defmodule Web.TLA.AbortSignalReadConformanceTest do
  # Compares the reads of the state of a real `Web.AbortSignal` with the
  # action `Read` of `tla/AbortSignal.tla`: `aborted?/1`, `reason/1`, and
  # `throw_if_aborted/1` make no call to the process of the signal.
  #
  # The test makes a random list of operations: the abort, with a listener
  # that waits; a sweep of the store of the reasons; the end of the steps of
  # the abort; and a read. It does each operation on a real signal and on
  # the specification, and it compares the two states. The process of the
  # signal does not answer during a read.
  #
  # The test sets the linger time to 0 ms: a row of the store has its end
  # time at once. Thus the test cannot run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.AbortSignal.Reasons
  alias Web.DOMException
  alias Web.EventTarget
  alias Web.Test.SpecModel

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, 0)

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:web, :linger)
      else
        Application.put_env(:web, :linger, previous)
      end
    end)
  end

  property "a read gives the state of the specification, with no call to the signal" do
    check all(
            commands <- list_of(member_of([:abort, :sweep, :end_steps, :read]), max_length: 12),
            max_runs: 100
          ) do
      run_commands(commands ++ [:read])
    end
  end

  test "a read gives the state of the specification in each phase of the abort" do
    run_commands([:read, :abort, :read, :sweep, :read, :end_steps, :read, :sweep, :read])
  end

  defp run_commands(commands) do
    {_model, system} =
      Enum.reduce(commands, {SpecModel.start("AbortSignal"), start_system()}, fn command,
                                                                                 {model, system} ->
        {model, system} = run(command, model, system)
        model = follow_sweep(model, system)
        assert_same_state(model, system)
        {model, system}
      end)

    # The steps of the abort end. When a check fails, the process that
    # aborted stops with the test process: it has a link to it.
    if system.aborter, do: send(system.aborter, :go)
  end

  # The test process owns the signal. Its listener waits until the test
  # ends the steps of the abort.
  defp start_system do
    controller = AbortController.new()
    test = self()

    EventTarget.add_event_listener(controller.signal, "abort", fn _event ->
      send(test, {:in_steps, self()})

      receive do
        :go -> :ok
      end
    end)

    %{controller: controller, signal: controller.signal, aborter: nil}
  end

  # ---------------------------------------------------------------------------
  # One operation, on the real signal and on the specification
  # ---------------------------------------------------------------------------

  defp run(:abort, model, system) do
    if SpecModel.enabled?(model, "Abort") do
      controller = system.controller
      aborter = spawn_link(fn -> AbortController.abort(controller, :my_reason) end)
      assert_receive {:in_steps, ^aborter}
      {SpecModel.step!(model, "Abort"), %{system | aborter: aborter}}
    else
      {model, system}
    end
  end

  # The end time of the row passes, and the store does a sweep. The store
  # removes the row only when the specification permits the step.
  defp run(:sweep, model, system) do
    case :ets.lookup(Reasons, {system.signal.ref, system.signal.pid}) do
      [{_key, _reason, end_time, _order}] -> pass_time(end_time)
      [] -> :ok
    end

    store = Process.whereis(Reasons)
    send(store, {:sweep, :sys.get_state(store)})
    _state = :sys.get_state(store)
    {model, system}
  end

  defp run(:end_steps, model, system) do
    if SpecModel.get(model, "steps") == "run" do
      monitor = Process.monitor(system.signal.pid)
      send(system.aborter, :go)
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 2_000
      {model |> SpecModel.step!("StepsEnd") |> SpecModel.step!("SignalStop"), system}
    else
      {model, system}
    end
  end

  defp run(:read, model, system) do
    signal = system.signal
    expected = expected_read(model)
    read = fn -> {AbortSignal.aborted?(signal), AbortSignal.reason(signal), thrown(signal)} end

    # Only the abort stops the process of the signal: its owner is alive.
    real =
      if SpecModel.get(model, "running"),
        do: while_suspended(signal.pid, read),
        else: read.()

    model = SpecModel.step!(model, "Read")
    assert SpecModel.get(model, "seen") == "right"
    assert_read(real, expected)
    {model, system}
  end

  # The action `Read`: the signal aborted when the store has its reason, or
  # when its process stopped.
  defp expected_read(model) do
    cond do
      SpecModel.get(model, "stored") -> {:aborted, :my_reason}
      not SpecModel.get(model, "running") -> {:aborted, :default}
      true -> :open
    end
  end

  defp assert_read(real, :open), do: assert(real == {false, nil, :ok})

  defp assert_read(real, {:aborted, :my_reason}),
    do: assert(real == {true, :my_reason, {:thrown, :my_reason}})

  defp assert_read({aborted, reason, thrown}, {:aborted, :default}) do
    assert aborted
    assert %DOMException{name: "AbortError"} = reason
    assert thrown == {:thrown, reason}
  end

  defp thrown(signal) do
    AbortSignal.throw_if_aborted(signal)
  catch
    :error, reason -> {:thrown, reason}
  end

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  # The store does a sweep each second: the model does the step when the
  # real store did it.
  defp follow_sweep(model, system) do
    if SpecModel.get(model, "stored") and not stored?(system) and
         SpecModel.enabled?(model, "Sweep"),
       do: SpecModel.step!(model, "Sweep"),
       else: model
  end

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)

    assert stored?(system) == state["stored"],
           "the store #{if stored?(system), do: "has", else: "does not have"} the reason, " <>
             "but the specification has #{inspect(state)}"

    assert Process.alive?(system.signal.pid) == state["running"]
  end

  defp stored?(system), do: Reasons.member?(system.signal.ref, system.signal.pid)

  # Waits until the clock is after `end_time`: the test waits for the time,
  # not for a process.
  defp pass_time(end_time) do
    if System.monotonic_time(:millisecond) > end_time, do: :ok, else: pass_time(end_time)
  end

  defp while_suspended(pid, fun) do
    true = :erlang.suspend_process(pid)

    try do
      fun.()
    after
      true = :erlang.resume_process(pid)
    end
  end
end
