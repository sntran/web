------------------------------- MODULE Promise -------------------------------
(* The lifetime of one pending promise of Web.Promise.                      *)
(*                                                                          *)
(* A pending promise is a process. The clients are the processes that       *)
(* await it. The module shows when a client gets the outcome, when the      *)
(* process of the promise stops, and when the promise reports a rejection   *)
(* that no code handled (the event "unhandledrejection" of HTML).           *)
(*                                                                          *)
(* An await, a chained promise, or a combinator handles the promise. The    *)
(* process keeps the field "handled" (flag). The variable handled is the    *)
(* history: TRUE after the first time that code handled the promise. The    *)
(* report comes when the process stops, because no code can handle the      *)
(* promise after that time. Thus no report is false, and there is no        *)
(* "rejectionhandled". A rejection that comes after the stop of the owner   *)
(* has no report: the global object stopped. The process tells it with      *)
(* Process.alive?/1 at the rejection.                                       *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The tests use those values to make sure that the     *)
(* properties find a design that is not correct.                            *)

EXTENDS Naturals

CONSTANTS
    Clients,    \* the processes that await the promise
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    status,       \* "pending", "fulfilled", or "rejected"
    alive,        \* TRUE while the process of the promise is alive
    owner_alive,  \* TRUE while the owner of the promise is alive
    waiting,      \* the clients that wait for the outcome
    seen,         \* seen[c] is the result of the last await of client c
    delivered,    \* TRUE after the first delivery of the outcome
    handled,      \* TRUE after code handled the promise (the history)
    flag,         \* the field "handled" of the process
    late,         \* TRUE after a rejection that came after the stop of the owner
    reports       \* the count of the reports of the promise

vars == <<status, alive, owner_alive, waiting, seen, delivered, handled, flag, late, reports>>

Outcomes == {"fulfilled", "rejected"}

Init ==
    /\ status = "pending"
    /\ alive = TRUE
    /\ owner_alive = TRUE
    /\ waiting = {}
    /\ seen = [c \in Clients |-> "none"]
    /\ delivered = FALSE
    /\ handled = FALSE
    /\ flag = FALSE
    /\ late = FALSE
    /\ reports = 0

\* The executor, or a different process, settles the promise. Each client
\* that waits gets the outcome. The design makes no report at this time. A
\* rejection after the stop of the owner sets the field "handled".
Settle(o) ==
    /\ alive
    /\ status = "pending"
    /\ status' = o
    /\ seen' = [c \in Clients |-> IF c \in waiting THEN o ELSE seen[c]]
    /\ waiting' = {}
    /\ delivered' = (waiting # {})
    /\ late' = (o = "rejected" /\ ~owner_alive)
    /\ flag' = (flag \/ (o = "rejected" /\ ~owner_alive /\ Bug # "report_late"))
    /\ reports' = IF Bug = "report_at_reject" /\ o = "rejected" /\ waiting = {}
                     THEN reports + 1
                     ELSE reports
    /\ UNCHANGED <<alive, owner_alive, handled>>

\* A settlement after the first one has no effect. A settlement of a promise
\* that stopped has no effect.
SettleAgain(o) ==
    /\ \/ status # "pending"
       \/ ~alive
    /\ IF Bug = "settle_two_times" /\ alive
          THEN status' = o /\ UNCHANGED <<alive, owner_alive, waiting, seen, delivered, handled, flag, late, reports>>
          ELSE UNCHANGED vars

\* Client c awaits the promise. An await of a promise that is alive
\* handles it.
Await(c) ==
    /\ c \notin waiting
    /\ \/ /\ ~alive
          /\ seen' = [seen EXCEPT ![c] = "released"]
          /\ UNCHANGED <<status, alive, owner_alive, waiting, delivered, handled, flag, late, reports>>
       \/ /\ alive
          /\ status = "pending"
          /\ waiting' = waiting \cup {c}
          /\ handled' = TRUE
          /\ flag' = TRUE
          /\ UNCHANGED <<status, alive, owner_alive, seen, delivered, late, reports>>
       \/ /\ alive
          /\ status \in Outcomes
          /\ seen' = [seen EXCEPT ![c] = status]
          /\ delivered' = TRUE
          /\ handled' = TRUE
          /\ flag' = (flag \/ Bug # "await_not_handled")
          /\ UNCHANGED <<status, alive, owner_alive, waiting, late, reports>>

\* A combinator with an outcome that it knows at once (Web.Promise.race/1
\* with a settled input, for example) does not wait for the promise. It
\* sends the message that marks the promise as handled.
MarkHandled ==
    /\ alive
    /\ handled' = TRUE
    /\ flag' = (flag \/ Bug # "no_mark")
    /\ UNCHANGED <<status, alive, owner_alive, waiting, seen, delivered, late, reports>>

