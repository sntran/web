----------------------------- MODULE AbortSignal -----------------------------
(* The signal of a Web.AbortController, from its constructor to its abort.  *)
(*                                                                          *)
(* The signal is a value: its state is a flag that each process of the node *)
(* can read with no message. It has a process only while something waits    *)
(* for its abort: a subscriber, a listener, an abort algorithm, or a signal *)
(* that depends on it. LazySignal.tla has the copies that start a process   *)
(* at the same time.                                                        *)
(*                                                                          *)
(* The operation of a client that waits for the abort:                      *)
(*   1. With no process, the client starts one, which registers itself, and *)
(*      then reads the flag. An aborted signal stops it at once. Else the   *)
(*      client uses the process of the registry. The process stays for the  *)
(*      operation.                                                          *)
(*   2. The process gets the operation.                                     *)
(*                                                                          *)
(* One process of the node, the store, changes the flags. The process that  *)
(* aborts the signal, the aborter, gives the abort to it. The store:        *)
(*   1. claims the flag, and then takes the order of the abort (see         *)
(*      AbortOrder.tla). A read waits for the store while the flag is       *)
(*      claimed;                                                            *)
(*   2. writes the reason in its table, and then the flag;                  *)
(*   3. looks in the registry for the process of the signal, tells it the   *)
(*      abort, and gives its pid to the aborter.                            *)
(* The process registers itself before it reads the flag, and the store     *)
(* changes the flag before it looks for the process. Thus the process finds *)
(* the abort, or the store finds the process.                               *)
(*                                                                          *)
(* The process marks itself at the message of the store, or at the request  *)
(* of the aborter for the steps of the abort: the first of the two. It      *)
(* reads the flag first: a message of a different process has no effect.    *)
(* It tells the clients that wait, and stays while the aborter runs the     *)
(* steps (see AbortSteps.tla). It stops at their end, or at the stop of the *)
(* aborter. The store keeps the reason for the linger time, and while the   *)
(* signal has a process.                                                    *)
(*                                                                          *)
(* The store can stop at each step. The aborter then completes the abort    *)
(* itself, with the default reason. The model has one fault at most: the    *)
(* stop of the store, or the stop of the aborter.                           *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    Clients,    \* the processes that wait for the abort
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    flag,       \* the state of the signal: "open", "claimed", or "aborted"
    row,        \* TRUE while the store has the reason of the abort
    store,      \* the step of the store: "idle", "claimed", "written", or
                \* "down"
    request,    \* TRUE while the store has the request of the aborter
    looked,     \* TRUE when the first look of the store found the process:
                \* only the bug "look_first" uses it
    proc,       \* the process of the signal: "none", "hidden" (it is not in
                \* the registry), "init", "run", or "marked"
    msg,        \* TRUE while a message "aborted" is on its way to the
                \* process
    held,       \* TRUE while the process has the steps of the abort
    live,       \* the clients that are alive
    pc,         \* pc[c] is the step of client c: "idle", "look", "start",
                \* "join", "wait", or "done"
    keepers,    \* the clients whose operation keeps the process
    users,      \* the clients that wait on the process for the abort
    told,       \* the clients that got the abort
    aborter,    \* the step of the aborter: "idle", "call", "alone",
                \* "alone_look", "ask", "run", "done", or "stopped"
    fault       \* TRUE after the fault

vars == <<flag, row, store, request, looked, proc, msg, held, live, pc,
          keepers, users, told, aborter, fault>>

signal == <<flag, row, store, request, looked>>
process == <<proc, msg, held>>
clients == <<live, pc, keepers, users, told>>
others == <<aborter, fault>>

Init ==
    /\ flag = "open"
    /\ row = FALSE
    /\ store = "idle"
    /\ request = FALSE
    /\ looked = FALSE
    /\ proc = "none"
    /\ msg = FALSE
    /\ held = FALSE
    /\ live = Clients
    /\ pc = [c \in Clients |-> "idle"]
    /\ keepers = {}
    /\ users = {}
    /\ told = {}
    /\ aborter = "idle"
    /\ fault = FALSE

Registered == proc \in {"init", "run", "marked"}

-----------------------------------------------------------------------------
\* The clients

Begin(c) ==
    /\ c \in live /\ pc[c] = "idle"
    /\ pc' = [pc EXCEPT ![c] = "look"]
    /\ UNCHANGED <<signal, process, live, keepers, users, told, others>>

\* With no process, the client starts one. With the bug "read_first", the
\* new process reads the flag before it registers itself.
Start(c) ==
    /\ c \in live /\ pc[c] = "look" /\ proc = "none"
    /\ proc' = IF Bug = "read_first" THEN "hidden" ELSE "init"
    /\ pc' = [pc EXCEPT ![c] = "start"]
    /\ keepers' = {c}
    /\ UNCHANGED <<signal, msg, held, live, users, told, others>>

Join(c) ==
    /\ c \in live /\ pc[c] = "look" /\ Registered
    /\ pc' = [pc EXCEPT ![c] = "join"]
    /\ keepers' = keepers \cup {c}
    /\ UNCHANGED <<signal, process, live, users, told, others>>

\* The process gets the operation, and the client does not keep it any
\* more. A process that marked itself refuses the operation.
Add(c) ==
    /\ c \in live /\ pc[c] \in {"start", "join"} /\ proc \in {"run", "marked"}
    /\ IF proc = "run"
          THEN /\ users' = users \cup {c}
               /\ pc' = [pc EXCEPT ![c] = "wait"]
          ELSE /\ pc' = [pc EXCEPT ![c] = "done"]
               /\ UNCHANGED users
    /\ keepers' = keepers \ {c}
    /\ UNCHANGED <<signal, process, live, told, others>>

\* The client does not wait any more: it can wait again later.
Leave(c) ==
    /\ c \in live /\ pc[c] = "wait" /\ proc = "run"
    /\ users' = users \ {c}
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<signal, process, live, keepers, told, others>>

ClientStop(c) ==
    /\ c \in live
    /\ live' = live \ {c}
    /\ keepers' = keepers \ {c}
    /\ users' = users \ {c}
    /\ UNCHANGED <<signal, process, pc, told, others>>

-----------------------------------------------------------------------------
\* The process of the signal

\* The process stops. A client that started it knows that the signal
\* aborted. A client that keeps it looks again. The aborter that asks it for
\* the steps gets no answer: the abort has no steps.
Stopped ==
    /\ proc' = "none"
    /\ msg' = FALSE
    /\ held' = FALSE
    /\ keepers' = {}
    /\ users' = {}
    /\ pc' = [c \in Clients |->
                 IF pc[c] = "start" THEN "done"
                 ELSE IF pc[c] = "join" THEN "look"
                 ELSE IF pc[c] = "wait" THEN "done"
                 ELSE pc[c]]
    /\ aborter' = IF aborter = "ask" THEN "done" ELSE aborter

