--------------------------- MODULE WebSocketTunnel ---------------------------
(* The transport of one Web.WebSocket or Web.WebSocketStream during its     *)
(* opening handshake: Web.Internal.WebSocket.Connection. The setting        *)
(* :http_protocols selects HTTP/1.1, or a tunnel of the extended CONNECT of *)
(* RFC 8441 on the shared HTTP/2 connection of the origin (see             *)
(* Http2Tunnel.tla):                                                        *)
(*                                                                           *)
(*   "h1"   - [:http1]: HTTP/1.1.                                          *)
(*   "h2"   - [:http2]: a tunnel. An origin with no shared connection gets *)
(*            a new one.                                                    *)
(*   "both" - [:http1, :http2]: a tunnel only when the origin has a shared *)
(*            connection that takes new streams, else HTTP/1.1.            *)
(*                                                                           *)
(* The connection answers a tunnel with "no_extended" when the server did  *)
(* not send SETTINGS_ENABLE_CONNECT_PROTOCOL with the value 1. Then the    *)
(* handshake goes on HTTP/1.1, on a new connection. Else the server can    *)
(* answer:                                                                   *)
(*                                                                           *)
(*   "accept"      - the status 200, and the checks of the fields pass;    *)
(*   "refuse"      - a different status, or a check fails;                 *)
(*   "reset"       - a different error of the stream, or the stop of the   *)
(*                   connection process with a different reason;           *)
(*   "unprocessed" - the server did not process the stream: the error     *)
(*                   :unprocessed, :refused, or REFUSED_STREAM, or the     *)
(*                   stop of the connection process with the reason        *)
(*                   :normal or :noproc;                                    *)
(*   "goaway"      - a GOAWAY frame: the server did not process the       *)
(*                   stream, and the connection takes no new streams.      *)
(*                                                                           *)
(* Or the server does not answer. A tunnel that the server did not process *)
(* gets one new attempt, with the same choice of the transport. The engine *)
(* has one timer for the response of all the tunnels. The handshake of     *)
(* HTTP/1.1 has the time limits of its connector.                          *)
(*                                                                           *)
(* After the open, WebSocket.tla describes the engine: the tunnel is its   *)
(* wire. The data and the END_STREAM flag of the server are the frames and *)
(* "eof"; RST_STREAM is "eof" also. The acknowledgements of the writes of  *)
(* the tunnel (Http2Tunnel.tla) come in the sequence of the writes, as the *)
(* steps of the writer. Here an open tunnel can only fail.                 *)
(*                                                                           *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                       *)
EXTENDS Naturals

CONSTANTS
    Bug           \* "none", or the name of a rule to remove

VARIABLES
    protocols,    \* the setting: "h1", "h2", or "both"
    shared,       \* TRUE while the origin has a connection for new streams
    extended,     \* TRUE when the server permits the extended CONNECT
    transport,    \* "none" before the start, "tunnel", or "http1"
    attempts,     \* the attempt of the tunnel: 0, 1, or 2 (the new attempt)
    tunnels,      \* the number of the tunnels that the engine opened
    live,         \* the number of the tunnels that the engine did not stop
    answer,       \* the answer to the current tunnel: see above, or "none"
    timer,        \* the timer of the response: "none" or "running"
    timers,       \* the number of the timers that the engine started
    result,       \* "none", "open", "failed", or "closed" (after the open)
    cause         \* the cause of a failure, or "none"

vars == <<protocols, shared, extended, transport, attempts, tunnels, live, answer,
          timer, timers, result, cause>>

Init ==
    /\ protocols \in {"h1", "h2", "both"}
    /\ shared \in BOOLEAN
    /\ extended \in BOOLEAN
    /\ transport = "none"
    /\ attempts = 0
    /\ tunnels = 0
    /\ live = 0
    /\ answer = "none"
    /\ timer = "none"
    /\ timers = 0
    /\ result = "none"
    /\ cause = "none"

