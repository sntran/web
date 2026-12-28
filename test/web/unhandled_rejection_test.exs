defmodule Web.UnhandledRejectionTest do
  # A rejected promise that no code handled: the library reports it when the
  # process of the promise stops, as the event `unhandledrejection` of the
  # HTML Standard. The specification is `tla/Promise.tla`.
  #
  # In each test, a process of the test is the owner of the promise. The
  # test stops the owner, and waits for the stop of the promise: a report
  # comes before that stop.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Web.Internal.EventLoop
  alias Web.Internal.PromiseCell
  alias Web.Promise
  alias Web.PromiseRejectionEvent
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController, as: Controller
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.ReportForwarder
  alias Web.Test.Signals

  setup do
    id = ReportForwarder.attach(self())
    on_exit(fn -> ReportForwarder.detach(id) end)
    :ok
  end

  # Starts an owner that runs `fun`, and sends the result to the test. The
  # owner then waits for `:stop`.
  defp start_owner(fun) do
    test = self()

    owner =
      spawn(fn ->
        send(test, {:made, fun.()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:made, result}
    {owner, result}
  end

  # Stops the owner, and returns when the promise stopped.
  defp stop_owner(owner, %Promise{pid: pid}) do
    ref = Signals.monitor(pid)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    :ok
  end

  # The promise settled: an inspect does not handle it.
  defp settled(promise) do
    case Promise.peek(promise) do
      :pending -> settled(promise)
      outcome -> outcome
    end
  end

  defp rejected(reason) do
    Promise.new(fn _resolve, reject -> reject.(reason) end)
  end

  describe "with no host" do
    test "a rejection that no code handled is reported when the owner stops" do
      reason = {:unhandled, make_ref()}
      {owner, promise} = start_owner(fn -> rejected(reason) end)
      assert settled(promise) == {:rejected, reason}

      log =
        capture_log(fn ->
          :ok = stop_owner(owner, promise)
          assert_received {:report, %PromiseRejectionEvent{reason: ^reason} = event, meta}
          assert event.promise == promise
          assert %PromiseRejectionEvent{type: "unhandledrejection", is_trusted: true} = event
          assert event.cancelable
          assert meta.crash_reason == {reason, []}
        end)

      assert log =~ "A promise rejected, and no code handled the rejection: " <> inspect(reason)
    end

    test "an exception has its message in the log" do
      reason = %RuntimeError{message: "rejected #{inspect(make_ref())}"}
      {owner, promise} = start_owner(fn -> rejected(reason) end)
      {:rejected, ^reason} = settled(promise)

      log =
        capture_log(fn ->
          :ok = stop_owner(owner, promise)
          assert_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
        end)

      assert log =~ "no code handled the rejection: (RuntimeError) " <> reason.message
    end

    test "an exception in an executor has its stacktrace in the log" do
      message = "raised #{inspect(make_ref())}"

      {owner, promise} =
        start_owner(fn -> Promise.new(fn _resolve, _reject -> raise message end) end)

      {:rejected, %RuntimeError{message: ^message} = reason} = settled(promise)

      log =
        capture_log(fn ->
          :ok = stop_owner(owner, promise)
          assert_received {:report, %PromiseRejectionEvent{reason: ^reason}, meta}
          assert {^reason, [{__MODULE__, _function, _arity, location} | _]} = meta.crash_reason
          assert location[:file] == ~c"test/web/unhandled_rejection_test.exs"
        end)

      assert log =~ "no code handled the rejection: (RuntimeError) " <> message
      assert log =~ "test/web/unhandled_rejection_test.exs:"
    end

    test "an await handles the promise, also after the rejection" do
      reason = {:awaited, make_ref()}

      {owner, promise} =
        start_owner(fn ->
          promise = rejected(reason)
          {:rejected, ^reason} = settled(promise)
          {:rejected, ^reason} = Promise.wait(promise)
          promise
        end)

      :ok = stop_owner(owner, promise)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end

    test "an await before the rejection handles the promise" do
      test = self()
      reason = {:waiter, make_ref()}
      {owner, {promise, _resolve, reject}} = start_owner(&Promise.with_resolvers/0)
      waiter = spawn(fn -> send(test, {:outcome, Promise.wait(promise)}) end)

      # The waiter waits, then the promise rejects.
      :ok = wait_for_waiter(waiter)
      reject.(reason)
      assert_receive {:outcome, {:rejected, ^reason}}

      :ok = stop_owner(owner, promise)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end

    test "a chained promise handles the promise" do
      reason = {:chained, make_ref()}

      {owner, {promise, chained}} =
        start_owner(fn ->
          promise = rejected(reason)
          chained = Promise.catch(promise, fn reason -> {:recovered, reason} end)
          {promise, chained}
        end)

      assert settled(chained) == {:fulfilled, {:recovered, reason}}
      :ok = stop_owner(owner, promise)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end

    # ECMAScript sets [[PromiseIsHandled]] in the call. The owner stops
    # directly after the call: the process of the new promise often did not
    # subscribe at that time.
    test "each chained promise and each combinator handles the promise in the call" do
      identity = & &1
      {pending, _resolve, _reject} = Promise.with_resolvers()

      for chain <- [
            &Promise.then(&1, identity),
            &Promise.then(&1, identity, identity),
            &Promise.catch(&1, identity),
            &Promise.finally(&1, fn -> :ok end),
            &Promise.finally(&1, nil),
            &Promise.all([pending, &1]),
            &Promise.all_settled([&1]),
            &Promise.any([pending, &1]),
            &Promise.race([&1, pending])
          ],
          _repeat <- 1..5 do
        reason = {:chained_at_once, make_ref()}
        test = self()

        spawn(fn ->
          promise = rejected(reason)
          {:rejected, ^reason} = settled(promise)
          send(test, {:made, promise, self()})
          receive do: (:chain -> chain.(promise))
        end)

        assert_receive {:made, %Promise{pid: pid}, owner}
        monitor = Signals.monitor(pid)
        send(owner, :chain)
        assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
        refute_received {:report, %PromiseRejectionEvent{promise: %{pid: ^pid}}, _meta}
      end
    end

    test "a combinator that does not wait for the promise handles it" do
      reason = {:raced, make_ref()}

      {owner, promise} =
        start_owner(fn ->
          promise = rejected(reason)
          {:rejected, ^reason} = settled(promise)
          :settled = Web.await(Promise.race([Promise.resolve(:settled), promise]))
          promise
        end)

      :ok = stop_owner(owner, promise)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end

    test "a pending promise, and a promise of reject/1, have no report" do
      reason = {:pending, make_ref()}

      {owner, {pending, data}} =
        start_owner(fn ->
          {pending, _resolve, _reject} = Promise.with_resolvers()
          {pending, Promise.reject(reason)}
        end)

      assert data.pid == nil
      :ok = stop_owner(owner, pending)
      refute_received {:report, %PromiseRejectionEvent{promise: ^pending}, _meta}
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end

    test "a rejection after the stop of the owner has no report" do
      test = self()
      reason = {:late, make_ref()}

      {owner, promise} =
        start_owner(fn ->
          Promise.detached(fn _resolve, reject ->
            send(test, {:executor, self()})

            receive do
              :reject -> reject.(reason)
            end
          end)
        end)

      assert_receive {:executor, executor}
      ref = Signals.monitor(promise.pid)
      owner_ref = Signals.monitor(owner)
      send(owner, :stop)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, _reason}

      # The executor of a detached promise continues after the owner.
      send(executor, :reject)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end

    # A process that gets only the settlement, such as the keeper of a
    # `Web.ExtendableEvent`, can stop the owner at once. The promise tells the
    # test first, and then the many other references: thus the owner stops
    # before the end of these messages. See the bug "tell_before_look" of
    # `tla/Promise.tla`.
    for kind <- [:promise, :cell] do
      test "a rejection has a report when a watcher then stops the owner at once (#{kind})" do
        reason = {:unhandled, make_ref()}
        {owner, {promise, reject}} = start_owner(fn -> rejectable(unquote(kind)) end)

        for _reference <- 1..100_000, do: send(promise.pid, {:subscribe, make_ref(), :settled})
        watch = Promise.__watch__(promise)
        ref = Signals.monitor(promise.pid)

        log =
          capture_log(fn ->
            reject.(reason)
            assert_receive {:web_promise, ^watch, :settled}, 5_000
            Process.exit(owner, :kill)
            assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
            assert_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
          end)

        assert log =~ "unhandled"
      end
    end

    defp rejectable(:promise) do
      {promise, _resolve, reject} = Promise.with_resolvers()
      {promise, reject}
    end

    # The process is the promise, as the process of a request of `fetch`.
    defp rejectable(:cell) do
      owner = self()

      pid =
        spawn(fn ->
          PromiseCell.start(owner, nil)
          cell_loop()
        end)

      {PromiseCell.promise(pid), &send(pid, {:settle, {:rejected, &1}})}
    end

    defp cell_loop do
      receive do
        {:settle, outcome} ->
          PromiseCell.settle(outcome)
          PromiseCell.linger()

        message ->
          PromiseCell.handle(message)
          cell_loop()
      end
    end

    test "the promise closed of a reader is marked as handled" do
      reason = {:stream_error, make_ref()}

      {owner, closed} =
        start_owner(fn ->
          test = self()
          stream = ReadableStream.new(%{start: fn c -> send(test, {:controller, c}) end})
          controller = receive(do: ({:controller, controller} -> controller))
          closed = stream |> ReadableStream.get_reader() |> Reader.closed()
          :ok = Controller.error(controller, reason)
          {:rejected, ^reason} = settled(closed)
          closed
        end)

      :ok = stop_owner(owner, closed)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end

    test "a promise of a process of the library has the same rules" do
      # The consumer of `to_array/1` is the promise: see
      # `Web.Internal.PromiseCell`.
      reason = {:iterator, make_ref()}

      to_array = fn ->
        [1, 2]
        |> Web.AsyncIterator.from()
        |> Web.AsyncIterator.map(fn _value -> throw(reason) end)
        |> Web.AsyncIterator.to_array()
      end

      {owner, promise} = start_owner(to_array)
      assert settled(promise) == {:rejected, reason}

      capture_log(fn ->
        :ok = stop_owner(owner, promise)
        assert_received {:report, %PromiseRejectionEvent{reason: ^reason} = event, _meta}
        assert event.promise == promise
      end)

      # An await after the rejection handles the promise.
      {owner, promise} =
        start_owner(fn ->
          promise = to_array.()
          {:rejected, ^reason} = settled(promise)
          {:rejected, ^reason} = Promise.wait(promise)
          promise
        end)

      :ok = stop_owner(owner, promise)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}

      # An await before the rejection handles the promise.
      test = self()

      {owner, {promise, controller}} =
        start_owner(fn ->
          owner = self()
          stream = ReadableStream.new(%{start: fn c -> send(owner, {:controller, c}) end})
          promise = stream |> Web.AsyncIterator.from() |> Web.AsyncIterator.to_array()
          {promise, receive(do: ({:controller, controller} -> controller))}
        end)

      waiter = spawn(fn -> send(test, {:outcome, Promise.wait(promise)}) end)
      :ok = wait_for_waiter(waiter)
      :ok = Controller.error(controller, reason)
      assert_receive {:outcome, {:rejected, ^reason}}

      :ok = stop_owner(owner, promise)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}

      # A combinator that does not wait for the promise handles it.
      {owner, promise} =
        start_owner(fn ->
          promise = to_array.()
          {:rejected, ^reason} = settled(promise)
          :settled = Web.await(Promise.race([Promise.resolve(:settled), promise]))
          promise
        end)

      :ok = stop_owner(owner, promise)
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end
  end

  describe "with a host" do
    # The test process is the event loop. The report is a task: the task
    # fires the event with the function of the host, for the global object
    # of the owner.
    test "the report is a task that fires unhandledrejection" do
      test = self()
      reason = {:host, make_ref()}
      {:ok, group_leader} = StringIO.open("")

      fire = fn event ->
        send(test, {:fired, self(), event, EventLoop.host(), Process.group_leader()})
        true
      end

      {owner, promise} =
        start_owner(fn ->
          true = Process.group_leader(self(), group_leader)
          :ok = EventLoop.enter(test, fire)
          rejected(reason)
        end)

      {:rejected, ^reason} = settled(promise)
      :ok = stop_owner(owner, promise)

      assert_receive {:web_task, task}
      refute_received {:fired, _pid, _event, _host, _group_leader}
      ref = EventLoop.run(task)
      assert_receive {:web_task_done, ^ref, 0}

      assert_received {:fired, pid, %PromiseRejectionEvent{reason: ^reason} = event,
                       {^test, ^fire}, ^group_leader}

      assert pid not in [test, owner, promise.pid]
      assert event.promise == promise
      refute_received {:report, %PromiseRejectionEvent{reason: ^reason}, _meta}
    end
  end

  describe "with no event loop" do
    # Web.Promise.new/1 and Web.await/1 send the messages of the protocol
    # of the promise, and no other: no message to Logger, to an event loop,
    # or to a different process. The trace sees each message that the
    # caller and its new processes send, and each process that they start.
    test "a promise has no other message and no other process" do
      test = self()

      caller =
        spawn(fn ->
          receive do
            :go -> :ok
          end

          promise = Promise.new(fn resolve, _reject -> resolve.(:value) end)
          send(test, {:value, Web.await(promise), promise})

          receive do
            :stop -> :ok
          end
        end)

      1 = :erlang.trace(caller, true, [:send, :procs, :set_on_spawn])
      send(caller, :go)
      assert_receive {:value, :value, promise}

      ref = Signals.monitor(promise.pid)
      send(caller, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}

      # Each trace message of the processes is in the mailbox.
      delivered = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^delivered}
      events = trace_events([])
      spawned = for {:trace, _pid, :spawn, child, _mfa} <- events, do: child
      sent = for {:trace, from, :send, message, to} <- events, to != test, do: {from, to, message}

      # The cell of the promise, and its executor.
      assert [cell, executor] = spawned
      assert cell == promise.pid

      # The executor and the caller send at the same time.
      assert [_one, _two, _three] = sent

      assert {^executor, ^cell, {:settle, _token, {:fulfilled, :value}}} =
               List.keyfind(sent, executor, 0)

      # An await asks for the stack of a rejection also.
      assert {^caller, ^cell, {:subscribe, subscription, :stack}} = List.keyfind(sent, caller, 0)
      # The reply goes to the alias of the subscription of the caller. A
      # fulfilled outcome has no stack.
      assert {^cell, ^subscription, {:web_promise, ^subscription, {:fulfilled, :value}, nil}} =
               List.keyfind(sent, cell, 0)
    end
  end

  defp trace_events(events) do
    receive do
      {:trace, _pid, _kind, _info} = event -> trace_events([event | events])
      {:trace, _pid, _kind, _info, _extra} = event -> trace_events([event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  # The waiter is in the receive of `Promise.wait/1`, with its subscription.
  defp wait_for_waiter(waiter) do
    case Process.info(waiter, [:current_function, :status, :message_queue_len]) do
      [current_function: {Promise, :wait, 1}, status: :waiting, message_queue_len: 0] -> :ok
      _other -> wait_for_waiter(waiter)
    end
  end
end
