defmodule Web.TLA.ModelCheck.AbortTest do
  # The model check of the specifications of the abort signals. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  describe "AbortSignal" do
    defp abort_signal_bug(name), do: SpecModel.check("AbortSignal", bug(name))

    test "the design has all its properties" do
      assert_holds(SpecModel.check("AbortSignal"))
    end

    test "a process that reads the state before it registers itself is found" do
      assert_violates(abort_signal_bug("read_first"), "AbortReaches")
    end

    test "a store that looks for the process before it changes the state is found" do
      assert_violates(abort_signal_bug("look_first"), "AbortReaches")
    end

    test "a process that does not read the state in its start is found" do
      assert_violates(abort_signal_bug("init_ignores_flag"), "AbortReaches")
    end

    test "a store that does not tell the process the abort is found" do
      assert_violates(abort_signal_bug("no_store_message"), "AbortReaches")
    end

    test "an aborter that does not complete the abort of a store that stopped is found" do
      assert_violates(abort_signal_bug("alone_already"), "AbortReaches")
    end

    test "a process that uses the message of a different process is found" do
      assert_violates(abort_signal_bug("trust_message"), "NoFalseAbort")
    end

    test "a process that stops while an operation keeps it is found" do
      assert_violates(abort_signal_bug("stop_with_keeper"), "RefusedIsRight")
    end

    test "a process that stays with no use is found" do
      assert_violates(abort_signal_bug("keep_unused"), "UnusedStops")
    end

    test "a process that stays after the steps of the abort is found" do
      assert_violates(abort_signal_bug("keeps_after_abort"), "AbortedStops")
    end

    test "a store that keeps the reason of an abort with no limit is found" do
      assert_violates(abort_signal_bug("row_forever"), "ReasonIsRemoved")
    end

    test "a store that removes the reason while the steps of the abort run is found" do
      assert_violates(abort_signal_bug("sweep_running"), "StepsHaveReason")
    end
  end

  describe "AbortOrder" do
    defp abort_order_bug(name), do: SpecModel.check("AbortOrder", bug(name))

    test "the design has all its properties" do
      assert_holds(SpecModel.check("AbortOrder"))
    end

    test "two aborts with the same order are found" do
      assert_violates(abort_order_bug("same_order"), "ReasonIsFirst")
    end

    test "a store that takes the time before it claims the signal is found" do
      assert_violates(abort_order_bug("time_before_claim"), "ReasonIsFirst")
    end

    test "a read that takes a claimed signal as open is found" do
      assert_violates(abort_order_bug("claimed_is_open"), "ReasonIsFirst")
    end

    test "a read that compares a timeout with the time of the read only is found" do
      assert_violates(abort_order_bug("time_of_read"), "ReasonIsFirst")
    end

    test "a read with one look at the sources is found" do
      assert_violates(abort_order_bug("one_look"), "ReasonIsFirst")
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

    test "a source whose process stays with no use is found" do
      assert_violates(lazy_any_bug("keep_source"), "UnusedStops")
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

    test "a server that refuses a timeout of the old process of the signal is found" do
      assert_violates(SpecModel.check("AbortTimeouts", bug("same_key")), "InSequence")
    end

    test "a server that stays with no timeout is found" do
      assert_violates(SpecModel.check("AbortTimeouts", bug("stays_when_empty")), "Stops")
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
end
