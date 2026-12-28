------------------------- MODULE ResourceTimingBuffer -------------------------
(* The table of the resource timing buffer of one global object, and the   *)
(* processes that change it: see Web.Internal.ResourceTimingBuffer.         *)
(*                                                                          *)
(* The global object owns the table. Its row of the state has the          *)
(* generation, the count of free places, the size limit, the flag          *)
(* "resource timing buffer full event pending", the dropped entries count, *)
(* and the server of the global object, if there is one. The size is not   *)
(* in this model of the row: the model computes it from the free places    *)
(* and the base, as the code does.                                          *)
(*                                                                          *)
(* The process of a request takes a place in one step (an update_counter):  *)
(* it subtracts 1 from the free places, with -1 as the lowest value, and   *)
(* reads the generation and the server in the same step. With a place, it  *)
(* writes the row of its entry in a second step, and then the reader of    *)
(* its body gets the end. The row is "sent" when the server was there at   *)
(* the place: the process then sends the entry to the server, which        *)
(* queues it for the observers. Else the row is "taken". With no place,     *)
(* the process drops the entry when there was no server, else it sends the *)
(* entry to the server. The server adds such an entry to the buffer when it *)
(* can, else this model drops it: the steps of the secondary buffer are in *)
(* ResourceTiming.tla.                                                      *)
(*                                                                          *)
(* The global object clears the buffer, changes the size limit, starts the *)
(* server, and stops. The server sets the flag up and down, and gives the  *)
(* buffer to an observer at a buffered observe. The changes of the row of  *)
(* the state other than a place are a compare and swap of the full row:    *)
(* each is one step here. A stop removes the table, and a step of a        *)
(* process of a request on a table that is gone does nothing.               *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Integers, FiniteSets

CONSTANTS
    Requests,   \* the processes of the requests: 1 to Requests
    InitLimit,  \* the size limit at the start
    MaxLimit,   \* the largest size limit that a change sets
    MaxCalls,   \* the largest number of clears, changes of the limit, and
                \* changes of the flag
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    alive,      \* TRUE while the global object runs
    table,      \* TRUE while the table is there
    attached,   \* TRUE when the global object has a server
    gen,        \* the generation
    free,       \* the free places: -1 or more
    base,       \* the size when the free places are 0
    limit,      \* the size limit
    pending,    \* the flag "resource timing buffer full event pending"
    dropped,    \* the dropped entries count
    calls,      \* the number of clears, and of changes of the limit and
                \* of the flag
    pc,         \* the step of each process: "start", "checked", "placed",
                \* "full", or "done"
    placeGen,   \* the generation of the place of each process, or -1
    sawServer,  \* the server was there at the place of the process
    row,        \* the row of each entry: "none", "sent", or "taken"
    rowGen,     \* the generation of the row of each entry
    wire,       \* the message of each process to the server: "none",
                \* "queue", or "add"
    queued,     \* the number of times the server queued each entry for the
                \* observers
    got,        \* the number of times the observer got each entry
    registered, \* TRUE after the buffered observe of the observer
    ended,      \* the processes whose reader got the end of the body
    written,    \* the processes that wrote the row of their entry
    early,      \* the processes whose place, or drop, came before the
                \* server
    over        \* TRUE when a process took a place that was not free

vars == <<alive, table, attached, gen, free, base, limit, pending, dropped, calls, pc, placeGen,
          sawServer, row, rowGen, wire, queued, got, registered, ended, written, early, over>>

Procs == 1..Requests
Max(a, b) == IF a > b THEN a ELSE b

\* The resource timing buffer current size.
Size == base - Max(free, 0)

\* The free places and the base of a size, a limit, and a flag.
FreeOf(size, lim, flag) == IF flag THEN 0 ELSE Max(lim - size, 0)

Init ==
    /\ alive = TRUE
    /\ table = TRUE
    /\ attached = FALSE
    /\ gen = 0
    /\ free = InitLimit
    /\ base = InitLimit
    /\ limit = InitLimit
    /\ pending = FALSE
    /\ dropped = 0
    /\ calls = 0
    /\ pc = [p \in Procs |-> "start"]
    /\ placeGen = [p \in Procs |-> -1]
    /\ sawServer = [p \in Procs |-> FALSE]
    /\ row = [p \in Procs |-> "none"]
    /\ rowGen = [p \in Procs |-> 0]
    /\ wire = [p \in Procs |-> "none"]
    /\ queued = [p \in Procs |-> 0]
    /\ got = [p \in Procs |-> 0]
    /\ registered = FALSE
    /\ ended = {}
    /\ written = {}
    /\ early = {}
    /\ over = FALSE

Server == <<queued, got, registered>>
StateRow == <<gen, free, base, limit, pending, dropped>>

-----------------------------------------------------------------------------
\* The process of a request

\* The place, in one step. With the Bug "no_reserve", the process first
\* reads the free places, and takes the place in a later step. With the
\* Bug "end_before_write", the reader gets the end at the place, before
\* the row. With the Bug "late_server", the process reads the server in
\* the step of the row, not in the step of the place.
Reserve(p) ==
    /\ pc[p] = "start"
    /\ IF ~table
       THEN /\ pc' = [pc EXCEPT ![p] = "done"]
            /\ ended' = ended \cup {p}
            /\ UNCHANGED <<free, placeGen, sawServer, early, over>>
       ELSE IF free >= 1
       THEN IF Bug = "no_reserve"
            THEN /\ pc' = [pc EXCEPT ![p] = "checked"]
                 /\ UNCHANGED <<free, placeGen, sawServer, early, over, ended>>
            ELSE /\ free' = free - 1
                 /\ pc' = [pc EXCEPT ![p] = "placed"]
                 /\ placeGen' = [placeGen EXCEPT ![p] = gen]
                 /\ sawServer' = [sawServer EXCEPT ![p] = attached]
                 /\ early' = IF attached THEN early ELSE early \cup {p}
                 /\ over' = (over \/ pending \/ Size >= limit)
                 /\ ended' = IF Bug = "end_before_write" THEN ended \cup {p} ELSE ended
       ELSE /\ free' = Max(free - 1, -1)
            /\ pc' = [pc EXCEPT ![p] = "full"]
            /\ sawServer' = [sawServer EXCEPT ![p] = attached]
            /\ early' = IF attached THEN early ELSE early \cup {p}
            /\ UNCHANGED <<placeGen, over, ended>>
    /\ UNCHANGED <<alive, table, attached, gen, base, limit, pending, dropped, calls, row, rowGen,
                   wire, Server, written>>

\* The Bug "no_reserve": the process takes the place that it saw.
Take(p) ==
    /\ pc[p] = "checked"
    /\ IF ~table
       THEN /\ pc' = [pc EXCEPT ![p] = "done"]
            /\ ended' = ended \cup {p}
            /\ UNCHANGED <<free, placeGen, sawServer, early, over>>
       ELSE /\ free' = free - 1
            /\ pc' = [pc EXCEPT ![p] = "placed"]
            /\ placeGen' = [placeGen EXCEPT ![p] = gen]
            /\ sawServer' = [sawServer EXCEPT ![p] = attached]
            /\ early' = IF attached THEN early ELSE early \cup {p}
            /\ over' = (over \/ pending \/ Size >= limit)
            /\ UNCHANGED ended
    /\ UNCHANGED <<alive, table, attached, gen, base, limit, pending, dropped, calls, row, rowGen,
                   wire, Server, written>>

\* The row of the entry, then the message to the server, then the end of
\* the body. With the Bug "no_gen", the row gets the generation of this
\* step.
Write(p) ==
    /\ pc[p] = "placed"
    /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ ended' = ended \cup {p}
    /\ IF table
       THEN LET send == IF Bug = "late_server" THEN attached ELSE sawServer[p]
            IN  /\ row' = [row EXCEPT ![p] = IF send THEN "sent" ELSE "taken"]
                /\ rowGen' = [rowGen EXCEPT ![p] = IF Bug = "no_gen" THEN gen ELSE placeGen[p]]
                /\ wire' = [wire EXCEPT ![p] = IF send THEN "queue" ELSE "none"]
                /\ written' = written \cup {p}
       ELSE UNCHANGED <<row, rowGen, wire, written>>
    /\ UNCHANGED <<alive, table, attached, StateRow, calls, placeGen, sawServer, Server, early,
                   over>>

\* No place: the drop, or the message to the server. With the Bug
\* "drop_with_server", the process drops the entry also when the global
\* object has a server.
Miss(p) ==
    /\ pc[p] = "full"
    /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ ended' = ended \cup {p}
    /\ IF table
       THEN IF sawServer[p] /\ Bug # "drop_with_server"
            THEN /\ wire' = [wire EXCEPT ![p] = "add"]
                 /\ UNCHANGED dropped
            ELSE /\ dropped' = dropped + 1
                 /\ UNCHANGED wire
       ELSE UNCHANGED <<wire, dropped>>
    /\ UNCHANGED <<alive, table, attached, gen, free, base, limit, pending, calls, placeGen,
                   sawServer, row, rowGen, Server, written, early, over>>

-----------------------------------------------------------------------------
\* The global object

\* clearResourceTimings(): the next generation, the size 0, and no row of
\* the earlier generations.
Clear ==
    /\ alive /\ calls < MaxCalls
    /\ calls' = calls + 1
    /\ gen' = gen + 1
    /\ free' = FreeOf(0, limit, pending)
    /\ base' = FreeOf(0, limit, pending)
    /\ row' = [p \in Procs |-> "none"]
    /\ UNCHANGED <<alive, table, attached, limit, pending, dropped, pc, placeGen, sawServer, rowGen,
                   wire, Server, ended, written, early, over>>

\* setResourceTimingBufferSize(n).
SetLimit(n) ==
    /\ alive /\ calls < MaxCalls
    /\ calls' = calls + 1
    /\ limit' = n
    /\ free' = FreeOf(Size, n, pending)
    /\ base' = Size + FreeOf(Size, n, pending)
    /\ UNCHANGED <<alive, table, attached, gen, pending, dropped, pc, placeGen, sawServer, row,
                   rowGen, wire, Server, ended, written, early, over>>

\* The first observer or listener starts the server.
Attach ==
    /\ alive /\ ~attached
    /\ attached' = TRUE
    /\ UNCHANGED <<alive, table, StateRow, calls, pc, placeGen, sawServer, row, rowGen, wire,
                   Server, ended, written, early, over>>

\* The global object stops: the table goes away. With the Bug "rows_stay",
\* the table and its rows stay.
Stop ==
    /\ alive
    /\ alive' = FALSE
    /\ IF Bug = "rows_stay"
       THEN UNCHANGED <<table, row>>
       ELSE /\ table' = FALSE
            /\ row' = [p \in Procs |-> "none"]
    /\ UNCHANGED <<attached, StateRow, calls, pc, placeGen, sawServer, rowGen, wire, Server, ended,
                   written, early, over>>

-----------------------------------------------------------------------------
\* The server

\* The flag goes up or down.
SetPending(b) ==
    /\ alive /\ attached /\ calls < MaxCalls /\ pending # b
    /\ calls' = calls + 1
    /\ pending' = b
    /\ free' = FreeOf(Size, limit, b)
    /\ base' = Size + FreeOf(Size, limit, b)
    /\ UNCHANGED <<alive, table, attached, gen, limit, dropped, pc, placeGen, sawServer, row,
                   rowGen, wire, Server, ended, written, early, over>>

\* The server gets the message of a process: it queues the entry for the
\* observers. An entry with no place goes to the buffer when the buffer has
\* a place, else this model drops it. A message to a server that stopped
\* goes away.
Receive(p) ==
    /\ wire[p] # "none"
    /\ wire' = [wire EXCEPT ![p] = "none"]
    /\ IF alive
       THEN /\ queued' = [queued EXCEPT ![p] = @ + 1]
            /\ got' = IF registered THEN [got EXCEPT ![p] = @ + 1] ELSE got
            /\ IF wire[p] = "queue"
               THEN /\ row' = IF row[p] = "sent" THEN [row EXCEPT ![p] = "taken"] ELSE row
                    /\ UNCHANGED <<free, dropped, rowGen>>
               ELSE IF free >= 1
               THEN /\ free' = free - 1
                    /\ row' = [row EXCEPT ![p] = "taken"]
                    /\ rowGen' = [rowGen EXCEPT ![p] = gen]
                    /\ UNCHANGED dropped
               ELSE /\ free' = Max(free - 1, -1)
                    /\ dropped' = dropped + 1
                    /\ UNCHANGED <<row, rowGen>>
       ELSE UNCHANGED <<queued, got, row, rowGen, free, dropped>>
    /\ UNCHANGED <<alive, table, attached, gen, base, limit, pending, calls, pc, placeGen,
                   sawServer, registered, ended, written, early, over>>

\* A buffered observe: the observer is registered, and gets the rows of the
\* buffer that the server has. With the Bug "observe_sent", it also gets
\* the rows of the entries that are on their way to the server.
Observe ==
    /\ alive /\ attached /\ ~registered
    /\ registered' = TRUE
    /\ got' = [p \in Procs |->
                 IF rowGen[p] = gen
                    /\ (row[p] = "taken" \/ (row[p] = "sent" /\ Bug = "observe_sent"))
                 THEN got[p] + 1 ELSE got[p]]
    /\ UNCHANGED <<alive, table, attached, StateRow, calls, pc, placeGen, sawServer, row, rowGen,
                   wire, queued, ended, written, early, over>>

