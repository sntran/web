defmodule Web.TLA.ModelCheckTest do
  # The model check of the TLA+ specifications in `tla/`. The checker is
  # `Accord.TLA.Checker`, in Elixir.
  #
  # Each specification has the constant `Bug`. The value "none" is the
  # design. Each other value removes one rule of the design, and a test makes
  # sure that a property finds it. Thus a property that cannot fail is found.
  use ExUnit.Case, async: true

  # A model check is work of the processor, with no wait. With a load
  # average of 6, the largest checks of each specification other than
  # WebLocks take up to 42 s. In a full run with a high load, a check can
  # take three times as long. The time limit stops only a check that does
  # not end: a check that passes does not wait longer. For WebLocks, see
  # its own time limit.
  @moduletag timeout: 300_000

  alias Web.Test.SpecModel

  defp bug(name), do: {~s(Bug = "none"), ~s(Bug = "#{name}")}

  defp assert_holds(result) do
    assert {:ok, %{distinct_states: states, warnings: []}} = result
    assert states > 1
  end

  defp assert_violates(result, property) do
    assert {:error, %{property: ^property, trace: [_ | _]}, _stats} = result
  end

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

  describe "ReleasedLock" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ReleasedLock"))
    end

    test "a request that gives a promise that stopped is found" do
      assert_violates(SpecModel.check("ReleasedLock", bug("no_alive_check")), "NoDeadPromise")
    end

    test "a release that drops the promise of the reader is found" do
      assert_violates(SpecModel.check("ReleasedLock", bug("drop_entry")), "IdentityKept")
    end

    test "a released promise that does not start its linger time is found" do
      assert_violates(SpecModel.check("ReleasedLock", bug("no_forget")), "EntryGoes")
    end

    test "a stream that does not monitor a released promise is found" do
      assert_violates(SpecModel.check("ReleasedLock", bug("no_monitor")), "NoStaleEntry")
    end

    test "a stream that keeps the entry after the stop of the promise is found" do
      assert_violates(SpecModel.check("ReleasedLock", bug("keep_entry")), "NoStaleEntry")
    end
  end

  describe "ByteTee" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ByteTee"))
    end

    # The two defects that tests found in the tee of a byte stream.
    test "a tee that forgets a pull during a read is found" do
      assert_violates(SpecModel.check("ByteTee", bug("lost_pull")), "ReadsEnd")
    end

    test "a tee that loses the buffer that a cancel of the source dropped is found" do
      assert_violates(SpecModel.check("ByteTee", bug("respond_dropped")), "NoLostBuffer")
    end
  end

  describe "TransformStream" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("TransformStream"))
    end

    test "the design with a readable high water mark of 1 has all its properties" do
      assert_holds(SpecModel.check("TransformStream", {"HWM = 0", "HWM = 1"}))
    end

    test "a second call of the transformer at the end is found" do
      assert_violates(
        SpecModel.check("TransformStream", bug("no_finish_promise")),
        "FinishOnce"
      )
    end

    test "a readable side that does not turn its backpressure on is found" do
      assert_violates(
        SpecModel.check("TransformStream", bug("no_backpressure_on")),
        "QueueBound"
      )
    end

    test "a write that waits after the end of the backpressure is found" do
      assert_violates(SpecModel.check("TransformStream", bug("no_release")), "Progress")
    end

    test "a held write that does not mark the cell of the backpressure is found" do
      assert_violates(SpecModel.check("TransformStream", bug("no_mark")), "Progress")
    end

    test "a constructor that returns before the end of start on the two sides is found" do
      assert_violates(
        SpecModel.check("TransformStream", bug("start_message")),
        "StartedForUse"
      )
    end

    test "a check and a mark of the cell in two steps are found" do
      assert_violates(
        SpecModel.check("TransformStream", bug("check_then_mark")),
        "OffWhenWanted"
      )
    end
  end

  describe "StreamLifetime" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("StreamLifetime"))
    end

    test "the design with the option :unread_timeout has all its properties" do
      assert_holds(
        SpecModel.check("StreamLifetime", {"UnreadLimit = FALSE", "UnreadLimit = TRUE"})
      )
    end

    test "an errored stream that stays because of its chunks is found" do
      assert_violates(
        SpecModel.check("StreamLifetime", bug("errored_keeps_chunks")),
        "CompleteStops"
      )
    end

    test "a stream that continues after all its processes is found" do
      result = SpecModel.check("StreamLifetime", bug("no_owner_rule"), deadlock: false)
      assert_violates(result, "NoOrphan")
    end

    test "a stream that discards chunks while a process holds the lock is found" do
      assert_violates(
        SpecModel.check("StreamLifetime", bug("owner_rule_ignores_lock")),
        "LockStopsOwnerRule"
      )
    end
  end

  describe "TransformLifetime" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("TransformLifetime"))
    end

    test "a side that does not tell the change of its lock is found" do
      assert_violates(SpecModel.check("TransformLifetime", bug("no_notify")), "CopyAgrees")
    end

    test "a side that does not monitor the other side is found" do
      assert_violates(SpecModel.check("TransformLifetime", bug("no_monitor")), "CopyAgrees")
    end

    test "a side that asks again after a denial is found" do
      assert_violates(
        SpecModel.check("TransformLifetime", bug("own_lock_only")),
        "DeniedKnowsLock"
      )
    end

    test "two sides that continue after all their processes are found" do
      assert_violates(SpecModel.check("TransformLifetime", bug("no_owner_rule")), "NoOrphan")
    end

    # The design before the handshake: a lock of the other side that is
    # still in a message does not keep the side.
    test "a side that ends with no handshake while a lock is in a message is found" do
      assert_violates(SpecModel.check("TransformLifetime", bug("no_handshake")), "KeptByLock")
    end

    test "a side that grants a lock while it waits for the answer is found" do
      assert_violates(SpecModel.check("TransformLifetime", bug("no_freeze")), "KeptByLock")
    end

    test "two sides that wait for each other in a blocking call are found" do
      assert_violates(SpecModel.check("TransformLifetime", bug("blocking_ask")), "AskAnswered")
    end
  end

  describe "LazyStream" do
    # A bug that needs no kill of a starter: the check is smaller.
    @no_kill {"Kills = 1", "Kills = 0"}
    @stream_kill [@no_kill, {"StreamKills = 0", "StreamKills = 1"}]
    @all_ops ~s(Ops = {"consumed", "canceled", "locked", "read"})
    @only_read {@all_ops, ~s(Ops = {"read"})}

    defp lazy_check(replace), do: SpecModel.check("LazyStream", replace)
    defp lazy_bug(name, replace \\ [@no_kill]), do: lazy_check([bug(name) | replace])

    test "the design has all its properties" do
      assert_holds(lazy_check(nil))
    end

    test "the design with a kill of a stream process has all its properties" do
      assert_holds(lazy_check(@stream_kill))
    end

    test "the design with a look at the state has all its properties" do
      assert_holds(lazy_check([{@all_ops, ~s(Ops = {"consumed", "read", "state"})}]))
    end

    test "the design with an enumeration has all its properties" do
      assert_holds(lazy_check([{@all_ops, ~s(Ops = {"enumerate", "locked", "read"})}]))
    end

    test "the design with an enumeration and a kill of a stream process has all its properties" do
      assert_holds(lazy_check([{@all_ops, ~s(Ops = {"enumerate", "read"})} | @stream_kill]))
    end

    test "an enumeration that does not end its lock is found" do
      enumerate_or_read = {@all_ops, ~s(Ops = {"enumerate", "read"})}

      assert_violates(
        lazy_bug("enumeration_keeps_lock", [enumerate_or_read]),
        "EnumerationUnlocks"
      )
    end

    test "an enumeration that closes the stream at its claim is found" do
      enumerate_or_read = {@all_ops, ~s(Ops = {"enumerate", "read"})}

      assert_violates(
        lazy_bug("enumeration_consumed_at_claim", [enumerate_or_read]),
        "LockedWhileRun"
      )
    end

    test "the code before the specification gives gone after a stop of the copy that starts" do
      assert_violates(lazy_bug("today"), "NoGoneWhileBytes")
    end

    test "copies that wait for a starter that stopped, with no new starter, are found" do
      assert_violates(lazy_bug("no_take_over", [@only_read]), "ReadEnds")
    end

    test "a stream process that stopped before a read and gives gone is found" do
      assert_violates(lazy_bug("dead_is_gone"), "NoGoneWhileBytes")
    end

    test "a read that does not set taken is found" do
      assert_violates(lazy_bug("pull_keeps_bytes"), "BytesOnce")
    end

    test "starters with no key are found" do
      assert_violates(lazy_bug("no_key"), "KeptForLock")
    end

    test "a claim that reads and then sets the cell is found" do
      assert_violates(lazy_bug("read_then_set"), "BytesOnce")

      assert_violates(
        lazy_bug("read_then_set", [@no_kill, {" BytesOnce", ""}]),
        "NoBytesAfterUse"
      )
    end

    test "a stream process that gets the bytes after a claim is found" do
      assert_violates(lazy_bug("closed_gets_bytes"), "BytesOnce")
    end

    test "a stream process that stops while a copy waits for its lock is found" do
      assert_violates(lazy_bug("no_keep"), "KeptForLock")
    end

    test "a disturb that does not take the bytes is found" do
      assert_violates(lazy_bug("disturb_keeps_bytes"), "BytesOnce")
    end

    test "a stream process that takes the bytes at its start is found" do
      assert_violates(lazy_bug("held_at_start"), "NoBytesAfterUse")

      no_use_property =
        {"PROPERTIES NoBytesAfterUse ReadEnds UselessStops", "PROPERTIES ReadEnds UselessStops"}

      assert_violates(lazy_bug("held_at_start", [@no_kill, no_use_property]), "NoGoneWhileBytes")
    end

    test "a second start of a stream process that crashes is found" do
      assert_violates(lazy_bug("unchecked_start", [@only_read]), "NoCrash")
    end

    test "a lock step that does not ask again after a kill of the process is found" do
      assert_violates(lazy_bug("lock_no_retry", @stream_kill), "NoGoneWhileBytes")
    end

    test "a stream process with no use that stays is found" do
      assert_violates(lazy_bug("stale_stays", [@only_read]), "UselessStops")
    end

    test "a claim from the state process, which a new stream process can have again, is found" do
      locked_or_read = {@all_ops, ~s(Ops = {"locked", "read"})}
      assert_violates(lazy_bug("process_claim", [locked_or_read | @stream_kill]), "BytesOnce")
    end

    test "a starter that sets readable and does not stop a stream process with no use is found" do
      assert_violates(lazy_bug("rollback_no_reap", [@only_read]), "UselessStops")
    end

    test "a look at the state that continues a start that stopped is found" do
      read_or_state = {@all_ops, ~s(Ops = {"read", "state"})}
      assert_violates(lazy_bug("state_takes_over", [read_or_state]), "StateHasNoEffect")
    end
  end

  describe "AbortSignal" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AbortSignal"))
    end

    test "an abort that does not go to the subscribers is found" do
      assert_violates(
        SpecModel.check("AbortSignal", bug("abort_skips_subscribers")),
        "AbortReachesSubscribers"
      )
    end

    test "a signal that stops while a process is subscribed is found" do
      assert_violates(
        SpecModel.check("AbortSignal", bug("stop_with_subscribers")),
        "NoFalseAbort"
      )
    end

    test "an unsubscribe that keeps the subscription is found" do
      assert_violates(
        SpecModel.check("AbortSignal", bug("unsubscribe_keeps_entry")),
        "SubscriptionsMatch"
      )
    end

    test "a signal that stops at the abort, before the steps of the abort, is found" do
      assert_violates(SpecModel.check("AbortSignal", bug("stop_at_mark")), "ServesSteps")
    end

    test "a signal that a listener or an abort algorithm does not keep is found" do
      assert_violates(SpecModel.check("AbortSignal", bug("use_not_kept")), "KeptForUse")
    end

    test "a signal that a dependent signal does not keep is found" do
      assert_violates(SpecModel.check("AbortSignal", bug("dependent_not_kept")), "KeptForUse")
    end

    test "a store that keeps the reason of an abort with no limit is found" do
      assert_violates(SpecModel.check("AbortSignal", bug("reason_forever")), "ReasonIsRemoved")
    end

    test "a signal that stays after the steps of the abort is found" do
      assert_violates(SpecModel.check("AbortSignal", bug("keeps_after_abort")), "AbortedStops")
    end

    test "a store that removes the reason while the steps of the abort run is found" do
      assert_violates(SpecModel.check("AbortSignal", bug("sweep_running")), "ReadIsRight")
    end

    test "a read that does not look at the life of the process of the signal is found" do
      assert_violates(SpecModel.check("AbortSignal", bug("read_no_alive_check")), "ReadIsRight")
    end
  end

  describe "LazySignal" do
    defp lazy_signal_bug(name, replace \\ []),
      do: SpecModel.check("LazySignal", [bug(name) | replace])

    test "the design has all its properties" do
      assert_holds(SpecModel.check("LazySignal"))
    end

    test "a constructor that starts the process of the signal is found" do
      assert_violates(lazy_signal_bug("eager"), "LazyStart")
    end

    test "copies that start their own processes, with no registry, are found" do
      assert_violates(lazy_signal_bug("no_registry"), "OneProcess")
    end

    test "a copy that does not keep the process for its operation is found" do
      assert_violates(lazy_signal_bug("no_keep"), "OpTakesEffect")
    end

    test "a process that stops while a copy keeps it is found" do
      assert_violates(lazy_signal_bug("stop_with_keeper"), "OpTakesEffect")
    end

    test "a copy that does not look again after the stop of the process is found" do
      assert_violates(lazy_signal_bug("no_retry"), "OpTakesEffect")
    end

    test "a copy that looks again after the abort is found" do
      assert_violates(lazy_signal_bug("retry_when_aborted"), "AddEnds")
    end

    test "a process that does not stop when it finds the source aborted is found" do
      assert_violates(lazy_signal_bug("init_ignores_aborted"), "RunningIsDependent")

      assert_violates(
        lazy_signal_bug("init_ignores_aborted", [{" RunningIsDependent", ""}]),
        "AbortedStops"
      )
    end

    test "a process that stops before its event is found" do
      assert_violates(lazy_signal_bug("stop_at_mark"), "FiresBeforeStop")
    end

    test "a process with no lifetime rule is found" do
      assert_violates(lazy_signal_bug("no_expire"), "NoOrphan")
    end

    test "dependent signals in the sequence of the starts of their processes are found" do
      assert_violates(lazy_signal_bug("order_by_start"), "EventOrder")
    end

    test "a process that can stop before the keep of the copy that started it is found" do
      assert_violates(lazy_signal_bug("no_start_keep"), "AddEnds")
    end
  end

  describe "LazyAny (audit M-11)" do
    defp lazy_any_bug(name), do: SpecModel.check("LazyAny", bug(name))

    test "the design has all its properties" do
      assert_holds(SpecModel.check("LazyAny"))
    end

    test "a read that gives the reason of the last abort is found" do
      assert_violates(lazy_any_bug("last_reason"), "FirstReason")
    end

    test "a read that puts a stopped source with no row after the rows is found" do
      assert_violates(lazy_any_bug("no_row_last"), "FirstReason")
    end

    test "a source that stops with no row in the store is found" do
      assert_violates(lazy_any_bug("no_stop_row"), "ReasonStable")
    end

    test "a process that takes the reason of the source that marks it is found" do
      assert_violates(lazy_any_bug("mark_given_reason"), "MarkReasonIsFirst")
    end

    test "a process that does not stop when it finds a source aborted is found" do
      assert_violates(lazy_any_bug("init_ignores_aborted"), "RunningIsDependent")
    end

    test "dependent signals in the sequence of the starts of their processes are found" do
      assert_violates(lazy_any_bug("order_by_start"), "EventOrder")
    end

    test "processes that add themselves to the sources in different sequences are found" do
      assert_violates(lazy_any_bug("unsorted_adds"), "AbortEnds")
    end

    test "a process that stays while the process that made the signal is alive is found" do
      assert_violates(lazy_any_bug("keep_with_owner"), "UnusedStops")
    end

    test "a source that keeps a stopped process in its list is found" do
      assert_violates(lazy_any_bug("no_remove"), "NoStaleDependent")
    end
  end

  describe "ListenerSignal (audit M-11)" do
    @remote {"Remote = FALSE", "Remote = TRUE"}

    defp listener_signal_bug(name), do: SpecModel.check("ListenerSignal", bug(name))

    defp remote_listener_signal_bug(name),
      do: SpecModel.check("ListenerSignal", [@remote, bug(name)])

    test "the design has all its properties" do
      assert_holds(SpecModel.check("ListenerSignal"))
    end

    test "the design with a signal on a different node has all its properties" do
      assert_holds(SpecModel.check("ListenerSignal", @remote))
    end

    test "a store that does not read the signal at the add is found" do
      assert_violates(listener_signal_bug("no_store_check"), "AbortRemoves")
    end

    test "an algorithm that belongs to the adder, and stays after the stop of the target, is found" do
      assert_violates(listener_signal_bug("adder_owner"), "NoStaleAlgorithm")
    end

    test "an algorithm that the stop of the adder removes is found" do
      assert_violates(listener_signal_bug("drop_at_adder_stop"), "AbortRemoves")
    end

    test "a signal that does not monitor the target of an algorithm is found" do
      assert_violates(listener_signal_bug("no_target_monitor"), "NoStaleAlgorithm")
    end

    test "an adder that keeps the algorithm of a listener that the store has already is found" do
      assert_violates(listener_signal_bug("no_remove_on_exists"), "NoStaleAlgorithm")
    end

    # For a signal on the node of the store, the read of the store at the add
    # finds each abort before the add: only a signal on a different node
    # needs the read of the adder after the add.
    test "an adder that does not read the signal after the add is found" do
      assert_violates(remote_listener_signal_bug("no_post_check"), "AbortRemoves")
    end

    test "a handle that the store gets after the add of the listener is found" do
      assert_violates(listener_signal_bug("handle_after_add"), "NoStaleAlgorithm")
    end

    test "a store that does not remove the algorithm when its listener goes is found" do
      assert_violates(listener_signal_bug("no_cast"), "NoStaleAlgorithm")
    end

    test "a signal that keeps the monitor of an owner with no algorithm is found" do
      assert_violates(listener_signal_bug("no_demonitor"), "UnusedStops")
    end

    test "a remove of an algorithm with a number that a process can guess is found" do
      assert_violates(listener_signal_bug("guessable"), "AbortRemoves")
    end
  end

  describe "AbortSteps" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AbortSteps"))
    end

    test "a dependent signal that is not aborted before the listeners run is found" do
      assert_violates(SpecModel.check("AbortSteps", bug("dependent_late")), "DependentMarked")
    end

    test "an event before the abort algorithms is found" do
      assert_violates(SpecModel.check("AbortSteps", bug("event_first")), "AlgorithmsFirst")
    end

    test "an event at the dependent signal before the event at the signal is found" do
      assert_violates(SpecModel.check("AbortSteps", bug("dependent_first")), "SignalFirst")
    end

    test "a second abort that fires the event again is found" do
      assert_violates(SpecModel.check("AbortSteps", bug("abort_twice")), "StepsOnce")
    end

    test "a signal that stops at the mark, before its listeners run, is found" do
      assert_violates(SpecModel.check("AbortSteps", bug("stop_at_mark")), "ListenerHears")
    end

    test "a signal that stays after the stop of the process of the steps is found" do
      assert_violates(SpecModel.check("AbortSteps", bug("ignore_caller_stop")), "AbortedStops")
    end

    test "an abort later that returns before the mark is found" do
      assert_violates(SpecModel.check("AbortSteps", bug("later_unmarked")), "ReturnedAborted")
    end

    test "an abort that returns before its steps is found" do
      assert_violates(
        SpecModel.check("AbortSteps", bug("now_returns_first")),
        "StepsBeforeReturn"
      )
    end
  end

  describe "AbortTimeouts" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AbortTimeouts"))
    end

    test "an abort that does not wait for the abort that runs is found" do
      assert_violates(SpecModel.check("AbortTimeouts", bug("no_wait")), "InSequence")
    end

    test "a sequence with no rule for the same end time is found" do
      assert_violates(SpecModel.check("AbortTimeouts", bug("unordered_ties")), "InSequence")
    end

    test "a maker that does not start a new server is found" do
      assert_violates(SpecModel.check("AbortTimeouts", bug("no_restart")), "Aborts")
    end

    test "a server that does not look at the sequence after a signal stopped is found" do
      assert_violates(SpecModel.check("AbortTimeouts", bug("no_check_after_drop")), "Aborts")
    end

    test "a server that stays with no timeout is found" do
      assert_violates(SpecModel.check("AbortTimeouts", bug("stays_when_empty")), "Stops")
    end
  end

  describe "EventTarget" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("EventTarget"))
    end

    test "a pass that calls a listener that came into the list during the pass is found" do
      assert_violates(SpecModel.check("EventTarget", bug("no_clone")), "ClonedOnly")
    end

    test "a listener of a process that stopped is found" do
      assert_violates(
        SpecModel.check("EventTarget", bug("keep_dead_listeners")),
        "ListenersOfLive"
      )
    end

    test "a listener that belongs only to the process that added it first is found" do
      assert_violates(SpecModel.check("EventTarget", bug("first_owner")), "KeptForAdder")
    end

    test "a target that stops while it has a listener is found" do
      assert_violates(SpecModel.check("EventTarget", bug("no_listener_rule")), "KeptForUse")
    end

    test "a target that stays with no use is found" do
      assert_violates(SpecModel.check("EventTarget", bug("stays_unused")), "UnusedStops")
    end

    test "a dispatch with one pass is found" do
      assert_violates(SpecModel.check("EventTarget", bug("one_pass")), "CaptureFirst")
    end

    test "a call of a listener that was removed is found" do
      assert_violates(
        SpecModel.check("EventTarget", bug("no_removed_check")),
        "RemovedNotCalled"
      )
    end

    test "a listener with once that stays in the list is found" do
      assert_violates(SpecModel.check("EventTarget", bug("once_kept")), "OnceOnce")
    end

    test "a dispatch in the dispatch of the same event is found" do
      assert_violates(SpecModel.check("EventTarget", bug("no_dispatch_flag")), "CalledOnce")
    end

    # The old steps of a message port and a broadcast channel.
    test "a listener with once that is removed after its call is found" do
      assert_violates(SpecModel.check("EventTarget", bug("once_after_call")), "OnceOnce")
    end

    test "a listener with passive that cancels the event is found" do
      assert_violates(
        SpecModel.check("EventTarget", bug("passive_ignored")),
        "PassiveNoCancel"
      )
    end

    test "a dispatch that gives true for an event that a listener canceled is found" do
      assert_violates(
        SpecModel.check("EventTarget", bug("result_always_true")),
        "ResultTells"
      )
    end

    test "a dispatch of an event that is not initialized is found" do
      assert_violates(
        SpecModel.check("EventTarget", bug("no_initialized_check")),
        "InitializedOnly"
      )
    end
  end

  describe "MessagePort" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("MessagePort"))
    end

    test "the design has all its properties with more messages and more transfers" do
      larger = [{"MaxMessages = 2", "MaxMessages = 3"}, {"MaxTransfers = 1", "MaxTransfers = 2"}]
      assert_holds(SpecModel.check("MessagePort", larger))
    end

    test "a message that is lost in a transfer is found" do
      assert_violates(
        SpecModel.check("MessagePort", bug("returned_item_is_lost")),
        "NothingLost"
      )
    end

    test "a transfer that changes the sequence of the messages is found" do
      assert_violates(
        SpecModel.check("MessagePort", bug("returned_item_to_tail")),
        "MessagesInOrder"
      )
    end

    test "a listener process that ignores its gate is found" do
      assert_violates(SpecModel.check("MessagePort", bug("no_gate")), "MessageOnlyAfterStart")
    end

    test "a port that waits with no end for a stopped listener process is found" do
      assert_violates(SpecModel.check("MessagePort", bug("no_answer_at_closed_gate")), "Drains")
    end

    test "a close that drops the messages on their way to the other port is found" do
      assert_violates(SpecModel.check("MessagePort", bug("close_drops_sent")), "SentNotLost")
    end

    test "the design has all its properties when a different process sends answers" do
      assert_holds(SpecModel.check("MessagePort", {"Forge = FALSE", "Forge = TRUE"}))
    end

    test "an answer of a different process with the tag of a counter is found" do
      assert_violates(
        SpecModel.check("MessagePort", [bug("counter_tag"), {"Forge = FALSE", "Forge = TRUE"}]),
        "NothingLost"
      )
    end
  end

  describe "BroadcastChannel" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("BroadcastChannel"))
    end

    test "the design has all its properties when no channel is slow" do
      assert_holds(SpecModel.check("BroadcastChannel", {"Slow = {c3}", "Slow = {}"}))
    end

    test "a channel that gets its own message is found" do
      assert_violates(
        SpecModel.check("BroadcastChannel", bug("message_to_sender")),
        "NoMessageToSender"
      )
    end

    test "one dispatcher that waits for a slow channel is found" do
      assert_violates(
        SpecModel.check("BroadcastChannel", bug("one_dispatcher")),
        "NoWaitForSlowChannel"
      )
    end

    test "a closed channel that delivers a message is found" do
      assert_violates(
        SpecModel.check("BroadcastChannel", bug("closed_channel_delivers")),
        "NoMessageAfterClose"
      )
    end
  end

  describe "EventSource" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("EventSource"))
    end

    test "the design has all its properties with three IDs" do
      assert_holds(
        SpecModel.check("EventSource", {~s(Ids = {"", "a"}), ~s(Ids = {"", "a", "b"})})
      )
    end

    test "an event open after close is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("open_after_close")),
        "NoEventAfterClose"
      )
    end

    test "a message after close is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("event_after_close")),
        "NoEventAfterClose"
      )
    end

    test "a second fetch while one is active is found" do
      assert_violates(SpecModel.check("EventSource", bug("keep_fetch")), "OneFetch")
    end

    test "an error that does not change the ready state is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("no_connecting_on_error")),
        "ReadyState"
      )
    end

    test "a reconnection after a failure of the connection is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("reconnect_after_fail")),
        "NoReconnectAfterFail"
      )
    end

    test "a reconnection that does not examine the ready state is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("no_ready_check")),
        "NoFetchAfterClose"
      )
    end

    test "a request with no Last-Event-ID is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("no_last_event_id")),
        "LastEventIdSent"
      )
    end

    test "a last event ID that changes after the check for empty data is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("id_after_empty_check")),
        "IdFollowsStream"
      )
    end

    test "an event of a body that ended is found" do
      assert_violates(SpecModel.check("EventSource", bug("stale_body")), "EventOrder")
    end

    test "a timer that stays after the close is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("timer_after_close")),
        "StoppedIsClean"
      )
    end

    test "a process that does not stop at the close is found" do
      assert_violates(SpecModel.check("EventSource", bug("close_ignored")), "CloseStops")
    end

    # The fault of ES-3 of the security audit: each wait is the
    # reconnection time, also after failed attempts.
    test "a wait with no backoff after failed attempts is found" do
      assert_violates(SpecModel.check("EventSource", bug("no_backoff")), "Backoff")
    end

    test "a backoff with no limit is found" do
      assert_violates(SpecModel.check("EventSource", bug("no_cap")), "WaitBound")
    end

    test "a count of failed attempts that an open connection does not reset is found" do
      assert_violates(SpecModel.check("EventSource", bug("no_reset")), "Backoff")

      # The invariant finds it too: the wait after the end of the body.
      no_backoff_property = {"    CloseStops\n    Backoff", "    CloseStops"}

      assert_violates(
        SpecModel.check("EventSource", [bug("no_reset"), no_backoff_property]),
        "WaitAfterOpen"
      )
    end

    test "a reconnection after an event that is too large is found" do
      assert_violates(
        SpecModel.check("EventSource", bug("reconnect_after_too_large")),
        "NoReconnectAfterFail"
      )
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

  describe "Performance" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("Performance"))
    end

    test "a measure that makes a mark impossible to find is found" do
      assert_violates(SpecModel.check("Performance", bug("measure_hides_mark")), "MarkIsFound")
    end

    test "a measure that uses the first mark with a name is found" do
      assert_violates(
        SpecModel.check("Performance", bug("measure_uses_first_mark")),
        "MeasureUsesLastMark"
      )
    end

    test "a clear of the marks that removes measures is found" do
      assert_violates(
        SpecModel.check("Performance", bug("clear_marks_removes_measures")),
        "ClearKeepsTheOtherType"
      )
    end
  end

  describe "PerformanceObserver" do
    # One call of observe: the check of each Bug value stays fast.
    defp observer_bug(name), do: [bug(name), {"MaxObserves = 2", "MaxObserves = 1"}]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("PerformanceObserver"))
    end

    test "a mark of the callback in the timeline of the callback process is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("callback_own_timeline")),
        "OneTimeline"
      )
    end

    test "a write that only the server does, which a read of the same process does not see, is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("write_by_cast")),
        "ReadYourWrites"
      )
    end

    test "a write of the callback that the copy of the global object does not see is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("no_counter")),
        "CopyIsCurrent"
      )
    end

    # A buffered observe of the callback, while an entry of the global
    # object is on its way to the server: two calls of observe.
    test "a buffered observe that copies an entry before its queue step is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", bug("buffered_not_queued")),
        "OneDeliveryPath"
      )
    end

    test "a server that adds an entry of a type that the observer does not observe is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("no_filter")),
        "OnlyObservedEntries"
      )
    end

    test "a take_records that does not empty the buffer is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("take_keeps_buffer")),
        "EachCopyOnce"
      )
    end

    test "a callback with no entries is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("empty_callback")),
        "CallbackHasEntries"
      )
    end

    test "a task with no entries that clears the flag of the dropped entries count is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("empty_task_clears_count")),
        "CountAfterObserve"
      )
    end

    test "a server that sends a task while the callback process has one is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("push_task")),
        "OneTask"
      )
    end

    test "a flag that does not keep a task for the end of the running task is found" do
      assert_violates(SpecModel.check("PerformanceObserver", observer_bug("no_flag")), "Drains")
    end

    test "a task that takes the entries when the server sends it is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("take_at_queue")),
        "TakeRecordsTakesAll"
      )
    end

    test "a disconnect that does not empty the buffer is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("disconnect_keeps_buffer")),
        "NothingAfterDisconnect"
      )
    end

    test "a task that sets the flag down at its end is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("flag_at_end")),
        "Drains"
      )
    end

    test "a task that does not set the flag down is found" do
      assert_violates(SpecModel.check("PerformanceObserver", observer_bug("flag_stays")), "Rests")
    end

    test "a server that does not stop with its global object is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("no_monitor")),
        "StopsWithGlobal"
      )
    end
  end

  describe "ResourceTiming" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ResourceTiming"))
    end

    test "an entry that goes to the buffer while the event is pending is found" do
      assert_violates(
        SpecModel.check("ResourceTiming", bug("no_pending_check")),
        "SecondaryFirst"
      )
    end

    test "an observer that does not get the entries of the secondary buffer is found" do
      assert_violates(
        SpecModel.check("ResourceTiming", bug("observe_only_buffered")),
        "ObserverGetsEach"
      )
    end

    test "a buffer full task for each entry of the secondary buffer is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("fire_each_entry")), "OneFullTask")
    end

    test "a dropped entry that is not in the dropped entries count is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("no_count")), "CountCoversDrops")
    end

    test "an event while the buffer has space is found" do
      assert_violates(
        SpecModel.check("ResourceTiming", bug("event_with_space")),
        "EventOnlyWhenFull"
      )
    end

    test "a task that ends with the secondary buffer and the flag, as the text says, is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("keep_secondary")), "Settles")
    end

    test "a task that ends after one round is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("no_loop")), "SecondaryHasFlag")
    end
  end

  describe "ResourceTimingBuffer" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ResourceTimingBuffer"))
    end

    test "a place that the process does not take in the step that reads it is found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("no_reserve")),
        "NoOverCommit"
      )
    end

    test "a row with the generation of its write, not of its place, is found" do
      assert_violates(SpecModel.check("ResourceTimingBuffer", bug("no_gen")), "SizeMatches")
    end

    test "an end of the body before the row is found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("end_before_write")),
        "ReadAfterEnd"
      )
    end

    test "rows that stay after the stop of the global object are found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("rows_stay")),
        "NoRowsAfterStop"
      )
    end

    test "a read of the server after the place is found" do
      assert_violates(SpecModel.check("ResourceTimingBuffer", bug("late_server")), "QueuedOnce")
    end

    test "a drop of an entry of a global object with a server is found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("drop_with_server")),
        "QueuedEach"
      )
    end

    test "a buffered observe that gets the entries on their way to the server is found" do
      assert_violates(SpecModel.check("ResourceTimingBuffer", bug("observe_sent")), "GotOnce")
    end
  end

  describe "ResponseBody" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ResponseBody"))
    end

    test "the design has all its properties with a larger queue" do
      assert_holds(SpecModel.check("ResponseBody", {"Limit = 1", "Limit = 2"}))
    end

    test "a body that is not complete, but looks complete, is found" do
      assert_violates(
        SpecModel.check("ResponseBody", bug("close_on_failure")),
        "FullBodyOrError"
      )
    end

    test "a reader that waits with no end when the holder stops is found" do
      assert_violates(SpecModel.check("ResponseBody", bug("no_source_watch")), "ReaderGetsAnEnd")
    end

    test "a reader that waits with no end when the holder ignores a failure is found" do
      assert_violates(
        SpecModel.check("ResponseBody", bug("failure_ignored")),
        "ReaderGetsAnEnd"
      )
    end

    test "a holder that reads with no backpressure is found" do
      assert_violates(SpecModel.check("ResponseBody", bug("no_backpressure")), "BufferBounded")
    end

    test "a connection that stays after a cancel is found" do
      assert_violates(
        SpecModel.check("ResponseBody", bug("cancel_ignored")),
        "CancelClosesConnection"
      )
    end

    # The fault of a version before: the holder did not monitor the process
    # of a read of all the bytes, and read the full body after its stop.
    test "a holder that reads the body for a read of all the bytes that stopped is found" do
      assert_violates(
        SpecModel.check("ResponseBody", bug("taker_unwatched")),
        "TakerStopEndsReads"
      )
    end
  end

  describe "ConnectionPool" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ConnectionPool"))
    end

    test "a pool with no limit is found" do
      assert_violates(SpecModel.check("ConnectionPool", bug("no_limit")), "SlotsBounded")
    end

    test "a slot that stays after its process stopped is found" do
      assert_violates(SpecModel.check("ConnectionPool", bug("no_down_cleanup")), "SlotsMatch")
    end

    test "a connection that goes idle while a process waits is found" do
      assert_violates(
        SpecModel.check("ConnectionPool", bug("serve_ignored")),
        "WaitOnlyWhenFull"
      )
    end

    # The fault of a version before: a pool and its idle connections
    # stayed with no limit of time.
    test "a pool that does not stop when nothing uses it is found" do
      assert_violates(
        SpecModel.check("ConnectionPool", bug("no_idle_stop")),
        "UnusedPoolStops"
      )
    end

    test "a request that fails when the pool stops before it gets the request is found" do
      assert_violates(SpecModel.check("ConnectionPool", bug("down_fails")), "NoFailure")
    end

    test "a pool that stops with connections in use is found" do
      assert_violates(SpecModel.check("ConnectionPool", bug("stop_in_use")), "SlotsMatch")
    end

    # The fault of a version before: a request waited with no time limit,
    # and a server that kept the connections of the origin kept it.
    test "a wait with no time limit is found" do
      assert_violates(SpecModel.check("ConnectionPool", bug("no_wait_limit")), "WaitersServed")
    end

    test "a process that waits for a pool that stopped with a failure is found" do
      assert_violates(SpecModel.check("ConnectionPool", bug("crash_unwatched")), "QueueMatch")
    end
  end

  describe "RequestRetry" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("RequestRetry"))
    end

    # RFC 9110, section 9.2.2: the server can have done the first attempt.
    test "a request that is not idempotent and goes again after its write is found" do
      assert_violates(SpecModel.check("RequestRetry", bug("retry_after_write")), "AtMostOnce")
    end

    # A server that closes each idle connection of the pool gets the
    # request one time for each connection.
    test "new attempts with no limit are found" do
      assert_violates(SpecModel.check("RequestRetry", bug("no_retry_limit")), "RetryLimit")
    end

    test "a request that the server did not get and that does not go again is found" do
      assert_violates(
        SpecModel.check("RequestRetry", bug("idempotent_only")),
        "FailsOnlyWhenUnsafe"
      )
    end
  end

  describe "RequestFraming" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("RequestFraming"))
    end

    test "a client that does not count the bytes of a body from a stream is found" do
      assert_violates(SpecModel.check("RequestFraming", bug("no_count")), "NoExtraBytes")
    end

    test "a client that does not check the count at the end of the stream is found" do
      assert_violates(
        SpecModel.check("RequestFraming", bug("end_unchecked")),
        "EachRequestEnds"
      )
    end

    test "a connection with Connection: close that goes back to the pool is found" do
      assert_violates(SpecModel.check("RequestFraming", bug("close_reused")), "CloseNotReused")
    end

    test "a request that fails and gives its connection back to the pool is found" do
      assert_violates(SpecModel.check("RequestFraming", bug("fail_reused")), "FailClosed")
    end
  end

  describe "SocketFlow" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("SocketFlow"))
    end

    test "the design has all its properties with a larger limit" do
      assert_holds(SpecModel.check("SocketFlow", [{"Limit = 2", "Limit = 3"}]))
    end

    test "a process that asks while a message is in its mailbox is found" do
      assert_violates(SpecModel.check("SocketFlow", bug("ask_with_message")), "MailboxBounded")
    end

    test "a process that reads with no limit is found" do
      assert_violates(SpecModel.check("SocketFlow", bug("no_backpressure")), "BufferBounded")
    end

    test "a process that does not keep its flag when it asks is found" do
      assert_violates(SpecModel.check("SocketFlow", bug("lose_flag")), "FlagMatchesSocket")
    end

    test "a process that reads its socket after the end of the response is found" do
      assert_violates(SpecModel.check("SocketFlow", bug("ask_after_end")), "NoReadAfterEnd")
    end
  end

  describe "DecoderWork" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("DecoderWork"))
    end

    test "the design has all its properties with more chunks" do
      constants = [{"Chunks = 2", "Chunks = 3"}, {"MaxWork = 4", "MaxWork = 3"}]
      assert_holds(SpecModel.check("DecoderWork", constants))
    end

    test "a pull that does all the work of a chunk is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("no_yield")), "AbortPrompt")
    end

    test "a budget that counts only the bytes of the input is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("input_bytes")), "AbortPrompt")
    end

    test "a drain that gives each pull its own budget is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("pull_budget")), "AbortPrompt")
    end

    test "a message decode that does not pull again is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("no_resume")), "DecodeEnds")
    end

    test "a yield that does not look at the flag is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("double_yield")), "MailboxBounded")
    end

    test "a yield that sets the flag and sends no message is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("lost_yield")), "FlagMatchesMailbox")
    end

    # With a large MaxIdle, the decoder does not wait for a reader: the
    # check finds the work of two chunks in the decoder.
    test "a process that reads its socket while the decoder has work is found" do
      constants = [bug("ask_while_busy"), {"MaxIdle = 2", "MaxIdle = 9"}]
      assert_violates(SpecModel.check("DecoderWork", constants), "InputBounded")
    end

    test "a decoder that does not wait for a reader after the work with no output is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("no_idle_bound")), "IdleBounded")
    end

    test "a decoder that waits while a reader waits for output is found" do
      assert_violates(SpecModel.check("DecoderWork", bug("pause_while_waiting")), "DecodeEnds")
    end
  end

  describe "SocketClose" do
    @half_open {"HalfOpen = FALSE", "HalfOpen = TRUE"}

    test "the design has all its properties" do
      assert_holds(SpecModel.check("SocketClose"))
    end

    test "the design has all its properties with allowHalfOpen" do
      assert_holds(SpecModel.check("SocketClose", [@half_open]))
    end

    test "a cancel of the readable side that closes the socket is found" do
      assert_violates(SpecModel.check("SocketClose", bug("cancel_closes")), "ClosedFulfils")
    end

    test "a close of the writable side that closes the socket is found" do
      assert_violates(SpecModel.check("SocketClose", bug("writer_close_closes")), "ClosedFulfils")
    end

    test "an option allowHalfOpen with no effect is found" do
      assert_violates(
        SpecModel.check("SocketClose", [@half_open, bug("half_open_ignored")]),
        "HalfOpenStays"
      )
    end

    test "a close that keeps a pending opened is found" do
      assert_violates(SpecModel.check("SocketClose", bug("close_keeps_opened")), "OpenedSettled")
    end

    test "a startTls() that keeps the first socket open is found" do
      assert_violates(
        SpecModel.check("SocketClose", bug("upgrade_keeps_first_open")),
        "FirstSocketClosed"
      )
    end

    test "a write during the connect that reads its error from closed is found" do
      assert_violates(SpecModel.check("SocketClose", bug("write_reads_closed")), "WriteError")
    end

    test "a close by the peer that rejects the write in flight is found" do
      assert_violates(
        SpecModel.check("SocketClose", bug("close_rejects_flight")),
        "FlightResult"
      )
    end
  end

  describe "ServerExchange" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ServerExchange"))
    end

    test "a failure that does not abort the signal is found" do
      assert_violates(
        SpecModel.check("ServerExchange", bug("no_abort_on_failure")),
        "AbortWhenIncomplete"
      )
    end

    test "a read that waits after the stop of the handler is found" do
      assert_violates(SpecModel.check("ServerExchange", bug("read_waits")), "ReadAnswered")
    end

    test "a conn that does not serve reads during the body of the response is found" do
      assert_violates(
        SpecModel.check("ServerExchange", bug("no_reads_while_streaming")),
        "ReadAnswered"
      )
    end

    test "a failure after the head that ends the body is found" do
      assert_violates(SpecModel.check("ServerExchange", bug("end_on_failure")), "CompleteFromEnd")
    end

    test "an abort after the end of the response is found" do
      assert_violates(
        SpecModel.check("ServerExchange", bug("abort_after_end")),
        "NoAbortAfterComplete"
      )
    end

    test "a failed read before the head that ends the exchange is found" do
      assert_violates(
        SpecModel.check("ServerExchange", bug("end_on_read_failure")),
        "ReadAnswered"
      )
    end
  end

  describe "ServerListener" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ServerListener"))
    end

    test "the design has all its properties for TCP" do
      assert_holds(SpecModel.check("ServerListener", {"Tls = TRUE", "Tls = FALSE"}))
    end

    test "an acceptor that keeps a transport after a failed give is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("no_close_on_failed_give")),
        "NoOrphan"
      )
    end

    test "a connection process that waits for an acceptor that stopped is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("go_waits_for_stopped_acceptor")),
        "GoEnds"
      )
    end

    test "a call of the handler before the handshake is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("call_before_open")),
        "HandlerAfterOpen"
      )
    end

    test "a failure of the handler that keeps the connection open is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("keep_open_on_failure")),
        "FailureCloses"
      )
    end

    test "a server of the socket that waits for its transport after the stop of C is found" do
      result = SpecModel.check("ServerListener", bug("handover_waits"), deadlock: false)
      assert_violates(result, "ServerFollowsHolder")
    end

    test "connections that stay after the stop of the listener are found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("connections_outside_listener")),
        "StopEnds"
      )
    end
  end

  describe "Http2Settings" do
    # One length of the time limit: the acknowledgement comes before the
    # limit.
    @long_limit {"Lengths = {-1, 0, 1}", "Lengths = {1}"}

    test "the design has all its properties" do
      assert_holds(SpecModel.check("Http2Settings"))
    end

    test "the design has all its properties with a longer time and longer limits" do
      constants = [
        {"MaxTime = 2", "MaxTime = 3"},
        {"Lengths = {-1, 0, 1}", "Lengths = {0, 2, 3}"}
      ]

      assert_holds(SpecModel.check("Http2Settings", constants))
    end

    test "a client that does not examine the time limit is found" do
      assert_violates(SpecModel.check("Http2Settings", bug("no_check")), "LateIsError")
    end

    test "a message at the time of the limit that is not an error is found" do
      assert_violates(SpecModel.check("Http2Settings", bug("limit_excluded")), "LateIsError")
    end

    test "a time limit that stays after the acknowledgement is found" do
      assert_violates(SpecModel.check("Http2Settings", bug("ack_ignored")), "TimeoutIsLate")

      assert_violates(
        SpecModel.check("Http2Settings", [@long_limit, bug("ack_ignored")]),
        "NoLimitAfterAck"
      )
    end

    test "a check of the limit before the frames of the message is found" do
      assert_violates(
        SpecModel.check("Http2Settings", bug("check_before_frames")),
        "TimeoutIsLate"
      )
    end

    test "a time limit that starts at the start of the connect is found" do
      assert_violates(
        SpecModel.check("Http2Settings", bug("limit_from_connect")),
        "TimeoutIsLate"
      )
    end

    test "a connection with no time limit that gives SETTINGS_TIMEOUT is found" do
      assert_violates(SpecModel.check("Http2Settings", bug("no_limit_is_zero")), "TimeoutIsLate")
    end

    test "a value of a subsequent SETTINGS frame that the client uses is found" do
      assert_violates(
        SpecModel.check("Http2Settings", bug("later_value_used")),
        "FirstValueStays"
      )
    end

    test "a PRIORITY_UPDATE frame of the server that has no effect is found" do
      assert_violates(
        SpecModel.check("Http2Settings", bug("priority_update_ignored")),
        "PriorityUpdateIsError"
      )
    end
  end

  describe "SharedConnection" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("SharedConnection"))
    end

    test "the design has all its properties with two streams" do
      assert_holds(SpecModel.check("SharedConnection", [{"MaxStreams = 1", "MaxStreams = 2"}]))
    end

    test "a request that goes again after the server processed it is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("retry_processed")),
        "AtMostOnce"
      )
    end

    test "a connection with more streams than the server allows is found" do
      assert_violates(SpecModel.check("SharedConnection", bug("no_limit")), "StreamsBounded")
    end

    test "a request whose write fails on a closed socket, and that gives the error, is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("fail_written")),
        "ErrorOnlyAfterFailure"
      )
    end

    test "a request in the queue that fails at a GOAWAY is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("fail_queued")),
        "ErrorOnlyAfterFailure"
      )
    end

    # One request, thus the model is small.
    @one_request {~s(Requests = {"r1", "r2"}), ~s(Requests = {"r1"})}

    test "the design has all its properties with a request that goes again two times" do
      assert_holds(
        SpecModel.check("SharedConnection", [
          @one_request,
          {"MaxConns = 2", "MaxConns = 3"},
          {"MaxRefusals = 1", "MaxRefusals = 2"}
        ])
      )
    end

    test "a request that goes again after each refusal is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("no_refusal_limit")),
        "RefusalsBounded"
      )
    end

    test "a request that does not end when the server refuses each attempt is found" do
      assert_violates(
        SpecModel.check("SharedConnection", [
          @one_request,
          bug("no_refusal_limit"),
          {"    RefusalsBounded\n", ""}
        ]),
        "EachRequestEnds"
      )
    end

    # The fault of a version before: a server that accepts a stream and
    # takes back the next one on each new connection keeps a request in a
    # loop.
    test "a new attempt that does not count after the server accepted a stream is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("no_count_with_progress")),
        "RefusalsBounded"
      )
    end

    # The wait comes before the second new attempt: the model needs 2
    # refusals before the limit.
    test "a request that goes again with no wait after its second refusal is found" do
      assert_violates(
        SpecModel.check("SharedConnection", [
          @one_request,
          {"MaxConns = 2", "MaxConns = 3"},
          {"MaxRefusals = 1", "MaxRefusals = 2"},
          bug("no_wait")
        ]),
        "WaitBeforeAgain"
      )
    end

    test "an abort that does not stop the wait is found" do
      assert_violates(
        SpecModel.check("SharedConnection", [
          @one_request,
          {"MaxConns = 2", "MaxConns = 3"},
          {"MaxRefusals = 1", "MaxRefusals = 2"},
          bug("abort_keeps_wait")
        ]),
        "AbortEndsRequest"
      )
    end

    # The idle stop of a connection with no stream. The fault of a version
    # before: the process and the socket of each origin stayed while the
    # server kept the connection open.
    test "a connection that does not stop at its idle time is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("no_idle_stop")),
        "IdleConnectionStops"
      )
    end

    test "a connection that stops at its idle time with a stream is found" do
      assert_violates(SpecModel.check("SharedConnection", bug("stop_busy")), "NoStopWithStream")
    end

    test "a request that fails when its message comes after the idle stop is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("down_fails")),
        "ErrorOnlyAfterFailure"
      )
    end

    test "a request that counts the idle stop as a refusal is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("down_counts")),
        "OnlyServerRefusalsCount"
      )
    end

    test "a connection that stops before it leaves the registry is found" do
      assert_violates(
        SpecModel.check("SharedConnection", bug("no_unregister")),
        "NoRequestAfterStop"
      )
    end

    # A body from a stream goes again after the idle stop only when the
    # stream did not start.
    @stream_body {"StreamBodies = {}", ~s(StreamBodies = {"r2"})}

    test "the design has all its properties with a body from a stream" do
      assert_holds(SpecModel.check("SharedConnection", @stream_body))
    end

    test "a body from a stream that starts before the connection takes the request is found" do
      assert_violates(
        SpecModel.check("SharedConnection", [@stream_body, bug("early_read")]),
        "ErrorOnlyAfterFailure"
      )
    end
  end

  describe "MixedSharing" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("MixedSharing"))
    end

    test "the design with one slot in the pool has all its properties" do
      assert_holds(SpecModel.check("MixedSharing", {"Size = 2", "Size = 1"}))
    end

    # The race of three new connections. With no GOAWAY, the model is
    # small.
    test "the design with three requests has all its properties" do
      assert_holds(
        SpecModel.check("MixedSharing", [
          {~s(Requests = {"r1", "r2"}), ~s(Requests = {"r1", "r2", "r3"})},
          {"MaxGoaways = 1", "MaxGoaways = 0"},
          {"MaxConns = 4", "MaxConns = 3"}
        ])
      )
    end

    test "a second shared connection with no check of the registry is found" do
      assert_violates(SpecModel.check("MixedSharing", bug("no_check")), "OneShared")
    end

    test "a request that loses the race and does not go on the shared connection is found" do
      assert_violates(
        SpecModel.check("MixedSharing", bug("lost_request")),
        "EachRequestAnswered"
      )
    end

    test "a slot that does not go back for a new HTTP/2 connection is found" do
      assert_violates(SpecModel.check("MixedSharing", bug("slot_leak")), "SlotsBack")
    end

    test "a connection that loses the race and stays open is found" do
      assert_violates(SpecModel.check("MixedSharing", bug("open_conn")), "NoOrphan")
    end

    # The idle stop of the shared connection, with no GOAWAY frame: the
    # model with both needs more connections, and is large.
    @idle_stop [{"MaxGoaways = 1", "MaxGoaways = 0"}, {"MaxIdleStops = 0", "MaxIdleStops = 1"}]

    test "the design with an idle stop has all its properties" do
      assert_holds(SpecModel.check("MixedSharing", @idle_stop))
    end

    test "the design with an idle stop and one slot in the pool has all its properties" do
      assert_holds(SpecModel.check("MixedSharing", [{"Size = 2", "Size = 1"} | @idle_stop]))
    end

    test "a request that does not go again after the idle stop is found" do
      assert_violates(
        SpecModel.check("MixedSharing", [bug("down_lost") | @idle_stop]),
        "EachRequestAnswered"
      )
    end

    test "a shared connection that stops before it leaves the registry is found" do
      assert_violates(
        SpecModel.check("MixedSharing", [bug("no_unregister") | @idle_stop]),
        "RegistryLive"
      )
    end
  end

  describe "Http2Flow" do
    # Two streams, with small windows of the client: the two streams use
    # the window of the connection for the request bodies, and a change of
    # the initial window changes the two.
    @two_streams_send [
      {~s(Streams = {"s1"}), ~s(Streams = {"s1", "s2"})},
      {"MaxWindow = 4", "MaxWindow = 2"},
      {"Default = 2", "Default = 1"},
      {"ConnWindow = 4", "ConnWindow = 1"},
      {"StreamWindow = 3", "StreamWindow = 1"},
      {"Padding = 1", "Padding = 0"},
      {"Initials = {0, 3}", "Initials = {2}"},
      {"Increments = {1, 3}", "Increments = {1}"}
    ]

    # Two streams, with no window for the request bodies: the two streams
    # use the window of the connection for the response bodies.
    @two_streams_receive [
      {~s(Streams = {"s1"}), ~s(Streams = {"s1", "s2"})},
      {"Default = 2", "Default = 0"},
      {"ConnWindow = 4", "ConnWindow = 3"},
      {"StreamWindow = 3", "StreamWindow = 2"},
      {"Padding = 1", "Padding = 0"},
      {"Initials = {0, 3}", "Initials = {}"},
      {"Increments = {1, 3}", "Increments = {}"}
    ]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("Http2Flow"))
    end

    test "the design has all its properties with two streams that send" do
      assert_holds(SpecModel.check("Http2Flow", @two_streams_send))
    end

    test "the design has all its properties with two streams that receive" do
      assert_holds(SpecModel.check("Http2Flow", @two_streams_receive))
    end

    test "a client that gives a window back only when it is empty is found" do
      assert_violates(SpecModel.check("Http2Flow", bug("refill_at_zero")), "KeepsLessThanHalf")
    end

    test "a new stream with the default window, not the window of the server, is found" do
      assert_violates(
        SpecModel.check("Http2Flow", bug("new_stream_default")),
        "SendWithinWindow"
      )
    end

    test "a request body that does not use the window of the connection is found" do
      assert_violates(
        SpecModel.check("Http2Flow", bug("connection_window_ignored")),
        "SendWithinWindow"
      )
    end

    # Each stream is in its window: only the two together are above the
    # window of the connection.
    test "two request bodies that are together above the window of the connection are found" do
      only_default = [
        {~s(Streams = {"s1"}), ~s(Streams = {"s1", "s2"})},
        {"Initials = {0, 3}", "Initials = {}"},
        {"Increments = {1, 3}", "Increments = {}"},
        bug("connection_window_ignored")
      ]

      assert_violates(SpecModel.check("Http2Flow", only_default), "SendWithinWindow")
    end

    test "padding that the client does not count is found" do
      assert_violates(
        SpecModel.check("Http2Flow", bug("padding_not_counted")),
        "ConnectionCredit"
      )
    end

    test "data on a closed stream that the client does not count is found" do
      assert_violates(
        SpecModel.check("Http2Flow", bug("closed_stream_not_counted")),
        "ConnectionCredit"
      )
    end

    test "a window of a stream that does not go back to the server is found" do
      assert_violates(SpecModel.check("Http2Flow", bug("stream_update_not_sent")), "StreamCredit")
    end

    test "a WINDOW_UPDATE that makes a window too large is found" do
      assert_violates(SpecModel.check("Http2Flow", bug("update_overflow")), "WindowBounded")
    end

    test "a change of the initial window that does not change the streams is found" do
      assert_violates(
        SpecModel.check("Http2Flow", bug("settings_skip_streams")),
        "SendWithinWindow"
      )
    end

    test "a change of the initial window that makes a window too large is found" do
      assert_violates(SpecModel.check("Http2Flow", bug("settings_overflow")), "WindowBounded")
    end
  end

  describe "Http2Credit" do
    # Two streams with small windows, and the reader of the stream "s1"
    # does not read: the two streams use the window of the connection.
    @one_reader [
      {~s(Streams = {"s1"}), ~s(Streams = {"s1", "s2"})},
      {~s(Readers = {"s1"}), ~s(Readers = {"s2"})},
      {"Window = 2", "Window = 1"},
      {"ConnWindow = 3", "ConnWindow = 1"},
      {"Body = 3", "Body = 2"},
      {"Padding = 1", "Padding = 0"}
    ]

    # A different property finds the fault when these are not in the
    # configuration.
    @no_window_agrees {"    WindowAgrees\n", ""}
    @no_time_limit {"    NoTimeLimitAtReader\n", ""}

    test "the design has all its properties" do
      assert_holds(SpecModel.check("Http2Credit"))
    end

    test "the design has all its properties with a step of the full window" do
      assert_holds(SpecModel.check("Http2Credit", [{"Step = 1", "Step = 2"}]))
    end

    test "the design has all its properties with a body of more than two windows" do
      assert_holds(SpecModel.check("Http2Credit", [{"Body = 3", "Body = 5"}]))
    end

    test "the design has all its properties when one of two readers does not read" do
      assert_holds(SpecModel.check("Http2Credit", @one_reader))
    end

    test "a window of a stream that goes back when the data comes is found" do
      assert_violates(SpecModel.check("Http2Credit", bug("arrival")), "WindowAgrees")

      assert_violates(
        SpecModel.check("Http2Credit", [bug("arrival"), @no_window_agrees]),
        "HeldBounded"
      )
    end

    test "a credit of a stream that ended, given to a different stream, is found" do
      assert_violates(
        SpecModel.check("Http2Credit", [bug("stale_credit") | @one_reader]),
        "WindowAgrees"
      )

      assert_violates(
        SpecModel.check("Http2Credit", [bug("stale_credit"), @no_window_agrees | @one_reader]),
        "HeldBounded"
      )
    end

    test "a credit that the request does not send is found" do
      assert_violates(SpecModel.check("Http2Credit", bug("credit_lost")), "WindowAgrees")

      assert_violates(
        SpecModel.check("Http2Credit", [bug("credit_lost"), @no_window_agrees, @no_time_limit]),
        "ReaderGetsBody"
      )
    end

    test "a credit that the request sends two times is found" do
      assert_violates(SpecModel.check("Http2Credit", bug("credit_twice")), "WindowAgrees")

      assert_violates(
        SpecModel.check("Http2Credit", [
          bug("credit_twice"),
          @no_window_agrees,
          {"Body = 3", "Body = 5"}
        ]),
        "HeldBounded"
      )
    end

    test "a client that accepts more data than the window of a stream is found" do
      assert_violates(
        SpecModel.check("Http2Credit", bug("over_window_accepted")),
        "HeldBounded"
      )
    end

    test "padding that does not go back to the server is found" do
      assert_violates(SpecModel.check("Http2Credit", bug("padding_kept")), "WindowAgrees")

      assert_violates(
        SpecModel.check("Http2Credit", [
          bug("padding_kept"),
          @no_window_agrees,
          @no_time_limit,
          {"Step = 1", "Step = 2"}
        ]),
        "ReaderGetsBody"
      )
    end

    # The reader of "s1" does not read, and the request of "s2" stops.
    test "a window of the connection that goes back only with a credit is found" do
      assert_violates(
        SpecModel.check("Http2Credit", [bug("connection_by_credit") | @one_reader]),
        "ReaderGetsBody"
      )
    end

    test "a time limit that applies while the server waits for the reader is found" do
      assert_violates(
        SpecModel.check("Http2Credit", bug("time_limit_always")),
        "NoTimeLimitAtReader"
      )
    end

    # The relation between the numbers: Step <= Window, and
    # Limit <= Window - Step + 1.
    test "a step of credit that is larger than the window is found" do
      assert_violates(
        SpecModel.check("Http2Credit", [{"Step = 1", "Step = 3"}, @no_time_limit]),
        "ReaderGetsBody"
      )
    end

    test "a limit of the request that is too large for the step of credit is found" do
      assert_holds(SpecModel.check("Http2Credit", [{"Limit = 1", "Limit = 2"}]))

      assert_violates(
        SpecModel.check("Http2Credit", [{"Limit = 1", "Limit = 2"}, {"Step = 1", "Step = 2"}]),
        "NoTimeLimitAtReader"
      )
    end
  end

  describe "Http2Tunnel" do
    # The owner does not write, and the server sends no data: the start and
    # the end of the tunnel.
    @no_data [{"Writes = 1", "Writes = 0"}, {"Body = 1", "Body = 0"}]
    # The owner only cancels: a smaller model.
    @cancel_only {~s(Cancels = {"cancel", "down"}), ~s(Cancels = {"cancel"})}
    # Writes that are larger than the window of the server, and a write with
    # no bytes after them.
    @large_writes [
      {"Body = 1", "Body = 0"},
      {"Size = 1", "Size = 2"},
      {"Empty = FALSE", "Empty = TRUE"}
    ]
    # Data of the server that is larger than the window of the tunnel, with
    # a credit step of the full window.
    @large_data [
      {"Writes = 1", "Writes = 0"},
      {"Body = 1", "Body = 2"},
      {"Window = 1", "Window = 2"},
      {"Step = 1", "Step = 2"}
    ]
    # A request uses the connection also. The window of the connection is
    # the window of a stream.
    @request [
      {"Writes = 1", "Writes = 0"},
      {"Request = FALSE", "Request = TRUE"},
      {"ConnWindow = 3", "ConnWindow = 1"},
      @cancel_only
    ]
    # A request uses the connection also, and the server allows one stream.
    @one_stream [
      {"Writes = 1", "Writes = 0"},
      {"Request = FALSE", "Request = TRUE"},
      {"MaxStreams = 2", "MaxStreams = 1"},
      @cancel_only
    ]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("Http2Tunnel"))
    end

    test "the design has all its properties with writes larger than the window" do
      assert_holds(SpecModel.check("Http2Tunnel", @large_writes))
    end

    test "the design has all its properties with data larger than the window" do
      assert_holds(SpecModel.check("Http2Tunnel", @large_data))
    end

    test "the design has all its properties with a request on the connection" do
      assert_holds(SpecModel.check("Http2Tunnel", @request))
    end

    test "the design has all its properties with a request and a limit of one stream" do
      assert_holds(SpecModel.check("Http2Tunnel", @one_stream))
    end

    test "an extended CONNECT before the first SETTINGS frame is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("connect_before_setting"), @cancel_only | @no_data]),
        "ConnectPermitted"
      )
    end

    test "a change of the setting from 1 to 0 that is not an error is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("drop_accepted"), @cancel_only | @no_data]),
        "DropIsError"
      )
    end

    test "a tunnel that does not count for the limit of the streams is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("tunnel_not_counted") | @one_stream]),
        "StreamsBounded"
      )
    end

    test "a window of the tunnel that goes back when the data comes is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("credit_on_arrival") | @large_data]),
        "WindowAgrees"
      )

      assert_violates(
        SpecModel.check("Http2Tunnel", [
          bug("credit_on_arrival"),
          {"    WindowAgrees\n", ""},
          {"Writes = 1", "Writes = 0"},
          {"Body = 1", "Body = 2"},
          @cancel_only
        ]),
        "HeldBounded"
      )
    end

    test "a credit that loses the bytes collected before it is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("credit_lost") | @large_data]),
        "WindowAgrees"
      )
    end

    test "a window of the connection that goes back only with the credit is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("connection_by_credit") | @request]),
        "RequestEnds"
      )
    end

    test "a write that does not wait for the window of the server is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("write_ignores_window"), @cancel_only | @large_writes]),
        "SendWithinWindow"
      )
    end

    test "an END_STREAM flag before the writes that wait is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("finish_before_writes"), @cancel_only | @large_writes]),
        "NoDataAfterEnd"
      )
    end

    test "an acknowledgement before the bytes of the write went is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [
          bug("ack_early"),
          @cancel_only,
          {"Body = 1", "Body = 0"}
        ]),
        "AckAfterBytes"
      )
    end

    test "a message after a cancel is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [
          bug("message_after_cancel"),
          @cancel_only,
          {"Writes = 1", "Writes = 0"}
        ]),
        "NoLateMessage"
      )
    end

    test "the body of a status that is not 2xx, given to the owner, is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [
          bug("data_after_refusal"),
          @cancel_only,
          {"Writes = 1", "Writes = 0"}
        ]),
        "NoLateMessage"
      )
    end

    test "a GOAWAY frame that stops a tunnel that the server read is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("goaway_fails_accepted"), @cancel_only | @no_data]),
        "ErrorHasCause"
      )
    end

    test "a GOAWAY frame that does not stop a tunnel that the server did not read is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("goaway_keeps_unaccepted"), @cancel_only | @no_data]),
        "OwnerLearns"
      )
    end

    test "a tunnel that keeps the process after the connection closed is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("tunnel_keeps_process"), @cancel_only | @no_data]),
        "ProcessStops"
      )
    end

    test "a stream that stays after the stop of its owner is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("owner_stop_kept") | @no_data]),
        "StreamCloses"
      )
    end

    test "an END_STREAM flag of the server that closes the side of the owner is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [
          bug("end_resets"),
          @cancel_only,
          {"Body = 1", "Body = 0"}
        ]),
        "WriteAnswered"
      )
    end

    test "a queue that waits for the end of a tunnel after a GOAWAY frame is found" do
      assert_violates(
        SpecModel.check("Http2Tunnel", [bug("queue_waits") | @one_stream]),
        "RequestLeaves"
      )
    end
  end

  describe "PipeAbort" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("PipeAbort"))
    end

    test "a pipe that sends the cancel with the abort is found" do
      assert_violates(SpecModel.check("PipeAbort", bug("parallel")), "AbortFirst")
    end

    test "a notice that the worker sends to the pipe is found" do
      assert_violates(SpecModel.check("PipeAbort", bug("direct_notice")), "NoLateNotice")
    end

    test "a pipe that waits only for the notice is found" do
      assert_violates(SpecModel.check("PipeAbort", bug("keeps_waiting")), "Progress")
    end

    # A state where the source has its cancel while the write is in flight
    # is possible in the design, and not with the bug.
    test "a destination that sends no notice while a write is in flight is found" do
      cancel_waits = {"    NoLateNotice\n", "    NoLateNotice\n    CancelWaitsForWrite\n"}
      assert_violates(SpecModel.check("PipeAbort", [cancel_waits]), "CancelWaitsForWrite")
      assert_holds(SpecModel.check("PipeAbort", [bug("no_early_notice"), cancel_waits]))
    end
  end

  describe "PublicAbort" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("PublicAbort"))
    end

    test "an abort that comes before the requests of the listeners is found" do
      assert_violates(SpecModel.check("PublicAbort", bug("no_fence")), "CloseFirst")
    end

    test "a result of the worker that the stream handles before the abort is found" do
      assert_violates(SpecModel.check("PublicAbort", bug("no_hold")), "ResultAfter")
    end

    test "a window that stays after the stop of the caller is found" do
      assert_violates(SpecModel.check("PublicAbort", bug("keep_window")), "Progress")
    end
  end

  describe "AbortPromise" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AbortPromise"))
    end

    test "a new abort request that keeps no promise is found" do
      assert_violates(SpecModel.check("AbortPromise", bug("no_attach")), "OnePromise")
    end

    test "a request of this library that keeps no promise of a later abort is found" do
      assert_violates(SpecModel.check("AbortPromise", bug("no_late_attach")), "OnePromise")
    end

    test "an answer in a later step, after the end of the request, is found" do
      assert_violates(SpecModel.check("AbortPromise", bug("two_steps")), "OnePromise")
    end

    test "a caller that does not stop the promise that it does not give is found" do
      assert_violates(SpecModel.check("AbortPromise", bug("keep_unused")), "NoUnused")
    end
  end

  describe "EnqueueSize" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("EnqueueSize"))
    end

    test "a read of a tee that waits while the queue has the chunk is found" do
      assert_violates(SpecModel.check("EnqueueSize", bug("no_hold")), "TeeTakes")
    end

    test "a read of the user that gets the chunk of its size function is found" do
      assert_violates(SpecModel.check("EnqueueSize", bug("hold_user")), "UserGetsNext")
    end

    test "a read that the stream keeps after the stop of the size function is found" do
      assert_violates(SpecModel.check("EnqueueSize", bug("no_monitor")), "ReadEnds")
    end

    test "a read that the stream keeps while the queue has a chunk is found" do
      assert_violates(SpecModel.check("EnqueueSize", bug("hold_with_chunk")), "ReadEnds")
    end
  end

  describe "PriorityMessages" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("PriorityMessages"))
    end

    test "a priority message that passes the messages of its sender is found" do
      assert_violates(SpecModel.check("PriorityMessages", bug("no_fence")), "SenderOrder")
    end

    test "an abort as a usual message is found: it waits for the writes of others" do
      assert_violates(SpecModel.check("PriorityMessages", bug("usual_abort")), "AbortPasses")
    end

    test "a usual message that does not tell its sender is found" do
      assert_violates(SpecModel.check("PriorityMessages", bug("no_sender")), "SenderOrder")
    end

    test "a stream that handles each message up to the fence first is found" do
      assert_violates(SpecModel.check("PriorityMessages", bug("take_all")), "AbortPasses")
    end

    test "a fence after the priority message is found: the sender can stop before it" do
      assert_violates(SpecModel.check("PriorityMessages", bug("fence_after")), "Progress")
    end

    test "a stream that forgets a fence that it handled is found" do
      assert_violates(SpecModel.check("PriorityMessages", bug("forget_fence")), "Progress")
    end
  end

  describe "PipeTo" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("PipeTo"))
    end

    test "the design with the three options has all its properties" do
      options = {"Opts = {}", ~s(Opts = {"close", "abort", "cancel"})}
      assert_holds(SpecModel.check("PipeTo", options))
    end

    test "a last chunk that is lost when the source closes during a read is found" do
      assert_violates(SpecModel.check("PipeTo", bug("lose_last_chunk")), "AllChunks")
    end

    test "a pipe to a closed destination that does not cancel the source is found" do
      assert_violates(
        SpecModel.check("PipeTo", bug("dest_closed_no_cancel")),
        "ClosedDestCancels"
      )
    end

    test "a read when the destination is not ready is found" do
      assert_violates(SpecModel.check("PipeTo", bug("no_flow_control")), "QueueBound")
    end

    # With the high water mark 1, the only write of the pipe is in flight,
    # and the abort of the destination waits for it.
    test "the design with the high water mark 2 has all its properties" do
      assert_holds(SpecModel.check("PipeTo", {"HWM = 1", "HWM = 2"}))
    end

    test "a shutdown that does not wait for the writes is found" do
      assert_violates(
        SpecModel.check("PipeTo", [{"HWM = 1", "HWM = 2"}, bug("no_wait_writes")]),
        "NoLostWrite"
      )
    end

    test "a close with preventClose is found" do
      close = {"Opts = {}", ~s(Opts = {"close"})}

      assert_violates(
        SpecModel.check("PipeTo", [close, bug("ignore_prevent_close")]),
        "PreventsActions"
      )
    end

    test "a pipe that keeps its locks is found" do
      assert_violates(SpecModel.check("PipeTo", bug("keep_lock")), "LocksReleased")
    end

    test "a pipe that ignores its signal is found" do
      assert_violates(SpecModel.check("PipeTo", bug("ignore_signal")), "Progress")
    end
  end

  describe "FormDataParser" do
    @freeze {~s(Callers = {"get", "iter"}), ~s(Callers = {"get", "freeze"})}

    test "the design has all its properties" do
      assert_holds(SpecModel.check("FormDataParser"))
    end

    test "the design with a freeze has all its properties" do
      assert_holds(SpecModel.check("FormDataParser", @freeze))
    end

    # The defect of 622e721: a call to a parser that stopped exited the
    # caller with :noproc.
    test "a call to a parser that stopped, with an exit of OTP, is found" do
      assert_violates(SpecModel.check("FormDataParser", bug("noproc_exit")), "NoCrash")
    end

    test "a call in flight at the stop of the owner, with an exit of OTP, is found" do
      assert_violates(SpecModel.check("FormDataParser", bug("shutdown_exit")), "NoCrash")
    end

    test "a stop that cancels the file stream, which then ends short, is found" do
      assert_violates(SpecModel.check("FormDataParser", bug("cancel_child")), "FileIntegrity")
    end

    test "a pull of a parser that stopped, which ends the file stream short, is found" do
      assert_violates(
        SpecModel.check("FormDataParser", bug("close_on_lost_parser")),
        "FileIntegrity"
      )
    end

    # The parser waits for a source that stalls, and takes no message: the
    # model has no step, thus the check stops the deadlock check.
    test "a parser that takes no cancel while it waits for the source is found" do
      result = SpecModel.check("FormDataParser", bug("blocking_read"), deadlock: false)
      assert_violates(result, "PromptStop")
    end

    test "a get that goes past a file part and drops its bytes is found" do
      assert_violates(SpecModel.check("FormDataParser", bug("no_buffer")), "KeepsFileBytes")
    end

    # The defect of a live form: a get of an entry after a file part waited
    # for the pulls of the reader of the file. The caller can be that
    # reader: the get then waited with no end.
    test "a get that waits for the reader of the file is found" do
      assert_violates(SpecModel.check("FormDataParser", bug("wait_for_reader")), "NoLostReply")
    end

    # A pull that the file stream sent before a change of the form got no
    # answer, and put the complete stream in the errored state: the stream
    # discarded its bytes.
    test "a pull with no answer that ends a complete file stream with an error is found" do
      assert_violates(
        SpecModel.check("FormDataParser", [bug("late_pull_errors"), @freeze]),
        "ClosedStaysClosed"
      )
    end

    # The defect of a change of a live form: the freeze discarded the bytes
    # of the file part, and the file of the static form had no bytes.
    test "a freeze that discards the bytes of the file part is found" do
      assert_violates(
        SpecModel.check("FormDataParser", [bug("freeze_discards"), @freeze]),
        "KeepsFileBytes"
      )
    end

    test "a stop that gives no answer to the calls that wait is found" do
      assert_violates(SpecModel.check("FormDataParser", bug("lost_pending")), "NoLostReply")
    end

    test "a discard that moves the iteration past an entry is found" do
      assert_violates(
        SpecModel.check("FormDataParser", bug("discard_skips_entry")),
        "EntriesInOrder"
      )
    end

    test "a stop of the owner with no terminate, which keeps the file stream, is found" do
      assert_violates(
        SpecModel.check("FormDataParser", bug("kill_on_owner_down")),
        "StreamEndsWithParser"
      )
    end

    # The defect FB-7: the parser started a file stream, a process, at the
    # headers of each file part. A get that went past many file parts
    # started a process for each part.
    test "a file stream that the parser makes for a part that no caller has is found" do
      assert_violates(
        SpecModel.check("FormDataParser", bug("eager_stream")),
        "StreamOnlyForCaller"
      )
    end

    # The iteration kept the stream of each complete file part that it went
    # past: an iteration of many file parts kept a process for each part.
    test "an iteration that keeps the stream of a file part that it went past is found" do
      assert_violates(
        SpecModel.check("FormDataParser", bug("iteration_keeps_stream")),
        "IterationStopsItsStream"
      )
    end
  end

  describe "AsyncIteratorHelper" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorHelper"))
    end

    test "the design of map, with a job for each call, has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorHelper", {"Capacity = 2", "Capacity = 3"}))
    end

    test "a value that comes before the results of the calls before it is found" do
      assert_violates(SpecModel.check("AsyncIteratorHelper", bug("unordered")), "InOrder")
    end

    test "a return that closes the source during the reads of the calls before it is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("return_not_queued")),
        "CloseSafe"
      )
    end

    test "an error of the mapper that closes the source before its entry is the first is found" do
      assert_violates(SpecModel.check("AsyncIteratorHelper", bug("close_at_error")), "CloseSafe")
    end

    test "an error that does not end the calls after it is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("error_keeps_later")),
        "CloseSafe"
      )
    end

    # The defect that a test found: a killed job gave its permit back before
    # its failure, and a new read started after the failure.
    test "a killed job that gives its permit back before its failure is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("release_before_failure")),
        "NoReadAfterEnd"
      )
    end

    test "a helper that stops while its jobs run is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("stop_with_jobs")),
        "StopsWithJobs"
      )
    end

    test "an end of the source that does not end the calls after it is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("end_keeps_later")),
        "AllAnswered"
      )
    end
  end

  describe "AsyncFlatMap" do
    # The code has First = 1: two reads of one inner iterator run at the same
    # time only after two values of that iterator, thus with four calls. A
    # model with First = 2 has two such reads with two calls: the bugs of an
    # end and an error of such reads use it. The bugs that need a third call
    # of next() during a deferred error use three calls and one inner
    # iterator: a model with three calls and two inner iterators takes
    # minutes.
    @two_reads {"First = 1", "First = 2"}
    @three_calls [
      {~s(Calls = {"c1", "c2"}), ~s(Calls = {"c1", "c2", "c3"})},
      {"Inners = 2", "Inners = 1"},
      {"MaxJobs = 7", "MaxJobs = 6"}
    ]
    @four_calls [
      {~s(Calls = {"c1", "c2"}), ~s(Calls = {"c1", "c2", "c3", "c4"})},
      {"Inners = 2", "Inners = 1"},
      {"MaxJobs = 7", "MaxJobs = 6"}
    ]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncFlatMap"))
    end

    test "the design with two reads of a new inner iterator has all its properties" do
      assert_holds(SpecModel.check("AsyncFlatMap", @two_reads))
      assert_holds(SpecModel.check("AsyncFlatMap", [@two_reads | @three_calls]))
    end

    # The behavior before the concurrent reads: one read at a time.
    test "a helper that reads its inner iterator one call at a time is found" do
      assert_violates(SpecModel.check("AsyncFlatMap", bug("one_at_a_time")), "Eager")
    end

    # The behavior before the window (audit L-34): W calls give each inner
    # iterator W reads.
    test "a helper that gives each call with no job a read at once is found" do
      assert_violates(SpecModel.check("AsyncFlatMap", bug("no_slow_start")), "FewEnds")
    end

    test "a window that does not grow with the values is found" do
      result = SpecModel.check("AsyncFlatMap", [bug("no_growth") | @four_calls])
      assert_violates(result, "Eager")
    end

    test "an end that keeps the later reads of its inner iterator is found" do
      result = SpecModel.check("AsyncFlatMap", [bug("no_discard"), @two_reads])
      assert_violates(result, "RaceFree")
    end

    test "an error that ends the calls before an earlier read can give the end is found" do
      result = SpecModel.check("AsyncFlatMap", [bug("error_at_once"), @two_reads])
      assert_violates(result, "RaceFree")
    end

    test "a read of the source after an error of the inner iterator is found" do
      result =
        SpecModel.check("AsyncFlatMap", [bug("read_on_error"), @two_reads | @three_calls])

      assert_violates(result, "SourceLazy")
    end

    test "a read of an inner iterator after its deferred error is found" do
      result =
        SpecModel.check("AsyncFlatMap", [bug("pull_after_error"), @two_reads | @three_calls])

      assert_violates(result, "NoReadAfterError")
    end

    test "a return that closes only the source is found" do
      assert_violates(SpecModel.check("AsyncFlatMap", bug("close_source_only")), "CloseRight")
    end
  end

  describe "AsyncBuffered" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncBuffered"))
    end

    test "the design with prepopulate has all its properties" do
      assert_holds(
        SpecModel.check("AsyncBuffered", {"Prepopulate = FALSE", "Prepopulate = TRUE"})
      )
    end

    test "the design with a limit of 0 has all its properties" do
      assert_holds(SpecModel.check("AsyncBuffered", {"Capacity = 2", "Capacity = 0"}))
    end

    test "a promise of a call that does not count towards the buffer is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("vended_not_counted")), "Buffer")
    end

    test "a buffer that does not fill again is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("no_refill")), "Full")
    end

    test "a call that waits for a permit is found" do
      result =
        SpecModel.check("AsyncBuffered", [bug("no_forward"), {"Capacity = 2", "Capacity = 1"}])

      assert_violates(result, "Forward")
    end

    test "a read before the first next is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("eager")), "Lazy")
    end

    test "a dropped read that gives its permit back before it settles is found" do
      assert_violates(
        SpecModel.check("AsyncBuffered", bug("release_dropped_at_once")),
        "HeldWhileRunning"
      )
    end

    # The defect that the model check found: an error of a read ahead after
    # return() stayed in the buffer with its permit, and the process stopped.
    test "a return that keeps the reads ahead is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("return_keeps_buffer")), "ReleasesAll")
    end

    test "an end that drops the values before it is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("end_drops_buffer")), "RaceFree")
    end
  end

  describe "SyncIterator" do
    @two_users [{"Users = {11}", "Users = {11, 12}"}, {"Acyclic = FALSE", "Acyclic = TRUE"}]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("SyncIterator"))
    end

    test "the design with two users and no cycle has all its properties" do
      assert_holds(SpecModel.check("SyncIterator", @two_users))
    end

    test "a call that waits for an iterator of its own chain is found" do
      assert_violates(SpecModel.check("SyncIterator", bug("no_chain")), "AllAnswered")
    end

    test "a step that does not give its chain to its calls is found" do
      assert_violates(SpecModel.check("SyncIterator", bug("no_propagation")), "AllAnswered")
    end

    test "a TypeError for a call of an iterator that runs for a different user is found" do
      result = SpecModel.check("SyncIterator", [bug("error_on_busy") | @two_users])
      assert_violates(result, "NoFalseError")
    end
  end

  describe "AsyncIteratorConsumer" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorConsumer"))
    end

    test "the design with one permit has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorConsumer", {"Capacity = 2", "Capacity = 1"}))
    end

    test "a result that does not wait for the decisions before it is found" do
      assert_violates(SpecModel.check("AsyncIteratorConsumer", bug("unordered")), "FirstFound")
    end

    test "a promise that settles before the close is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("settle_before_close")),
        "SettleAfterClose"
      )
    end

    test "a read after the decision is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("read_after_decision")),
        "NoReadAfterDecision"
      )
    end

    test "a process that stops its work while its jobs run is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("stop_with_jobs")),
        "StopsWithJobs"
      )
    end

    # The defect that the conformance test found: a read after the end of
    # the source, while a decision before the end waited.
    test "a read after the end of the source is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("read_after_end")),
        "NoReadAfterEnd"
      )
    end

    test "an end of the source with no decision is found" do
      assert_violates(SpecModel.check("AsyncIteratorConsumer", bug("no_end_decision")), "Settles")
    end

    # The defect that a test found: with one permit, a killed job gave its
    # permit back before its failure, and a new read started before the
    # decision on it.
    test "a killed job that gives its permit back before its failure is found" do
      result =
        SpecModel.check("AsyncIteratorConsumer", [
          bug("release_before_failure"),
          {"Capacity = 2", "Capacity = 1"}
        ])

      assert_violates(result, "SequentialReads")
    end
  end

  describe "WebSocket" do
    @stream {~s(Mode = "socket"), ~s(Mode = "stream")}

    test "the design has all its properties" do
      assert_holds(SpecModel.check("WebSocket"))
    end

    test "the design of a WebSocketStream has all its properties" do
      assert_holds(SpecModel.check("WebSocket", @stream))
    end

    test "an event open after a close during the connect is found" do
      assert_violates(SpecModel.check("WebSocket", bug("open_after_close")), "NoOpenAfterClose")
    end

    test "a message after the state OPEN is found" do
      assert_violates(
        SpecModel.check("WebSocket", bug("message_after_close")),
        "NoMessageAfterOpen"
      )
    end

    test "a process that does not stop at the close is found" do
      assert_violates(SpecModel.check("WebSocket", bug("keep_running")), "ReadyState")
    end

    test "a second close frame of the client is found" do
      assert_violates(SpecModel.check("WebSocket", bug("echo_after_close")), "OneCloseFrame")
    end

    test "a pong after the close frame of the client is found" do
      assert_violates(SpecModel.check("WebSocket", bug("pong_after_close")), "NoFrameAfterClose")
    end

    test "a pong in the writer for each ping is found" do
      assert_violates(SpecModel.check("WebSocket", bug("pong_each_ping")), "OnePong")
    end

    test "a ping that waits and gets no pong is found" do
      assert_violates(SpecModel.check("WebSocket", bug("drop_next_pong")), "PingAnswered")
    end

    test "a message after the close frame of the client is found" do
      assert_violates(SpecModel.check("WebSocket", bug("send_after_close")), "NoFrameAfterClose")
    end

    test "a closing handshake with no timer is found" do
      assert_violates(SpecModel.check("WebSocket", bug("no_closing_timer")), "CloseEnds")
    end

    test "a wait for the TCP close with no timer of its own is found" do
      assert_violates(SpecModel.check("WebSocket", bug("no_linger_timer")), "CleanClose")
    end

    test "a bufferedAmount that the close resets is found" do
      assert_violates(SpecModel.check("WebSocket", bug("reset_buffered")), "BufferedCount")
    end

    test "a WebSocketStream that reads with no pull is found" do
      assert_violates(
        SpecModel.check("WebSocket", [bug("no_backpressure"), @stream]),
        "QueueBound"
      )
    end

    test "a failure with no event error is found" do
      assert_violates(SpecModel.check("WebSocket", bug("no_error_event")), "ErrorOnFailure")
    end

    test "a close after the two close frames that is not clean is found" do
      assert_violates(
        SpecModel.check("WebSocket", bug("unclean_after_handshake")),
        "CleanClose"
      )
    end

    test "a process that does not see the stop of its holder is found" do
      assert_violates(SpecModel.check("WebSocket", bug("holder_ignored")), "HolderStopEnds")
    end

    # A frame of the server at most: the messages "forged" double the
    # states.
    @ws_forge [{"Forge = FALSE", "Forge = TRUE"}, {"MaxFrames = 2", "MaxFrames = 1"}]

    test "the design has all its properties with the messages of a process with no handle" do
      assert_holds(SpecModel.check("WebSocket", @ws_forge))
    end

    test "a send of a process with no handle that the engine takes is found" do
      assert_violates(
        SpecModel.check("WebSocket", [bug("no_token") | @ws_forge]),
        "NoForgedFrame"
      )
    end
  end

  describe "WebSocketTunnel" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("WebSocketTunnel"))
    end

    test "a tunnel for the setting [:http1] is found" do
      assert_violates(SpecModel.check("WebSocketTunnel", bug("tunnel_on_h1")), "TunnelChosen")
    end

    test "a tunnel of [:http1, :http2] that starts a connection is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("mixed_starts_connection")),
        "TunnelChosen"
      )
    end

    test "a new attempt that does not do the choice of the transport again is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("retry_ignores_choice")),
        "TunnelChosen"
      )
    end

    test "a server with no extended CONNECT that fails the handshake is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("no_fallback")),
        "NoExtendedFallsBack"
      )
    end

    test "a tunnel that the server did not process, with no new attempt, is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("no_retry")),
        "UnprocessedRetried"
      )
    end

    test "new attempts with no limit are found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("retry_forever")),
        "TunnelsBounded"
      )
    end

    test "a new attempt that keeps the first tunnel is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("keep_old_tunnel")),
        "OneLiveTunnel"
      )
    end

    test "a failed handshake that keeps its tunnel is found" do
      assert_violates(SpecModel.check("WebSocketTunnel", bug("fail_keeps_tunnel")), "Released")
    end

    test "a tunnel with no timer of the response is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("no_handshake_timer")),
        "HandshakeEnds"
      )
    end

    test "a new timer for the new attempt is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("timer_per_attempt")),
        "HandshakeTimeBound"
      )
    end

    test "a new tunnel after the open is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("retry_after_open")),
        "NoTunnelAfterOpen"
      )
    end

    test "Authorization in the first request is found" do
      assert_violates(SpecModel.check("WebSocketTunnel", bug("auth_first")), "AuthAfter401")
    end

    test "a 401 that fails the handshake with no authentication fetch is found" do
      assert_violates(SpecModel.check("WebSocketTunnel", bug("no_auth")), "CredentialsUsed")
    end

    test "an authentication fetch for a URL with no credentials is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("auth_without_credentials")),
        "AuthNeedsCredentials"
      )
    end

    test "a second authentication fetch is found" do
      assert_violates(SpecModel.check("WebSocketTunnel", bug("auth_forever")), "AuthOnce")
    end

    test "a new timer for the authentication fetch is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("auth_new_timer")),
        "HandshakeTimeBound"
      )
    end

    test "an authentication fetch that uses the new attempt is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("auth_counts_attempt")),
        "UnprocessedRetried"
      )
    end

    test "a new attempt with no Authorization after the authentication fetch is found" do
      assert_violates(SpecModel.check("WebSocketTunnel", bug("retry_drops_field")), "AuthKept")
    end

    test "HTTP/1.1 with no Authorization after the authentication fetch is found" do
      assert_violates(
        SpecModel.check("WebSocketTunnel", bug("no_extended_drops_field")),
        "AuthKept"
      )
    end
  end

  describe "WebSocketAuth" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("WebSocketAuth"))
    end

    test "the connection of a 401 with Connection: close for the new request is found" do
      assert_violates(SpecModel.check("WebSocketAuth", bug("reuse_on_close")), "KeptFits")
    end

    test "the connection of a 401 with a body that has no length is found" do
      assert_violates(SpecModel.check("WebSocketAuth", bug("reuse_no_length")), "KeptFits")
    end

    test "the connection of a 401 with a body of more than 64 KiB is found" do
      assert_violates(SpecModel.check("WebSocketAuth", bug("no_limit")), "KeptFits")
    end

    test "the connection of a 401 with bytes after the body is found" do
      assert_violates(SpecModel.check("WebSocketAuth", bug("reuse_with_extra")), "KeptFits")
    end

    test "the new request before the end of the body of the 401 is found" do
      assert_violates(SpecModel.check("WebSocketAuth", bug("reuse_before_end")), "KeptFits")
    end

    test "a new connection for a connection that can take the request is found" do
      assert_violates(
        SpecModel.check("WebSocketAuth", bug("never_reuse")),
        "ConnectionReused"
      )
    end

    test "a close of the kept connection that fails the handshake is found" do
      assert_violates(SpecModel.check("WebSocketAuth", bug("no_retry")), "RaceRetried")
    end

    test "the request again after a close of a new connection is found" do
      assert_violates(
        SpecModel.check("WebSocketAuth", bug("retry_new_connection")),
        "RetryOnKept"
      )
    end

    test "the request again after the first byte of the response is found" do
      assert_violates(
        SpecModel.check("WebSocketAuth", bug("retry_after_answer")),
        "RetryUnanswered"
      )
    end

    test "a body of a 401 with no time limit is found" do
      assert_violates(SpecModel.check("WebSocketAuth", bug("no_body_limit")), "HandshakeEnds")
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

  describe "StreamTransfer" do
    @writable {~s(Kind = "readable"), ~s(Kind = "writable")}

    defp transfer_check(kind, bug) do
      replace = if kind == :writable, do: [@writable, bug(bug)], else: [bug(bug)]
      SpecModel.check("StreamTransfer", replace)
    end

    test "the design of a readable stream has all its properties" do
      assert_holds(SpecModel.check("StreamTransfer"))
    end

    test "the design of a writable stream has all its properties" do
      assert_holds(SpecModel.check("StreamTransfer", @writable))
    end

    test "a readable stream that gives a chunk with no clone is found" do
      assert_violates(transfer_check(:readable, "no_clone_check"), "ChunksInOrder")
    end

    test "a readable stream that does not cancel the original for a chunk with no clone is found" do
      assert_violates(transfer_check(:readable, "bad_chunk_no_cancel"), "CloneEndsOriginal")
    end

    test "a readable stream that reads again while it holds a chunk is found" do
      assert_violates(transfer_check(:readable, "read_ahead_always"), "OneAhead")
    end

    test "a cancel that does not go to the original stream is found" do
      assert_violates(transfer_check(:readable, "cancel_lost"), "CancelReaches")
    end

    test "a readable stream that ignores the stop of the original stream is found" do
      assert_violates(transfer_check(:readable, "down_ignored"), "StopReaches")
    end

    test "an original stream that keeps the lock of a new stream that stopped is found" do
      assert_violates(transfer_check(:readable, "keep_lock"), "LockReleased")
      assert_violates(transfer_check(:writable, "keep_lock"), "LockReleased")
    end

    test "a write that does not wait until the original stream is ready is found" do
      assert_violates(transfer_check(:writable, "no_ready"), "QueueBound")
    end

    test "an abort that does not wait for the writes is found" do
      assert_violates(transfer_check(:writable, "abort_at_once"), "AbortAfterWrites")
    end

    test "a close that does not wait for the writes is found" do
      assert_violates(transfer_check(:writable, "close_at_once"), "CloseAfterWrites")
    end

    test "a writable stream that does not abort the original for a chunk with no clone is found" do
      assert_violates(transfer_check(:writable, "bad_chunk_no_abort"), "CloneEndsOriginal")
    end

    test "an abort that waits for the writes and never goes is found" do
      assert_violates(transfer_check(:writable, "pending_abort_lost"), "AbortReaches")
    end

    test "a writable stream that ignores the error of the original stream is found" do
      assert_violates(transfer_check(:writable, "ignore_error"), "ErrorReaches")
    end

    # The write that waits for the answer `ready` of a stopped original
    # stream never ends: after an error of the original stream, the new
    # stream stays "erroring".
    test "a writable stream that ignores the stop of the original stream is found" do
      assert_violates(transfer_check(:writable, "down_ignored"), "ErrorReaches")
    end
  end

  describe "WebLocks" do
    # With a load average of 6, the largest checks of this specification
    # take 62 s and 82 s. In a full run with a high load, they took more
    # than 120 s. The time limit is only for a check that does not end: a
    # check that passes does not wait longer.
    @describetag timeout: 600_000

    # The configuration of `tla/WebLocks.cfg` has three requests and no
    # option. Each other configuration has two requests and one option.
    @locks_steal [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {"Steal = {}", ~s(Steal = {"r3"})}
    ]
    @locks_if_available [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r2", "r3"})},
      {"IfAvailable = {}", ~s(IfAvailable = {"r2"})}
    ]
    @locks_loop [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {"Loop = FALSE", "Loop = TRUE"}
    ]
    # Two shared requests of two clients: the count of the shared locks goes
    # up to 2, and the client "c2" has two requests at its stop.
    @locks_two_shared [
      {~s(Shared = {"r2"}), ~s(Shared = {"r1", "r2"})},
      {~s(SecondClient = {"r3"}), ~s(SecondClient = {"r2", "r3"})}
    ]
    # M-6 and M-8 of the security audit. Messages of a different process,
    # with two requests: "r1" with a signal, and "r3".
    @locks_forge [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {"Forge = FALSE", "Forge = TRUE"}
    ]
    # The process of the signal of "r1" does not answer.
    @locks_silent [{~s(Silent = {}), ~s(Silent = {"r1"})}]
    # The lock manager can stop one time: two exclusive requests of two
    # clients, and a request with if_available that gets no lock.
    @locks_kill [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {~s(Signal = {"r1"}), ~s(Signal = {})},
      {~s(Crashes = {"r3"}), ~s(Crashes = {})},
      {"Kill = FALSE", "Kill = TRUE"}
    ]
    @locks_kill_if_available [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r2", "r3"})},
      {"IfAvailable = {}", ~s(IfAvailable = {"r2"})},
      {~s(Crashes = {"r3"}), ~s(Crashes = {})},
      {"Kill = FALSE", "Kill = TRUE"}
    ]

    defp web_locks(replace \\ []), do: SpecModel.check("WebLocks", replace)

    test "the design has all its properties" do
      assert_holds(web_locks())
    end

    # Each configuration is a test of its own, with its own time limit: the
    # tests of a module run one after the other, and in a full run with a
    # high load, the four checks in one test took more than 120 seconds.
    test "the design has all its properties with steal" do
      assert_holds(web_locks(@locks_steal))
    end

    test "the design has all its properties with if_available" do
      assert_holds(web_locks(@locks_if_available))
    end

    test "the design has all its properties with an event loop" do
      assert_holds(web_locks(@locks_loop))
    end

    test "the design has all its properties with two shared requests" do
      assert_holds(web_locks(@locks_two_shared))
    end

    test "the design has all its properties with messages of other processes" do
      assert_holds(web_locks(@locks_forge))
    end

    test "the design has all its properties with a signal that does not answer" do
      assert_holds(web_locks(@locks_silent))
    end

    test "the design has all its properties with a stop of the lock manager" do
      assert_holds(web_locks(@locks_kill))
      assert_holds(web_locks(@locks_kill_if_available))
    end

    # M-6 of the security audit: a message with no clause stopped the lock
    # manager, and its supervisor started an empty lock manager.
    test "a lock manager that stops at a message of a different process is found" do
      assert_violates(web_locks([bug("stray_stops") | @locks_forge]), "ManagerRuns")
    end

    test "a lock manager that uses a forged abort message is found" do
      assert_violates(web_locks([bug("forged_abort") | @locks_forge]), "AbortOnlyBySignal")
    end

    # The cast that stops a subscription must have the token of the answer
    # of the signal. A lock manager that drops the answer of a request that
    # does not wait leaves its subscription at the process of the signal.
    test "a lock manager that drops the answer of a stopped subscription is found" do
      assert_violates(web_locks([bug("drop_answer")]), "SubscriptionEnds")
    end

    # M-8 of the security audit: the lock manager called the process of the
    # signal, and each lock of the node waited for it.
    test "a lock manager that waits for the answer of a signal is found" do
      assert_violates(web_locks([bug("wait_subscribe") | @locks_silent]), "NoLostRequest")
    end

    # M-6 of the security audit: after a stop of the lock manager, a
    # callback of the old lock manager ran, and the new lock manager granted
    # the same lock to a different client.
    test "a new lock manager that does not wait for the old callbacks is found" do
      assert_violates(web_locks([bug("no_fence") | @locks_kill]), "Exclusion")
    end

    test "a callback process that does not examine its lock manager is found" do
      assert_violates(web_locks([bug("no_alive_check") | @locks_kill]), "Exclusion")
    end

    test "a callback process that examines its lock manager before it registers is found" do
      assert_violates(web_locks([bug("check_first") | @locks_kill]), "Exclusion")
    end

    test "a grant of a request that is not the first of the queue is found" do
      assert_violates(web_locks([bug("grant_any")]), "GrantOrder")
    end

    test "an exclusive lock that does not wait for the held locks is found" do
      assert_violates(web_locks([bug("exclusive_ignores_held")]), "OneExclusiveHolder")
    end

    test "a shared lock that does not wait for an exclusive lock is found" do
      assert_violates(web_locks([bug("shared_ignores_exclusive")]), "NoSharedWithExclusive")
    end

    test "requests of a client that come in a different sequence are found" do
      assert_violates(web_locks([bug("any_order")]), "ClientOrder")
    end

    test "a release before the end of the callback is found" do
      assert_violates(web_locks([bug("release_early")]), "CallbackHoldsLock")
    end

    test "a promise that the callback process settles before the release is found" do
      assert_violates(web_locks([bug("holder_settles")]), "ReleaseBeforeSettle")
    end

    test "a callback process that continues after the stop of its client is found" do
      assert_violates(web_locks([bug("client_stop_keeps")]), "ClientProcessesStop")
    end

    test "a release at the stop of the client, before its callback stops, is found" do
      assert_violates(web_locks([bug("client_stop_releases_at_once")]), "CallbackHoldsLock")
    end

    test "a lock that stays after the stop of its callback process is found" do
      assert_violates(web_locks([bug("down_keeps_lock")]), "NoLostRequest")
    end

    test "an abort that does not end a request that waits is found" do
      assert_violates(web_locks([bug("abort_ignored")]), "AbortEndsWait")
    end

    test "a monitor that stays after the release is found" do
      assert_violates(web_locks([bug("no_flush")]), "NoStaleMonitor")
    end

    test "a steal that keeps the held locks is found" do
      assert_violates(web_locks([bug("steal_keeps_held") | @locks_steal]), "NoWaitForOptions")
    end

    test "a steal that does not reject the promises of the held locks is found" do
      assert_violates(web_locks([bug("steal_no_reject") | @locks_steal]), "StolenRejected")
    end

    test "a request with if_available that waits is found" do
      assert_violates(
        web_locks([bug("if_available_waits") | @locks_if_available]),
        "NoWaitForOptions"
      )
    end

    test "a callback that runs after an abort before its task is found" do
      assert_violates(web_locks([bug("no_abort_check") | @locks_loop]), "NoCallbackAfterAbort")
    end

    # BR-8 of the security audit: the lock manager added a request to the end
    # of a list with `++`, which copies the list.
    test "an add to the queue that copies the queue is found" do
      assert_violates(web_locks([bug("append_copies")]), "ConstantAdd")
    end

    # The count of the shared locks replaces a read of the held locks: a
    # release that does not change it makes a wrong grant possible.
    test "a count of the shared locks that a release does not change is found" do
      assert_violates(
        web_locks([bug("release_keeps_count") | @locks_two_shared]),
        "SharedCount"
      )
    end

    # The stop of a client finds its requests in the requests that the lock
    # manager knows for it. With no invariant of that index, the callback
    # of the client that continues is found.
    test "a grant that removes the request from the requests of its client is found" do
      assert_violates(web_locks([bug("grant_drops_client")]), "ClientIndex")

      assert_violates(
        web_locks([bug("grant_drops_client"), {"    ClientIndex\n", ""}]),
        "ClientProcessesStop"
      )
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

  describe "HeadersTimeout" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("HeadersTimeout"))
    end

    test "a request with no limit of the head is found" do
      assert_violates(SpecModel.check("HeadersTimeout", bug("no_limit")), "HeadInTime")
    end

    test "a limit that an interim response starts again is found" do
      assert_violates(
        SpecModel.check("HeadersTimeout", bug("interim_restarts")),
        "HeadInTime"
      )
    end

    test "a limit that a part of the head starts again is found" do
      assert_violates(SpecModel.check("HeadersTimeout", bug("piece_restarts")), "HeadInTime")
    end

    test "a limit that a new attempt starts again is found" do
      assert_violates(SpecModel.check("HeadersTimeout", bug("retry_restarts")), "HeadInTime")
    end

    test "a limit that stays after the final head is found" do
      assert_violates(
        SpecModel.check("HeadersTimeout", bug("limit_after_head")),
        "BodyNotStopped"
      )
    end

    test "an end of the limit before a final head in the mailbox is found" do
      assert_violates(
        SpecModel.check("HeadersTimeout", bug("timer_first")),
        "HeadInMailboxWins"
      )
    end

    test "a failure that does not close the stream is found" do
      assert_violates(SpecModel.check("HeadersTimeout", bug("no_close")), "Released")
    end

    test "a limit that the process examines only with an empty mailbox is found" do
      assert_violates(
        SpecModel.check("HeadersTimeout", bug("check_only_when_idle")),
        "HeadInTime"
      )
    end
  end
end
