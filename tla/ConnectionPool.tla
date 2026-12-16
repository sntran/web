--------------------------- MODULE ConnectionPool ---------------------------
(* The pool of the HTTP connections of one origin: see                    *)
(* Web.Dispatcher.HTTP.Pool.                                               *)
(*                                                                          *)
(* A process of a request asks for a connection. The pool gives an idle     *)
(* connection, or a slot: the process then opens a new connection itself.   *)
(* When the pool has no free connection and no free slot, the process waits *)
(* in a queue. At the end of its response, the process gives back its       *)
(* connection, or only its slot when its connection closed. The pool gives  *)
(* each connection and slot that comes back to the first process in the     *)
(* queue. A process that waits can stop its wait, and a process can stop at *)
(* each time: the pool monitors it. The server can close an idle            *)
(* connection.                                                              *)
(*                                                                          *)
(* The pool starts at the first request of the origin. An idle connection   *)
(* closes after the idle time. A pool with no connection in use and no      *)
(* process that waits stops after the idle time, and closes its idle        *)
(* connections. A process that sent its request to the pool before the     *)
(* stop gets the stop from its monitor: it asks again, and the next request *)
(* starts a new pool. The module has no time: a timer can end at each step. *)
(*                                                                          *)
(* The module shows that the pool never has more than Size connections and  *)
(* slots, that its slots are the slots of the processes, that a process     *)
(* waits only when all of them are in use, that each process that waits     *)
(* gets a connection or a slot, and that each request to a pool that stops  *)
(* gets an answer, not a failure.                                           *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Procs,   \* the processes of the requests
    Size,    \* the number of connections and slots of the origin
    Bug      \* "none", or the name of a rule to remove

VARIABLES
    pool,    \* "up" while the process of the pool runs, else "down"
    idle,    \* the number of idle connections in the pool
    slots,   \* the processes that have a connection or a slot, for the pool
    queue,   \* the processes that wait, in their sequence
    holder   \* for each process: "none", "asking" (its request is in the
             \* mailbox of the pool), "waiting", "conn", "slot", or "failed"

vars == <<pool, idle, slots, queue, holder>>

Init ==
    /\ pool = "down"
    /\ idle = 0
    /\ slots = {}
    /\ queue = <<>>
    /\ holder = [p \in Procs |-> "none"]

Borrowers == {p \in Procs : holder[p] \in {"conn", "slot"}}

Waiting == {p \in Procs : holder[p] = "waiting"}

InQueue(p) == \E i \in 1..Len(queue) : queue[i] = p

Without(p) == SelectSeq(queue, LAMBDA q : q # p)

\* The pool answers the request of a process: an idle connection, else a
\* slot, else the process waits.
Grant(p) ==
    /\ IF idle > 0
       THEN /\ idle' = idle - 1
            /\ slots' = slots \cup {p}
            /\ holder' = [holder EXCEPT ![p] = "conn"]
            /\ UNCHANGED queue
       ELSE IF Cardinality(slots) < Size \/ Bug = "no_limit"
       THEN /\ slots' = slots \cup {p}
            /\ holder' = [holder EXCEPT ![p] = "slot"]
            /\ UNCHANGED <<idle, queue>>
       ELSE /\ queue' = Append(queue, p)
            /\ holder' = [holder EXCEPT ![p] = "waiting"]
            /\ UNCHANGED <<idle, slots>>

\* A process asks for a connection, and the pool answers at once. With no
\* pool, the process starts a new one.
Checkout(p) ==
    /\ holder[p] = "none"
    /\ pool' = "up"
    /\ Grant(p)

\* A process sends its request to the pool, and the pool did not get it
\* yet.
Ask(p) ==
    /\ holder[p] = "none"
    /\ pool = "up"
    /\ holder' = [holder EXCEPT ![p] = "asking"]
    /\ UNCHANGED <<pool, idle, slots, queue>>

\* The pool gets the request in its mailbox.
Receive(p) ==
    /\ holder[p] = "asking"
    /\ pool = "up"
    /\ Grant(p)
    /\ UNCHANGED pool

\* The pool stopped before it got the request: the process gets the stop
\* from its monitor, and asks again. The pool left the registry before it
\* stopped, thus the process starts a new pool, which answers. The fault
\* "down_fails" makes the request fail with the stop of the pool.
Retry(p) ==
    /\ holder[p] = "asking"
    /\ pool = "down"
    /\ IF Bug = "down_fails"
       THEN /\ holder' = [holder EXCEPT ![p] = "failed"]
            /\ UNCHANGED <<pool, idle, slots, queue>>
       ELSE /\ pool' = "up"
            /\ Grant(p)

\* The process gives back its connection. The first process of the queue
\* gets it, else it is idle.
Return(p) ==
    /\ holder[p] \in {"conn", "slot"}
    /\ UNCHANGED pool
    /\ IF queue # <<>> /\ Bug # "serve_ignored"
       THEN /\ slots' = (slots \ {p}) \cup {Head(queue)}
            /\ holder' = [holder EXCEPT ![p] = "none", ![Head(queue)] = "conn"]
            /\ queue' = Tail(queue)
            /\ UNCHANGED idle
       ELSE /\ slots' = slots \ {p}
            /\ holder' = [holder EXCEPT ![p] = "none"]
            /\ idle' = idle + 1
            /\ UNCHANGED queue

\* The slot of a process is free. The first process of the queue gets it.
FreeSlot(p, h) ==
    IF queue # <<>>
    THEN /\ slots' = (slots \ {p}) \cup {Head(queue)}
         /\ holder' = [h EXCEPT ![p] = "none", ![Head(queue)] = "slot"]
         /\ queue' = Tail(queue)
    ELSE /\ slots' = slots \ {p}
         /\ holder' = [h EXCEPT ![p] = "none"]
         /\ UNCHANGED queue

\* The connection of the process closed: it gives back only its slot.
Release(p) ==
    /\ holder[p] \in {"conn", "slot"}
    /\ FreeSlot(p, holder)
    /\ UNCHANGED <<pool, idle>>

\* A process that waits stops its wait, for example at an abort.
Cancel(p) ==
    /\ holder[p] = "waiting"
    /\ queue' = Without(p)
    /\ holder' = [holder EXCEPT ![p] = "none"]
    /\ UNCHANGED <<pool, idle, slots>>

\* A process stops with no message. Its socket closes with it, and the pool
\* gets the stop from its monitor. A new process can take the name later.
Stop(p) ==
    /\ holder[p] \in {"waiting", "conn", "slot"}
    /\ UNCHANGED pool
    /\ IF holder[p] = "waiting"
       THEN /\ queue' = Without(p)
            /\ holder' = [holder EXCEPT ![p] = "none"]
            /\ UNCHANGED <<idle, slots>>
       ELSE IF Bug = "no_down_cleanup"
       THEN /\ holder' = [holder EXCEPT ![p] = "none"]
            /\ UNCHANGED <<idle, slots, queue>>
       ELSE /\ FreeSlot(p, holder)
            /\ UNCHANGED idle

\* The server closes an idle connection. The pool sees it and removes it.
ServerClose ==
    /\ idle > 0
    /\ idle' = idle - 1
    /\ UNCHANGED <<pool, slots, queue, holder>>

\* The idle time of an idle connection ends: the pool closes it. The fault
\* "no_idle_stop" is the pool of a version before: its idle connections
\* and its process stay with no limit of time.
IdleClose ==
    /\ Bug # "no_idle_stop"
    /\ idle > 0
    /\ idle' = idle - 1
    /\ UNCHANGED <<pool, slots, queue, holder>>

\* The pool had no connection in use and no process that waited for the
\* idle time: it closes its idle connections, and stops. The pool does not
\* know the requests in its mailbox. The fault "stop_in_use" stops a pool
\* that has connections in use or processes that wait.
PoolStop ==
    /\ Bug # "no_idle_stop"
    /\ pool = "up"
    /\ (slots = {} /\ queue = <<>>) \/ Bug = "stop_in_use"
    /\ pool' = "down"
    /\ idle' = 0
    /\ slots' = {}
    /\ queue' = <<>>
    /\ UNCHANGED holder

Next ==
    \/ \E p \in Procs :
        Checkout(p) \/ Ask(p) \/ Receive(p) \/ Retry(p)
            \/ Return(p) \/ Release(p) \/ Cancel(p) \/ Stop(p)
    \/ ServerClose \/ IdleClose \/ PoolStop

\* Each process that has a connection or a slot gives it back some time,
\* each request in the mailbox of the pool gets an answer some time, and
\* the timers end some time.
Fairness ==
    /\ \A p \in Procs : WF_vars(Return(p) \/ Release(p)) /\ WF_vars(Receive(p) \/ Retry(p))
    /\ WF_vars(PoolStop)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ pool \in {"up", "down"}
    /\ idle \in 0..Cardinality(Procs)
    /\ slots \subseteq Procs
    /\ holder \in [Procs -> {"none", "asking", "waiting", "conn", "slot", "failed"}]

\* The pool never has more connections and slots than its size.
SlotsBounded == idle + Cardinality(slots) <= Size

\* The slots of the pool are the slots that the processes have: a process
\* that stopped gave its slot back.
SlotsMatch == slots = Borrowers

\* The queue has each process that waits, one time.
QueueMatch ==
    /\ {queue[i] : i \in 1..Len(queue)} = Waiting
    /\ Len(queue) = Cardinality(Waiting)

\* A process waits only when no connection and no slot is free.
WaitOnlyWhenFull == queue # <<>> => (idle = 0 /\ Cardinality(slots) = Size)

\* A pool that stopped has no connection and no slot.
StoppedEmpty == pool = "down" => (idle = 0 /\ slots = {} /\ queue = <<>>)

\* A request does not fail for the stop of a pool.
NoFailure == \A p \in Procs : holder[p] # "failed"

\* Each process that waits gets a connection or a slot, or stops its wait.
WaitersServed == \A p \in Procs : (holder[p] = "waiting") ~> (holder[p] # "waiting")

\* Each request in the mailbox of the pool gets an answer.
AsksAnswered == \A p \in Procs : (holder[p] = "asking") ~> (holder[p] \in {"waiting", "conn", "slot"})

\* A pool with no connection in use and no process that waits stops, with
\* its idle connections, or gets a request.
UnusedPoolStops ==
    (pool = "up" /\ slots = {} /\ queue = <<>>)
        ~> (pool = "down" \/ slots # {} \/ queue # <<>>)
=============================================================================
