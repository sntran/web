------------------------------ MODULE EventLoop ------------------------------
(* The tasks of the events of an engine (the process of a Web.WebSocket or *)
(* of a Web.EventSource) and the event loop of its global object: see      *)
(* Web.Internal.EventLoop.                                                 *)
(*                                                                          *)
(* A script of the host makes the object. The script is the task that the  *)
(* host runs now: it adds a listener, and then it ends. The network gives  *)
(* events to the engine, and the engine queues a task for each event. A    *)
(* task that the engine queues outside a task of the event loop sends the  *)
(* message "task" (message 1). The event loop runs one task at a time: it  *)
(* sends "run" (message 2), the engine runs the first task, and it answers *)
(* "done" (message 3) with the number of the tasks that it queued during   *)
(* the task. The event loop monitors the engine during a task: "down" is   *)
(* the message of the monitor.                                             *)
(*                                                                          *)
(* The holder of the object, the event loop, and the engine can stop at    *)
(* each time. The engine monitors the holder and the event loop: after the *)
(* stop of one of them, the tasks of the engine end with no event, and the *)
(* engine stops.                                                           *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one *)
(* rule of the design.                                                     *)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxEvents,  \* the number of events that the network can give
    Bug         \* "none", or the name of a rule to remove

Events == 1..MaxEvents

VARIABLES
    script,     \* TRUE while the script that made the object runs
    listen,     \* TRUE after the script added its listener
    produced,   \* the number of events that the network gave to the engine
    decoded,    \* the number of events for which the engine queued a task
    queue,      \* the tasks of the engine: the numbers of their events
    engine_up,  \* TRUE while the engine runs
    seen,       \* TRUE after the engine saw the stop of the holder or of
                \* the event loop
    gone,       \* the events whose tasks ended with no event
    to_loop,    \* the messages to the event loop, in their sequence
    runs,       \* the number of the messages "run" on their way
    known,      \* the tasks that the event loop knows and did not run
    busy,       \* the number of the tasks that the event loop runs now
    loop_up,    \* TRUE while the event loop runs
    holder_up,  \* TRUE while the holder runs
    delivered,  \* the events that the listener got, in their sequence
    missed,     \* the events that fired before the script added the listener
    late        \* TRUE after an event fired after the engine saw a stop

vars == <<script, listen, produced, decoded, queue, engine_up, seen, gone,
          to_loop, runs, known, busy, loop_up, holder_up, delivered, missed,
          late>>

engine_vars == <<queue, engine_up, seen, gone>>
loop_vars == <<to_loop, runs, known, busy>>
event_vars == <<delivered, missed, late>>

Range(s) == {s[i] : i \in 1..Len(s)}

Message(type, count) == [type |-> type, count |-> count]

Init ==
    /\ script = TRUE /\ listen = FALSE
    /\ produced = 0 /\ decoded = 0
    /\ queue = <<>> /\ engine_up = TRUE /\ seen = FALSE /\ gone = {}
    /\ to_loop = <<>> /\ runs = 0 /\ known = 0 /\ busy = 0
    /\ loop_up = TRUE /\ holder_up = TRUE
    /\ delivered = <<>> /\ missed = {} /\ late = FALSE

\* The steps "fire an event" for event n.
Fire(n) ==
    /\ delivered' = IF listen THEN Append(delivered, n) ELSE delivered
    /\ missed' = IF listen THEN missed ELSE missed \cup {n}
    /\ late' = (late \/ seen)

-----------------------------------------------------------------------------
\* The script, the holder, and the network

AddListener ==
    /\ script /\ ~listen
    /\ listen' = TRUE
    /\ UNCHANGED <<script, produced, decoded, holder_up, loop_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED loop_vars /\ UNCHANGED event_vars

ScriptEnd ==
    /\ script /\ listen
    /\ script' = FALSE
    /\ UNCHANGED <<listen, produced, decoded, holder_up, loop_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED loop_vars /\ UNCHANGED event_vars

HolderStop ==
    /\ holder_up
    /\ holder_up' = FALSE
    /\ UNCHANGED <<script, listen, produced, decoded, loop_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED loop_vars /\ UNCHANGED event_vars

