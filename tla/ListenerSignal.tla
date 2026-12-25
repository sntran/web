---------------------------- MODULE ListenerSignal ----------------------------
(* The abort algorithm of a listener with the option signal, as the steps   *)
(* "add an event listener" of the DOM Standard specify: the abort of the    *)
(* signal removes the listener. The signal S has no process until an        *)
(* operation needs one, and its process stops when it has no use (see      *)
(* LazySignal.tla).                                                         *)
(*                                                                          *)
(* The adders add a listener with S to a target. All the adders give the    *)
(* same type, callback, and capture: each target has one listener at most. *)
(* The store of a target keeps its listener. The listener of a target of    *)
(* the set Linger (a target of EventTarget.new/0, or a signal) belongs to   *)
(* each adder that added it, and goes away when all of them stopped. The    *)
(* listener of a different target (a message port, a broadcast channel, an  *)
(* event source, a WebSocket) stays until a process removes it.             *)
(*                                                                          *)
(* An add has three steps, in the adder:                                    *)
(*   1. The adder adds the algorithm to S, with a new token. The algorithm  *)
(*      belongs to the target: S monitors the process of the target, and   *)
(*      removes the algorithms of the target when it stops. S that aborted *)
(*      takes no algorithm, and the add ends.                              *)
(*   2. The adder gives the handle of the algorithm (the process of S and   *)
(*      the token) to the store with the add of the listener. The store     *)
(*      reads the state of S first, with no message to its process. S that  *)
(*      aborted takes no listener. Else the store keeps the handle with a   *)
(*      new listener. For S that aborted, for a listener that the store has *)
(*      already, and for a store that stopped, the adder removes the new    *)
(*      algorithm.                                                          *)
(*   3. S can abort after step 1, and run the algorithm before step 2: the  *)
(*      algorithm then finds no listener. The abort changes the state of S  *)
(*      before a process runs an algorithm: thus the read of step 2 finds   *)
(*      the abort, and the store takes no listener. S on a different node   *)
(*      (the constant Remote) needs a call for a read: the store does not   *)
(*      read it. Thus the adder also reads S after step 2, and removes the  *)
(*      listener when S aborted.                                            *)
(*                                                                          *)
(* Each remove of a listener in its store sends a cast with the token to S: *)
(* a remove by a different process (removeEventListener, or a listener with *)
(* once that runs), the stop of the adders of a Linger target, and the      *)
(* algorithm itself. The store never waits for S. S removes the algorithm   *)
(* of the token, and the monitor of its owner when the owner has no other   *)
(* algorithm. Only the token removes an algorithm.                          *)
(*                                                                          *)
(* The abort of S takes the algorithms, and the process that aborts S runs  *)
(* them: each one removes the listener of its token from its store. The     *)
(* process of S then stops. A cast to a process that stopped is lost.       *)
(*                                                                          *)
(* An adder can stop at each time. An adder that stops between step 1 and   *)
(* the end of step 3 leaves an orphan: an algorithm with no listener (until *)
(* the stop of the target or the abort), or, for S on a different node      *)
(* that aborted before step 2, a listener that the abort did not remove. No *)
(* other process knows of the add. The properties name these orphans. For   *)
(* S on the node of the store, the abort removes each listener of S.        *)
(*                                                                          *)
(* The engine of a Web.WebSocketStream is a target with one listener of     *)
(* this kind, the opening handshake: the engine removes the algorithm at    *)
(* the end of the handshake, and the signal removes it at the stop of the   *)
(* engine.                                                                  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The value "adder_owner" is the rule before the fix   *)
(* for a target of new/0 and a signal: the algorithm belonged to the adder, *)
(* not to the target. With "drop_at_adder_stop", the algorithm belongs to   *)
(* the target, and the stop of the adder also removes it: then the abort    *)
(* does not remove a listener that a different adder keeps on the target.   *)
(* With "no_store_check", the store does not read S at the add, as before   *)
(* the follow-up of audit M-11: an adder that stops after step 2 then       *)
(* leaves a listener after the abort.                                       *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,      \* the adders
    Targets,    \* the targets
    Linger,     \* the targets whose listener belongs to its adders
    MaxAdds,    \* the largest number of adds of each adder
    Remote,     \* TRUE when S is on a different node than the stores
    Bug         \* "none", or the name of a rule to remove

ASSUME Remote \in BOOLEAN

VARIABLES
    live,       \* the adders that are alive
    pc,         \* pc[p]: the step of the add of p: "idle", "alg", or "added"
    tgt,        \* tgt[p]: the target of the last add of p
    adds,       \* adds[p]: the number of adds of p
    talive,     \* talive[t]: TRUE while the process of target t is alive
    ltok,       \* ltok[t]: the token of the handle of the listener of t, or
                \* NoTok when t has no listener
    lown,       \* lown[t]: the adders that the listener of t belongs to
    sdowns,     \* the messages :DOWN of the adders to the stores: <<t, p>>
    algs,       \* the abort algorithms of S: records with the token, the
                \* target, and the owner
    mons,       \* the owners that S monitors
    downs,      \* the messages :DOWN of the owners to S
    casts,      \* the casts to S: the tokens of the algorithms to remove
    aborted,    \* TRUE after the abort of S
    proc,       \* the process of S: "none", "run", or "stopping"
    running,    \* the algorithms that the process that aborts S did not run
    orphans     \* the tokens of the adds whose adder stopped in the add

vars == <<live, pc, tgt, adds, talive, ltok, lown, sdowns, algs, mons, downs, casts,
          aborted, proc, running, orphans>>

Tokens == Procs \X (1..MaxAdds)
\* The value of ltok[t] for a target with no listener.
NoTok == <<"none", 0>>
\* With the bug "handle_after_add", the value of ltok[t] for a listener
\* whose store did not get the handle yet.
NoHandle == <<"no_handle", 0>>
Owners == Procs \cup Targets
Algorithms == [tok : Tokens, target : Targets, owner : Owners]

\* The token of the last add of p.
Tok(p) == <<p, adds[p]>>

\* The owner of an algorithm. With the bug "adder_owner", the adder.
Owner(p, t) == IF Bug = "adder_owner" THEN p ELSE t

\* S monitors the owner of each algorithm. With the bug "no_target_monitor",
\* S does not monitor a target.
Monitors(o) == ~(Bug = "no_target_monitor" /\ o \in Targets)

Init ==
    /\ live = Procs
    /\ pc = [p \in Procs |-> "idle"]
    /\ tgt = [p \in Procs |-> CHOOSE t \in Targets : TRUE]
    /\ adds = [p \in Procs |-> 0]
    /\ talive = [t \in Targets |-> TRUE]
    /\ ltok = [t \in Targets |-> NoTok]
    /\ lown = [t \in Targets |-> {}]
    /\ sdowns = {}
    /\ algs = {}
    /\ mons = {}
    /\ downs = {}
    /\ casts = {}
    /\ aborted = FALSE
    /\ proc = "none"
    /\ running = {}
    /\ orphans = {}

-----------------------------------------------------------------------------
\* The stores

\* The cast of a store that removes a listener with the handle of token T.
\* With the bug "no_cast", the store sends no cast.
Release(T) == IF Bug = "no_cast" \/ T \notin Tokens THEN casts ELSE casts \cup {T}

\* The store of t removes its listener.
Drop(t) ==
    /\ ltok' = [ltok EXCEPT ![t] = NoTok]
    /\ lown' = [lown EXCEPT ![t] = {}]
    /\ casts' = Release(ltok[t])

\* The store of t removes the listener of token T, when it has it.
RemoveTok(t, T) ==
    IF talive[t] /\ ltok[t] = T THEN Drop(t) ELSE UNCHANGED <<ltok, lown, casts>>

\* A different process removes the listener of t: removeEventListener, or a
\* listener with once that runs.
Remove(t) ==
    /\ talive[t] /\ ltok[t] # NoTok
    /\ Drop(t)
    /\ UNCHANGED <<live, pc, tgt, adds, talive, sdowns, algs, mons, downs, aborted, proc,
                   running, orphans>>

\* The store of a Linger target gets the stop of adder p: the listener goes
\* away when it belongs to no other adder.
StoreDown(t, p) ==
    /\ <<t, p>> \in sdowns
    /\ sdowns' = sdowns \ {<<t, p>>}
    /\ IF talive[t] /\ p \in lown[t]
          THEN IF lown[t] = {p}
                  THEN Drop(t)
                  ELSE /\ lown' = [lown EXCEPT ![t] = @ \ {p}]
                       /\ UNCHANGED <<ltok, casts>>
          ELSE UNCHANGED <<ltok, lown, casts>>
    /\ UNCHANGED <<live, pc, tgt, adds, talive, algs, mons, downs, aborted, proc, running,
                   orphans>>

\* The process of target t stops, with its listener: a message port that
\* closes, a WebSocket that closes. A Linger target stops only when it has
\* no listener.
StopTarget(t) ==
    /\ talive[t]
    /\ t \in Linger => ltok[t] = NoTok
    /\ talive' = [talive EXCEPT ![t] = FALSE]
    /\ ltok' = [ltok EXCEPT ![t] = NoTok]
    /\ lown' = [lown EXCEPT ![t] = {}]
    /\ sdowns' = {d \in sdowns : d[1] # t}
    /\ downs' = IF t \in mons THEN downs \cup {t} ELSE downs
    /\ UNCHANGED <<live, pc, tgt, adds, algs, mons, casts, aborted, proc, running, orphans>>

-----------------------------------------------------------------------------
\* The adders

\* Step 1: the algorithm. A signal with no process starts one. A target
\* that stopped gives a message :DOWN at once.
AddAlgorithm(p, t) ==
    /\ p \in live /\ pc[p] = "idle" /\ adds[p] < MaxAdds
    /\ adds' = [adds EXCEPT ![p] = @ + 1]
    /\ tgt' = [tgt EXCEPT ![p] = t]
    /\ IF aborted
          THEN UNCHANGED <<pc, algs, mons, downs, proc>>
          ELSE LET o == Owner(p, t) IN
               /\ algs' = algs \cup {[tok |-> <<p, adds[p] + 1>>, target |-> t, owner |-> o]}
               /\ mons' = IF Monitors(o) THEN mons \cup {o} ELSE mons
               /\ downs' = IF Monitors(o) /\ o \in Targets /\ ~talive[t]
                              THEN downs \cup {o} ELSE downs
               /\ proc' = "run"
               /\ pc' = [pc EXCEPT ![p] = "alg"]
    /\ UNCHANGED <<live, talive, ltok, lown, sdowns, casts, aborted, running, orphans>>

\* The store reads S at the add, with no message. S on a different node
\* needs a call: the store does not read it. With the bug "no_store_check",
\* the store does not read S.
StoreReads == ~Remote /\ Bug # "no_store_check"

\* Step 2: the add of the listener with the handle. The store reads S first:
\* S that aborted takes no listener, and the adder removes the new
\* algorithm. The read and the add are one step of the store: the request
\* of an algorithm comes before it or after it. With the bug
\* "no_remove_on_exists", the adder does not remove the new algorithm of a
\* listener that the store has already.
AddListener(p) ==
    /\ p \in live /\ pc[p] = "alg"
    /\ LET t == tgt[p] IN
       IF talive[t] /\ aborted /\ StoreReads
          THEN /\ casts' = casts \cup {Tok(p)}
               /\ pc' = [pc EXCEPT ![p] = "idle"]
               /\ UNCHANGED <<ltok, lown>>
       ELSE IF talive[t] /\ ltok[t] = NoTok
          THEN /\ ltok' = [ltok EXCEPT ![t] = IF Bug = "handle_after_add" THEN NoHandle
                                                ELSE Tok(p)]
               /\ lown' = [lown EXCEPT ![t] = {p}]
               /\ pc' = [pc EXCEPT ![p] = "added"]
               /\ UNCHANGED casts
          ELSE /\ lown' = IF talive[t] THEN [lown EXCEPT ![t] = @ \cup {p}] ELSE lown
               /\ casts' = IF Bug = "no_remove_on_exists" THEN casts ELSE casts \cup {Tok(p)}
               /\ pc' = [pc EXCEPT ![p] = "idle"]
               /\ UNCHANGED ltok
    /\ UNCHANGED <<live, tgt, adds, talive, sdowns, algs, mons, downs, aborted, proc,
                   running, orphans>>

