---------------------------- MODULE WebSocketAuth ----------------------------
(* The authentication fetch of the opening handshake on HTTP/1.1, in the   *)
(* connector of Web.Internal.WebSocket.Connection. The URL has             *)
(* credentials. The first request has no field Authorization, and the     *)
(* server answers it with the status 401. The connector reads the body of *)
(* the 401, as a browser does, and sends one new request with the field.  *)
(*                                                                           *)
(* The new request goes on the connection of the 401 ("kept") when the     *)
(* connection can take it: the 401 is persistent (no Connection: close),  *)
(* its body has a length (Content-Length or the chunked coding) of 64 KiB *)
(* at most, the connector read all the body, and no byte came after the   *)
(* body. Else the request goes on a new connection ("new"). A close of the *)
(* connection before the end of the body also gives a new connection.     *)
(*                                                                           *)
(* The server can close a connection at each time. A close of the kept     *)
(* connection before the first byte of the response gives the request     *)
(* again on a new connection, one time: the server did not answer it, and *)
(* the request of a handshake has no body. A close after the first byte,  *)
(* or a close of a new connection, fails the handshake. The time limit of *)
(* the response (the setting receive_timeout) is for all the steps: it    *)
(* can fail the handshake at each time before the end.                    *)
(*                                                                           *)
(* WebSocketTunnel.tla has the choice of the transport. There, the        *)
(* authentication fetch of HTTP/1.1 is one step of the connector.         *)
(*                                                                           *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                       *)
EXTENDS Naturals

CONSTANTS
    Bug           \* "none", or the name of a rule to remove

VARIABLES
    phase,        \* "first", "body" (of the 401), "second" (the request with
                  \* the field Authorization), or "end"
    persistent,   \* TRUE when the 401 has no Connection: close
    length,       \* TRUE when the body of the 401 has a length
    small,        \* TRUE when the body of the 401 is 64 KiB at most
    extra,        \* TRUE when bytes came after the body of the 401
    read,         \* TRUE when the connector read all the body of the 401
    open,         \* TRUE while the server keeps the current connection
    on,           \* the connection of the request: "first", "kept", or "new"
    answered,     \* TRUE after the first byte of the response to the request
    connections,  \* the number of the connections
    retries,      \* the number of the new connections after a close of "kept"
    result,       \* "none", "open", or "failed"
    cause         \* the cause of a failure, or "none"

vars == <<phase, persistent, length, small, extra, read, open, on, answered, connections,
          retries, result, cause>>

body == <<persistent, length, small, extra, read>>

Init ==
    /\ phase = "first"
    /\ persistent = FALSE /\ length = FALSE /\ small = FALSE /\ extra = FALSE
    /\ read = FALSE
    /\ open = TRUE
    /\ on = "first"
    /\ answered = FALSE
    /\ connections = 1
    /\ retries = 0
    /\ result = "none"
    /\ cause = "none"

\* The connection of the 401 can take the new request.
Fits == persistent /\ length /\ small /\ ~extra

\* The rules of the connector, with the Bug values.
CanTake ==
    /\ persistent \/ Bug = "reuse_on_close"
    /\ length \/ Bug = "reuse_no_length"
    /\ small \/ Bug = "no_limit"
    /\ ~extra \/ Bug = "reuse_with_extra"

Reuse ==
    /\ Bug # "never_reuse"
    /\ CanTake
    /\ read \/ Bug = "reuse_before_end" \/ (~length /\ Bug = "reuse_no_length")

\* A close of the kept connection before the first byte of the response.
Retry ==
    /\ Bug # "no_retry"
    /\ on = "kept" \/ Bug = "retry_new_connection"
    /\ ~answered \/ Bug = "retry_after_answer"

-----------------------------------------------------------------------------
\* The steps of the server

\* The server answers the first request with a 401. A body with a length can
\* end at once, and bytes can come after it.
Unauthorized ==
    /\ phase = "first" /\ open
    /\ phase' = "body"
    /\ persistent' \in BOOLEAN /\ length' \in BOOLEAN /\ small' \in BOOLEAN
    /\ read' \in IF length' THEN BOOLEAN ELSE {FALSE}
    /\ extra' \in IF read' THEN BOOLEAN ELSE {FALSE}
    /\ answered' = TRUE
    /\ UNCHANGED <<open, on, connections, retries, result, cause>>

\* The rest of the body of the 401 comes. A body with no length ends only at
\* the close of the connection.
BodyEnds ==
    /\ phase = "body" /\ open /\ length /\ ~read
    /\ read' = TRUE
    /\ extra' \in BOOLEAN
    /\ UNCHANGED <<phase, persistent, length, small, open, on, answered, connections,
                   retries, result, cause>>

