--------------------------- MODULE ServerExchange ---------------------------
(* One event `fetch` of a handler of the library: a request to the callback *)
(* `fetch/2`, and its response. See `Web.Internal.FetchEvent`. The request  *)
(* comes from the Plug of the library (`Web.call/2`, see                    *)
(* `Web.Internal.PlugExchange`), or from a `Web.fetch/2` with the setting   *)
(* `:service_worker` (see `Web.Dispatcher.HTTP.ServiceWorker`).             *)
(*                                                                          *)
(* Three processes do the exchange:                                         *)
(*                                                                          *)
(*   * C, the process of the conn. Only C calls `Plug.Conn`: it reads the   *)
(*     body of the request for the other processes, and sends the response. *)
(*     It reads the chunks of a stream body from the process of the stream, *)
(*     with the reader that H holds: the next chunk only after the use of   *)
(*     the one before. The server can stop C at each time.                  *)
(*   * H, the handler process. It calls `fetch/2`, and sends the head of    *)
(*     the response to C. For a stream body, it holds the reader. When the  *)
(*     exchange ends before the stream body, or C stops, H cancels the      *)
(*     stream body.                                                         *)
(*   * W, the watcher. It has the controller of the signal of the request   *)
(*     (see AbortSignal.tla). When C stops before the end of the exchange,  *)
(*     W aborts the signal. A new process runs the abort listeners: W       *)
(*     answers at each time.                                                *)
(*                                                                          *)
(* W also has the lifetime promises of the event of the handler: the        *)
(* promises of `Web.ExtendableEvent.wait_until/2`. They stop with their     *)
(* owner H. Thus H stops only when W tells it: the exchange ended, the      *)
(* abort listeners ended, and each promise settled. The event is active     *)
(* until then. C does not wait for the promises.                            *)
(*                                                                          *)
(* The start: C starts H, which waits. C then starts W, which knows H from  *)
(* its start. Then C tells H to call the handler. Thus W knows H before the *)
(* handler can use the event: the model starts at that time.                *)
(*                                                                          *)
(* The code that uses the event is the handler, the source of the stream    *)
(* body, an abort listener, and the code of a lifetime promise.             *)
(*                                                                          *)
(* The handler and the source of the stream body can read the body of the   *)
(* request at each time, also while C sends the response: a response body   *)
(* can come from the body of the request. Plug gives no event when the      *)
(* client goes away: C sees it at its next read or write.                   *)
(*                                                                          *)
(* With the constant Fetch, C is the process of a request of `Web.fetch/2`. *)
(* The client is the code that reads the response. There are four           *)
(* differences:                                                             *)
(*                                                                          *)
(*   * the handler has a clone of the request, thus C serves no read of the *)
(*     body of the request (ReqChunks is 0);                                *)
(*   * the fetch can stop at each time, also while the code of the handler  *)
(*     runs: its signal aborts, its owner stops, or the reader cancels the  *)
(*     body. C then ends the exchange, and aborts the signal of the event;  *)
(*   * C reads the next chunk only when it has room for it: a reader that   *)
(*     does not read stops the stream body;                                 *)
(*   * the "next plug" is the network: the handler gave no response.        *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    ReqChunks,  \* the number of chunks of the body of the request
    ResChunks,  \* the number of chunks of a stream body of the response
    Promises,   \* the largest number of calls of `wait_until/2`
    Fetch,      \* TRUE when the request comes from `Web.fetch/2`
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    c,          \* C: "waiting" (for the head), "streaming", "gone" (the
                \* client went away before the head: C waits for the end of
                \* the code of the handler), "done", "next" (the next plug
                \* has the conn), "failed", or "stopped"
                \* (the server stopped it during the exchange)
    alive,      \* FALSE after the process of C stopped
    h,          \* H: "handler" (the code of the handler runs), "hold" (it
                \* holds the stream body), "wait" (for the end), "idle" (the
                \* exchange ended: it waits for W), or "stopped"
    killed,     \* TRUE after a process killed H
    w,          \* W: "watch", or "stopped"
    wEnd,       \* TRUE after C told W the end of the exchange
    signal,     \* the signal of the request: "open", or "aborted"
    client,     \* the client: "here", or "gone"
    heads,      \* the number of heads that C sent
    clientEnd,  \* what the client got: "none", "partial" (a part of the
                \* body), "complete", "cut" (a body with no end), or "error"
                \* (the response of the server to a failure of the handler)
    reqLeft,    \* the chunks of the body of the request that C did not read
    read,       \* the read of the body of the request that waits for C:
                \* "none", "h" (the handler or the stream body reads), or
                \* "promise" (a lifetime promise reads)
    resKind,    \* the body of the response: "none", "bytes", or "stream"
    resFails,   \* TRUE when the stream body of the response errors at its end
    resLeft,    \* the chunks that the stream body did not give
    inflight,   \* TRUE while a chunk of the stream body waits for C
    asked,      \* TRUE while a read of C waits for the stream body
    cancel,     \* TRUE after C told H to stop the stream body
    msg,        \* the last message to C that C did not take: "none", "head",
                \* "next" (the handler gave no response), "failure" (the
                \* handler failed), or the answer of the stream body: "end",
                \* or "error"
    endSent,    \* TRUE after the stream body gave its end
    calls,      \* the number of calls of `wait_until/2`
    pending,    \* the number of lifetime promises that did not settle
    listeners,  \* the abort listeners: "none", "running", or "done"
    told,       \* TRUE after W told H to stop
    refused,    \* TRUE after W refused a promise of code that uses the event
    known,      \* TRUE when W knows H
    outcome     \* the outcome of the handler: "none" (not yet), "given" (a
                \* failure, `nil`, or a body of bytes), or its stream body:
                \* "open", "ended", or "canceled"

\* The variables of the event.
event == <<killed, calls, pending, listeners, told, refused, known, outcome>>

vars == <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
          read, resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

Ends == {"done", "next", "failed", "stopped"}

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
    /\ read = "none"
    /\ resKind = "none"
    /\ resFails = FALSE
    /\ resLeft = ResChunks
    /\ inflight = FALSE
    /\ asked = FALSE
    /\ cancel = FALSE
    /\ msg = "none"
    /\ endSent = FALSE
    /\ killed = FALSE
    /\ calls = 0
    /\ pending = 0
    /\ listeners = "none"
    /\ told = FALSE
    /\ refused = FALSE
    /\ known = (Bug /= "late_watch")
    /\ outcome = "none"

-----------------------------------------------------------------------------
\* The client and the server

\* The client goes away: C sees it at its next read or write.
ClientLeaves ==
    /\ ~Fetch
    /\ client = "here"
    /\ c \in {"waiting", "streaming"}
    /\ client' = "gone"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

\* The fetch stops: C tells W and H. The code of the handler can run at this
\* time: H finds the end of the exchange later. With the bug
\* "silent_fetch_stop", C does not abort the signal.
FetchStops ==
    /\ Fetch
    /\ alive
    /\ c \in {"waiting", "streaming"}
    /\ c' = "failed"
    /\ signal' = IF Bug = "silent_fetch_stop" THEN signal ELSE "aborted"
    /\ cancel' = TRUE
    /\ wEnd' = TRUE
    /\ client' = "gone"
    /\ UNCHANGED <<alive, h, w, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, msg, endSent, event>>

\* The server stops the process of C, during the exchange or after it.
StopC ==
    /\ alive
    /\ alive' = FALSE
    /\ c' = IF c \in {"waiting", "streaming", "gone"} THEN "stopped" ELSE c
    /\ UNCHANGED <<h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

-----------------------------------------------------------------------------
\* The body of the request

\* The handler, the source of the stream body, or a lifetime promise reads
\* the body of the request: the process of the stream sends the read to C
\* and to W.
AskRead ==
    /\ read = "none"
    /\ reqLeft > 0
    /\ \/ h \in {"handler", "hold"} /\ read' = "h"
       \/ pending > 0 /\ read' = "promise"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

\* C reads a chunk for the read, also while it sends the response. With the
\* bug, C reads only before the head.
ServeRead ==
    /\ read /= "none"
    /\ alive
    /\ IF Bug = "no_reads_while_streaming" THEN c = "waiting"
       ELSE c \in {"waiting", "streaming"}
    /\ client = "here"
    /\ read' = "none"
    /\ reqLeft' = reqLeft - 1
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

\* The read of C fails: the client is gone. C answers the read with an
\* error, and aborts the signal. During the response, C tells H to stop the
\* stream body, and ends the exchange. Before the head, the code of the
\* handler runs in H, and it can read again: C waits for the end of that
\* code, and answers each read with an error. With the bug
\* "end_on_read_failure", C also ends the exchange before the head.
ReadFails ==
    /\ read /= "none"
    /\ alive
    /\ c \in {"waiting", "streaming"}
    /\ client = "gone"
    /\ read' = "none"
    /\ signal' = Aborted
    /\ IF c = "streaming" \/ Bug = "end_on_read_failure"
       THEN /\ c' = "failed"
            /\ cancel' = TRUE
            /\ wEnd' = TRUE
       ELSE /\ c' = "gone"
            /\ UNCHANGED <<cancel, wEnd>>
    /\ UNCHANGED <<alive, h, w, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, asked, msg, endSent, event>>

\* After the failure of a read, C answers each read with an error.
ReadGone ==
    /\ read /= "none"
    /\ alive
    /\ c = "gone"
    /\ read' = "none"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

\* A read that C does not take, after the end of the exchange: W answers it
\* with an error. With the bug "read_waits", it waits with no end. With the
\* bug "read_waits_for_handler", it waits for the stop of H, and H can wait
\* for the promise that reads.
ReadEnds ==
    /\ read /= "none"
    /\ (wEnd \/ ~alive)
    /\ Bug /= "read_waits"
    /\ Bug = "read_waits_for_handler" => (h = "stopped" \/ ~alive)
    /\ read' = "none"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

-----------------------------------------------------------------------------
\* H

\* `fetch/2` gives a response, or its promise fulfils with it. Its body has
\* all its bytes, or is a stream that can error at its end. This also occurs
\* after the stop of C: the promise is a lifetime promise of the event, and
\* H then cancels the late stream body. With the bug "drop_late", H
\* does not cancel it.
Respond ==
    /\ h = "handler"
    /\ read /= "h"
    /\ \E kind \in {"bytes", "stream"}, fails \in BOOLEAN :
          /\ resKind' = kind
          /\ resFails' = (kind = "stream" /\ fails)
          /\ h' = IF kind = "stream" /\ (alive \/ Bug /= "drop_late")
                  THEN "hold"
                  ELSE "wait"
          /\ outcome' = IF kind = "stream" THEN "open" ELSE "given"
    /\ msg' = "head"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resLeft, inflight, asked, cancel, endSent>>
    /\ UNCHANGED <<killed, calls, pending, listeners, told, refused, known>>

\* The bug "stop_with_conn": H does not wait for the promise of the handler
\* after the stop of C.
GiveUp ==
    /\ Bug = "stop_with_conn"
    /\ h = "handler"
    /\ read /= "h"
    /\ ~alive
    /\ h' = "wait"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

\* `fetch/2` gives `nil`: the next plug gets the conn.
Pass ==
    /\ h = "handler"
    /\ read /= "h"
    /\ h' = "wait"
    /\ msg' = "next"
    /\ outcome' = "given"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, asked, cancel, endSent>>
    /\ UNCHANGED <<killed, calls, pending, listeners, told, refused, known>>

\* `fetch/2` raises, or its promise rejects.
Raise ==
    /\ h = "handler"
    /\ read /= "h"
    /\ h' = "wait"
    /\ msg' = "failure"
    /\ outcome' = "given"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, asked, cancel, endSent>>
    /\ UNCHANGED <<killed, calls, pending, listeners, told, refused, known>>

\* H stops before its end, for example when a process kills it. Its
\* messages stay in the mailbox of C, before the message of its stop.
\* The promises stop with their owner H.
StopH ==
    /\ h \in {"handler", "hold", "idle"}
    /\ h' = "stopped"
    /\ killed' = TRUE
    /\ pending' = 0
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent,
                   calls, listeners, told, refused, known, outcome>>

\* C reads the next chunk of the stream body: for a request of `Web.fetch/2`,
\* when it has room for it. With the bug "ask_ahead", C reads before it used
\* the last chunk: a slow client then gets a queue that grows.
Ask ==
    /\ alive
    /\ c = "streaming"
    /\ ~asked
    /\ msg = "none"
    /\ ~inflight \/ Bug = "ask_ahead"
    /\ asked' = TRUE
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, cancel, msg, endSent, event>>

\* The stream body is there. When a process killed H, the stream body can give
\* one more answer before it knows the stop of its owner.
HasBody == h = "hold" \/ (h = "stopped" /\ killed /\ outcome = "open")

\* The stream body gives a chunk to the read of C. An answer after the end of
\* the exchange has no effect: C removed the alias of its read.
BodyChunk ==
    /\ HasBody
    /\ c = "streaming"
    /\ read /= "h"
    /\ asked
    /\ resLeft > 0
    /\ asked' = FALSE
    /\ inflight' = TRUE
    /\ resLeft' = resLeft - 1
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, cancel, msg, endSent, event>>

\* The stream body ends, or errors: this is the answer to the read of C.
BodyEnd ==
    /\ HasBody
    /\ c = "streaming"
    /\ read /= "h"
    /\ asked
    /\ resLeft = 0
    /\ asked' = FALSE
    /\ msg' = IF resFails THEN "error" ELSE "end"
    /\ endSent' = ~resFails
    /\ outcome' = "ended"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, cancel>>
    /\ UNCHANGED <<killed, calls, pending, listeners, told, refused, known>>

\* C told H the end of the exchange, or C stopped: H cancels a stream body that
\* did not end. A read of the source of the stream body does not block H. With
\* the bug "keep_body", H does not cancel it.
HoldEnds ==
    /\ h = "hold"
    /\ (wEnd \/ ~alive)
    /\ h' = "wait"
    /\ outcome' = IF outcome = "open" /\ Bug /= "keep_body" THEN "canceled" ELSE outcome
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent>>
    /\ UNCHANGED <<killed, calls, pending, listeners, told, refused, known>>

\* The exchange ended, or C stopped: H tells W that it is idle. With the bug
\* "stop_at_end", H stops.
EndH ==
    /\ h = "wait"
    /\ (c \in Ends \/ ~alive)
    /\ h' = IF Bug = "stop_at_end" THEN "stopped" ELSE "idle"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

\* W told H to stop, or W stopped.
StopIdle ==
    /\ h = "idle"
    /\ (told \/ w = "stopped")
    /\ h' = "stopped"
    /\ UNCHANGED <<c, alive, w, wEnd, signal, client, heads, clientEnd, reqLeft,
                   read, resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

-----------------------------------------------------------------------------
\* The event

\* Code that uses the event calls `wait_until/2`. W takes the promise while
\* the event is active: until it tells H to stop.
WaitUntil ==
    /\ calls < Promises
    /\ (h \in {"handler", "hold"} \/ pending > 0 \/ listeners = "running")
    /\ calls' = calls + 1
    /\ IF w = "watch" /\ known /\ h /= "stopped" /\ ~told
       THEN pending' = pending + 1 /\ UNCHANGED refused
       ELSE refused' = (refused \/ ~killed) /\ UNCHANGED pending
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, killed,
                   listeners, told, known, outcome>>

\* The bug "late_watch": C starts W before H, and gives H to W in a message.
\* A promise of the handler can come to W before that message.
LearnH ==
    /\ ~known
    /\ known' = TRUE
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, killed,
                   calls, pending, listeners, told, refused, outcome>>

\* A lifetime promise fulfils, rejects, or stops. A promise that reads the
\* body of the request does not settle before the answer.
Settle ==
    /\ pending > (IF read = "promise" THEN 1 ELSE 0)
    /\ pending' = pending - 1
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, killed,
                   calls, listeners, told, refused, known, outcome>>

\* The new process runs the abort listeners. They are code of the user.
StartListeners ==
    /\ w = "watch"
    /\ signal = "aborted"
    /\ listeners = "none"
    /\ listeners' = "running"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, killed,
                   calls, pending, told, refused, known, outcome>>

EndListeners ==
    /\ listeners = "running"
    /\ listeners' = "done"
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, killed,
                   calls, pending, told, refused, known, outcome>>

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
\* ends the exchange. After the failure of a read, C sends nothing. With the
\* bug "response_waits", C waits for the lifetime promises.
TakeHead ==
    /\ alive
    /\ Bug = "response_waits" => pending = 0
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
    /\ UNCHANGED <<alive, h, w, client, reqLeft, read, resKind, resFails, resLeft,
                   inflight, asked, endSent, event>>

\* The handler gave no response: C sends nothing, and the next plug gets the
\* conn. After the failure of a read, C raises the error of the read. After a
\* read, the next plug cannot get the complete body: a failure of the
\* handler. With the bug "pass_aborts", C aborts the signal. With the bug
\* "pass_after_failed_read", the next plug gets a conn with no client. With
\* the bug "pass_after_read", it gets a part of the body.
TakeNext ==
    /\ alive
    /\ c \in {"waiting", "gone"}
    /\ msg = "next"
    /\ msg' = "none"
    /\ IF /\ c = "waiting" \/ Bug = "pass_after_failed_read"
          /\ reqLeft = ReqChunks \/ Bug = "pass_after_read"
       THEN /\ c' = "next"
            /\ wEnd' = TRUE
            /\ signal' = IF Bug = "pass_aborts" THEN "aborted" ELSE signal
            /\ UNCHANGED <<cancel, heads, clientEnd>>
       ELSE Fail
    /\ UNCHANGED <<alive, h, w, client, reqLeft, read, resKind, resFails, resLeft,
                   inflight, asked, endSent, event>>

\* The handler failed before the head.
TakeFailure ==
    /\ alive
    /\ c \in {"waiting", "gone"}
    /\ msg = "failure"
    /\ msg' = "none"
    /\ Fail
    /\ UNCHANGED <<alive, h, w, client, reqLeft, read, resKind, resFails, resLeft,
                   inflight, asked, endSent, event>>

\* H stopped before the head.
DownBeforeHead ==
    /\ alive
    /\ c \in {"waiting", "gone"}
    /\ h = "stopped"
    /\ msg = "none"
    /\ Fail
    /\ UNCHANGED <<alive, h, w, client, reqLeft, read, resKind, resFails, resLeft,
                   inflight, asked, msg, endSent, event>>

\* C sends a chunk. When the client is gone, the send fails.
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
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, read, resKind, resFails,
                   resLeft, asked, msg, endSent, event>>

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
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, read, resKind, resFails,
                   resLeft, inflight, asked, endSent, event>>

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
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, read, resKind, resFails,
                   resLeft, inflight, asked, cancel, endSent, event>>

\* H stopped during the stream body, and the stream body stops with it. The
\* last answer of the stream body can come before or after the stop of H.
DownWhileStreaming ==
    /\ alive
    /\ c = "streaming"
    /\ h = "stopped"
    /\ wEnd' = TRUE
    /\ CutBody
    /\ UNCHANGED <<alive, h, w, client, heads, reqLeft, read, resKind, resFails,
                   resLeft, inflight, asked, cancel, msg, endSent, event>>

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
    /\ UNCHANGED <<c, alive, h, w, wEnd, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

\* W knows that the exchange ended: C told it, or C stopped, and W aborted
\* the signal.
Ended == wEnd \/ (~alive /\ signal = "aborted")

ListenersEnded == signal = "aborted" => listeners = "done"

\* W tells H to stop: the event is not active any more. The bug
\* "stop_before_end" does not wait for the end of the exchange, and the bug
\* "stop_before_listeners" does not wait for the abort listeners. With the
\* bug "no_stop", W does not tell H.
TellStop ==
    /\ w = "watch"
    /\ h = "idle"
    /\ ~told
    /\ pending = 0
    /\ Ended \/ Bug = "stop_before_end"
    /\ ListenersEnded \/ Bug \in {"stop_before_end", "stop_before_listeners"}
    /\ Bug /= "no_stop"
    /\ told' = TRUE
    /\ UNCHANGED <<c, alive, h, w, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, killed,
                   calls, pending, listeners, refused, known, outcome>>

\* W stops after H, when the exchange ended.
EndW ==
    /\ w = "watch"
    /\ h = "stopped"
    /\ Ended
    /\ ListenersEnded
    /\ w' = "stopped"
    /\ UNCHANGED <<c, alive, h, wEnd, signal, client, heads, clientEnd, reqLeft, read,
                   resKind, resFails, resLeft, inflight, asked, cancel, msg, endSent, event>>

-----------------------------------------------------------------------------

Finished == c \in Ends /\ h = "stopped" /\ w = "stopped"

\* The exchange is complete: nothing more occurs, also after a stop of C.
Done == Finished /\ UNCHANGED vars

Next ==
    \/ ClientLeaves \/ FetchStops \/ StopC
    \/ AskRead \/ ServeRead \/ ReadFails \/ ReadGone \/ ReadEnds
    \/ Respond \/ GiveUp \/ Pass \/ Raise \/ StopH \/ Ask \/ BodyChunk \/ BodyEnd
    \/ HoldEnds \/ EndH \/ StopIdle
    \/ WaitUntil \/ LearnH \/ Settle \/ StartListeners \/ EndListeners
    \/ TakeHead \/ TakeNext \/ TakeFailure \/ DownBeforeHead \/ TakeChunk \/ TakeEnd \/ TakeError
    \/ DownWhileStreaming
    \/ WatchAbort \/ TellStop \/ EndW
    \/ Done

Spec == Init /\ [][Next]_vars

\* The steps of the library occur when they stay possible. The steps of the
\* client, of the server, and of the code of the user (the response and the
\* chunks of its body, a lifetime promise, and an abort listener) have no
\* such rule: that code can wait with no end. The reader of a fetch also has
\* no such rule.
FairSpec ==
    /\ Spec
    /\ WF_vars(ServeRead) /\ WF_vars(ReadFails) /\ WF_vars(ReadGone)
    /\ WF_vars(ReadEnds)
    /\ WF_vars(HoldEnds) /\ WF_vars(EndH) /\ WF_vars(StopIdle)
    /\ WF_vars(TakeHead) /\ WF_vars(TakeNext) /\ WF_vars(TakeFailure)
    /\ WF_vars(DownBeforeHead)
    /\ WF_vars(Ask /\ ~Fetch) /\ WF_vars(TakeChunk) /\ WF_vars(TakeEnd) /\ WF_vars(TakeError)
    /\ WF_vars(DownWhileStreaming)
    /\ WF_vars(WatchAbort) /\ WF_vars(TellStop) /\ WF_vars(EndW)
    /\ WF_vars(StartListeners)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ c \in {"waiting", "streaming", "gone", "done", "next", "failed", "stopped"}
    /\ alive \in BOOLEAN
    /\ h \in {"handler", "hold", "wait", "idle", "stopped"}
    /\ w \in {"watch", "stopped"}
    /\ wEnd \in BOOLEAN
    /\ signal \in {"open", "aborted"}
    /\ client \in {"here", "gone"}
    /\ heads \in 0..2
    /\ clientEnd \in {"none", "partial", "complete", "cut", "error"}
    /\ reqLeft \in 0..ReqChunks
    /\ read \in {"none", "h", "promise"}
    /\ resKind \in {"none", "bytes", "stream"}
    /\ resFails \in BOOLEAN
    /\ resLeft \in 0..ResChunks
    /\ inflight \in BOOLEAN
    /\ asked \in BOOLEAN
    /\ cancel \in BOOLEAN
    /\ msg \in {"none", "head", "next", "failure", "end", "error"}
    /\ endSent \in BOOLEAN
    /\ killed \in BOOLEAN
    /\ calls \in 0..Promises
    /\ pending \in 0..Promises
    /\ listeners \in {"none", "running", "done"}
    /\ told \in BOOLEAN
    /\ refused \in BOOLEAN
    /\ known \in BOOLEAN
    /\ outcome \in {"none", "given", "open", "ended", "canceled"}

\* C sends one head at most.
OneHead == heads <= 1

\* The client gets a body only after a head.
HeadFirst == clientEnd /= "none" => heads = 1

\* The client gets a complete stream body only after its end: never after an
\* error of the stream, or after a stop of H.
CompleteFromEnd == (clientEnd = "complete" /\ resKind = "stream") => endSent

\* The signal does not abort after a complete response.
NoAbortAfterComplete == signal = "aborted" => clientEnd /= "complete"

\* At the end, the signal is aborted when the response is not complete, unless
\* the next plug has the conn.
AbortWhenIncomplete ==
    Finished => (signal = "aborted" \/ clientEnd = "complete" \/ c = "next")

\* C does not end the exchange while the code of the handler runs, unless the
\* server stops C, or the fetch stops.
HandlerFirst ==
    c \in {"done", "next", "failed"} => (h /= "handler" \/ (Fetch /\ client = "gone"))

\* The stop of a fetch ends the response for the handler: the signal aborts,
\* and H cancels the stream body.
StopSeen == (Fetch /\ client = "gone") => (signal = "aborted" /\ cancel)

\* The next plug gets a conn with no response and the complete body, and the
\* signal is open.
NextGetsConn == c = "next" => (heads = 0 /\ signal = "open" /\ reqLeft = ReqChunks)

\* H waits for the outcome of the handler, also after the stop of C, and no
\* stream body stays open: a write to it would wait with no end.
OutcomeTaken == h = "idle" => outcome \notin {"none", "open"}

\* Each read of the body of the request gets an answer: a chunk, the end, or
\* an error. C reads also while it sends the response, and a read after the
\* end of the exchange ends with an error.
ReadAnswered == (read /= "none") ~> (read = "none")

\* H does not stop before the lifetime promises: they stop with it.
PromisesKept == (h = "stopped" /\ ~killed) => pending = 0

\* The event is active for the code that uses it, unless a process killed H.
NoRefusal == ~refused

\* C reads the next chunk only after the use of the one before: the client sets
\* the speed of the stream body.
OneChunk == ~(asked /\ inflight)

\* When the code of the handler and its stream body ended, the exchange ends.
\* It does not wait for the lifetime promises.
ExchangeEnds == (h = "wait" \/ outcome = "ended") ~> (c \in Ends)

\* When the lifetime promises settled, and the abort listeners ended, the
\* processes stop. An abort listener that runs can add a promise.
StopsAfterPromises ==
    (h = "idle" /\ pending = 0 /\ listeners /= "running") ~>
        (Finished \/ pending > 0 \/ listeners = "running")
=============================================================================