\* The end of the start: the process reads the flag. A claimed flag makes
\* it wait.
Ready ==
    /\ proc \in {"hidden", "init"} /\ flag # "claimed"
    /\ IF flag = "aborted" /\ Bug # "init_ignores_flag"
          THEN Stopped
          ELSE /\ proc' = IF proc = "hidden" THEN "late" ELSE "run"
               /\ UNCHANGED <<msg, held, keepers, users, pc, aborter>>
    /\ UNCHANGED <<signal, live, told, fault>>

\* With the bug "read_first": the process registers itself.
Register ==
    /\ proc = "late"
    /\ proc' = "run"
    /\ UNCHANGED <<signal, msg, held, clients, others>>

\* The process has no use.
Unused ==
    /\ proc = "run" /\ users = {} /\ Bug # "keep_unused"
    /\ (keepers = {} \/ Bug = "stop_with_keeper")
    /\ Stopped
    /\ UNCHANGED <<signal, live, told, fault>>

\* A different process sends the message of the store before the abort.
Forge ==
    /\ proc = "run" /\ flag = "open"
    /\ msg' = TRUE
    /\ UNCHANGED <<signal, proc, held, clients, others>>

\* The process gets the message of the store: it reads the flag, and marks
\* itself.
Mark ==
    /\ proc \in {"run", "marked"} /\ msg /\ flag # "claimed"
    /\ msg' = FALSE
    /\ IF proc = "run" /\ (flag = "aborted" \/ Bug = "trust_message")
          THEN /\ proc' = "marked"
               /\ told' = told \cup users
               /\ held' = TRUE
          ELSE UNCHANGED <<proc, told, held>>
    /\ UNCHANGED <<signal, live, pc, keepers, users, others>>

