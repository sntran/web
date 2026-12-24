defmodule Web.TLA.StreamWorkerConformanceTest do
  # Compares the worker of a real `Web.ReadableStream` with the
  # specification `tla/StreamWorker.tla`.
  #
  # The callbacks of the source wait for the commands of the test. The test
  # makes a random list of commands: a chunk, a close, an error, a read, a
  # cancel, and the end of a callback. It does each command on the real
  # stream and on the specification, and then waits until the processes of
  # the stream are at rest (`Web.Test.Rest.await_rest/1`). The two states
  # must be the same: the state of the stream, its queue, the callback that
  # runs, and the worker.
  #
  # The stream calls `pull` at its own time. When the real stream started a
  # `pull`, the specification does the step "Work", which it must permit.
  #
  # A reader holds the lock, and does not read the end of the stream. Thus
  # the stream process stays, and a stop of the worker is not the result of
  # a stop of the stream.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.Promise
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController, as: Controller
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.Rest
  alias Web.Test.SpecModel

  @max_queue 3
  @config {"MaxQueue = 2", "MaxQueue = #{@max_queue}"}

  # The steps that the processes do with no command.
  @steps [{"GetResult", []}, {"Release", []}, {"WorkerStop", []}]

  defp command do
    frequency([
      {4, constant(:enqueue)},
      {4, constant(:return)},
      {2, constant(:read)},
      {2, constant(:close)},
      {1, member_of([:raise, :cancel, :fail_own, :fail_other])}
    ])
  end

  property "the worker of a stream does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 14), max_runs: 250) do
      run_commands(commands)
    end
  end

  # The random lists do not often give these lists.
  test "the worker does the steps of known lists of commands as the specification permits" do
    for commands <- [
          # The end with no chunk, and the end after the read of the chunks.
          [:close, :return],
          [:enqueue, :close, :return, :read],
          # A cancel of a closed stream with chunks finds the state.
          [:enqueue, :close, :return, :cancel, :return],
          # A failure after the close, with and with no chunk.
          [:enqueue, :close, :raise],
          [:close, :raise],
          # Detached callbacks.
          [:enqueue, :fail_own, :return],
          [:fail_own, :fail_other, :raise],
          [:fail_own, :cancel, :return],
          # A kill, and the next worker.
          [:enqueue, :cancel, :return],
          [:return, :cancel, :raise],
          [:enqueue, :return, :fail_other],
          [:enqueue, :close, :fail_other]
        ] do
      run_commands(commands)
    end
  end

  defp run_commands(commands) do
    group = Rest.start_group()
    system = start_system(group)
    model = SpecModel.start("StreamWorker", @config)

    {_model, system} =
      Enum.reduce(commands, compare(model, system), fn command, {model, system} ->
        # A command that the specification does not permit now has no effect.
        case run(command, model, system) do
          {^model, system} -> {model, system}
          {model, system} -> compare(model, system)
        end
      end)

    stop(system)
    send(group, :stop)
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  defp start_system(group) do
    test = self()

    {stream, reader} =
      Rest.run_in_group(group, fn ->
        stream =
          ReadableStream.new(
            %{
              start: fn controller -> send(test, {:controller, controller}) end,
              pull: fn controller -> callback(test, :work, controller) end,
              cancel: fn _reason -> callback(test, :cancel, nil) end
            },
            high_water_mark: 10,
            # A size below zero is the error of the stream.
            size: fn chunk -> if chunk == :bad, do: -1, else: 1 end
          )

        {stream, ReadableStream.get_reader(stream)}
      end)

    assert_received {:controller, controller}

    %{
      group: group,
      stream: stream.controller_pid,
      reader: reader,
      controller: controller,
      callback: nil,
      worker: nil
    }
  end

  # The source has its state in the dictionary of its process.
  defp callback(test, name, controller) do
    send(test, {:callback, name, self(), Process.get(:state)})
    if name == :work, do: Process.put(:state, :state)
    callback_loop(controller)
  end

  # The callback receives each message of its process: a message that is not
  # from the test is a failure.
  defp callback_loop(controller) do
    receive do
      :enqueue -> then_loop(controller, Controller.enqueue(controller, :chunk))
      :close -> then_loop(controller, Controller.close(controller))
      :fail_own -> then_loop(controller, catch_error(Controller.enqueue(controller, :bad)))
      :return -> :ok
      :raise -> raise "the callback failed"
      other -> exit({:unexpected_message, other})
    end
  end

  defp then_loop(controller, _result), do: callback_loop(controller)

  defp stop(system) do
    monitor = Process.monitor(system.stream)
    Process.exit(system.stream, :kill)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 5_000
  end

  # ---------------------------------------------------------------------------
  # One command, on the real system and on the specification
  # ---------------------------------------------------------------------------

  defp run(:enqueue, model, system), do: step(model, "Enqueue", system, &tell(&1, :enqueue))
  defp run(:close, model, system), do: step(model, "Close", system, &tell(&1, :close))
  defp run(:fail_own, model, system), do: step(model, "FailOwn", system, &tell(&1, :fail_own))

  defp run(:fail_other, model, system) do
    step(model, "FailOther", system, fn system ->
      Controller.error(system.controller, :failed)
      Map.put(system, :callback, system.callback && killed(system, model))
    end)
  end

  defp run(:cancel, model, system) do
    # The cancel kills a callback that runs.
    step(model, "Cancel", system, fn system ->
      # A rejection has no report: this promise handles it.
      Rest.run_in_group(system.group, fn ->
        system.reader |> Reader.cancel(:canceled) |> Promise.then(& &1, & &1)
      end)

      Map.put(system, :callback, system.callback && killed(system, model))
    end)
  end

  defp run(:read, model, system) do
    step(model, "Read", system, fn system ->
      assert {:ok, %{done: false}} = Reader.read_now(system.reader)
      system
    end)
  end

  defp run(:return, model, system), do: step(model, "Done", system, &finish(&1, :return))

  # The result of a callback that failed is an error of a stream that is
  # still readable. Else it has the effect of each other result.
  defp run(:raise, model, system) do
    if SpecModel.enabled?(model, "Done", []) do
      model = SpecModel.step!(model, "Done", [])
      system = finish(system, :raise)

      if SpecModel.enabled?(model, "GetFailure", []),
        do: {SpecModel.step!(model, "GetFailure", []), system},
        else: {model, system}
    else
      {model, system}
    end
  end

  defp step(model, action, system, fun) do
    if SpecModel.enabled?(model, action, []),
      do: {SpecModel.step!(model, action, []), fun.(system)},
      else: {model, system}
  end

  defp tell(system, message) do
    send(system.worker, message)
    system
  end

  defp finish(system, message), do: %{tell(system, message) | callback: nil}

  # A detached callback continues after an error of a different process and
  # after a cancel. The stream kills each other callback.
  defp killed(system, model),
    do: if(SpecModel.get(model, "waits"), do: nil, else: system.callback)

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp compare(model, system) do
    Rest.await_rest(system.group)
    model = SpecModel.settle(model, @steps)
    {model, system} = take_callbacks(model, system)
    model = SpecModel.settle(model, @steps)

    slots = ReadableStream.__get_slots__(system.stream)

    assert %{
             phase: phase(slots.state),
             queue: slots.total_queued_size,
             callback: system.callback,
             worker: worker(system)
           } == %{
             phase: SpecModel.get(model, "phase"),
             queue: SpecModel.get(model, "queue"),
             callback: callback_of(SpecModel.get(model, "callback")),
             worker: SpecModel.get(model, "worker")
           }

    {model, system}
  end

  defp phase(:readable), do: "active"
  defp phase(state), do: to_string(state)

  defp callback_of("none"), do: nil
  defp callback_of("work"), do: :work
  defp callback_of("cancel"), do: :cancel

  # The worker of the last callback.
  defp worker(system) do
    cond do
      is_nil(system.worker) or not Process.alive?(system.worker) -> "none"
      system.callback -> "busy"
      true -> "idle"
    end
  end

  # The callbacks that the stream called since the last command. A cancel is
  # a command, thus the specification did its step already.
  defp take_callbacks(model, system) do
    receive do
      {:callback, name, pid, state} ->
        model = if name == :work, do: SpecModel.step!(model, "Work", []), else: model
        assert state == :state == SpecModel.get(model, "kept")
        take_callbacks(model, %{system | callback: name, worker: pid})
    after
      0 -> {model, system}
    end
  end
end