\* Step 3: the read of S after the add. Only S on a different node needs
\* it: for S on the node of the store, the read of step 2 finds each abort
\* that comes before the add. With the bug "no_post_check", the adder does
\* not read S. With the bug "handle_after_add", the store gets
\* the handle only now, in a different request: a listener that went away
\* before it does not take the handle, and the algorithm stays.
Check(p) ==
    /\ p \in live /\ pc[p] = "added"
    /\ pc' = [pc EXCEPT ![p] = "idle"]
    /\ LET t == tgt[p] IN
       IF Bug = "handle_after_add"
          THEN IF talive[t] /\ ltok[t] = NoHandle
                  THEN /\ ltok' = [ltok EXCEPT ![t] = Tok(p)]
                       /\ UNCHANGED <<lown, casts>>
                  ELSE UNCHANGED <<ltok, lown, casts>>
       ELSE IF aborted /\ Bug # "no_post_check"
          THEN RemoveTok(t, Tok(p))
          ELSE UNCHANGED <<ltok, lown, casts>>
    /\ UNCHANGED <<live, tgt, adds, talive, sdowns, algs, mons, downs, aborted, proc,
                   running, orphans>>

\* Adder p stops. The stores of the Linger targets of its listeners get a
\* message :DOWN, and S gets one when it monitors p.
Kill(p) ==
    /\ p \in live
    /\ live' = live \ {p}
    /\ orphans' = IF pc[p] \in {"alg", "added"} THEN orphans \cup {Tok(p)} ELSE orphans
    /\ sdowns' = sdowns \cup {<<t, p>> : t \in {u \in Linger : talive[u] /\ p \in lown[u]}}
    /\ downs' = IF p \in mons \/ (Bug = "drop_at_adder_stop" /\ \E a \in algs : a.tok[1] = p)
                  THEN downs \cup {p} ELSE downs
    /\ UNCHANGED <<pc, tgt, adds, talive, ltok, lown, algs, mons, casts, aborted, proc,
                   running>>

