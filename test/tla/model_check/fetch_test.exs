defmodule Web.TLA.ModelCheck.FetchTest do
  # The model check of the specifications of fetch, its connections, and its bodies. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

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

  describe "Misdirected" do
    # The shared connection of HTTP/2 in place of the pool.
    @shared_connection {"Shared = FALSE", "Shared = TRUE"}
    @stream_body {"Streams = {}", "Streams = {2}"}
    # More requests than the limit of the pool. The check of the properties
    # of the full run needs much more time for so many states.
    @no_liveness {"PROPERTIES\n    EachRequestEnds\n    LeftCloses\n", ""}
    @three_requests [
      @no_liveness,
      {"Requests = {1, 2}", "Requests = {1, 2, 3}"},
      {"MaxConns = 6", "MaxConns = 8"}
    ]

    test "the design has all its properties with the pool" do
      assert_holds(SpecModel.check("Misdirected"))
      assert_holds(SpecModel.check("Misdirected", [@stream_body]))

      assert_holds(SpecModel.check("Misdirected", [{"Idle = 2", "Idle = 0"}]))
      assert_holds(SpecModel.check("Misdirected", [{"Idle = 2", "Idle = 1"}]))
      assert_holds(SpecModel.check("Misdirected", @three_requests))
    end

    test "the design has all its properties with the shared connection" do
      assert_holds(SpecModel.check("Misdirected", [@shared_connection]))
      assert_holds(SpecModel.check("Misdirected", [@shared_connection, @stream_body]))
    end

    test "a request that does not go again is found" do
      assert_violates(SpecModel.check("Misdirected", bug("no_new_attempt")), "LastStatus")
    end

    test "a new attempt with no limit is found" do
      assert_violates(SpecModel.check("Misdirected", bug("no_limit")), "OneMoreTime")

      assert_violates(
        SpecModel.check("Misdirected", [@shared_connection, bug("no_limit")]),
        "OneMoreTime"
      )
    end

    test "a body from a stream that goes again is found" do
      assert_violates(
        SpecModel.check("Misdirected", [@stream_body, bug("stream_again")]),
        "StreamOneTime"
      )
    end

    test "a new attempt on an idle connection is found" do
      assert_violates(SpecModel.check("Misdirected", bug("reuse_idle")), "NewerConnection")
    end

    test "an idle connection that stays open when the new attempt connects is found" do
      assert_violates(
        SpecModel.check("Misdirected", [bug("keep_idle") | @three_requests]),
        "PoolLimit"
      )
    end

    # The process gives the status 421 before it leaves the registry: the new
    # attempt finds the same connection.
    test "a shared connection that leaves the registry too late is found" do
      assert_violates(
        SpecModel.check("Misdirected", [@shared_connection, bug("late_leave")]),
        "NewerConnection"
      )
    end

    test "a shared connection that does not stop after the status is found" do
      assert_violates(
        SpecModel.check("Misdirected", [@shared_connection, bug("no_stop")]),
        "LeftCloses"
      )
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
