------------------------------- MODULE LazyAny -------------------------------
(* The signal L of AbortSignal.any/1 with two sources, a and b, which are  *)
(* the signals of two controllers. L has no process until an operation     *)
(* needs one (see LazySignal.tla), and the same is true for a and b (see   *)
(* AbortSignal.tla).                                                        *)
(*                                                                          *)
(* The process. A copy of L adds a listener: with no live process of L,  *)
(* a new process starts. In its start, the process adds itself to the      *)
(* dependent signals of each source, in the sequence a, b: a source with   *)
(* no process gets one. A process that finds a source aborted stops at     *)
(* once. The copy removes its listener later, and can add a new one. The   *)
(* process stops when it has no listener and the copy does not wait for    *)
(* it, also while the process that made L is alive: the next operation     *)
(* starts a new process. A source removes a process that stopped from its  *)
(* list, and the process of a source with an empty list stops.             *)
(*                                                                          *)
(* The sequence. Each source keeps its dependent signals in the sequence   *)
(* in which the signals were made. The signal E of AbortSignal.any/1, with *)
(* the same sources, was made after L, and its process starts at a         *)
(* different time. Thus a source fires the event "abort" at L before E,    *)
(* also when the process of L starts after the process of E.               *)
(*                                                                          *)
(* The abort. The state of a source changes first: each read finds the     *)
(* abort from that time. Then the process of the source marks its          *)
(* dependent signals one at a time: the call to a process waits for the    *)
(* end of its start. A start waits for the answer of a source that marks.  *)
(* When each process adds itself in the same sequence of sources, no two   *)
(* of them wait for each other. The events then fire in the sequence of    *)
(* the marks, and each marked process stops when the steps of the abort    *)
(* end.                                                                     *)
(*                                                                          *)
(* The reason. L has the reason of the source that aborted first: a read   *)
(* finds that source (see AbortOrder.tla). The process of L takes the same *)
(* reason when a source marks it: the source that aborted first is         *)
(* possibly not the source that marks it first.                             *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxGen,     \* the largest number of processes that start for L
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    order,      \* order[s]: the order of the abort of source s, or 0
    alive,      \* alive[s]: TRUE while source s has a process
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
    seen,       \* seen[s]: TRUE after the process of s knows the abort
    marking,    \* marking[s]: the dependents that the abort of source s
                \* did not mark yet
    marked,     \* marked[s]: the dependents that the abort of source s
                \* marked
    log         \* log[s]: the events that the abort of source s fired

vars == <<order, alive, use, lgen, pstate, added, preason, e, eadded, deps, seen,
          marking, marked, log>>

Sources == {"a", "b"}
\* The sequence of the references of the sources.
Order == <<"a", "b">>
\* The sequence in which the process of E adds itself to the sources.
EOrder == IF Bug = "unsorted_adds" THEN <<"b", "a">> ELSE Order

Gens == 1..MaxGen
Uses == {"none", "want", "wait", "listener"}
States == {"none", "init", "run", "aborted", "stopped"}

Init ==
    /\ order = [s \in Sources |-> 0]
    /\ alive = [s \in Sources |-> FALSE]
    /\ use = "none"
    /\ lgen = 0
    /\ pstate = [g \in Gens |-> "none"]
    /\ added = [g \in Gens |-> {}]
    /\ preason = [g \in Gens |-> "none"]
    /\ e = "none"
    /\ eadded = {}
    /\ deps = [s \in Sources |-> <<>>]
    /\ seen = [s \in Sources |-> FALSE]
    /\ marking = [s \in Sources |-> <<>>]
    /\ marked = [s \in Sources |-> {}]
    /\ log = [s \in Sources |-> <<>>]

InSeq(q, x) == \E i \in 1..Len(q) : q[i] = x
Without(q, x) == SelectSeq(q, LAMBDA d : d # x)
Live(g) == pstate[g] \in {"init", "run", "aborted"}
Started == {g \in Gens : pstate[g] # "none"}
Aborted(s) == order[s] # 0

\* A source is busy while its abort marks its dependent signals: it does
\* not answer a different call in that time.
Busy(s) == marking[s] # <<>>

\* A process that starts adds itself to source s. A source with a process
\* that does not know its abort yet takes it: the abort marks it later. A
\* new process of a source reads the state of the source first.
Refuses(s) == IF alive[s] THEN seen[s] ELSE Aborted(s)

\* The first source of `seq` that `done` does not have.
NextOf(seq, done) == seq[CHOOSE i \in 1..Len(seq) :
                            seq[i] \notin done /\ \A j \in 1..(i - 1) : seq[j] \in done]

\* The source that aborted first, or "none".
FirstSource ==
    IF \A s \in Sources : ~Aborted(s) THEN "none"
    ELSE CHOOSE s \in Sources :
            Aborted(s) /\ \A t \in Sources : Aborted(t) => order[s] <= order[t]

-----------------------------------------------------------------------------
\* The sources

\* The state of source s changes.
Abort(s) ==
    /\ ~Aborted(s)
    /\ order' = [order EXCEPT ![s] = 1 + Cardinality({t \in Sources : Aborted(t)})]
    /\ UNCHANGED <<alive, use, lgen, pstate, added, preason, e, eadded, deps, seen,
                   marking, marked, log>>

\* The process of source s knows the abort: it marks its dependent signals,
\* in their sequence.
See(s) ==
    /\ alive[s] /\ Aborted(s) /\ ~seen[s]
    /\ seen' = [seen EXCEPT ![s] = TRUE]
    /\ marking' = [marking EXCEPT ![s] = deps[s]]
    /\ deps' = [deps EXCEPT ![s] = <<>>]
    /\ UNCHANGED <<order, alive, use, lgen, pstate, added, preason, e, eadded, marked,
                   log>>

\* The process of L takes the reason of the first abort. With the bug
\* "mark_given_reason", it takes the reason of the source that marks it.
MarkReason(s) == IF Bug = "mark_given_reason" THEN s ELSE FirstSource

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
    /\ UNCHANGED <<order, alive, use, lgen, added, eadded, deps, seen>>

\* The steps of the abort of source s end: the marked processes and the
\* process of the source stop, and the other sources remove them.
AbortEnd(s) ==
    /\ alive[s] /\ seen[s] /\ marking[s] = <<>>
    /\ alive' = [alive EXCEPT ![s] = FALSE]
    /\ seen' = [seen EXCEPT ![s] = FALSE]
    /\ pstate' = [g \in Gens |-> IF g \in marked[s] THEN "stopped" ELSE pstate[g]]
    /\ e' = IF 0 \in marked[s] THEN "stopped" ELSE e
    /\ deps' = [t \in Sources |-> SelectSeq(deps[t], LAMBDA d : d \notin marked[s])]
    /\ marked' = [marked EXCEPT ![s] = {}]
    /\ UNCHANGED <<order, use, lgen, added, preason, eadded, marking, log>>

\* The process of source s has no use: no signal depends on it. The next
\* add starts a new one.
SourceUnused(s) == alive[s] /\ ~seen[s] /\ deps[s] = <<>>

SourceStop(s) ==
    /\ SourceUnused(s) /\ Bug # "keep_source"
    /\ alive' = [alive EXCEPT ![s] = FALSE]
    /\ UNCHANGED <<order, use, lgen, pstate, added, preason, e, eadded, deps, seen,
                   marking, marked, log>>

-----------------------------------------------------------------------------
\* The copy of L

\* The copy wants to add a listener. It can start only MaxGen processes.
Want ==
    /\ use = "none"
    /\ (\E g \in Gens : Live(g)) \/ Cardinality(Started) < MaxGen
    /\ use' = "want"
    /\ UNCHANGED <<order, alive, lgen, pstate, added, preason, e, eadded, deps, seen,
                   marking, marked, log>>

\* With no live process, the copy starts one.
Start ==
    /\ use = "want" /\ \A g \in Gens : ~Live(g)
    /\ LET g == Cardinality(Started) + 1 IN
       /\ g <= MaxGen
       /\ pstate' = [pstate EXCEPT ![g] = "init"]
       /\ lgen' = g
    /\ use' = "wait"
    /\ UNCHANGED <<order, alive, added, preason, e, eadded, deps, seen, marking, marked,
                   log>>

\* The copy uses the live process.
Join ==
    /\ use = "want"
    /\ \E g \in Gens : Live(g) /\ lgen' = g
    /\ use' = "wait"
    /\ UNCHANGED <<order, alive, pstate, added, preason, e, eadded, deps, seen, marking,
                   marked, log>>

\* The process answers after its start. The listener goes on a process
\* that runs. On a process that aborted, or that stopped in its start, the
\* operation has no effect.
Got ==
    /\ use = "wait" /\ pstate[lgen] # "init"
    /\ use' = IF pstate[lgen] = "run" THEN "listener" ELSE "none"
    /\ UNCHANGED <<order, alive, lgen, pstate, added, preason, e, eadded, deps, seen,
                   marking, marked, log>>

Remove ==
    /\ use = "listener"
    /\ use' = "none"
    /\ UNCHANGED <<order, alive, lgen, pstate, added, preason, e, eadded, deps, seen,
                   marking, marked, log>>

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
       /\ IF Refuses(s) /\ Bug # "init_ignores_aborted"
             THEN /\ pstate' = [pstate EXCEPT ![g] = "stopped"]
                  /\ deps' = [t \in Sources |-> Without(deps[t], g)]
                  /\ UNCHANGED <<added, alive>>
             ELSE /\ added' = [added EXCEPT ![g] = @ \cup {s}]
                  /\ deps' = IF Refuses(s) THEN deps ELSE [deps EXCEPT ![s] = WithL(@, g)]
                  /\ alive' = IF Refuses(s) THEN alive ELSE [alive EXCEPT ![s] = TRUE]
                  /\ pstate' = IF added'[g] = Sources
                                  THEN [pstate EXCEPT ![g] = "run"]
                                  ELSE pstate
    /\ UNCHANGED <<order, use, lgen, preason, e, eadded, seen, marking, marked, log>>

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
    /\ UNCHANGED <<order, alive, use, lgen, added, preason, e, eadded, seen, marking,
                   marked, log>>

-----------------------------------------------------------------------------
\* The process of E: its maker keeps a listener on it.

MakeE ==
    /\ e = "none"
    /\ e' = "init"
    /\ UNCHANGED <<order, alive, use, lgen, pstate, added, preason, eadded, deps, seen,
                   marking, marked, log>>

EAdd ==
    /\ e = "init"
    /\ LET s == NextOf(EOrder, eadded) IN
       /\ ~Busy(s)
       /\ IF Refuses(s)
             THEN /\ e' = "stopped"
                  /\ deps' = [t \in Sources |-> Without(deps[t], 0)]
                  /\ UNCHANGED <<eadded, alive>>
             ELSE /\ eadded' = eadded \cup {s}
                  /\ deps' = [deps EXCEPT ![s] = Append(@, 0)]
                  /\ alive' = [alive EXCEPT ![s] = TRUE]
                  /\ e' = IF eadded' = Sources THEN "run" ELSE e
    /\ UNCHANGED <<order, use, lgen, pstate, added, preason, seen, marking, marked, log>>

-----------------------------------------------------------------------------

CopyActions == Start \/ Join \/ Got

Next ==
    \/ \E s \in Sources :
          Abort(s) \/ See(s) \/ Mark(s) \/ AbortEnd(s) \/ SourceStop(s)
    \/ Want \/ CopyActions \/ Remove
    \/ \E g \in Gens : InitAdd(g) \/ Expire(g)
    \/ MakeE \/ EAdd
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A s \in Sources :
          WF_vars(See(s)) /\ WF_vars(Mark(s)) /\ WF_vars(AbortEnd(s))
          /\ WF_vars(SourceStop(s))
    /\ WF_vars(CopyActions)
    /\ \A g \in Gens : WF_vars(InitAdd(g)) /\ WF_vars(Expire(g))
    /\ WF_vars(EAdd)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ order \in [Sources -> 0..2]
    /\ alive \in [Sources -> BOOLEAN]
    /\ use \in Uses
    /\ lgen \in 0..MaxGen
    /\ pstate \in [Gens -> States]
    /\ added \in [Gens -> SUBSET Sources]
    /\ preason \in [Gens -> {"none"} \cup Sources]
    /\ e \in States
    /\ eadded \subseteq Sources
    /\ deps \in [Sources -> Seq(0..MaxGen)]
    /\ seen \in [Sources -> BOOLEAN]
    /\ marking \in [Sources -> Seq(0..MaxGen)]
    /\ marked \in [Sources -> SUBSET (0..MaxGen)]
    /\ log \in [Sources -> Seq({"L", "E"})]

\* The process of L takes the reason that a read gives.
MarkReasonIsFirst == \A g \in Gens : preason[g] \in {"none", FirstSource}

\* A process of L that runs is a dependent signal of each source, or waits
\* for the mark of the source. Thus the abort of a source reaches each
\* listener of the process.
RunningIsDependent ==
    \A g \in Gens : pstate[g] = "run" =>
        \A s \in Sources : (alive[s] /\ InSeq(deps[s], g)) \/ InSeq(marking[s], g)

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
\* alive. The process of a source with no use also stops.
UnusedStops ==
    /\ \A g \in Gens : (pstate[g] = "run" /\ ~Used(g)) ~> (pstate[g] # "run" \/ Used(g))
    /\ \A s \in Sources : SourceUnused(s) ~> ~SourceUnused(s)
=============================================================================
