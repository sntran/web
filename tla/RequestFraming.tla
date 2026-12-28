---------------------------- MODULE RequestFraming ----------------------------
(* The framing of a request body from a stream on a connection of the     *)
(* pool of HTTP/1.1: see Web.Dispatcher.HTTP.Exchange and                  *)
(* Web.Dispatcher.HTTP.Fields.                                             *)
(*                                                                          *)
(* The requests of an origin use one connection, one request at a time. A  *)
(* request has the chunked framing, or the Content-Length of the caller:   *)
(* then the body goes with no chunked coding, and the server reads the     *)
(* declared number of bytes as the body. The stream of the body gives its  *)
(* pieces, and then its end. The process of the request counts the bytes:  *)
(* a piece that is larger than the bytes that remain does not go, and the  *)
(* request fails. An end that comes before the declared bytes also makes   *)
(* the request fail. A request that fails closes its connection. The       *)
(* server answers when it has the full body: the answer can come before    *)
(* the end of the stream, and then the connection closes also. A request   *)
(* with the field Connection: close closes its connection at the end of    *)
(* its response. Else, the connection goes back to the pool, and the next  *)
(* request uses it.                                                         *)
(*                                                                          *)
(* The module shows that the client never sends more bytes than the        *)
(* declared length, that a connection in the pool is at the end of a       *)
(* request (the server does not read a part of a body as a request, or a   *)
(* request as a part of a body), that a connection with Connection: close   *)
(* does not go back to the pool, that a request that fails closes its      *)
(* connection, and that each request ends.                                  *)
(*                                                                          *)
(* On HTTP/2, the same count gives a RST_STREAM frame to the stream of the  *)
(* request (RFC 9113, section 8.1.1). This module is for HTTP/1.1.          *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    MaxLength,   \* the largest declared length
    Piece,       \* the largest piece of a stream
    Requests,    \* the number of requests
    Bug          \* "none", or the name of a rule to remove

VARIABLES
    phase,      \* "idle", "sending", "sent" (the end of the body went),
                \* "done", or "failed"
    framed,     \* "length" (a Content-Length of the caller) or "chunked"
    declared,   \* the Content-Length of the caller, for "length"
    left,       \* the bytes that the stream still gives
    unsent,     \* the bytes that the declared length still permits
    sent,       \* the bytes of the body that went on the connection
    close,      \* the caller gave Connection: close
    conn,       \* "none", "busy", "pooled", or "closed"
    clean,      \* the bytes of the connection end at the end of a request
    count       \* the requests that started

vars == <<phase, framed, declared, left, unsent, sent, close, conn, clean, count>>

Min(a, b) == IF a < b THEN a ELSE b

Init ==
    /\ phase = "idle"
    /\ framed = "chunked"
    /\ declared = 0
    /\ left = 0
    /\ unsent = 0
    /\ sent = 0
    /\ close = FALSE
    /\ conn = "none"
    /\ clean = TRUE
    /\ count = 0

\* A request starts: the framing, the declared length, the bytes of its
\* stream, and the field Connection: close. It uses the connection of the
\* pool, else a new connection.
Start(f, d, t, c) ==
    /\ phase \in {"idle", "done", "failed"}
    /\ count < Requests
    /\ f \in {"length", "chunked"}
    /\ d \in (IF f = "length" THEN 0..MaxLength ELSE {0})
    /\ t \in 0..(MaxLength + 1)
    /\ c \in BOOLEAN
    /\ phase' = "sending"
    /\ framed' = f
    /\ declared' = d
    /\ left' = t
    /\ unsent' = d
    /\ sent' = 0
    /\ close' = c
    /\ conn' = "busy"
    /\ clean' = IF conn = "pooled" THEN clean ELSE TRUE
    /\ count' = count + 1

\* The request fails. Its connection closes.
Fail ==
    /\ phase' = "failed"
    /\ conn' = IF Bug = "fail_reused" THEN "pooled" ELSE "closed"
    /\ clean' = (sent = declared)
    /\ UNCHANGED <<framed, declared, left, unsent, sent, close, count>>

\* The stream gives a piece of k bytes.
Give(k) ==
    /\ phase = "sending"
    /\ k \in 1..Min(Piece, left)
    /\ IF framed = "chunked" \/ k <= unsent \/ Bug = "no_count"
       THEN /\ sent' = sent + k
            /\ left' = left - k
            /\ unsent' = IF framed = "length" /\ k <= unsent THEN unsent - k ELSE unsent
            /\ UNCHANGED <<phase, framed, declared, close, conn, clean, count>>
       ELSE Fail

\* The stream gives its end.
End ==
    /\ phase = "sending"
    /\ left = 0
    /\ IF framed = "chunked" \/ unsent = 0 \/ Bug \in {"no_count", "end_unchecked"}
       THEN /\ phase' = "sent"
            /\ UNCHANGED <<framed, declared, left, unsent, sent, close, conn, clean, count>>
       ELSE Fail

\* The server has the full body: the declared bytes, or the last chunk.
ServerHasBody ==
    IF framed = "length" THEN sent >= declared ELSE phase = "sent"

\* The server answers, and the response ends. The connection goes back to
\* the pool only after the end of the stream, and with no Connection: close.
Respond ==
    /\ phase \in {"sending", "sent"}
    /\ ServerHasBody
    /\ phase' = "done"
    /\ conn' = IF phase = "sent" /\ (~close \/ Bug = "close_reused")
               THEN "pooled"
               ELSE "closed"
    /\ clean' = (framed = "chunked" \/ sent = declared)
    /\ UNCHANGED <<framed, declared, left, unsent, sent, close, count>>

Next ==
    \/ \E f \in {"length", "chunked"}, d \in 0..MaxLength, t \in 0..(MaxLength + 1),
          c \in BOOLEAN : Start(f, d, t, c)
    \/ \E k \in 1..Piece : Give(k)
    \/ End
    \/ Respond
    \/ UNCHANGED vars

\* The stream gives its pieces and its end, and the server answers.
Fairness ==
    /\ WF_vars(\E k \in 1..Piece : Give(k))
    /\ WF_vars(End)
    /\ WF_vars(Respond)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ phase \in {"idle", "sending", "sent", "done", "failed"}
    /\ framed \in {"length", "chunked"}
    /\ declared \in 0..MaxLength
    /\ left \in 0..(MaxLength + 1)
    /\ unsent \in 0..MaxLength
    /\ sent \in 0..(MaxLength + 1)
    /\ close \in BOOLEAN
    /\ conn \in {"none", "busy", "pooled", "closed"}
    /\ clean \in BOOLEAN
    /\ count \in 0..Requests

\* The client never sends more bytes than the declared length.
NoExtraBytes == framed = "length" => sent <= declared

\* A connection in the pool is at the end of a request.
PoolInSync == conn = "pooled" => clean

\* A connection with Connection: close does not go back to the pool.
CloseNotReused == conn = "pooled" => ~close

\* A request that fails closes its connection.
FailClosed == phase = "failed" => conn = "closed"

\* Each request that starts ends: it gets its response, or it fails.
EachRequestEnds == (phase \in {"sending", "sent"}) ~> (phase \in {"done", "failed"})
=============================================================================
