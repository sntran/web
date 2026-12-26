----------------------------- MODULE SocketClose -----------------------------
(* The close of a Web.Socket, as the Sockets API of WinterTC specifies:    *)
(* see Web.Socket.                                                          *)
(*                                                                          *)
(* A socket connects, and then the peer, the reader, the writer, and the   *)
(* holder of the socket do their steps in each sequence. The promise       *)
(* `closed` fulfils only at close(), or when the socket reads the end of   *)
(* the data of the peer with no allowHalfOpen. It rejects only when the    *)
(* connection fails. A cancel of the readable side and a close or an       *)
(* abort of the writable side do not close the socket. The writer sends    *)
(* the end of its data (a TCP half close). startTls() closes the first     *)
(* socket, and a second socket uses the connection.                        *)
(*                                                                          *)
(* A write during the connect waits for the connection. When the           *)
(* connection fails, the write rejects with the error of the failure, as   *)
(* closed. At close(), it rejects with the error of a closed socket.       *)
(*                                                                          *)
(* A write after the connect runs in the process of the sink, and the      *)
(* socket can read the end of the data of the peer during that write. The  *)
(* write gets the result of its send: when its bytes are at the peer, it   *)
(* fulfils. The close of the transport ends a send that waits, and the     *)
(* write rejects with that failure.                                        *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The values are the behavior of the library before   *)
(* version 0.5.0.                                                           *)
EXTENDS Naturals

CONSTANTS
    HalfOpen,  \* the option allowHalfOpen
    Bug        \* "none", or the name of a rule to remove

VARIABLES
    conn,         \* the transport: "connecting", "open", or "closed"
    opened,       \* the promise opened: "pending", "fulfilled", or "rejected"
    closed,       \* the promise closed: "pending", "fulfilled", or "rejected"
    readable,     \* the readable side: "readable", or "closed" (end or cancel)
    writable,     \* the writable side: "writable", "closed", or "errored"
    peerFin,      \* TRUE after the peer sent the end of its data
    finSent,      \* TRUE after the socket sent the end of its data
    why,          \* the cause of the end of the socket, or "none"
    gen,          \* 1 for the first socket, 2 for the socket of startTls()
    firstClosed,  \* the promise closed of the first socket
    upgraded,     \* the attribute upgraded of the first socket
    write,        \* a write during the connect: "none", "waiting", "sent",
                  \* "failure" (it rejects with the error of the failure),
                  \* or "closed" (with the error of a closed socket)
    flight,       \* a write after the connect: "none", "sending" (the
                  \* process of the sink sends it), "sent" (its bytes are at
                  \* the peer, and the result goes to the stream),
                  \* "fulfilled", "failure" (the transport closed during the
                  \* send), or "closed" (it rejects with the error of a
                  \* closed stream)
    atPeer        \* TRUE after the bytes of that write are at the peer

vars == <<conn, opened, closed, readable, writable, peerFin, finSent, why,
          gen, firstClosed, upgraded, write, flight, atPeer>>

Init ==
    /\ conn = "connecting"
    /\ opened = "pending"
    /\ closed = "pending"
    /\ readable = "readable"
    /\ writable = "writable"
    /\ peerFin = FALSE
    /\ finSent = FALSE
    /\ why = "none"
    /\ gen = 1
    /\ firstClosed = "pending"
    /\ upgraded = FALSE
    /\ write = "none"
    /\ flight = "none"
    /\ atPeer = FALSE

\* The writer writes during the connect: the write waits for the
\* connection.
WriteEarly ==
    /\ conn = "connecting"
    /\ writable = "writable"
    /\ write = "none"
    /\ write' = "waiting"
    /\ UNCHANGED <<conn, opened, closed, readable, writable, peerFin, finSent,
                   why, gen, firstClosed, upgraded, flight, atPeer>>

\* The connect, or the TLS handshake of the second socket, is complete. A
\* write that waits goes on the connection.
Connected ==
    /\ conn = "connecting"
    /\ conn' = "open"
    /\ opened' = "fulfilled"
    /\ write' = IF write = "waiting" THEN "sent" ELSE write
    /\ UNCHANGED <<closed, readable, writable, peerFin, finSent, why, gen,
                   firstClosed, upgraded, flight, atPeer>>

\* The connection fails, at the connect or later: opened (if it is pending)
\* and closed reject, the readable side is cancelled, and the writable side
\* is aborted. A write that waits rejects with the error of the failure.
\* With the bug, the server answers the write with no error, and the write
\* reads the error from closed. The settle of closed is a message to the
\* process of the promise, thus the write can find closed still pending,
\* and take the error of a closed socket.
Fail ==
    /\ conn /= "closed"
    /\ conn' = "closed"
    /\ opened' = IF opened = "pending" THEN "rejected" ELSE opened
    /\ closed' = "rejected"
    /\ readable' = "closed"
    /\ writable' = IF writable = "writable" THEN "errored" ELSE writable
    /\ why' = "failure"
    /\ write' \in IF write /= "waiting" THEN {write}
                   ELSE IF Bug = "write_reads_closed" THEN {"failure", "closed"}
                   ELSE {"failure"}
    /\ UNCHANGED <<peerFin, finSent, gen, firstClosed, upgraded, flight, atPeer>>

