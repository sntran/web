defmodule Web.TLA.TimersConformanceTest do
  # Compares the real timers of `Web.set_timeout/3` and `Web.set_interval/3`
  # with the specification `tla/Timers.tla`.
  #
  # This test is for a holder with an event loop. The test process is the
  # event loop of the holder: the Erlang timer of a timer queues a task on
  # the test process, and the test runs the task when the specification
  # permits it. The time of each timer is 0 ms: the task comes at once (the
  # step Expire), and the test keeps it until the step Fire. The callback
  # tells the test that it runs, and waits for the test. Thus each step of
  # the test is a step of the specification, with no time limit.
  #
  # The time of each timer of the test ends before a clear: thus the cancel
  # of the clear stops no Erlang timer. The event loop is the host of the
  # specification, and it does not stop in the test: the test does not do
  # the steps HostStop and HostIdle. `Web.TLA.TimerHostConformanceTest` is
  # for a holder with no event loop.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.EventLoop
  alias Web.Test.SpecModel

  @procs [:p1, :p2]

  defp command do
    frequency([
      {1, tuple({constant(:set), boolean()})},
      {1, constant(:clear)},
      {2, tuple({constant(:clear_from), member_of(@procs)})},
      {1, constant(:stop)},
      {6, tuple({constant(:fire), member_of(@procs)})},
      {6, tuple({constant(:check), member_of(@procs)})},
      {6, tuple({constant(:end), member_of(@procs)})}
    ])
  end

  property "the timers do the steps that the specification permits" do
    # Each run sets its timer first. An interval can run its callback many
    # times in a run.
    check all(
            repeat <- boolean(),
            commands <- list_of(command(), max_length: 40),
            max_runs: 300
          ) do
      system = %{holder: start_holder(), task: nil, procs: %{}}
      commands = [{:set, repeat} | commands]

      {model, system} =
        Enum.reduce(commands, {SpecModel.start("Timers"), system}, fn command, {model, system} ->
          {model, system} = run(command, model, system)
          assert_same_state(model, system, command)
        end)

      _ = model
      stop(system)
    end
  end

  # The holder sets the timer and clears it. Its global object has the
  # test process as its event loop.
  defp start_holder do
    test = self()

    spawn(fn ->
      :ok = EventLoop.enter(test)
      holder_loop(test, nil)
    end)
  end

  defp holder_loop(test, handle) do
    receive do
      {:set, repeat} ->
        callback = fn -> callback(test) end
        set = if repeat, do: &Web.set_interval/2, else: &Web.set_timeout/2
        handle = set.(callback, 0)
        send(test, {:set, handle})
        holder_loop(test, handle)

      :clear ->
        :ok = Web.clear_timeout(handle)
        send(test, :cleared)
        holder_loop(test, handle)
    end
  end

  # The callback tells the test that it runs. It can clear its timer. It
  # ends when the test tells it to.
  defp callback(test) do
    send(test, {:running, self()})
    callback_loop(test)
  end

  defp callback_loop(test) do
    receive do
      {:clear, handle} ->
        :ok = Web.clear_interval(handle)
        send(test, :cleared)
        callback_loop(test)

      :go ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # One operation, on the real timer and on the specification
  # ---------------------------------------------------------------------------

  defp run({:set, repeat}, model, system) do
    if SpecModel.enabled?(model, "Set", [repeat]) do
      send(system.holder, {:set, repeat})
      assert_receive {:set, handle}
      {SpecModel.step!(model, "Set", [repeat]), Map.put(system, :handle, handle)}
    else
      {model, system}
    end
  end

  defp run(:clear, model, system) do
    if SpecModel.get(model, "alive") and SpecModel.enabled?(model, "Clear") do
      send(system.holder, :clear)
      assert_receive :cleared
      {SpecModel.step!(model, "Clear"), system}
    else
      {model, system}
    end
  end

  # A callback that runs clears its own timer.
  defp run({:clear_from, p}, model, system) do
    if proc(model, p) == "run" and SpecModel.enabled?(model, "Clear") do
      send(system.procs[p].pid, {:clear, system.handle})
      assert_receive :cleared
      {SpecModel.step!(model, "Clear"), system}
    else
      {model, system}
    end
  end

  defp run(:stop, model, system) do
    if SpecModel.enabled?(model, "Stop") do
      holder = system.holder
      monitor = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}
      {SpecModel.step!(model, "Stop"), system}
    else
      {model, system}
    end
  end

  # The Erlang timer ended: its task is in the queue of the test. The task
  # goes to process p, which does not run yet.
  defp run({:fire, p}, model, system) do
    if SpecModel.enabled?(model, "Fire", [p]) do
      model = SpecModel.step!(model, "Fire", [p])
      {model, %{system | task: nil, procs: Map.put(system.procs, p, %{task: system.task})}}
    else
      {model, system}
    end
  end

  # Process p starts: it reads the gate and the holder. The callback runs,
  # or the process ends.
  defp run({:check, p}, model, system) do
    if SpecModel.enabled?(model, "Check", [p]) do
      ref = EventLoop.run(system.procs[p].task)
      model = SpecModel.step!(model, "Check", [p])

      receive do
        {:running, pid} ->
          if proc(model, p) != "run", do: flunk_state(model, "a callback ran")
          {model, put_in(system.procs[p], %{pid: pid, ref: ref})}

        {:web_task_done, ^ref, 0} ->
          if proc(model, p) != "idle", do: flunk_state(model, "no callback ran")
          Process.demonitor(ref, [:flush])
          {model, %{system | procs: Map.delete(system.procs, p)}}
      end
    else
      {model, system}
    end
  end

  # The callback of process p ends. An interval that is still active
  # starts its next timer, then the process ends.
  defp run({:end, p}, model, system) do
    if SpecModel.enabled?(model, "End", [p]) do
      %{pid: pid, ref: ref} = system.procs[p]
      send(pid, :go)
      assert_receive {:web_task_done, ^ref, 0}
      Process.demonitor(ref, [:flush])

      model = model |> SpecModel.step!("End", [p]) |> SpecModel.step!("After", [p])
      {model, %{system | procs: Map.delete(system.procs, p)}}
    else
      {model, system}
    end
  end

  defp proc(model, p), do: SpecModel.get(model, "proc")[to_string(p)]

  # The text of the failure is made only for a failure: an inspect of the
  # state at each step makes the property slow.
  defp flunk_state(model, text), do: flunk("#{text}: #{inspect(SpecModel.to_map(model))}")

  # Each Erlang timer of the specification has its task in the queue of
  # the test: the time of each timer is 0 ms, thus the task comes at once
  # (the step Expire). No other task comes. Each callback that runs in the
  # specification waits for the test. Returns the model and the system
  # with the task that came.
  defp assert_same_state(model, system, command) do
    {model, system} =
      if SpecModel.get(model, "armed") == "wait" do
        assert_receive {:web_task, task}, 1_000, "after #{inspect(command)}"
        {SpecModel.step!(model, "Expire"), %{system | task: task}}
      else
        {model, system}
      end

    message = "after #{inspect(command)}: #{inspect(SpecModel.to_map(model))}"
    assert SpecModel.get(model, "armed") == "due" == (system.task != nil), message
    refute_received {:web_task, _task}, message
    refute_received {:running, _pid}, message

    for p <- @procs do
      case proc(model, p) do
        "run" -> assert Process.alive?(system.procs[p].pid), message
        "check" -> assert %{task: _task} = system.procs[p]
        "idle" -> refute Map.has_key?(system.procs, p), message
      end
    end

    assert SpecModel.get(model, "alive") == Process.alive?(system.holder), message
    {model, system}
  end

  # The processes of the run stop.
  defp stop(system) do
    Process.exit(system.holder, :kill)

    for {_p, %{pid: pid, ref: ref}} <- system.procs do
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
    end
  end
end
