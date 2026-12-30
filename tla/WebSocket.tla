------------------------------ MODULE WebSocket ------------------------------
(* One Web.WebSocket or Web.WebSocketStream: the steps of the WebSockets    *)
(* Standard ("feedback from the protocol") and the closing handshake of RFC *)
(* 6455, as the process of the socket (the engine) and its writer do them. *)
(*                                                                           *)
(* The ready state is an :atomics cell. close/3 changes CONNECTING or OPEN  *)
(* to CLOSING with a compare-exchange in the calling process, and then sends *)
(* a message to the engine: "fail" for CONNECTING, "close" for OPEN.        *)
(* send/2 adds to bufferedAmount (an :atomics cell), and in the state OPEN   *)
(* sends a message "send". The engine gets these messages in their sequence *)
(* (the sequence inbox).                                                     *)
(*                                                                           *)
(* The server answers the handshake, then sends frames: "msg" (a message),   *)
(* "ping", "close" (a close frame), "bad" (a frame that fails the            *)
(* connection), and "eof" (the close of the TCP connection). A frame "bad"   *)
(* is a frame that is not valid (the status code 1002), or the header of a   *)
(* frame that makes its message larger than the limit of the setting         *)
(* web_socket_max_message_size (1009). The specification has no bytes: the   *)
(* size check is a step of the engine alone, and the unit tests examine it.  *)
(* The engine reads one frame at a time (the sequence wire). The engine      *)
(* gives each frame that it sends to the writer (the sequence out): "msg",   *)
(* "pong", "close", and "flush" (a notice to the engine after the frames     *)
(* before it). The writer sends them in sequence (the sequence sent).        *)
(*                                                                           *)
(* The writer has one pong at most (RFC 6455, section 5.5.3). The engine    *)
(* gives a pong to the writer, and the writer tells the engine when it sent *)
(* it (the notice of the pong). A ping that comes before the notice waits   *)
(* (the variable pong is "next"): at the notice, the engine gives the pong  *)
(* of the last ping that waits. Thus a server that sends pings and does not *)
(* read the pongs cannot fill the writer.                                   *)
(*                                                                           *)
(* The variable phase is the engine:                                        *)
(*                                                                           *)
(*   "connecting" - the handshake runs;                                     *)
(*   "open"       - the connection is established;                          *)
(*   "stopped"    - the connection closed, and the process stopped.         *)
(*                                                                           *)
(* Mode "stream" is a Web.WebSocketStream: the readable stream has a queue *)
(* of one chunk (a high water mark of 1). It pulls when its queue is empty, *)
(* and the engine reads a frame only for a pull, or when the ready state is *)
(* not OPEN: the backpressure. In the two modes, the variable events has    *)
(* the feedback: "open" (the event open, or the promise opened), "message" *)
(* (an event message, or a chunk), "error", and "close" (the event close,  *)
(* or the promise closed).                                                  *)
(*                                                                           *)
(* With the constant Forge, a process that has only the pid of the engine  *)
(* sends a message "forged": a send, a close, or a failure with no cells of *)
(* the handle. The engine ignores it. Thus each message frame of the client *)
(* comes from a call of send/2, and bufferedAmount does not go below 0.     *)
(*                                                                           *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                       *)
EXTENDS Naturals, Sequences

CONSTANTS
    Mode,         \* "socket" or "stream"
    MaxFrames,    \* the largest number of frames of the server
    MaxSends,     \* the largest number of calls of send/2
    Forge,        \* TRUE: a different process sends messages "forged"
    Bug           \* "none", or the name of a rule to remove