\* The peer sends the end of its data.
PeerFin ==
    /\ conn = "open"
    /\ ~peerFin
    /\ peerFin' = TRUE
    /\ UNCHANGED <<conn, opened, closed, readable, writable, finSent, why, gen,
                   firstClosed, upgraded, write, flight, atPeer>>

\* The socket reads the end of the data: the readable side closes. With no
\* allowHalfOpen, the writable side and the socket close too, and closed
\* fulfils. With the bug, the option has no effect. A write in flight
\* stays in flight: the writable side closes after it. With the bug
\* "close_rejects_flight", the close rejects that write with the error of a
\* closed stream, as before this rule.
ReadEnd ==
    /\ conn = "open"
    /\ peerFin
    /\ readable = "readable"
    /\ readable' = "closed"
    /\ IF HalfOpen /\ Bug /= "half_open_ignored"
       THEN UNCHANGED <<conn, closed, writable, why, flight>>
       ELSE /\ conn' = "closed"
            /\ closed' = "fulfilled"
            /\ writable' = IF writable = "writable" THEN "closed" ELSE writable
            /\ why' = "eof"
            /\ flight' = IF Bug = "close_rejects_flight" /\ flight \in {"sending", "sent"}
                          THEN "closed" ELSE flight
    /\ UNCHANGED <<opened, peerFin, finSent, gen, firstClosed, upgraded, write, atPeer>>

\* The reader cancels the readable side: the socket reads no more data. With
\* the bug, the cancel closes the socket and fulfils closed.
Cancel ==
    /\ conn /= "closed"
    /\ readable = "readable"
    /\ readable' = "closed"
    /\ IF Bug = "cancel_closes"
       THEN /\ conn' = "closed"
            /\ closed' = "fulfilled"
            /\ writable' = IF writable = "writable" THEN "errored" ELSE writable
            /\ why' = "cancel"
       ELSE UNCHANGED <<conn, closed, writable, why>>
    /\ UNCHANGED <<opened, peerFin, finSent, gen, firstClosed, upgraded, write, flight,
                   atPeer>>

\* The writer closes the writable side: the socket sends the end of its
\* data. With the bug, the close closes the socket and fulfils closed, as
\* before version 0.5.0. The close comes after the write in flight, as the
\* Streams Standard specifies.
CloseWriter ==
    /\ conn = "open"
    /\ writable = "writable"
    /\ flight \notin {"sending", "sent"}
    /\ writable' = "closed"
    /\ finSent' = TRUE
    /\ IF Bug = "writer_close_closes"
       THEN /\ conn' = "closed"
            /\ closed' = "fulfilled"
            /\ readable' = "closed"
            /\ why' = "writer"
       ELSE UNCHANGED <<conn, closed, readable, why>>
    /\ UNCHANGED <<opened, peerFin, gen, firstClosed, upgraded, write, flight, atPeer>>

\* The writer aborts the writable side: the socket sends the end of its
\* data. With the bug, the abort closes the socket too. The abort comes
\* after the write in flight, as the Streams Standard specifies.
AbortWriter ==
    /\ conn = "open"
    /\ writable = "writable"
    /\ flight \notin {"sending", "sent"}
    /\ writable' = "errored"
    /\ finSent' = TRUE
    /\ IF Bug = "writer_close_closes"
       THEN /\ conn' = "closed"
            /\ closed' = "fulfilled"
            /\ readable' = "closed"
            /\ why' = "writer"
       ELSE UNCHANGED <<conn, closed, readable, why>>
    /\ UNCHANGED <<opened, peerFin, gen, firstClosed, upgraded, write, flight, atPeer>>

\* close(reason): the readable side is cancelled, the writable side is
\* aborted, a pending opened rejects, and closed fulfils. The holder that
\* stops does the same. A write that waits rejects with the error of a
\* closed socket. With the bug, a pending opened stays pending.
Close ==
    /\ conn /= "closed"
    /\ conn' = "closed"
    /\ opened' = IF opened = "pending" /\ Bug /= "close_keeps_opened"
                 THEN "rejected" ELSE opened
    /\ closed' = "fulfilled"
    /\ readable' = "closed"
    /\ writable' = IF writable = "writable" THEN "errored" ELSE writable
    /\ why' = "close"
    /\ write' = IF write = "waiting" THEN "closed" ELSE write
    /\ UNCHANGED <<peerFin, finSent, gen, firstClosed, upgraded, flight, atPeer>>

