defmodule Web.TLA.ModelCheck.StreamTest do
  # The model check of the specifications of the streams. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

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

    test "a stop of a complete stream before its reader got the end is found" do
      assert_violates(
        SpecModel.check("StreamLifetime", bug("lock_ignored_at_end")),
        "EndForReader"
      )
    end

    test "a reader that keeps the stream after its cancel is found" do
      assert_violates(
        SpecModel.check("StreamLifetime", bug("late_cancel_waits")),
        "CancelIsEnd"
      )
    end
  end

  describe "MemoryPipe" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("MemoryPipe"))
    end

    test "the design with no chunk has all its properties" do
      assert_holds(SpecModel.check("MemoryPipe", {"Count = 2", "Count = 0"}))
    end

    test "a pipe that takes the source with no compare is found" do
      assert_violates(SpecModel.check("MemoryPipe", bug("no_claim")), "OneReader")
    end

    test "a step that does not examine the state again is found" do
      assert_violates(SpecModel.check("MemoryPipe", bug("old_step")), "Final")

      # With no check of the end, the write that ignores the backpressure.
      assert_violates(
        SpecModel.check("MemoryPipe", [bug("old_step"), {"    Final\n", ""}]),
        "OneWrite"
      )
    end

    test "a close before the last chunk is found" do
      assert_violates(SpecModel.check("MemoryPipe", bug("early_close")), "CompleteClose")
    end

    test "a pipe that keeps the lock of its source is found" do
      assert_violates(SpecModel.check("MemoryPipe", bug("keep_source")), "Locks")
    end

    test "a pipe that keeps the lock of its destination is found" do
      assert_violates(SpecModel.check("MemoryPipe", bug("keep_writer")), "Locks")
    end

    test "a write whose end asks for no step is found" do
      assert_violates(SpecModel.check("MemoryPipe", bug("no_step")), "PipeEnds")
    end
  end

  describe "StreamWorker" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("StreamWorker"))
    end

    test "a worker that stays for the life of its stream is found" do
      assert_violates(SpecModel.check("StreamWorker", bug("no_stop")), "WorkerGoes")
    end

    test "a worker that stops while a cancel can still come is found" do
      assert_violates(SpecModel.check("StreamWorker", bug("stop_at_close")), "CancelHasState")
    end

    test "a stop of a worker with a detached callback is found" do
      assert_violates(SpecModel.check("StreamWorker", bug("ignore_detached")), "StopToIdle")
      assert_violates(SpecModel.check("StreamWorker", bug("kill_detached")), "NotCut")
    end

    test "a stream that forgets the result of a detached callback is found" do
      assert_violates(SpecModel.check("StreamWorker", bug("lost_result")), "WorkerGoes")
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

  describe "PipeTo" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("PipeTo"))
    end

    test "the design with the three options has all its properties" do
      options = {"Opts = {}", ~s(Opts = {"close", "abort", "cancel"})}
      assert_holds(SpecModel.check("PipeTo", options))
    end

    # The invariant `OkAtEnd` finds this fault before `AllChunks`.
    test "a last chunk that is lost when the source closes during a read is found" do
      changes = [{"    OkAtEnd\n", ""}, bug("lose_last_chunk")]
      assert_violates(SpecModel.check("PipeTo", changes), "AllChunks")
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

    test "a pipe that ignores the close of its destination by the sink is found" do
      assert_violates(SpecModel.check("PipeTo", bug("ignore_dest_close")), "Progress")
    end

    test "a pipe that fulfils when the sink closes the destination is found" do
      assert_violates(SpecModel.check("PipeTo", bug("dest_close_ok")), "OkAtEnd")
    end

    test "a pipe that keeps its locks is found" do
      assert_violates(SpecModel.check("PipeTo", bug("keep_lock")), "LocksReleased")
    end

    test "a pipe that ignores its signal is found" do
      assert_violates(SpecModel.check("PipeTo", bug("ignore_signal")), "Progress")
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
end
