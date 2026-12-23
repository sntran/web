defmodule Web.Internal.SignalFlagTest do
  # The source of the signal of a request that the plug `Web` serves: a flag
  # and a signal with a process for the first use that needs one. See
  # `tla/SignalFlag.tla`. The tests of the plug are in
  # `test/web/server_plug_test.exs`.
  use ExUnit.Case, async: true

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.AsyncContext
  alias Web.DOMException
  alias Web.EventTarget
  alias Web.Internal.SignalFlag
  alias Web.LockManager
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader
  alias Web.Request
  alias Web.Test.Poll

  # The owner of a flag. It tells the test each question that it answers.
  defp start_owner do
    test = self()
    flag = SignalFlag.new()
    owner = spawn_link(fn -> own(flag, SignalFlag.owner(flag), test) end)
    %{owner: owner, source: SignalFlag.source(owner, flag)}
  end

  defp own(flag, state, test) do
    receive do
      {^flag, :signal, reply} ->
        state = SignalFlag.answer(state, reply, true)
        send(test, {:asked, state.controller.signal})
        own(flag, state, test)

      {:abort, from} ->
        :ok = SignalFlag.set(state)
        if state.controller, do: AbortController.abort(state.controller)
        send(from, :aborted)
        closed(flag, state)

      :close ->
        closed(flag, state)
    end
  end

  # No abort can come after this time.
  defp closed(flag, state) do
    receive do
      {^flag, :signal, reply} -> closed(flag, SignalFlag.answer(state, reply, false))
      :stop -> :ok
    end
  end

  defp abort(%{owner: owner}) do
    send(owner, {:abort, self()})
    assert_receive :aborted
  end

  defp stop(%{owner: owner}) do
    ref = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}
  end

  defp request_signal(source), do: Request.new("https://example.com/", signal: source).signal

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
    assert AbortSignal.__aborted_here__(signal) == aborted?
    {aborted?, AbortSignal.reason(signal), thrown, checked}
  end

  @open {false, nil, :ok, :ok}
  @abort_error DOMException.abort_error()
  @aborted {true, @abort_error, @abort_error, @abort_error}

  describe "a read" do
    test "asks the owner nothing, and gives the state also after the stop of the owner" do
      for {end_of_exchange, state} <- [{:abort, @aborted}, {:close, @open}] do
        flag = start_owner()
        signal = request_signal(flag.source)
        assert {read(signal), read(flag.source)} == {@open, @open}

        if end_of_exchange == :abort, do: abort(flag), else: send(flag.owner, :close)
        assert {read(signal), read(flag.source)} == {state, state}
        stop(flag)
        assert {read(signal), read(flag.source)} == {state, state}
        refute_received {:asked, _signal}
      end
    end

    test "of a signal that depends on the signal of the request gives the same state" do
      flag = start_owner()
      signal = request_signal(flag.source)
      dependent = [request_signal(signal), AbortSignal.any([signal])]
      assert Enum.map(dependent, &read/1) == [@open, @open]
      abort(flag)
      dependent = [request_signal(signal), AbortSignal.any([signal]) | dependent]
      assert Enum.map(dependent, &read/1) == List.duplicate(@aborted, 4)
      refute_received {:asked, _signal}
    end
  end

  describe "a subscription" do
    test "gets one signal with a process, and its abort" do
      flag = start_owner()
      signal = request_signal(flag.source)

      subscriptions =
        for _index <- 1..2 do
          assert {:ok, %{type: :abort_signal, pid: pid} = subscription} =
                   AbortSignal.subscribe(signal)

          assert_receive {:asked, %AbortSignal{pid: ^pid}}
          assert AbortSignal.receive_abort(subscription, 0, true) == :ok
          {pid, subscription}
        end

      assert [{pid, first}, {pid, _second}] = subscriptions
      abort(flag)
      assert AbortSignal.receive_abort(first, 1_000, true) == {:error, :aborted, @abort_error}
    end

    test "after the abort is refused, and never gets an abort after a complete exchange" do
      for stop? <- [false, true] do
        flag = start_owner()
        abort(flag)
        if stop?, do: stop(flag)
        assert AbortSignal.subscribe(request_signal(flag.source)) == {:error, :aborted}
        assert AbortSignal.subscribe(flag.source) == {:error, :aborted}

        flag = start_owner()
        send(flag.owner, :close)
        if stop?, do: stop(flag)

        assert {:ok, %{type: :token} = subscription} =
                 AbortSignal.subscribe(request_signal(flag.source))

        assert AbortSignal.receive_abort(subscription, 0, true) == :ok
        assert AbortSignal.unsubscribe(subscription) == :ok
        refute_received {:asked, _signal}
      end
    end

    test "of a stream with the signal: the abort puts the stream in the errored state" do
      flag = start_owner()
      signal = AbortSignal.__source__(request_signal(flag.source))
      assert signal == flag.source
      test = self()

      stream =
        AsyncContext.with_signal(signal, fn ->
          ReadableStream.new(%{cancel: fn reason -> send(test, {:cancel, reason}) end})
        end)

      reader = ReadableStream.get_reader(stream)
      read = ReadableStreamDefaultReader.read(reader)
      assert_receive {:asked, _signal}
      abort(flag)
      assert catch_exit(Web.await(read)) == @abort_error
    end
  end

  describe "a listener" do
    test "runs at the abort, and reads the signal as aborted" do
      flag = start_owner()
      signal = request_signal(flag.source)
      test = self()

      EventTarget.add_event_listener(signal, "abort", fn event ->
        send(test, {:event, event.target == signal, read(signal)})
      end)

      target = EventTarget.new()
      EventTarget.add_event_listener(target, "x", fn -> send(test, :x) end, signal: signal)
      assert_receive {:asked, _signal}
      EventTarget.dispatch_event(target, Web.Event.new("x"))
      assert_received :x

      abort(flag)
      assert_receive {:event, true, @aborted}
      EventTarget.dispatch_event(target, Web.Event.new("x"))
      refute_received :x
    end

    test "after the end of the exchange has no effect" do
      for end_of_exchange <- [:abort, :close], stop? <- [false, true] do
        flag = start_owner()
        signal = request_signal(flag.source)
        test = self()
        if end_of_exchange == :abort, do: abort(flag), else: send(flag.owner, :close)
        if stop?, do: stop(flag)

        assert EventTarget.add_event_listener(signal, "abort", fn -> send(test, :late) end) ==
                 signal

        assert AbortSignal.__listener_pid__(signal) == nil == (end_of_exchange == :abort)
        refute_received :late
        refute_received {:asked, _signal}
      end
    end
  end

  describe "a signal of any/1 with a flag" do
    test "has the reason of the source that aborted first" do
      for first <- [:flag, :controller], listener? <- [false, true] do
        flag = start_owner()
        controller = AbortController.new()
        signal = AbortSignal.any([controller.signal, request_signal(flag.source)])
        test = self()

        if listener? do
          EventTarget.add_event_listener(signal, "abort", fn ->
            send(test, {:reason, AbortSignal.reason(signal)})
          end)
        end

        assert read(signal) == @open

        reason =
          case first do
            :flag ->
              abort(flag)
              AbortController.abort(controller, :controller)
              @abort_error

            :controller ->
              AbortController.abort(controller, :controller)
              abort(flag)
              :controller
          end

        assert read(signal) == {true, reason, reason, reason}
        assert AbortSignal.__abort_reason__(signal, :given) == reason

        if listener? do
          assert_receive {:reason, ^reason}
          refute_received {:reason, _reason}
        end
      end
    end

    test "the subscription gets the abort of each source" do
      for source <- [:flag, :controller] do
        flag = start_owner()
        controller = AbortController.new()
        signal = AbortSignal.any([request_signal(flag.source), controller.signal])
        {:ok, subscription} = AbortSignal.subscribe(signal)
        assert_receive {:asked, _signal}
        if source == :flag, do: abort(flag), else: AbortController.abort(controller)

        assert AbortSignal.receive_abort(subscription, 1_000, true) ==
                 {:error, :aborted, @abort_error}
      end
    end
  end

  describe "a request of a lock" do
    test "that waits rejects at the abort" do
      flag = start_owner()
      name = "signal flag #{inspect(make_ref())}"
      {release, resolve, _reject} = Web.Promise.with_resolvers()
      test = self()

      held =
        LockManager.request(name, fn _lock ->
          send(test, :held)
          release
        end)

      assert_receive :held
      signal = request_signal(flag.source)
      waiting = LockManager.request(name, [signal: signal], fn _lock -> :not_called end)
      assert_receive {:asked, _signal}
      abort(flag)
      assert catch_exit(Web.await(waiting)) == @abort_error
      resolve.(:done)
      assert Web.await(held) == :done
    end

    test "after the end of the exchange rejects for an abort, and gets the lock with no abort" do
      name = "signal flag #{inspect(make_ref())}"
      flag = start_owner()
      abort(flag)
      options = [signal: request_signal(flag.source)]
      late = LockManager.request(name, options, fn _lock -> :not_called end)
      assert catch_exit(Web.await(late)) == @abort_error

      flag = start_owner()
      send(flag.owner, :close)
      stop(flag)
      options = [signal: request_signal(flag.source)]
      assert Web.await(LockManager.request(name, options, fn _lock -> :called end)) == :called
    end

    # The abort comes after the first read of the signal.
    test "gets the abort that comes before the answer of the owner" do
      flag = SignalFlag.new()
      state = SignalFlag.owner(flag)

      owner =
        spawn_link(fn ->
          receive do
            {^flag, :signal, reply} ->
              :ok = SignalFlag.set(state)
              SignalFlag.answer(state, reply, false)
          end
        end)

      signal = request_signal(SignalFlag.source(owner, flag))
      assert read(signal) == @open

      assert %AbortSignal{aborted: true, reason: @abort_error} =
               AbortSignal.__with_processes__(signal)
    end
  end

  describe "a copy on a different node" do
    @describetag :cluster

    # The owner and the flag are on the second node. An agent there keeps
    # the source.
    defp start_remote(node) do
      {:ok, keeper} = :erpc.call(node, Agent, :start, [SignalFlag, :new, []])
      flag = :erpc.call(node, Agent, :get, [keeper, Function, :identity, []])
      {:ok, state} = :erpc.call(node, Agent, :start, [SignalFlag, :owner, [flag]])
      %{keeper: keeper, state: state, source: SignalFlag.source(state, flag)}
    end

    test "reads the flag of its node, and is aborted when nothing knows the state" do
      {peer, node} = Web.TestCluster.start_peer()
      remote = start_remote(node)
      signal = request_signal(remote.source)
      controller = AbortController.new()
      any = AbortSignal.any([signal, controller.signal])

      assert AbortSignal.__aborted_here__(signal) == :unknown
      assert AbortSignal.__abort_reason__(any, :given) == :given
      for signal <- [signal, any], do: refute(AbortSignal.aborted?(signal))

      :ok = :erpc.call(node, Agent, :get, [remote.state, SignalFlag, :set, []])

      for signal <- [signal, any] do
        assert AbortSignal.aborted?(signal)
        assert AbortSignal.reason(signal) == @abort_error
      end

      # No process of that node has the flag of `other`.
      other = start_remote(node)
      signal = request_signal(other.source)
      refute AbortSignal.aborted?(signal)

      for agent <- [other.keeper, other.state],
          do: :ok = :erpc.call(node, Agent, :stop, [agent])

      Poll.eventually(fn -> AbortSignal.aborted?(signal) end)

      last = start_remote(node)
      signal = request_signal(last.source)
      refute AbortSignal.aborted?(signal)
      :ok = :peer.stop(peer)
      assert AbortSignal.aborted?(signal)
      assert AbortSignal.subscribe(signal) == {:error, :aborted}
    end
  end
end
