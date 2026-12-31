--------------------------- MODULE WebSocketServer ---------------------------
(* A WebSocket that a handler accepted: the handler gave Web.WebSocket or   *)
(* Web.WebSocketStream as its response. The HTTP server does the frames.    *)
(* These processes do the work:                                              *)
(*                                                                           *)
(*   C - the process of the connection. It runs the callbacks of            *)
(*       Web.Internal.WebSocket.Server. With the server Cowboy, a different *)
(*       process runs the plug: see WebSocketUpgrade.tla;                   *)
(*   E - the engine of the socket (Web.Internal.WebSocket);                 *)
(*   H - the process of the handler. It is the holder of the socket: when  *)
(*       it stops, E fires no more events. H waits for the stop of E.       *)
(*                                                                           *)
(* The client sends messages (the numbers 1, 2, ... in the sequence wire),  *)
(* then its close frame (Close), or its connection ends (Eof), or it gives  *)
(* no more bytes (silent). The server gives C the next message of the wire  *)
(* only when no callback runs: c = "loop". The messages wait in the queue   *)
(* of C until E asks for them. With more than Soft messages, the callback   *)
(* waits (c = "wait"), and the client gets backpressure.                    *)
(*                                                                           *)
(* C can send a message of the handler only with the return of a callback,  *)
(* and after each return the server can give one more message. Thus a wait  *)
(* holds the messages of the handler (the variable held). It returns when   *)
(* it holds messages and E took a message, when it holds more than one      *)
(* message, or after a time. With more than Hard messages, only a read of   *)
(* E ends the wait, or its time, which closes the connection.               *)
(*                                                                           *)
(* The code of the handler (app) reads a message, or it writes one and      *)
(* waits until the write is complete. With Reads = FALSE, it reads nothing. *)
(*                                                                           *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                       *)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxMessages,  \* the largest number of messages of the client
    MaxWrites,    \* the largest number of writes of the handler
    Soft,         \* the messages in the queue that do not stop the reads
    Hard,         \* the messages in the queue that need a read of E
    Reads,        \* FALSE: the handler reads no message
    Kill,         \* TRUE: a different process can stop H
    Bug           \* "none", or the name of a rule to remove

VARIABLES
    client,       \* the client: "open", "closed", "gone", or "silent"
    msgs,         \* the number of messages that the client sent
    wire,         \* what the server did not read from the connection
    c,            \* C: "plug" (the server did not do the upgrade yet), "loop",
                  \* "wait", "closing" (it sent its close frame), "next" (the
                  \* upgrade failed, and C continues with a different
                  \* request), or "stopped"
    clean,        \* TRUE when C stopped after the close frame of the client
    queue,        \* the queue of C
    wanted,       \* TRUE when E asked C for a message
    held,         \* the messages of the handler that the wait of C holds
    late,         \* TRUE when a write waits for the return of the wait
    toC,          \* the messages of E to C
    toE,          \* the messages of C to E: pairs of a kind and messages
    e,            \* E: "connecting", "open", "closing", or "stopped"
    asked,        \* TRUE while E waits for a message of C
    got,          \* the messages that the handler got
    complete,     \* TRUE when E knows the close frame of an open client
    events,       \* the events of the socket: "open", "error", "close"
    app,          \* the handler: "idle", "reading", or "writing"
    writes,       \* the number of writes
    h,            \* H: "wait", or "stopped"
    killed        \* TRUE when a different process stopped H

vars == <<client, msgs, wire, c, clean, queue, wanted, held, late, toC, toE, e,
          asked, got, complete, events, app, writes, h, killed>>

clientVars == <<client, msgs>>
cVars == <<c, clean, queue, wanted, held, late>>
eVars == <<e, asked, got, complete, events>>
appVars == <<app, writes>>
hVars == <<h, killed>>

Close == 0
Eof == MaxMessages + 1

Init ==
    /\ client = "open"
    /\ msgs = 0
    /\ wire = <<>>
    /\ c = "plug"
    /\ clean = FALSE
    /\ queue = <<>>
    /\ wanted = FALSE
    /\ held = 0
    /\ late = FALSE
    /\ toC = <<>>
    /\ toE = <<>>
    /\ e = "connecting"
    /\ asked = FALSE
    /\ got = <<>>
    /\ complete = FALSE
    /\ events = <<>>
    /\ app = "idle"
    /\ writes = 0
    /\ h = "wait"
    /\ killed = FALSE