-----------------------------------------------------------------------------
\* The signal S

\* S removes the algorithm of token T, and the monitor of each owner with
\* no other algorithm: the message :DOWN of that monitor goes away too. With
\* the bug "no_demonitor", the monitor stays. A process that aborted
\* ignores the cast.
SignalCast(T) ==
    /\ T \in casts
    /\ casts' = casts \ {T}
    /\ IF proc = "run"
          THEN LET gone == {a \in algs : a.tok = T}
                   rest == algs \ gone
                   free == {a.owner : a \in gone} \ {a.owner : a \in rest}
               IN /\ algs' = rest
                  /\ mons' = IF Bug = "no_demonitor" THEN mons ELSE mons \ free
                  /\ downs' = IF Bug = "no_demonitor" THEN downs ELSE downs \ free
          ELSE UNCHANGED <<algs, mons, downs>>
    /\ UNCHANGED <<live, pc, tgt, adds, talive, ltok, lown, sdowns, aborted, proc, running,
                   orphans>>

\* S gets the stop of owner o: the algorithms of o go away. With the bug
\* "drop_at_adder_stop", the algorithms that adder o added go away too.
SignalDown(o) ==
    /\ o \in downs
    /\ downs' = downs \ {o}
    /\ IF proc = "run"
          THEN /\ algs' = {a \in algs : ~(a.owner = o /\ o \in mons)
                                      /\ ~(Bug = "drop_at_adder_stop" /\ a.tok[1] = o)}
               /\ mons' = mons \ {o}
          ELSE UNCHANGED <<algs, mons>>
    /\ UNCHANGED <<live, pc, tgt, adds, talive, ltok, lown, sdowns, casts, aborted, proc,
                   running, orphans>>

