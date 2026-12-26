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
end
