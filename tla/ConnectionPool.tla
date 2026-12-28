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
(* A process waits for the time limit of the setting :pool_timeout at most: *)
(* at the limit, it stops its wait, and its request fails. A process can   *)
(* keep its connection with no limit, for example for a server that sends   *)
(* its body slowly: the limit ends the wait also then. A grant of the pool  *)
(* that comes before the stop of the wait wins: the process uses the        *)
(* connection, or gives it back at the end of its request.                  *)
(*                                                                          *)
(* The pool can also stop with a failure, or with the application, at each  *)
(* time. Each process that waits, or whose request is in the mailbox of the *)
(* pool, gets the stop from its monitor, and its request fails. A process   *)
(* that has a connection or a slot keeps it, and gives it back to no pool   *)
(* (an orphan).                                                              *)
(*                                                                          *)
(* The module shows that the pool never has more than Size connections and  *)
(* slots, that its slots are the slots of the processes, that a process     *)
(* waits only when all of them are in use, that each wait ends (with a      *)
(* connection, a slot, the time limit, or the stop of the pool), also when  *)
(* the processes keep their connections, and that each request to a pool   *)
(* that stops at its idle time gets an answer, not a failure.               *)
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
    holder,  \* for each process: "none", "asking" (its request is in the
             \* mailbox of the pool), "waiting", "conn", "slot", "failed",
             \* "timedout" (its wait ended at the time limit), or "lost" (the
             \* pool stopped with a failure while it waited)
    orphans  \* the processes with a connection or a slot of a pool that
             \* stopped with a failure

vars == <<pool, idle, slots, queue, holder, orphans>>

Init ==
    /\ pool = "down"
    /\ idle = 0
    /\ slots = {}
    /\ queue = <<>>
    /\ holder = [p \in Procs |-> "none"]
    /\ orphans = {}

Borrowers == {p \in Procs : holder[p] \in {"conn", "slot"}}

\* A process that can start a new request.
Free(p) == holder[p] \in {"none", "timedout", "lost"}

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
    /\ Free(p)
    /\ pool' = "up"
    /\ Grant(p)
    /\ UNCHANGED orphans

\* A process sends its request to the pool, and the pool did not get it
\* yet.
Ask(p) ==
    /\ Free(p)
    /\ pool = "up"
    /\ holder' = [holder EXCEPT ![p] = "asking"]
    /\ UNCHANGED <<pool, idle, slots, queue, orphans>>

\* The pool gets the request in its mailbox.
Receive(p) ==
    /\ holder[p] = "asking"
    /\ pool = "up"
    /\ Grant(p)
    /\ UNCHANGED <<pool, orphans>>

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
    /\ UNCHANGED orphans

\* An orphan gives back its connection or its slot to no pool: its
\* connection closes.
Orphan(p) ==
    /\ p \in orphans
    /\ holder' = [holder EXCEPT ![p] = "none"]
    /\ orphans' = orphans \ {p}
    /\ UNCHANGED <<pool, idle, slots, queue>>

\* The process gives back its connection to its pool. The first process of
\* the queue gets it, else it is idle.
ReturnToPool(p) ==
    /\ UNCHANGED <<pool, orphans>>
    /\ IF queue # <<>> /\ Bug # "serve_ignored"
       THEN /\ slots' = (slots \ {p}) \cup {Head(queue)}
            /\ holder' = [holder EXCEPT ![p] = "none", ![Head(queue)] = "conn"]
            /\ queue' = Tail(queue)
            /\ UNCHANGED idle
       ELSE /\ slots' = slots \ {p}
            /\ holder' = [holder EXCEPT ![p] = "none"]
            /\ idle' = idle + 1
            /\ UNCHANGED queue

\* The process gives back its connection.
Return(p) ==
    /\ holder[p] \in {"conn", "slot"}
    /\ IF p \in orphans THEN Orphan(p) ELSE ReturnToPool(p)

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
    /\ IF p \in orphans
       THEN Orphan(p)
       ELSE /\ FreeSlot(p, holder)
            /\ UNCHANGED <<pool, idle, orphans>>

\* A process that waits stops its wait, for example at an abort.
Cancel(p) ==
    /\ holder[p] = "waiting"
    /\ queue' = Without(p)
    /\ holder' = [holder EXCEPT ![p] = "none"]
    /\ UNCHANGED <<pool, idle, slots, orphans>>

