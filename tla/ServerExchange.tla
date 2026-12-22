--------------------------- MODULE ServerExchange ---------------------------
(* One exchange of the Plug of the library: `Web.call/2` with a handler    *)
(* that has the callback `fetch/2`. See `Web.Internal.PlugExchange`.        *)
(*                                                                          *)
(* Three processes do the exchange:                                         *)
(*                                                                          *)
(*   * C, the process of the conn. Only C calls `Plug.Conn`: it reads the   *)
(*     body of the request for the other processes, and sends the response. *)
(*     The server can stop C at each time.                                  *)
(*   * H, the handler process. It calls `fetch/2`, and sends the head of    *)
(*     the response to C. For a stream body, it reads the chunks, and sends *)
(*     each chunk to C. It waits for the acknowledgement of C before the    *)
(*     next chunk.                                                          *)
(*   * W, the watcher. It has the controller of the signal of the request.  *)
(*     When C stops before the end of the exchange, W aborts the signal.    *)
(*                                                                          *)
(* The handler and the pump of the response can read the body of the        *)
(* request at each time, also while C sends the response: a response body   *)
(* can come from the body of the request. Plug gives no event when the      *)
(* client goes away: C sees it at its next read or write.                   *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    ReqChunks,  \* the number of chunks of the body of the request
    ResChunks,  \* the number of chunks of a stream body of the response
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    c,          \* C: "waiting" (for the head), "streaming", "gone" (the
                \* client went away before the head: C waits for the end of
                \* the code of the handler), "done", "failed", or "stopped"
                \* (the server stopped it during the exchange)
    alive,      \* FALSE after the process of C stopped
    h,          \* H: "handler" (the code of the handler runs), "pump" (it
                \* sends the stream body), "wait" (for the end), or "stopped"
    w,          \* W: "watch", or "stopped"
    wEnd,       \* TRUE after C told W the end of the exchange
    signal,     \* the signal of the request: "open", or "aborted"
    client,     \* the client: "here", or "gone"
    heads,      \* the number of heads that C sent
    clientEnd,  \* what the client got: "none", "partial" (a part of the
                \* body), "complete", "cut" (a body with no end), or "error"
                \* (the response of the server to a failure of the handler)
    reqLeft,    \* the chunks of the body of the request that C did not read
    readAsk,    \* TRUE while a read of the body of the request waits for C
    resKind,    \* the body of the response: "none", "bytes", or "stream"
    resFails,   \* TRUE when the stream body of the response errors at its end
    resLeft,    \* the chunks of the stream body that H did not send
    inflight,   \* TRUE while a chunk of H waits for C
    cancel,     \* TRUE after C told H to stop the stream body
    msg,        \* the last message of H to C that C did not take: "none",
                \* "head", "failure" (the handler failed), "end", or "error"
                \* (the stream body errored)
    endSent     \* TRUE after H sent the end of the stream body

vars == <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
          readAsk, resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

Ends == {"done", "failed", "stopped"}

\* The signal after a failure that C sees. With the bug, C does not abort it.
Aborted == IF Bug = "no_abort_on_failure" THEN signal ELSE "aborted"

Init ==
    /\ c = "waiting"
    /\ alive = TRUE
    /\ h = "handler"
    /\ w = "watch"
    /\ wEnd = FALSE
    /\ signal = "open"
    /\ client = "here"
    /\ heads = 0
    /\ clientEnd = "none"
    /\ reqLeft = ReqChunks
    /\ readAsk = FALSE
    /\ resKind = "none"
    /\ resFails = FALSE
    /\ resLeft = ResChunks
    /\ inflight = FALSE
    /\ cancel = FALSE
    /\ msg = "none"
    /\ endSent = FALSE

-----------------------------------------------------------------------------
\* The client and the server

\* The client goes away: C sees it at its next read or write.
ClientLeaves ==
    /\ client = "here"
    /\ c \in {"waiting", "streaming"}
    /\ client' = "gone"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, heads, clientEnd, reqLeft, readAsk,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

\* The server stops the process of C, during the exchange or after it.
StopC ==
    /\ alive
    /\ alive' = FALSE
    /\ c' = IF c \in {"waiting", "streaming", "gone"} THEN "stopped" ELSE c
    /\ UNCHANGED <<h, w, wEnd, signal, client, heads, clientEnd, reqLeft, readAsk,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

-----------------------------------------------------------------------------
\* The body of the request

\* The handler, or the source of the stream body, reads the body of the
\* request: the process of the stream sends the read to C.
AskRead ==
    /\ h \in {"handler", "pump"}
    /\ ~readAsk
    /\ reqLeft > 0
    /\ readAsk' = TRUE
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

\* C reads a chunk for the read, also while it sends the response. With the
\* bug, C reads only before the head.
ServeRead ==
    /\ readAsk
    /\ alive
    /\ IF Bug = "no_reads_while_streaming" THEN c = "waiting"
       ELSE c \in {"waiting", "streaming"}
    /\ client = "here"
    /\ readAsk' = FALSE
    /\ reqLeft' = reqLeft - 1
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

\* The read of C fails: the client is gone. C answers the read with an
\* error, and aborts the signal. During the response, C tells H to stop the
\* stream body, and ends the exchange. Before the head, the code of the
\* handler runs in H, and it can read again: C waits for the end of that
\* code, and answers each read with an error. With the bug
\* "end_on_read_failure", C also ends the exchange before the head.
ReadFails ==
    /\ readAsk
    /\ alive
    /\ c \in {"waiting", "streaming"}
    /\ client = "gone"
    /\ readAsk' = FALSE
    /\ signal' = Aborted
    /\ IF c = "streaming" \/ Bug = "end_on_read_failure"
       THEN /\ c' = "failed"
            /\ cancel' = TRUE
            /\ wEnd' = TRUE
       ELSE /\ c' = "gone"
            /\ UNCHANGED <<cancel, wEnd>>
    /\ UNCHANGED <<alive, h, w, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, msg, endSent>>

\* After the failure of a read, C answers each read with an error.
ReadGone ==
    /\ readAsk
    /\ alive
    /\ c = "gone"
    /\ readAsk' = FALSE
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

\* A read that C does not take, after the end of the exchange: it ends with
\* an error when H or C stopped. With the bug "read_waits", it waits with
\* no end.
ReadEnds ==
    /\ readAsk
    /\ (h = "stopped" \/ ~alive)
    /\ Bug /= "read_waits"
    /\ readAsk' = FALSE
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

-----------------------------------------------------------------------------
\* H

\* `fetch/2` gives a response. Its body has all its bytes, or is a stream
\* that can error at its end.
Respond ==
    /\ h = "handler"
    /\ ~readAsk
    /\ \E kind \in {"bytes", "stream"}, fails \in BOOLEAN :
          /\ resKind' = kind
          /\ resFails' = (kind = "stream" /\ fails)
          /\ h' = IF kind = "stream" THEN "pump" ELSE "wait"
    /\ msg' = "head"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   readAsk, resLeft, inflight, cancel, endSent>>

\* `fetch/2` raises, or its promise rejects.
Raise ==
    /\ h = "handler"
    /\ ~readAsk
    /\ h' = "wait"
    /\ msg' = "failure"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   readAsk, resKind, resFails, resLeft, inflight, cancel, endSent>>

\* H stops before its end, for example when a process kills it. Its
\* messages stay in the mailbox of C, before the message of its stop.
StopH ==
    /\ h \in {"handler", "pump"}
    /\ h' = "stopped"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   readAsk, resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

\* The pump sends the next chunk of the stream body.
PumpChunk ==
    /\ h = "pump"
    /\ ~readAsk
    /\ ~inflight
    /\ ~cancel
    /\ alive
    /\ msg = "none"
    /\ resLeft > 0
    /\ inflight' = TRUE
    /\ resLeft' = resLeft - 1
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   readAsk, resKind, resFails, cancel, msg, endSent>>

\* The stream body ends, or errors.
PumpEnd ==
    /\ h = "pump"
    /\ ~readAsk
    /\ ~inflight
    /\ ~cancel
    /\ alive
    /\ msg = "none"
    /\ resLeft = 0
    /\ msg' = IF resFails THEN "error" ELSE "end"
    /\ endSent' = ~resFails
    /\ h' = "wait"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   readAsk, resKind, resFails, resLeft, inflight, cancel>>

\* C told H to stop the stream body, or C stopped: the pump cancels the
\* stream body, and stops. A read of the source of the stream body does not
\* block the pump.
PumpStops ==
    /\ h = "pump"
    /\ (cancel \/ ~alive)
    /\ h' = "wait"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   readAsk, resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

\* H stops at the end of the exchange, or when C stopped.
EndH ==
    /\ h = "wait"
    /\ (c \in Ends \/ ~alive)
    /\ h' = "stopped"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   readAsk, resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

-----------------------------------------------------------------------------
\* C

\* The handler failed: C aborts the signal, ends the exchange, and raises
\* the error. Before a failure of a read, the server sends a head of status
\* 500 with no body (the send fails when the client is gone).
Fail ==
    /\ c' = "failed"
    /\ signal' = Aborted
    /\ cancel' = TRUE
    /\ wEnd' = TRUE
    /\ IF c = "waiting" /\ client = "here"
       THEN /\ heads' = heads + 1
            /\ clientEnd' = "error"
       ELSE UNCHANGED <<heads, clientEnd>>

\* C takes the head of the response. A body of bytes goes with the head, and
\* ends the exchange. After the failure of a read, C sends nothing.
TakeHead ==
    /\ alive
    /\ c \in {"waiting", "gone"}
    /\ msg = "head"
    /\ msg' = "none"
    /\ IF c = "waiting" /\ client = "here"
       THEN /\ heads' = heads + 1
            /\ IF resKind = "bytes"
               THEN /\ c' = "done"
                    /\ clientEnd' = "complete"
                    /\ wEnd' = TRUE
               ELSE /\ c' = "streaming"
                    /\ UNCHANGED <<clientEnd, wEnd>>
            /\ UNCHANGED <<signal, cancel>>
       ELSE /\ c' = "failed"
            /\ signal' = Aborted
            /\ cancel' = TRUE
            /\ wEnd' = TRUE
            /\ UNCHANGED <<heads, clientEnd>>
    /\ UNCHANGED <<alive, h, w, client, reqLeft, readAsk, resKind, resFails, resLeft,
                   inflight, endSent>>

\* The handler failed before the head.
TakeFailure ==
    /\ alive
    /\ c \in {"waiting", "gone"}
    /\ msg = "failure"
    /\ msg' = "none"
    /\ Fail
    /\ UNCHANGED <<alive, h, w, client, reqLeft, readAsk, resKind, resFails, resLeft,
                   inflight, endSent>>

\* H stopped before the head.
DownBeforeHead ==
    /\ alive
    /\ c \in {"waiting", "gone"}
    /\ h = "stopped"
    /\ msg = "none"
    /\ Fail
    /\ UNCHANGED <<alive, h, w, client, reqLeft, readAsk, resKind, resFails, resLeft,
                   inflight, msg, endSent>>

\* C sends a chunk, and acknowledges it. When the client is gone, the send
\* fails.
TakeChunk ==
    /\ alive
    /\ c = "streaming"
    /\ inflight
    /\ inflight' = FALSE
    /\ IF client = "here"
       THEN /\ clientEnd' = "partial"
            /\ UNCHANGED <<c, signal, cancel, wEnd>>
       ELSE /\ c' = "failed"
            /\ signal' = Aborted
            /\ cancel' = TRUE
            /\ wEnd' = TRUE
            /\ UNCHANGED clientEnd
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, readAsk, resKind, resFails,
                   resLeft, msg, endSent>>

\* The stream body ended: C sends the end of the body.
TakeEnd ==
    /\ alive
    /\ c = "streaming"
    /\ msg = "end"
    /\ msg' = "none"
    /\ wEnd' = TRUE
    /\ IF client = "here"
       THEN /\ c' = "done"
            /\ clientEnd' = "complete"
            /\ UNCHANGED <<signal, cancel>>
       ELSE /\ c' = "failed"
            /\ signal' = Aborted
            /\ cancel' = TRUE
            /\ UNCHANGED clientEnd
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, readAsk, resKind, resFails,
                   resLeft, inflight, endSent>>

\* The response has no end: the client gets a body that is cut (HTTP/1.1:
\* no last chunk, and the connection closes; HTTP/2: a reset of the
\* stream). With the bug "end_on_failure", C ends the body as a complete
\* body.
CutBody ==
    IF Bug = "end_on_failure"
    THEN /\ c' = "done"
         /\ clientEnd' = IF client = "here" THEN "complete" ELSE clientEnd
         /\ UNCHANGED signal
    ELSE /\ c' = "failed"
         /\ clientEnd' = IF client = "here" THEN "cut" ELSE clientEnd
         /\ signal' = Aborted

\* The stream body errored.
TakeError ==
    /\ alive
    /\ c = "streaming"
    /\ msg = "error"
    /\ msg' = "none"
    /\ wEnd' = TRUE
    /\ CutBody
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, readAsk, resKind, resFails,
                   resLeft, inflight, cancel, endSent>>

\* H stopped during the stream body.
DownWhileStreaming ==
    /\ alive
    /\ c = "streaming"
    /\ h = "stopped"
    /\ msg = "none"
    /\ ~inflight
    /\ wEnd' = TRUE
    /\ CutBody
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, readAsk, resKind, resFails,
                   resLeft, inflight, cancel, msg, endSent>>

-----------------------------------------------------------------------------
\* W

\* C stopped before the end of the exchange: W aborts the signal. With the
\* bug, W also aborts it after the end.
WatchAbort ==
    /\ w = "watch"
    /\ ~alive
    /\ signal = "open"
    /\ (~wEnd \/ Bug = "abort_after_end")
    /\ signal' = "aborted"
    /\ UNCHANGED <<c, alive, h, w, wEnd, client, heads, clientEnd, reqLeft, readAsk,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

\* W stops after H, when C ended the exchange, or after its abort.
EndW ==
    /\ w = "watch"
    /\ h = "stopped"
    /\ (wEnd \/ (~alive /\ signal = "aborted"))
    /\ w' = "stopped"
    /\ UNCHANGED <<c, alive, h, wEnd, signal, client, heads, clientEnd, reqLeft, readAsk,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent>>

-----------------------------------------------------------------------------

Finished == c \in Ends /\ h = "stopped" /\ w = "stopped"

\* The exchange is complete: nothing more occurs, also after a stop of C.
Done == Finished /\ UNCHANGED vars

Next ==
    \/ ClientLeaves \/ StopC
    \/ AskRead \/ ServeRead \/ ReadFails \/ ReadGone \/ ReadEnds
    \/ Respond \/ Raise \/ StopH \/ PumpChunk \/ PumpEnd \/ PumpStops \/ EndH
    \/ TakeHead \/ TakeFailure \/ DownBeforeHead \/ TakeChunk \/ TakeEnd \/ TakeError
    \/ DownWhileStreaming
    \/ WatchAbort \/ EndW
    \/ Done

Spec == Init /\ [][Next]_vars

\* The steps of the library occur when they stay possible. The steps of the
\* client, of the server, and of the code of the handler (its response, and
\* the chunks of its stream) have no such rule: a handler can wait with no
\* end.
FairSpec ==
    /\ Spec
    /\ WF_vars(ServeRead) /\ WF_vars(ReadFails) /\ WF_vars(ReadGone)
    /\ WF_vars(ReadEnds)
    /\ WF_vars(PumpStops) /\ WF_vars(EndH)
    /\ WF_vars(TakeHead) /\ WF_vars(TakeFailure) /\ WF_vars(DownBeforeHead)
    /\ WF_vars(TakeChunk) /\ WF_vars(TakeEnd) /\ WF_vars(TakeError)
    /\ WF_vars(DownWhileStreaming)
    /\ WF_vars(WatchAbort) /\ WF_vars(EndW)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ c \in {"waiting", "streaming", "gone", "done", "failed", "stopped"}
    /\ alive \in BOOLEAN
    /\ h \in {"handler", "pump", "wait", "stopped"}
    /\ w \in {"watch", "stopped"}
    /\ wEnd \in BOOLEAN
    /\ signal \in {"open", "aborted"}
    /\ client \in {"here", "gone"}
    /\ heads \in 0..2
    /\ clientEnd \in {"none", "partial", "complete", "cut", "error"}
    /\ reqLeft \in 0..ReqChunks
    /\ readAsk \in BOOLEAN
    /\ resKind \in {"none", "bytes", "stream"}
    /\ resFails \in BOOLEAN
    /\ resLeft \in 0..ResChunks
    /\ inflight \in BOOLEAN
    /\ cancel \in BOOLEAN
    /\ msg \in {"none", "head", "failure", "end", "error"}
    /\ endSent \in BOOLEAN

\* C sends one head at most.
OneHead == heads <= 1

\* The client gets a body only after a head.
HeadFirst == clientEnd /= "none" => heads = 1

\* The client gets a complete stream body only after its end: never after an
\* error of the stream, or after a stop of H.
CompleteFromEnd == (clientEnd = "complete" /\ resKind = "stream") => endSent

\* The signal does not abort after a complete response.
NoAbortAfterComplete == signal = "aborted" => clientEnd /= "complete"

\* At the end, the signal is aborted when the response is not complete.
AbortWhenIncomplete == Finished => (signal = "aborted" \/ clientEnd = "complete")

\* Each read of the body of the request gets an answer: a chunk, the end, or
\* an error. C reads also while it sends the response, and a read after the
\* end of the exchange ends with an error.
ReadAnswered == readAsk ~> ~readAsk

\* When the code of the handler and its stream body ended, the exchange ends,
\* and the three processes stop.
EndsAfterHandler == (h = "wait") ~> Finished
=============================================================================