\* The choice of the transport: a tunnel, or HTTP/1.1.
Tunnel == protocols = "h2" \/ (protocols = "both" /\ shared)

-----------------------------------------------------------------------------
\* The steps of the engine

\* A new tunnel. Web.Dispatcher.HTTP.Multiplex.get/1 starts a connection
\* when the origin has none.
OpenTunnel(n) ==
    /\ transport' = "tunnel"
    /\ attempts' = n
    /\ tunnels' = tunnels + 1
    /\ shared' = TRUE
    /\ answer' = "none"

Start ==
    /\ transport = "none"
    /\ IF Tunnel
          \/ (Bug = "tunnel_on_h1" /\ protocols = "h1")
          \/ (Bug = "mixed_starts_connection" /\ protocols = "both")
       THEN /\ OpenTunnel(1)
            /\ live' = 1
            /\ timer' = IF Bug = "no_handshake_timer" THEN "none" ELSE "running"
            /\ timers' = IF Bug = "no_handshake_timer" THEN 0 ELSE 1
       ELSE /\ transport' = "http1"
            /\ UNCHANGED <<shared, attempts, tunnels, live, answer, timer, timers>>
    /\ UNCHANGED <<protocols, extended, result, cause>>

\* The end of the handshake with an error: the engine stops, and its
\* tunnel stops (a cancel).
Fail(c) ==
    /\ result' = "failed"
    /\ cause' = c
    /\ live' = IF Bug = "fail_keeps_tunnel" THEN live ELSE 0
    /\ timer' = "none"

\* HTTP/1.1 on a new connection: the tunnel and its timer stop.
Fallback ==
    /\ transport' = "http1"
    /\ live' = 0
    /\ timer' = "none"

\* One new attempt, with the same choice of the transport and the same
\* timer. The first tunnel stops.
Again ==
    IF Tunnel \/ Bug = "retry_ignores_choice"
    THEN /\ OpenTunnel(2)
         /\ live' = IF Bug = "keep_old_tunnel" THEN live + 1 ELSE live
         /\ timer' = IF Bug = "timer_per_attempt" THEN "running" ELSE timer
         /\ timers' = IF Bug = "timer_per_attempt" THEN timers + 1 ELSE timers
         /\ UNCHANGED <<result, cause>>
    ELSE /\ Fallback
         /\ attempts' = 2
         /\ UNCHANGED <<shared, tunnels, answer, timers, result, cause>>

\* A tunnel that the server did not process gets a new attempt, once.
Retry ==
    /\ answer \in {"unprocessed", "goaway"}
    /\ attempts = 1 \/ Bug = "retry_forever"
    /\ Bug # "no_retry"
    \* The bound of the model: the design never opens a third tunnel.
    /\ tunnels < 3

\* The engine handles the answer to its tunnel.
HandleAnswer ==
    /\ transport = "tunnel" /\ result = "none" /\ answer # "none"
    /\ CASE answer = "accept" ->
              /\ result' = "open"
              /\ timer' = "none"
              /\ UNCHANGED <<shared, transport, attempts, tunnels, live, answer, timers,
                             cause>>
         [] answer = "no_extended" /\ Bug # "no_fallback" ->
              /\ Fallback
              /\ UNCHANGED <<shared, attempts, tunnels, answer, timers, result, cause>>
         [] Retry ->
              Again
         [] OTHER ->
              /\ Fail(answer)
              /\ UNCHANGED <<shared, transport, attempts, tunnels, answer, timers>>
    /\ UNCHANGED <<protocols, extended>>

\* The timer of the response stops the handshake of a tunnel.
TimerFires ==
    /\ transport = "tunnel" /\ result = "none" /\ timer = "running"
    /\ Fail("timeout")
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, answer,
                   timers>>

\* The handshake of HTTP/1.1 ends: its connector has time limits.
Http1Ends(r) ==
    /\ transport = "http1" /\ result = "none"
    /\ result' = r
    /\ cause' = IF r = "failed" THEN "http1" ELSE "none"
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, live, answer,
                   timer, timers>>