\* The time limit of the wait of a process ends: it stops its wait as at an
\* abort, and its request fails. With the Bug "no_wait_limit", the wait has
\* no time limit.
WaitTimeout(p) ==
    /\ Bug # "no_wait_limit"
    /\ holder[p] = "waiting"
    /\ queue' = Without(p)
    /\ holder' = [holder EXCEPT ![p] = "timedout"]
    /\ UNCHANGED <<pool, idle, slots, orphans>>

\* A process stops with no message. Its socket closes with it, and the pool
\* gets the stop from its monitor. A new process can take the name later.
Stop(p) ==
    /\ holder[p] \in {"waiting", "conn", "slot"}
    /\ IF p \in orphans
       THEN Orphan(p)
       ELSE /\ UNCHANGED <<pool, orphans>>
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
    /\ UNCHANGED <<pool, slots, queue, holder, orphans>>

\* The idle time of an idle connection ends: the pool closes it. The fault
\* "no_idle_stop" is the pool of a version before: its idle connections
\* and its process stay with no limit of time.
IdleClose ==
    /\ Bug # "no_idle_stop"
    /\ idle > 0
    /\ idle' = idle - 1
    /\ UNCHANGED <<pool, slots, queue, holder, orphans>>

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
    /\ UNCHANGED <<holder, orphans>>

\* The pool stops with a failure, or with the application. Its idle
\* connections close with it. Each process that waits, or whose request is
\* in its mailbox, gets the stop from its monitor: its request fails. Each
\* process with a connection or a slot keeps it, as an orphan. With the Bug
\* "crash_unwatched", the processes that wait do not see the stop.
PoolCrash ==
    /\ pool = "up"
    /\ pool' = "down"
    /\ idle' = 0
    /\ slots' = {}
    /\ queue' = <<>>
    /\ holder' = IF Bug = "crash_unwatched"
                 THEN holder
                 ELSE [p \in Procs |->
                         IF holder[p] \in {"asking", "waiting"} THEN "lost" ELSE holder[p]]
    /\ orphans' = orphans \cup Borrowers

Next ==
    \/ \E p \in Procs :
        Checkout(p) \/ Ask(p) \/ Receive(p) \/ Retry(p)
            \/ Return(p) \/ Release(p) \/ Cancel(p) \/ WaitTimeout(p) \/ Stop(p)
    \/ ServerClose \/ IdleClose \/ PoolStop \/ PoolCrash

\* Each request in the mailbox of the pool gets an answer some time, and
\* the timers end some time: the time limit of each wait, and the idle
\* time. A process does not have to give back its connection: a server can
\* keep a response for a long time.
Fairness ==
    /\ \A p \in Procs : WF_vars(Receive(p) \/ Retry(p)) /\ WF_vars(WaitTimeout(p))
    /\ WF_vars(PoolStop)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ pool \in {"up", "down"}
    /\ idle \in 0..Cardinality(Procs)
    /\ slots \subseteq Procs
    /\ holder \in [Procs -> {"none", "asking", "waiting", "conn", "slot", "failed", "timedout",
                             "lost"}]
    /\ orphans \subseteq Borrowers

\* The pool never has more connections and slots than its size.
SlotsBounded == idle + Cardinality(slots) <= Size

\* The slots of the pool are the slots that the processes have: a process
\* that stopped gave its slot back. An orphan has a slot of no pool.
SlotsMatch == slots = Borrowers \ orphans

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

\* Each wait ends: the process gets a connection or a slot, the time limit
\* ends the wait, the process stops its wait, or the pool stops. This is
\* true also when the processes keep their connections.
WaitersServed == \A p \in Procs : (holder[p] = "waiting") ~> (holder[p] # "waiting")

\* Each request in the mailbox of the pool gets an answer, or fails at a
\* failure of the pool.
AsksAnswered ==
    \A p \in Procs :
        (holder[p] = "asking") ~> (holder[p] \in {"waiting", "conn", "slot", "lost"})

\* A pool with no connection in use and no process that waits stops, with
\* its idle connections, or gets a request.
UnusedPoolStops ==
    (pool = "up" /\ slots = {} /\ queue = <<>>)
        ~> (pool = "down" \/ slots # {} \/ queue # <<>>)
=============================================================================
