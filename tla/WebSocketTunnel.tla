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
(* handshake goes on HTTP/1.1, on a new connection. A new connection can   *)
(* have other settings than the connection before. Else the server can    *)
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
(*                   stream, and the connection takes no new streams;      *)
(*   "unauthorized" - the status 401.                                       *)
(*                                                                           *)
(* Or the server does not answer. A tunnel that the server did not process *)
(* gets one new attempt, with the same choice of the transport. The engine *)
(* has one timer for the response of all the tunnels. The handshake of     *)
(* HTTP/1.1 has the time limits of its connector.                          *)
(*                                                                           *)
(* The authentication fetch of the Fetch Standard: the first request has no  *)
(* field Authorization. The status 401, for a URL with credentials, gives    *)
(* one new request with the field: a new tunnel with the same choice of the  *)
(* transport and the same timer, or a new request of HTTP/1.1 in the         *)
(* connector (WebSocketAuth.tla: on the connection of the 401 or on a new    *)
(* connection). It does not use the new attempt of a tunnel that the server  *)
(* did not process. Each later request keeps the field: a new attempt, and   *)
(* the HTTP/1.1 of a server with no extended CONNECT. A second 401 fails     *)
(* the handshake. A URL with a bad port gets the connector of HTTP/1.1,      *)
(* which fails with no connect: the model has it as the end "failed" of      *)
(* HTTP/1.1.                                                                 *)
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
    extended,     \* TRUE when the connection permits the extended CONNECT
    transport,    \* "none" before the start, "tunnel", or "http1"
    attempts,     \* the attempt of the tunnel: 0, 1, or 2 (the new attempt)
    tunnels,      \* the number of the tunnels that the engine opened
    live,         \* the number of the tunnels that the engine did not stop
    answer,       \* the answer to the current tunnel: see above, or "none"
    timer,        \* the timer of the response: "none" or "running"
    timers,       \* the number of the timers that the engine started
    result,       \* "none", "open", "failed", or "closed" (after the open)
    cause,        \* the cause of a failure, or "none"
    credentials,  \* TRUE when the URL has a user or a password
    authentication, \* TRUE when the requests have the field Authorization
    auths,        \* the number of the authentication fetches
    challenged    \* TRUE after a 401 to a request with no Authorization

vars == <<protocols, shared, extended, transport, attempts, tunnels, live, answer,
          timer, timers, result, cause, credentials, authentication, auths, challenged>>

auth == <<authentication, auths, challenged>>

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
    /\ credentials \in BOOLEAN
    /\ authentication = (Bug = "auth_first" /\ credentials)
    /\ auths = 0
    /\ challenged = FALSE

\* The choice of the transport: a tunnel, or HTTP/1.1.
Tunnel == protocols = "h2" \/ (protocols = "both" /\ shared)

-----------------------------------------------------------------------------
\* The steps of the engine

\* A new tunnel. Web.Dispatcher.HTTP.Multiplex.get/1 starts a connection
\* when the origin has none: its settings can be different.
OpenTunnel(n) ==
    /\ transport' = "tunnel"
    /\ attempts' = n
    /\ tunnels' = tunnels + 1
    /\ shared' = TRUE
    /\ extended' \in IF shared THEN {extended} ELSE BOOLEAN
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
            /\ UNCHANGED <<shared, extended, attempts, tunnels, live, answer, timer, timers>>
    /\ UNCHANGED <<protocols, result, cause, credentials>>
    /\ UNCHANGED auth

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
    /\ IF Tunnel \/ Bug = "retry_ignores_choice"
       THEN /\ OpenTunnel(2)
            /\ live' = IF Bug = "keep_old_tunnel" THEN live + 1 ELSE live
            /\ timer' = IF Bug = "timer_per_attempt" THEN "running" ELSE timer
            /\ timers' = IF Bug = "timer_per_attempt" THEN timers + 1 ELSE timers
            /\ UNCHANGED <<result, cause>>
       ELSE /\ Fallback
            /\ attempts' = 2
            /\ UNCHANGED <<shared, extended, tunnels, answer, timers, result, cause>>
    /\ authentication' = IF Bug = "retry_drops_field" THEN FALSE ELSE authentication
    /\ UNCHANGED <<auths, challenged>>

