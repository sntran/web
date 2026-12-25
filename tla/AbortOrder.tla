------------------------------ MODULE AbortOrder ------------------------------
(* The reason of a signal of AbortSignal.any/1 that depends on two signals  *)
(* of controllers, a and b, and on a signal of AbortSignal.timeout/1.       *)
(*                                                                          *)
(* The signal has the reason of the source that aborted first, as the steps *)
(* "signal abort" of the DOM Standard specify, and each read gives the same *)
(* reason. A read looks at the sources one at a time, with no message.      *)
(*                                                                          *)
(* Each abort has an order, a time. A timeout aborts at its end time: it    *)
(* has no flag, and a read compares the end time with the time now. One     *)
(* process of the node, the store, aborts the signals of the controllers,   *)
(* one at a time:                                                           *)
(*   1. it claims the flag of the signal;                                   *)
(*   2. it takes the time for the order. The order is larger than each      *)
(*      order before it: after many aborts at one time, it can be larger    *)
(*      than the time now;                                                  *)
(*   3. it writes the order, and the state "aborted" in the flag.           *)
(*                                                                          *)
(* A read looks at the two flags, and waits for the store when a flag is    *)
(* claimed. Then it looks at the timeout: the timeout is aborted when its   *)
(* time ended before now, or before the order of an abort that the read     *)
(* found. When this look finds a source aborted, the read looks again. The  *)
(* second look finds each abort that came before the end of the first look: *)
(* the abort that came first is one of these. The result is the reason of   *)
(* the source with the smallest order. With the same order, the timeout     *)
(* goes first.                                                              *)
(*                                                                          *)
(* The linger time of a reason is not in the model: see AbortSignal.tla.    *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    Readers,    \* the processes that read the signal
    EndTime,    \* the end time of the timeout
    MaxTime,    \* the largest time of the model
    Bug         \* "none", or the name of a rule to remove

Flags == {"a", "b"}
NoOrder == 0

VARIABLES
    clock,      \* the time now
    last,       \* the last order that the store gave
    flag,       \* flag[s] is the state of the signal s: "open", "claimed",
                \* or "aborted"
    order,      \* order[s] is the order of the abort of s, or 0
    taken,      \* the order that the store took for the abort that it does
    store,      \* the signal that the store aborts now, or "none"
    pc,         \* pc[r] is the next step of the read of r: "idle", "a", "b",
                \* or "timeout"
    look,       \* look[r] is the number of the look of the read
    moment,     \* moment[r] is the time at the start of the look of r
    found,      \* found[r] are the signals that the look found aborted
    result      \* result[r] is the reason of the last read of r that found
                \* the signal aborted, or "none"

vars == <<clock, last, flag, order, taken, store, pc, look, moment, found, result>>

storage == <<last, flag, order, taken, store>>
reads == <<pc, look, moment, found, result>>

Reasons == {"none", "timeout"} \cup Flags

Init ==
    /\ clock = 1
    /\ last = 0
    /\ flag = [s \in Flags |-> "open"]
    /\ order = [s \in Flags |-> NoOrder]
    /\ taken = NoOrder
    /\ store = "none"
    /\ pc = [r \in Readers |-> "idle"]
    /\ look = [r \in Readers |-> 1]
    /\ moment = [r \in Readers |-> 0]
    /\ found = [r \in Readers |-> {}]
    /\ result = [r \in Readers |-> "none"]

Max(x, y) == IF x >= y THEN x ELSE y

Tick ==
    /\ clock < MaxTime
    /\ clock' = clock + 1
    /\ UNCHANGED <<storage, reads>>

-----------------------------------------------------------------------------
\* The store

\* With the bug "same_order", two aborts at the same time get the same
\* order.
NewOrder == IF Bug = "same_order" THEN clock ELSE Max(clock, last + 1)

\* With the bug "time_before_claim", the store takes the time first.
Claim(s) ==
    /\ store = "none" /\ flag[s] = "open"
    /\ store' = s
    /\ IF Bug = "time_before_claim"
          THEN /\ taken' = NewOrder
               /\ UNCHANGED flag
          ELSE /\ flag' = [flag EXCEPT ![s] = "claimed"]
               /\ UNCHANGED taken
    /\ UNCHANGED <<clock, last, order, reads>>

TakeTime ==
    /\ store # "none" /\ taken = NoOrder
    /\ taken' = NewOrder
    /\ UNCHANGED <<clock, last, flag, order, store, reads>>

Write ==
    /\ store # "none" /\ taken # NoOrder
    /\ flag' = [flag EXCEPT ![store] = "aborted"]
    /\ order' = [order EXCEPT ![store] = taken]
    /\ last' = taken
    /\ taken' = NoOrder
    /\ store' = "none"
    /\ UNCHANGED <<clock, reads>>

\* The store aborts a signal that is not a source. Many aborts at one time
\* make the last order larger than the time now.
AbortOther ==
    /\ store = "none" /\ last < MaxTime
    /\ last' = NewOrder
    /\ UNCHANGED <<clock, flag, order, taken, store, reads>>

-----------------------------------------------------------------------------
\* The read

Begin(r) ==
    /\ pc[r] = "idle"
    /\ pc' = [pc EXCEPT ![r] = "a"]
    /\ look' = [look EXCEPT ![r] = 1]
    /\ moment' = [moment EXCEPT ![r] = clock]
    /\ found' = [found EXCEPT ![r] = {}]
    /\ UNCHANGED <<clock, storage, result>>

\* The look at the flag s. With the bug "claimed_is_open", the read does
\* not wait for the store.
LookFlag(r, s, step) ==
    /\ pc[r] = s
    /\ (flag[s] # "claimed" \/ Bug = "claimed_is_open")
    /\ found' = IF flag[s] = "aborted" THEN [found EXCEPT ![r] = @ \cup {s}] ELSE found
    /\ pc' = [pc EXCEPT ![r] = step]
    /\ UNCHANGED <<clock, storage, look, moment, result>>

\* The orders of the signals that the look found.
Orders(r) == {order[s] : s \in found[r]}

\* The time that the read compares with the end time of the timeout. With
\* the bug "time_of_read", it is the time of the read only.
Limit(r) ==
    IF found[r] = {} \/ Bug = "time_of_read" THEN moment[r]
    ELSE Max(moment[r], CHOOSE o \in Orders(r) : \A p \in Orders(r) : p <= o)

Ended(r) == EndTime <= Limit(r)

\* The reason of the source with the smallest order.
First(r) ==
    IF Ended(r) /\ \A o \in Orders(r) : EndTime <= o THEN "timeout"
    ELSE CHOOSE s \in found[r] : \A t \in found[r] : order[s] <= order[t]

\* The look at the timeout, and the end of the look. With the bug
\* "one_look", the first look gives the result.
LookTimeout(r) ==
    /\ pc[r] = "timeout"
    /\ IF found[r] = {} /\ ~Ended(r)
          THEN /\ pc' = [pc EXCEPT ![r] = "idle"]
               /\ UNCHANGED <<look, moment, found, result>>
       ELSE IF look[r] = 1 /\ Bug # "one_look"
          THEN /\ pc' = [pc EXCEPT ![r] = "a"]
               /\ look' = [look EXCEPT ![r] = 2]
               /\ moment' = [moment EXCEPT ![r] = clock]
               /\ found' = [found EXCEPT ![r] = {}]
               /\ UNCHANGED result
       ELSE /\ pc' = [pc EXCEPT ![r] = "idle"]
            /\ result' = [result EXCEPT ![r] = First(r)]
            /\ UNCHANGED <<look, moment, found>>
    /\ UNCHANGED <<clock, storage>>

-----------------------------------------------------------------------------

ReadSteps(r) ==
    LookFlag(r, "a", "b") \/ LookFlag(r, "b", "timeout") \/ LookTimeout(r)

Next ==
    \/ Tick
    \/ \E s \in Flags : Claim(s)
    \/ TakeTime \/ Write \/ AbortOther
    \/ \E r \in Readers : Begin(r) \/ ReadSteps(r)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(TakeTime) /\ WF_vars(Write)
    /\ \A r \in Readers : WF_vars(ReadSteps(r))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ clock \in 1..MaxTime
    /\ last \in 0..(MaxTime + 2)
    /\ flag \in [Flags -> {"open", "claimed", "aborted"}]
    /\ order \in [Flags -> 0..(MaxTime + 2)]
    /\ taken \in 0..(MaxTime + 2)
    /\ store \in {"none"} \cup Flags
    /\ pc \in [Readers -> {"idle", "timeout"} \cup Flags]
    /\ look \in [Readers -> {1, 2}]
    /\ moment \in [Readers -> 0..MaxTime]
    /\ found \in [Readers -> SUBSET Flags]
    /\ result \in [Readers -> Reasons]

Aborted == {s \in Flags : flag[s] = "aborted"}
TimeoutAborted == EndTime <= clock \/ \E s \in Aborted : EndTime <= order[s]

\* Source s aborted before each other source, as each later read finds it.
IsFirst(s) ==
    IF s = "timeout"
       THEN TimeoutAborted /\ \A t \in Aborted : EndTime <= order[t]
       ELSE /\ s \in Aborted
            /\ \A t \in Aborted \ {s} : order[s] < order[t]
            /\ (TimeoutAborted => order[s] < EndTime)

\* The result of each read is the reason of the first abort, now and at
\* each later time. Thus all the reads give the same reason.
ReasonIsFirst == \A r \in Readers : result[r] # "none" => IsFirst(result[r])

\* A read that starts after an abort finds the signal aborted.
AbortIsSeen ==
    [][\A r \in Readers :
         (pc[r] = "timeout" /\ pc'[r] = "idle" /\ result'[r] = "none")
            => ~(EndTime <= moment[r])]_vars

\* Each read ends.
ReadEnds == \A r \in Readers : (pc[r] # "idle") ~> (pc[r] = "idle")
=============================================================================