VARIABLES
    ready,        \* the ready state: "connecting", "open", "closing", "closed"
    phase,        \* the engine: see above
    answer,       \* the answer of the server: "none", "accept", or "refuse"
    wire,         \* the frames of the server that the engine did not read
    frames,       \* the number of frames that the server sent
    inbox,        \* the messages of close/3 and send/2 to the engine
    out,          \* the frames (and notices) in the writer
    sent,         \* the frames that the writer sent, in sequence
    sends,        \* the calls of send/2 that added to bufferedAmount
    buffered,     \* bufferedAmount: one unit for each message
    sentClose,    \* TRUE after the engine gave its close frame to the writer
    receivedClose, \* TRUE after the engine read the close frame of the server
    failed,       \* TRUE after the engine failed the connection
    timer,        \* the timer of the engine: "none", "closing", "linger", "flush"
    flushDone,    \* TRUE while the notice "flush" is in the mailbox
    holderAlive,  \* TRUE while the process that made the socket runs
    holderDown,   \* TRUE after the engine got the stop of the holder
    events,       \* the feedback: see above
    wasClean,     \* the field wasClean of the event close
    closeCalled,  \* TRUE after a close/3 that changed the ready state
    pull,         \* Mode "stream": TRUE while a pull waits for a chunk
    queued,       \* Mode "stream": the chunks in the queue of the readable
    pong,         \* the pong of the engine: "none", "sent" (in the writer),
                  \* or "next" (a ping waits for the notice of the pong)
    pongDone,     \* TRUE while the notice of the pong is in the mailbox
    unanswered    \* TRUE when the writer did not send a pong after the
                  \* last ping that the engine read

vars == <<ready, phase, answer, wire, frames, inbox, out, sent, sends, buffered,
          sentClose, receivedClose, failed, timer, flushDone, holderAlive,
          holderDown, events, wasClean, closeCalled, pull, queued, pong, pongDone,
          unanswered>>

\* The variables of the pong.
pongVars == <<pong, pongDone, unanswered>>

Init ==
    /\ ready = "connecting"
    /\ phase = "connecting"
    /\ answer = "none"
    /\ wire = <<>>
    /\ frames = 0
    /\ inbox = <<>>
    /\ out = <<>>
    /\ sent = <<>>
    /\ sends = 0
    /\ buffered = 0
    /\ sentClose = FALSE
    /\ receivedClose = FALSE
    /\ failed = FALSE
    /\ timer = "none"
    /\ flushDone = FALSE
    /\ holderAlive = TRUE
    /\ holderDown = FALSE
    /\ events = <<>>
    /\ wasClean = FALSE
    /\ closeCalled = FALSE
    /\ pull = FALSE
    /\ queued = 0
    /\ pong = "none"
    /\ pongDone = FALSE
    /\ unanswered = FALSE

Running == phase # "stopped"

\* The number of the elements of the sequence s that are x.
Count(s, x) == Len(SelectSeq(s, LAMBDA e : e = x))

Has(x) == Count(events, x) > 0

-----------------------------------------------------------------------------
\* The steps of the engine

\* "When the WebSocket connection is closed": the ready state is CLOSED, the
\* writer stops, and the process stops. The events go only to a holder
\* that runs.
Closed(clean, error) ==
    /\ ready' = "closed"
    /\ phase' = IF Bug = "keep_running" THEN phase ELSE "stopped"
    /\ timer' = "none"
    /\ out' = <<>>
    /\ buffered' = IF Bug = "reset_buffered" THEN 0 ELSE buffered
    /\ IF holderDown
       THEN UNCHANGED <<events, wasClean>>
       ELSE /\ events' = events \o (IF error /\ Bug # "no_error_event"
                                    THEN <<"error", "close">>
                                    ELSE <<"close">>)
            /\ wasClean' = clean

\* "When the WebSocket closing handshake is started": CLOSING, unless
\* close/3 changed the state first.
Closing == ready' = IF ready = "open" THEN "closing" ELSE ready

\* The steps "start the WebSocket closing handshake": the close frame, and
\* the timer for the answer of the server.
StartClosing ==
    /\ Closing
    /\ out' = Append(out, "close")
    /\ sentClose' = TRUE
    /\ timer' = IF Bug = "no_closing_timer" THEN timer ELSE "closing"
    /\ UNCHANGED <<phase, buffered, failed, events, wasClean>>

\* "If the WebSocket connection is established and the WebSocket closing
\* handshake has not yet started".
Writable ==
    /\ phase = "open"
    /\ (~sentClose /\ ~receivedClose) \/ Bug = "send_after_close"

\* The result of the handshake: a compare-exchange from CONNECTING. A close
\* during the connect changed the state first: the connection fails.
Opened ==
    /\ phase = "connecting" /\ answer = "accept"
    /\ IF ready = "connecting" \/ Bug = "open_after_close"
       THEN /\ ready' = "open"
            /\ phase' = "open"
            /\ events' = Append(events, "open")
            /\ pull' = (Mode = "stream")
            /\ UNCHANGED <<timer, out, buffered, wasClean>>
       ELSE /\ Closed(FALSE, TRUE)
            /\ UNCHANGED pull
    /\ UNCHANGED <<answer, wire, frames, inbox, sent, sends, sentClose, receivedClose,
                   failed, flushDone, holderAlive, holderDown, closeCalled, queued>>
    /\ UNCHANGED pongVars