\* The promise stops. A rejection that the field "handled" does not mark has
\* one report.
Report ==
    reports' = IF Bug # "no_report" /\ status = "rejected" /\ (~flag \/ Bug = "report_handled")
                  THEN reports + 1
                  ELSE reports

\* The owner stops.
OwnerStop ==
    /\ owner_alive
    /\ owner_alive' = FALSE
    /\ UNCHANGED <<status, alive, waiting, seen, delivered, handled, flag, late, reports>>

\* The promise gets the message DOWN of its owner, and stops. Each client
\* that waits sees that the promise stopped.
OwnerDown ==
    /\ ~owner_alive
    /\ alive
    /\ alive' = FALSE
    /\ IF Bug = "owner_stop_keeps_waiters"
          THEN UNCHANGED <<waiting, seen>>
          ELSE /\ seen' = [c \in Clients |-> IF c \in waiting THEN "released" ELSE seen[c]]
               /\ waiting' = {}
    /\ Report
    /\ UNCHANGED <<status, owner_alive, delivered, handled, flag, late>>

\* A process that is not the executor sends an exit signal that the
\* promise can trap: a process that linked to the promise stops, or a
\* process calls Process.exit/2. The promise traps exits to know the stop
\* of its executor. It does not stop for a signal that it did not cause:
\* the design ignores the message. (A signal with the reason :kill cannot be
\* trapped. Each process can stop each other process with it.)
StrayExit ==
    /\ alive
    /\ IF Bug = "stop_at_stray_exit"
          THEN /\ alive' = FALSE
               /\ seen' = [c \in Clients |-> IF c \in waiting THEN "released" ELSE seen[c]]
               /\ waiting' = {}
               /\ Report
               /\ UNCHANGED <<status, owner_alive, delivered, handled, flag, late>>
          ELSE UNCHANGED vars

\* The linger time is complete. It starts at the first delivery.
Expire ==
    /\ alive
    /\ status \in Outcomes
    /\ delivered \/ Bug = "expire_before_delivery"
    /\ alive' = FALSE
    /\ Report
    /\ UNCHANGED <<status, owner_alive, waiting, seen, delivered, handled, flag, late>>

Next ==
    \/ \E o \in Outcomes : Settle(o) \/ SettleAgain(o)
    \/ \E c \in Clients : Await(c)
    \/ MarkHandled
    \/ OwnerStop
    \/ OwnerDown
    \/ StrayExit
    \/ Expire

Spec == Init /\ [][Next]_vars /\ WF_vars(Expire) /\ WF_vars(OwnerDown)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ status \in {"pending"} \cup Outcomes
    /\ alive \in BOOLEAN
    /\ owner_alive \in BOOLEAN
    /\ waiting \subseteq Clients
    /\ seen \in [Clients -> {"none", "released"} \cup Outcomes]
    /\ delivered \in BOOLEAN
    /\ handled \in BOOLEAN
    /\ flag \in BOOLEAN
    /\ late \in BOOLEAN
    /\ reports \in Nat

\* A client waits only for a promise that is alive and pending. Thus no
\* client waits with no end for a promise that stopped or settled.
NoLostWaiter == waiting # {} => alive /\ status = "pending"

\* Each client that got an outcome got the outcome of the promise. Thus two
\* clients cannot get different outcomes.
Agreement == \A c \in Clients : seen[c] \in Outcomes => seen[c] = status

\* An outcome that no client got stays available while the owner is alive.
KeptForOwner == (status \in Outcomes /\ ~delivered /\ owner_alive) => alive

\* A pending promise stays available while the owner is alive. Thus a
\* different process cannot stop it with an exit signal that it can trap.
KeptWhilePending == (status = "pending" /\ owner_alive) => alive

\* A promise does not continue after its owner.
StopsWithOwner == ~owner_alive ~> ~alive

\* A promise settles one time only.
SettleOnce == [][status \in Outcomes => status' = status]_vars

\* A promise that stopped does not start again.
StaysStopped == [][~alive => ~alive']_vars

\* After the first delivery, the promise stops. Thus a process that stays
\* alive does not keep each promise that it awaited.
NoLeak == delivered ~> ~alive

\* A report is only for a rejected promise that stopped, and that no code
\* handled. Thus code that handles the promise later has no false report.
\* A rejection after the stop of the owner has no report.
NoFalseReport == reports > 0 => (status = "rejected" /\ ~alive /\ ~handled /\ ~late)

\* A rejected promise that no code handled has its report when it stops.
ReportsUnhandled == (status = "rejected" /\ ~alive /\ ~handled /\ ~late) => reports > 0

\* A promise has one report at most.
ReportOnce == reports <= 1
=============================================================================
