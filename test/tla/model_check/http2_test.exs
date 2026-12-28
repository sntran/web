defmodule Web.TLA.ModelCheck.HTTP2Test do
  # The model check of the specifications of the HTTP/2 connections. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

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
end