\* The authentication fetch: the URL has credentials, and the requests do
\* not have the field.
Auth ==
    /\ credentials \/ Bug = "auth_without_credentials"
    /\ ~authentication \/ Bug = "auth_forever"
    /\ Bug # "no_auth"
    \* The bound of the model: the design never starts a second one.
    /\ auths < 2

\* A 401: the authentication fetch starts. A new tunnel with the same choice
\* of the transport, the same number of attempts, and the same timer, or
\* HTTP/1.1 when the choice is HTTP/1.1 now.
AuthFetch ==
    /\ IF Tunnel
       THEN /\ OpenTunnel(IF Bug = "auth_counts_attempt" THEN 2 ELSE attempts)
            /\ UNCHANGED live
            /\ timer' = IF Bug = "auth_new_timer" THEN "running" ELSE timer
            /\ timers' = IF Bug = "auth_new_timer" THEN timers + 1 ELSE timers
            /\ UNCHANGED <<result, cause>>
       ELSE /\ Fallback
            /\ UNCHANGED <<shared, extended, attempts, tunnels, answer, timers, result, cause>>
    /\ authentication' = TRUE
    /\ auths' = auths + 1
    /\ challenged' = (challenged \/ ~authentication)

\* A tunnel that the server did not process gets a new attempt, once.
Retry ==
    /\ answer \in {"unprocessed", "goaway"}
    /\ attempts = 1 \/ Bug = "retry_forever"
    /\ Bug # "no_retry"
    \* The bound of the model: the design never opens more tunnels than
    \* TunnelsBounded permits.
    /\ tunnels < 3 + auths

\* The engine handles the answer to its tunnel.
HandleAnswer ==
    /\ transport = "tunnel" /\ result = "none" /\ answer # "none"
    /\ CASE answer = "accept" ->
              /\ result' = "open"
              /\ timer' = "none"
              /\ UNCHANGED <<shared, extended, transport, attempts, tunnels, live, answer,
                             timers, cause>>
              /\ UNCHANGED auth
         [] answer = "no_extended" /\ Bug # "no_fallback" ->
              /\ Fallback
              /\ UNCHANGED <<shared, extended, attempts, tunnels, answer, timers, result, cause>>
              /\ authentication' =
                     IF Bug = "no_extended_drops_field" THEN FALSE ELSE authentication
              /\ UNCHANGED <<auths, challenged>>
         [] Retry ->
              Again
         [] answer = "unauthorized" /\ Auth ->
              AuthFetch
         [] OTHER ->
              /\ Fail(answer)
              /\ UNCHANGED <<shared, extended, transport, attempts, tunnels, answer, timers>>
              /\ challenged' = (challenged \/ (answer = "unauthorized" /\ ~authentication))
              /\ UNCHANGED <<authentication, auths>>
    /\ UNCHANGED <<protocols, credentials>>

\* The timer of the response stops the handshake of a tunnel.
TimerFires ==
    /\ transport = "tunnel" /\ result = "none" /\ timer = "running"
    /\ Fail("timeout")
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, answer,
                   timers, credentials>>
    /\ UNCHANGED auth

\* The handshake of HTTP/1.1 ends: its connector has time limits.
Http1Ends(r) ==
    /\ transport = "http1" /\ result = "none"
    /\ result' = r
    /\ cause' = IF r = "failed" THEN "http1" ELSE "none"
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, live, answer,
                   timer, timers, credentials>>
    /\ UNCHANGED auth

Http1Done == \E r \in {"open", "failed"} : Http1Ends(r)

