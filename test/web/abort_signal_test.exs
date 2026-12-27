defmodule Web.AbortSignalTest do
  use ExUnit.Case, async: true

  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.Test.Poll
  alias Web.Test.Signals

  # The steps "signal abort" of the DOM Standard: with the reason
  # `undefined`, the reason is a new "AbortError". The value `false` is a
  # reason.
  test "an abort with the reason nil gives an AbortError" do
    error = Web.DOMException.abort_error()
    controller = Web.AbortController.new()
    test = self()

    Web.EventTarget.add_event_listener(controller.signal, "abort", fn event ->
      send(test, {:reason, Web.AbortSignal.reason(event.target)})
    end)

    assert :ok = Web.AbortController.abort(controller, nil)
    assert_received {:reason, ^error}
    assert Web.AbortSignal.reason(controller.signal) == error
    assert %{aborted: true, reason: ^error} = Web.AbortSignal.abort(nil)

    controller = Web.AbortController.new()
    assert :ok = Web.AbortController.abort(controller, false)
    assert Web.AbortSignal.reason(controller.signal) == false
    assert %{aborted: true, reason: false} = Web.AbortSignal.abort(false)
  end

  # The controller of a writable stream aborts its signal with the reason
  # of the abort of the stream.
  test "the abort of a writable stream with no reason gives an AbortError" do
    for first_read <- [:before, :after] do
      test = self()

      stream =
        Web.WritableStream.new(%{
          start: fn controller -> send(test, {:controller, controller}) end
        })

      assert_receive {:controller, controller}

      if first_read == :before,
        do: refute(Web.WritableStreamDefaultController.signal(controller).aborted)

      Web.WritableStream.abort(stream)
      signal = Web.WritableStreamDefaultController.signal(controller)
      assert Web.AbortSignal.reason(signal) == Web.DOMException.abort_error()
    end
  end

  test "token subscriptions handle abort messages and idle checks" do
    assert :ok = Web.AbortSignal.receive_abort(%{type: :token, token: :token}, 0, true)

    send(self(), {:abort, :token, :boom})

    assert {:error, :aborted, :boom} =
             Web.AbortSignal.receive_abort(%{type: :token, token: :token}, 0, true)
  end

  test "pid subscriptions handle direct abort messages" do
    {:ok, subscription} = Web.AbortSignal.subscribe(self())

    send(self(), {:abort, self(), :boom})
    assert {:error, :aborted, :boom} = Web.AbortSignal.receive_abort(subscription, 0, true)

    assert :ok = Web.AbortSignal.unsubscribe(subscription)
  end

  test "receive_abort/3 preserves reasons for abort signal subscriptions" do
    controller = Web.AbortController.new()
    {:ok, subscription} = Web.AbortSignal.subscribe(controller.signal)

    assert :ok = Web.AbortController.abort(controller, :boom)
    assert {:error, :aborted, :boom} = Web.AbortSignal.receive_abort(subscription, 100, true)
    assert {:error, :aborted, :boom} = Web.AbortSignal.receive_abort(subscription, 100, true)
    assert :ok = Web.AbortSignal.unsubscribe(subscription)
  end

  test "receive_abort/3 preserves reasons for pid and token subscriptions" do
    {:ok, pid_subscription} = Web.AbortSignal.subscribe(self())
    send(self(), {:abort, self(), :pid_abort})

    assert {:error, :aborted, :pid_abort} =
             Web.AbortSignal.receive_abort(pid_subscription, 0, true)

    assert :ok = Web.AbortSignal.unsubscribe(pid_subscription)

    token_subscription = %{type: :token, token: :token}
    send(self(), {:abort, :token})

    assert {:error, :aborted, %Web.DOMException{name: "AbortError"}} =
             Web.AbortSignal.receive_abort(token_subscription, 0, true)

    send(self(), {:abort, :token, :token_abort})

    assert {:error, :aborted, :token_abort} =
             Web.AbortSignal.receive_abort(token_subscription, 0, true)
  end

  test "check!/1 throws the default reason for a process that stopped" do
    {pid, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

    assert catch_throw(Web.AbortSignal.check!(pid)) == {:abort, Web.DOMException.abort_error()}
  end

  test "check!/1 throws custom token abort reasons" do
    send(self(), {:abort, :token, :token_abort})

    assert catch_throw(Web.AbortSignal.check!(:token)) == {:abort, :token_abort}
  end

  test "abort signal subscriptions observe both abort messages and process down" do
    controller = Web.AbortController.new()
    {:ok, subscription} = Web.AbortSignal.subscribe(controller.signal)

    assert :ok = Web.AbortController.abort(controller, :boom)
    assert {:error, :aborted, _reason} = Web.AbortSignal.receive_abort(subscription, 100, true)
    assert {:error, :aborted, _reason} = Web.AbortSignal.receive_abort(subscription, 100, true)
    assert :ok = Web.AbortSignal.unsubscribe(subscription)
  end

  test "a subscription to a signal whose process stops in the call is aborted" do
    signal = Web.AbortController.new().signal
    _pid = Signals.fake_process(signal, fn :subscribe -> :stop end)
    assert {:error, :aborted} = Web.AbortSignal.subscribe(signal)
  end

  test "abort/1 returns an already-aborted signal with the given reason" do
    signal = Web.AbortSignal.abort(:manual_cancel)

    assert signal.aborted
    assert signal.reason == :manual_cancel
    assert {:error, :aborted} = Web.AbortSignal.subscribe(signal)
  end

  test "timeout/1 gives a TimeoutError, as the DOM Standard specifies" do
    signal = Web.AbortSignal.timeout(1)
    Poll.eventually(fn -> Web.AbortSignal.aborted?(signal) end)

    assert %Web.DOMException{name: "TimeoutError", message: "signal timed out", code: 23} =
             Web.AbortSignal.reason(signal)
  end

  test "timeout/1 converts the time as an unsigned long long with [EnforceRange]" do
    # A float is truncated: -0.5 and 0.9 become 0.
    for ms <- [-0.5, 0.9] do
      signal = Web.AbortSignal.timeout(ms)
      Poll.eventually(fn -> Web.AbortSignal.aborted?(signal) end)
      assert %Web.DOMException{name: "TimeoutError"} = Web.AbortSignal.reason(signal)
    end

    # A value out of the range raises before the signal starts.
    for ms <- [-1, -1.0, 2 ** 53, 2.0 ** 53, "5", nil] do
      assert_raise Web.TypeError, ~r/from 0 to 2\^53 - 1/, fn ->
        Web.AbortSignal.timeout(ms)
      end
    end

    # The timers of Erlang/OTP refuse a time near 2^43 ms: such a signal
    # does not abort.
    signal = Web.AbortSignal.timeout(2 ** 53 - 1)
    refute Web.AbortSignal.aborted?(signal)
  end

  test "throw_if_aborted/1 raises the reason of the signal" do
    assert_raise RuntimeError, "my reason", fn ->
      Web.AbortSignal.throw_if_aborted(
        dynamic(Web.AbortSignal.abort(%RuntimeError{message: "my reason"}))
      )
    end

    assert_raise Web.DOMException, "signal is aborted without reason", fn ->
      Web.AbortSignal.throw_if_aborted(dynamic(Web.AbortSignal.abort()))
    end

    # A reason that is not an exception is the value of a throw.
    assert catch_throw(Web.AbortSignal.throw_if_aborted(Web.AbortSignal.abort(:my_atom))) ==
             :my_atom
  end

  test "abort/0 uses the default aborted reason" do
    signal = Web.AbortSignal.abort()

    assert signal.aborted
    assert %Web.DOMException{name: "AbortError"} = signal.reason
  end

  test "aborted?/1 and reason/1 helper fallbacks" do
    controller = Web.AbortController.new()

    assert Web.AbortSignal.aborted?(nil) == false
    assert Web.AbortSignal.aborted?(:not_a_signal) == false
    assert Web.AbortSignal.reason(nil) == nil
    assert Web.AbortSignal.reason(:not_a_signal) == nil
    assert Web.AbortSignal.aborted?(controller.signal) == false
    assert Web.AbortSignal.reason(controller.signal) == nil

    assert :ok = Web.AbortController.abort(controller, :boom)
    assert Web.AbortSignal.aborted?(controller.signal) == true
    assert Web.AbortSignal.reason(controller.signal) == :boom

    pre_aborted = Web.AbortSignal.abort(:manual)
    assert Web.AbortSignal.aborted?(pre_aborted) == true
    assert Web.AbortSignal.reason(pre_aborted) == :manual
  end

  # The read uses the state of the signal, not a message in the mailbox of
  # the caller: the signal did not abort, and the message stays.
  test "reason/1 does not read an abort message in the mailbox of the caller" do
    controller = Web.AbortController.new()
    ref = controller.signal.ref
    send(self(), {:abort, ref, :queued_reason})

    assert Web.AbortSignal.reason(controller.signal) == nil
    refute Web.AbortSignal.aborted?(controller.signal)
    assert_received {:abort, ^ref, :queued_reason}
  end

  test "timeout/1 aborts the signal after the requested delay" do
    signal = Web.AbortSignal.timeout(10)

    assert :ok = Web.AbortSignal.receive_abort(nil, 0, true)
    assert {:error, :aborted} = Web.AbortSignal.subscribe(signal) |> wait_for_abort()
  end

  test "any/1 aborts when the first source signal aborts" do
    first = Web.AbortController.new()
    second = Web.AbortController.new()
    third = Web.AbortController.new()

    # The new signal depends on each source when any/1 returns.
    signal = Web.AbortSignal.any([first.signal, second.signal, third.signal])

    assert :ok = Web.AbortController.abort(second, :middle_first)
    assert {:error, :aborted} = Web.AbortSignal.subscribe(signal) |> wait_for_abort()
    assert Web.AbortSignal.reason(signal) == :middle_first

    assert :ok = Web.AbortController.abort(first, :later)
    assert :ok = Web.AbortController.abort(third, :later)
    assert Web.AbortSignal.reason(signal) == :middle_first
  end

  test "any/1 aborts immediately when a source is already aborted" do
    controller = Web.AbortController.new()
    assert :ok = Web.AbortController.abort(controller, :pre_aborted)

    signal = Web.AbortSignal.any([controller.signal, Web.AbortController.new().signal])

    assert Web.AbortSignal.aborted?(signal)
    assert Web.AbortSignal.reason(signal) == :pre_aborted
    assert {:error, :aborted} = Web.AbortSignal.subscribe(signal)
  end

  test "any/1 raises TypeError for each value that is not an AbortSignal" do
    # The argument has the type `sequence<AbortSignal>` of Web IDL: the
    # conversion comes before the steps, also before an aborted signal.
    aborted = Web.AbortSignal.abort(:before)

    for value <- [self(), make_ref(), :token, nil, "signal", %{aborted: true}] do
      message = "The value is not an AbortSignal: #{inspect(value)}"
      assert_raise Web.TypeError, message, fn -> Web.AbortSignal.any([value]) end
      assert_raise Web.TypeError, message, fn -> Web.AbortSignal.any([aborted, value]) end
    end

    assert_raise Web.TypeError, "The signals must be a list, not :token.", fn ->
      Web.AbortSignal.any(:token)
    end
  end

  test "any/1 takes an enumerable of signals" do
    controller = Web.AbortController.new()
    signal = Web.AbortSignal.any(MapSet.new([controller.signal]))

    assert :ok = Web.AbortController.abort(controller, :from_a_set)
    assert {:error, :aborted} = Web.AbortSignal.subscribe(signal) |> wait_for_abort()
    assert Web.AbortSignal.reason(signal) == :from_a_set
    assert Web.AbortSignal.any([]) |> Web.AbortSignal.aborted?() == false
  end

  test "receive_abort/3 gives the reason of a token abort" do
    token_subscription = %{type: :token, token: :token}
    send(self(), {:abort, :token, :boom})

    assert {:error, :aborted, :boom} = Web.AbortSignal.receive_abort(token_subscription, 0, true)
  end

  test "receive_abort/3 handles nil and timeout paths" do
    assert :ok = Web.AbortSignal.receive_abort(nil, 0, true)
    assert :ok = Web.AbortSignal.receive_abort(%{type: :token, token: :token}, 0, true)
  end

  test "throw_if_aborted/1 allows nil and active signals" do
    controller = Web.AbortController.new()

    assert :ok = Web.AbortSignal.throw_if_aborted(nil)
    assert :ok = Web.AbortSignal.throw_if_aborted(controller.signal)
  end

  test "throw_if_aborted/1 throws the reason of a pre-aborted signal itself" do
    assert catch_throw(Web.AbortSignal.throw_if_aborted(Web.AbortSignal.abort(:manual))) ==
             :manual
  end

  test "throw_if_aborted/1 throws the reason of a live aborted signal itself" do
    controller = Web.AbortController.new()
    assert :ok = Web.AbortController.abort(controller, :boom)

    assert catch_throw(Web.AbortSignal.throw_if_aborted(controller.signal)) == :boom
  end

  test "throw_if_aborted/1 does not take an abort message from the mailbox of the caller" do
    controller = Web.AbortController.new()
    ref = controller.signal.ref
    send(self(), {:abort, ref, :queued_abort})

    assert Web.AbortSignal.throw_if_aborted(controller.signal) == :ok
    assert_received {:abort, ^ref, :queued_abort}
  end

  test "receive_abort/3 can observe process down reasons directly" do
    signal_pid =
      spawn(fn ->
        receive do
        end
      end)

    signal_monitor = Process.monitor(signal_pid)

    signal_subscription = %{
      type: :abort_signal,
      pid: signal_pid,
      ref: make_ref(),
      monitor_ref: signal_monitor
    }

    Process.exit(signal_pid, :custom_shutdown)

    assert {:error, :aborted, %Web.DOMException{name: "AbortError"}} =
             Web.AbortSignal.receive_abort(signal_subscription, 100, true)

    pid =
      spawn(fn ->
        receive do
        end
      end)

    {:ok, pid_subscription} = Web.AbortSignal.subscribe(pid)
    Process.exit(pid, :pid_shutdown)

    assert {:error, :aborted, :pid_shutdown} =
             Web.AbortSignal.receive_abort(pid_subscription, 100, true)

    assert :ok = Web.AbortSignal.unsubscribe(pid_subscription)
  end

  test "AbortController.abort/2 permits a stop of the process of the signal in its call" do
    controller = Web.AbortController.new()
    test = self()

    _pid =
      Signals.fake_process(controller.signal, fn {:abort_steps, aborter} ->
        send(test, {:steps, aborter})
        :stop
      end)

    assert :ok = Web.AbortController.abort(controller, :boom)
    assert_received {:steps, ^test}
    assert Web.AbortSignal.reason(controller.signal) == :boom
  end

  test "the functions of an event target add, remove, and run the listeners" do
    alias Web.AbortSignal
    controller = Web.AbortController.new()
    signal = controller.signal
    test = self()
    listener = fn event -> send(test, {:heard, event.type}) end

    assert AbortSignal.add_event_listener(signal, "abort", listener) == signal
    assert AbortSignal.add_event_listener(signal, :custom, listener, once: true) == signal
    assert {^signal, true} = AbortSignal.dispatch_event(signal, Web.Event.new("custom"))
    assert_received {:heard, "custom"}
    assert {^signal, true} = AbortSignal.dispatch_event(signal, Web.Event.new("custom"))
    refute_received {:heard, "custom"}

    # An event of the caller does not abort the signal.
    assert {^signal, true} = AbortSignal.dispatch_event(signal, Web.Event.new("abort"))
    assert_received {:heard, "abort"}
    refute AbortSignal.aborted?(signal)

    # The capture is a part of the identity of a listener.
    assert AbortSignal.remove_event_listener(signal, "abort", listener, true) == signal
    AbortSignal.dispatch_event(signal, Web.Event.new("abort"))
    assert_received {:heard, "abort"}
    assert AbortSignal.remove_event_listener(signal, "abort", listener) == signal

    AbortSignal.add_event_listener(signal, "abort", fn -> send(test, :no_argument) end)
    Web.AbortController.abort(controller)
    assert_received :no_argument
    refute_received {:heard, "abort"}

    # A signal that aborted takes no listener.
    assert AbortSignal.add_event_listener(signal, "abort", listener) == signal
    refute_received {:heard, _type}
  end

  # Waits for the message of the abort, or for the stop of the process of
  # the signal.
  defp wait_for_abort({:error, :aborted} = result), do: result

  defp wait_for_abort({:ok, subscription}) do
    case Web.AbortSignal.receive_abort(subscription, 5_000, true) do
      {:error, :aborted, _reason} -> {:error, :aborted}
      :ok -> flunk("the signal did not abort in 5000 ms")
    end
  after
    Web.AbortSignal.unsubscribe(subscription)
  end
end
