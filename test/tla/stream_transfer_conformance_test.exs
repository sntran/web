defmodule Web.TLA.StreamTransferConformanceTest do
  # Compares the real transfer of a stream with the specification
  # `tla/StreamTransfer.tla`, for the two kinds.
  #
  # The test makes a random list of operations: of the source or the sink
  # of the original stream, of the reader or the writer of the new stream,
  # and the stops of the two stream processes. It does each operation on
  # the real streams and on the specification. After each operation, it
  # waits until the processes of the system are at rest, and lets the
  # specification do its steps with no operation (`@internal`). Then it
  # compares the two states.
  #
  # The sink of the original writable stream completes a write only for the
  # operation `:sink_write`. Two operations have a condition, because the
  # specification makes the original stream errored at once, where a real
  # stream is "erroring" until its write in flight completes: an error of
  # the sink comes only with no write in the queue, and the stop of the new
  # stream comes only with no abort that waits for the writes.
  #
  # The module does not run at the same time as other tests: each look of
  # `await_rest/1` asks each process of the node for its state.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController, as: Controller
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.SpecModel
  alias Web.WritableStream
  alias Web.WritableStreamDefaultController, as: SinkController
  alias Web.WritableStreamDefaultWriter, as: Writer

  @chunks 4
  @readable [{"Chunks = 2", "Chunks = #{@chunks}"}]
  @writable [{~s(Kind = "readable"), ~s(Kind = "writable")} | @readable]

  @internal for action <- [
                  "OReleases",
                  "OAnswer",
                  "OTakeCancel",
                  "TakeReply",
                  "TakeDownR",
                  "OTake",
                  "TakeReady",
                  "TakeAck",
                  "TakeError",
                  "StartWrite",
                  "Flush",
                  "TakeDownW"
                ],
                do: {action, []}

  @gone "The original stream of the transfer stopped."

  defp readable_command do
    frequency([
      {6, constant(:enqueue)},
      {1, constant(:enqueue_bad)},
      {2, constant(:close)},
      {1, constant(:error)},
      {6, constant(:pull)},
      {1, constant(:cancel)},
      {1, constant(:stop_original)},
      {1, constant(:stop_new)}
    ])
  end

  defp writable_command do
    frequency([
      {6, constant(:write)},
      {1, constant(:write_bad)},
      {6, constant(:sink_write)},
      {2, constant(:close)},
      {1, constant(:abort)},
      {1, constant(:sink_error)},
      {1, constant(:stop_original)},
      {1, constant(:stop_new)}
    ])
  end

  property "a transferred readable stream does each step as the specification permits" do
    check all(commands <- list_of(readable_command(), max_length: 16), max_runs: 60) do
      in_system(fn system ->
        system = start_readable(system)
        model = settle(SpecModel.start("StreamTransfer", @readable), system)

        {_model, system} =
          Enum.reduce(commands, {model, system}, fn command, {model, system} ->
            {model, system} = readable(command, model, system)
            model = settle(model, system)
            system = collect(system)
            assert_readable(model, system, command)
            {model, system}
          end)

        await_rejections(system)
      end)
    end
  end

  property "a transferred writable stream does each step as the specification permits" do
    check all(commands <- list_of(writable_command(), max_length: 16), max_runs: 60) do
      in_system(fn system ->
        system = start_writable(system)
        model = settle(SpecModel.start("StreamTransfer", @writable), system)

        {_model, system} =
          Enum.reduce(commands, {model, system}, fn command, {model, system} ->
            {model, system} = writable(command, model, system)
            model = settle(model, system)
            system = collect(system)
            assert_writable(model, system, command)
            {model, system}
          end)

        await_rejections(system)
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # The system
  # ---------------------------------------------------------------------------

  # The processes of the system have the group leader of the system: the
  # test process gives it to each process that it starts. Each event of a
  # run has the reference of the run.
  defp in_system(fun) do
    leader = Process.group_leader()
    group = spawn(fn -> group_leader_loop(leader) end)
    Process.group_leader(self(), group)

    try do
      fun.(%{group: group, run: make_ref()})
    after
      Process.group_leader(self(), leader)
      send(group, :stop)
    end
  end

  defp group_leader_loop(leader) do
    receive do
      :stop ->
        :ok

      message ->
        send(leader, message)
        group_leader_loop(leader)
    end
  end

  defp start_readable(system) do
    test = self()
    run = system.run

    original =
      ReadableStream.new(%{
        start: fn controller -> send(test, {run, :controller, controller}) end,
        cancel: fn reason -> send(test, {run, :cancel, reason}) end
      })

    assert_receive {^run, :controller, controller}
    stream = Web.structured_clone(original, transfer: [original])

    Map.merge(system, %{
      original: original.controller_pid,
      new: stream.controller_pid,
      controller: controller,
      reader: ReadableStream.get_reader(stream),
      next: 1,
      read: nil,
      got: [],
      cancel: "none",
      promises: []
    })
  end

  defp start_writable(system) do
    test = self()
    run = system.run

    original =
      WritableStream.new(%{
        start: fn controller -> send(test, {run, :controller, controller}) end,
        write: fn chunk, _controller ->
          send(test, {run, :write, self(), chunk})
          receive(do: (:go -> :ok))
        end,
        close: fn _controller -> send(test, {run, :end, "close"}) end,
        abort: fn reason -> send(test, {run, :end, reason}) end
      })

    assert_receive {^run, :controller, controller}
    stream = Web.structured_clone(original, transfer: [original])

    Map.merge(system, %{
      original: original.controller_pid,
      new: stream.controller_pid,
      controller: controller,
      writer: WritableStream.get_writer(stream),
      next: 1,
      writing: nil,
      sink_got: [],
      ended: "none",
      promises: []
    })
  end

  # ---------------------------------------------------------------------------
  # The operations of the readable kind
  # ---------------------------------------------------------------------------

  defp readable(:enqueue, model, system) do
    if SpecModel.enabled?(model, "Enqueue") do
      Controller.enqueue(system.controller, system.next)
      {SpecModel.step!(model, "Enqueue"), %{system | next: system.next + 1}}
    else
      {model, system}
    end
  end

  defp readable(:enqueue_bad, model, system) do
    if SpecModel.enabled?(model, "EnqueueBad") do
      Controller.enqueue(system.controller, self())
      {SpecModel.step!(model, "EnqueueBad"), system}
    else
      {model, system}
    end
  end

  defp readable(:close, model, system) do
    if SpecModel.enabled?(model, "SourceClose") do
      Controller.close(system.controller)
      {SpecModel.step!(model, "SourceClose"), system}
    else
      {model, system}
    end
  end

  defp readable(:error, model, system) do
    if SpecModel.enabled?(model, "SourceError") do
      Controller.error(system.controller, "boom")
      {SpecModel.step!(model, "SourceError"), system}
    else
      {model, system}
    end
  end

  defp readable(:pull, model, system) do
    if SpecModel.enabled?(model, "Pull") do
      {SpecModel.step!(model, "Pull"), %{system | read: watch(Reader.read(system.reader))}}
    else
      {model, system}
    end
  end

  defp readable(:cancel, model, system) do
    if SpecModel.enabled?(model, "Cancel") do
      system = keep(system, Reader.cancel(system.reader, "stop"))
      {SpecModel.step!(model, "Cancel"), system}
    else
      {model, system}
    end
  end

  defp readable(:stop_original, model, system), do: stop(model, system, "OStops", :original)
  defp readable(:stop_new, model, system), do: stop(model, system, "NStops", :new)

  # The VM sends the DOWN messages of a process after the process left the
  # process list: a look of `await_rest/1` can come before them. Thus the
  # test waits until each process that monitors the stopped process has its
  # DOWN message.
  defp stop(model, system, action, name) do
    if SpecModel.enabled?(model, action) do
      pid = Map.fetch!(system, name)
      {:monitored_by, watchers} = Process.info(pid, :monitored_by)
      Process.exit(pid, :kill)
      for watcher <- watchers, is_pid(watcher), do: await_down(watcher, pid)
      {SpecModel.step!(model, action), system}
    else
      {model, system}
    end
  end

  # The monitor goes away when the watcher takes the DOWN message. A watcher
  # that stops has no information.
  defp await_down(watcher, pid) do
    case Process.info(watcher, :monitors) do
      {:monitors, monitors} ->
        if {:process, pid} in monitors do
          :erlang.yield()
          await_down(watcher, pid)
        end

      nil ->
        :ok
    end
  end

  # The promise of an operation that the test does not watch. At the end of
  # a run, the test awaits each one that rejected: see
  # `await_rejections/1`.
  defp keep(system, promise), do: %{system | promises: [promise | system.promises]}

  # The processes of the system are at rest: a promise that did not reject
  # yet waits for a stream process that stays. The owner of the promises is
  # the test process: when it stops, a later rejection has no report.
  defp await_rejections(system) do
    for promise <- system.promises,
        match?({:rejected, _reason}, Web.Promise.peek(promise)),
        do: Web.Promise.wait(promise)
  end

  # A process of the system waits for the outcome of the read, and gives it
  # to the test.
  defp watch(promise) do
    test = self()
    ref = make_ref()
    spawn(fn -> send(test, {:outcome, ref, Web.Promise.wait(promise)}) end)
    ref
  end

  # ---------------------------------------------------------------------------
  # The operations of the writable kind
  # ---------------------------------------------------------------------------

  defp writable(:write, model, system) do
    if SpecModel.enabled?(model, "Write") do
      system = keep(system, Writer.write(system.writer, system.next))
      {SpecModel.step!(model, "Write"), %{system | next: system.next + 1}}
    else
      {model, system}
    end
  end

  defp writable(:write_bad, model, system) do
    if SpecModel.enabled?(model, "WriteBad") do
      system = keep(system, Writer.write(system.writer, self()))
      {SpecModel.step!(model, "WriteBad"), system}
    else
      {model, system}
    end
  end

  defp writable(:close, model, system) do
    if SpecModel.enabled?(model, "WriterClose") do
      system = keep(system, Writer.close(system.writer))
      {SpecModel.step!(model, "WriterClose"), system}
    else
      {model, system}
    end
  end

  defp writable(:abort, model, system) do
    if SpecModel.enabled?(model, "WriterAbort") do
      system = keep(system, Writer.abort(system.writer, "abort"))
      {SpecModel.step!(model, "WriterAbort"), system}
    else
      {model, system}
    end
  end

  defp writable(:sink_write, model, system) do
    case {SpecModel.enabled?(model, "SinkWrite"), system.writing} do
      {true, {sink, chunk}} ->
        send(sink, :go)
        system = %{system | writing: nil, sink_got: system.sink_got ++ [chunk]}
        {SpecModel.step!(model, "SinkWrite"), system}

      {false, _writing} ->
        {model, system}
    end
  end

  defp writable(:sink_error, model, system) do
    if SpecModel.enabled?(model, "SinkError") and SpecModel.get(model, "oq") == [] do
      SinkController.error(system.controller, "sink")
      {SpecModel.step!(model, "SinkError"), system}
    else
      {model, system}
    end
  end

  # The worker of the sink stays in its write after the stop: the test ends
  # the write, and the worker stops.
  defp writable(:stop_original, model, system) do
    {model, system} = stop(model, system, "OStops", :original)

    case {SpecModel.get(model, "o_up"), system.writing} do
      {false, {sink, _chunk}} ->
        send(sink, :go)
        {model, %{system | writing: nil}}

      _other ->
        {model, system}
    end
  end

  defp writable(:stop_new, model, system) do
    if SpecModel.get(model, "abort_st") == "pending",
      do: {model, system},
      else: stop(model, system, "NStops", :new)
  end

  # ---------------------------------------------------------------------------
  # Rest, and the comparison
  # ---------------------------------------------------------------------------

  defp settle(model, system) do
    await_rest(system.group)
    SpecModel.settle(model, @internal)
  end

  # The events of the run in the mailbox of the test. A look with no wait:
  # the processes are at rest.
  defp collect(system) do
    run = system.run

    receive do
      {:outcome, ref, outcome} when ref == system.read ->
        collect(%{system | read: nil, got: system.got ++ read_value(outcome)})

      {^run, :cancel, reason} ->
        collect(%{system | cancel: reason_name(reason)})

      {^run, :write, sink, chunk} ->
        collect(%{system | writing: {sink, chunk}})

      {^run, :end, reason} ->
        collect(%{system | ended: reason_name(reason)})
    after
      0 -> system
    end
  end

  defp read_value({:fulfilled, %{value: value, done: false}}), do: [value]
  defp read_value(_end), do: []

  defp reason_name("stop"), do: "cancel"
  defp reason_name("abort"), do: "abort"
  defp reason_name("close"), do: "close"
  defp reason_name(%Web.DOMException{name: "DataCloneError"}), do: "clone"

  defp assert_readable(model, system, command) do
    spec = SpecModel.to_map(model)
    context = "after #{inspect(command)}: #{inspect(spec)}"

    assert system.got == spec["got"], context
    assert system.cancel == spec["o_cancel"], context
    assert Process.alive?(system.original) == spec["o_up"], context
    assert Process.alive?(system.new) == spec["n_up"], context

    if spec["n_up"] do
      assert system.read != nil == spec["pulling"], context

      assert stream_end(system.new) == new_end(spec["n_why"]),
             "#{context}: #{inspect(stream_end(system.new))}"
    end

    if spec["o_up"] do
      {state, _data} = :sys.get_state(system.original)
      assert state == original_state(spec["o_state"]), "#{context}: #{state}"
      assert ReadableStream.__locked__(system.original) == spec["locked"], context
    end
  end

  defp assert_writable(model, system, command) do
    spec = SpecModel.to_map(model)
    context = "after #{inspect(command)}: #{inspect(spec)}"

    assert system.sink_got == spec["sink_got"], context
    # An error of the sink calls no callback.
    assert system.ended == if(spec["o_why"] == "error", do: "none", else: spec["o_why"]), context
    assert Process.alive?(system.original) == spec["o_up"], context
    assert Process.alive?(system.new) == spec["n_up"], context

    in_flight =
      case system.writing do
        {_sink, chunk} -> [chunk]
        nil -> []
      end

    if spec["o_up"] and spec["w_state"] in ["writable", "closing"],
      do: assert(in_flight == Enum.take(spec["oq"], 1), context)

    if spec["n_up"] do
      {state, _data} = :sys.get_state(system.new)
      assert state == new_state(spec["n_state"], spec["n_close"]), "#{context}: #{state}"

      # An erroring stream has no end yet.
      if state != :erroring do
        assert stream_end(system.new) == new_end(spec["n_why"]),
               "#{context}: #{inspect(stream_end(system.new))}"
      end
    end

    if spec["o_up"] do
      {state, _data} = :sys.get_state(system.original)
      assert state == writable_state(spec["w_state"]), "#{context}: #{state}"

      assert WritableStream.locked?(%WritableStream{controller_pid: system.original}) ==
               spec["locked"],
             context
    end
  end

  # The end of the new stream: its state, and the reason of an error.
  defp stream_end(pid) do
    case :sys.get_state(pid) do
      {:errored, data} -> {:errored, error_name(data.error_reason)}
      {state, _data} when state in [:closed] -> :closed
      _other -> :none
    end
  end

  defp error_name(%Web.DOMException{name: "DataCloneError"}), do: "clone"
  defp error_name(%Web.TypeError{message: @gone}), do: "gone"
  defp error_name("boom"), do: "error"
  defp error_name("sink"), do: "error"
  defp error_name("abort"), do: "abort"

  defp new_end(why) when why in ["none"], do: :none
  defp new_end(why) when why in ["done", "cancel", "closed"], do: :closed
  defp new_end(why), do: {:errored, why}

  # A readable stream with a close request is "closed": its reads take the
  # chunks of its queue first.
  defp original_state("closing"), do: :closed
  defp original_state(state), do: String.to_existing_atom(state)

  # A close request of the writer: the stream is "closing" until its writes
  # are complete.
  defp new_state("writable", true), do: :closing
  defp new_state(state, _close), do: String.to_existing_atom(state)

  defp writable_state(state), do: String.to_existing_atom(state)

  # The processes of the system are at rest when two looks at them see the
  # same processes, each one waiting, with the same number of reductions and
  # of messages: no process ran between the two looks. A process that waits
  # with messages has no message for its receive, for example the worker of
  # a sink in its write. The test process is not in the look.
  #
  # A process that stops is in the process list, with no information, until
  # it is gone: the system is not at rest. The look does not ask for the
  # monitors of a process: that request is a signal that the process
  # handles, thus its reductions change.
  defp await_rest(group), do: await_rest(group, nil)

  defp await_rest(group, previous) do
    current = look(group)

    unless current != nil and current == previous do
      :erlang.yield()
      await_rest(group, current)
    end
  end

  @at_rest [:group_leader, :status, :message_queue_len, :reductions]

  defp look(group) do
    test = self()

    Enum.reduce_while(Process.list(), %{}, fn
      ^test, snapshot ->
        {:cont, snapshot}

      pid, snapshot ->
        case Process.info(pid, @at_rest) do
          [group_leader: ^group, status: :waiting, message_queue_len: length, reductions: count] ->
            {:cont, Map.put(snapshot, pid, {count, length})}

          [{:group_leader, ^group} | _busy] ->
            {:halt, nil}

          nil ->
            {:halt, nil}

          _other ->
            {:cont, snapshot}
        end
    end)
  end
end
