----------------------------- MODULE ListenerCopy -----------------------------
(* The copy of the listeners in the process that runs them.                 *)
(*                                                                          *)
(* The module EventTarget specifies a dispatch that asks the store of the   *)
(* target for the clone of the list, and again before the call of each      *)
(* listener. The process that fires the events of a message port or a       *)
(* broadcast channel, the runner, keeps a copy of the list of its own       *)
(* target, and answers these requests itself. Thus a message needs no call  *)
(* to the store.                                                            *)
(*                                                                          *)
(* The store "own" and the runner have a counter. The store does the change *)
(* of a request, increases the counter, and then sends the reply. The       *)
(* runner reads the counter before each use of its copy. When the counter   *)
(* is not the number of the copy, the runner asks the store for a new copy, *)
(* and the store gives the number with it.                                  *)
(*                                                                          *)
(* The begin of a listener with once changes the list: it always goes to    *)
(* the store. A listener can dispatch an event to a different target. The   *)
(* store "other" is the store of that target: the runner has no copy of it, *)
(* and each request goes to the store.                                      *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    Listeners,  \* the listeners of the two targets
    Once,       \* the listeners with once
    MaxAdds,    \* the largest number of adds of a listener
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    list,    \* list[s] has the entries of the store s. Each add makes a new
             \* entry: a record with the listener, its add, and the store
    gen,     \* gen[l] is the number of adds of listener l
    count,   \* the counter of the store "own"
    copy,    \* the copy of the runner, and its number: 0 for no copy
    late,    \* TRUE while the copy has no number (only for a bug)
    busy,    \* the change that a store does now for a client: a record with
             \* the operation "add", "remove", or "none"
    gone,    \* the entries whose remove returned
    there,   \* the entries whose add returned, and that no request removes
    disp,    \* the store of the dispatch of the runner, or "none"
    rest,    \* the entries of the clone that the dispatch did not visit
    begun,   \* the entries whose listener was called
    errors   \* the rules that the runner broke

vars == <<list, gen, count, copy, late, busy, gone, there, disp, rest, begun, errors>>

Stores == {"own", "other"}

NoChange == [op |-> "none", s |-> "none", e |-> "none", counted |-> FALSE, replied |-> FALSE]

Idle == busy.op = "none"

Init ==
    /\ list = [s \in Stores |-> {}]
    /\ gen = [l \in Listeners |-> 0]
    /\ count = 1
    /\ copy = [n |-> 0, on |-> {}]
    /\ late = FALSE
    /\ busy = NoChange
    /\ gone = {}
    /\ there = {}
    /\ disp = "none"
    /\ rest = {}
    /\ begun = {}
    /\ errors = {}

Increase(s) == IF s = "own" THEN count + 1 ELSE count

-----------------------------------------------------------------------------
\* The request of a client that changes the list: the change, the counter, and
\* the reply. A store does one request at a time.

Add(s, l) ==
    /\ Idle
    /\ gen[l] < MaxAdds
    /\ \A e \in list[s] : e.l # l
    /\ LET e == [l |-> l, g |-> gen[l] + 1, s |-> s]
       IN /\ list' = [list EXCEPT ![s] = @ \cup {e}]
          /\ busy' = [s |-> s, e |-> e, op |-> "add", counted |-> FALSE, replied |-> FALSE]
    /\ gen' = [gen EXCEPT ![l] = @ + 1]
    /\ UNCHANGED <<count, copy, late, gone, there, disp, rest, begun, errors>>

Remove(e) ==
    /\ Idle
    /\ e \in list[e.s]
    /\ list' = [list EXCEPT ![e.s] = @ \ {e}]
    /\ busy' = [s |-> e.s, e |-> e, op |-> "remove", counted |-> FALSE, replied |-> FALSE]
    /\ there' = there \ {e}
    /\ UNCHANGED <<gen, count, copy, late, gone, disp, rest, begun, errors>>

Count ==
    /\ ~Idle
    /\ ~busy.counted
    /\ count' = Increase(busy.s)
    /\ busy' = IF busy.replied THEN NoChange ELSE [busy EXCEPT !.counted = TRUE]
    /\ UNCHANGED <<list, gen, copy, late, gone, there, disp, rest, begun, errors>>

\* With the bug "count_after_reply", the store sends the reply before it
\* increases the counter.
Reply ==
    /\ ~Idle
    /\ ~busy.replied
    /\ busy.counted \/ Bug = "count_after_reply"
    /\ busy' = IF busy.counted THEN NoChange ELSE [busy EXCEPT !.replied = TRUE]
    /\ gone' = IF busy.op = "remove" THEN gone \cup {busy.e} ELSE gone
    /\ there' = IF busy.op = "add" THEN there \cup {busy.e} ELSE there
    /\ UNCHANGED <<list, gen, count, copy, late, disp, rest, begun, errors>>

\* A dispatch in a different process begins a listener with once: the store
\* removes it.
OtherBegin(e) ==
    /\ Idle
    /\ e.l \in Once
    /\ e \in list[e.s]
    /\ list' = [list EXCEPT ![e.s] = @ \ {e}]
    /\ count' = Increase(e.s)
    /\ there' = there \ {e}
    /\ begun' = begun \cup {e}
    /\ UNCHANGED <<gen, copy, late, busy, gone, disp, rest, errors>>

-----------------------------------------------------------------------------
\* The dispatch of the runner

\* The store s does no request now: it answers.
Free(s) == Idle \/ busy.s # s

\* The runner has a copy only of its own store. With the bug "any_store", it
\* uses the copy for each store.
HasCopy(s) == s = "own" \/ Bug = "any_store"

\* The copy is the list that the store has now. With the bug
\* "no_count_check", the runner does not read the counter. With the bug
\* "check_at_clone", it reads the counter only for the clone.
Fresh ==
    /\ copy.n # 0
    /\ \/ copy.n = count
       \/ Bug = "no_count_check"
       \/ Bug = "check_at_clone" /\ disp # "none"

UsesCopy(s) == HasCopy(s) /\ Fresh

\* The runner reads the list of s: its copy, or the answer of the store, which
\* is the new copy. With the bug "number_after_copy", the runner reads the
\* number from the counter after it got the copy.
CanRead(s) == ~late /\ (UsesCopy(s) \/ Free(s))
Seen(s) == IF UsesCopy(s) THEN copy.on ELSE list[s]
Keep(s) ==
    IF HasCopy(s) /\ ~Fresh
       THEN /\ copy' = [n |-> (IF Bug = "number_after_copy" THEN 0 ELSE count), on |-> list[s]]
            /\ late' = (Bug = "number_after_copy")
       ELSE UNCHANGED <<copy, late>>

LateNumber ==
    /\ late
    /\ late' = FALSE
    /\ copy' = [copy EXCEPT !.n = count]
    /\ UNCHANGED <<list, gen, count, busy, gone, there, disp, rest, begun, errors>>

\* The clone of the list, at the start of a pass.
Clone(s) ==
    /\ disp = "none"
    /\ CanRead(s)
    /\ disp' = s
    /\ rest' = Seen(s)
    /\ Keep(s)
    /\ errors' = IF \A e \in there : e.s = s => e \in Seen(s)
                    THEN errors ELSE errors \cup {"added_missed"}
    /\ UNCHANGED <<list, gen, count, busy, gone, there, begun>>

Called(e, present) ==
    /\ rest' = rest \ {e}
    /\ begun' = IF present THEN begun \cup {e} ELSE begun
    /\ errors' = errors
                 \cup (IF present /\ e \in gone THEN {"removed_called"} ELSE {})
                 \cup (IF present /\ e.l \in Once /\ e \in begun THEN {"once_twice"} ELSE {})

\* The dispatch begins a listener of the clone: it is called when the list has
\* it. With the bug "once_from_copy", the runner also begins a listener with
\* once from its copy.
BeginFromList(e) ==
    /\ e \in rest
    /\ e.l \notin Once \/ Bug = "once_from_copy"
    /\ CanRead(disp)
    /\ Called(e, e \in Seen(disp))
    /\ Keep(disp)
    /\ UNCHANGED <<list, gen, count, busy, gone, there, disp>>

BeginOnce(e) ==
    /\ e \in rest
    /\ e.l \in Once /\ Bug # "once_from_copy"
    /\ ~late /\ Free(disp)
    /\ Called(e, e \in list[disp])
    /\ IF e \in list[disp]
          THEN /\ list' = [list EXCEPT ![disp] = @ \ {e}]
               /\ count' = Increase(disp)
               /\ there' = there \ {e}
          ELSE UNCHANGED <<list, count, there>>
    /\ UNCHANGED <<gen, copy, late, busy, gone, disp>>

End ==
    /\ disp # "none"
    /\ rest = {}
    /\ disp' = "none"
    /\ UNCHANGED <<list, gen, count, copy, late, busy, gone, there, rest, begun, errors>>

Next ==
    \/ \E s \in Stores, l \in Listeners : Add(s, l)
    \/ \E s \in Stores : \E e \in list[s] : Remove(e) \/ OtherBegin(e)
    \/ Count \/ Reply
    \/ \E s \in Stores : Clone(s)
    \/ \E e \in rest : BeginFromList(e) \/ BeginOnce(e)
    \/ LateNumber \/ End
    \/ UNCHANGED vars

Visit == \E e \in rest : BeginFromList(e) \/ BeginOnce(e)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Count) /\ WF_vars(Reply) /\ WF_vars(LateNumber)
    /\ SF_vars(Visit) /\ WF_vars(End)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ \A s \in Stores : \A e \in list[s] : e.l \in Listeners /\ e.s = s
    /\ gen \in [Listeners -> 0..MaxAdds]
    /\ count >= 1
    /\ copy.n <= count
    /\ late \in BOOLEAN
    /\ disp \in Stores \cup {"none"}
    /\ errors \subseteq {"removed_called", "added_missed", "once_twice"}

\* A copy with the number of the counter is the list of the store "own", when
\* the store does no request.
CopyIsList == (Idle /\ ~late /\ copy.n = count) => copy.on = list["own"]

\* When the remove of a listener returned, the runner does not call it.
RemovedNotCalled == "removed_called" \notin errors

\* When the add of a listener returned, the next pass has it.
AddedSeen == "added_missed" \notin errors

\* A listener with once runs one time at most, also when two processes
\* dispatch an event.
OnceOnce == "once_twice" \notin errors

\* Each dispatch ends.
DispatchEnds == disp # "none" ~> disp = "none"
=============================================================================
