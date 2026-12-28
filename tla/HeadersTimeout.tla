--------------------------- MODULE HeadersTimeout ---------------------------
(* The time limit of the response head of a request of Web.Dispatcher.HTTP *)
(* (the setting `headers_timeout`), with the receive timeout. See           *)
(* Web.Dispatcher.HTTP.Exchange and Web.Dispatcher.RequestProcess.          *)
(*                                                                          *)
(* The process of the request waits for the network in `receive ... after`. *)
(* A `receive` takes a message that is in the mailbox before it examines    *)
(* its time, also with the time 0. Thus the process examines the time      *)
(* limits before each wait: at the end of a time, the request fails, also  *)
(* with messages in the mailbox. In a wait, a message that comes before    *)
(* the end of the time comes first. The receive timeout is the time of one *)
(* wait: each message starts it again. The limit of the head starts one    *)
(* time, when the request is on the network, and it ends when the final    *)
(* head is complete. An interim response (1xx), a part of the head, and a  *)
(* new attempt of the request after a refusal of the server do not start   *)
(* it again. At the end of a time, the request fails, and its stream       *)
(* closes: the connection closes, or the process of the shared connection  *)
(* resets the stream (RST_STREAM).                                          *)
(*                                                                          *)
(* The clock counts units of time. The work of the process on a message    *)
(* takes one unit at most, and the server can send its next message in     *)
(* that time: a server that sends with no gap puts a message in the        *)
(* mailbox before each wait. The server sends the messages of one          *)
(* response: interim responses, parts of the final head, the end of the    *)
(* final head, parts of the body, and the end of the body. Before the      *)
(* final head, it can refuse the stream: the request then goes again on a  *)
(* new stream, Retries times at most. A server that sent an interim        *)
(* response on the stream used the request: the request does not go       *)
(* again, thus the module has no refusal after it. A redirect is a new     *)
(* request with a new limit: this module is one request of the chain.      *)
(*                                                                          *)
(* The same rule applies to the passive reads of the connector of the      *)
(* opening handshake of a WebSocket and of the answer of a proxy to        *)
(* CONNECT: a read with the time that stays is a wait of this module, and  *)
(* a read with the time 0 gives the bytes that the socket has.             *)
(*                                                                          *)
(* The module shows that the request ends at the limit of the head, also   *)
(* when the server sends with no gap, that the limit does not stop a body,  *)
(* that a final head that comes in a wait comes before the end of the       *)
(* limit, and that no stream stays open after a failure.                    *)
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
    clock,       \* the time now
    phase,       \* the request: "idle", "head", "body", "done", or "failed"
    server,      \* the next messages of the server: "head", "answered"
                 \* (after an interim response), "block" (after a part of
                 \* the head), "body", "ended", or "refused"
    mailbox,     \* the messages of the network in the mailbox of the process
    sends,       \* the number of messages that the server sent
    headDue,     \* the end of the limit of the head, or Off
    recvDue,     \* the end of the receive timeout, or Off
    sentAt,      \* the time when the request went on the network
    finalInWait, \* the final head came while the process waited for it
                 \* with no message in its mailbox
    headSeen,    \* the process took the final head
    cause,       \* the reason of a failure: "none", "headers_timeout", or
                 \* "timeout"
    stream,      \* "none", "open", "closing" (a close or a reset on its
                 \* way), or "closed"
    retries,     \* the new attempts of the request
    proc         \* the process: "wait" (in `receive`), "busy" (it works on
                 \* the message that it took), or "ready" (the work is
                 \* done: it examines the time limits next)

vars == <<clock, phase, server, mailbox, sends, headDue, recvDue, sentAt,
          finalInWait, headSeen, cause, stream, retries, proc>>

Init ==
    /\ clock = 0
    /\ phase = "idle"
    /\ server = "head"
    /\ mailbox = <<>>
    /\ sends = 0
    /\ headDue = Off
    /\ recvDue = Off
    /\ sentAt = 0
    /\ finalInWait = FALSE
    /\ headSeen = FALSE
    /\ cause = "none"
    /\ stream = "none"
    /\ retries = 0
    /\ proc = "ready"

\* The request goes on the network: the two times start.
Send ==
    /\ phase = "idle"
    /\ phase' = "head"
    /\ sentAt' = clock
    /\ headDue' = IF Bug = "no_limit" THEN Off ELSE clock + HeadLimit
    /\ recvDue' = clock + RecvLimit
    /\ stream' = "open"
    /\ proc' = "ready"
    /\ UNCHANGED <<clock, server, mailbox, sends, finalInWait, headSeen, cause, retries>>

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

\* The server sends a message on the open stream, also while the process
\* works: there is no gap. It refuses the stream only before an interim
\* response, and only while the request can go again.
ServerSend(m) ==
    /\ stream = "open"
    /\ sends < MaxSends
    /\ Len(mailbox) < 2
    /\ m \in Allowed(server)
    /\ m = "refuse" => retries < Retries
    /\ mailbox' = Append(mailbox, m)
    /\ sends' = sends + 1
    /\ server' = After(server, m)
    /\ finalInWait' = (finalInWait \/
                        (m = "final" /\ phase = "head" /\ proc = "wait" /\ mailbox = <<>>))
    /\ UNCHANGED <<clock, phase, headDue, recvDue, sentAt, headSeen, cause, stream,
                   retries, proc>>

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