Refused ==
    /\ phase = "connecting" /\ answer = "refuse"
    /\ Closed(FALSE, TRUE)
    /\ UNCHANGED <<answer, wire, frames, inbox, sent, sends, sentClose, receivedClose,
                   failed, flushDone, holderAlive, holderDown, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

\* A message of close/3 or send/2.
HandleInbox ==
    /\ Running /\ inbox # <<>>
    /\ inbox' = Tail(inbox)
    /\ LET m == Head(inbox) IN
       IF m = "fail" /\ phase = "connecting"
       THEN /\ Closed(FALSE, TRUE)
            /\ UNCHANGED <<sentClose>>
       ELSE IF m = "close" /\ phase = "open" /\ ~sentClose
       THEN StartClosing
       ELSE IF (m = "send" \/ (m = "forged" /\ Bug = "no_token")) /\ Writable
       THEN /\ out' = Append(out, "msg")
            /\ UNCHANGED <<ready, phase, timer, buffered, sentClose, events, wasClean>>
       ELSE UNCHANGED <<ready, phase, timer, out, buffered, sentClose, events, wasClean>>
    /\ UNCHANGED <<answer, wire, frames, sent, sends, receivedClose, failed, flushDone,
                   holderAlive, holderDown, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

\* The backpressure: a Web.WebSocket reads each frame; a Web.WebSocketStream
\* reads a frame for a pull, or when the messages are discarded.
WantsFrame == Mode = "socket" \/ pull \/ ready # "open" \/ Bug = "no_backpressure"

\* "When a WebSocket message has been received": no message when the ready
\* state is not OPEN. After the stop of the holder, the ready state is not
\* OPEN.
Deliver ==
    /\ IF ready = "open" \/ Bug = "message_after_close"
       THEN /\ events' = Append(events, "message")
            /\ queued' = IF Mode = "stream" THEN queued + 1 ELSE queued
            /\ pull' = FALSE
       ELSE UNCHANGED <<events, queued, pull>>
    /\ UNCHANGED <<ready, phase, out, sentClose, receivedClose, failed, timer, buffered,
                   wasClean, pong, unanswered>>

\* An automatic pong, until the client sent its close frame. When the writer
\* has a pong, the ping waits for the notice of that pong.
Pong ==
    /\ IF sentClose /\ Bug # "pong_after_close"
       THEN UNCHANGED <<out, pong, unanswered>>
       ELSE IF pong = "none" \/ Bug = "pong_each_ping"
       THEN /\ out' = Append(out, "pong")
            /\ pong' = "sent"
            /\ unanswered' = TRUE
       ELSE /\ pong' = "next"
            /\ unanswered' = TRUE
            /\ UNCHANGED out
    /\ UNCHANGED <<ready, phase, sentClose, receivedClose, failed, timer, buffered,
                   events, wasClean, pull, queued>>

\* The close frame of the server: the client sends its close frame back
\* when it did not send one, then waits for the server to close the TCP
\* connection, with a timer.
CloseFrame ==
    /\ receivedClose' = TRUE
    /\ Closing
    /\ out' = IF sentClose /\ Bug # "echo_after_close" THEN out ELSE Append(out, "close")
    /\ sentClose' = TRUE
    /\ timer' = IF Bug = "no_linger_timer" THEN timer ELSE "linger"
    /\ UNCHANGED <<phase, failed, buffered, events, wasClean, pull, queued, pong,
                   unanswered>>

\* The steps "fail the WebSocket connection": a close frame when the client
\* sent none, then the notice. The engine closes the connection at the
\* notice, or at the end of the timer.
Fail ==
    /\ out' = (IF sentClose THEN out ELSE Append(out, "close")) \o <<"flush">>
    /\ failed' = TRUE
    /\ sentClose' = TRUE
    /\ Closing
    /\ timer' = "flush"
    /\ UNCHANGED <<phase, receivedClose, buffered, events, wasClean, pull, queued, pong,
                   unanswered>>

