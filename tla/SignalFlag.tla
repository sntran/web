------------------------------ MODULE SignalFlag ------------------------------
(* The source of the signal of a request that the plug Web serves: a flag,  *)
(* and a signal with a process only for a use that needs one.               *)
(*                                                                          *)
(* Most handlers do not use the signal of the request. Thus the exchange    *)
(* starts no process for it. The signal of the request is a lazy signal     *)
(* (see LazySignal.tla), and its source has two parts:                      *)
(*   * the flag, an array of one number. W, the watcher of the exchange     *)
(*     (see ServerExchange.tla), sets the flag at the abort, one time. Each *)
(*     process can read the flag, also after the stop of W;                 *)
(*   * the signal with a process. W starts it for the first question of a   *)
(*     user, and gives it to each user that asks.                           *)
(*                                                                          *)
(* A user is a process that waits for the abort, for example the process of *)
(* a fetch, or the process of the lazy signal that has a listener. It:      *)
(*   1. sends its question to W, and monitors W;                            *)
(*   2. gets the signal from W, and subscribes to it. After the abort, and  *)
(*      after the end of the exchange, W gives no signal. After the stop of *)
(*      W, the monitor gives the stop;                                      *)
(*   3. with no signal, it reads the flag now, not before. The flag cannot  *)
(*      change any more: with the flag, the signal is aborted. With no      *)
(*      flag, no abort can come.                                            *)
(*                                                                          *)
(* W first sets the flag, and then aborts the signal with the process:      *)
(* thus code that sees the abort also reads the flag.                       *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The value "eager" is the design before: the exchange *)
(* starts the process.                                                      *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Users,      \* the processes that wait for the abort
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    w,          \* W: "run", "ended" (the exchange ended, and a promise of
                \* the event keeps W), or "stopped"
    flag,       \* TRUE after W set the flag
    signal,     \* the signal with a process: "none", "open", or "aborted"
    abort,      \* the abort of W: "none", "steps" (the signal gets its
                \* abort), or "done"
    asks,       \* the users whose question W did not read
    answer,     \* answer[u] is the answer to user u: "none", "signal",
                \* "nil", or "stop" (the message of the monitor)
    pc,         \* pc[u] is the step of user u: "idle", "wait",
                \* "subscribe", "read", or its result: "open" (it has a
                \* subscription), "aborted", or "never" (no abort can come)
    early       \* early[u] is the flag at the question of user u, for the
                \* bug "read_before_answer"

vars == <<w, flag, signal, abort, asks, answer, pc, early>>

Init ==
    /\ w = "run"
    /\ flag = FALSE
    /\ signal = IF Bug = "eager" THEN "open" ELSE "none"
    /\ abort = "none"
    /\ asks = {}
    /\ answer = [u \in Users |-> "none"]
    /\ pc = [u \in Users |-> "idle"]
    /\ early = [u \in Users |-> FALSE]

-----------------------------------------------------------------------------
\* The users

\* The question. The monitor of a W that stopped gives the stop at once.
\* With the bug "no_monitor", the user gets no message for the stop of W.
Ask(u) ==
    /\ pc[u] = "idle"
    /\ pc' = [pc EXCEPT ![u] = "wait"]
    /\ early' = [early EXCEPT ![u] = flag]
    /\ IF w = "stopped"
       THEN /\ answer' = IF Bug = "no_monitor" THEN answer
                         ELSE [answer EXCEPT ![u] = "stop"]
            /\ UNCHANGED asks
       ELSE /\ asks' = asks \cup {u}
            /\ UNCHANGED answer
    /\ UNCHANGED <<w, flag, signal, abort>>

\* The user gets its answer. With the bug "stop_is_abort", it takes no
\* signal as an abort. With the bug "stop_is_open", it takes it as the end
\* of an exchange with no abort.
TakeAnswer(u) ==
    /\ pc[u] = "wait"
    /\ answer[u] # "none"
    /\ pc' = [pc EXCEPT ![u] =
          IF answer[u] = "signal" THEN "subscribe"
          ELSE IF Bug = "stop_is_abort" THEN "aborted"
          ELSE IF Bug = "stop_is_open" THEN "never"
          ELSE "read"]
    /\ UNCHANGED <<w, flag, signal, abort, asks, answer, early>>

Subscribe(u) ==
    /\ pc[u] = "subscribe"
    /\ pc' = [pc EXCEPT ![u] = IF signal = "aborted" THEN "aborted" ELSE "open"]
    /\ UNCHANGED <<w, flag, signal, abort, asks, answer, early>>

\* The read of the flag, after the answer.
ReadFlag(u) ==
    /\ pc[u] = "read"
    /\ LET value == IF Bug = "read_before_answer" THEN early[u] ELSE flag IN
       pc' = [pc EXCEPT ![u] = IF value THEN "aborted" ELSE "never"]
    /\ UNCHANGED <<w, flag, signal, abort, asks, answer, early>>

