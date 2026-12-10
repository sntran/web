defmodule Web.TLA.ResourceTimingConformanceTest do
  # Compares the real resource timing buffer with the specification
  # `tla/ResourceTiming.tla`.
  #
  # The test makes a random list of commands. It does each command on the
  # real system and on the specification, and then compares the states.
  #
  # The global object is a helper process of the test. It sets the size
  # limit, makes an observer of the type "resource", and adds a listener of
  # the event `resourcetimingbufferfull`. The process of a request is a task
  # of the test: it gives an entry to the timeline of the global object, as
  # the HTTP client does at the end of a body. The listener tells the test
  # that it runs, and then does the functions that the test gives it, until
  # the test tells it to return.
  #
  # The test controls the callback process with the system messages of
  # `:sys`, as `performance_observer_conformance_test.exs` does: a task
  # waits in its mailbox until the command `:run`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.PerformanceTimeline, as: Timeline
  alias Web.Performance
  alias Web.PerformanceObserver
  alias Web.PerformanceResourceTiming
  alias Web.Test.SpecModel

  @requests 6
  @listener_key {__MODULE__, :listener}

  @constants [
    {"Requests = 3", "Requests = #{@requests}"},
    {"MaxLimit = 2", "MaxLimit = 3"},
    {"MaxCalls = 2", "MaxCalls = 8"}
  ]

  defp command do
    proc = frequency([{1, constant(:global)}, {2, constant(:listener)}])

    frequency([
      {10, constant(:add)},
      {3, tuple({constant(:clear), proc})},
      {3, tuple({constant(:limit), proc, integer(0..3)})},
      {8, constant(:run)},
      {5, constant(:return)},
      {1, constant(:stop)}
    ])
  end

  property "the resource timing buffer does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 40), max_runs: 100) do
      system = start_system()

      try do
        Enum.reduce(commands, {SpecModel.start("ResourceTiming", @constants), system}, fn
          command, {model, system} ->
            {model, system} = run(command, model, system)
            assert_same_state(model, system, command)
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

  defp start_system do
    test = self()
    run = make_ref()
    global = start_helper()

    {observer, timeline} =
      call(global, fn ->
        Performance.set_resource_timing_buffer_size(1)

        observer =
          PerformanceObserver.new(fn list, _observer, options ->
            send(test, {run, :observed, names(list.entries), options})
          end)

        PerformanceObserver.observe(observer, type: "resource")

        Performance.add_event_listener("resourcetimingbufferfull", fn ->
          send(test, {run, :listener, self()})
          listener_loop(run)
        end)

        {observer, Timeline.share()}
      end)

    {server, _table, _counter} = timeline
    %{runner: runner} = :sys.get_state(server)
    :ok = :sys.suspend(runner)

    %{
      run: run,
      observer: observer,
      timeline: timeline,
      server: server,
      server_monitor: Process.monitor(server),
      runner: runner,
      runner_monitor: Process.monitor(runner),
      global: global,
      # The listener that runs, the reference of the message "suspend" that
      # the callback process takes at the end of the task, and the entries
      # that the callback of the observer got.
      listener: nil,
      suspend: nil,
      observed: MapSet.new()
    }
  end

  defp listener_loop(run) do
    receive do
      {^run, :do, ref, fun, test} ->
        send(test, {ref, fun.()})
        listener_loop(run)

      {^run, :return} ->
        :ok
    end
  end

  # The listener that runs returns. A later listener of the same task
  # returns at once: the server stops, and the calls of the task return.
  # After a failed assertion, the system of the test is the system at the
  # start: the process dictionary has the listener.
  defp stop_system(system) do
    listener = Process.delete(@listener_key)
    if listener, do: send(listener, {system.run, :return})
    {pid, _monitor} = system.global
    if Process.alive?(pid), do: stop_helper(system.global)
    wait_for_down(system, system.server, system.server_monitor)

    try do
      :sys.resume(system.runner)
    catch
      # The process stopped.
      :exit, _reason -> :ok
    end

    wait_for_down(system, system.runner, system.runner_monitor)
  end

  # A command can have taken the message of the stop before.
  defp wait_for_down(system, pid, monitor) do
    run = system.run

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :ok

      {^run, :listener, listener} ->
        send(listener, {run, :return})
        wait_for_down(system, pid, monitor)
    after
      0 -> if Process.alive?(pid), do: wait_for_down_now(system, pid, monitor), else: :ok
    end
  end

  defp wait_for_down_now(system, pid, monitor) do
    run = system.run

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :ok

      {^run, :listener, listener} ->
        send(listener, {run, :return})
        wait_for_down_now(system, pid, monitor)
    after
      5_000 ->
        flunk(
          "the process #{inspect(pid)} did not stop: " <>
            inspect(Process.info(pid, [:current_stacktrace, :messages, :status]))
        )
    end
  end

  defp start_helper do
    test = self()
    pid = spawn(fn -> helper_loop(test) end)
    {pid, Process.monitor(pid)}
  end

  defp helper_loop(test) do
    receive do
      {:do, ref, fun} ->
        send(test, {ref, fun.()})
        helper_loop(test)

      :stop ->
        :ok
    end
  end

  defp call({pid, _monitor}, fun) do
    ref = make_ref()
    send(pid, {:do, ref, fun})

    receive do
      {^ref, result} -> result
    end
  end

  defp stop_helper({pid, monitor}) do
    send(pid, :stop)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  # Does `fun` in the process of the global object, or in the listener that
  # runs now.
  defp call_in(:global, system, fun), do: call(system.global, fun)

  defp call_in(:listener, system, fun) do
    ref = make_ref()
    send(system.listener, {system.run, :do, ref, fun, self()})

    receive do
      {^ref, result} -> result
    end
  end

  # The process of a request gives its entry, and returns after the reply
  # of the server: then the reader gets the end of the body.
  defp run(:add, model, system) do
    if SpecModel.enabled?(model, "EndBody") do
      n = SpecModel.get(model, "made") + 1
      entry = %PerformanceResourceTiming{name: "e#{n}"}
      task = Task.async(fn -> Timeline.add_resource(system.timeline, entry) end)
      assert Task.await(task) == :ok
      model = model |> SpecModel.step!("EndBody") |> SpecModel.step!("ServerCall")
      {model, system}
    else
      {model, system}
    end
  end

  defp run({:clear, proc}, model, system) do
    if runs?(model, system, proc) and SpecModel.enabled?(model, "Clear") do
      :ok = call_in(proc, system, &Performance.clear_resource_timings/0)
      {SpecModel.step!(model, "Clear"), system}
    else
      {model, system}
    end
  end

  defp run({:limit, proc, size}, model, system) do
    if runs?(model, system, proc) and SpecModel.enabled?(model, "SetLimit", [size]) do
      :ok = call_in(proc, system, fn -> Performance.set_resource_timing_buffer_size(size) end)
      {SpecModel.step!(model, "SetLimit", [size]), system}
    else
      {model, system}
    end
  end

  # The callback process does the next task, until a listener runs or the
  # task ends.
  defp run(:run, model, system) do
    if SpecModel.enabled?(model, "StartTask") do
      [kind | _rest] = sequence(SpecModel.get(model, "tasks"))
      suspend = resume_for_one_task(system.runner)

      case kind do
        "observer" -> run_observer(model, %{system | suspend: suspend})
        "full" -> model |> SpecModel.step!("StartTask") |> continue(%{system | suspend: suspend})
      end
    else
      {model, system}
    end
  end

  # The listener returns, and the task continues.
  defp run(:return, model, system) do
    if SpecModel.enabled?(model, "ListenersReturn") do
      send(system.listener, {system.run, :return})
      Process.delete(@listener_key)
      model |> SpecModel.step!("ListenersReturn") |> continue(%{system | listener: nil})
    else
      {model, system}
    end
  end

  # The global object stops while no listener runs.
  defp run(:stop, model, system) do
    if SpecModel.enabled?(model, "Stop") and system.listener == nil do
      stop_helper(system.global)
      wait_for_down(system, system.server, system.server_monitor)
      {SpecModel.step!(model, "Stop"), system}
    else
      {model, system}
    end
  end

  defp runs?(model, _system, :global), do: SpecModel.get(model, "alive")
  defp runs?(_model, system, :listener), do: system.listener != nil

  # The task of the observer: its callback gets the observer buffer, and
  # the first callback gets the dropped entries count.
  defp run_observer(model, system) do
    expected = sequence(SpecModel.get(model, "obsBuffer"))
    requires = SpecModel.get(model, "requires")
    dropped = SpecModel.get(model, "dropped")
    model = SpecModel.step!(model, "StartTask")

    observed =
      if expected == [] do
        system.observed
      else
        run = system.run
        assert_receive {^run, :observed, names, options}, 5_000
        assert names == Enum.map(expected, &"e#{&1}")
        assert options == if(requires, do: %{dropped_entries_count: dropped}, else: %{})
        MapSet.union(system.observed, MapSet.new(expected))
      end

    wait_for_suspend(system)
    {model, %{system | observed: observed, suspend: nil}}
  end

  # The steps of the buffer full task with no command: the calls "begin"
  # and "copy". The task stops at a listener, or ends.
  defp continue(model, system) do
    case SpecModel.get(model, "phase") do
      "begin" ->
        model |> SpecModel.step!("Begin") |> continue(system)

      "copy" ->
        model |> SpecModel.step!("Copy") |> continue(system)

      "event" ->
        run = system.run
        assert_receive {^run, :listener, listener}, 5_000
        Process.put(@listener_key, listener)
        {model, %{system | listener: listener}}

      "idle" ->
        wait_for_suspend(system)
        {model, %{system | suspend: nil}}
    end
  end

  # The callback process takes "resume" first, as a system message. Then
  # it takes its messages in their sequence: the task, then "suspend".
  defp resume_for_one_task(runner) do
    resume = make_ref()
    suspend = make_ref()
    true = :erlang.suspend_process(runner)
    send(runner, {:system, {self(), resume}, :resume})
    send(runner, {:system, {self(), suspend}, :suspend})
    true = :erlang.resume_process(runner)
    suspend
  end

  defp wait_for_suspend(system) do
    suspend = system.suspend

    receive do
      {^suspend, :ok} -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system, command) do
    state = SpecModel.to_map(model)
    message = "after #{inspect(command)}"
    assert Process.alive?(system.server) == state["alive"], message

    if state["alive"] do
      real = :sys.get_state(system.server)
      resource = real.resource
      buffer = numbers(state["buffer"])

      assert table(real) == buffer, "#{message}: the buffer"
      assert resource.size == length(buffer), "#{message}: the size"
      assert queue_numbers(resource.secondary) == numbers(state["secondary"]), message
      assert resource.secondary_size == length(numbers(state["secondary"])), message
      assert resource.limit == state["limit"], "#{message}: the limit"
      assert resource.pending == state["pending"], "#{message}: the flag"
      assert resource.dropped == state["dropped"], "#{message}: the dropped entries count"
      assert tasks(system.runner) ++ kinds(real.tasks) == sequence(state["tasks"]), message

      observer = real.observers[system.observer.token]
      assert observer.buffer |> Enum.reverse() |> entry_numbers() == numbers(state["obsBuffer"])
      assert real.task_queued == state["obsQueued"], message
      assert observer.requires_dropped_entries == state["requires"], message
    end

    assert system.observed == MapSet.new(state["observed"]), "#{message}: the observed entries"
  end

  # The rows of the table of the type "resource", in their sequence.
  defp table(real) do
    real.table
    |> :ets.tab2list()
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&(&1.entry_type == "resource"))
    |> entry_numbers()
  end

  defp queue_numbers(queue), do: queue |> :queue.to_list() |> entry_numbers()

  defp entry_numbers(entries),
    do: Enum.map(entries, fn %{name: "e" <> n} -> String.to_integer(n) end)

  defp names(entries), do: Enum.map(entries, & &1.name)

  # The tasks in the mailbox of the callback process.
  defp tasks(runner) do
    {:messages, messages} = Process.info(runner, :messages)

    for {:"$gen_cast", {:task, %{build: {_module, function, _args}}}} <- messages,
        do: kind(function)
  end

  defp kinds(queue), do: queue |> :queue.to_list() |> Enum.map(&kind/1)

  defp kind(:run_task), do: "observer"
  defp kind(:observer), do: "observer"
  defp kind(:run_buffer_full), do: "full"
  defp kind(:buffer_full), do: "full"

  # The checker can give a sequence as a map from its positions.
  defp sequence(value) when is_map(value), do: value |> Enum.sort() |> Enum.map(&elem(&1, 1))
  defp sequence(value), do: value

  defp numbers(value), do: sequence(value)
end
