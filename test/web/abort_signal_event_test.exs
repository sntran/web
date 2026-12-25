defmodule Web.AbortSignalEventTest do
  # A signal is an event target: the event `abort`, the event handler
  # `onabort`, and the signals of `AbortSignal.any/1` that depend on a
  # signal.
  use ExUnit.Case, async: true

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.Event
  alias Web.EventTarget
  alias Web.Internal.LazyStream
  alias Web.Test.LazyProcess
  alias Web.Test.Poll
  alias Web.Test.Signals
  alias Web.Test.StreamEngine

  defp listen(signal, name) do
    me = self()

    EventTarget.add_event_listener(signal, "abort", fn event ->
      send(
        me,
        {name, event.type, event.target, event.is_trusted, AbortSignal.reason(event.target)}
      )
    end)
  end

  defp names do
    receive do
      {name, "abort", _target, _trusted, _reason} -> [name | names()]
    after
      0 -> []
    end
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  test "an abort fires a trusted event abort at the signal before abort/2 returns" do
    controller = AbortController.new()
    signal = controller.signal
    assert listen(signal, :listener) == signal

    :ok = AbortController.abort(controller, :why)
    assert_received {:listener, "abort", ^signal, true, :why}
    assert LazyProcess.await_stop(signal) == :ok

    # A second abort fires no event.
    :ok = AbortController.abort(controller, :again)
    refute_received {:listener, _type, _target, _trusted, _reason}
  end

  test "onabort/2 sets and removes the event handler, in its place among the listeners" do
    controller = AbortController.new()
    signal = controller.signal
    me = self()
    handler = fn -> send(me, {:handler, "abort", nil, nil, nil}) end

    listen(signal, :first)
    assert AbortSignal.onabort(signal) == nil
    assert AbortSignal.onabort(signal, handler) == signal
    assert AbortSignal.onabort(signal) == handler
    listen(signal, :last)

    # A new handler keeps the place of the first one.
    handler = fn -> send(me, {:new_handler, "abort", nil, nil, nil}) end
    AbortSignal.onabort(signal, handler)
    assert AbortSignal.onabort(signal) == handler

    :ok = AbortController.abort(controller)
    assert names() == [:first, :new_handler, :last]
  end

  test "onabort/2 with nil removes the handler" do
    controller = AbortController.new()
    me = self()
    AbortSignal.onabort(controller.signal, fn -> send(me, :handler) end)
    AbortSignal.onabort(controller.signal, nil)

    :ok = AbortController.abort(controller)
    refute_received :handler
  end

  test "a signal with no process has no event handler" do
    signal = AbortSignal.abort()

    assert AbortSignal.onabort(signal, fn -> :ok end) == signal
    assert AbortSignal.onabort(signal) == nil
    assert listen(signal, :listener) == signal
    assert EventTarget.remove_event_listener(signal, "abort", fn -> :ok end) == signal
    assert {^signal, true} = EventTarget.dispatch_event(signal, Event.new("abort"))
  end

  test "dispatch_event/2 runs the listeners of the signal" do
    signal = AbortController.new().signal
    listen(signal, :listener)

    assert {^signal, true} = EventTarget.dispatch_event(signal, Event.new("abort"))
    # An event of dispatch_event/2 is not trusted.
    assert_received {:listener, "abort", ^signal, false, nil}
    refute AbortSignal.aborted?(signal)
  end

  test "during the event, the signal is aborted and gives its reason" do
    controller = AbortController.new()
    signal = controller.signal
    me = self()

    EventTarget.add_event_listener(signal, "abort", fn ->
      send(me, {
        AbortSignal.subscribe(signal),
        AbortSignal.aborted?(signal),
        AbortSignal.reason(signal),
        AbortSignal.__add_algorithm__(signal, {Kernel, :send, [me, :algorithm]}, me, make_ref()),
        GenServer.call(
          LazyProcess.whereis(signal),
          {:add_dependent, self(), make_ref(), 1}
        )
      })
    end)

    :ok = AbortController.abort(controller, :why)
    assert_received {{:error, :aborted}, true, :why, :aborted, {:aborted, :why}}
    refute_received :algorithm
  end

  test "the protocol removes a listener of a signal and of a target" do
    me = self()
    listener = fn -> send(me, :listener) end

    for object <- [AbortController.new().signal, EventTarget.new()] do
      object = EventTarget.add_event_listener(object, "x", listener)

      assert Web.EventTarget.Protocol.remove_event_listener(object, "x", listener, false) ==
               object

      assert {^object, true} = EventTarget.dispatch_event(object, Event.new("x"))
      refute_received :listener
    end
  end

  test "an abort algorithm runs before the event" do
    controller = AbortController.new()
    me = self()

    {:ok, _handle} =
      AbortSignal.__add_algorithm__(
        controller.signal,
        {Kernel, :send, [me, :algorithm]},
        me,
        make_ref()
      )

    listen(controller.signal, :listener)

    :ok = AbortController.abort(controller)
    assert_received :algorithm
    assert names() == [:listener]

    # A signal that aborted takes no algorithm.
    assert AbortSignal.__add_algorithm__(
             controller.signal,
             {Kernel, :send, [me, :x]},
             me,
             make_ref()
           ) ==
             :aborted

    assert AbortSignal.__add_algorithm__(
             AbortSignal.abort(),
             {Kernel, :send, [me, :x]},
             me,
             make_ref()
           ) ==
             :aborted
  end

  test "the process that aborts the signal stops: the signal stops" do
    controller = AbortController.new()
    signal = controller.signal

    EventTarget.add_event_listener(signal, "abort", fn -> Signals.kill_self() end)
    {pid, monitor} = spawn_monitor(fn -> AbortController.abort(controller, :why) end)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}

    assert LazyProcess.await_stop(signal) == :ok
    assert AbortSignal.reason(signal) == :why
  end

  # A writable stream whose controller signal has the listener `listener`.
  defp stream_with_listener(listener) do
    me = self()

    stream =
      Web.WritableStream.new(%{
        start: fn controller ->
          signal = Web.WritableStreamDefaultController.signal(controller)
          EventTarget.add_event_listener(signal, "abort", listener)
          send(me, {:signal, signal})
        end
      })

    assert_receive {:signal, signal}
    {stream, signal}
  end

  test "a public abort of a writable stream runs the listeners in the calling process" do
    me = self()
    {stream, signal} = stream_with_listener(fn -> send(me, {:listener, self()}) end)

    promise = Web.WritableStream.abort(stream, :why)
    # The listener ran before the abort returned.
    assert_received {:listener, ^me}
    assert AbortSignal.reason(signal) == :why
    assert Web.Promise.await(promise) == :ok
  end

  test "the process of a stream aborts its signal for an abort of the library, and a new process runs the listeners" do
    me = self()

    # The listener waits, then calls the stream. If the process of the
    # stream ran the listener, the stream could not answer.
    {stream, signal} =
      stream_with_listener(fn ->
        send(me, {:listener, self()})

        receive do
          {:call, pid} -> send(me, {:locked, StreamEngine.writer_locked?(pid)})
        end
      end)

    # A pipe with a signal that aborted aborts the stream.
    source = Web.ReadableStream.new()
    pipe = Web.ReadableStream.pipe_to(source, stream, signal: AbortSignal.abort(:why))
    assert_receive {:listener, listener}
    refute listener in [me, stream.controller_pid]
    assert AbortSignal.aborted?(signal)
    assert AbortSignal.reason(signal) == :why

    send(listener, {:call, stream.controller_pid})
    assert_receive {:locked, _locked}
    assert catch_exit(Web.Promise.await(pipe)) == :why

    # A controller whose signal has no process changes nothing.
    controller = %AbortController{signal: AbortSignal.abort()}
    monitor = AbortSignal.__signal_abort_later__(controller, :x)
    assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
    assert AbortSignal.__signal_abort__(controller, :x) == :ok
  end

  describe "AbortSignal.any/1" do
    test "the dependent signals abort before the listeners of the source run" do
      controller = AbortController.new()
      source = controller.signal
      first = AbortSignal.any([source])
      second = AbortSignal.any([first, source])
      me = self()

      EventTarget.add_event_listener(source, "abort", fn ->
        send(me, {:in_source, AbortSignal.aborted?(first), AbortSignal.aborted?(second)})
      end)

      listen(second, :second)
      listen(first, :first)
      listen(source, :source)

      :ok = AbortController.abort(controller, :why)
      assert_received {:in_source, true, true}
      assert names() == [:source, :first, :second]
      assert AbortSignal.reason(second) == :why
    end

    test "a dependent signal depends on the sources of a dependent signal" do
      controller = AbortController.new()
      first = AbortSignal.any([controller.signal, controller.signal])
      second = AbortSignal.any([first])
      assert AbortSignal.__sources__(second) == [controller.signal]

      # The processes start in the reverse sequence: the source keeps them
      # in the sequence in which the signals were made.
      listen(second, :second)
      listen(first, :first)

      assert Signals.dependents(controller.signal) ==
               Enum.map([first, second], &LazyProcess.whereis/1)
    end

    test "a reentrant abort of a second source does not abort the dependent signal again" do
      first = AbortController.new()
      second = AbortController.new()
      signal = AbortSignal.any([first.signal, second.signal])

      EventTarget.add_event_listener(first.signal, "abort", fn ->
        AbortController.abort(second, :second)
      end)

      listen(signal, :signal)
      :ok = AbortController.abort(first, :first)

      assert names() == [:signal]
      assert AbortSignal.reason(signal) == :first
    end

    # The process of a signal starts for a listener. A source that
    # aborted gives its answer to the start: the process stops, and the
    # listener is not added.
    test "a process of the signal that finds a source aborted at its start stops" do
      source = AbortController.new().signal
      _pid = Signals.fake_process(source, &fake_source(&1, {:aborted, :late}))
      signal = AbortSignal.any([source, AbortController.new().signal])

      listen(signal, :signal)
      assert LazyProcess.whereis(signal) == nil
      assert AbortSignal.subscribe(signal) == {:error, :aborted}
    end

    test "a process of a source that stops at the start of the process of the signal" do
      source = AbortController.new().signal
      pid = Signals.fake_process(source, &fake_source(&1, :stop))
      signal = AbortSignal.any([source, AbortController.new().signal])
      monitor = Signals.monitor(pid)

      # Nothing can tell the signal the abort of the source: the operation
      # ends as for an aborted signal.
      assert AbortSignal.subscribe(signal) == {:error, :aborted}
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
      assert LazyProcess.whereis(signal) == nil
    end

    test "a dependent signal that stopped before the abort of its source" do
      controller = AbortController.new()
      source = controller.signal
      dependent = AbortSignal.any([source])
      listen(dependent, :dependent)
      listen(source, :source)
      pid = LazyProcess.whereis(source)

      # The source gets the abort before the stop of the dependent signal:
      # it asks the dependent signal, which stopped, to abort. The source is
      # suspended: no message tells the test that a message is in its queue.
      # The messages of the abort are the message of the store and the
      # request of the aborter.
      :erlang.suspend_process(pid)
      aborter = spawn(fn -> AbortController.abort(controller) end)

      Poll.eventually(fn -> queue_length(pid) == 2 end,
        message: "the abort is not in the queue of the source"
      )

      Process.exit(LazyProcess.whereis(dependent), :kill)

      Poll.eventually(fn -> queue_length(pid) == 3 end,
        message: "the stop of the dependent signal is not in the queue of the source"
      )

      monitor = Signals.monitor(aborter)
      :erlang.resume_process(pid)

      assert_receive {:DOWN, ^monitor, :process, ^aborter, :normal}
      assert AbortSignal.aborted?(source)
    end
  end

  describe "AbortSignal.timeout/1" do
    # A test adds its listeners before this time ends.
    @time 200

    test "a new process runs the listeners, in the sequence of the end times" do
      test = self()
      longer = AbortSignal.timeout(1_000_000)
      [first, second] = for _ <- 1..2, do: AbortSignal.timeout(@time + 20)
      shorter = AbortSignal.timeout(@time)

      # The listeners are added in a different sequence.
      for {name, signal} <- [second: second, first: first, shorter: shorter, longer: longer] do
        EventTarget.add_event_listener(signal, "abort", fn ->
          send(test, {name, self(), AbortSignal.reason(signal).name})
        end)
      end

      for name <- [:shorter, :first, :second] do
        assert_receive {next, runner, "TimeoutError"}, 2_000
        assert next == name
        assert runner != test
      end

      refute AbortSignal.aborted?(longer)
    end

    test "a timeout waits until the listeners of the timeout before it returned" do
      test = self()
      [first, second] = for _ <- 1..2, do: AbortSignal.timeout(@time)

      EventTarget.add_event_listener(first, "abort", fn ->
        send(test, {:first, self()})

        receive do
          :continue -> :ok
        end
      end)

      EventTarget.add_event_listener(second, "abort", fn -> send(test, :second) end)
      server = server()

      # The time of the second timeout ended, and its listener waits.
      assert_receive {:first, runner}, 2_000
      Poll.eventually(fn -> ended_timeouts(server) == 1 end)
      refute_received :second

      send(runner, :continue)
      assert_receive :second, 2_000
      assert_down(server)
    end

    test "a timeout does not wait for a signal whose listener left" do
      test = self()
      listener = fn -> send(test, :first) end
      [first, second] = for _ <- 1..2, do: AbortSignal.timeout(@time)
      EventTarget.add_event_listener(first, "abort", listener)
      EventTarget.add_event_listener(second, "abort", fn -> send(test, :second) end)

      # The server gets the end of the times, and then the stop of the
      # process of the first signal.
      server = server()
      :ok = :sys.suspend(server)
      EventTarget.remove_event_listener(first, "abort", listener)
      assert LazyProcess.await_stop(first) == :ok
      Poll.eventually(fn -> queue_length(server) == 3 end)
      :ok = :sys.resume(server)

      assert_receive :second, 2_000
      refute_received :first
    end

    test "a signal can get a new process before the server knows the stop of the old one" do
      test = self()
      listener = fn -> send(test, :old) end
      signal = AbortSignal.timeout(@time)
      other = AbortSignal.timeout(1_000_000)
      for one <- [signal, other], do: EventTarget.add_event_listener(one, "abort", listener)

      server = server()
      :ok = :sys.suspend(server)
      EventTarget.remove_event_listener(signal, "abort", listener)
      assert LazyProcess.await_stop(signal) == :ok

      task =
        Task.async(fn ->
          EventTarget.add_event_listener(signal, "abort", fn -> send(test, :new) end)

          receive do
            :stop -> :ok
          end
        end)

      Poll.eventually(fn -> queue_length(server) == 2 end)
      :ok = :sys.resume(server)
      assert_receive :new, 2_000
      refute_received :old
      send(task.pid, :stop)
      Task.await(task)
    end

    test "the timers end in the sequence of their end times" do
      test = self()

      for {name, ms} <- [later: 30, first: 0, second: 0] do
        signal = AbortSignal.timeout(@time + ms)
        EventTarget.add_event_listener(signal, "abort", fn -> send(test, name) end)
      end

      assert_receive :first, 2_000
      assert_receive :second, 2_000
      refute_received :later
      assert_receive :later, 2_000
    end

    test "a timeout does not end before its time" do
      test = self()

      times = for ms <- [0, 1, 2, 3, 5, 8], do: @time + ms

      for ms <- times do
        start = System.monotonic_time()
        signal = AbortSignal.timeout(ms)

        EventTarget.add_event_listener(signal, "abort", fn ->
          send(test, {:ended, ms, System.monotonic_time() - start})
        end)
      end

      for ms <- times do
        assert_receive {:ended, ^ms, elapsed}, 2_000
        assert elapsed >= System.convert_time_unit(ms, :millisecond, :native)
      end
    end

    test "the server runs only while a signal with a listener waits" do
      listener = fn -> :ok end
      signal = AbortSignal.timeout(1_000_000)
      assert server() == nil

      servers =
        for _ <- 1..2 do
          EventTarget.add_event_listener(signal, "abort", listener)
          server = server()
          EventTarget.remove_event_listener(signal, "abort", listener)
          assert LazyProcess.await_stop(signal) == :ok
          assert_down(server)
          server
        end

      assert [_first, _second] = Enum.uniq(servers)
      refute AbortSignal.aborted?(signal)
    end

    test "a time of 0 gives a signal that is aborted" do
      signal = AbortSignal.timeout(0)
      Poll.eventually(fn -> AbortSignal.aborted?(signal) end)
      listen(signal, :late)
      assert LazyProcess.whereis(signal) == nil
      refute_received {:late, _type, _target, _trusted, _reason}
    end

    test "a listener writes to the group leader of the process that added it" do
      {:ok, device} = StringIO.open("")
      test = self()

      spawn(fn ->
        Process.group_leader(self(), device)
        signal = AbortSignal.timeout(@time)
        EventTarget.add_event_listener(signal, "abort", fn -> IO.write("in the listener") end)
        {:ok, subscription} = AbortSignal.subscribe(signal)
        {:error, :aborted, _reason} = AbortSignal.receive_abort(subscription, 2_000, true)
        send(test, {:aborted, LazyProcess.await_stop(signal)})
      end)

      assert_receive {:aborted, :ok}, 2_000
      assert StringIO.contents(device) == {"", "in the listener"}
    end

    test "the timeouts of a process do not wait for the timeouts of a different process" do
      test = self()

      {other, _signal} =
        spawn_with_result(fn ->
          signal = AbortSignal.timeout(@time)

          EventTarget.add_event_listener(signal, "abort", fn ->
            send(test, {:other, self()})

            receive do
              :continue -> :ok
            end
          end)
        end)

      assert_receive {:other, runner}, 2_000
      signal = AbortSignal.timeout(@time)
      EventTarget.add_event_listener(signal, "abort", fn -> send(test, :mine) end)
      assert_receive :mine, 2_000
      send(runner, :continue)
      Process.exit(other, :kill)
    end
  end

  # The server of the timeouts of this process.
  defp server, do: LazyStream.whereis({Web.Internal.AbortTimeouts, self()})

  # The count of the timeouts that ended, and whose listeners wait.
  defp ended_timeouts(server) do
    server
    |> :sys.get_state()
    |> Map.fetch!(:timeouts)
    |> :gb_trees.values()
    |> Enum.count(& &1.ended)
  end

  defp spawn_with_result(fun) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:result, fun.()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:result, result}
    {pid, result}
  end

  defp queue_length(pid) do
    {:message_queue_len, length} = Process.info(pid, :message_queue_len)
    length
  end

  # The answers of a process with the role of the process of a source.
  defp fake_source({:add_dependent, _pid, _key, _sequence}, reply), do: reply
end