Has(event) == Len(SelectSeq(events, LAMBDA x : x = event)) > 0

\* The states of C that end the exchange with the handler.
Ended == {"next", "stopped"}

-----------------------------------------------------------------------------
\* The client

ClientSends ==
    /\ client = "open"
    /\ c \notin {"plug", "next"}
    /\ msgs < MaxMessages
    /\ msgs' = msgs + 1
    /\ wire' = Append(wire, msgs + 1)
    /\ UNCHANGED <<client, cVars, toC, toE, eVars, appVars, hVars>>

\* The client starts the closing handshake, or answers the close frame of C.
ClientCloses ==
    /\ client = "open"
    /\ c \notin {"plug", "next"}
    /\ client' = "closed"
    /\ wire' = Append(wire, Close)
    /\ UNCHANGED <<msgs, cVars, toC, toE, eVars, appVars, hVars>>

\* The connection ends with no close frame.
ClientGone ==
    /\ client = "open"
    /\ client' = "gone"
    /\ wire' = Append(wire, Eof)
    /\ UNCHANGED <<msgs, cVars, toC, toE, eVars, appVars, hVars>>

\* The client gives no more bytes, for example after a loss of its network.
ClientSilent ==
    /\ client = "open"
    /\ client' = "silent"
    /\ UNCHANGED <<msgs, wire, cVars, toC, toE, eVars, appVars, hVars>>

-----------------------------------------------------------------------------
\* C, the process of the connection

\* The server sent the response 101.
Upgrade ==
    /\ c = "plug"
    /\ c' = "loop"
    /\ toE' = Append(toE, <<"open", <<>>>>)
    /\ UNCHANGED <<clientVars, wire, clean, queue, wanted, held, late, toC, eVars, appVars,
                   hVars>>

\* The server cannot do the upgrade. C tells E: C does not stop, thus E does
\* not see it.
UpgradeFails ==
    /\ c = "plug"
    /\ c' = "next"
    /\ toE' = IF Bug = "no_failed" THEN toE ELSE Append(toE, <<"failed", <<>>>>)
    /\ UNCHANGED <<clientVars, wire, clean, queue, wanted, held, late, toC, eVars, appVars,
                   hVars>>

\* C stops with the end of the connection. E gets the messages that wait.
StopC(kind) ==
    /\ c' = "stopped"
    /\ toE' = Append(toE, <<kind, IF Bug = "drop_queue" THEN <<>> ELSE queue>>)
    /\ UNCHANGED <<clean, queue, wanted, held, late>>

\* The callback handle_in/2 gets a message.
TakeMessage(message) ==
    LET all == Append(queue, message) IN
    /\ IF wanted
       THEN /\ toE' = Append(toE, <<"message", <<Head(all)>>>>)
            /\ queue' = Tail(all)
            /\ wanted' = FALSE
       ELSE /\ queue' = all
            /\ UNCHANGED <<toE, wanted>>
    /\ c' = IF Len(queue') > Soft /\ Bug /= "no_wait" THEN "wait" ELSE "loop"
    /\ UNCHANGED <<clean, held, late>>

ServerReads ==
    /\ c = "loop"
    /\ wire /= <<>>
    /\ wire' = Tail(wire)
    /\ CASE Head(wire) = Close -> StopC("remote")
         [] Head(wire) = Eof -> StopC("lost")
         [] OTHER -> TakeMessage(Head(wire))
    /\ UNCHANGED <<clientVars, toC, eVars, appVars, hVars>>

\* After its close frame, the server ignores the messages, and waits for the
\* close frame of the client.
ServerReadsClosing ==
    /\ c = "closing"
    /\ wire /= <<>>
    /\ wire' = Tail(wire)
    /\ c' = IF Head(wire) \in {Close, Eof} THEN "stopped" ELSE c
    /\ clean' = (Head(wire) = Close)
    /\ UNCHANGED <<clientVars, queue, wanted, held, late, toC, toE, eVars, appVars, hVars>>

\* The time for the close frame of the client. The time of E is shorter.
ClosingTimeC ==
    /\ c = "closing"
    /\ e = "stopped"
    /\ c' = "stopped"
    /\ UNCHANGED <<clientVars, wire, clean, queue, wanted, held, late, toC, toE, eVars,
                   appVars, hVars>>

