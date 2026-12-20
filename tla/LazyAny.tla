------------------------------- MODULE LazyAny -------------------------------
(* The signal L of AbortSignal.any/1 with two sources, a and b. L is a     *)
(* lazy signal (see LazySignal.tla): it has no process until an operation  *)
(* needs one, and a read of L reads its sources.                           *)
(*                                                                          *)
(* The reason. L has the reason of the source that aborted first, as the   *)
(* steps "signal abort" of the DOM Standard specify. Each source puts its  *)
(* reason in the store of the reasons before its abort, and the store      *)
(* gives each row a larger order than each row before it. A source whose   *)
(* process stops with no abort (it has no use) also puts a row: the        *)
(* default reason. A row goes away after the linger time, when its         *)
(* process stopped. A read of L takes the reason of the row with the       *)
(* smallest order. A source whose process stopped with no row aborted      *)
(* before each row: its row went away. Its reason is the default reason.   *)
(* The process of L takes the same reason when a source marks it.          *)
(*                                                                          *)
(* The process. A copy of L adds a listener: with no live process of L,  *)
(* a new process starts. In its start, the process adds itself to the      *)
(* dependent signals of each source, in the sequence a, b. A process that  *)
(* finds a source aborted stops at once. The copy removes its listener     *)
(* later, and can add a new one. The process stops when it has no listener *)
(* and the copy does not wait for it, also while the process that made L   *)
(* is alive: the next operation starts a new process. A source removes a   *)
(* process that stopped from its list.                                     *)
(*                                                                          *)
(* The sequence. Each source keeps its dependent signals in the sequence   *)
(* in which the signals were made. The signal E of AbortSignal.any/1, with *)
(* the same sources, was made after L, and its process starts at a         *)
(* different time. Thus a source fires the event "abort" at L before E,    *)
(* also when the process of L starts after the process of E.               *)
(*                                                                          *)
(* The abort of a source marks its dependent signals one at a time: the    *)
(* call to a process waits for the end of its start. A start waits for the *)
(* answer of a source that marks. When each process adds itself in the     *)
(* same sequence of sources, no two of them wait for each other. The       *)
(* events then fire in the sequence of the marks, and each marked process  *)
(* stops when the steps of the abort end.                                  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxGen,     \* the largest number of processes that start for L
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    alive,      \* alive[s]: TRUE while the process of source s is alive
    row,        \* row[s]: the order of the row of source s in the store,
                \* or 0 for no row
    why,        \* why[s]: the reason in the row of source s: s, or
                \* "default"
    next,       \* the order of the next row
    first,      \* the reason of the first abort of a source, or "none"
    use,        \* the operation of the copy: "none", "want", "wait", or
                \* "listener"
    lgen,       \* the process that the copy uses, or 0
    pstate,     \* pstate[g]: the state of process g of L: "none", "init",
                \* "run", "aborted", or "stopped"
    added,      \* added[g]: the sources that process g added itself to
    preason,    \* preason[g]: the reason of process g after its mark
    e,          \* the process of E: "none", "init", "run", "aborted", or
                \* "stopped"
    eadded,     \* the sources that the process of E added itself to
    deps,       \* deps[s]: the dependent signals of source s, in their
                \* sequence: 0 is E, and g > 0 is process g of L
    marking,    \* marking[s]: the dependents that the abort of source s
                \* did not mark yet
    marked,     \* marked[s]: the dependents that the abort of source s
                \* marked
    log         \* log[s]: the events that the abort of source s fired

vars == <<alive, row, why, next, first, use, lgen, pstate, added, preason, e,
          eadded, deps, marking, marked, log>>

Sources == {"a", "b"}
\* The sequence of the pids of the sources.
Order == <<"a", "b">>
\* The sequence in which the process of E adds itself to the sources.
EOrder == IF Bug = "unsorted_adds" THEN <<"b", "a">> ELSE Order

Gens == 1..MaxGen
Reasons == {"none", "default"} \cup Sources
Uses == {"none", "want", "wait", "listener"}
States == {"none", "init", "run", "aborted", "stopped"}

Init ==
    /\ alive = [s \in Sources |-> TRUE]
    /\ row = [s \in Sources |-> 0]
    /\ why = [s \in Sources |-> "none"]
    /\ next = 1
    /\ first = "none"
    /\ use = "none"
    /\ lgen = 0
    /\ pstate = [g \in Gens |-> "none"]
    /\ added = [g \in Gens |-> {}]
    /\ preason = [g \in Gens |-> "none"]
    /\ e = "none"
    /\ eadded = {}
    /\ deps = [s \in Sources |-> <<>>]
    /\ marking = [s \in Sources |-> <<>>]
    /\ marked = [s \in Sources |-> {}]
    /\ log = [s \in Sources |-> <<>>]

InSeq(q, x) == \E i \in 1..Len(q) : q[i] = x
Without(q, x) == SelectSeq(q, LAMBDA d : d # x)
Live(g) == pstate[g] \in {"init", "run", "aborted"}
Started == {g \in Gens : pstate[g] # "none"}

\* A source is busy while its abort marks its dependent signals: it does
\* not answer a different call in that time.
Busy(s) == marking[s] # <<>>

\* A source that aborted, or whose process stopped.
Aborted(s) == row[s] # 0 \/ ~alive[s]

\* The first source of `seq` that `done` does not have.
NextOf(seq, done) == seq[CHOOSE i \in 1..Len(seq) :
                            seq[i] \notin done /\ \A j \in 1..(i - 1) : seq[j] \in done]

-----------------------------------------------------------------------------
\* The read of L

NoRow(s) == ~alive[s] /\ row[s] = 0
Rows == {s \in Sources : row[s] # 0}

\* The row with the smallest order. With the bug "last_reason", the row
\* with the largest order.
FirstRow == CHOOSE s \in Rows :
                \A t \in Rows : IF Bug = "last_reason" THEN row[t] <= row[s]
                                ELSE row[s] <= row[t]

\* The result of a read of L: "none" when it did not abort. With the bug
\* "no_row_last", a source with no row comes after the rows.
ReadReason ==
    IF (\E s \in Sources : NoRow(s)) /\ Bug # "no_row_last" THEN "default"
    ELSE IF Rows # {} THEN why[FirstRow]
    ELSE IF \E s \in Sources : NoRow(s) THEN "default"
    ELSE "none"

-----------------------------------------------------------------------------
\* The sources

\* The abort of source s: the store gets its row, and the abort marks the
\* dependent signals, in their sequence.
Abort(s) ==
    /\ alive[s] /\ row[s] = 0
    /\ row' = [row EXCEPT ![s] = next]
    /\ why' = [why EXCEPT ![s] = s]
    /\ next' = next + 1
    /\ first' = IF first = "none" THEN s ELSE first
    /\ marking' = [marking EXCEPT ![s] = deps[s]]
    /\ deps' = [deps EXCEPT ![s] = <<>>]
    /\ UNCHANGED <<alive, use, lgen, pstate, added, preason, e, eadded, marked, log>>

\* The process of L takes the reason of the first abort. With the bug
\* "mark_given_reason", it takes the reason of the source that marks it.
MarkReason(s) == IF Bug = "mark_given_reason" THEN why[s] ELSE ReadReason

\* Source s marks its next dependent signal. The call waits while the
\* process of the dependent signal starts. A signal that a different source
\* marked is aborted already. The event of a marked signal fires after the
\* marks, in the sequence of the marks.
Mark(s) ==
    /\ marking[s] # <<>>
    /\ LET d == Head(marking[s]) IN
       IF d = 0
          THEN /\ e # "init"
               /\ e' = IF e = "run" THEN "aborted" ELSE e
               /\ marked' = IF e = "run" THEN [marked EXCEPT ![s] = @ \cup {0}] ELSE marked
               /\ log' = IF e = "run" THEN [log EXCEPT ![s] = Append(@, "E")] ELSE log
               /\ UNCHANGED <<pstate, preason>>
          ELSE /\ pstate[d] # "init"
               /\ IF pstate[d] = "run"
                     THEN /\ pstate' = [pstate EXCEPT ![d] = "aborted"]
                          /\ preason' = [preason EXCEPT ![d] = MarkReason(s)]
                          /\ marked' = [marked EXCEPT ![s] = @ \cup {d}]
                          /\ log' = [log EXCEPT ![s] = Append(@, "L")]
                     ELSE UNCHANGED <<pstate, preason, marked, log>>
               /\ UNCHANGED e
    /\ marking' = [marking EXCEPT ![s] = Tail(@)]
    /\ UNCHANGED <<alive, row, why, next, first, use, lgen, added, eadded, deps>>

\* The steps of the abort of source s end: the marked processes and the
\* process of the source stop, and the other sources remove them.
AbortEnd(s) ==
    /\ alive[s] /\ row[s] # 0 /\ marking[s] = <<>>
    /\ alive' = [alive EXCEPT ![s] = FALSE]
    /\ pstate' = [g \in Gens |-> IF g \in marked[s] THEN "stopped" ELSE pstate[g]]
    /\ e' = IF 0 \in marked[s] THEN "stopped" ELSE e
    /\ deps' = [t \in Sources |-> SelectSeq(deps[t], LAMBDA d : d \notin marked[s])]
    /\ marked' = [marked EXCEPT ![s] = {}]
    /\ UNCHANGED <<row, why, next, first, use, lgen, added, preason, eadded, marking, log>>

\* The process of source s has no use: its owner stopped, and no signal
\* depends on it. It stops with no abort. The store gets the default
\* reason first. With the bug "no_stop_row", it gets no row.
StopUnused(s) ==
    /\ alive[s] /\ row[s] = 0 /\ deps[s] = <<>>
    /\ alive' = [alive EXCEPT ![s] = FALSE]
    /\ IF Bug = "no_stop_row"
          THEN UNCHANGED <<row, why, next>>
          ELSE /\ row' = [row EXCEPT ![s] = next]
               /\ why' = [why EXCEPT ![s] = "default"]
               /\ next' = next + 1
    /\ first' = IF first = "none" THEN "default" ELSE first
    /\ UNCHANGED <<use, lgen, pstate, added, preason, e, eadded, deps, marking, marked,
                   log>>

\* The linger time of a row is complete, after its process stopped.
RowExpire(s) ==
    /\ ~alive[s] /\ row[s] # 0
    /\ row' = [row EXCEPT ![s] = 0]
    /\ UNCHANGED <<alive, why, next, first, use, lgen, pstate, added, preason, e, eadded,
                   deps, marking, marked, log>>

-----------------------------------------------------------------------------
\* The copy of L

\* The copy wants to add a listener. It can start only MaxGen processes.
Want ==
    /\ use = "none"
    /\ (\E g \in Gens : Live(g)) \/ Cardinality(Started) < MaxGen
    /\ use' = "want"
    /\ UNCHANGED <<alive, row, why, next, first, lgen, pstate, added, preason, e, eadded,
                   deps, marking, marked, log>>

\* With no live process, the copy starts one.
Start ==
    /\ use = "want" /\ \A g \in Gens : ~Live(g)
    /\ LET g == Cardinality(Started) + 1 IN
       /\ g <= MaxGen
       /\ pstate' = [pstate EXCEPT ![g] = "init"]
       /\ lgen' = g
    /\ use' = "wait"
    /\ UNCHANGED <<alive, row, why, next, first, added, preason, e, eadded, deps, marking,
                   marked, log>>

\* The copy uses the live process.
Join ==
    /\ use = "want"
    /\ \E g \in Gens : Live(g) /\ lgen' = g
    /\ use' = "wait"
    /\ UNCHANGED <<alive, row, why, next, first, pstate, added, preason, e, eadded, deps,
                   marking, marked, log>>

\* The process answers after its start. The listener goes on a process
\* that runs. On a process that aborted, or that stopped in its start, the
\* operation has no effect.
Got ==
    /\ use = "wait" /\ pstate[lgen] # "init"
    /\ use' = IF pstate[lgen] = "run" THEN "listener" ELSE "none"
    /\ UNCHANGED <<alive, row, why, next, first, lgen, pstate, added, preason, e, eadded,
                   deps, marking, marked, log>>

Remove ==
    /\ use = "listener"
    /\ use' = "none"
    /\ UNCHANGED <<alive, row, why, next, first, lgen, pstate, added, preason, e, eadded,
                   deps, marking, marked, log>>

-----------------------------------------------------------------------------
\* The process of L

\* L was made before E: its process goes before E in the list of a source.
\* With the bug "order_by_start", it goes at the end.
WithL(q, g) == IF Bug = "order_by_start" THEN Append(q, g) ELSE <<g>> \o q

\* The start of process g adds it to the next source, which must answer.
\* A process that finds the source aborted stops, and the sources remove
\* it. With the bug "init_ignores_aborted", it continues.
InitAdd(g) ==
    /\ pstate[g] = "init"
    /\ LET s == NextOf(Order, added[g]) IN
       /\ ~Busy(s)
       /\ IF Aborted(s) /\ Bug # "init_ignores_aborted"
             THEN /\ pstate' = [pstate EXCEPT ![g] = "stopped"]
                  /\ deps' = [t \in Sources |-> Without(deps[t], g)]
                  /\ UNCHANGED added
             ELSE /\ added' = [added EXCEPT ![g] = @ \cup {s}]
                  /\ deps' = IF Aborted(s) THEN deps ELSE [deps EXCEPT ![s] = WithL(@, g)]
                  /\ pstate' = IF added'[g] = Sources
                                  THEN [pstate EXCEPT ![g] = "run"]
                                  ELSE pstate
    /\ UNCHANGED <<alive, row, why, next, first, use, lgen, preason, e, eadded, marking,
                   marked, log>>

\* The copy uses the process: its listener, or its wait for the start.
Used(g) == lgen = g /\ use \in {"wait", "listener"}

\* The process has no use: it stops, and the sources remove it. With the
\* bug "keep_with_owner", it stays while the process that made L is alive:
\* that process does not stop here. With the bug "no_remove", the sources
\* keep it in their lists.
Expire(g) ==
    /\ pstate[g] = "run" /\ ~Used(g) /\ Bug # "keep_with_owner"
    /\ pstate' = [pstate EXCEPT ![g] = "stopped"]
    /\ deps' = IF Bug = "no_remove" THEN deps ELSE [t \in Sources |-> Without(deps[t], g)]
    /\ UNCHANGED <<alive, row, why, next, first, use, lgen, added, preason, e, eadded,
                   marking, marked, log>>

-----------------------------------------------------------------------------
\* The process of E: its maker keeps a listener on it.

MakeE ==
    /\ e = "none"
    /\ e' = "init"
    /\ UNCHANGED <<alive, row, why, next, first, use, lgen, pstate, added, preason,
                   eadded, deps, marking, marked, log>>

EAdd ==
    /\ e = "init"
    /\ LET s == NextOf(EOrder, eadded) IN
       /\ ~Busy(s)
       /\ IF Aborted(s)
             THEN /\ e' = "stopped"
                  /\ deps' = [t \in Sources |-> Without(deps[t], 0)]
                  /\ UNCHANGED eadded
             ELSE /\ eadded' = eadded \cup {s}
                  /\ deps' = [deps EXCEPT ![s] = Append(@, 0)]
                  /\ e' = IF eadded' = Sources THEN "run" ELSE e
    /\ UNCHANGED <<alive, row, why, next, first, use, lgen, pstate, added, preason,
                   marking, marked, log>>

-----------------------------------------------------------------------------

CopyActions == Start \/ Join \/ Got

Next ==
    \/ \E s \in Sources :
          Abort(s) \/ Mark(s) \/ AbortEnd(s) \/ StopUnused(s) \/ RowExpire(s)
    \/ Want \/ CopyActions \/ Remove
    \/ \E g \in Gens : InitAdd(g) \/ Expire(g)
    \/ MakeE \/ EAdd
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A s \in Sources : WF_vars(Mark(s)) /\ WF_vars(AbortEnd(s))
    /\ WF_vars(CopyActions)
    /\ \A g \in Gens : WF_vars(InitAdd(g)) /\ WF_vars(Expire(g))
    /\ WF_vars(EAdd)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ alive \in [Sources -> BOOLEAN]
    /\ row \in [Sources -> 0..2]
    /\ why \in [Sources -> Reasons]
    /\ next \in 1..3
    /\ first \in Reasons
    /\ use \in Uses
    /\ lgen \in 0..MaxGen
    /\ pstate \in [Gens -> States]
    /\ added \in [Gens -> SUBSET Sources]
    /\ preason \in [Gens -> Reasons]
    /\ e \in States
    /\ eadded \subseteq Sources
    /\ deps \in [Sources -> Seq(0..MaxGen)]
    /\ marking \in [Sources -> Seq(0..MaxGen)]
    /\ marked \in [Sources -> SUBSET (0..MaxGen)]
    /\ log \in [Sources -> Seq({"L", "E"})]

\* A read gives the reason of the first abort, or the default reason after
\* the linger time. It finds L aborted from the first abort of a source.
FirstReason ==
    IF first = "none" THEN ReadReason = "none" ELSE ReadReason \in {first, "default"}

\* A later read gives the same reason, until the linger time of a row ends.
ReasonStable ==
    [][ReadReason # "none" =>
          (ReadReason' = ReadReason \/ \E s \in Sources : row[s] # 0 /\ row'[s] = 0)]_vars

\* The process of L takes the reason that a read gives.
MarkReasonIsFirst == \A g \in Gens : preason[g] \in {"none", first}

\* A process of L that runs is a dependent signal of each source that did
\* not abort, and each source that aborted marks it. Thus the abort of a
\* source reaches each listener of the process.
RunningIsDependent ==
    \A g \in Gens : pstate[g] = "run" =>
        \A s \in Sources : (~Aborted(s) /\ InSeq(deps[s], g)) \/ InSeq(marking[s], g)

\* The abort of a source fires the event at L before E.
EventOrder ==
    \A s \in Sources : \A i, j \in 1..Len(log[s]) :
        (log[s][i] = "L" /\ log[s][j] = "E") => i < j

\* The list of a source has no process that stopped: the list does not grow
\* with the processes that stopped.
NoStaleDependent ==
    \A s \in Sources : \A i \in 1..Len(deps[s]) : deps[s][i] # 0 => Live(deps[s][i])

\* Each abort marks its dependent signals: no two processes wait for each
\* other.
AbortEnds == \A s \in Sources : Busy(s) ~> ~Busy(s)

\* A process of L with no use stops, also while the process that made L is
\* alive.
UnusedStops == \A g \in Gens : (pstate[g] = "run" /\ ~Used(g)) ~> (pstate[g] # "run" \/ Used(g))
=============================================================================