\* The process takes the first message of its mailbox in a wait, and works
\* on it. A message after the end of the request has no effect.
Handle ==
    /\ mailbox # <<>>
    /\ mailbox' = Tail(mailbox)
    /\ IF phase \in {"head", "body"}
       THEN /\ proc = "wait"
            /\ proc' = "busy"
            /\ Take(Head(mailbox))
       ELSE UNCHANGED <<phase, server, headDue, recvDue, headSeen, stream, retries, proc>>
    /\ UNCHANGED <<clock, sends, sentAt, finalInWait, cause>>

\* The work on a message takes time: one unit at most.
Work ==
    /\ phase \in {"head", "body"}
    /\ proc = "busy"
    /\ clock < MaxClock
    /\ clock' = clock + 1
    /\ proc' = "ready"
    /\ UNCHANGED <<phase, server, mailbox, sends, headDue, recvDue, sentAt, finalInWait,
                   headSeen, cause, stream, retries>>

\* After its work, the process examines the time limits, and waits before
\* the end of a time. With the bug, it waits also after the end of a
\* time: then it takes a message that is in its mailbox, and it finds the
\* end of the time only with no message.
Wait ==
    /\ phase \in {"head", "body"}
    /\ proc \in {"busy", "ready"}
    /\ clock < Min(headDue, recvDue) \/ Bug = "check_only_when_idle"
    /\ proc' = "wait"
    /\ UNCHANGED <<clock, phase, server, mailbox, sends, headDue, recvDue, sentAt,
                   finalInWait, headSeen, cause, stream, retries>>

\* The end of a time: the request fails, and its stream starts to close. At
\* the same time, the reason is the limit of the head. Before a wait, the
\* process finds the end also with messages in its mailbox. In a wait, the
\* end comes only with no message in the mailbox: a message comes first.
\* With the bug "timer_first", the end of a wait comes before a message
\* that waits in the mailbox.
Expire ==
    /\ phase \in {"head", "body"}
    /\ clock >= Min(headDue, recvDue)
    /\ \/ proc \in {"busy", "ready"} /\ Bug # "check_only_when_idle"
       \/ proc = "wait" /\ (mailbox = <<>> \/ Bug = "timer_first")
    /\ phase' = "failed"
    /\ cause' = IF clock >= headDue THEN "headers_timeout" ELSE "timeout"
    /\ headDue' = Off
    /\ recvDue' = Off
    /\ stream' = IF Bug = "no_close" THEN stream ELSE "closing"
    /\ UNCHANGED <<clock, server, mailbox, sends, sentAt, finalInWait, headSeen, retries,
                   proc>>

\* The connection closes, or the process of the shared connection resets
\* the stream.
Close ==
    /\ stream = "closing"
    /\ stream' = "closed"
    /\ UNCHANGED <<clock, phase, server, mailbox, sends, headDue, recvDue, sentAt,
                   finalInWait, headSeen, cause, retries, proc>>

\* The time goes on while the process waits. It does not go past the end
\* of a time of a wait: at that time, the process takes a message or
\* fails. While the process works, the time goes on only in Work.
Tick ==
    /\ clock < MaxClock
    /\ phase \in {"head", "body"} => proc = "wait" /\ clock < Min(headDue, recvDue)
    /\ clock' = clock + 1
    /\ UNCHANGED <<phase, server, mailbox, sends, headDue, recvDue, sentAt, finalInWait,
                   headSeen, cause, stream, retries, proc>>

Next ==
    \/ Send
    \/ Tick
    \/ \E m \in Kinds : ServerSend(m)
    \/ Handle
    \/ Work
    \/ Wait
    \/ Expire
    \/ Close
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Handle)
    /\ WF_vars(Wait)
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
    /\ finalInWait \in BOOLEAN
    /\ headSeen \in BOOLEAN
    /\ cause \in {"none", "headers_timeout", "timeout"}
    /\ stream \in {"none", "open", "closing", "closed"}
    /\ retries \in 0..Retries
    /\ proc \in {"wait", "busy", "ready"}

\* The request ends at the limit of the head. It waits for its final head
\* for HeadLimit at most from the time when it went on the network, and
\* one unit more for the work on the message that it took last. Interim
\* responses, parts of the head, new attempts, and a server that sends with
\* no gap do not make the wait longer.
HeadInTime == phase = "head" => clock <= sentAt + HeadLimit + 1

\* The limit of the head does not stop a body: after the final head, only
\* the receive timeout applies.
BodyNotStopped == cause = "headers_timeout" => ~headSeen

\* A final head that comes while the process waits is not lost: in a wait,
\* a message comes before the end of the time. A final head that comes
\* while the process works can come too late: at the end of the limit, the
\* process fails before its next wait.
HeadInMailboxWins == cause = "headers_timeout" => ~finalInWait

\* After a failure, the stream closes: no connection and no stream stays.
Released == phase = "failed" ~> stream = "closed"
=============================================================================
