---------------------------- MODULE GovernorLife ----------------------------
(* The process of a governor of Web.CountingGovernor.new/1.                 *)
(*                                                                          *)
(* The struct of the governor is a value: its capacity and a reference. It  *)
(* has no process while no token is in use and no acquisition waits: the    *)
(* state of the governor is then its capacity, which each copy has. Each    *)
(* copy can be in a different process, and all the copies are one governor: *)
(* the process registers itself in a registry, with the reference as its    *)
(* key. An acquisition of a caller:                                         *)
(*   1. looks in the registry. With a live process, the caller gives the    *)
(*      acquisition to it, and waits for the answer;                        *)
(*   2. with no live process, the caller starts one. The new process        *)
(*      registers the key before its start continues: thus one start wins,  *)
(*      and each other start gives the process of the winner. The start     *)
(*      handles the acquisition of the caller;                              *)
(*   3. a process that stopped before it handled the acquisition gives no   *)
(*      answer: the caller looks again.                                     *)
(*                                                                          *)
(* The process monitors each waiter in its queue and each holder. It stops  *)
(* when no token is in use and nothing waits. Acquisition.tla has the way   *)
(* of an acquisition to its promise.                                        *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Callers,    \* the processes that have a copy of the governor
    Calls,      \* the largest number of acquisitions of one caller
    MaxGen,     \* the largest number of processes that start
    Size,       \* the capacity of the governor
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    pstate,     \* pstate[g] is the state of process g: "none", "init",
                \* "run", or "stopped"
    key,        \* the process that has the key in the registry, or 0
    starter,    \* starter[g] is the caller that started process g, or
                \* "none"
    held,       \* held[g] is the set of the callers with a token of g
    queue,      \* queue[g] is the sequence of the callers that wait at g
    live,       \* the callers that are alive
    pc,         \* pc[c] is the step of caller c: "idle", "look", "start",
                \* "starting", "call", "wait", or "token"
    found,      \* found[c] is the process that caller c uses, or 0
    calls       \* calls[c] is the number of the acquisitions of caller c

vars == <<pstate, key, starter, held, queue, live, pc, found, calls>>

Gens == 1..MaxGen
Steps == {"idle", "look", "start", "starting", "call", "wait", "token"}

Alive(g) == g \in Gens /\ pstate[g] \in {"init", "run"}
Started == {g \in Gens : pstate[g] # "none"}
InQueue(c, g) == \E i \in 1..Len(queue[g]) : queue[g][i] = c

Init ==
    /\ pstate = [g \in Gens |-> "none"]
    /\ key = 0
    /\ starter = [g \in Gens |-> "none"]
    /\ held = [g \in Gens |-> {}]
    /\ queue = [g \in Gens |-> <<>>]
    /\ live = Callers
    /\ pc = [c \in Callers |-> "idle"]
    /\ found = [c \in Callers |-> 0]
    /\ calls = [c \in Callers |-> 0]

-----------------------------------------------------------------------------
\* The caller

Begin(c) ==
    /\ c \in live /\ pc[c] = "idle" /\ calls[c] < Calls
    /\ calls' = [calls EXCEPT ![c] = @ + 1]
    /\ pc' = [pc EXCEPT ![c] = "look"]
    /\ UNCHANGED <<pstate, key, starter, held, queue, live, found>>

UsesRegistry == Bug # "no_registry"

Look(c) ==
    /\ c \in live /\ pc[c] = "look"
    /\ IF UsesRegistry /\ Alive(key)
          THEN /\ found' = [found EXCEPT ![c] = key]
               /\ pc' = [pc EXCEPT ![c] = "call"]
          ELSE /\ pc' = [pc EXCEPT ![c] = "start"]
               /\ UNCHANGED found
    /\ UNCHANGED <<pstate, key, starter, held, queue, live, calls>>

\* The start of a process. When a live process has the key, the start gives
\* that process.
Start(c) ==
    /\ c \in live /\ pc[c] = "start"
    /\ IF UsesRegistry /\ Alive(key)
          THEN /\ found' = [found EXCEPT ![c] = key]
               /\ pc' = [pc EXCEPT ![c] = "call"]
               /\ UNCHANGED <<pstate, key, starter>>
          ELSE LET g == Cardinality(Started) + 1 IN
               /\ g <= MaxGen
               /\ pstate' = [pstate EXCEPT ![g] = "init"]
               /\ starter' = [starter EXCEPT ![g] = c]
               /\ key' = g
               /\ found' = [found EXCEPT ![c] = g]
               /\ pc' = [pc EXCEPT ![c] = "starting"]
    /\ UNCHANGED <<held, queue, live, calls>>

\* Process g gets the acquisition of caller c.
Get(c, g) ==
    IF Cardinality(held[g]) < Size
    THEN /\ held' = [held EXCEPT ![g] = @ \cup {c}]
         /\ pc' = [pc EXCEPT ![c] = "token"]
         /\ UNCHANGED queue
    ELSE /\ queue' = [queue EXCEPT ![g] = Append(@, c)]
         /\ pc' = [pc EXCEPT ![c] = "wait"]
         /\ UNCHANGED held

\* The caller gives its acquisition to the process, and waits for the
\* answer. A process answers after its start. With the bug "no_answer", the
\* caller does not wait: a process that stopped loses the acquisition.
Call(c) ==
    /\ c \in live /\ pc[c] = "call"
    /\ LET g == found[c] IN
       /\ pstate[g] # "init"
       /\ IF pstate[g] = "run"
             THEN Get(c, g)
             ELSE /\ pc' = [pc EXCEPT ![c] =
                       IF Bug = "no_answer" THEN "wait" ELSE "look"]
                  /\ UNCHANGED <<held, queue>>
    /\ UNCHANGED <<pstate, key, starter, live, found, calls>>

-----------------------------------------------------------------------------
\* The process of the governor

\* The end of the start: the process handles the acquisition of its
\* starter. The monitor of a waiter that stopped gives the stop at once.
Ready(g) ==
    /\ pstate[g] = "init"
    /\ pstate' = [pstate EXCEPT ![g] = "run"]
    /\ IF starter[g] \in live
          THEN Get(starter[g], g)
          ELSE UNCHANGED <<held, queue, pc>>
    /\ UNCHANGED <<key, starter, live, found, calls>>

\* Caller c leaves process g. Its token goes to the first waiter.
Leave(c, g) ==
    LET q == SelectSeq(queue[g], LAMBDA d : d # c)
        h == held[g] \ {c} IN
    IF q # <<>> /\ Cardinality(h) < Size
    THEN /\ held' = [held EXCEPT ![g] = h \cup {Head(q)}]
         /\ queue' = [queue EXCEPT ![g] = Tail(q)]
         /\ pc' = [pc EXCEPT ![c] = "idle", ![Head(q)] = "token"]
    ELSE /\ held' = [held EXCEPT ![g] = h]
         /\ queue' = [queue EXCEPT ![g] = q]
         /\ pc' = [pc EXCEPT ![c] = "idle"]

Release(c) ==
    /\ c \in live /\ pc[c] = "token"
    /\ IF pstate[found[c]] = "run"
          THEN Leave(c, found[c])
          ELSE /\ pc' = [pc EXCEPT ![c] = "idle"]
               /\ UNCHANGED <<held, queue>>
    /\ UNCHANGED <<pstate, key, starter, live, found, calls>>

\* The abort of an acquisition that waits.
Abort(c) ==
    /\ c \in live /\ pc[c] = "wait" /\ pstate[found[c]] = "run"
    /\ Leave(c, found[c])
    /\ UNCHANGED <<pstate, key, starter, live, found, calls>>

\* Caller c stops. The monitor of its process gives the stop.
CallerStop(c) ==
    /\ c \in live
    /\ live' = live \ {c}
    /\ IF pc[c] \in {"wait", "token"} /\ pstate[found[c]] = "run"
          THEN Leave(c, found[c])
          ELSE /\ pc' = [pc EXCEPT ![c] = "idle"]
               /\ UNCHANGED <<held, queue>>
    /\ UNCHANGED <<pstate, key, starter, found, calls>>

Unused(g) ==
    /\ (held[g] = {} \/ Bug = "stop_with_token")
    /\ (queue[g] = <<>> \/ Bug = "stop_with_waiter")

\* The key stays in the registry until a new process takes it: a look gives
\* only a live process.
Stop(g) ==
    /\ pstate[g] = "run" /\ Unused(g) /\ Bug # "no_stop"
    /\ pstate' = [pstate EXCEPT ![g] = "stopped"]
    /\ UNCHANGED <<key, starter, held, queue, live, pc, found, calls>>

-----------------------------------------------------------------------------

CallerSteps(c) == Look(c) \/ Start(c) \/ Call(c)

Next ==
    \/ \E c \in Callers :
          Begin(c) \/ CallerSteps(c) \/ Release(c) \/ Abort(c) \/ CallerStop(c)
    \/ \E g \in Gens : Ready(g) \/ Stop(g)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A c \in Callers : WF_vars(CallerSteps(c)) /\ WF_vars(Release(c))
    /\ \A g \in Gens : WF_vars(Ready(g)) /\ WF_vars(Stop(g))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ pstate \in [Gens -> {"none", "init", "run", "stopped"}]
    /\ key \in 0..MaxGen
    /\ held \in [Gens -> SUBSET Callers]
    /\ live \subseteq Callers
    /\ pc \in [Callers -> Steps]
    /\ found \in [Callers -> 0..MaxGen]
    /\ calls \in [Callers -> 0..Calls]

\* All the copies use one process.
OneProcess == Cardinality({g \in Gens : Alive(g)}) <= 1

\* The limit is for all the callers, and not for each process.
Limit == Cardinality({c \in Callers : pc[c] = "token"}) <= Size

\* A process starts only for an acquisition.
LazyStart == Started # {} => \E c \in Callers : calls[c] > 0

\* A caller that waits is in the queue of a live process, and a token in use
\* is a token of a live process. Thus no acquisition is lost.
NoLostCaller ==
    \A c \in Callers :
        /\ pc[c] = "wait" => Alive(found[c]) /\ InQueue(c, found[c])
        /\ pc[c] = "token" => Alive(found[c]) /\ c \in held[found[c]]

\* Each acquisition gets its token, is aborted, or its caller stops.
EachEnds ==
    \A c \in Callers : (pc[c] \notin {"idle", "token"}) ~> (pc[c] \in {"idle", "token"})

\* A process with no use stops.
UnusedStops ==
    \A g \in Gens :
        (pstate[g] = "run" /\ held[g] = {} /\ queue[g] = <<>>)
            ~> (pstate[g] = "stopped" \/ held[g] # {} \/ queue[g] # <<>>)
=============================================================================
