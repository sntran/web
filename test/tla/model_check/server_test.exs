defmodule Web.TLA.ModelCheck.ServerTest do
  # The model check of the specifications of the server handler. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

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
end
