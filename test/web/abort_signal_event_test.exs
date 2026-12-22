defmodule Web.AbortSignalEventTest do
  # A signal is an event target: the event `abort`, the event handler
  # `onabort`, and the signals of `AbortSignal.any/1` that depend on a
  # signal.
  use ExUnit.Case, async: true

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.Event
  alias Web.EventTarget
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

    # A second abort fires no event, and the process of the signal stops.
    :ok = AbortController.abort(controller, :again)
    refute_received {:listener, _type, _target, _trusted, _reason}
    assert_down(signal.pid)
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
        GenServer.call(signal.pid, {:add_dependent, AbortController.new().signal, make_ref()})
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

    assert_down(signal.pid)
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
    assert AbortSignal.__signal_abort_later__(controller, :x) == :ok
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
      assert {_sequence, [source]} = second.lazy
      assert source == controller.signal

      # The processes start in the reverse sequence: the source keeps them
      # in the sequence in which the signals were made.
      listen(second, :second)
      listen(first, :first)

      assert Signals.dependents(controller.signal.pid) |> Enum.map(& &1.ref) ==
               [first.ref, second.ref]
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

    # The process of a lazy signal starts for a listener. A source that
    # aborted gives its answer to the start: the process stops, and the
    # listener is not added.
    test "a process of the signal that finds a source aborted at its start stops" do
      source = %AbortSignal{pid: spawn_link(fn -> fake_source({:aborted, :late}) end)}
      signal = AbortSignal.any([source, AbortController.new().signal])

      listen(signal, :signal)
      assert AbortSignal.__listener_pid__(signal) == nil
      assert AbortSignal.subscribe(signal) == {:error, :aborted}
    end

    test "a source that stops at the start of the process of the signal aborts the signal" do
      source = %AbortSignal{pid: spawn(fn -> fake_source(:stop) end), ref: make_ref()}
      signal = AbortSignal.any([source, AbortController.new().signal])
      # The source stops on the call of the process of the signal, not on a
      # signal of the test.
      monitor = Signals.monitor(source.pid)

      listen(signal, :signal)
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
      assert AbortSignal.__listener_pid__(signal) == nil
      assert AbortSignal.aborted?(signal)
      assert %Web.DOMException{name: "AbortError"} = AbortSignal.reason(signal)
    end

    test "a dependent signal that stopped before the abort of its source" do
      controller = AbortController.new()
      source = controller.signal
      dependent = AbortSignal.any([source])
      listen(dependent, :dependent)
      listen(source, :source)

      # The source gets the abort before the stop of the dependent signal:
      # it asks the dependent signal, which stopped, to abort. The source is
      # suspended: no message tells the test that a message is in its queue.
      :erlang.suspend_process(source.pid)
      aborter = spawn(fn -> AbortController.abort(controller) end)

      Poll.eventually(fn -> queue_length(source.pid) == 1 end,
        message: "the abort is not in the queue of the source"
      )

      Process.exit(AbortSignal.__listener_pid__(dependent), :kill)

      Poll.eventually(fn -> queue_length(source.pid) == 2 end,
        message: "the stop of the dependent signal is not in the queue of the source"
      )

      monitor = Signals.monitor(aborter)
      :erlang.resume_process(source.pid)

      assert_receive {:DOWN, ^monitor, :process, ^aborter, :normal}
      assert AbortSignal.aborted?(source)
    end

    test "a source whose process stopped gives an aborted signal" do
      source = %AbortSignal{pid: spawn(fn -> :ok end), ref: make_ref()}
      monitor = Process.monitor(source.pid)
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
      signal = AbortSignal.any([AbortController.new().signal, source])

      assert signal.aborted
      assert %Web.DOMException{name: "AbortError"} = signal.reason
    end
  end

  describe "AbortSignal.timeout/1" do
    # The times of these timeouts are long: the test sends the message of a
    # timer to the server of the timeouts itself. Thus no time limit is in
    # the test.
    test "a new process runs the listeners, in the sequence of the end times" do
      test = self()
      first = AbortSignal.timeout(1_000_000)
      second = AbortSignal.timeout(1_000_000)
      longer = AbortSignal.timeout(2_000_000)
      shorter = AbortSignal.timeout(500_000)

      for {name, signal} <- [first: first, second: second, shorter: shorter] do
        EventTarget.add_event_listener(signal, "abort", fn ->
          send(test, {name, self()})
        end)
      end

      # A timeout that started later, with an earlier end time, does not
      # wait for the earlier timeouts.
      end_timeout(shorter)
      assert_receive {:shorter, _runner}

      # The time of the second timeout ended, but the first timeout with
      # the same time did not abort yet: the second one waits for it.
      end_timeout(second)
      refute AbortSignal.aborted?(second)

      end_timeout(first)
      assert_receive {:first, first_runner}
      assert_receive {:second, second_runner}
      refute first_runner in [test, first.pid]
      refute second_runner in [test, second.pid]
      assert AbortSignal.reason(first).name == "TimeoutError"
      refute AbortSignal.aborted?(longer)
      Process.exit(longer.pid, :kill)
    end

    test "a timeout waits until the listeners of the timeout before it returned" do
      test = self()
      first = AbortSignal.timeout(1_000_000)
      second = AbortSignal.timeout(1_000_000)

      EventTarget.add_event_listener(first, "abort", fn ->
        send(test, {:first, self()})

        receive do
          :continue -> :ok
        end
      end)

      EventTarget.add_event_listener(second, "abort", fn -> send(test, :second) end)

      end_timeout(first)
      assert_receive {:first, runner}
      end_timeout(second)
      refute_received :second
      refute AbortSignal.aborted?(second)

      send(runner, :continue)
      assert_receive :second
    end

    test "a timeout does not wait for a signal that stopped with no abort" do
      test = self()
      first = AbortSignal.timeout(1_000_000)
      second = AbortSignal.timeout(1_000_000)
      EventTarget.add_event_listener(second, "abort", fn -> send(test, :second) end)

      end_timeout(second)
      refute_received :second
      Process.exit(first.pid, :kill)
      assert_receive :second
    end

    test "the timers end in the sequence of their end times" do
      test = self()

      for {name, ms} <- [later: 20, first: 0, second: 0] do
        signal = AbortSignal.timeout(ms)
        EventTarget.add_event_listener(signal, "abort", fn -> send(test, name) end)
      end

      assert_receive :first
      assert_receive :second
      refute_received :later
      assert_receive :later
    end

    test "a timeout does not end before its time" do
      test = self()

      for ms <- [0, 1, 2, 3, 5, 8] do
        start = System.monotonic_time()
        signal = AbortSignal.timeout(ms)

        EventTarget.add_event_listener(signal, "abort", fn ->
          send(test, {:ended, ms, System.monotonic_time() - start})
        end)
      end

      for ms <- [0, 1, 2, 3, 5, 8] do
        assert_receive {:ended, ^ms, elapsed}
        assert elapsed >= System.convert_time_unit(ms, :millisecond, :native)
      end
    end

    test "the server stops with no timeout, and the next timeout starts a new one" do
      signal = AbortSignal.timeout(0)
      server = server()
      assert_down(server)
      assert AbortSignal.aborted?(signal)

      signal = AbortSignal.timeout(0)
      assert server() != server
      assert_down(server())
      assert AbortSignal.aborted?(signal)
    end

    test "the timeouts of a process do not wait for the timeouts of a different process" do
      test = self()

      {other, _signal} =
        spawn_with_result(fn ->
          signal = AbortSignal.timeout(0)

          EventTarget.add_event_listener(signal, "abort", fn ->
            send(test, {:other, self()})

            receive do
              :continue -> :ok
            end
          end)
        end)

      assert_receive {:other, runner}
      signal = AbortSignal.timeout(0)
      EventTarget.add_event_listener(signal, "abort", fn -> send(test, :mine) end)
      assert_receive :mine
      send(runner, :continue)
      Process.exit(other, :kill)
    end
  end

  defp server, do: Process.get({Web.Internal.AbortTimeouts, :server})

  # The time of the timeout of the signal ended: the test sends the message
  # of its timer to the server, and waits until the server handled it.
  defp end_timeout(signal) do
    server = server()

    {_key, timeout} =
      server
      |> :sys.get_state()
      |> Map.fetch!(:timeouts)
      |> :gb_trees.to_list()
      |> Enum.find(fn {_key, timeout} -> timeout.controller.signal.pid == signal.pid end)

    send(server, {:timeout, timeout.timer, :end})
    _state = :sys.get_state(server)
    :ok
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

  # A process with the role of the process of a source signal.
  defp fake_source(add_dependent_reply) do
    receive do
      {:"$gen_call", from, :subscribe} ->
        GenServer.reply(from, {:ok, make_ref()})
        fake_source(add_dependent_reply)

      {:"$gen_cast", {:unsubscribe, _pid, _token}} ->
        fake_source(add_dependent_reply)

      {:"$gen_call", _from, {:add_dependent, _signal, _key, _sequence}}
      when add_dependent_reply == :stop ->
        exit(:normal)

      {:"$gen_call", from, {:add_dependent, _signal, _key, _sequence}} ->
        GenServer.reply(from, add_dependent_reply)
        fake_source(add_dependent_reply)
    end
  end
end