\* With the bug "guessable", a different process removes an algorithm with
\* a number that it guesses. In the design, a message with no token of S
\* changes nothing.
Guess(a) ==
    /\ Bug = "guessable"
    /\ proc = "run" /\ a \in algs
    /\ algs' = algs \ {a}
    /\ UNCHANGED <<live, pc, tgt, adds, talive, ltok, lown, sdowns, mons, downs, casts,
                   aborted, proc, running, orphans>>

\* The abort: S takes its algorithms and its monitors go away. With no
\* process, S has no algorithm. The store of the aborts marks S before the
\* process of S takes the algorithms: the mark is there before a process
\* runs an algorithm. An algorithm that comes between these two steps runs
\* also: thus the model has one step for both. The reads of a dependent S
\* read its source, which has its mark first.
Abort ==
    /\ ~aborted
    /\ aborted' = TRUE
    /\ IF proc = "run"
          THEN /\ running' = algs
               /\ algs' = {}
               /\ mons' = {}
               /\ downs' = {}
               /\ proc' = "stopping"
          ELSE UNCHANGED <<running, algs, mons, downs, proc>>
    /\ UNCHANGED <<live, pc, tgt, adds, talive, ltok, lown, sdowns, casts, orphans>>

\* The process that aborts S runs one algorithm: a call to the store of its
\* target.
RunAlgorithm(a) ==
    /\ a \in running
    /\ running' = running \ {a}
    /\ RemoveTok(a.target, a.tok)
    /\ UNCHANGED <<live, pc, tgt, adds, talive, sdowns, algs, mons, downs, aborted, proc,
                   orphans>>

