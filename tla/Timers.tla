------------------------------- MODULE Timers -------------------------------
(* One timer of Web.set_timeout/3 or Web.set_interval/3.                    *)
(*                                                                          *)
(* The holder is the process that sets the timer. The handle has a gate:   *)
(* a value that a clear sets, and that each process of the timer reads.    *)
(* When the time of the timer is complete, the Erlang timer starts a new   *)
(* process. With an event loop, the Erlang timer queues a task, and the    *)
(* task runs in a new process: the model is the same. The process reads   *)
(* the gate and tells if the holder is alive. If the timer is active, the  *)
(* callback runs. After the callback, an interval reads the gate and the   *)
(* holder again, and starts its next Erlang timer.                         *)
(*                                                                          *)
(* A clear also cancels the Erlang timer. The Erlang timer can end before   *)
(* the cancel: then its process starts, reads the gate, and ends. The      *)
(* Erlang timers do not stop with the holder.                               *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,      \* the processes that the Erlang timers start
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    gate,     \* "none" before the set, then "active" or "cleared"
    repeat,   \* TRUE for an interval
    alive,    \* TRUE while the holder is alive
    armed,    \* TRUE while an Erlang timer waits for its end
    proc,     \* proc[p]: "idle", "check", "run", or "after"
    late      \* TRUE when a callback started after a clear, or after the
              \* stop of the holder

vars == <<gate, repeat, alive, armed, proc, late>>

Init ==
    /\ gate = "none"
    /\ repeat = FALSE
    /\ alive = TRUE
    /\ armed = FALSE
    /\ proc = [p \in Procs |-> "idle"]
    /\ late = FALSE

\* The timer is active: no clear, and the holder is alive.
Active == gate = "active" /\ alive

\* The holder sets a timeout (r is FALSE) or an interval (r is TRUE).
Set(r) ==
    /\ gate = "none" /\ alive
    /\ gate' = "active"
    /\ repeat' = r
    /\ armed' = TRUE
    /\ UNCHANGED <<alive, proc, late>>

\* The holder, or a callback, clears the timer. When cancel is TRUE, the
\* cancel stops the Erlang timer before its end.
Clear(cancel) ==
    /\ gate = "active"
    /\ gate' = "cleared"
    /\ armed' = (armed /\ ~cancel)
    /\ UNCHANGED <<repeat, alive, proc, late>>

\* The holder stops.
Stop ==
    /\ alive
    /\ alive' = FALSE
    /\ UNCHANGED <<gate, repeat, armed, proc, late>>

\* The time of the timer is complete: the Erlang timer starts process p.
Fire(p) ==
    /\ armed /\ proc[p] = "idle"
    /\ armed' = FALSE
    /\ proc' = [proc EXCEPT ![p] = "check"]
    /\ UNCHANGED <<gate, repeat, alive, late>>

\* The rule that lets the callback start.
MayRun ==
    CASE Bug = "no_gate" -> alive
      [] Bug = "no_holder_check" -> gate = "active"
      [] OTHER -> Active

\* Process p reads the gate and tells if the holder is alive. The callback
\* starts, or the process ends.
Check(p) ==
    /\ proc[p] = "check"
    /\ IF MayRun
         THEN /\ proc' = [proc EXCEPT ![p] = "run"]
              /\ late' = (late \/ ~Active)
              /\ armed' = (armed \/ (Bug = "rearm_at_start" /\ repeat))
         ELSE /\ proc' = [proc EXCEPT ![p] = "idle"]
              /\ armed' = (armed \/ (Bug = "skip_rearms" /\ repeat))
              /\ UNCHANGED late
    /\ UNCHANGED <<gate, repeat, alive>>

\* The callback of process p ends.
End(p) ==
    /\ proc[p] = "run"
    /\ proc' = [proc EXCEPT ![p] = "after"]
    /\ UNCHANGED <<gate, repeat, alive, armed, late>>

\* An interval that is still active starts its next Erlang timer. Then
\* process p ends.
After(p) ==
    /\ proc[p] = "after"
    /\ armed' = (armed \/ (repeat /\ Active /\ Bug \notin {"rearm_at_start", "no_rearm"}))
    /\ proc' = [proc EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<gate, repeat, alive, late>>

Next ==
    \/ \E r \in BOOLEAN : Set(r) \/ Clear(r)
    \/ Stop
    \/ \E p \in Procs : Fire(p) \/ Check(p) \/ End(p) \/ After(p)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A p \in Procs :
          WF_vars(Fire(p)) /\ WF_vars(Check(p)) /\ WF_vars(End(p)) /\ WF_vars(After(p))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ gate \in {"none", "active", "cleared"}
    /\ repeat \in BOOLEAN
    /\ alive \in BOOLEAN
    /\ armed \in BOOLEAN
    /\ proc \in [Procs -> {"idle", "check", "run", "after"}]
    /\ late \in BOOLEAN

\* A callback starts only while the timer is active: not after a clear, and
\* not after the stop of the holder.
NoLateCallback == ~late

\* Two callbacks of one timer never run at the same time.
OneAtATime == Cardinality({p \in Procs : proc[p] = "run"}) <= 1

\* An active interval always has an Erlang timer or a process: its next
\* callback comes.
Repeats == (repeat /\ Active) => (armed \/ \E p \in Procs : proc[p] # "idle")

\* After a clear, or after the stop of the holder, the timer has no Erlang
\* timer and no process.
Quiet ==
    (gate = "cleared" \/ ~alive) ~> (~armed /\ \A p \in Procs : proc[p] = "idle")
=============================================================================