\* The network gives the next event to the engine, for example the bytes of
\* a frame.
Produce ==
    /\ engine_up /\ produced < MaxEvents
    /\ produced' = produced + 1
    /\ UNCHANGED <<script, listen, decoded, holder_up, loop_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED loop_vars /\ UNCHANGED event_vars

-----------------------------------------------------------------------------
\* The engine

\* The engine queues the task of the next event, outside a task: message 1.
\* After it saw a stop, the task runs at once with no event.
Decode ==
    /\ engine_up /\ decoded < produced
    /\ decoded' = decoded + 1
    /\ IF seen /\ Bug # "holder_ignored"
       THEN /\ gone' = gone \cup {decoded + 1}
            /\ UNCHANGED <<queue, to_loop>> /\ UNCHANGED event_vars
       ELSE IF Bug = "fire_at_once"
       THEN /\ Fire(decoded + 1)
            /\ UNCHANGED <<queue, to_loop, gone>>
       ELSE /\ queue' = Append(queue, decoded + 1)
            /\ to_loop' = Append(to_loop, Message("task", 1))
            /\ UNCHANGED gone /\ UNCHANGED event_vars
    /\ UNCHANGED <<script, listen, produced, engine_up, seen, runs, known, busy,
                   loop_up, holder_up>>

\* The engine gets message 2: it runs its first task, and queues the tasks
\* of d events during the task. Message 3 has their number. After a stop,
\* no task waits: message 3 comes with no event.
EngineRun(d) ==
    /\ engine_up /\ runs > 0
    /\ runs' = runs - 1
    /\ IF queue = <<>>
       THEN /\ d = 0
            /\ to_loop' = Append(to_loop, Message("done", 0))
            /\ UNCHANGED <<decoded, queue>> /\ UNCHANGED event_vars
       ELSE LET last == Len(queue)
                n == IF Bug = "lifo" THEN queue[last] ELSE Head(queue)
                rest == IF Bug = "lifo" THEN SubSeq(queue, 1, last - 1) ELSE Tail(queue)
                new == [i \in 1..d |-> decoded + i]
            IN /\ d \in 0..(produced - decoded)
               /\ Fire(n)
               /\ decoded' = decoded + d
               /\ queue' = rest \o new
               /\ to_loop' = Append(to_loop,
                                    Message("done", IF Bug = "no_count" THEN 0 ELSE d))
    /\ UNCHANGED <<script, listen, produced, engine_up, seen, gone, known, busy,
                   loop_up, holder_up>>

