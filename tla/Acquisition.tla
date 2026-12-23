---------------------------- MODULE Acquisition ----------------------------
(* The acquisitions of a counting governor: see Web.CountingGovernor.       *)
(* ConnectionPool.tla has the count of the tokens and the stop of a holder. *)
(* This module has the way of an acquisition from a call to its promise.    *)
(*                                                                          *)
(* In JavaScript, `acquire()` puts the acquisition in the queue before it   *)
(* returns. Thus the calls of one agent get their tokens in the sequence of *)
(* the calls. Here, a call of the owner:                                    *)
(*   1. makes the promise, a process with no executor;                      *)
(*   2. resolves the name of the governor to its process, one time;         *)
(*   3. starts the waiter, a process that monitors the governor and the     *)
(*      promise. It gets the token, and settles the promise;                *)
(*   4. sends the acquisition to the governor itself. The VM keeps the      *)
(*      sequence of the messages of one process to a different process. It  *)
(*      gives no such rule for the messages of two waiters.                 *)
(*                                                                          *)
(* The governor monitors each waiter in its queue, and the holder of each   *)
(* token. The holder is the owner. The promise stops after its owner. The   *)
(* governor can stop at each time, and a supervisor can start a new         *)
(* governor with the same name, one time in this module.                    *)
(*                                                                          *)
(* The token 0 belongs to a different owner, which can keep it with no      *)
(* limit. The owner releases each other token.                              *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The value "waiter_sends" is the design before: the   *)
(* executor of the promise sends the acquisition.                           *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Calls,      \* the number of calls of the owner
    Size,       \* the capacity of the governor
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    called,     \* the number of calls that the owner made
    owner,      \* "up" or "down"
    gov,        \* "up" or "down"
    gen,        \* the governor with the name: 1, or 2 after a new start
    inbox,      \* the acquisitions in the mailbox of the governor
    queue,      \* the acquisitions that wait, in their sequence
    held,       \* the tokens in use, for the governor
    grants,     \* the acquisitions that got a token, in their sequence
    unsent,     \* the calls whose waiter did not send its message, for the
                \* bug "waiter_sends"
    target,     \* target[i] is the governor that the waiter i monitors
    waiter,     \* waiter[i] is "none", "wait", or "stopped"
    reply,      \* TRUE when the waiter i did not read its token
    promise     \* promise[i] is "none", "pending", "token", "released" (the
                \* owner released the token), "rejected", or "stopped"

vars == <<called, owner, gov, gen, inbox, queue, held, grants, unsent, target,
          waiter, reply, promise>>

Ids == 1..Calls

Init ==
    /\ called = 0
    /\ owner = "up"
    /\ gov = "up"
    /\ gen = 1
    /\ inbox = <<>>
    /\ queue = <<>>
    /\ held = {0}
    /\ grants = <<>>
    /\ unsent = {}
    /\ target = [i \in Ids |-> 1]
    /\ waiter = [i \in Ids |-> "none"]
    /\ reply = [i \in Ids |-> FALSE]
    /\ promise = [i \in Ids |-> "none"]

-----------------------------------------------------------------------------
\* The owner

\* A message to a governor that stopped has no effect.
Sent(i) == IF gov = "up" THEN Append(inbox, i) ELSE inbox

\* A call. With the bug "two_lookups", the waiter can monitor the governor
\* that had the name before.
Call ==
    /\ owner = "up"
    /\ called < Calls
    /\ LET i == called + 1 IN
        /\ called' = i
        /\ waiter' = [waiter EXCEPT ![i] = "wait"]
        /\ promise' = [promise EXCEPT ![i] = "pending"]
        /\ \E g \in (IF Bug = "two_lookups" THEN 1..gen ELSE {gen}) :
               target' = [target EXCEPT ![i] = g]
        /\ IF Bug = "waiter_sends"
           THEN unsent' = unsent \cup {i} /\ UNCHANGED inbox
           ELSE inbox' = Sent(i) /\ UNCHANGED unsent
    /\ UNCHANGED <<owner, gov, gen, queue, held, grants, reply>>

SendLate(i) ==
    /\ i \in unsent
    /\ unsent' = unsent \ {i}
    /\ inbox' = IF waiter[i] = "wait" THEN Sent(i) ELSE inbox
    /\ UNCHANGED <<called, owner, gov, gen, queue, held, grants, target, waiter,
                   reply, promise>>

StopOwner ==
    /\ owner = "up"
    /\ owner' = "down"
    /\ UNCHANGED <<called, gov, gen, inbox, queue, held, grants, unsent, target,
                   waiter, reply, promise>>

-----------------------------------------------------------------------------
\* The governor

\* The state of the governor after it gives its free tokens to the queue `q`,
\* with the tokens `h` in use. A free token goes to the first acquisition.
Give(q, h) ==
    IF q /= <<>> /\ Cardinality(h) < Size
    THEN /\ queue' = Tail(q)
         /\ held' = h \cup {Head(q)}
         /\ grants' = Append(grants, Head(q))
         /\ reply' = [reply EXCEPT ![Head(q)] = TRUE]
    ELSE /\ queue' = q
         /\ held' = h
         /\ UNCHANGED <<grants, reply>>

\* The governor reads an acquisition. The monitor of a waiter that stopped
\* gives the stop at once.
Take ==
    /\ gov = "up"
    /\ inbox /= <<>>
    /\ inbox' = Tail(inbox)
    /\ IF waiter[Head(inbox)] = "wait"
       THEN Give(Append(queue, Head(inbox)), held)
       ELSE UNCHANGED <<queue, held, grants, reply>>
    /\ UNCHANGED <<called, owner, gov, gen, unsent, target, waiter, promise>>

\* The monitor of a waiter in the queue.
DropWaiter(i) ==
    /\ gov = "up"
    /\ waiter[i] = "stopped"
    /\ \E k \in 1..Len(queue) : queue[k] = i
    /\ queue' = SelectSeq(queue, LAMBDA j : j /= i)
    /\ UNCHANGED <<called, owner, gov, gen, inbox, held, grants, unsent, target,
                   waiter, reply, promise>>

\* The monitor of the holder of the token i.
TakeBack(i) ==
    /\ gov = "up"
    /\ owner = "down"
    /\ i \in held \cap Ids
    /\ Give(queue, held \ {i})
    /\ UNCHANGED <<called, owner, gov, gen, inbox, unsent, target, waiter, promise>>

\* The owner releases its token.
Release(i) ==
    /\ owner = "up"
    /\ promise[i] = "token"
    /\ promise' = [promise EXCEPT ![i] = "released"]
    /\ IF gov = "up" /\ i \in held
       THEN Give(queue, held \ {i})
       ELSE UNCHANGED <<queue, held, grants, reply>>
    /\ UNCHANGED <<called, owner, gov, gen, inbox, unsent, target, waiter>>

\* The different owner releases its token.
ReleaseOther ==
    /\ gov = "up"
    /\ 0 \in held
    /\ Give(queue, held \ {0})
    /\ UNCHANGED <<called, owner, gov, gen, inbox, unsent, target, waiter, promise>>

StopGovernor ==
    /\ gov = "up"
    /\ gov' = "down"
    /\ inbox' = <<>>
    /\ queue' = <<>>
    /\ held' = {}
    /\ UNCHANGED <<called, owner, gen, grants, unsent, target, waiter, reply, promise>>

\* The supervisor starts a new governor with the same name.
RestartGovernor ==
    /\ gov = "down"
    /\ gen = 1
    /\ gov' = "up"
    /\ gen' = 2
    /\ UNCHANGED <<called, owner, inbox, queue, held, grants, unsent, target,
                   waiter, reply, promise>>

-----------------------------------------------------------------------------
\* The waiter and the promise

\* The waiter reads its token, and settles the promise.
ReadToken(i) ==
    /\ waiter[i] = "wait"
    /\ reply[i]
    /\ waiter' = [waiter EXCEPT ![i] = "stopped"]
    /\ promise' = [promise EXCEPT ![i] = IF @ = "pending" THEN "token" ELSE @]
    /\ UNCHANGED <<called, owner, gov, gen, inbox, queue, held, grants, unsent,
                   target, reply>>

\* The monitor of the governor. A token that the governor sent before its
\* stop comes before the message of the monitor.
ReadGovernorStop(i) ==
    /\ Bug /= "no_governor_monitor"
    /\ waiter[i] = "wait"
    /\ gov = "down" \/ target[i] < gen
    /\ reply[i] => (Bug = "two_lookups" /\ target[i] < gen)
    /\ waiter' = [waiter EXCEPT ![i] = "stopped"]
    /\ promise' = [promise EXCEPT ![i] = IF @ = "pending" THEN "rejected" ELSE @]
    /\ UNCHANGED <<called, owner, gov, gen, inbox, queue, held, grants, unsent,
                   target, reply>>

\* The process of the promise stops after its owner.
StopPromise(i) ==
    /\ owner = "down"
    /\ promise[i] \notin {"none", "stopped"}
    /\ promise' = [promise EXCEPT ![i] = "stopped"]
    /\ UNCHANGED <<called, owner, gov, gen, inbox, queue, held, grants, unsent,
                   target, waiter, reply>>

\* The monitor of the promise.
ReadPromiseStop(i) ==
    /\ Bug /= "no_promise_monitor"
    /\ waiter[i] = "wait"
    /\ promise[i] = "stopped"
    /\ waiter' = [waiter EXCEPT ![i] = "stopped"]
    /\ UNCHANGED <<called, owner, gov, gen, inbox, queue, held, grants, unsent,
                   target, reply, promise>>

-----------------------------------------------------------------------------

Next ==
    \/ Call \/ StopOwner
    \/ Take \/ ReleaseOther \/ StopGovernor \/ RestartGovernor
    \/ \E i \in Ids :
        \/ SendLate(i) \/ DropWaiter(i) \/ TakeBack(i) \/ Release(i)
        \/ ReadToken(i) \/ ReadGovernorStop(i) \/ StopPromise(i) \/ ReadPromiseStop(i)
    \/ UNCHANGED vars

\* The calls, the stops, the new start, and the release of the token 0 can
\* occur, or not. Each other step occurs when it stays possible.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Take)
    /\ \A i \in Ids :
        /\ WF_vars(SendLate(i)) /\ WF_vars(DropWaiter(i)) /\ WF_vars(TakeBack(i))
        /\ WF_vars(Release(i)) /\ WF_vars(ReadToken(i)) /\ WF_vars(ReadGovernorStop(i))
        /\ WF_vars(StopPromise(i)) /\ WF_vars(ReadPromiseStop(i))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ called \in 0..Calls
    /\ owner \in {"up", "down"}
    /\ gov \in {"up", "down"}
    /\ gen \in 1..2
    /\ held \subseteq 0..Calls
    /\ unsent \subseteq Ids
    /\ \A i \in Ids :
        /\ target[i] \in 1..2
        /\ waiter[i] \in {"none", "wait", "stopped"}
        /\ reply[i] \in BOOLEAN
        /\ promise[i] \in {"none", "pending", "token", "released", "rejected", "stopped"}

Limit == Cardinality(held) <= Size

\* The tokens go to the calls in the sequence of the calls.
InSequence == \A j, k \in 1..Len(grants) : j < k => grants[j] < grants[k]

\* Each promise settles, or stops with its owner. A promise can wait for the
\* token of the different owner.
EachSettles ==
    \A i \in Ids : (promise[i] = "pending") ~> (promise[i] /= "pending" \/ 0 \in held)

\* No waiter stays, also when the token 0 does not come back.
WaitersStop ==
    \A i \in Ids : (promise[i] = "stopped") ~> (waiter[i] = "stopped")

\* A token in use is in a promise, or it comes back.
NoLostToken ==
    \A i \in Ids : (i \in held) ~> (i \notin held \/ promise[i] = "token")

=============================================================================