\* The server closes a connection that gives no bytes, also no pong.
IdleTime ==
    /\ c = "loop"
    /\ client = "silent"
    /\ wire = <<>>
    /\ StopC("lost")
    /\ UNCHANGED <<clientVars, wire, toC, eVars, appVars, hVars>>

\* A write is complete: the handler continues.
WriteDone == app' = "idle" /\ UNCHANGED writes

\* C takes a message of E in its loop.
LoopTakes ==
    /\ c = "loop"
    /\ toC /= <<>>
    /\ toC' = Tail(toC)
    /\ CASE Head(toC) = "read" ->
              /\ IF queue = <<>>
                 THEN wanted' = TRUE /\ UNCHANGED <<queue, toE>>
                 ELSE /\ toE' = Append(toE, <<"message", <<Head(queue)>>>>)
                      /\ queue' = Tail(queue)
                      /\ UNCHANGED wanted
              /\ UNCHANGED <<c, appVars>>
         [] Head(toC) = "write" ->
              /\ WriteDone
              /\ UNCHANGED <<c, queue, wanted, toE>>
         [] OTHER ->
              /\ c' = "closing"
              /\ UNCHANGED <<queue, wanted, toE, appVars>>
    /\ UNCHANGED <<clientVars, wire, clean, held, late, eVars, hVars>>

\* The wait returns: the messages that it held go to the client.
Return ==
    /\ c' = "loop"
    /\ held' = 0
    /\ late' = FALSE