\* startTls() on the first socket: the first socket is upgraded and closed,
\* and the second socket starts its handshake on the connection. With the
\* bug, the first socket stays open. The spec has no write in flight at
\* startTls(): the bytes of such a write go on the connection before the
\* handshake.
StartTls ==
    /\ gen = 1
    /\ conn = "open"
    /\ readable = "readable"
    /\ writable = "writable"
    /\ ~peerFin
    /\ flight \notin {"sending", "sent"}
    /\ gen' = 2
    /\ upgraded' = TRUE
    /\ firstClosed' = IF Bug = "upgrade_keeps_first_open" THEN "pending" ELSE "fulfilled"
    /\ conn' = "connecting"
    /\ opened' = "pending"
    /\ closed' = "pending"
    /\ readable' = "readable"
    /\ writable' = "writable"
    /\ finSent' = FALSE
    /\ why' = "none"
    /\ write' = "none"
    /\ flight' = "none"
    /\ atPeer' = FALSE
    /\ UNCHANGED peerFin

\* The writer writes after the connect: the process of the sink sends the
\* bytes.
StartWrite ==
    /\ conn = "open"
    /\ writable = "writable"
    /\ flight = "none"
    /\ flight' = "sending"
    /\ UNCHANGED <<conn, opened, closed, readable, writable, peerFin, finSent,
                   why, gen, firstClosed, upgraded, write, atPeer>>

\* The send is complete: the bytes are at the peer. The result of the send
\* is a message to the stream, and the message can come after the end of
\* the data of the peer.
Send ==
    /\ flight = "sending"
    /\ conn = "open"
    /\ flight' = "sent"
    /\ atPeer' = TRUE
    /\ UNCHANGED <<conn, opened, closed, readable, writable, peerFin, finSent,
                   why, gen, firstClosed, upgraded, write>>

\* The transport closed during the send: the send fails.
SendFails ==
    /\ flight = "sending"
    /\ conn = "closed"
    /\ flight' = "failure"
    /\ UNCHANGED <<conn, opened, closed, readable, writable, peerFin, finSent,
                   why, gen, firstClosed, upgraded, write, atPeer>>

\* The stream gets the result of the send: the write fulfils.
WriteDone ==
    /\ flight = "sent"
    /\ flight' = "fulfilled"
    /\ UNCHANGED <<conn, opened, closed, readable, writable, peerFin, finSent,
                   why, gen, firstClosed, upgraded, write, atPeer>>

\* The socket is closed: nothing more occurs.
Done == conn = "closed" /\ UNCHANGED vars

Next ==
    \/ WriteEarly \/ Connected \/ Fail \/ PeerFin \/ ReadEnd \/ Cancel \/ CloseWriter
    \/ AbortWriter \/ Close \/ StartTls \/ StartWrite \/ Send \/ SendFails
    \/ WriteDone \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Properties

Promises == {"pending", "fulfilled", "rejected"}

TypeOK ==
    /\ conn \in {"connecting", "open", "closed"}
    /\ opened \in Promises
    /\ closed \in Promises
    /\ readable \in {"readable", "closed"}
    /\ writable \in {"writable", "closed", "errored"}
    /\ peerFin \in BOOLEAN
    /\ finSent \in BOOLEAN
    /\ why \in {"none", "failure", "eof", "close", "cancel", "writer"}
    /\ gen \in {1, 2}
    /\ firstClosed \in Promises
    /\ upgraded \in BOOLEAN
    /\ write \in {"none", "waiting", "sent", "failure", "closed"}
    /\ flight \in {"none", "sending", "sent", "fulfilled", "failure", "closed"}
    /\ atPeer \in BOOLEAN

\* closed fulfils only at close(), or at the end of the data of the peer.
ClosedFulfils == closed = "fulfilled" => why \in {"close", "eof"}

\* closed rejects only when the connection fails.
ClosedRejects == (closed = "rejected") <=> (why = "failure")

\* With allowHalfOpen, the end of the data of the peer does not close the
\* socket.
HalfOpenStays == why = "eof" => ~HalfOpen

\* The transport is closed exactly when closed is settled.
Released == (conn = "closed") <=> (closed /= "pending")

\* When closed settles, opened is settled too.
OpenedSettled == closed /= "pending" => opened /= "pending"

\* When the socket closes, its two streams end.
StreamsEnd == conn = "closed" => (readable = "closed" /\ writable /= "writable")

\* The socket sends the end of its data only after the writer ended.
FinFromWriter == finSent => writable /= "writable"

\* After startTls(), the first socket is upgraded and closed.
FirstSocketClosed == gen = 2 => (upgraded /\ firstClosed = "fulfilled")

\* A write during the connect rejects with the error of a closed socket only
\* at close(). After a failure, its error is the error of the failure.
WriteError == write = "closed" => why = "close"

\* When the socket closes, a write during the connect has its result.
WriteSettled == conn = "closed" => write /= "waiting"

\* A write in flight gets the result of its send: it never rejects with the
\* error of a closed stream, and when its bytes are at the peer, it fulfils.
FlightResult ==
    /\ flight /= "closed"
    /\ atPeer => flight \in {"sent", "fulfilled"}
=============================================================================
