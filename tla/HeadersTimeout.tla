--------------------------- MODULE HeadersTimeout ---------------------------
(* The time limit of the response head of a request of Web.Dispatcher.HTTP *)
(* (the setting `headers_timeout`), with the receive timeout. See           *)
(* Web.Dispatcher.HTTP.Exchange.                                            *)
(*                                                                          *)
(* The process of the request waits for the network in `receive ... after`: *)
(* it takes a message of its mailbox before the end of a time. The receive  *)
(* timeout is the time of one wait: each message starts it again. The      *)
(* limit of the head starts one time, when the request is on the network,  *)
(* and it ends when the final head is complete. An interim response (1xx), *)
(* a part of the head, and a new attempt of the request after a refusal of *)
(* the server do not start it again. At the end of a time, the request     *)
(* fails, and its stream closes: the connection closes, or the process of  *)
(* the shared connection resets the stream (RST_STREAM).                   *)
(*                                                                          *)
(* The clock counts units of time. The server sends the messages of one    *)
(* response: interim responses, parts of the final head, the end of the    *)
(* final head, parts of the body, and the end of the body. Before the      *)
(* final head, it can refuse the stream: the request then goes again on a  *)
(* new stream, Retries times at most. A server that sent an interim        *)
(* response on the stream used the request: the request does not go       *)
(* again, thus the module has no refusal after it. A redirect is a new     *)
(* request with a new limit: this module is one request of the chain.      *)
(*                                                                          *)
(* The module shows that the request waits for its final head for          *)
(* HeadLimit at most, that the limit does not stop a body, that a final    *)
(* head in the mailbox comes before the end of the limit, and that no      *)
(* stream stays open after a failure.                                      *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    HeadLimit,  \* the limit of the head, in units of the clock
    RecvLimit,  \* the receive timeout, in units of the clock
    MaxClock,   \* the last time of the model
    MaxSends,   \* the number of messages that the server sends at most
    Retries,    \* the number of new attempts after a refusal
    Bug         \* "none", or the name of a rule to remove

\* No time limit: a time after each time of the model.
Off == 1000

Min(a, b) == IF a <= b THEN a ELSE b

Kinds == {"interim", "piece", "final", "data", "end", "refuse"}

VARIABLES
    clock,     \* the time now
    phase,     \* the request: "idle", "head", "body", "done", or "failed"
    server,    \* the next messages of the server: "head", "answered" (after
               \* an interim response), "block" (after a part of the head),
               \* "body", "ended", or "refused"
    mailbox,   \* the messages of the network in the mailbox of the process
    sends,     \* the number of messages that the server sent
    headDue,   \* the end of the limit of the head, or Off
    recvDue,   \* the end of the receive timeout, or Off
    sentAt,    \* the time when the request went on the network
    finalAt,   \* the time when the server sent the final head, or Off
    headSeen,  \* the process took the final head
    cause,     \* the reason of a failure: "none", "headers_timeout", or
               \* "timeout"
    stream,    \* "none", "open", "closing" (a close or a reset on its
               \* way), or "closed"
    retries    \* the new attempts of the request

vars == <<clock, phase, server, mailbox, sends, headDue, recvDue, sentAt,
          finalAt, headSeen, cause, stream, retries>>

Init ==
    /\ clock = 0
    /\ phase = "idle"
    /\ server = "head"
    /\ mailbox = <<>>
    /\ sends = 0
    /\ headDue = Off
    /\ recvDue = Off
    /\ sentAt = 0
    /\ finalAt = Off
    /\ headSeen = FALSE
    /\ cause = "none"
    /\ stream = "none"
    /\ retries = 0

\* The request goes on the network: the two times start.
Send ==
    /\ phase = "idle"
    /\ phase' = "head"
    /\ sentAt' = clock
    /\ headDue' = IF Bug = "no_limit" THEN Off ELSE clock + HeadLimit
    /\ recvDue' = clock + RecvLimit
    /\ stream' = "open"
    /\ UNCHANGED <<clock, server, mailbox, sends, finalAt, headSeen, cause, retries>>

\* The messages that the server can send next.
Allowed(s) ==
    CASE s = "head" -> {"interim", "piece", "final", "refuse"}
      [] s = "answered" -> {"interim", "piece", "final"}
      [] s = "block" -> {"piece", "final"}
      [] s = "body" -> {"data", "end"}
      [] OTHER -> {}

\* The state of the server after a message.
After(s, m) ==
    CASE m = "interim" -> "answered"
      [] m = "piece" -> "block"
      [] m = "final" -> "body"
      [] m = "end" -> "ended"
      [] m = "refuse" -> "refused"
      [] OTHER -> s

\* The server sends a message on the open stream. It refuses the stream
\* only before an interim response, and only while the request can go
\* again.
ServerSend(m) ==
    /\ stream = "open"
    /\ sends < MaxSends
    /\ Len(mailbox) < 2
    /\ m \in Allowed(server)
    /\ m = "refuse" => retries < Retries
    /\ mailbox' = Append(mailbox, m)
    /\ sends' = sends + 1
    /\ server' = After(server, m)
    /\ finalAt' = IF m = "final" THEN clock ELSE finalAt
    /\ UNCHANGED <<clock, phase, headDue, recvDue, sentAt, headSeen, cause, stream,
                   retries>>

\* The process takes a message of the network. The receive timeout starts
\* again. The limit of the head ends at the final head.
Take(m) ==
    CASE m = "interim" ->
            /\ recvDue' = clock + RecvLimit
            /\ headDue' = IF Bug = "interim_restarts" THEN clock + HeadLimit ELSE headDue
            /\ UNCHANGED <<phase, server, headSeen, stream, retries>>
      [] m = "piece" ->
            /\ recvDue' = clock + RecvLimit
            /\ headDue' = IF Bug = "piece_restarts" THEN clock + HeadLimit ELSE headDue
            /\ UNCHANGED <<phase, server, headSeen, stream, retries>>
      [] m = "final" ->
            /\ phase' = "body"
            /\ headSeen' = TRUE
            /\ recvDue' = clock + RecvLimit
            /\ headDue' = IF Bug = "limit_after_head" THEN headDue ELSE Off
            /\ UNCHANGED <<server, stream, retries>>
      [] m = "data" ->
            /\ recvDue' = clock + RecvLimit
            /\ UNCHANGED <<phase, server, headDue, headSeen, stream, retries>>
      [] m = "end" ->
            /\ phase' = "done"
            /\ recvDue' = Off
            /\ headDue' = Off
            /\ stream' = "closed"
            /\ UNCHANGED <<server, headSeen, retries>>
      [] m = "refuse" ->
            \* A new attempt on a new stream.
            /\ retries' = retries + 1
            /\ server' = "head"
            /\ recvDue' = clock + RecvLimit
            /\ headDue' = IF Bug = "retry_restarts" THEN clock + HeadLimit ELSE headDue
            /\ UNCHANGED <<phase, headSeen, stream>>

\* The process takes the first message of its mailbox. A message after the
\* end of the request has no effect.
Handle ==
    /\ mailbox # <<>>
    /\ mailbox' = Tail(mailbox)
    /\ IF phase \in {"head", "body"}
       THEN Take(Head(mailbox))
       ELSE UNCHANGED <<phase, server, headDue, recvDue, headSeen, stream, retries>>
    /\ UNCHANGED <<clock, sends, sentAt, finalAt, cause>>

\* The end of a time, with no message in the mailbox: the request fails,
\* and its stream starts to close. At the same time, the reason is the
\* limit of the head. With the bug, the end of the time comes before a
\* message that waits in the mailbox.
Expire ==
    /\ phase \in {"head", "body"}
    /\ mailbox = <<>> \/ Bug = "timer_first"
    /\ clock >= Min(headDue, recvDue)
    /\ phase' = "failed"
    /\ cause' = IF clock >= headDue THEN "headers_timeout" ELSE "timeout"
    /\ headDue' = Off
    /\ recvDue' = Off
    /\ stream' = IF Bug = "no_close" THEN stream ELSE "closing"
    /\ UNCHANGED <<clock, server, mailbox, sends, sentAt, finalAt, headSeen, retries>>

\* The connection closes, or the process of the shared connection resets
\* the stream.
Close ==
    /\ stream = "closing"
    /\ stream' = "closed"
    /\ UNCHANGED <<clock, phase, server, mailbox, sends, headDue, recvDue, sentAt,
                   finalAt, headSeen, cause, retries>>

\* The time goes on. It does not go past the end of a time of a process
\* that waits: at that time, the process takes a message or fails.
Tick ==
    /\ clock < MaxClock
    /\ phase \in {"head", "body"} => clock < Min(headDue, recvDue)
    /\ clock' = clock + 1
    /\ UNCHANGED <<phase, server, mailbox, sends, headDue, recvDue, sentAt, finalAt,
                   headSeen, cause, stream, retries>>

Next ==
    \/ Send
    \/ Tick
    \/ \E m \in Kinds : ServerSend(m)
    \/ Handle
    \/ Expire
    \/ Close
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Handle)
    /\ WF_vars(Expire)
    /\ WF_vars(Close)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ clock \in 0..MaxClock
    /\ phase \in {"idle", "head", "body", "done", "failed"}
    /\ server \in {"head", "answered", "block", "body", "ended", "refused"}
    /\ Len(mailbox) <= 2
    /\ \A i \in 1..Len(mailbox) : mailbox[i] \in Kinds
    /\ sends \in 0..MaxSends
    /\ headDue \in (0..(MaxClock + HeadLimit)) \cup {Off}
    /\ recvDue \in (0..(MaxClock + RecvLimit)) \cup {Off}
    /\ sentAt \in 0..MaxClock
    /\ finalAt \in (0..MaxClock) \cup {Off}
    /\ headSeen \in BOOLEAN
    /\ cause \in {"none", "headers_timeout", "timeout"}
    /\ stream \in {"none", "open", "closing", "closed"}
    /\ retries \in 0..Retries

\* The request waits for its final head for HeadLimit at most from the time
\* when it went on the network: interim responses, parts of the head, and
\* new attempts do not make the wait longer.
HeadInTime == phase = "head" => clock <= sentAt + HeadLimit

\* The limit of the head does not stop a body: after the final head, only
\* the receive timeout applies.
BodyNotStopped == cause = "headers_timeout" => ~headSeen

\* A final head that the server sent before the end of the limit is not
\* lost: the process takes its mailbox before the end of a time.
HeadInMailboxWins ==
    cause = "headers_timeout" => (finalAt = Off \/ finalAt >= sentAt + HeadLimit)

\* After a failure, the stream closes: no connection and no stream stays.
Released == phase = "failed" ~> stream = "closed"
=============================================================================