\* The first byte of the response to the request with the field.
Answer ==
    /\ phase = "second" /\ open /\ ~answered
    /\ answered' = TRUE
    /\ UNCHANGED <<phase, open, on, connections, retries, result, cause>>
    /\ UNCHANGED body

\* The end of the response: the status 101 opens the WebSocket, and a
\* different status (a second 401) fails the handshake.
Respond ==
    /\ phase = "second" /\ open /\ answered
    /\ phase' = "end"
    /\ \E r \in {"open", "failed"} :
           /\ result' = r
           /\ cause' = IF r = "open" THEN "none" ELSE "status"
    /\ UNCHANGED <<open, on, answered, connections, retries>>
    /\ UNCHANGED body

ServerCloses ==
    /\ phase # "end" /\ open
    /\ open' = FALSE
    /\ UNCHANGED <<phase, on, answered, connections, retries, result, cause>>
    /\ UNCHANGED body

-----------------------------------------------------------------------------
\* The steps of the connector

\* The request with the field Authorization: on the connection of the 401,
\* or on a new connection. The connector reads the body while the
\* connection can take the request, until the end of the body, the close of
\* the connection, or the time limit.
Authenticate ==
    /\ phase = "body"
    /\ \/ /\ Reuse
          /\ on' = "kept"
          /\ UNCHANGED <<open, connections>>
       \/ /\ ~CanTake \/ Bug = "never_reuse" \/ (~read /\ ~open)
          /\ on' = "new"
          /\ open' = TRUE
          /\ connections' = connections + 1
    /\ phase' = "second"
    /\ answered' = FALSE
    /\ UNCHANGED <<retries, result, cause>>
    /\ UNCHANGED body

\* The connector sees the close of the connection of a request: the request
\* again on a new connection, or the failure.
Closed ==
    /\ phase \in {"first", "second"} /\ ~open
    /\ IF phase = "second" /\ Retry
       THEN /\ on' = "new"
            /\ open' = TRUE
            /\ connections' = connections + 1
            /\ retries' = retries + 1
            /\ answered' = FALSE
            /\ UNCHANGED <<phase, result, cause>>
       ELSE /\ phase' = "end"
            /\ result' = "failed"
            /\ cause' = IF answered THEN "closed" ELSE "unanswered"
            /\ UNCHANGED <<open, on, answered, connections, retries>>
    /\ UNCHANGED body

\* The time limit of the response.
Timeout ==
    /\ phase # "end"
    /\ phase # "body" \/ Bug # "no_body_limit"
    /\ phase' = "end"
    /\ result' = "failed"
    /\ cause' = "timeout"
    /\ UNCHANGED <<open, on, answered, connections, retries>>
    /\ UNCHANGED body

Next ==
    \/ Unauthorized \/ BodyEnds \/ Answer \/ Respond \/ ServerCloses
    \/ Authenticate \/ Closed \/ Timeout
    \/ UNCHANGED vars

\* The connector and its timer do each step that they can do. The server can
\* stop.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Authenticate) /\ WF_vars(Closed) /\ WF_vars(Timeout)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ phase \in {"first", "body", "second", "end"}
    /\ persistent \in BOOLEAN /\ length \in BOOLEAN /\ small \in BOOLEAN
    /\ extra \in BOOLEAN /\ read \in BOOLEAN /\ open \in BOOLEAN
    /\ on \in {"first", "kept", "new"}
    /\ answered \in BOOLEAN
    /\ connections \in 1..3
    /\ retries \in 0..1
    /\ result \in {"none", "open", "failed"}

\* The request goes on the connection of the 401 only when the connection
\* can take it, and after all the body.
KeptFits == on = "kept" => Fits /\ read

\* A connection that can take the request gets it: no new connection when
\* the server did not close the connection of the 401.
ConnectionReused == (phase = "second" /\ on = "new" /\ retries = 0) => ~(Fits /\ read)

\* The request goes again on a new connection only after a close of the
\* kept connection.
RetryOnKept == [][retries' > retries => on = "kept"]_vars

\* ... and only when the server did not answer it.
RetryUnanswered == [][retries' > retries => ~answered]_vars

\* A close of the kept connection before the response does not fail the
\* handshake: the request goes again on a new connection.
RaceRetried == cause = "unanswered" => on # "kept"

\* The handshake ends: open, or failed.
HandshakeEnds == phase # "end" ~> result # "none"
=============================================================================
