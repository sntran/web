defmodule Web.Security.SignalsTest do
  # The security tests of the abort signals, the event targets, and the
  # timers. Each test asserts the safe behavior.
  #
  # The node has no trust boundary between its processes. These tests make
  # sure that a wrong message, from a process that is not the right party,
  # does not change the state of a signal or of a target, and does not stop
  # it. Some tests change the linger time of the application: thus the
  # module is not async.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.Event
  alias Web.EventTarget

  setup do
    previous = Application.get_env(:web, :linger)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :linger),
        else: Application.put_env(:web, :linger, previous)
    end)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # A process that stays until the test stops it.
  defp stay, do: spawn(fn -> Process.sleep(:infinity) end)

  # Runs `fun` in a new process that stays, and returns the result.
  defp in_process(fun) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:result, fun.()})
        Process.sleep(:infinity)
      end)

    assert_receive {:result, result}
    {pid, result}
  end

  # Sends a message to the process, and waits until the process handled it.
  defp deliver(pid, {:call, request}) do
    GenServer.call(pid, request)
  catch
    :exit, reason -> {:exit, reason}
  end

  defp deliver(pid, {:cast, request}), do: deliver_and_sync(pid, {:"$gen_cast", request})
  defp deliver(pid, {:info, message}), do: deliver_and_sync(pid, message)

  defp deliver_and_sync(pid, message) do
    send(pid, message)
    _state = :sys.get_state(pid)
    :ok
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  # Wrong messages for the process of a signal. `others` are processes
  # that the messages name.
  defp signal_message(others) do
    pid = member_of(others)
    ref = constant(:wrong) |> map(fn _ -> make_ref() end)

    one_of([
      tuple({constant(:call), tuple({constant(:abort), constant(:forged)})}),
      tuple({constant(:call), tuple({constant(:abort), ref, constant(:forged)})}),
      tuple({constant(:call), tuple({constant(:abort), ref, constant(:forged), pid})}),
      tuple({constant(:call), tuple({constant(:abort_dependent), ref, constant(:forged), pid})}),
      tuple({constant(:call), tuple({constant(:set_sources), ref, constant([])})}),
      tuple({constant(:call), tuple({constant(:listeners), constant(:unknown)})}),
      tuple({constant(:call), constant(:unknown)}),
      tuple({constant(:cast), constant(:abort_done)}),
      tuple({constant(:cast), tuple({constant(:abort_done), ref})}),
      tuple({constant(:cast), tuple({constant(:unsubscribe), pid, ref})}),
      tuple({constant(:cast), tuple({constant(:release), pid, ref})}),
      tuple({constant(:cast), constant(:unknown)}),
      tuple(
        {constant(:info), tuple({constant(:DOWN), ref, constant(:process), pid, constant(:x)})}
      ),
      tuple({constant(:info), constant(:timeout)}),
      tuple({constant(:info), constant(:unknown)})
    ])
  end

  # ---------------------------------------------------------------------------
  # Wrong messages to a signal
  # ---------------------------------------------------------------------------

  describe "a process that has only the signal" do
    test "cannot abort it with the abort message of the controller" do
      controller = AbortController.new()
      signal = controller.signal

      assert GenServer.call(signal.pid, {:abort, :forged}) == :denied
      assert GenServer.call(signal.pid, {:abort, make_ref(), :forged}) == :denied
      assert GenServer.call(signal.pid, {:abort, make_ref(), :forged, self()}) == :denied
      refute AbortSignal.aborted?(signal)

      # A controller with a wrong key changes nothing.
      forged = %AbortController{signal: signal, key: make_ref()}
      assert AbortController.abort(forged, :forged) == :ok
      assert AbortSignal.__signal_abort_later__(forged, :forged) == :ok
      refute AbortSignal.aborted?(signal)

      assert AbortController.abort(controller, :real) == :ok
      assert AbortSignal.reason(signal) == :real
    end

    test "cannot abort a signal of any/1 with the message of a source" do
      controller = AbortController.new()
      dependent = AbortSignal.any([controller.signal])

      assert GenServer.call(dependent.pid, {:abort_dependent, make_ref(), :forged, self()}) ==
               :denied

      assert GenServer.call(dependent.pid, {:set_sources, make_ref(), []}) == :denied
      refute AbortSignal.aborted?(dependent)

      # The sources of the signal did not change: a new signal of any/1
      # still depends on the source.
      second = AbortSignal.any([dependent])
      assert AbortController.abort(controller, :real) == :ok
      assert AbortSignal.reason(dependent) == :real
      assert AbortSignal.reason(second) == :real
    end

    test "cannot stop the signal before the listeners of its abort run" do
      controller = AbortController.new()
      signal = controller.signal
      test = self()

      EventTarget.add_event_listener(signal, "abort", fn ->
        # The process of the signal gets a wrong message `:abort_done`
        # during the abort.
        deliver(signal.pid, {:cast, :abort_done})
        deliver(signal.pid, {:cast, {:abort_done, make_ref()}})
        send(test, :first)
      end)

      EventTarget.add_event_listener(signal, "abort", fn -> send(test, :second) end)

      assert AbortController.abort(controller, :real) == :ok
      assert_received :first
      assert_received :second
    end

    test "cannot remove the subscription of a different process" do
      controller = AbortController.new()
      signal = controller.signal
      test = self()

      subscriber =
        spawn(fn ->
          {:ok, subscription} = AbortSignal.subscribe(signal)
          send(test, :subscribed)
          send(test, AbortSignal.receive_abort(subscription, :infinity, true))
        end)

      assert_receive :subscribed
      deliver(signal.pid, {:cast, {:unsubscribe, subscriber, make_ref()}})
      deliver(signal.pid, {:cast, {:unsubscribe, subscriber}})
      assert Map.has_key?(:sys.get_state(signal.pid).subscribers, subscriber)

      assert AbortController.abort(controller, :real) == :ok
      assert_receive {:error, :aborted, :real}
    end

    test "cannot release the keep of a lazy signal by a different process" do
      controller = AbortController.new()
      lazy = AbortSignal.__dependent__(controller.signal)
      test = self()

      AbortSignal.__with_process__(lazy, :aborted, fn pid ->
        deliver(pid, {:cast, {:release, self(), make_ref()}})
        deliver(pid, {:cast, {:release, stay(), make_ref()}})
        send(test, {:keepers, :sys.get_state(pid).keepers})
      end)

      assert_received {:keepers, keepers}
      assert Map.has_key?(keepers, self())
      assert AbortController.abort(controller, :real) == :ok
    end

    test "cannot stop a signal with no use before the linger time" do
      Application.put_env(:web, :linger, 100)
      {owner, controller} = in_process(&AbortController.new/0)
      signal = controller.signal
      Process.exit(owner, :kill)

      # The signal has no use when it got the stop of its owner. A message
      # `:timeout` from a different process does not stop it.
      eventually(fn -> :sys.get_state(signal.pid).owner_down? end)
      deliver(signal.pid, {:info, :timeout})
      assert Process.alive?(signal.pid)

      # The signal stops after the linger time.
      assert_down(signal.pid)
    end

    property "cannot change the state of the signal with a wrong message" do
      check all(
              messages <-
                list_of(signal_message([:owner, :listener, :subscriber]), max_length: 12),
              max_runs: 50
            ) do
        test = self()
        controller = AbortController.new()
        signal = controller.signal

        {listener, _signal} =
          in_process(fn ->
            EventTarget.add_event_listener(signal, "abort", fn event ->
              send(test, {:listener, AbortSignal.reason(event.target)})
            end)
          end)

        {subscriber, {:ok, _subscription}} = in_process(fn -> AbortSignal.subscribe(signal) end)
        names = %{owner: self(), listener: listener, subscriber: subscriber}

        for message <- messages do
          message = put_in_pid(message, names)
          deliver(signal.pid, message)
        end

        assert Process.alive?(signal.pid)
        refute AbortSignal.aborted?(signal)
        state = :sys.get_state(signal.pid)
        assert Map.has_key?(state.subscribers, subscriber)
        assert Map.has_key?(state.monitors, listener)

        assert AbortController.abort(controller, :real) == :ok
        assert_received {:listener, :real}
        refute_received {:listener, _reason}
        Enum.each([listener, subscriber], &Process.exit(&1, :kill))
      end
    end
  end

  defp put_in_pid({kind, message}, names) when is_tuple(message) do
    message = message |> Tuple.to_list() |> Enum.map(&Map.get(names, &1, &1)) |> List.to_tuple()
    {kind, message}
  end

  defp put_in_pid(message, _names), do: message

  # ---------------------------------------------------------------------------
  # Wrong messages to the store of an event target
  # ---------------------------------------------------------------------------

  describe "the store of an event target" do
    test "keeps the listener of a live process after a wrong message :DOWN" do
      target = EventTarget.new()
      test = self()

      {listener, _target} =
        in_process(fn ->
          EventTarget.add_event_listener(target, "x", fn -> send(test, :listener) end)
        end)

      deliver(target.pid, {:info, {:DOWN, make_ref(), :process, listener, :forged}})
      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      assert_received :listener
      Process.exit(listener, :kill)
    end

    test "keeps a listener of a message port after a wrong message :DOWN" do
      %{port1: port1, port2: port2} = Web.MessageChannel.new()
      test = self()

      {listener, _port} =
        in_process(fn ->
          Web.EventTarget.add_event_listener(port2, "message", fn event ->
            send(test, {:message, event.data})
          end)
        end)

      store = :sys.get_state(port2.address).target.store
      deliver(store, {:info, {:DOWN, make_ref(), :process, listener, :forged}})
      Web.MessagePort.start(port2)
      Web.MessagePort.post_message(port1, :ping)
      assert_receive {:message, :ping}
      Process.exit(listener, :kill)
    end

    property "ignores each message that it does not know" do
      check all(
              messages <-
                list_of(
                  one_of([
                    tuple({constant(:info), term()}),
                    tuple({constant(:cast), term()}),
                    tuple({constant(:call), term()}),
                    tuple({constant(:call), tuple({constant(:listeners), term()})})
                  ]),
                  max_length: 8
                ),
              max_runs: 50
            ) do
        target = EventTarget.new()
        test = self()
        EventTarget.add_event_listener(target, "x", fn -> send(test, :listener) end)
        for message <- messages, do: deliver(target.pid, message)

        assert Process.alive?(target.pid)
        {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
        assert_received :listener
      end
    end

    test "cannot stop a target with no use before the linger time" do
      Application.put_env(:web, :linger, 100)
      {owner, target} = in_process(&EventTarget.new/0)
      Process.exit(owner, :kill)
      assert_down_when_owner_gone(target)
    end
  end

  defp assert_down_when_owner_gone(target) do
    # The store gets the stop of its owner. A message `:timeout` from a
    # different process does not stop it.
    eventually(fn -> :sys.get_state(target.pid).owner_down? end)
    deliver(target.pid, {:info, :timeout})
    assert Process.alive?(target.pid)
    assert_down(target.pid)
  end

  defp eventually(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("the condition did not become true")
      true -> Process.sleep(5) && eventually(fun, attempts - 1)
    end
  end
end