\* The wait of handle_in/2 takes a read of E.
WaitTakesRead ==
    /\ c = "wait"
    /\ toC /= <<>>
    /\ Head(toC) = "read"
    /\ toC' = Tail(toC)
    /\ toE' = Append(toE, <<"message", <<Head(queue)>>>>)
    /\ queue' = Tail(queue)
    /\ IF held > 0 \/ Len(queue') <= Soft
       THEN /\ Return
            /\ IF late THEN WriteDone ELSE UNCHANGED appVars
       ELSE UNCHANGED <<c, held, late, appVars>>
    /\ UNCHANGED <<clientVars, wire, clean, wanted, eVars, hVars>>

\* The wait takes a write of the handler. The first message that it holds is
\* complete at once: a handler that waits for its write can then read.
WaitTakesWrite ==
    /\ c = "wait"
    /\ toC /= <<>>
    /\ Head(toC) = "write"
    /\ toC' = Tail(toC)
    /\ IF Bug = "return_each_write" \/ (held > 0 /\ Len(queue) <= Hard)
       THEN Return /\ WriteDone
       ELSE /\ held' = held + 1
            /\ IF held = 0
               THEN WriteDone /\ UNCHANGED late
               ELSE late' = TRUE /\ UNCHANGED appVars
            /\ UNCHANGED c
    /\ UNCHANGED <<clientVars, wire, clean, queue, wanted, toE, eVars, hVars>>

WaitTakesClose ==
    /\ c = "wait"
    /\ toC /= <<>>
    /\ Head(toC) = "close"
    /\ toC' = Tail(toC)
    /\ c' = "closing"
    /\ UNCHANGED <<clientVars, wire, clean, queue, wanted, held, late, toE, eVars, appVars,
                   hVars>>

\* The time of the wait. The queue is full: C closes the connection. Else
\* the server can read the connection again, and see that the client is gone.
WaitTime ==
    /\ c = "wait"
    /\ Bug /= "wait_has_no_time"
    /\ IF Len(queue) > Hard
       THEN /\ c' = "closing"
            /\ queue' = <<>>
            /\ toE' = Append(toE, <<"local", <<>>>>)
            /\ UNCHANGED <<held, late, appVars>>
       ELSE /\ Return
            /\ IF late THEN WriteDone ELSE UNCHANGED appVars
            /\ UNCHANGED <<queue, toE>>
    /\ UNCHANGED <<clientVars, wire, clean, wanted, toC, eVars, hVars>>

\* C monitors E.
EngineDown ==
    /\ c \in {"loop", "wait"}
    /\ e = "stopped"
    /\ Bug /= "no_monitor"
    /\ c' = "closing"
    /\ UNCHANGED <<clientVars, wire, clean, queue, wanted, held, late, toC, toE, eVars,
                   appVars, hVars>>

-----------------------------------------------------------------------------
\* E, the engine

\* E stops with the event close, when its holder runs.
StopE(failed) ==
    /\ e' = "stopped"
    /\ events' = IF h = "stopped" THEN events
                 ELSE events \o (IF failed THEN <<"error", "close">> ELSE <<"close">>)

\* E gives messages to the handler only in the state OPEN.
Deliver(messages) ==
    IF e = "open" /\ messages /= <<>>
    THEN /\ got' = got \o messages
         /\ app' = IF app = "reading" THEN "idle" ELSE app
    ELSE UNCHANGED <<got, app>>

EngineTakes ==
    /\ e /= "stopped"
    /\ toE /= <<>>
    /\ toE' = Tail(toE)
    /\ LET kind == Head(toE)[1]
           messages == Head(toE)[2]
       IN CASE kind = "open" ->
                 /\ e' = IF e = "connecting" THEN "open" ELSE e
                 /\ events' = IF h = "stopped" THEN events ELSE Append(events, "open")
                 /\ UNCHANGED <<asked, got, complete, app>>
            [] kind = "failed" ->
                 /\ StopE(TRUE)
                 /\ UNCHANGED <<asked, got, complete, app>>
            [] kind = "message" ->
                 /\ asked' = FALSE
                 /\ Deliver(messages)
                 /\ UNCHANGED <<e, complete, events>>
            [] kind = "remote" ->
                 /\ Deliver(messages)
                 /\ complete' = (e = "open")
                 /\ e' = "closing"
                 /\ UNCHANGED <<asked, events>>
            [] kind = "lost" ->
                 /\ Deliver(messages)
                 /\ UNCHANGED <<e, asked, complete, events>>
            [] OTHER ->
                 /\ e' = "closing"
                 /\ UNCHANGED <<asked, got, complete, events, app>>
    /\ UNCHANGED <<clientVars, wire, cVars, toC, writes, hVars>>

\* E asks for a message when the handler reads. After the state OPEN, the
\* messages have no effect.
EngineReads ==
    /\ e \in {"open", "closing"}
    /\ ~asked
    /\ app = "reading" \/ e = "closing"
    /\ c \notin Ended
    /\ asked' = TRUE
    /\ toC' = Append(toC, "read")
    /\ UNCHANGED <<clientVars, wire, cVars, toE, e, got, complete, events, appVars, hVars>>

\* E monitors C: the notice comes after the messages of C.
ConnectionDown ==
    /\ e /= "stopped"
    /\ c = "stopped"
    /\ toE = <<>>
    /\ StopE(FALSE)
    /\ UNCHANGED <<clientVars, wire, cVars, toC, toE, asked, got, complete, appVars, hVars>>

\* close/3 of the handler.
HandlerCloses ==
    /\ e = "open"
    /\ h = "wait"
    /\ e' = "closing"
    /\ toC' = Append(toC, "close")
    /\ UNCHANGED <<clientVars, wire, cVars, toE, asked, got, complete, events, appVars, hVars>>

\* The time for the end of the closing handshake.
ClosingTimeE ==
    /\ e = "closing"
    /\ StopE(FALSE)
    /\ UNCHANGED <<clientVars, wire, cVars, toC, toE, asked, got, complete, appVars, hVars>>

\* The holder stopped before E.
HolderDown ==
    /\ h = "stopped"
    /\ e \in {"connecting", "open"}
    /\ e' = IF e = "connecting" THEN "stopped" ELSE "closing"
    /\ toC' = IF e = "open" THEN Append(toC, "close") ELSE toC
    /\ UNCHANGED <<clientVars, wire, cVars, toE, asked, got, complete, events, appVars, hVars>>

-----------------------------------------------------------------------------
\* The handler, and its process H

HandlerReads ==
    /\ Reads
    /\ app = "idle"
    /\ e = "open"
    /\ app' = "reading"
    /\ UNCHANGED <<clientVars, wire, cVars, toC, toE, eVars, writes, hVars>>

HandlerWrites ==
    /\ app = "idle"
    /\ e = "open"
    /\ writes < MaxWrites
    /\ app' = "writing"
    /\ writes' = writes + 1
    /\ toC' = Append(toC, "write")
    /\ UNCHANGED <<clientVars, wire, cVars, toE, eVars, hVars>>

\* A write ends with the stop of E.
WriteEndsWithEngine ==
    /\ app = "writing"
    /\ e = "stopped"
    /\ WriteDone
    /\ UNCHANGED <<clientVars, wire, cVars, toC, toE, eVars, hVars>>

\* H waits for the stop of E, and for the end of the exchange.
HolderEnds ==
    /\ h = "wait"
    /\ \/ e = "stopped"
       \/ Bug = "holder_leaves" /\ c \in Ended
    /\ c \notin {"plug", "loop", "wait"}
    /\ h' = "stopped"
    /\ UNCHANGED <<clientVars, wire, cVars, toC, toE, eVars, appVars, killed>>

HolderKilled ==
    /\ Kill
    /\ h = "wait"
    /\ h' = "stopped"
    /\ killed' = TRUE
    /\ UNCHANGED <<clientVars, wire, cVars, toC, toE, eVars, appVars>>

-----------------------------------------------------------------------------

Finished == c \in Ended /\ e = "stopped" /\ h = "stopped"

Done == Finished /\ UNCHANGED vars

Next ==
    \/ ClientSends \/ ClientCloses \/ ClientGone \/ ClientSilent
    \/ Upgrade \/ UpgradeFails \/ ServerReads \/ ServerReadsClosing \/ ClosingTimeC
    \/ IdleTime \/ LoopTakes \/ WaitTakesRead \/ WaitTakesWrite \/ WaitTakesClose
    \/ WaitTime \/ EngineDown
    \/ EngineTakes \/ EngineReads \/ ConnectionDown \/ HandlerCloses \/ ClosingTimeE
    \/ HolderDown
    \/ HandlerReads \/ HandlerWrites \/ WriteEndsWithEngine \/ HolderEnds \/ HolderKilled
    \/ Done

\* The steps of the library and of the server occur when they stay possible.
\* The steps of the client, of the handler, and of a failure can never occur.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Upgrade \/ UpgradeFails)
    /\ WF_vars(ServerReads) /\ WF_vars(ServerReadsClosing) /\ WF_vars(ClosingTimeC)
    /\ WF_vars(IdleTime) /\ WF_vars(LoopTakes) /\ WF_vars(WaitTakesRead)
    /\ WF_vars(WaitTakesWrite) /\ WF_vars(WaitTakesClose) /\ WF_vars(WaitTime)
    /\ WF_vars(EngineDown) /\ WF_vars(EngineTakes) /\ WF_vars(EngineReads)
    /\ WF_vars(ConnectionDown) /\ WF_vars(ClosingTimeE) /\ WF_vars(HolderDown)
    /\ WF_vars(WriteEndsWithEngine) /\ WF_vars(HolderEnds)