Http1Done == \E r \in {"open", "failed"} : Http1Ends(r)

\* close/3, or the stop of the holder, during the handshake: the engine
\* stops, and its tunnel stops.
Abort ==
    /\ transport # "none" /\ result = "none"
    /\ Fail("abort")
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, answer,
                   timers>>

-----------------------------------------------------------------------------
\* The steps of the connection and of the server

\* The connection answers at once: the server does not permit the extended
\* CONNECT.
NoExtended ==
    /\ transport = "tunnel" /\ result = "none" /\ answer = "none" /\ ~extended
    /\ answer' = "no_extended"
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, live, timer,
                   timers, result, cause>>

ServerAnswers(a) ==
    /\ transport = "tunnel" /\ result = "none" /\ answer = "none" /\ extended
    /\ answer' = a
    /\ shared' = IF a = "goaway" THEN FALSE ELSE shared
    /\ UNCHANGED <<protocols, extended, transport, attempts, tunnels, live, timer, timers,
                   result, cause>>

\* An open tunnel fails: a reset, or the stop of the connection process.
\* The engine closes the WebSocket (WebSocket.tla: "eof").
OpenFails ==
    /\ transport = "tunnel" /\ result = "open"
    /\ IF Bug = "retry_after_open" /\ attempts = 1
       THEN /\ OpenTunnel(2)
            /\ result' = "none"
            /\ UNCHANGED <<live, timer, timers, cause>>
       ELSE /\ result' = "closed"
            /\ live' = 0
            /\ UNCHANGED <<shared, transport, attempts, tunnels, answer, timer, timers,
                           cause>>
    /\ UNCHANGED <<protocols, extended>>

Next ==
    \/ Start \/ HandleAnswer \/ TimerFires \/ Http1Done \/ Abort
    \/ NoExtended
    \/ \E a \in {"accept", "refuse", "reset", "unprocessed", "goaway"} : ServerAnswers(a)
    \/ OpenFails
    \/ UNCHANGED vars

\* The engine, its timer, the connection, and the connector of HTTP/1.1 do
\* each step that they can do. The server can stop.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Start) /\ WF_vars(HandleAnswer) /\ WF_vars(TimerFires)
    /\ WF_vars(Http1Done) /\ WF_vars(NoExtended)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ protocols \in {"h1", "h2", "both"}
    /\ transport \in {"none", "tunnel", "http1"}
    /\ attempts \in 0..2
    /\ answer \in {"none", "no_extended", "accept", "refuse", "reset", "unprocessed",
                   "goaway"}
    /\ timer \in {"none", "running"}
    /\ result \in {"none", "open", "failed", "closed"}

\* A new tunnel only for the choice of the setting: never for [:http1], and
\* for [:http1, :http2] only on a shared connection that exists.
TunnelChosen == [][tunnels' > tunnels => Tunnel]_vars

\* The engine opens two tunnels at most: the library does not open tunnels
\* with no limit.
TunnelsBounded == tunnels <= 2

\* A tunnel that the server did not process fails the handshake only after
\* the new attempt.
UnprocessedRetried == cause \in {"unprocessed", "goaway"} => attempts = 2

\* A server with no extended CONNECT gets HTTP/1.1: it is not a failure.
NoExtendedFallsBack == cause # "no_extended"

\* The engine stops each tunnel before the next one, and at the end.
OneLiveTunnel == live <= 1

Released == result \in {"failed", "closed"} => live = 0

\* One timer for all the tunnels: the handshake has the time of the setting
\* receive_timeout at most, also with the new attempt.
HandshakeTimeBound == timers <= 1

\* No new tunnel after the open.
NoTunnelAfterOpen == [][result = "open" => tunnels' = tunnels]_vars

\* The handshake ends: open, or failed.
HandshakeEnds == transport # "none" ~> result # "none"
=============================================================================
