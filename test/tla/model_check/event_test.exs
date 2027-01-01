defmodule Web.TLA.ModelCheck.EventTest do
  # The model check of the specifications of the events and the messages. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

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

  describe "ListenerCopy" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ListenerCopy"))
    end

    # Two listeners with two adds also have all the properties, but that check
    # needs more than one minute.
    test "the design has all its properties with three adds of a listener" do
      one = [{"Listeners = {l1, l2}", "Listeners = {l1}"}, {"MaxAdds = 1", "MaxAdds = 3"}]
      assert_holds(SpecModel.check("ListenerCopy", one))
      assert_holds(SpecModel.check("ListenerCopy", [{"Once = {l2}", "Once = {l1}"} | one]))
    end

    test "a copy that the runner uses with no read of the counter is found" do
      assert_violates(SpecModel.check("ListenerCopy", bug("no_count_check")), "AddedSeen")
    end

    test "a counter that the store increases after its reply is found" do
      assert_violates(SpecModel.check("ListenerCopy", bug("count_after_reply")), "AddedSeen")
    end

    test "a counter that the runner reads only for the clone is found" do
      assert_violates(SpecModel.check("ListenerCopy", bug("check_at_clone")), "RemovedNotCalled")
    end

    test "a number that the runner reads after it got the copy is found" do
      assert_violates(SpecModel.check("ListenerCopy", bug("number_after_copy")), "CopyIsList")
    end

    test "a copy that the runner uses for a different store is found" do
      assert_violates(SpecModel.check("ListenerCopy", bug("any_store")), "CopyIsList")
    end

    test "a listener with once that the runner begins from its copy is found" do
      assert_violates(SpecModel.check("ListenerCopy", bug("once_from_copy")), "OnceOnce")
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
end
