defmodule Web.Internal.AbortStoreTest do
  # The state of the signals of the controllers, and the store that changes
  # it. See `tla/AbortSignal.tla` and `tla/AbortOrder.tla`. Some tests stop
  # the store: thus this module does not run at the same time as others.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.DOMException
  alias Web.EventTarget
  alias Web.Internal.AbortStore
  alias Web.Request
  alias Web.Test.Poll

  @abort_error DOMException.abort_error()

  # The state of the signal, from each function that reads it.
  defp read(signal) do
    thrown =
      try do
        AbortSignal.throw_if_aborted(signal)
      catch
        :error, reason -> reason
      end

    checked =
      try do
        AbortSignal.check!(signal)
      catch
        {:abort, reason} -> reason
      end

    aborted? = AbortSignal.aborted?(signal)
    assert AbortSignal.__aborted_here__(signal) in [aborted?, :unknown]
    {aborted?, AbortSignal.reason(signal), thrown, checked}
  end

  defp state(reason), do: {true, reason, reason, reason}
  @open {false, nil, :ok, :ok}

  # The step of the store for the abort of the controller, in the test
  # process, when the order of the last abort is `last`. Returns the order.
  defp abort_after(%{signal: %{ref: flag}, key: key}, last) do
    request = {:abort, flag, key, @abort_error, self()}
    state = %{timer: nil, last: last}
    {:reply, {:ok, nil}, state} = AbortStore.handle_call(request, {self(), make_ref()}, state)
    state.last
  end

  # Runs `fun` while the application has no store.
  defp without_store(fun) do
    :ok = Supervisor.terminate_child(Web.Supervisor, AbortStore)

    try do
      fun.()
    after
      {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, AbortStore)
    end
  end

  describe "an abort" do
    test "changes the state of the signal for each copy, one time" do
      controller = AbortController.new()
      signal = controller.signal
      copies = [signal, Request.new("https://example.com/", signal: signal).signal]
      for copy <- copies, do: assert(read(copy) == @open)

      assert AbortController.abort(controller, :first) == :ok
      assert AbortController.abort(controller, :second) == :ok
      for copy <- copies, do: assert(read(copy) == state(:first))
      assert Task.await(Task.async(fn -> read(signal) end)) == state(:first)
    end

    test "needs the key of the controller" do
      %{signal: %{ref: flag} = signal, key: key} = controller = AbortController.new()

      for wrong <- [nil, key + 1],
          do: assert(AbortStore.abort(flag, wrong, :x, self()) == :already)

      assert read(signal) == @open
      without_store(fn -> assert AbortStore.abort(flag, nil, :x, self()) == :already end)
      assert read(signal) == @open

      # A process that has only the signal can make a controller with no key.
      assert AbortController.abort(%{controller | key: nil}, :x) == :ok
      assert read(signal) == @open
      assert AbortStore.abort(flag, key, :x, self()) == {:ok, nil}
      assert read(signal) == state(:x)
    end

    test "gives the process of the signal" do
      %{signal: signal, key: key} = AbortController.new()
      {:ok, subscription} = AbortSignal.subscribe(signal)
      assert AbortStore.abort(signal.ref, key, :x, self()) == {:ok, subscription.pid}
      # The message of the store tells the process the abort: the aborter did
      # not ask for the steps yet.
      assert AbortSignal.receive_abort(subscription, 1_000, true) == {:error, :aborted, :x}
    end

    test "has an order after the order of each abort before it" do
      flags =
        for index <- 1..50 do
          %{signal: signal, key: key} = AbortController.new()
          {:ok, nil} = AbortStore.abort(signal.ref, key, index, self())
          signal.ref
        end

      orders = for flag <- flags, do: elem(AbortStore.entry(flag), 0)
      assert orders == Enum.uniq(Enum.sort(orders))
    end

    # The clock can give the same time two times. The test runs the step of
    # the store with a last order that the clock does not have yet.
    test "has a new order also when the clock did not change" do
      last = System.monotonic_time() + System.convert_time_unit(60, :second, :native)

      orders =
        for _abort <- 1..3, reduce: [last] do
          [last | _] = orders ->
            controller = AbortController.new()
            next = abort_after(controller, last)
            assert AbortStore.entry(controller.signal.ref) == {next, @abort_error}
            [next | orders]
        end

      assert Enum.reverse(orders) == Enum.to_list(last..(last + 3))
    end

    test "of a flag that no process of the node has is a row of the store" do
      flag = make_ref()
      assert AbortStore.entry(flag) == nil
      assert AbortStore.abort(flag, 1, @abort_error, self()) == {:ok, nil}
      assert {order, @abort_error} = AbortStore.entry(flag)
      assert is_integer(order)
      assert AbortStore.abort(flag, 1, :again, self()) == :already
      without_store(fn -> assert AbortStore.abort(make_ref(), 1, :x, self()) == :already end)
    end
  end

  describe "with no store" do
    test "an abort has the default reason, and runs the listeners" do
      test = self()

      without_store(fn ->
        controller = AbortController.new()
        signal = controller.signal

        EventTarget.add_event_listener(signal, "abort", fn ->
          send(test, {:event, AbortSignal.reason(signal)})
        end)

        assert read(signal) == @open
        assert AbortController.abort(controller, :not_kept) == :ok
        assert_received {:event, @abort_error}
        assert AbortController.abort(controller, :again) == :ok
        assert read(signal) == state(@abort_error)
      end)
    end

    test "a stored reason is the default reason" do
      controller = AbortController.new()
      assert AbortController.abort(controller, :lost) == :ok
      without_store(fn -> assert read(controller.signal) == state(@abort_error) end)
      # The new store does not have the row.
      assert read(controller.signal) == state(@abort_error)
    end
  end

  # The store stopped in the abort, after its claim or after its write: the
  # first place of the flag has the status, and the values 1 and 2 are
  # "claimed" and "aborted with the default reason". The process of the
  # signal did not get the message of the store.
  test "an abort whose store stopped reaches the listeners one time" do
    test = self()

    for status <- [1, 2] do
      controller = AbortController.new()
      signal = controller.signal

      EventTarget.add_event_listener(signal, "abort", fn ->
        send(test, {:event, AbortSignal.reason(signal)})
      end)

      without_store(fn ->
        :atomics.put(signal.ref, 1, status)
        for _time <- 1..2, do: assert(AbortController.abort(controller, :x) == :ok)
        assert_received {:event, @abort_error}
        refute_received {:event, _reason}
      end)
    end
  end

  # The first place of the flag has the status, and the value 1 is "claimed".
  test "a claim that stays gets the default reason" do
    for run <- [& &1.(), &without_store/1] do
      controller = AbortController.new()
      :atomics.put(controller.signal.ref, 1, 1)
      run.(fn -> assert read(controller.signal) == state(@abort_error) end)
      assert AbortController.abort(controller, :late) == :ok
      assert read(controller.signal) == state(@abort_error)
    end
  end

  test "a message or a request that the store does not know changes nothing" do
    store = Process.whereis(AbortStore)
    before = :sys.get_state(store)
    send(store, {:sweep, make_ref()})
    send(store, :unknown)
    GenServer.cast(store, :unknown)
    assert GenServer.call(store, {:abort, :no_flag, 1, :x, self()}) == :denied
    assert GenServer.call(store, :unknown) == :denied
    assert %{last: last} = :sys.get_state(store)
    assert last == before.last
  end

  describe "a signal of any/1" do
    property "has the reason of the source that aborted first" do
      check all(
              count <- integer(2..5),
              aborts <- list_of(integer(0..(count - 1)), min_length: 1, max_length: 6),
              listener? <- boolean(),
              timeout? <- boolean()
            ) do
        controllers = for _ <- 1..count, do: AbortController.new()
        ended = if timeout?, do: [AbortSignal.timeout(60_000)], else: []
        signal = AbortSignal.any(Enum.map(controllers, & &1.signal) ++ ended)
        test = self()

        if listener? do
          EventTarget.add_event_listener(signal, "abort", fn ->
            send(test, {:event, AbortSignal.reason(signal)})
          end)
        end

        assert read(signal) == @open

        for index <- aborts do
          :ok = AbortController.abort(Enum.at(controllers, index), index)
          assert read(signal) == state(hd(aborts))
          assert AbortSignal.__abort_reason__(signal, :given) == hd(aborts)
        end

        if listener? do
          first = hd(aborts)
          assert_received {:event, ^first}
          refute_received {:event, _reason}
        end
      end
    end

    # The end time of a timeout can be before or after the order of an abort.
    test "compares the end time of a timeout with the abort of a controller" do
      for ms <- [0, 1, 2] do
        controller = AbortController.new()
        timeout = AbortSignal.timeout(ms)
        signal = AbortSignal.any([controller.signal, timeout])
        :ok = AbortController.abort(controller, :controller)
        {order, :controller} = AbortStore.entry(controller.signal.ref)
        Poll.eventually(fn -> AbortSignal.aborted?(timeout) end)

        {:timeout, end_time, _number, _maker} = timeout.kind
        ended = System.convert_time_unit(end_time, :millisecond, :native)
        first = if ended <= order, do: DOMException.timeout_error(), else: :controller
        assert read(signal) == state(first)
      end
    end

    # After many aborts at one time, the order of an abort can be later than
    # the clock. A timeout that ends between them has its abort first: also
    # a read before its end gives its reason, as each later read does.
    test "compares the end time of a timeout with an order that is later than the clock" do
      controller = AbortController.new()
      timeout = AbortSignal.timeout(30_000)
      signal = AbortSignal.any([controller.signal, timeout])
      later = AbortSignal.any([controller.signal, AbortSignal.timeout(90_000)])
      minute = System.convert_time_unit(60, :second, :native)
      _order = abort_after(controller, System.monotonic_time() + minute)

      assert read(signal) == state(DOMException.timeout_error())
      assert read(later) == state(@abort_error)
    end

    # The readers read while other processes abort the sources. Each reader
    # sees one reason only, and all the readers see the same one.
    test "gives one reason to all the readers while its sources abort" do
      for _round <- 1..100 do
        controllers = for _ <- 1..3, do: AbortController.new()
        signal = AbortSignal.any(Enum.map(controllers, & &1.signal))
        readers = for _ <- 1..3, do: Task.async(fn -> first_reasons(signal, 5) end)

        for {controller, index} <- Enum.with_index(controllers) do
          Task.async(fn -> AbortController.abort(controller, index) end)
        end
        |> Task.await_many()

        reasons = readers |> Task.await_many() |> List.flatten()
        assert [_one] = Enum.uniq(reasons)
      end
    end
  end

  # The first `count` reasons that this process reads.
  defp first_reasons(_signal, 0), do: []

  defp first_reasons(signal, count) do
    case AbortSignal.reason(signal) do
      nil -> first_reasons(signal, count)
      reason -> [reason | first_reasons(signal, count - 1)]
    end
  end

  describe "a signal of a different node" do
    @describetag :cluster

    # An agent on the node keeps the value of `apply(module, function, args)`.
    defp remote(node, module, function, args) do
      {:ok, keeper} = :erpc.call(node, Agent, :start, [module, function, args])
      {keeper, :erpc.call(node, Agent, :get, [keeper, Function, :identity, []])}
    end

    test "has its state on its node" do
      {peer, node} = Web.TestCluster.start_peer()
      {_keeper, controller} = remote(node, AbortController, :new, [])
      {_keeper, timeout} = remote(node, AbortSignal, :timeout, [100])
      {_keeper, open} = remote(node, AbortController, :new, [])
      any = AbortSignal.any([controller.signal, AbortController.new().signal])
      any_timeout = AbortSignal.any([AbortController.new().signal, timeout])
      signals = [controller.signal, any]

      assert AbortSignal.__aborted_here__(any) == :unknown
      assert AbortSignal.__abort_reason__(any, :given) == :given
      assert AbortSignal.__abort_reason__(any_timeout, :given) == :given
      for signal <- signals, do: assert(read(signal) == @open)
      {:ok, subscription} = AbortSignal.subscribe(controller.signal)
      {:ok, timeout_subscription} = AbortSignal.subscribe(any_timeout)

      assert AbortController.abort(controller, :here) == :ok
      for signal <- signals, do: assert(read(signal) == state(:here))
      assert AbortSignal.receive_abort(subscription, 1_000, true) == {:error, :aborted, :here}

      assert {:error, :aborted, %DOMException{name: "TimeoutError"}} =
               AbortSignal.receive_abort(timeout_subscription, 2_000, true)

      assert %DOMException{name: "TimeoutError"} = AbortSignal.reason(any_timeout)

      # An abort of a signal of this node on the other node.
      controller = AbortController.new()
      assert :erpc.call(node, AbortController, :abort, [controller, :there]) == :ok
      assert read(controller.signal) == state(:there)

      # With no node, nothing can abort the signal.
      assert read(open.signal) == @open
      :ok = :peer.stop(peer)
      assert AbortController.abort(open, :late) == :ok
      assert read(open.signal) == state(@abort_error)
      assert AbortSignal.subscribe(open.signal) == {:error, :aborted}
    end

    test "can abort when only this node has a copy" do
      {_peer, node} = Web.TestCluster.start_peer()
      {keeper, controller} = remote(node, AbortController, :new, [])
      :ok = :erpc.call(node, Agent, :stop, [keeper])

      Poll.eventually(fn ->
        :erpc.call(node, :erlang, :garbage_collect, [])
        :erpc.call(node, AbortStore, :entry, [controller.signal.ref]) == nil
      end)

      assert read(controller.signal) == @open
      {:ok, subscription} = AbortSignal.subscribe(controller.signal)
      assert AbortController.abort(controller, :why) == :ok
      assert AbortSignal.receive_abort(subscription, 1_000, true) == {:error, :aborted, :why}
      assert read(controller.signal) == state(:why)
    end
  end
end
