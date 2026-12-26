----------------------------- MODULE AbortTimeouts -----------------------------
(* The signals of AbortSignal.timeout/1 that one process makes, with no     *)
(* event loop.                                                              *)
(*                                                                          *)
(* The steps "run steps after a timeout" of the HTML Standard wait for the  *)
(* timeouts of the same global that started before, and whose time is the  *)
(* same or shorter. In the library the global of a timeout is the process  *)
(* that makes it, the maker.                                                *)
(*                                                                          *)
(* A signal is a value with its end time: it is aborted when that time     *)
(* ended. It has a process only while something waits for its abort (see   *)
(* LazySignal.tla), for example a listener. A signal with no process needs *)
(* no step at its end time.                                                 *)
(*                                                                          *)
(* One server for each maker keeps the timeouts of the signals with a      *)
(* process, in the sequence of the end time, and of the sequence of the    *)
(* start for the same end time. The process of a signal adds the timeout   *)
(* in its start, before the end time. The first add starts the server. When *)
(* the time of a timeout ended, its timer sends a message to the server.   *)
(* When the first timeout of the sequence ended, and no abort runs, a new  *)
(* process aborts the signal: the listeners run, and then the process      *)
(* stops. Then the server goes to the next timeout. The process of a       *)
(* signal can also stop with no abort, when nothing waits for it. The      *)
(* server knows that stop later: its timeout then goes out of the          *)
(* sequence. A new process of the same signal can add the timeout before   *)
(* that. The server looks at the sequence again after each of these        *)
(* messages (check). It stops when no timeout waits and no abort runs, and *)
(* the next add starts a new server.                                        *)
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
    state,    \* state[t]: "none", "value" (the signal has no process),
              \* "pending", "ended", "aborting", or "stopped" (the listeners
              \* ran)
    old,      \* the timeouts whose process stopped, and that the server has
              \* until it knows the stop
    running,  \* the timeout whose abort runs now, or 0
    up,       \* the server of the maker runs
    check,    \* the server must look at the sequence again
    log       \* the timeouts whose listeners ran, in their sequence

vars == <<time, due, clock, state, old, running, up, check, log>>

Init ==
    /\ time = [t \in Timeouts |-> 0]
    /\ due = [t \in Timeouts |-> 0]
    /\ clock = 0
    /\ state = [t \in Timeouts |-> "none"]
    /\ old = {}
    /\ running = 0
    /\ up = FALSE
    /\ check = FALSE
    /\ log = <<>>

\* The timeouts in the server.
Waiting == {t \in Timeouts : state[t] \in {"pending", "ended"}} \cup old

\* The sequence of the server: the end time, then the sequence of the start.
Before(a, b) ==
    \/ due[a] < due[b]
    \/ due[a] = due[b] /\ (Bug = "unordered_ties" \/ a <= b)

\* The first timeouts of the sequence: one timeout in the design.
First == {t \in Waiting : \A o \in Waiting : Before(t, o)}

\* The maker makes the next timeout, with time ms from now.
Make(t, ms) ==
    /\ clock <= 1
    /\ state[t] = "none" /\ (IF t = 1 THEN TRUE ELSE state[t - 1] # "none")
    /\ time' = [time EXCEPT ![t] = ms]
    /\ due' = [due EXCEPT ![t] = clock + ms]
    /\ state' = [state EXCEPT ![t] = "value"]
    /\ UNCHANGED <<clock, old, running, up, check, log>>

Tick ==
    /\ clock < 3
    /\ clock' = clock + 1
    /\ UNCHANGED <<time, due, state, old, running, up, check, log>>

\* The signal of timeout t gets a process, which adds the timeout. With no
\* server, the process starts one. A signal whose time ended gets no
\* process. With the bug "same_key", the server refuses a timeout that it
\* has from the old process: the new process never gets its abort.
Add(t) ==
    /\ state[t] = "value" /\ clock < due[t]
    /\ state' = [state EXCEPT ![t] =
                    IF Bug = "same_key" /\ t \in old THEN "lost" ELSE "pending"]
    /\ up' = (Bug # "no_restart" \/ up)
    /\ UNCHANGED <<time, due, clock, old, running, check, log>>

