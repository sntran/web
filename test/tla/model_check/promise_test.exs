defmodule Web.TLA.ModelCheck.PromiseTest do
  # The model check of the specifications of the promise, the event loop, the timers, and the console. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  describe "Promise" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("Promise"))
    end

    test "a promise that can settle two times is found" do
      assert_violates(SpecModel.check("Promise", bug("settle_two_times")), "SettleOnce")
    end

    test "a client that waits for a promise that stopped is found" do
      assert_violates(
        SpecModel.check("Promise", bug("owner_stop_keeps_waiters")),
        "NoLostWaiter"
      )
    end

    test "an outcome that is released before a client gets it is found" do
      assert_violates(SpecModel.check("Promise", bug("expire_before_delivery")), "KeptForOwner")
    end

    test "a report at the rejection, before code can handle the promise, is found" do
      assert_violates(SpecModel.check("Promise", bug("report_at_reject")), "NoFalseReport")
    end

    test "a rejection with no report is found" do
      assert_violates(SpecModel.check("Promise", bug("no_report")), "ReportsUnhandled")
    end

    test "a report of a handled promise is found" do
      assert_violates(SpecModel.check("Promise", bug("report_handled")), "NoFalseReport")
    end

    test "an await of a settled promise that does not handle it is found" do
      assert_violates(SpecModel.check("Promise", bug("await_not_handled")), "NoFalseReport")
    end

    test "a combinator that does not mark the promise as handled is found" do
      assert_violates(SpecModel.check("Promise", bug("no_mark")), "NoFalseReport")
    end

    test "a report of a rejection after the stop of the owner is found" do
      assert_violates(SpecModel.check("Promise", bug("report_late")), "NoFalseReport")
    end

    test "a promise that stops at an exit signal of a different process is found" do
      assert_violates(SpecModel.check("Promise", bug("stop_at_stray_exit")), "KeptWhilePending")
    end

    test "a watcher that handles the promise is found" do
      assert_violates(SpecModel.check("Promise", bug("watch_handles")), "ReportsUnhandled")
    end

    test "a look at the owner after the message to the watcher is found" do
      assert_violates(SpecModel.check("Promise", bug("tell_before_look")), "ReportsUnhandled")
    end

    test "a settlement that does not tell the watcher is found" do
      assert_violates(SpecModel.check("Promise", bug("watcher_not_told")), "WatcherTold")
    end
  end

  describe "Promise with the setting :unawaited_promise_timeout (audit L-30)" do
    @unawaited {"Unawaited = FALSE", "Unawaited = TRUE"}

    defp unawaited(replace \\ []), do: SpecModel.check("Promise", [@unawaited | replace])

    test "the design has all its properties" do
      assert_holds(unawaited())
    end

    test "a settled promise that does not stop when no client gets it is found" do
      assert_violates(unawaited([bug("no_unawaited")]), "UnawaitedStops")
    end

    test "a time that starts before the settlement is found" do
      assert_violates(unawaited([bug("unawaited_while_pending")]), "KeptWhilePending")
    end

    test "a time that stops a promise after its delivery is found" do
      assert_violates(unawaited([bug("unawaited_after_delivery")]), "UnawaitedOnlyUndelivered")
    end

    test "a stop with no report of a rejection that no code handled is found" do
      assert_violates(unawaited([bug("unawaited_no_report")]), "ReportsUnhandled")
    end

    test "an outcome that the linger time releases before a client gets it is found" do
      assert_violates(unawaited([bug("expire_before_delivery")]), "KeptForOwner")
    end
  end

  describe "TextDecoderState" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("TextDecoderState"))
    end

    test "a call with no process that does not check the owner is found" do
      assert_violates(SpecModel.check("TextDecoderState", bug("no_owner_check")), "OneState")
    end

    test "a call that keeps bytes and starts no process is found" do
      assert_violates(SpecModel.check("TextDecoderState", bug("no_start")), "OneState")
    end

    test "a start that replaces the state of a process that a different caller started is found" do
      assert_violates(SpecModel.check("TextDecoderState", bug("overwrite")), "OneState")
    end

    test "a process that stays with the initial state is found" do
      assert_violates(SpecModel.check("TextDecoderState", bug("keep_initial")), "NoIdleProcess")
    end

    test "a call that does not start again after the stop of the process is found" do
      assert_violates(
        SpecModel.check("TextDecoderState", bug("no_retry")),
        "ErrorOnlyAfterOwner"
      )
    end
  end

  describe "Acquisition" do
    # Two calls show each fault.
    defp acquisition_bug(name),
      do: SpecModel.check("Acquisition", [{"Calls = 3", "Calls = 2"}, bug(name)])

    test "the design has all its properties" do
      assert_holds(SpecModel.check("Acquisition"))
    end

    test "a waiter that sends its acquisition itself is found" do
      assert_violates(acquisition_bug("waiter_sends"), "InSequence")
    end

    test "a waiter that does not see the stop of the governor is found" do
      assert_violates(acquisition_bug("no_governor_monitor"), "EachSettles")
    end

    test "a waiter that does not see the stop of its promise is found" do
      assert_violates(acquisition_bug("no_promise_monitor"), "WaitersStop")
    end

    test "a waiter that monitors a different governor than the governor of its message is found" do
      assert_violates(acquisition_bug("two_lookups"), "EachSettles")
    end

    test "an acquisition with no governor that nothing tells to the waiter is found" do
      assert_violates(acquisition_bug("no_answer"), "EachSettles")
    end
  end

  describe "GovernorLife" do
    defp governor_life(changes), do: SpecModel.check("GovernorLife", changes)

    # Two callers show each fault.
    defp governor_life_bug(name),
      do: governor_life([{~s({"a", "b", "c"}), ~s({"a", "b"})}, bug(name)])

    test "the design has all its properties" do
      assert_holds(governor_life([]))
    end

    test "the design has all its properties with two acquisitions of each caller" do
      assert_holds(
        governor_life([
          {~s({"a", "b", "c"}), ~s({"a", "b"})},
          {"Calls = 1", "Calls = 2"},
          {"MaxGen = 3", "MaxGen = 4"}
        ])
      )
    end

    test "a process for each caller is found" do
      assert_violates(governor_life_bug("no_registry"), "OneProcess")
    end

    test "a stop with a token in use is found" do
      assert_violates(governor_life_bug("stop_with_token"), "NoLostCaller")
    end

    test "a second process that gives a token more than the limit is found" do
      result =
        governor_life([
          {~s({"a", "b", "c"}), ~s({"a", "b"})},
          {"Limit LazyStart NoLostCaller", "Limit"},
          bug("stop_with_token")
        ])

      assert_violates(result, "Limit")
    end

    test "a stop with an acquisition that waits is found" do
      result =
        governor_life([
          {~s({"a", "b", "c"}), ~s({"a", "b"})},
          {"Size = 1", "Size = 0"},
          bug("stop_with_waiter")
        ])

      assert_violates(result, "NoLostCaller")
    end

    test "an acquisition that a process loses at its stop is found" do
      assert_violates(governor_life_bug("no_answer"), "NoLostCaller")
    end

    test "a process that stays with no use is found" do
      assert_violates(governor_life_bug("no_stop"), "UnusedStops")
    end
  end

  describe "Disposal" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("Disposal"))
    end

    test "a block that starts with a value that is not disposable is found" do
      assert_violates(
        SpecModel.check("Disposal", bug("value_is_not_examined")),
        "BlockHasDisposableValue"
      )
    end

    test "a resource that stays after an error of the block is found" do
      assert_violates(SpecModel.check("Disposal", bug("no_disposal_after_error")), "AllReleased")
    end

    test "an error of a disposal that replaces the error of the block is found" do
      assert_violates(
        SpecModel.check("Disposal", bug("disposal_error_replaces")),
        "NoErrorIsLost"
      )
    end
  end

  describe "Console" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("Console"))
    end

    test "a message with no indent in a group is found" do
      assert_violates(SpecModel.check("Console", bug("no_indent")), "IndentIsDepth")
    end

    test "a depth of the groups below zero is found" do
      assert_violates(SpecModel.check("Console", bug("group_end_below_zero")), "TypeOK")
    end

    test "a timer that starts again is found" do
      assert_violates(
        SpecModel.check("Console", bug("time_starts_again")),
        "TimerIsNotStartedAgain"
      )
    end

    test "a timer that runs after its end is found" do
      assert_violates(
        SpecModel.check("Console", bug("time_end_keeps_timer")),
        "EndedTimerDoesNotRun"
      )
    end

    test "a counter that keeps its value after a reset is found" do
      assert_violates(
        SpecModel.check("Console", bug("count_reset_keeps_count")),
        "ResetCounterIsZero"
      )
    end
  end

  describe "EventLoop" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("EventLoop"))
    end

    test "an event that fires before the script added its listener is found" do
      assert_violates(
        SpecModel.check("EventLoop", bug("fire_at_once")),
        "ListenerGetsEvents"
      )
    end

    test "an engine that runs its last task first is found" do
      assert_violates(SpecModel.check("EventLoop", bug("lifo")), "InOrder")
    end

    test "an event loop that runs two tasks at a time is found" do
      assert_violates(SpecModel.check("EventLoop", bug("two_runs")), "OneRun")
    end

    test "a message 3 with no number of the new tasks is found" do
      assert_violates(SpecModel.check("EventLoop", bug("no_count")), "Balance")
    end

    test "an event after the stop of the holder is found" do
      assert_violates(SpecModel.check("EventLoop", bug("holder_ignored")), "NoEventAfterStop")
    end

    test "an event loop that does not monitor the engine during a task is found" do
      assert_violates(SpecModel.check("EventLoop", bug("no_monitor")), "LoopNotStuck")
    end

    test "an engine that does not monitor the event loop is found" do
      assert_violates(SpecModel.check("EventLoop", bug("no_loop_monitor")), "TasksEnd")
    end

    test "an engine that does not stop after the stop of the holder is found" do
      assert_violates(SpecModel.check("EventLoop", bug("keeps_running")), "EngineEnds")
    end
  end

  describe "Timers" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("Timers"))
    end

    test "a callback that does not read the gate is found" do
      assert_violates(SpecModel.check("Timers", bug("no_gate")), "NoLateCallback")
    end

    test "a callback that runs after the stop of the holder is found" do
      assert_violates(SpecModel.check("Timers", bug("no_holder_check")), "NoLateCallback")
    end

    test "an interval that starts its next timer before its callback is found" do
      assert_violates(SpecModel.check("Timers", bug("rearm_at_start")), "OneAtATime")
    end

    test "an interval that does not start its next timer is found" do
      assert_violates(SpecModel.check("Timers", bug("no_rearm")), "Repeats")
    end

    test "an interval that starts its next timer after a clear is found" do
      assert_violates(SpecModel.check("Timers", bug("skip_rearms")), "Quiet")
    end

    test "a clear that does not cancel the Erlang timer is found" do
      assert_violates(SpecModel.check("Timers", bug("no_cancel")), "Quiet")
    end

    test "a timer that stays after the stop of its holder is found" do
      assert_violates(SpecModel.check("Timers", bug("no_monitor")), "Quiet")
    end

    test "a host that stays with no timer is found" do
      assert_violates(SpecModel.check("Timers", bug("stays_idle")), "HostStops")
    end

    test "a host that stops while a process of an interval runs is found" do
      assert_violates(SpecModel.check("Timers", bug("drop_running")), "InHost")
    end
  end
end
