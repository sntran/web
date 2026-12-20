----------------------------- MODULE AbortTimeouts -----------------------------
(* The signals of AbortSignal.timeout/1 that one process makes, with no     *)
(* event loop.                                                              *)
(*                                                                          *)
(* The steps "run steps after a timeout" of the HTML Standard wait for the  *)
(* timeouts of the same global that started before, and whose time is the  *)
(* same or shorter. In the library the global of a timeout is the process  *)
(* that makes it, the maker.                                                *)
(*                                                                          *)
(* One server for each maker keeps the timeouts that wait, in the sequence  *)
(* of the end time, and of the sequence of the start for the same end      *)
(* time. When the time of a timeout ended, its timer sends a message to    *)
(* the server. When the first timeout of the sequence ended, and no abort  *)
(* runs, a new process aborts its signal: the listeners run, and then the  *)
(* process stops. Then the server goes to the next timeout. A signal can   *)
(* also stop with no abort, when it has no use: its timeout goes out of    *)
(* the sequence. The server looks at the sequence again after each of     *)
(* these messages (check). It stops when no timeout waits and no abort     *)
(* runs, and the maker starts a new server for its next timeout.          *)
(*                                                                          *)
(* The timeouts are the numbers 1..N, in the sequence in which the maker   *)
(* makes them. Each one has a time of 1 or 2 from the clock at that time.  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    N,          \* the number of timeouts
    Bug         \* "none", or the name of a rule to remove

Timeouts == 1..N
Times == {1, 2}

VARIABLES
    time,     \* time[t] is the time of timeout t, or 0 before it is made
    due,      \* due[t] is the clock at the end of the time of timeout t
    clock,    \* the time now
    state,    \* state[t]: "none", "pending", "ended", "aborting",
              \* "stopped" (the listeners ran), or "dropped" (no abort)
    running,  \* the timeout whose abort runs now, or 0
    up,       \* the server of the maker runs
    check,    \* the server must look at the sequence again
    log       \* the timeouts whose listeners ran, in their sequence

vars == <<time, due, clock, state, running, up, check, log>>

Init ==
    /\ time = [t \in Timeouts |-> 0]
    /\ due = [t \in Timeouts |-> 0]
    /\ clock = 0
    /\ state = [t \in Timeouts |-> "none"]
    /\ running = 0
    /\ up = FALSE
    /\ check = FALSE
    /\ log = <<>>

\* The timeouts in the server.
Waiting == {t \in Timeouts : state[t] \in {"pending", "ended"}}

\* The sequence of the server: the end time, then the sequence of the start.
Before(a, b) ==
    \/ due[a] < due[b]
    \/ due[a] = due[b] /\ (Bug = "unordered_ties" \/ a <= b)

\* The first timeouts of the sequence: one timeout in the design.
First == {t \in Waiting : \A o \in Waiting : Before(t, o)}

\* The maker makes the next timeout, with time ms from now. If the maker
\* has no server, or its server stopped, it starts a new server.
Make(t, ms) ==
    /\ clock <= 1
    /\ state[t] = "none" /\ (IF t = 1 THEN TRUE ELSE state[t - 1] # "none")
    /\ time' = [time EXCEPT ![t] = ms]
    /\ due' = [due EXCEPT ![t] = clock + ms]
    /\ state' = [state EXCEPT ![t] = "pending"]
    /\ up' = (Bug # "no_restart" \/ up)
    /\ UNCHANGED <<clock, running, check, log>>

Tick ==
    /\ clock < 3
    /\ clock' = clock + 1
    /\ UNCHANGED <<time, due, state, running, up, check, log>>

\* The timer of timeout t sends its message to the server. The timers stop
\* with the server.
Fire(t) ==
    /\ up /\ state[t] = "pending" /\ clock >= due[t]
    /\ state' = [state EXCEPT ![t] = "ended"]
    /\ check' = TRUE
    /\ UNCHANGED <<time, due, clock, running, up, log>>

\* The server looks at the sequence. If the first timeout ended and no
\* abort runs, a new process aborts its signal. If no timeout waits and no
\* abort runs, the server stops.
Check ==
    /\ up /\ check
    /\ check' = FALSE
    /\ IF (running = 0 \/ Bug = "no_wait") /\ \E t \in First : state[t] = "ended"
         THEN \E t \in First :
                 /\ state[t] = "ended"
                 /\ state' = [state EXCEPT ![t] = "aborting"]
                 /\ running' = t
                 /\ log' = Append(log, t)
                 /\ UNCHANGED <<time, due, clock, up>>
         ELSE /\ up' = (Bug = "stays_when_empty" \/ running # 0 \/ Waiting # {})
              /\ UNCHANGED <<time, due, clock, state, running, log>>

\* The listeners of timeout t ran, and the process that aborted the signal
\* stopped. The server monitors that process.
Stop(t) ==
    /\ state[t] = "aborting"
    /\ state' = [state EXCEPT ![t] = "stopped"]
    /\ running' = IF running = t THEN 0 ELSE running
    /\ check' = TRUE
    /\ UNCHANGED <<time, due, clock, up, log>>

\* The signal of timeout t has no use and stops with no abort. The server
\* monitors the signal.
Drop(t) ==
    /\ state[t] \in {"pending", "ended"}
    /\ state' = [state EXCEPT ![t] = "dropped"]
    /\ check' = (Bug # "no_check_after_drop" \/ check)
    /\ UNCHANGED <<time, due, clock, running, up, log>>

Next ==
    \/ Tick
    \/ \E t \in Timeouts, ms \in Times : Make(t, ms)
    \/ Check
    \/ \E t \in Timeouts : Fire(t) \/ Stop(t) \/ Drop(t)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Tick) /\ WF_vars(Check)
    /\ \A t \in Timeouts : WF_vars(Fire(t)) /\ WF_vars(Stop(t))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ time \in [Timeouts -> {0} \cup Times]
    /\ due \in [Timeouts -> 0..3]
    /\ clock \in 0..3
    /\ state \in [Timeouts -> {"none", "pending", "ended", "aborting", "stopped", "dropped"}]
    /\ running \in {0} \cup Timeouts
    /\ up \in BOOLEAN
    /\ check \in BOOLEAN
    /\ \A i \in 1..Len(log) : log[i] \in Timeouts

Done(t) == state[t] \in {"stopped", "dropped"}

\* The rule of the Standard: the abort of timeout t starts only after the
\* listeners of each earlier timeout with the same or a shorter time ran,
\* or after its signal stopped with no abort.
InSequence ==
    \A e, t \in Timeouts :
       (e < t /\ time[e] <= time[t] /\ state[t] \in {"aborting", "stopped"}) => Done(e)

\* Each timeout aborts its signal, or its signal stops with no abort: no
\* wait has no end.
Aborts == \A t \in Timeouts : state[t] = "pending" ~> Done(t)

\* A server with no timeout and no abort stops.
Stops == (up /\ Waiting = {} /\ running = 0) ~> (~up \/ Waiting # {})
=============================================================================
