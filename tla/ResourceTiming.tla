---------------------------- MODULE ResourceTiming ----------------------------
(* The resource timing buffer of one global object of Web.Performance, the *)
(* fetches of that global object, one observer of type "resource", and the *)
(* callback process.                                                        *)
(*                                                                          *)
(* A fetch starts in the process of the global object, but the process of  *)
(* the request makes its entry, at the end of the body. That process gives *)
(* the entry to the timeline server in a call, and waits for the reply.    *)
(* Then the reader of the body gets the end. Thus a read of the global      *)
(* object after the end of a body sees the work of the server for its      *)
(* entry.                                                                   *)
(*                                                                          *)
(* The server does "queue a PerformanceEntry" (the observer buffer gets a  *)
(* copy, and the observer task is queued), and "add a                       *)
(* PerformanceResourceTiming entry": the entry goes to the buffer (the     *)
(* rows of the table) when the buffer has space and no buffer full event   *)
(* is pending. Else it goes to the secondary buffer, the dropped entries   *)
(* count of "resource" goes up, and the flag "resource timing buffer full  *)
(* event pending" goes up. When the flag goes up, the server queues the     *)
(* task "fire a buffer full event".                                          *)
(*                                                                          *)
(* The tasks of the observer and the buffer full tasks are tasks of the    *)
(* performance timeline task source: the callback process runs them one at *)
(* a time, in their sequence. The buffer full task is a loop. Each round    *)
(* starts with a call of the server ("begin"): an empty secondary buffer   *)
(* ends the task and sets the flag down in the same step. Else the server   *)
(* gives "number of excess entries before" and "can add resource timing     *)
(* entry". When the buffer has no space, the event                          *)
(* resourcetimingbufferfull fires: its listeners run in the callback       *)
(* process, with the global object, and can clear the buffer or change the *)
(* size limit. Then a second call ("copy") copies the oldest entries of    *)
(* the secondary buffer to the buffer while it has space. When the excess   *)
(* entries did not become fewer, the secondary buffer goes away, and the   *)
(* flag goes down: the task ends. Else the loop continues.                 *)
(*                                                                          *)
(* The process of the global object and the listeners clear the buffer and *)
(* change the size limit with calls of the server, at any time.            *)
(*                                                                          *)
(* The server stops with the global object. The entries go away with it. A *)
(* call of a server that stopped returns at once.                          *)
(*                                                                          *)
(* The fetches end one after the other, in the sequence of their numbers:  *)
(* thus entry r is the r-th entry that the server gets. The order of two    *)
(* entries is not a part of the design.                                    *)
(*                                                                          *)
(* The global object of this model has a listener and an observer. With   *)
(* no listener, and with no task that waits or runs, the server does the   *)
(* buffer full task in the step that adds the entry: the event has no      *)
(* listener, thus the entry goes away. That is one order of the steps of    *)
(* this model, in which the task runs before each other step.              *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Requests,   \* the number of fetches of the global object
    InitLimit,  \* the size limit at the start
    MaxLimit,   \* the largest size limit that a call sets
    MaxCalls,   \* the largest number of calls of clear and of the size
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    alive,      \* TRUE while the global object and its server run
    made,       \* the number of fetches whose body ended: entries 1 to
                \* made
    inCall,     \* TRUE while the process of the last fetch waits for the
                \* reply of the server: its reader did not get the end
    wire,       \* the entries that a process of a request sent with no
                \* wait. The design has none
    arrived,    \* the number of entries that the server got
    buffer,     \* the resource timing buffer: the rows of the table
    secondary,  \* the resource timing secondary buffer
    limit,      \* the resource timing buffer size limit
    pending,    \* the flag "resource timing buffer full event pending"
    dropped,    \* the dropped entries count of the type "resource"
    gone,       \* the entries that a buffer full task dropped
    tasks,      \* the tasks that wait for the callback process: "observer"
                \* or "full"
    phase,      \* the buffer full task: "idle" (no task runs), "begin",
                \* "event" (the listeners run), or "copy"
    before,     \* "number of excess entries before"
    obsBuffer,  \* the observer buffer
    obsQueued,  \* the flag "performance observer task queued"
    observed,   \* the entries that the callback of the observer got
    requires,   \* the flag "requires dropped entries" of the observer
    count,      \* the dropped entries count that the first callback got,
                \* or Requests + 1 before that callback
    calls,      \* the number of calls of clear and of the size
    spaceEvent  \* TRUE when an event fired while the buffer had space

vars == <<alive, made, inCall, wire, arrived, buffer, secondary, limit, pending, dropped, gone,
          tasks, phase, before, obsBuffer, obsQueued, observed, requires, count, calls,
          spaceEvent>>

Range(s) == {s[i] : i \in 1..Len(s)}
Min(a, b) == IF a < b THEN a ELSE b

Init ==
    /\ alive = TRUE
    /\ made = 0
    /\ inCall = FALSE
    /\ wire = <<>>
    /\ arrived = 0
    /\ buffer = <<>>
    /\ secondary = <<>>
    /\ limit = InitLimit
    /\ pending = FALSE
    /\ dropped = 0
    /\ gone = {}
    /\ tasks = <<>>
    /\ phase = "idle"
    /\ before = 0
    /\ obsBuffer = <<>>
    /\ obsQueued = FALSE
    /\ observed = {}
    /\ requires = TRUE
    /\ count = Requests + 1
    /\ calls = 0
    /\ spaceEvent = FALSE

-----------------------------------------------------------------------------
\* The server gets an entry

\* The entry goes to the buffer. With the Bug "no_pending_check", it goes
\* to the buffer when the buffer has space, also while an event is pending.
ToBuffer == Len(buffer) < limit /\ (~pending \/ Bug = "no_pending_check")

\* The steps "should add entry" are true: the observer gets each entry.
\* With the Bug "observe_only_buffered", only an entry that goes to the
\* buffer.
Observes == Bug # "observe_only_buffered" \/ ToBuffer

\* "queue a PerformanceEntry", then "add a PerformanceResourceTiming
\* entry". With the Bug "fire_each_entry", each entry of the secondary
\* buffer queues a buffer full task. With the Bug "no_count", the dropped
\* entries count does not change.
Accept(r) ==
    /\ arrived' = arrived + 1
    /\ obsBuffer' = IF Observes THEN Append(obsBuffer, r) ELSE obsBuffer
    /\ obsQueued' = (obsQueued \/ Observes)
    /\ LET observerTask == IF Observes /\ ~obsQueued THEN <<"observer">> ELSE <<>>
           fullTask == IF ~ToBuffer /\ (~pending \/ Bug = "fire_each_entry")
                       THEN <<"full">> ELSE <<>>
       IN  tasks' = tasks \o observerTask \o fullTask
    /\ IF ToBuffer
       THEN /\ buffer' = Append(buffer, r)
            /\ UNCHANGED <<secondary, pending, dropped>>
       ELSE /\ secondary' = Append(secondary, r)
            /\ pending' = TRUE
            /\ dropped' = IF Bug = "no_count" THEN dropped ELSE dropped + 1
            /\ UNCHANGED buffer

ServerVars == <<arrived, buffer, secondary, pending, dropped, tasks, obsBuffer, obsQueued>>

Others == <<alive, made, limit, gone, phase, before, observed, requires, count, calls, spaceEvent>>

-----------------------------------------------------------------------------
\* The process of a request

\* The end of the body of the next fetch: the process gives the entry to
\* the server, and waits for the reply. Then the reader gets the end. With
\* the Bug "cast_add", the process sends the entry, and the reader gets the
\* end at once.
EndBody ==
    /\ made < Requests /\ ~inCall
    /\ made' = made + 1
    /\ IF Bug = "cast_add"
       THEN /\ wire' = Append(wire, made + 1)
            /\ UNCHANGED inCall
       ELSE /\ inCall' = TRUE
            /\ UNCHANGED wire
    /\ UNCHANGED <<ServerVars, alive, limit, gone, phase, before, observed, requires, count,
                   calls, spaceEvent>>

\* The server takes the call, and replies. A call of a server that stopped
\* returns. With the Bug "call_waits_dead", it waits.
ServerCall ==
    /\ inCall
    /\ alive \/ Bug # "call_waits_dead"
    /\ inCall' = FALSE
    /\ IF alive THEN Accept(made) ELSE UNCHANGED ServerVars
    /\ UNCHANGED <<wire, Others>>

\* The server takes an entry that a process sent.
ServerCast ==
    /\ wire # <<>>
    /\ wire' = Tail(wire)
    /\ IF alive THEN Accept(Head(wire)) ELSE UNCHANGED ServerVars
    /\ UNCHANGED <<inCall, Others>>

-----------------------------------------------------------------------------
\* The calls of the global object, and of the listeners

\* clearResourceTimings().
Clear ==
    /\ alive /\ calls < MaxCalls
    /\ calls' = calls + 1
    /\ buffer' = <<>>
    /\ UNCHANGED <<made, inCall, wire, arrived, secondary, pending, dropped, tasks, obsBuffer, obsQueued,
                   alive, limit, gone, phase, before, observed, requires, count, spaceEvent>>

\* setResourceTimingBufferSize(n).
SetLimit(n) ==
    /\ alive /\ calls < MaxCalls
    /\ calls' = calls + 1
    /\ limit' = n
    /\ UNCHANGED <<made, inCall, wire, ServerVars, alive, gone, phase, before, observed, requires, count,
                   spaceEvent>>

\* The global object stops: the server and the table go away, and the
\* callback process drops its task.
Stop ==
    /\ alive
    /\ alive' = FALSE
    /\ buffer' = <<>>
    /\ secondary' = <<>>
    /\ pending' = FALSE
    /\ tasks' = <<>>
    /\ phase' = "idle"
    /\ obsBuffer' = <<>>
    /\ before' = 0
    /\ UNCHANGED <<made, inCall, wire, arrived, limit, dropped, gone, obsQueued, observed,
                   requires, count, calls, spaceEvent>>

-----------------------------------------------------------------------------
\* The callback process

\* The callback process starts the next task. The task of the observer is
\* one step: its callback gets the observer buffer, and the first callback
\* gets the dropped entries count.
StartTask ==
    /\ alive /\ phase = "idle" /\ tasks # <<>>
    /\ tasks' = Tail(tasks)
    /\ IF Head(tasks) = "observer"
       THEN /\ obsQueued' = FALSE
            /\ obsBuffer' = <<>>
            /\ observed' = observed \cup Range(obsBuffer)
            /\ IF obsBuffer # <<>> /\ requires
               THEN /\ requires' = FALSE
                    /\ count' = dropped
               ELSE UNCHANGED <<requires, count>>
            /\ UNCHANGED phase
       ELSE /\ phase' = "begin"
            /\ UNCHANGED <<obsQueued, obsBuffer, observed, requires, count>>
    /\ UNCHANGED <<made, inCall, wire, arrived, buffer, secondary, pending, dropped, alive, limit, gone,
                   before, calls, spaceEvent>>

\* The call "begin" of a round of the loop. With the Bug "event_with_space",
\* the event fires also when the buffer has space.
Begin ==
    /\ alive /\ phase = "begin"
    /\ IF secondary = <<>>
       THEN /\ pending' = FALSE
            /\ phase' = "idle"
            /\ UNCHANGED <<before, spaceEvent>>
       ELSE /\ before' = Len(secondary)
            /\ LET canAdd == Len(buffer) < limit
               IN  IF canAdd /\ Bug # "event_with_space"
                   THEN /\ phase' = "copy"
                        /\ UNCHANGED spaceEvent
                   ELSE /\ phase' = "event"
                        /\ spaceEvent' = (spaceEvent \/ canAdd)
            /\ UNCHANGED pending
    /\ UNCHANGED <<made, inCall, wire, arrived, buffer, secondary, dropped, tasks, obsBuffer, obsQueued,
                   alive, limit, gone, observed, requires, count, calls>>

\* The listeners of the event return. A listener can do the calls Clear
\* and SetLimit before.
ListenersReturn ==
    /\ alive /\ phase = "event"
    /\ phase' = "copy"
    /\ UNCHANGED <<made, inCall, wire, ServerVars, alive, limit, gone, before, observed, requires, count,
                   calls, spaceEvent>>

\* The call "copy": "copy secondary buffer", then the comparison of the
\* excess entries. With the Bug "keep_secondary", the task ends with the
\* secondary buffer and the flag as they are, as the text of the Standard
\* says ("abort these steps"). With the Bug "no_loop", the task ends after
\* one round.
Copy ==
    /\ alive /\ phase = "copy"
    /\ LET space == IF limit > Len(buffer) THEN limit - Len(buffer) ELSE 0
           n == Min(Len(secondary), space)
           rest == SubSeq(secondary, n + 1, Len(secondary))
       IN  /\ buffer' = buffer \o SubSeq(secondary, 1, n)
           /\ IF before <= Len(rest)
              THEN IF Bug = "keep_secondary"
                   THEN /\ secondary' = rest
                        /\ phase' = "idle"
                        /\ before' = 0
                        /\ UNCHANGED <<pending, gone>>
                   ELSE /\ secondary' = <<>>
                        /\ gone' = gone \cup Range(rest)
                        /\ pending' = FALSE
                        /\ phase' = "idle"
                        /\ before' = 0
              ELSE IF Bug = "no_loop"
                   THEN /\ secondary' = rest
                        /\ pending' = FALSE
                        /\ phase' = "idle"
                        /\ before' = 0
                        /\ UNCHANGED gone
                   ELSE /\ secondary' = rest
                        /\ phase' = "begin"
                        /\ UNCHANGED <<pending, gone, before>>
    /\ UNCHANGED <<made, inCall, wire, arrived, dropped, tasks, obsBuffer, obsQueued, alive, limit,
                   observed, requires, count, calls, spaceEvent>>

-----------------------------------------------------------------------------

Next ==
    \/ EndBody \/ ServerCall \/ ServerCast \/ Clear \/ \E n \in 0..MaxLimit : SetLimit(n)
    \/ Stop \/ StartTask \/ Begin \/ ListenersReturn \/ Copy
    \* The system can stay as it is: no step is necessary.
    \/ UNCHANGED vars

Fairness ==
    /\ WF_vars(ServerCall) /\ WF_vars(ServerCast) /\ WF_vars(StartTask) /\ WF_vars(Begin)
    /\ WF_vars(ListenersReturn) /\ WF_vars(Copy)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ alive \in BOOLEAN /\ pending \in BOOLEAN /\ obsQueued \in BOOLEAN
    /\ requires \in BOOLEAN /\ spaceEvent \in BOOLEAN
    /\ made \in 0..Requests /\ inCall \in BOOLEAN /\ arrived \in 0..Requests
    /\ limit \in 0..MaxLimit
    /\ phase \in {"idle", "begin", "event", "copy"}
    /\ dropped \in 0..Requests
    /\ calls \in 0..MaxCalls

\* The server has the entry of each fetch whose reader got the end of the
\* body: a read of the global object after that end sees the result.
ReadAfterEnd == alive => arrived >= made - (IF inCall THEN 1 ELSE 0)

\* The buffer has its entries in the sequence of their arrival.
Ordered == \A i \in 1..Len(buffer) : \A j \in 1..Len(buffer) : i < j => buffer[i] < buffer[j]

\* An entry waits in the secondary buffer only while the flag is up: a
\* buffer full task then comes for it.
SecondaryHasFlag == secondary # <<>> => pending

\* At most one buffer full task waits or runs.
IsFull(t) == t = "full"
OneFullTask == Len(SelectSeq(tasks, IsFull)) + (IF phase = "idle" THEN 0 ELSE 1) <= 1

\* The event fires only when the buffer has no space.
EventOnlyWhenFull == ~spaceEvent

\* The observer gets each entry, also an entry of the secondary buffer.
ObserverGetsEach == alive => \A r \in 1..arrived : r \in observed \cup Range(obsBuffer)

\* Each entry that the secondary buffer dropped is in the dropped entries
\* count, and the first callback gets the count of its time.
CountCoversDrops == dropped >= Cardinality(gone) /\ (count <= Requests => count <= dropped)

\* The secondary buffer empties again, and the flag goes down.
Settles == []<>(secondary = <<>> /\ ~pending)

\* The process of each request ends: also when the global object stopped.
RequestsEnd == inCall ~> ~inCall
=============================================================================