\* The steps of the abort ended, or the aborter stopped.
End ==
    /\ proc = "marked" /\ aborter \in {"done", "stopped"} /\ Bug # "keeps_after_abort"
    /\ Stopped
    /\ UNCHANGED <<signal, live, told, fault>>

-----------------------------------------------------------------------------
\* The store

Claim ==
    /\ store = "idle" /\ request /\ flag = "open"
    /\ flag' = "claimed"
    /\ store' = "claimed"
    /\ UNCHANGED <<row, request, looked, process, clients, others>>

Write ==
    /\ store = "claimed"
    /\ flag' = "aborted"
    /\ row' = TRUE
    /\ store' = "written"
    /\ UNCHANGED <<request, looked, process, clients, others>>

\* The look, the message to the process, and the answer to the aborter.
\* With the bug "no_store_message", only the aborter tells the process the
\* abort. With the bug "look_first", the look comes before the claim.
Tell ==
    /\ store = "written"
    /\ LET found == IF Bug = "look_first" THEN looked ELSE Registered IN
       /\ msg' = (msg \/ (found /\ Bug # "no_store_message"))
       /\ aborter' = IF aborter # "call" THEN aborter
                      ELSE IF found THEN "ask" ELSE "done"
    /\ store' = "idle"
    /\ request' = FALSE
    /\ UNCHANGED <<flag, row, looked, proc, held, clients, fault>>

\* The linger time of the reason is complete.
Sweep ==
    /\ store = "idle" /\ row /\ Bug # "row_forever"
    /\ (proc = "none" \/ Bug = "sweep_running")
    /\ row' = FALSE
    /\ UNCHANGED <<flag, store, request, looked, process, clients, others>>

\* The store stops with its table. The call of the aborter fails.
StoreStop ==
    /\ ~fault /\ store # "down"
    /\ fault' = TRUE
    /\ store' = "down"
    /\ row' = FALSE
    /\ request' = FALSE
    /\ aborter' = IF aborter = "call" THEN "alone" ELSE aborter
    /\ UNCHANGED <<flag, looked, process, clients>>

StoreStart ==
    /\ store = "down"
    /\ store' = "idle"
    /\ UNCHANGED <<flag, row, request, looked, process, clients, others>>

-----------------------------------------------------------------------------
\* The aborter

\* The call to the store. With no store, the call fails at once.
Call ==
    /\ aborter = "idle"
    /\ aborter' = IF store = "down" THEN "alone" ELSE "call"
    /\ request' = (store # "down")
    /\ looked' = (Bug = "look_first" /\ Registered)
    /\ UNCHANGED <<flag, row, store, process, clients, fault>>

\* With no store, the aborter completes the abort. With the bug
\* "alone_already", it does nothing when the store claimed the flag before
\* it stopped.
Alone ==
    /\ aborter = "alone"
    /\ IF Bug = "alone_already" /\ flag # "open"
          THEN /\ aborter' = "done"
               /\ UNCHANGED flag
          ELSE /\ flag' = "aborted"
               /\ aborter' = "alone_look"
    /\ UNCHANGED <<row, store, request, looked, process, clients, fault>>

AloneLook ==
    /\ aborter = "alone_look"
    /\ aborter' = IF Registered THEN "ask" ELSE "done"
    /\ UNCHANGED <<signal, process, clients, fault>>

\* The aborter asks the process for the steps of the abort.
Ask ==
    /\ aborter = "ask" /\ proc \in {"run", "marked"} /\ flag # "claimed"
    /\ aborter' = "run"
    /\ proc' = "marked"
    /\ told' = IF proc = "run" THEN told \cup users ELSE told
    /\ held' = FALSE
    /\ UNCHANGED <<signal, msg, live, pc, keepers, users, fault>>

