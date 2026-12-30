defmodule Web.TLA.ModelCheck.WebSocketTest do
  # The model check of the specifications of WebSocket and WebSocketStream. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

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

    test "an end of the connection before the close frame of the client is found" do
      assert_violates(SpecModel.check("WebSocket", bug("read_before_reply")), "ReplyBeforeEnd")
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
end