\* The signal tells its subscribers of its abort.
Told(u) ==
    /\ pc[u] = "open"
    /\ signal = "aborted"
    /\ pc' = [pc EXCEPT ![u] = "aborted"]
    /\ UNCHANGED <<w, flag, signal, abort, asks, answer, early>>

-----------------------------------------------------------------------------
\* W

\* W starts the signal for the first question. After the abort, and after
\* the end of the exchange, it gives no signal. With the bug
\* "start_after_abort", it starts a signal that gets no abort.
Answer(u) ==
    /\ w # "stopped"
    /\ u \in asks
    /\ asks' = asks \ {u}
    /\ IF w = "run" /\ (abort = "none" \/ Bug = "start_after_abort")
       THEN /\ signal' = IF signal = "none" THEN "open" ELSE signal
            /\ answer' = [answer EXCEPT ![u] = "signal"]
       ELSE /\ answer' = [answer EXCEPT ![u] = "nil"]
            /\ UNCHANGED signal
    /\ UNCHANGED <<w, flag, abort, pc, early>>

\* The abort: a read of the body failed, or the process of the conn stopped.
\* With the bug "flag_last", W sets the flag after the abort of the signal.
Abort ==
    /\ w = "run"
    /\ abort = "none"
    /\ abort' = IF signal = "none" THEN "done" ELSE "steps"
    /\ flag' = (Bug # "flag_last")
    /\ UNCHANGED <<w, signal, asks, answer, pc, early>>

\* A new process aborts the signal, and runs its listeners.
AbortSignal ==
    /\ abort = "steps"
    /\ abort' = "done"
    /\ signal' = "aborted"
    /\ UNCHANGED <<w, flag, asks, answer, pc, early>>

LateFlag ==
    /\ Bug = "flag_last"
    /\ abort = "done"
    /\ ~flag
    /\ flag' = TRUE
    /\ UNCHANGED <<w, signal, abort, asks, answer, pc, early>>

\* The end of the exchange: the response is complete, or an abort came.
End ==
    /\ w = "run"
    /\ w' = "ended"
    /\ UNCHANGED <<flag, signal, abort, asks, answer, pc, early>>

\* W stops after the promises of the event and after the listeners of the
\* abort. The questions that it did not read get the stop.
Stop ==
    /\ w = "ended"
    /\ abort # "steps"
    /\ Bug = "flag_last" /\ abort = "done" => flag
    /\ w' = "stopped"
    /\ asks' = {}
    /\ answer' = IF Bug = "no_monitor" THEN answer
                 ELSE [u \in Users |-> IF u \in asks THEN "stop" ELSE answer[u]]
    /\ UNCHANGED <<flag, signal, abort, pc, early>>

-----------------------------------------------------------------------------

UserSteps(u) == TakeAnswer(u) \/ Subscribe(u) \/ ReadFlag(u) \/ Told(u)

Next ==
    \/ \E u \in Users : Ask(u) \/ UserSteps(u) \/ Answer(u)
    \/ Abort \/ AbortSignal \/ LateFlag \/ End \/ Stop
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A u \in Users : WF_vars(UserSteps(u)) /\ WF_vars(Answer(u))
    /\ WF_vars(AbortSignal) /\ WF_vars(LateFlag) /\ WF_vars(Stop)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ w \in {"run", "ended", "stopped"}
    /\ flag \in BOOLEAN
    /\ signal \in {"none", "open", "aborted"}
    /\ abort \in {"none", "steps", "done"}
    /\ asks \subseteq Users
    /\ answer \in [Users -> {"none", "signal", "nil", "stop"}]
    /\ pc \in [Users -> {"idle", "wait", "subscribe", "read", "open", "aborted", "never"}]
    /\ early \in [Users -> BOOLEAN]

\* The signal has a process only after a user asked for it.
LazyStart == signal # "none" => \E u \in Users : pc[u] # "idle"

\* A user finds an abort only when the exchange aborted, and a read of the
\* flag then gives the same result.
AbortIsRead == \A u \in Users : pc[u] = "aborted" => flag

\* A user that finds that no abort can come is right, for all time.
NeverIsRight == \A u \in Users : pc[u] = "never" => (~flag /\ (abort = "none"))

\* Each question ends.
AskEnds == \A u \in Users : (pc[u] = "wait") ~> (pc[u] # "wait")

\* The abort reaches each user with a subscription.
AbortReachesUsers ==
    \A u \in Users : (abort # "none" /\ pc[u] = "open") ~> (pc[u] = "aborted")

\* No question keeps W.
WatcherStops == (w = "ended") ~> (w = "stopped")
=============================================================================