\* The close of the TCP connection. After the two close frames, the close
\* is clean.
Lost ==
    /\ IF receivedClose /\ sentClose /\ Bug # "unclean_after_handshake"
       THEN Closed(TRUE, FALSE)
       ELSE Closed(FALSE, failed)
    /\ UNCHANGED <<sentClose, receivedClose, failed, pull, queued, pong, unanswered>>

\* The engine reads the next frame. After the close frame of the server, or
\* after a failure, the frames go: the engine reads only to see the close
\* of the TCP connection. The server can close its side directly after its
\* close frame, and a read of "eof" closes the socket: thus the engine reads
\* only after the writer sent the close frame of the client.
ReadFrame ==
    /\ phase = "open" /\ wire # <<>>
    /\ ~receivedClose \/ Count(out, "close") = 0 \/ Bug = "read_before_reply"
    /\ receivedClose \/ failed \/ WantsFrame
    /\ wire' = Tail(wire)
    /\ LET f == Head(wire) IN
       IF f = "eof" THEN Lost
       ELSE IF receivedClose \/ failed
       THEN UNCHANGED <<ready, phase, out, sentClose, receivedClose, failed, timer,
                        buffered, events, wasClean, pull, queued, pong, unanswered>>
       ELSE IF f = "msg" THEN Deliver
       ELSE IF f = "ping" THEN Pong
       ELSE IF f = "close" THEN CloseFrame
       ELSE Fail
    /\ UNCHANGED <<answer, frames, inbox, sent, sends, flushDone, holderAlive,
                   holderDown, closeCalled, pongDone>>

\* The writer sends the next frame. A message leaves bufferedAmount. After a
\* pong, the writer sends the notice of the pong to the engine.
WriterStep ==
    /\ out # <<>>
    /\ out' = Tail(out)
    /\ IF Head(out) = "flush"
       THEN /\ flushDone' = TRUE
            /\ UNCHANGED <<sent, buffered>>
       ELSE /\ sent' = Append(sent, Head(out))
            /\ buffered' = IF Head(out) = "msg" THEN buffered - 1 ELSE buffered
            /\ UNCHANGED flushDone
    /\ IF Head(out) = "pong"
       THEN /\ pongDone' = TRUE
            /\ unanswered' = (pong = "next" \/ Count(Tail(out), "pong") > 0)
       ELSE UNCHANGED <<pongDone, unanswered>>
    /\ UNCHANGED <<ready, phase, answer, wire, frames, inbox, sends, sentClose,
                   receivedClose, failed, timer, holderAlive, holderDown, events,
                   wasClean, closeCalled, pull, queued, pong>>

\* The notice of the pong: the pong of the last ping that waits goes to the
\* writer, unless the client sent its close frame.
HandlePongDone ==
    /\ pongDone /\ Running
    /\ pongDone' = FALSE
    /\ IF pong = "next" /\ ~sentClose /\ Bug # "drop_next_pong"
       THEN /\ out' = Append(out, "pong")
            /\ pong' = "sent"
       ELSE /\ pong' = "none"
            /\ UNCHANGED out
    /\ UNCHANGED <<ready, phase, answer, wire, frames, inbox, sent, sends, buffered,
                   sentClose, receivedClose, failed, timer, flushDone, holderAlive,
                   holderDown, events, wasClean, closeCalled, pull, queued, unanswered>>

\* The notice of the writer after the close frame of a failure.
HandleFlush ==
    /\ flushDone /\ Running
    /\ flushDone' = FALSE
    /\ Closed(FALSE, TRUE)
    /\ UNCHANGED <<answer, wire, frames, inbox, sent, sends, sentClose, receivedClose,
                   failed, holderAlive, holderDown, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

\* The end of the timer: after the two close frames the close is clean.
TimerFires ==
    /\ phase = "open" /\ timer # "none"
    /\ IF timer = "linger" THEN Closed(TRUE, FALSE) ELSE Closed(FALSE, failed)
    /\ UNCHANGED <<answer, wire, frames, inbox, sent, sends, sentClose, receivedClose,
                   failed, flushDone, holderAlive, holderDown, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