\* The timer of timeout t sends its message to the server. The timers stop
\* with the server.
Fire(t) ==
    /\ up /\ state[t] = "pending" /\ clock >= due[t]
    /\ state' = [state EXCEPT ![t] = "ended"]
    /\ check' = TRUE
    /\ UNCHANGED <<time, due, clock, old, running, up, log>>

\* The server looks at the sequence. If the first timeout ended and no
\* abort runs, a new process aborts its signal. If no timeout waits and no
\* abort runs, the server stops. A timeout of an old process stays in the
\* sequence until the server knows the stop.
Check ==
    /\ up /\ check
    /\ check' = FALSE
    /\ IF /\ running = 0 \/ Bug = "no_wait"
          /\ \E t \in First : state[t] = "ended" /\ t \notin old
         THEN \E t \in First :
                 /\ state[t] = "ended" /\ t \notin old
                 /\ state' = [state EXCEPT ![t] = "aborting"]
                 /\ running' = t
                 /\ log' = Append(log, t)
                 /\ UNCHANGED <<time, due, clock, old, up>>
         ELSE /\ up' = (Bug = "stays_when_empty" \/ running # 0 \/ Waiting # {})
              /\ UNCHANGED <<time, due, clock, state, old, running, log>>

\* The listeners of timeout t ran, and the process that aborted the signal
\* stopped. The server monitors that process.
Stop(t) ==
    /\ state[t] = "aborting"
    /\ state' = [state EXCEPT ![t] = "stopped"]
    /\ running' = IF running = t THEN 0 ELSE running
    /\ check' = TRUE
    /\ UNCHANGED <<time, due, clock, old, up, log>>

\* The process of the signal of timeout t has no use, and stops with no
\* abort.
Drop(t) ==
    /\ state[t] \in {"pending", "ended"} /\ t \notin old
    /\ state' = [state EXCEPT ![t] = "value"]
    /\ old' = old \cup {t}
    /\ UNCHANGED <<time, due, clock, running, up, check, log>>

\* The server gets the stop of the old process of timeout t from its
\* monitor.
Down(t) ==
    /\ up /\ t \in old
    /\ old' = old \ {t}
    /\ check' = (Bug # "no_check_after_drop" \/ check)
    /\ UNCHANGED <<time, due, clock, state, running, up, log>>

Next ==
    \/ Tick
    \/ \E t \in Timeouts, ms \in Times : Make(t, ms)
    \/ Check
    \/ \E t \in Timeouts : Add(t) \/ Fire(t) \/ Stop(t) \/ Drop(t) \/ Down(t)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Tick) /\ WF_vars(Check)
    /\ \A t \in Timeouts : WF_vars(Fire(t)) /\ WF_vars(Stop(t)) /\ WF_vars(Down(t))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ time \in [Timeouts -> {0} \cup Times]
    /\ due \in [Timeouts -> 0..3]
    /\ clock \in 0..3
    /\ state \in [Timeouts ->
                    {"none", "value", "pending", "ended", "aborting", "stopped", "lost"}]
    /\ old \subseteq Timeouts
    /\ running \in {0} \cup Timeouts
    /\ up \in BOOLEAN
    /\ check \in BOOLEAN
    /\ \A i \in 1..Len(log) : log[i] \in Timeouts

\* The listeners of the signal ran, or the signal has no listener.
Done(t) == state[t] \in {"stopped", "value"}

\* The rule of the Standard: the abort of timeout t starts only after the
\* listeners of each earlier timeout with the same or a shorter time ran.
InSequence ==
    \A e, t \in Timeouts :
       (e < t /\ time[e] <= time[t] /\ state[t] \in {"aborting", "stopped"}) => Done(e)

\* The listeners of a signal run only when its time ended, and one time.
AbortsAtEnd == \A i \in 1..Len(log) : clock >= due[log[i]]
AbortsOnce == \A i, j \in 1..Len(log) : log[i] = log[j] => i = j

\* Each timeout of a signal with a process aborts the signal, or the
\* process stops with no abort: no wait has no end.
Aborts == \A t \in Timeouts : state[t] \in {"pending", "lost"} ~> Done(t)

\* A server with no timeout and no abort stops.
Stops == (up /\ Waiting = {} /\ running = 0) ~> (~up \/ Waiting # {})
=============================================================================