\* The aborter ran the steps.
RunEnd ==
    /\ aborter = "run"
    /\ aborter' = "done"
    /\ UNCHANGED <<signal, process, clients, fault>>

AborterStop ==
    /\ ~fault /\ aborter \in {"call", "ask", "run"}
    /\ fault' = TRUE
    /\ aborter' = "stopped"
    /\ UNCHANGED <<signal, process, clients>>

-----------------------------------------------------------------------------

ClientSteps(c) == Start(c) \/ Join(c) \/ Add(c)
AborterSteps == Alone \/ AloneLook \/ Ask \/ RunEnd
StoreSteps == Claim \/ Write \/ Tell

Next ==
    \/ \E c \in Clients : Begin(c) \/ ClientSteps(c) \/ Leave(c) \/ ClientStop(c)
    \/ Ready \/ Register \/ Unused \/ Forge \/ Mark \/ End
    \/ StoreSteps \/ Sweep \/ StoreStop \/ StoreStart
    \/ Call \/ AborterSteps \/ AborterStop
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A c \in Clients : WF_vars(ClientSteps(c))
    /\ WF_vars(Ready) /\ WF_vars(Register) /\ WF_vars(Unused)
    /\ WF_vars(Mark) /\ WF_vars(End)
    /\ WF_vars(StoreSteps) /\ WF_vars(Sweep) /\ WF_vars(AborterSteps)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ flag \in {"open", "claimed", "aborted"}
    /\ row \in BOOLEAN
    /\ store \in {"idle", "claimed", "written", "down"}
    /\ request \in BOOLEAN
    /\ looked \in BOOLEAN
    /\ proc \in {"none", "hidden", "late", "init", "run", "marked"}
    /\ msg \in BOOLEAN
    /\ held \in BOOLEAN
    /\ live \subseteq Clients
    /\ pc \in [Clients -> {"idle", "look", "start", "join", "wait", "done"}]
    /\ keepers \subseteq Clients
    /\ users \subseteq Clients
    /\ told \subseteq Clients
    /\ aborter \in {"idle", "call", "alone", "alone_look", "ask", "run", "done", "stopped"}
    /\ fault \in BOOLEAN

\* A signal that aborted stays aborted.
StaysAborted == [][flag = "aborted" => flag' = "aborted"]_vars

\* A client gets the abort only of a signal that aborted: a message of a
\* different process has no effect.
NoFalseAbort == told # {} => flag = "aborted"

\* The process stays while a client waits on it, and until a client that
\* waits gets the abort.
KeptForUse ==
    [][\A c \in Clients :
         (c \in users /\ c \notin users' /\ c \in live')
            => (pc'[c] = "idle" \/ c \in told')]_vars

\* Each client that waits gets the abort.
AbortReaches ==
    \A c \in Clients :
        (flag = "aborted" /\ c \in users) ~> (c \in told \/ c \notin users)

\* Each operation ends: the client waits for the abort, or knows that the
\* signal aborted.
OperationEnds ==
    \A c \in Clients :
        (pc[c] \in {"look", "start", "join"}) ~> (pc[c] \in {"wait", "done"} \/ c \notin live)

\* An operation is refused only for a signal that aborted.
RefusedIsRight ==
    [][\A c \in Clients :
         (c \in live /\ pc[c] \in {"start", "join"} /\ pc'[c] = "done")
            => flag = "aborted"]_vars

\* The signal has no process while nothing waits for its abort.
UnusedStops ==
    (proc = "run" /\ users = {} /\ keepers = {})
        ~> (proc # "run" \/ users # {} \/ keepers # {})

\* The process stops after the abort.
AbortedStops == (flag = "aborted") ~> (proc = "none")

\* The store has the reason while the steps of the abort run.
StepsHaveReason == (aborter = "run" /\ ~fault) => row

\* The store does not keep the reason with no limit.
ReasonIsRemoved == row ~> ~row
=============================================================================