\* The engine gets the stop of the holder: during the connect, it stops;
\* else it starts the closing handshake, when it did not send its close
\* frame.
HandleHolderDown ==
    /\ ~holderAlive /\ ~holderDown /\ Running /\ Bug # "holder_ignored"
    /\ holderDown' = TRUE
    /\ IF phase = "connecting"
       THEN /\ ready' = "closed"
            /\ phase' = "stopped"
            /\ timer' = "none"
            /\ out' = <<>>
            /\ UNCHANGED sentClose
       ELSE IF sentClose
       THEN UNCHANGED <<ready, phase, timer, out, sentClose>>
       ELSE StartClosing
    /\ UNCHANGED <<answer, wire, frames, inbox, sent, sends, buffered, receivedClose,
                   failed, flushDone, holderAlive, events, wasClean, closeCalled,
                   pull, queued>>
    /\ UNCHANGED pongVars

-----------------------------------------------------------------------------
\* The steps of the server

ServerAnswer(a) ==
    /\ answer = "none"
    /\ answer' = a
    /\ UNCHANGED <<ready, phase, wire, frames, inbox, out, sent, sends, buffered,
                   sentClose, receivedClose, failed, timer, flushDone, holderAlive,
                   holderDown, events, wasClean, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

\* A frame, or the close of the TCP connection (no frame after it).
ServerSends(f) ==
    /\ answer = "accept"
    /\ Count(wire, "eof") = 0
    /\ f = "eof" \/ frames < MaxFrames
    /\ wire' = Append(wire, f)
    /\ frames' = IF f = "eof" THEN frames ELSE frames + 1
    /\ UNCHANGED <<ready, phase, answer, inbox, out, sent, sends, buffered, sentClose,
                   receivedClose, failed, timer, flushDone, holderAlive, holderDown,
                   events, wasClean, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

-----------------------------------------------------------------------------
\* The steps of the other processes

\* close/3: a compare-exchange from CONNECTING or OPEN to CLOSING, then the
\* message. In the other states it has no effect.
CallClose ==
    /\ ready \in {"connecting", "open"}
    /\ ready' = "closing"
    /\ inbox' = Append(inbox, IF ready = "connecting" THEN "fail" ELSE "close")
    /\ closeCalled' = TRUE
    /\ UNCHANGED <<phase, answer, wire, frames, out, sent, sends, buffered, sentClose,
                   receivedClose, failed, timer, flushDone, holderAlive, holderDown,
                   events, wasClean, pull, queued>>
    /\ UNCHANGED pongVars

\* send/2: an error in the state CONNECTING. Else the bytes go to
\* bufferedAmount, and the message goes to the engine only in the state
\* OPEN.
CallSend ==
    /\ ready # "connecting" /\ sends < MaxSends
    /\ sends' = sends + 1
    /\ buffered' = buffered + 1
    /\ inbox' = IF ready = "open" THEN Append(inbox, "send") ELSE inbox
    /\ UNCHANGED <<ready, phase, answer, wire, frames, out, sent, sentClose,
                   receivedClose, failed, timer, flushDone, holderAlive, holderDown,
                   events, wasClean, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

\* Mode "stream": a read of the readable stream. Then its queue has space,
\* and it pulls, unless it closed.
ReaderRead ==
    /\ Mode = "stream" /\ queued > 0
    /\ queued' = queued - 1
    /\ pull' = Running
    /\ UNCHANGED <<ready, phase, answer, wire, frames, inbox, out, sent, sends,
                   buffered, sentClose, receivedClose, failed, timer, flushDone,
                   holderAlive, holderDown, events, wasClean, closeCalled>>
    /\ UNCHANGED pongVars

\* A process with no handle sends a send with no cells. One such message
\* waits at most.
ForgeSend ==
    /\ Forge /\ Count(inbox, "forged") = 0
    /\ inbox' = Append(inbox, "forged")
    /\ UNCHANGED <<ready, phase, answer, wire, frames, out, sent, sends, buffered,
                   sentClose, receivedClose, failed, timer, flushDone, holderAlive,
                   holderDown, events, wasClean, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

HolderStops ==
    /\ holderAlive
    /\ holderAlive' = FALSE
    /\ UNCHANGED <<ready, phase, answer, wire, frames, inbox, out, sent, sends,
                   buffered, sentClose, receivedClose, failed, timer, flushDone,
                   holderDown, events, wasClean, closeCalled, pull, queued>>
    /\ UNCHANGED pongVars