\* The server of HTTP/1.1 answers 401: the connector starts the
\* authentication fetch (see WebSocketAuth.tla), or the handshake fails.
Http1Unauthorized ==
    /\ transport = "http1" /\ result = "none"
    /\ IF Auth
       THEN /\ authentication' = TRUE
            /\ auths' = auths + 1
            /\ UNCHANGED <<result, cause>>
       ELSE /\ result' = "failed"
            /\ cause' = "unauthorized"
            /\ UNCHANGED <<authentication, auths>>
    /\ challenged' = (challenged \/ ~authentication)
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, live, answer,
                   timer, timers, credentials>>

\* close/3, or the stop of the holder, during the handshake: the engine
\* stops, and its tunnel stops.
Abort ==
    /\ transport # "none" /\ result = "none"
    /\ Fail("abort")
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, answer,
                   timers, credentials>>
    /\ UNCHANGED auth

-----------------------------------------------------------------------------
\* The steps of the connection and of the server

\* The connection answers at once: the server does not permit the extended
\* CONNECT.
NoExtended ==
    /\ transport = "tunnel" /\ result = "none" /\ answer = "none" /\ ~extended
    /\ answer' = "no_extended"
    /\ UNCHANGED <<protocols, shared, extended, transport, attempts, tunnels, live, timer,
                   timers, result, cause, credentials>>
    /\ UNCHANGED auth

ServerAnswers(a) ==
    /\ transport = "tunnel" /\ result = "none" /\ answer = "none" /\ extended
    /\ answer' = a
    /\ shared' = IF a = "goaway" THEN FALSE ELSE shared
    /\ UNCHANGED <<protocols, extended, transport, attempts, tunnels, live, timer, timers,
                   result, cause, credentials>>
    /\ UNCHANGED auth

\* The connection stops to take new streams (a GOAWAY for the later
\* streams) before the answer: the current tunnel continues.
ConnectionLeaves ==
    /\ transport = "tunnel" /\ result = "none" /\ shared
    /\ shared' = FALSE
    /\ UNCHANGED <<protocols, extended, transport, attempts, tunnels, live, answer, timer,
                   timers, result, cause, credentials>>
    /\ UNCHANGED auth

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
            /\ UNCHANGED <<shared, extended, transport, attempts, tunnels, answer, timer,
                           timers, cause>>
    /\ UNCHANGED <<protocols, credentials>>
    /\ UNCHANGED auth

Next ==
    \/ Start \/ HandleAnswer \/ TimerFires \/ Http1Done \/ Http1Unauthorized \/ Abort
    \/ NoExtended
    \/ \E a \in {"accept", "refuse", "reset", "unprocessed", "goaway", "unauthorized"} :
           ServerAnswers(a)
    \/ ConnectionLeaves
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
                   "goaway", "unauthorized"}
    /\ timer \in {"none", "running"}
    /\ result \in {"none", "open", "failed", "closed"}
    /\ credentials \in BOOLEAN /\ authentication \in BOOLEAN /\ challenged \in BOOLEAN
    /\ auths \in 0..2

\* A new tunnel only for the choice of the setting: never for [:http1], and
\* for [:http1, :http2] only on a shared connection that exists.
TunnelChosen == [][tunnels' > tunnels => Tunnel]_vars

\* The engine opens two tunnels at most, and one more for the
\* authentication fetch: the library does not open tunnels with no limit.
TunnelsBounded == tunnels <= 2 + auths

\* A tunnel that the server did not process fails the handshake only after
\* the new attempt. The authentication fetch is not the new attempt.
UnprocessedRetried ==
    cause \in {"unprocessed", "goaway"} => attempts = 2 /\ tunnels = 2 + auths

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

\* The first request has no Authorization: the field comes after a 401.
AuthAfter401 == authentication => challenged

\* One authentication fetch at most.
AuthOnce == auths <= 1

\* The field only for a URL with credentials.
AuthNeedsCredentials == authentication => credentials

\* A 401 fails the handshake only after the authentication fetch, or for a
\* URL with no credentials.
CredentialsUsed == cause = "unauthorized" => authentication \/ ~credentials

\* Each request after the authentication fetch keeps the field.
AuthKept == [][authentication => authentication']_vars

\* The handshake ends: open, or failed.
HandshakeEnds == transport # "none" ~> result # "none"
=============================================================================
