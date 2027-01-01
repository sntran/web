defmodule Web.TLA.ModelCheck.ServerTest do
  # The model check of the specifications of the server handler. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  # The checks with a bug use one chunk in each direction: the properties
  # find each bug with them, and the check takes a third of the time.
  defp check_exchange(bug) do
    SpecModel.check("ServerExchange", [
      bug,
      {"ReqChunks = 2", "ReqChunks = 1"},
      {"ResChunks = 2", "ResChunks = 1"}
    ])
  end

  # The process C is the process of a request of `Web.fetch/2`.
  defp check_fetch(bug) do
    SpecModel.check("ServerExchange", [
      bug,
      {"Fetch = FALSE", "Fetch = TRUE"},
      {"ReqChunks = 2", "ReqChunks = 0"}
    ])
  end

  describe "ServerExchange" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ServerExchange"))
    end

    test "the design has all its properties for the service worker of a fetch" do
      assert_holds(check_fetch(bug("none")))
    end

    test "a fetch that stops with no abort of the signal is found" do
      assert_violates(check_fetch(bug("silent_fetch_stop")), "StopSeen")
    end

    test "a handler that is not told to stop after a fetch is found" do
      assert_violates(check_fetch(bug("no_stop")), "StopsAfterPromises")
    end

    test "a late stream body that stays open after a fetch is found" do
      assert_violates(check_fetch(bug("drop_late")), "OutcomeTaken")
    end

    test "a failure that does not abort the signal is found" do
      assert_violates(
        check_exchange(bug("no_abort_on_failure")),
        "AbortWhenIncomplete"
      )
    end

    test "a stream body that stays open after the end of the exchange is found" do
      assert_violates(check_exchange(bug("keep_body")), "OutcomeTaken")
    end

    test "a read of the next chunk before the use of the last one is found" do
      assert_violates(check_exchange(bug("ask_ahead")), "OneChunk")
    end

    test "a read that waits after the stop of the handler is found" do
      assert_violates(check_exchange(bug("read_waits")), "ReadAnswered")
    end

    test "a conn that does not serve reads during the body of the response is found" do
      assert_violates(
        check_exchange(bug("no_reads_while_streaming")),
        "ReadAnswered"
      )
    end

    test "a failure after the head that ends the body is found" do
      assert_violates(check_exchange(bug("end_on_failure")), "CompleteFromEnd")
    end

    test "an abort after the end of the response is found" do
      assert_violates(
        check_exchange(bug("abort_after_end")),
        "NoAbortAfterComplete"
      )
    end

    test "a failed read before the head that ends the exchange is found" do
      assert_violates(check_exchange(bug("end_on_read_failure")), "HandlerFirst")
    end

    test "an abort of a request that goes to the next plug is found" do
      assert_violates(check_exchange(bug("pass_aborts")), "NextGetsConn")
    end

    test "a conn that goes to the next plug after a failed read is found" do
      assert_violates(check_exchange(bug("pass_after_failed_read")), "NextGetsConn")
    end

    test "a watcher that gets the handler process after its first promise is found" do
      assert_violates(check_exchange(bug("late_watch")), "NoRefusal")
    end

    test "a conn that goes to the next plug after a read of the body is found" do
      assert_violates(check_exchange(bug("pass_after_read")), "NextGetsConn")
    end

    test "a handler process that does not wait for the promise of the handler is found" do
      assert_violates(check_exchange(bug("stop_with_conn")), "OutcomeTaken")
    end

    test "a late stream body that no process cancels is found" do
      assert_violates(check_exchange(bug("drop_late")), "OutcomeTaken")
    end

    test "a read of a lifetime promise that waits for the stop of the handler is found" do
      assert_violates(
        check_exchange(bug("read_waits_for_handler")),
        "ReadAnswered"
      )
    end

    test "a handler process that stops before the lifetime promises is found" do
      assert_violates(check_exchange(bug("stop_at_end")), "PromisesKept")
    end

    test "an event that ends before the exchange is found" do
      assert_violates(check_exchange(bug("stop_before_end")), "NoRefusal")
    end

    test "an event that ends before the abort listeners is found" do
      assert_violates(check_exchange(bug("stop_before_listeners")), "NoRefusal")
    end

    test "a response that waits for the lifetime promises is found" do
      assert_violates(check_exchange(bug("response_waits")), "ExchangeEnds")
    end

    test "a handler process that stays after the lifetime promises is found" do
      assert_violates(check_exchange(bug("no_stop")), "StopsAfterPromises")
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

    test "a connection that ends with a pending promise of waitUntil is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("end_with_work")),
        "WorkContinues"
      )
    end

    test "a promise that a stopped keeper takes is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("take_after_stop")),
        "WorkContinues"
      )
    end

    test "a close that waits for the promises of waitUntil is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("close_waits_for_work")),
        "FailureCloses"
      )
    end

    test "a keeper that stays after its owner is found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("keeper_outside_owner"), deadlock: false),
        "KeeperFollowsOwner"
      )
    end

    test "connections that stay after the stop of the listener are found" do
      assert_violates(
        SpecModel.check("ServerListener", bug("connections_outside_listener")),
        "StopEnds"
      )
    end
  end

  describe "WebSocketUpgrade" do
    # With Bandit, the process of the connection runs the plug.
    @one_process {"Moves = TRUE", "Moves = FALSE"}

    test "the design has all its properties for each server" do
      assert_holds(SpecModel.check("WebSocketUpgrade"))
      assert_holds(SpecModel.check("WebSocketUpgrade", @one_process))
    end

    test "a socket that ends with the process of the plug is found" do
      assert_violates(SpecModel.check("WebSocketUpgrade", bug("watch_plug")), "SocketLives")
    end

    test "an upgrade with no time limit is found: the server refuses it and tells nobody" do
      assert_violates(SpecModel.check("WebSocketUpgrade", bug("no_time")), "ConnectionEnds")
    end

    test "a watcher that monitors the connection before the upgrade is found" do
      result = SpecModel.check("WebSocketUpgrade", bug("watch_connection"), deadlock: false)
      assert_violates(result, "ConnectionEnds")
    end

    test "a connection that tells the watcher itself is found: the notice can come late" do
      result = SpecModel.check("WebSocketUpgrade", bug("server_tells_watcher"))
      assert_violates(result, "CleanEnd")
    end
  end

  describe "WebSocketServer" do
    @no_reads {"Reads = TRUE", "Reads = FALSE"}
    @kill [{"Kill = FALSE", "Kill = TRUE"}, {"MaxMessages = 2", "MaxMessages = 1"}]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("WebSocketServer"))
    end

    test "the design has all its properties with two writes" do
      changes = [{"MaxWrites = 1", "MaxWrites = 2"}, {"MaxMessages = 2", "MaxMessages = 1"}]
      assert_holds(SpecModel.check("WebSocketServer", changes))
    end

    test "the design has all its properties for a handler that reads nothing" do
      assert_holds(SpecModel.check("WebSocketServer", @no_reads))
    end

    test "the design has all its properties when a different process stops the handler" do
      assert_holds(SpecModel.check("WebSocketServer", @kill))
    end

    test "a queue that goes with the end of the connection is found" do
      assert_violates(SpecModel.check("WebSocketServer", bug("drop_queue")), "NoLoss")
    end

    test "a handler process that stops before the engine is found" do
      assert_violates(SpecModel.check("WebSocketServer", bug("holder_leaves")), "CloseEvent")
    end

    test "a queue with no limit is found" do
      changes = [bug("no_wait"), @no_reads, {"MaxMessages = 2", "MaxMessages = 3"}]
      assert_violates(SpecModel.check("WebSocketServer", changes), "QueueBound")
    end

    test "a wait that returns for each write is found: the queue has no limit" do
      changes = [
        bug("return_each_write"),
        @no_reads,
        {"MaxMessages = 2", "MaxMessages = 3"},
        {"MaxWrites = 1", "MaxWrites = 2"}
      ]

      assert_violates(SpecModel.check("WebSocketServer", changes), "QueueBound")
    end

    test "a wait with no time is found: it does not see that the client is gone" do
      changes = [bug("wait_has_no_time"), @no_reads]
      assert_violates(SpecModel.check("WebSocketServer", changes), "ClientEnds")
    end

    test "a failure of the upgrade that the engine does not get is found" do
      result = SpecModel.check("WebSocketServer", bug("no_failed"), deadlock: false)
      assert_violates(result, "FailedEnds")
    end

    test "a connection that stays after the stop of the engine is found" do
      changes = [bug("no_monitor"), {"MaxWrites = 1", "MaxWrites = 0"} | @kill]
      assert_violates(SpecModel.check("WebSocketServer", changes), "EngineEnds")
    end
  end
end