-----------------------------------------------------------------------------
\* The properties

TypeOK ==
    /\ client \in {"open", "closed", "gone", "silent"}
    /\ msgs \in 0..MaxMessages
    /\ c \in {"plug", "loop", "wait", "closing", "next", "stopped"}
    /\ clean \in BOOLEAN
    /\ wanted \in BOOLEAN
    /\ held \in 0..MaxWrites
    /\ late \in BOOLEAN
    /\ e \in {"connecting", "open", "closing", "stopped"}
    /\ asked \in BOOLEAN
    /\ complete \in BOOLEAN
    /\ app \in {"idle", "reading", "writing"}
    /\ writes \in 0..MaxWrites
    /\ h \in {"wait", "stopped"}
    /\ killed \in BOOLEAN

\* The handler gets the messages in their sequence, each one time.
InOrder == \A i \in 1..Len(got) : got[i] = i

\* The handler gets each message that the client sent before its close frame,
\* when the handler did not close the socket.
NoLoss == complete => Len(got) = msgs

\* The memory of the queue has a limit.
QueueBound == Len(queue) <= Hard + 1

\* One event close, after the event open, and the last one.
EventOrder ==
    events \in {<<>>, <<"open">>, <<"error", "close">>, <<"open", "close">>}

\* The listeners get the event close, unless a process stopped H.
CloseEvent == (e = "stopped" /\ ~killed) => Has("close")

\* A write of the handler ends.
WriteEnds == (app = "writing") ~> (app /= "writing")

\* When the client is not there any more, no process stays.
ClientEnds == (client /= "open") ~> Finished

\* A failure of the upgrade closes the socket.
FailedEnds == (c = "next") ~> Finished

\* The connection closes when E stopped, for example with the holder.
EngineEnds == (e = "stopped") ~> Finished

=============================================================================