\* The steps of the abort end: the process of S stops.
AbortEnd ==
    /\ proc = "stopping" /\ running = {}
    /\ proc' = "none"
    /\ casts' = {}
    /\ downs' = {}
    /\ UNCHANGED <<live, pc, tgt, adds, talive, ltok, lown, sdowns, algs, mons, aborted,
                   running, orphans>>

\* The process of S has no use: no algorithm and no monitor. It stops.
Expire ==
    /\ proc = "run" /\ ~aborted /\ algs = {} /\ mons = {}
    /\ proc' = "none"
    /\ casts' = {}
    /\ downs' = {}
    /\ UNCHANGED <<live, pc, tgt, adds, talive, ltok, lown, sdowns, algs, mons, aborted,
                   running, orphans>>

-----------------------------------------------------------------------------

Next ==
    \/ \E p \in Procs, t \in Targets : AddAlgorithm(p, t)
    \/ \E p \in Procs : AddListener(p) \/ Check(p) \/ Kill(p)
    \/ \E t \in Targets : Remove(t) \/ StopTarget(t)
    \/ \E t \in Targets, p \in Procs : StoreDown(t, p)
    \/ \E T \in Tokens : SignalCast(T)
    \/ \E o \in Owners : SignalDown(o)
    \/ \E a \in Algorithms : Guess(a) \/ RunAlgorithm(a)
    \/ Abort \/ AbortEnd \/ Expire
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A p \in Procs : WF_vars(AddListener(p)) /\ WF_vars(Check(p))
    /\ \A t \in Targets, p \in Procs : WF_vars(StoreDown(t, p))
    /\ \A T \in Tokens : WF_vars(SignalCast(T))
    /\ \A o \in Owners : WF_vars(SignalDown(o))
    /\ WF_vars(\E a \in Algorithms : RunAlgorithm(a))
    /\ WF_vars(AbortEnd) /\ WF_vars(Expire)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ live \subseteq Procs
    /\ pc \in [Procs -> {"idle", "alg", "added"}]
    /\ tgt \in [Procs -> Targets]
    /\ adds \in [Procs -> 0..MaxAdds]
    /\ talive \in [Targets -> BOOLEAN]
    /\ ltok \in [Targets -> Tokens \cup {NoTok, NoHandle}]
    /\ lown \in [Targets -> SUBSET Procs]
    /\ sdowns \subseteq Targets \X Procs
    /\ algs \subseteq Algorithms
    /\ mons \subseteq Owners
    /\ downs \subseteq Owners
    /\ casts \subseteq Tokens
    /\ aborted \in BOOLEAN
    /\ proc \in {"none", "run", "stopping"}
    /\ running \subseteq Algorithms
    /\ orphans \subseteq Tokens

\* No message waits, and no add runs.
Quiet ==
    /\ casts = {} /\ downs = {} /\ sdowns = {} /\ running = {}
    /\ proc # "stopping"
    /\ \A p \in live : pc[p] = "idle"

\* The listener of the algorithm is on its target, and the target is alive.
Holds(a) == talive[a.target] /\ ltok[a.target] = a.tok

\* After the messages: each algorithm of S is the algorithm of a listener
\* that is on a live target, or an orphan of a live target. Thus S has one
\* algorithm at most for each listener that is on a target now, and for
\* each add whose adder stopped in the add.
NoStaleAlgorithm ==
    Quiet => \A a \in algs : Holds(a) \/ (a.tok \in orphans /\ talive[a.target])

\* After the steps of the abort: no live target has a listener of S, also
\* when an adder stopped in its add. For S on a different node, the store
\* does not read S: the listener of an adder that stopped in its add can
\* stay, an orphan.
AbortRemoves ==
    (aborted /\ Quiet) =>
        \A t \in Targets : (talive[t] /\ ltok[t] # NoTok) => (Remote /\ ltok[t] \in orphans)

\* The process of S has no use: each algorithm is for a listener that went
\* away, and is not an orphan.
NoUse == proc = "run" /\ ~aborted /\ \A a \in algs : ~Holds(a) /\ a.tok \notin orphans

\* A process of S with no use stops, or gets a use again.
UnusedStops == NoUse ~> (proc # "run" \/ ~NoUse)
=============================================================================