-----------------------------------------------------------------------------

Next ==
    \/ \E p \in Procs : Reserve(p) \/ Take(p) \/ Write(p) \/ Miss(p) \/ Receive(p)
    \/ Clear \/ \E n \in 0..MaxLimit : SetLimit(n)
    \/ Attach \/ Stop \/ \E b \in BOOLEAN : SetPending(b)
    \/ Observe
    \* The system can stay as it is: no step is necessary.
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ alive \in BOOLEAN /\ table \in BOOLEAN /\ attached \in BOOLEAN /\ pending \in BOOLEAN
    /\ registered \in BOOLEAN /\ over \in BOOLEAN
    /\ gen \in 0..MaxCalls /\ calls \in 0..MaxCalls
    /\ free \in -1..MaxLimit /\ limit \in 0..MaxLimit
    /\ \A p \in Procs : pc[p] \in {"start", "checked", "placed", "full", "done"}
    /\ \A p \in Procs : row[p] \in {"none", "sent", "taken"}
    /\ \A p \in Procs : wire[p] \in {"none", "queue", "add"}

\* The free places are the places of the size limit that the size does not
\* use, and none while the flag is up.
FreeMatches == alive => Max(free, 0) = FreeOf(Size, limit, pending)

\* The size counts the rows of the current generation, and the places of
\* the current generation whose row is not written yet.
SizeMatches ==
    alive =>
        Size = Cardinality({p \in Procs : row[p] # "none" /\ rowGen[p] = gen})
               + Cardinality({p \in Procs : pc[p] = "placed" /\ placeGen[p] = gen})

\* A process takes a place only when the flag is down and the buffer has
\* space: two processes cannot take the last place.
NoOverCommit == ~over

\* The reader of a body whose entry has a place gets the end after the row.
ReadAfterEnd == \A p \in ended : placeGen[p] >= 0 /\ table => p \in written

\* The rows go away with the global object.
NoRowsAfterStop == ~alive => \A p \in Procs : row[p] = "none"

\* The server queues each entry at most one time, and never an entry whose
\* place came before its start.
QueuedOnce == \A p \in Procs : queued[p] <= 1 /\ (p \in early => queued[p] = 0)

\* The observer gets each entry at most one time.
GotOnce == \A p \in Procs : got[p] <= 1

\* When the processes and the server have no step to do, the server queued
\* each entry whose place, or drop, came after its start.
Quiet == \A p \in Procs : pc[p] = "done" /\ wire[p] = "none"
QueuedEach ==
    (alive /\ Quiet) =>
        \A p \in Procs : p \notin early /\ p \in ended /\ (placeGen[p] >= 0 \/ sawServer[p])
                         => queued[p] = 1
=============================================================================