Next ==
    \/ Opened \/ Refused \/ HandleInbox \/ ReadFrame \/ WriterStep
    \/ HandleFlush \/ HandlePongDone \/ TimerFires \/ HandleHolderDown
    \/ \E a \in {"accept", "refuse"} : ServerAnswer(a)
    \/ \E f \in {"msg", "ping", "close", "bad", "eof"} : ServerSends(f)
    \/ CallClose \/ CallSend \/ ReaderRead \/ HolderStops \/ ForgeSend
    \/ UNCHANGED vars

\* The engine and the writer do each step that they can do. The server and
\* the other processes can stop.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Opened) /\ WF_vars(Refused) /\ WF_vars(HandleInbox)
    /\ WF_vars(ReadFrame) /\ WF_vars(WriterStep) /\ WF_vars(HandleFlush)
    /\ WF_vars(HandlePongDone) /\ WF_vars(TimerFires) /\ WF_vars(HandleHolderDown)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ ready \in {"connecting", "open", "closing", "closed"}
    /\ phase \in {"connecting", "open", "stopped"}
    /\ answer \in {"none", "accept", "refuse"}
    /\ timer \in {"none", "closing", "linger", "flush"}
    /\ buffered \in 0..MaxSends
    /\ queued \in 0..(MaxFrames + 1)
    /\ pong \in {"none", "sent", "next"}
    /\ pongDone \in BOOLEAN
    /\ unanswered \in BOOLEAN

\* The ready state agrees with the engine.
ReadyState ==
    /\ phase = "stopped" => ready = "closed"
    /\ ready = "open" => (phase = "open" /\ ~sentClose /\ ~receivedClose)
    /\ phase = "connecting" => ready \in {"connecting", "closing"}

\* At most one event close, and no event after it. The event open comes
\* first, a message comes after it, and the event error comes just before
\* the event close.
EventOrder ==
    \A i \in 1..Len(events) :
        /\ events[i] = "open" => i = 1
        /\ events[i] = "message" => events[1] = "open"
        /\ events[i] = "error" => (i < Len(events) /\ events[i + 1] = "close")
        /\ events[i] = "close" => i = Len(events)

\* A connection that failed, or that did not open, fires the event error
\* before the event close; a different close does not.
ErrorOnFailure == Has("close") => (Has("error") <=> (failed \/ ~Has("open")))

\* The close is clean only after the two close frames.
CleanClose == Has("close") => (wasClean <=> (sentClose /\ receivedClose /\ ~failed))

\* The client sends one close frame at most, and no frame after it.
OneCloseFrame == Count(sent \o out, "close") <= 1

NoFrameAfterClose ==
    LET s == sent \o out IN
    \A i \in 1..Len(s) : \A j \in 1..Len(s) :
        (i < j /\ s[i] = "close") => s[j] \notin {"msg", "pong"}

\* bufferedAmount counts the bytes of each send/2 that did not leave the
\* writer, also after the close.
BufferedCount == buffered = sends - Count(sent, "msg")

\* Each message frame of the client comes from a call of send/2.
NoForgedFrame == Count(sent \o out, "msg") <= sends

\* Mode "stream": the queue of the readable has one chunk at most.
QueueBound == queued <= 1

\* The writer has one pong at most: the pings of the server do not fill it.
OnePong == Count(out, "pong") <= 1

\* A message only in the state OPEN.
NoMessageAfterOpen ==
    [][Len(events') > Len(events) /\ events'[Len(events')] = "message"
       => ready = "open"]_vars

\* No event open after a close/3 that changed the ready state.
NoOpenAfterClose ==
    [][closeCalled /\ Len(events') > Len(events) => events'[Len(events) + 1] # "open"]_vars

\* The client answers the close frame of the server before it sees the end of
\* the TCP connection.
ReplyBeforeEnd ==
    [][receivedClose /\ Running /\ phase' = "stopped" /\ wire' # wire
       => Count(sent, "close") = 1]_vars

\* The closing handshake ends: the timers close a connection that the
\* server does not close.
CloseEnds == ready = "closing" ~> ready = "closed"

\* The stop of the holder stops the process.
HolderStopEnds == ~holderAlive ~> ~Running

\* The writer sends a pong after the last ping that the engine read, unless
\* the client sent its close frame, or the process stopped.
PingAnswered == unanswered ~> (~unanswered \/ sentClose \/ ~Running)
=============================================================================