\* The engine sees the stop of the holder, or of the event loop: the tasks
\* that wait end with no event.
EngineSees ==
    /\ engine_up /\ ~seen
    /\ (~holder_up \/ (~loop_up /\ Bug # "no_loop_monitor"))
    /\ seen' = TRUE
    /\ IF Bug = "holder_ignored"
       THEN UNCHANGED <<queue, gone>>
       ELSE /\ gone' = gone \cup Range(queue)
            /\ queue' = <<>>
    /\ UNCHANGED <<script, listen, produced, decoded, engine_up, loop_up,
                   holder_up>>
    /\ UNCHANGED loop_vars /\ UNCHANGED event_vars

\* The engine stops: after a stop that it saw (at once, or after the closing
\* handshake of a socket), or for a different cause, for example a close of
\* the object. Its tasks end with no event.
EngineStop ==
    /\ engine_up
    /\ (~seen \/ Bug # "keeps_running")
    /\ engine_up' = FALSE
    /\ gone' = gone \cup Range(queue)
    /\ queue' = <<>>
    /\ UNCHANGED <<script, listen, produced, decoded, seen, loop_up, holder_up>>
    /\ UNCHANGED loop_vars /\ UNCHANGED event_vars

\* Message 2 comes to an engine that stopped: the monitor of the event loop
\* gives "down".
RunAfterStop ==
    /\ ~engine_up /\ runs > 0
    /\ runs' = runs - 1
    /\ to_loop' = IF Bug = "no_monitor" THEN to_loop ELSE Append(to_loop, Message("down", 0))
    /\ UNCHANGED <<script, listen, produced, decoded, known, busy, loop_up,
                   holder_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED event_vars

-----------------------------------------------------------------------------
\* The event loop

\* The event loop gets the next message. A stopped event loop gets none.
LoopReceive ==
    /\ loop_up /\ to_loop # <<>>
    /\ to_loop' = Tail(to_loop)
    /\ known' = known + Head(to_loop).count
    /\ busy' = IF Head(to_loop).type = "task" THEN busy ELSE busy - 1
    /\ UNCHANGED <<script, listen, produced, decoded, runs, loop_up, holder_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED event_vars

\* The event loop runs a task of the engine after the script, and after the
\* task before: message 2.
LoopRun ==
    /\ loop_up /\ ~script /\ known > 0
    /\ (busy = 0 \/ (Bug = "two_runs" /\ busy < 2))
    /\ known' = known - 1
    /\ busy' = busy + 1
    /\ runs' = runs + 1
    /\ UNCHANGED <<script, listen, produced, decoded, to_loop, loop_up, holder_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED event_vars

LoopStop ==
    /\ loop_up
    /\ loop_up' = FALSE
    /\ UNCHANGED <<script, listen, produced, decoded, holder_up>>
    /\ UNCHANGED engine_vars /\ UNCHANGED loop_vars /\ UNCHANGED event_vars

Next ==
    \/ AddListener \/ ScriptEnd \/ HolderStop \/ Produce
    \/ Decode \/ \E d \in 0..MaxEvents : EngineRun(d) \/ EngineSees \/ EngineStop
    \/ RunAfterStop
    \/ LoopReceive \/ LoopRun \/ LoopStop
    \/ UNCHANGED vars

\* The processes do their work. The network, the holder, the event loop, and
\* a close of the object stop or give events, or do not. An engine that saw
\* a stop stops.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(AddListener) /\ WF_vars(ScriptEnd) /\ WF_vars(Decode)
    /\ WF_vars(\E d \in 0..MaxEvents : EngineRun(d)) /\ WF_vars(EngineSees)
    /\ WF_vars(seen /\ EngineStop) /\ WF_vars(RunAfterStop)
    /\ WF_vars(LoopReceive) /\ WF_vars(LoopRun)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ script \in BOOLEAN /\ listen \in BOOLEAN
    /\ produced \in 0..MaxEvents /\ decoded \in 0..produced
    /\ Len(queue) <= MaxEvents /\ Range(queue) \subseteq Events
    /\ engine_up \in BOOLEAN /\ seen \in BOOLEAN /\ gone \subseteq Events
    /\ Len(to_loop) <= 2 * MaxEvents + 2
    /\ runs \in 0..2 /\ known \in 0..MaxEvents /\ busy \in 0..2
    /\ loop_up \in BOOLEAN /\ holder_up \in BOOLEAN
    /\ missed \subseteq Events /\ late \in BOOLEAN

\* No event fires before the script that made the object added its
\* listener.
ListenerGetsEvents == missed = {}

\* The events fire in the sequence in which the network gave them.
InOrder ==
    \A i \in 1..Len(delivered) : \A j \in 1..Len(delivered) :
        i < j => delivered[i] < delivered[j]

\* The event loop runs one task at a time.
OneRun == busy <= 1

RECURSIVE Pending(_)
Pending(s) == IF s = <<>> THEN 0 ELSE Head(s).count + Pending(Tail(s))

\* Each task that waits in the engine is known to the event loop, or is on
\* its way to it in a message: thus the event loop runs it.
Balance ==
    (engine_up /\ ~seen /\ loop_up) => Len(queue) = known + runs + Pending(to_loop)

\* No event fires after the engine saw the stop of the holder or of the
\* event loop.
NoEventAfterStop == ~late

\* The task of each event ends: its event fires, or it ends with no event.
TasksEnd ==
    \A n \in Events : n \in Range(queue) ~> (n \in Range(delivered) \/ n \in gone)

\* A task of the event loop ends, also when the engine stopped.
LoopNotStuck == busy > 0 ~> (busy = 0 \/ ~loop_up)

\* After the stop of the holder or of the event loop, the engine stops.
EngineEnds == (~holder_up \/ ~loop_up) ~> ~engine_up
=============================================================================
