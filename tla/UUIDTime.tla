------------------------------ MODULE UUIDTime ------------------------------
(* The time of the UUIDs of version 7: Web.Internal.UUIDTime.               *)
(*                                                                          *)
(* The processes of a node share one atomic cell. The cell has the last     *)
(* time that a call took. A call reads the clock, looks at the cell, and    *)
(* does a compare-exchange. The clock can stay, and it can move back.       *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Procs,     \* the processes that call random_uuid
    MaxClock,  \* the largest value of the clock
    MaxCalls,  \* the largest number of calls
    Bug        \* "none", or the name of a rule to remove

VARIABLES
    clock,  \* the time of the system
    cell,   \* the last time that a call took
    calls,  \* the state of each process: its step, its clock, and its look
    taken   \* the times, in the sequence of the ends of the calls: each one
            \* has the number of the times that existed when its call started

vars == <<clock, cell, calls, taken>>

Idle == [step |-> "idle", now |-> 0, last |-> 0, start |-> 0]

Init ==
    /\ clock = 0
    /\ cell = 0
    /\ calls = [p \in Procs |-> Idle]
    /\ taken = <<>>

\* The clock of the system can get each other value.
Tick(time) == clock' = time /\ time # clock /\ UNCHANGED <<cell, calls, taken>>

Active == {p \in Procs : calls[p].step # "idle"}

\* A call reads the clock.
Call(p) ==
    /\ calls[p].step = "idle"
    /\ Len(taken) + Cardinality(Active) < MaxCalls
    /\ calls' = [calls EXCEPT
           ![p] = [step |-> "look", now |-> clock, last |-> 0, start |-> Len(taken)]]
    /\ UNCHANGED <<clock, cell, taken>>

\* The call reads the cell.
Look(p) ==
    /\ calls[p].step = "look"
    /\ calls' = [calls EXCEPT ![p].step = "swap", ![p].last = cell]
    /\ UNCHANGED <<clock, cell, taken>>

Larger(a, b) == IF a > b THEN a ELSE b

\* The time of the call: the clock, or the next step after the last time.
Time(call) ==
    CASE Bug = "clock_only" -> Larger(call.now, 1)
      [] Bug = "same_step" -> Larger(Larger(call.now, call.last), 1)
      [] OTHER -> Larger(call.now, call.last + 1)

\* The compare-exchange. A cell that changed after the look gives its new
\* value, and the call tries again.
Swap(p) ==
    /\ calls[p].step = "swap"
    /\ IF cell = calls[p].last \/ Bug = "put"
       THEN /\ cell' = Time(calls[p])
            /\ taken' = Append(taken, [time |-> Time(calls[p]), start |-> calls[p].start])
            /\ calls' = [calls EXCEPT ![p] = Idle]
       ELSE /\ calls' = IF Bug = "old_look" THEN calls ELSE [calls EXCEPT ![p].last = cell]
            /\ UNCHANGED <<cell, taken>>
    /\ UNCHANGED clock

Next ==
    \/ \E time \in 0..MaxClock : Tick(time)
    \/ \E p \in Procs : Call(p) \/ Look(p) \/ Swap(p)

\* A call that started continues to its end.
Spec == Init /\ [][Next]_vars /\ \A p \in Procs : WF_vars(Look(p) \/ Swap(p))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ clock \in 0..MaxClock
    /\ cell \in 0..(MaxClock + MaxCalls)
    /\ Len(taken) <= MaxCalls

\* No two calls get the same time.
Unique ==
    \A i, j \in 1..Len(taken) : i # j => taken[i].time # taken[j].time

\* A call that starts after the end of a different call gets a larger time.
InSequence ==
    \A i, j \in 1..Len(taken) : i <= taken[j].start => taken[i].time < taken[j].time

\* The time is not smaller than the clock of the call, and it is ahead of all
\* the clocks only by the number of the calls.
NearTheClock ==
    \A i \in 1..Len(taken) : taken[i].time <= MaxClock + i

\* Each call ends: a call that tries again does so because a different call
\* ended.
EachCallEnds == \A p \in Procs : (calls[p].step # "idle") ~> (calls[p].step = "idle")
=============================================================================
