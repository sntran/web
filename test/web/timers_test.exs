defmodule Web.TimersTest do
  # The timers of the HTML Standard: `Web.set_timeout/3`, `Web.set_interval/3`,
  # `Web.clear_timeout/1`, and `Web.clear_interval/1`. With no event loop, a
  # callback runs in a new process. With an event loop, the callback is a
  # task of the event loop: here the test process is the event loop.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Web.AsyncContext.Variable
  alias Web.ErrorEvent
  alias Web.Internal.EventLoop
  alias Web.Test.ReportForwarder
  alias Web.Test.Signals

  @hour 3_600_000

  defp sender(test, message), do: fn -> send(test, message) end

  defp ms(native), do: System.convert_time_unit(native, :native, :millisecond)

  # The host of a timer with no event loop.
  defp host({host, _gate}), do: host

  # The Erlang timers in the host.
  defp trefs(host), do: host |> :sys.get_state() |> Map.fetch!(:timers) |> Map.keys()

  # The processes that the traced process `pid` started.
  defp spawned(pid) do
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
    collect_spawned(pid, [])
  end

  defp collect_spawned(pid, spawned) do
    receive do
      {:trace, ^pid, :spawn, child, _mfa} -> collect_spawned(pid, [child | spawned])
      {:trace, ^pid, _event, _data} -> collect_spawned(pid, spawned)
      {:trace, ^pid, _event, _data, _more} -> collect_spawned(pid, spawned)
    after
      0 -> spawned
    end
  end

  # Receives message 1 of a task with no engine, and runs the task. Returns
  # when the task ended.
  defp run_next_task do
    assert_receive {:web_task, {_module, _function, _args} = task}
    ref = EventLoop.run(task)
    assert_receive {:web_task_done, ^ref, 0}
    Process.demonitor(ref, [:flush])
    :ok
  end

  describe "with no event loop" do
    test "set_timeout/3 runs the callback with the arguments in a new process" do
      test = self()

      _timer = Web.set_timeout(fn a, b -> send(test, {:callback, self(), a, b}) end, 5, [1, 2])
      assert_receive {:callback, pid, 1, 2}
      assert pid != test

      _timer = Web.set_timeout(sender(test, :default_timeout))
      assert_receive :default_timeout
    end

    # The host of the caller starts the process of the callback.
    test "the callback acts for the global object of the caller" do
      test = self()
      variable = Variable.new()
      {:ok, group_leader} = StringIO.open("")
      previous = Process.group_leader()
      true = Process.group_leader(self(), group_leader)

      callback = fn timeout ->
        global = {Web.Promise.owner(), Process.group_leader(), EventLoop.current()}
        send(test, {:global, timeout, global, Variable.get(variable)})
      end

      Variable.run(variable, :value_of_the_call, fn ->
        for timeout <- [0, 1], do: Web.set_timeout(callback, timeout, [timeout])
      end)

      true = Process.group_leader(self(), previous)

      for timeout <- [0, 1] do
        assert_receive {:global, ^timeout, {^test, ^group_leader, nil}, :value_of_the_call}
      end
    end

    test "the callback acts for the performance timeline of the caller" do
      test = self()
      name = "timer #{inspect(make_ref())}"
      # An observer gives the global object a timeline that other processes
      # can write.
      _observer = Web.PerformanceObserver.new(fn _list, _observer, _options -> :ok end)

      _timer =
        Web.set_timeout(fn ->
          _mark = Web.Performance.mark(name)
          send(test, :marked)
        end)

      assert_receive :marked
      assert [%{name: ^name}] = Web.Performance.get_entries_by_name(name)
    end

    test "a timer that the callback sets has the same global object" do
      test = self()

      _timer =
        Web.set_timeout(fn ->
          Web.set_timeout(fn -> send(test, {:inner, self(), Web.Promise.owner()}) end, 1)
        end)

      assert_receive {:inner, pid, ^test}
      assert pid != test
    end

    test "the callback must have the arity of the arguments" do
      assert_raise Web.TypeError, ~r/function of arity 1/, fn ->
        Web.set_timeout(fn -> :ok end, 0, [:one])
      end

      assert_raise Web.TypeError, ~r/does not run a string of code/, fn ->
        Web.set_interval("alert(1)", 10)
      end

      assert_raise Web.TypeError, ~r/timeout must be a number/, fn ->
        Web.set_timeout(fn -> :ok end, "10")
      end
    end

    test "a timeout becomes a long, and a timeout below 0 is 0" do
      test = self()

      for timeout <- [-100, -0.5, 4_294_967_296, 2_147_483_648, 0.9] do
        _timer = Web.set_timeout(sender(test, {:fired, timeout}), timeout)
      end

      # 2^32 + 7 is 7 as a long.
      _timer = Web.set_timeout(sender(test, :seven), 4_294_967_303)

      for timeout <- [-100, -0.5, 4_294_967_296, 2_147_483_648, 0.9] do
        assert_receive {:fired, ^timeout}
      end

      assert_receive :seven
    end

    test "clear_timeout/1 stops a timer before its callback runs" do
      test = self()

      first = Web.set_timeout(sender(test, :first), 50)
      assert Web.clear_timeout(first) == :ok
      _second = Web.set_timeout(sender(test, :second), 100)

      assert_receive :second
      refute_received :first

      # A clear of a timer that is not active changes nothing.
      assert Web.clear_timeout(first) == :ok
      assert Web.clear_timeout(nil) == :ok
      assert Web.clear_interval(nil) == :ok
    end

    test "clear_timeout/1 stops a timeout of 0 ms before its callback runs" do
      test = self()

      first = Web.set_timeout(sender(test, :first), 0)
      :ok = Web.clear_timeout(first)
      _second = Web.set_timeout(sender(test, :second), 10)

      assert_receive :second
      refute_received :first
    end

    test "the clear of an interval and of a timeout accepts the two handles" do
      test = self()

      interval = Web.set_interval(sender(test, :interval), 50)
      timeout = Web.set_timeout(sender(test, :timeout), 50)
      :ok = Web.clear_timeout(interval)
      :ok = Web.clear_interval(timeout)
      _last = Web.set_timeout(sender(test, :last), 100)

      assert_receive :last
      refute_received :interval
      refute_received :timeout
    end

    test "set_interval/3 runs the callback until a clear" do
      test = self()
      counter = :counters.new(1, [])

      callback = fn tag ->
        :counters.add(counter, 1, 1)
        send(test, {:tick, tag, :counters.get(counter, 1)})
      end

      interval = Web.set_interval(callback, 1, [:tag])

      for count <- 1..5, do: assert_receive({:tick, :tag, ^count})
      :ok = Web.clear_interval(interval)

      # A callback that started before the clear can end after it.
      count = :counters.get(counter, 1)
      _last = Web.set_timeout(sender(test, :last), 20)
      assert_receive :last
      assert :counters.get(counter, 1) <= count + 1
    end

    test "a callback of an interval can clear the interval" do
      test = self()
      {:ok, holder} = Agent.start_link(fn -> nil end)

      interval =
        Web.set_interval(
          fn ->
            send(test, :tick)
            Web.clear_interval(Agent.get(holder, & &1))
          end,
          1
        )

      :ok = Agent.update(holder, fn _none -> interval end)
      assert_receive :tick
      _last = Web.set_timeout(sender(test, :last), 20)
      assert_receive :last
      refute_received :tick
    end

    # The host of the holder starts the process of each callback: the trace
    # shows that it starts the next process only after the end of the
    # callback.
    test "two callbacks of one interval never run at the same time" do
      test = self()

      callback = fn ->
        send(test, {:running, self()})

        receive do
          :go -> :ok
        end
      end

      holder =
        spawn(fn ->
          receive do
            :set -> send(test, {:interval, Web.set_interval(callback, 0)})
          end

          receive do
            :stop -> :ok
          end
        end)

      1 = :erlang.trace(holder, true, [:procs, :set_on_spawn])
      send(holder, :set)
      assert_receive {:interval, interval}
      assert_receive {:trace, ^holder, :spawn, host, _mfa}

      last =
        Enum.reduce(1..5, nil, fn round, _last ->
          assert_receive {:running, pid}
          assert_receive {:trace, ^host, :spawn, ^pid, _mfa}

          # Each trace message of the host is in the mailbox: the host
          # started no other process while the callback runs.
          delivered = :erlang.trace_delivered(host)
          assert_receive {:trace_delivered, ^host, ^delivered}
          refute_received {:trace, ^host, :spawn, _child, _mfa}

          if round < 5, do: send(pid, :go)
          pid
        end)

      :ok = Web.clear_interval(interval)
      ref = Signals.monitor(last)
      send(last, :go)
      assert_receive {:DOWN, ^ref, :process, ^last, :normal}
      refute_received {:running, _pid}
      send(holder, :stop)
    end

    test "the timers of a caller that stopped do not run" do
      test = self()

      caller =
        spawn(fn ->
          _timeout = Web.set_timeout(sender(test, :timeout), 30)

          _interval =
            Web.set_interval(
              fn ->
                send(test, {:tick, self()})

                receive do
                  :go -> :ok
                end
              end,
              0
            )

          send(test, :set)

          receive do
            :never -> :ok
          end
        end)

      assert_receive :set
      assert_receive {:tick, callback}
      ref = Signals.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}

      # The callback that runs ends: the interval does not run again.
      send(callback, :go)
      _last = Web.set_timeout(sender(test, :last), 60)
      assert_receive :last
      refute_received :timeout
      refute_received {:tick, _pid}
    end

    # The callback of the level n sets the timer of the level n + 1. The
    # timer of a callback of the level 6 or more waits 4 ms at least.
    test "a timer of a nesting level of more than 5 waits 4 ms at least" do
      test = self()

      chain = fn chain, level ->
        send(test, {:run, level, System.monotonic_time()})

        if level < 9 do
          send(test, {:set, level, System.monotonic_time()})
          _timer = Web.set_timeout(chain, 0, [chain, level + 1])
        end
      end

      _timer = Web.set_timeout(chain, 0, [chain, 1])

      for level <- 1..8 do
        assert_receive {:set, ^level, set}
        next = level + 1
        assert_receive {:run, ^next, run}
        if level > 5, do: assert(ms(run - set) >= 4, "level #{level}")
      end
    end

    # The interval does the timer initialization steps again in each task:
    # from its sixth callback, it waits 4 ms.
    test "an interval of 0 ms waits 4 ms after its sixth callback" do
      test = self()
      interval = Web.set_interval(fn -> send(test, {:tick, System.monotonic_time()}) end, 0)

      ticks =
        for _count <- 1..9 do
          assert_receive {:tick, time}
          time
        end

      :ok = Web.clear_interval(interval)

      for {start, next} <- ticks |> Enum.drop(5) |> Enum.zip(Enum.drop(ticks, 6)),
          do: assert(ms(next - start) >= 4)
    end

    test "the timers of a caller go away with the host when the caller stops" do
      test = self()

      caller =
        spawn(fn ->
          timeout = Web.set_timeout(fn -> :ok end, @hour)
          interval = Web.set_interval(fn -> :ok end, @hour)
          send(test, {:set, timeout, interval})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:set, timeout, interval}
      host = host(timeout)
      assert host(interval) == host
      trefs = trefs(host)
      assert length(trefs) == 2
      assert Enum.all?(trefs, &is_integer(:erlang.read_timer(&1)))

      # The host stops on the stop of `caller`, not on a signal of the test:
      # it must have the monitor before the kill.
      monitor = Signals.monitor(host)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^host, :normal}
      for tref <- trefs, do: assert(:erlang.read_timer(tref) == false)
    end

    test "a host with no timer stops, and the next timer starts a new host" do
      test = self()

      # A timer of 1 ms can end, and the host can stop, before the monitor.
      # Thus the timer has a long time, and the test sends the message of its
      # Erlang timer after the monitor. The monitor and the message come
      # from the test: the host gets them in this sequence.
      first = Web.set_timeout(sender(test, :first), @hour)
      [tref] = trefs(host(first))
      monitor = Process.monitor(host(first))
      send(host(first), {:timeout, tref, :fire})
      assert_receive :first
      assert_receive {:DOWN, ^monitor, :process, _host, :normal}

      second = Web.set_timeout(sender(test, :second), 1)
      assert host(second) != host(first)
      assert_receive :second

      # The clear of the last timer cancels the Erlang timer, and the host
      # stops.
      third = Web.set_timeout(sender(test, :third), @hour)
      [tref] = trefs(host(third))
      monitor = Process.monitor(host(third))
      :ok = Web.clear_timeout(third)
      assert_receive {:DOWN, ^monitor, :process, _host, :normal}
      assert :erlang.read_timer(tref) == false
    end

    # The callback clears its interval: the clear and the next timer go to
    # the host in this sequence, and the host reads the gate. A host that
    # stopped at the clear had no timer: the next timer starts a new host,
    # which stops at once.
    test "a clear from the callback of an interval leaves no timer" do
      test = self()

      for with_other <- [false, true] do
        other = if with_other, do: Web.set_timeout(fn -> :ok end, @hour)

        interval =
          Web.set_interval(
            fn ->
              send(test, {:running, self()})

              receive do
                {:clear, interval} -> :ok = Web.clear_interval(interval)
              end
            end,
            1
          )

        # With no other timer, the host stops on the clear of the process
        # of the interval, not on a signal of the test.
        host = host(interval)
        host_monitor = Signals.monitor(host)
        assert_receive {:running, pid}
        1 = :erlang.trace(pid, true, [:procs])
        monitor = Process.monitor(pid)
        send(pid, {:clear, interval})
        assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

        # With the other timer, the host stays and has only that timer.
        # With no other timer, the process started a new host.
        if other do
          assert [_tref] = trefs(host)
          assert trefs(host) == trefs(host(other))
          assert spawned(pid) == []
          :ok = Web.clear_timeout(other)
        else
          assert [new_host] = spawned(pid)
          monitor = Process.monitor(new_host)
          assert_receive {:DOWN, ^monitor, :process, ^new_host, _reason}
        end

        assert_receive {:DOWN, ^host_monitor, :process, ^host, :normal}
      end
    end

    test "a host stops when the process of its interval stops before the next timer" do
      test = self()

      interval =
        Web.set_interval(
          fn ->
            send(test, {:running, self()})

            receive do
              :never -> :ok
            end
          end,
          1
        )

      # The host stops on the stop of `pid`, not on a signal of the test.
      host = host(interval)
      monitor = Signals.monitor(host)
      assert_receive {:running, pid}
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^host, :normal}
    end

    test "an exception of a callback is reported, with no crash of the process" do
      id = ReportForwarder.attach(self())
      on_exit(fn -> ReportForwarder.detach(id) end)
      ref = make_ref()

      log =
        capture_log(fn ->
          message = "timer #{inspect(ref)}"
          _timer = Web.set_timeout(fn -> raise message end, 1)

          assert_receive {:report,
                          %ErrorEvent{error: %RuntimeError{message: ^message} = error} = event,
                          meta}

          assert event.filename == Path.relative_to_cwd(__ENV__.file)
          assert {^error, _stacktrace} = meta.crash_reason

          # The interval continues after an exception. Its callbacks after
          # the second throw no longer throw: no report comes after the end
          # of the capture.
          counter = :counters.new(1, [])

          interval =
            Web.set_interval(
              fn ->
                :counters.add(counter, 1, 1)
                if :counters.get(counter, 1) <= 2, do: throw({:thrown, ref})
              end,
              1
            )

          assert_receive {:report, %ErrorEvent{error: {:thrown, ^ref}}, _meta}
          assert_receive {:report, %ErrorEvent{error: {:thrown, ^ref}}, _meta}
          :ok = Web.clear_interval(interval)
        end)

      assert log =~ "The callback of a timer failed."
      refute log =~ "terminating"
    end
  end

  describe "with an event loop" do
    test "the callback is a task of the event loop, in the sequence of the timers" do
      test = self()
      :ok = EventLoop.enter(self())

      _b = Web.set_timeout(fn -> send(test, {:b, self(), EventLoop.current()}) end, 5)
      _a = Web.set_timeout(sender(test, :a), 0)
      _c = Web.set_timeout(sender(test, :c), 5)

      :ok = run_next_task()
      assert_received :a
      :ok = run_next_task()
      assert_received {:b, pid, ^test}
      assert pid != test
      :ok = run_next_task()
      assert_received :c
    end

    test "a clear stops the task of a timer that is in the queue" do
      test = self()
      :ok = EventLoop.enter(self())

      timer = Web.set_timeout(sender(test, :cleared), 0)
      assert_receive {:web_task, task}
      :ok = Web.clear_timeout(timer)
      ref = EventLoop.run(task)
      assert_receive {:web_task_done, ^ref, 0}
      refute_received :cleared
    end

    # The Erlang timers of one process send their messages in the sequence
    # of their ends: the task of the first timer would come first.
    test "a clear cancels the timer, thus its task does not come" do
      test = self()
      :ok = EventLoop.enter(self())

      first = Web.set_timeout(sender(test, :first), 50)
      :ok = Web.clear_timeout(first)
      _second = Web.set_timeout(sender(test, :second), 100)

      :ok = run_next_task()
      assert_received :second
      refute_received :first
    end

    test "an interval queues its next task after the end of its callback" do
      test = self()
      :ok = EventLoop.enter(self())

      interval = Web.set_interval(fn -> send(test, :tick) end, 0)
      :ok = run_next_task()
      assert_received :tick
      :ok = run_next_task()
      assert_received :tick

      :ok = Web.clear_interval(interval)
      assert_receive {:web_task, task}
      ref = EventLoop.run(task)
      assert_receive {:web_task_done, ^ref, 0}
      refute_received :tick
      refute_received {:web_task, _task}
    end

    # The listeners run in the process of the task, for the global object
    # of the caller.
    test "AbortSignal.timeout/1 aborts the signal in a task of the event loop" do
      test = self()
      :ok = EventLoop.enter(self())
      {:ok, group_leader} = StringIO.open("")
      previous = Process.group_leader()
      true = Process.group_leader(self(), group_leader)
      signal = Web.AbortSignal.timeout(0)
      true = Process.group_leader(self(), previous)

      Web.EventTarget.add_event_listener(signal, "abort", fn ->
        send(test, {:abort, EventLoop.host(), Process.group_leader()})
      end)

      assert_receive {:web_task, task}
      refute Web.AbortSignal.aborted?(signal)

      ref = EventLoop.run(task)
      assert_receive {:web_task_done, ^ref, 0}
      assert_received {:abort, {^test, nil}, ^group_leader}
      assert Web.AbortSignal.aborted?(signal)
      assert %Web.DOMException{name: "TimeoutError"} = Web.AbortSignal.reason(signal)
    end

    test "a task that fails is reported" do
      id = ReportForwarder.attach(self())
      on_exit(fn -> ReportForwarder.detach(id) end)
      ref = make_ref()

      log =
        capture_log(fn ->
          task = {Kernel, :throw, [{:task, ref}]}
          ref = EventLoop.run(task)
          assert_receive {:web_task_done, ^ref, 0}
        end)

      assert log =~ "A task of the event loop failed."
      assert_received {:report, %ErrorEvent{error: {:task, ^ref}}, _meta}
    end
  end
end
