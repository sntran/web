defmodule Web.AbortSignalLifetimeTest do
  # These tests set the linger time for the application. Thus they cannot
  # run at the same time as other tests. They count only the processes that
  # the test made: see `Web.Test.Processes`.
  use ExUnit.Case, async: false

  use Web

  alias Web.EventTarget
  alias Web.Internal.AbortStore
  alias Web.Test.LazyProcess
  alias Web.Test.Poll
  alias Web.Test.Processes
  alias Web.Test.Signals

  @linger 100
  @count 200

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:web, :linger)
      else
        Application.put_env(:web, :linger, previous)
      end
    end)
  end

  defp assert_down(pid, timeout \\ 2_000) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, timeout
  end

  defp in_short_process(fun) do
    parent = self()
    pid = spawn(fn -> send(parent, {:result, self(), fun.()}) end)
    assert_receive {:result, ^pid, result}
    assert_down(pid)
    result
  end

  defp subscribers(signal) do
    case LazyProcess.state(signal) do
      nil -> %{}
      state -> state.subscribers
    end
  end

  # Waits until the store of the aborts did one sweep. The store sends
  # `:sweep` to itself one time each second.
  defp await_sweep do
    store = Process.whereis(AbortStore)
    :erlang.trace(store, true, [:receive])

    try do
      assert_receive {:trace, ^store, :receive, {:sweep, _timer}}, 3_000
    after
      :erlang.trace(store, false, [:receive])
    end

    # This call comes after the sweep message, thus the store did the sweep.
    :sys.get_state(store)
  end

  describe "a signal that is not aborted" do
    test "has no process, also after the stop of the process that made it" do
      processes = Processes.track()

      for make <- [&AbortController.new/0, fn -> %{signal: AbortSignal.timeout(60_000)} end] do
        %{signal: signal} = in_short_process(make)
        refute AbortSignal.aborted?(signal)
        assert AbortSignal.reason(signal) == nil
        assert AbortSignal.throw_if_aborted(signal) == :ok
        assert LazyProcess.whereis(signal) == nil
      end

      assert Processes.list(processes) == []
    end

    test "has a process while a process is subscribed" do
      processes = Processes.track()

      for make <- [&AbortController.new/0, fn -> %{signal: AbortSignal.timeout(60_000)} end] do
        %{signal: signal} = in_short_process(make)
        assert {:ok, subscription} = AbortSignal.subscribe(signal)
        assert LazyProcess.whereis(signal) == subscription.pid

        assert AbortSignal.unsubscribe(subscription) == :ok
        assert LazyProcess.await_stop(signal) == :ok
        refute AbortSignal.aborted?(signal)
      end

      Processes.assert_stopped(processes)
    end

    test "can abort after the process that made it stopped" do
      controller = in_short_process(fn -> AbortController.new() end)
      assert {:ok, subscription} = AbortSignal.subscribe(controller.signal)
      assert AbortController.abort(controller, :late_abort) == :ok

      assert AbortSignal.receive_abort(subscription, 1_000, true) ==
               {:error, :aborted, :late_abort}

      signal = in_short_process(fn -> AbortSignal.timeout(50) end)
      assert {:ok, subscription} = AbortSignal.subscribe(signal)

      assert {:error, :aborted, %DOMException{name: "TimeoutError"}} =
               AbortSignal.receive_abort(subscription, 2_000, true)
    end

    test "is not aborted after a failure of its process: the next use starts a new one" do
      controller = AbortController.new()
      signal = controller.signal
      test = self()
      assert {:ok, first} = AbortSignal.subscribe(signal)
      Process.exit(first.pid, :kill)

      # The subscriber can wait for nothing any more.
      assert {:error, :aborted, %DOMException{name: "AbortError"}} =
               AbortSignal.receive_abort(first, 1_000, true)

      refute AbortSignal.aborted?(signal)
      EventTarget.add_event_listener(signal, "abort", fn -> send(test, :fired) end)
      assert LazyProcess.whereis(signal) != first.pid
      assert AbortController.abort(controller) == :ok
      assert_received :fired
    end
  end

  describe "a subscription" do
    test "is removed by unsubscribe" do
      signal = AbortController.new().signal
      # The listener keeps the process of the signal.
      EventTarget.add_event_listener(signal, "abort", fn -> :ok end)

      assert {:ok, first} = AbortSignal.subscribe(signal)
      assert {:ok, second} = AbortSignal.subscribe(signal)
      assert {_monitor, 2} = subscribers(signal)[self()]

      assert AbortSignal.unsubscribe(first) == :ok
      assert {_monitor, 1} = subscribers(signal)[self()]

      assert AbortSignal.unsubscribe(second) == :ok
      assert subscribers(signal) == %{}

      # One more unsubscribe has no effect.
      assert AbortSignal.unsubscribe(second) == :ok
      assert subscribers(signal) == %{}
    end

    test "is removed when the subscribed process stops" do
      signal = AbortController.new().signal
      in_short_process(fn -> AbortSignal.subscribe(signal) end)
      assert LazyProcess.await_stop(signal) == :ok
    end
  end

  describe "the reason of an aborted signal" do
    test "is available after the abort, and is removed after the linger time" do
      controller = AbortController.new()
      signal = controller.signal

      assert AbortController.abort(controller, :my_reason) == :ok
      assert AbortSignal.reason(signal) == :my_reason

      # The store removes old reasons one time each second.
      Poll.eventually(fn ->
        match?(%DOMException{name: "AbortError"}, AbortSignal.reason(signal))
      end)

      assert AbortSignal.aborted?(signal)
      assert AbortController.abort(controller, :again) == :ok
      assert %DOMException{name: "AbortError"} = AbortSignal.reason(signal)
    end

    test "stays while the listeners of the abort run" do
      test = self()
      controller = AbortController.new()

      EventTarget.add_event_listener(controller.signal, "abort", fn ->
        for _sweep <- 1..2, do: await_sweep()
        send(test, {:reason, AbortSignal.reason(controller.signal)})
      end)

      assert AbortController.abort(controller, :my_reason) == :ok
      assert_received {:reason, :my_reason}
    end

    test "is not a row of the store for the default reasons, which stay" do
      default = AbortController.new()
      timeout = AbortController.new()
      assert AbortController.abort(default) == :ok
      error = DOMException.timeout_error()
      assert AbortController.abort(timeout, error) == :ok

      for {signal, reason} <- [
            {default.signal, DOMException.abort_error()},
            {timeout.signal, error}
          ] do
        assert :ets.lookup(AbortStore, signal.ref) == []
        assert AbortSignal.reason(signal) == reason
      end
    end

    test "stays for 5000 ms when the linger time is :infinity" do
      Application.put_env(:web, :linger, :infinity)

      controller = AbortController.new()
      signal = controller.signal
      start = System.monotonic_time(:millisecond)
      assert AbortController.abort(controller, :kept_reason) == :ok

      await_sweep()
      assert AbortSignal.reason(signal) == :kept_reason
      [{_key, :kept_reason, end_time, _order}] = :ets.lookup(AbortStore, signal.ref)
      assert (end_time - start) in 5_000..(System.monotonic_time(:millisecond) - start + 5_000)
    end

    test "does not stay in persistent_term" do
      before = length(:persistent_term.get())

      for index <- 1..@count do
        controller = AbortController.new()
        assert AbortController.abort(controller, index) == :ok
      end

      assert length(:persistent_term.get()) == before
    end
  end

  describe "processes" do
    test "are not necessary for controllers, timeouts, and signals of any/1" do
      processes = Processes.track()

      signals =
        for _ <- 1..@count do
          controller = AbortController.new()
          timeout = AbortSignal.timeout(60_000)
          AbortSignal.any([controller.signal, timeout])
        end

      refute Enum.any?(signals, &AbortSignal.aborted?/1)
      assert Processes.list(processes) == []
    end

    test "do not stay after a wait of a process that lives for a long time" do
      processes = Processes.track()

      for _ <- 1..div(@count, 4) do
        controller = AbortController.new()
        signal = AbortSignal.any([controller.signal, AbortSignal.timeout(60_000)])
        listener = fn -> :ok end
        EventTarget.add_event_listener(signal, "abort", listener)
        assert {:ok, subscription} = AbortSignal.subscribe(signal)
        AbortSignal.unsubscribe(subscription)
        EventTarget.remove_event_listener(signal, "abort", listener)

        EventTarget.add_event_listener(signal, "abort", listener)
        assert AbortController.abort(controller) == :ok
      end

      Processes.assert_stopped(processes)
    end

    test "do not stay for streams that have an ambient signal" do
      controller = AbortController.new()
      processes = Processes.track()

      for _ <- 1..@count do
        stream =
          AsyncContext.with_signal(controller.signal, fn -> ReadableStream.from(["a", "b"]) end)

        assert Enum.to_list(stream) == ["a", "b"]
      end

      Processes.assert_stopped(processes)

      # Each stream stopped. The signal removes each stream when it gets the
      # stop from its monitor: this can occur a short time later.
      Poll.eventually(fn -> subscribers(controller.signal) == %{} end,
        message: fn ->
          "the signal has #{map_size(subscribers(controller.signal))} subscribers"
        end
      )
    end
  end

  describe "the process of the signal of a request" do
    defp request_signal(source),
      do: Web.Request.new("https://example.com/", signal: source).signal

    defp start_copy(signal, listener) do
      parent = self()

      copy =
        spawn(fn ->
          EventTarget.add_event_listener(signal, "abort", listener)
          send(parent, {:added, self()})
          Process.sleep(:infinity)
        end)

      assert_receive {:added, ^copy}
      copy
    end

    test "stays while a listener of a process that is alive is on it" do
      controller = AbortController.new()
      signal = request_signal(controller.signal)
      copy = start_copy(signal, fn -> :ok end)
      pid = LazyProcess.whereis(signal)
      assert Signals.dependents(controller.signal) == [pid]

      Process.exit(copy, :kill)
      assert_down(pid)
      # The source has no other use.
      assert LazyProcess.await_stop(controller.signal) == :ok
      refute AbortSignal.aborted?(signal)
    end

    test "stops when its last listener goes, and the next listener starts a new one" do
      controller = AbortController.new()
      signal = request_signal(controller.signal)
      listener = fn -> :ok end
      EventTarget.add_event_listener(signal, "abort", listener)
      pid = LazyProcess.whereis(signal)
      EventTarget.remove_event_listener(signal, "abort", listener)
      assert_down(pid)

      test = self()
      EventTarget.add_event_listener(signal, "abort", fn -> send(test, :fired) end)
      :ok = AbortController.abort(controller)
      assert_received :fired
    end

    test "keeps a source of any/1 that has no other use" do
      controller = in_short_process(fn -> AbortController.new() end)
      any = AbortSignal.any([controller.signal, AbortController.new().signal])
      signal = request_signal(any)
      test = self()
      copy = start_copy(signal, fn -> send(test, {:fired, AbortSignal.reason(signal)}) end)
      assert Signals.dependents(controller.signal) == [LazyProcess.whereis(signal)]

      :ok = AbortController.abort(controller, :why)
      assert_receive {:fired, :why}
      Process.exit(copy, :kill)
    end
  end
end
