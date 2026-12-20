------------------------------- MODULE Timers -------------------------------
(* One timer of Web.set_timeout/3 or Web.set_interval/3.                    *)
(*                                                                          *)
(* The holder is the process that sets the timer. The handle has a gate:   *)
(* a value that a clear sets, and that each process of the timer reads.    *)
(* With no event loop, the host of the holder keeps the Erlang timer. When *)
(* the time of the timer is complete, the host starts a new process. With  *)
(* an event loop, the Erlang timer queues a task, and the task runs in a   *)
(* new process: the model is the same, and the event loop is the host.     *)
(* The process reads the gate and tells if the holder is alive. If the     *)
(* timer is active, the callback runs. After the callback, an interval     *)
(* reads the gate and the holder again, and starts its next Erlang timer   *)
(* in the same host.                                                        *)
(*                                                                          *)
(* The time of a timer can be long: no rule makes it end (Expire has no    *)
(* fairness). A clear cancels the Erlang timer that waits. The host        *)
(* monitors the holder, and stops when the holder stops: its Erlang timers *)
(* stop with it. The host keeps the gate of an interval while a process of *)
(* the interval runs, and stops when it keeps no timer. The event loop     *)
(* stops with its global object, not with the holder: its conformance test *)
(* does not do the steps of the host.                                       *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,      \* the processes that the host starts
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    gate,     \* "none" before the set, then "active" or "cleared"
    repeat,   \* TRUE for an interval
    alive,    \* TRUE while the holder is alive
    armed,    \* "none"; "wait" while the Erlang timer waits for its end;
              \* "due" when its time ended and its message is on its way
    host,     \* "up" while the host of the timer runs, or "none"
    proc,     \* proc[p]: "idle", "check", "run", or "after"
    late      \* TRUE when a callback started after a clear, or after the
              \* stop of the holder

vars == <<gate, repeat, alive, armed, host, proc, late>>

Init ==
    /\ gate = "none"
    /\ repeat = FALSE
    /\ alive = TRUE
    /\ armed = "none"
    /\ host = "none"
    /\ proc = [p \in Procs |-> "idle"]
    /\ late = FALSE

\* The timer is active: no clear, and the holder is alive.
Active == gate = "active" /\ alive

\* A process of an active interval runs: the host keeps the gate.
Held == repeat /\ Active /\ \E p \in Procs : proc[p] # "idle"

\* The holder sets a timeout (r is FALSE) or an interval (r is TRUE) in its
\* host.
Set(r) ==
    /\ gate = "none" /\ alive
    /\ gate' = "active"
    /\ repeat' = r
    /\ armed' = "wait"
    /\ host' = "up"
    /\ UNCHANGED <<alive, proc, late>>

\* The holder, or a callback, clears the timer. The cancel stops the Erlang
\* timer that waits; a timer whose time ended sends its message.
Clear ==
    /\ gate = "active"
    /\ gate' = "cleared"
    /\ armed' = IF armed = "wait" /\ Bug # "no_cancel" THEN "none" ELSE armed
    /\ UNCHANGED <<repeat, alive, host, proc, late>>

\* The holder stops.
Stop ==
    /\ alive
    /\ alive' = FALSE
    /\ UNCHANGED <<gate, repeat, armed, host, proc, late>>

\* The time of the timer is complete.
Expire ==
    /\ armed = "wait"
    /\ armed' = "due"
    /\ UNCHANGED <<gate, repeat, alive, host, proc, late>>

\* The host gets the message of the Erlang timer, and starts process p.
Fire(p) ==
    /\ armed = "due" /\ proc[p] = "idle"
    /\ armed' = "none"
    /\ proc' = [proc EXCEPT ![p] = "check"]
    /\ UNCHANGED <<gate, repeat, alive, host, late>>

\* When r is TRUE, an interval starts its next Erlang timer in its host.
Rearm(r) ==
    /\ armed' = IF r THEN "wait" ELSE armed
    /\ host' = IF r THEN "up" ELSE host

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
              /\ Rearm(Bug = "rearm_at_start" /\ repeat)
         ELSE /\ proc' = [proc EXCEPT ![p] = "idle"]
              /\ Rearm(Bug = "skip_rearms" /\ repeat)
              /\ UNCHANGED late
    /\ UNCHANGED <<gate, repeat, alive>>

\* The callback of process p ends.
End(p) ==
    /\ proc[p] = "run"
    /\ proc' = [proc EXCEPT ![p] = "after"]
    /\ UNCHANGED <<gate, repeat, alive, armed, host, late>>

\* An interval that is still active starts its next Erlang timer in its
\* host. Then process p ends.
After(p) ==
    /\ proc[p] = "after"
    /\ Rearm(repeat /\ Active /\ Bug \notin {"rearm_at_start", "no_rearm"})
    /\ proc' = [proc EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<gate, repeat, alive, late>>

\* The host saw the stop of the holder: the host stops, and its Erlang
\* timer stops with it. A message of the timer that the host did not get
\* goes with the host.
HostStop ==
    /\ host = "up" /\ ~alive /\ Bug # "no_monitor"
    /\ host' = "none"
    /\ armed' = "none"
    /\ UNCHANGED <<gate, repeat, alive, proc, late>>

\* The host keeps no timer: it stops.
HostIdle ==
    /\ host = "up" /\ armed = "none" /\ Bug # "stays_idle"
    /\ (~Held \/ Bug = "drop_running")
    /\ host' = "none"
    /\ UNCHANGED <<gate, repeat, alive, armed, proc, late>>

Next ==
    \/ \E r \in BOOLEAN : Set(r)
    \/ Clear \/ Stop \/ Expire \/ HostStop \/ HostIdle
    \/ \E p \in Procs : Fire(p) \/ Check(p) \/ End(p) \/ After(p)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(HostStop) /\ WF_vars(HostIdle)
    /\ \A p \in Procs :
          WF_vars(Fire(p)) /\ WF_vars(Check(p)) /\ WF_vars(End(p)) /\ WF_vars(After(p))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ gate \in {"none", "active", "cleared"}
    /\ repeat \in BOOLEAN
    /\ alive \in BOOLEAN
    /\ armed \in {"none", "wait", "due"}
    /\ host \in {"none", "up"}
    /\ proc \in [Procs -> {"idle", "check", "run", "after"}]
    /\ late \in BOOLEAN

\* A callback starts only while the timer is active: not after a clear, and
\* not after the stop of the holder.
NoLateCallback == ~late

\* Two callbacks of one timer never run at the same time.
OneAtATime == Cardinality({p \in Procs : proc[p] = "run"}) <= 1

\* An active interval always has an Erlang timer or a process: its next
\* callback comes.
Repeats == (repeat /\ Active) => (armed # "none" \/ \E p \in Procs : proc[p] # "idle")

\* An Erlang timer is only in a host that runs, and the host of an interval
\* runs while a process of the interval runs: a clear finds the host.
InHost == (armed # "none" \/ Held) => host = "up"

\* After a clear, or after the stop of the holder, the timer has no Erlang
\* timer and no process, also when its time does not end.
Quiet ==
    (gate = "cleared" \/ ~alive) ~> (armed = "none" /\ \A p \in Procs : proc[p] = "idle")

\* A host that keeps no timer stops, or gets a timer.
HostStops ==
    (host = "up" /\ armed = "none" /\ \A p \in Procs : proc[p] = "idle")
        ~> (host = "none" \/ armed # "none")
=============================================================================
