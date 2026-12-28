----------------------------- MODULE ReleasedLock -----------------------------
(* The promises of the reader locks of one stream: the promise "closed" of *)
(* a reader, and the same for the promises "ready" and "closed" of a       *)
(* writer.                                                                  *)
(*                                                                          *)
(* The stream makes the promise of a lock at the first request. The        *)
(* Streams Standard keeps the identity of a promise that the release of    *)
(* the lock rejects: each later request of that reader gives the same      *)
(* promise. In JavaScript, the promise goes away with the reader. Here the *)
(* promise is a process, and the stream keeps an entry for it:             *)
(*                                                                          *)
(*   * At the release, the stream rejects the pending promise, tells it    *)
(*     that it needs no outcome (its linger time starts), and monitors it. *)
(*   * At the stop of the promise (the linger time, or the stop of its     *)
(*     owner), the stream gets DOWN and removes the entry. A later request *)
(*     gets a new rejected promise.                                         *)
(*   * A request examines the process of an entry: a promise that stopped, *)
(*     whose DOWN did not come yet, gives a new rejected promise.          *)
(*   * A promise that settled before the release (the stream closed or     *)
(*     errored) is replaced at the release, as the Standard specifies.     *)
(*                                                                          *)
(* A lock is used one time. The constant Bug is "none" for the design.     *)
(* Each other value removes one rule of the design.                         *)
EXTENDS Naturals

CONSTANTS
    Locks,  \* the locks that readers take one after the other
    Bug     \* "none", or the name of a rule to remove

VARIABLES
    holder,     \* the lock that holds the stream, or "none"
    used,       \* the locks that a reader took
    status,     \* the promise of a lock: "none", "pending", "rejected", or "settled"
    alive,      \* alive[l]: the process of the promise of l is alive
    forgotten,  \* forgotten[l]: the linger time of the promise of l started
    entry,      \* entry[l]: the stream keeps the promise of l
    monitored,  \* monitored[l]: the stream monitors the promise of l
    last        \* the answer to the last request: [lock, result]

vars == <<holder, used, status, alive, forgotten, entry, monitored, last>>

None == "none"

Results == {"none", "same", "dead", "fresh"}

Init ==
    /\ holder = None
    /\ used = {}
    /\ status = [l \in Locks |-> "none"]
    /\ alive = [l \in Locks |-> FALSE]
    /\ forgotten = [l \in Locks |-> FALSE]
    /\ entry = [l \in Locks |-> FALSE]
    /\ monitored = [l \in Locks |-> FALSE]
    /\ last = [lock |-> None, result |-> "none"]

\* A reader takes the free lock l.
Acquire(l) ==
    /\ holder = None
    /\ l \notin used
    /\ holder' = l
    /\ used' = used \cup {l}
    /\ UNCHANGED <<status, alive, forgotten, entry, monitored, last>>

\* The reader of lock l asks for its promise "closed".
Ask(l) ==
    /\ l \in used
    /\ IF entry[l]
          THEN /\ last' = [lock |-> l,
                           result |-> IF alive[l] THEN "same"
                                      ELSE IF Bug = "no_alive_check" THEN "dead"
                                      ELSE "fresh"]
               /\ UNCHANGED <<holder, used, status, alive, forgotten, entry, monitored>>
          ELSE IF l = holder /\ status[l] = "none"
          THEN /\ status' = [status EXCEPT ![l] = "pending"]
               /\ alive' = [alive EXCEPT ![l] = TRUE]
               /\ entry' = [entry EXCEPT ![l] = TRUE]
               /\ last' = [lock |-> l, result |-> "same"]
               /\ UNCHANGED <<holder, used, forgotten, monitored>>
          ELSE /\ last' = [lock |-> l, result |-> "fresh"]
               /\ UNCHANGED <<holder, used, status, alive, forgotten, entry, monitored>>

\* The stream closes or errors while l holds it: the promise settles.
End(l) ==
    /\ holder = l
    /\ status[l] = "pending"
    /\ status' = [status EXCEPT ![l] = "settled"]
    /\ UNCHANGED <<holder, used, alive, forgotten, entry, monitored, last>>

\* The reader of the lock releases it.
Release ==
    /\ holder # None
    /\ holder' = None
    /\ LET l == holder IN
       CASE status[l] = "pending" ->
              /\ status' = [status EXCEPT ![l] = "rejected"]
              /\ forgotten' = [forgotten EXCEPT ![l] = Bug # "no_forget"]
              /\ monitored' = [monitored EXCEPT ![l] = Bug # "no_monitor"]
              /\ entry' = [entry EXCEPT ![l] = Bug # "drop_entry"]
         [] status[l] = "settled" ->
              /\ entry' = [entry EXCEPT ![l] = FALSE]
              /\ UNCHANGED <<status, forgotten, monitored>>
         [] OTHER ->
              UNCHANGED <<status, forgotten, monitored, entry>>
    /\ UNCHANGED <<used, alive, last>>

\* The linger time of the promise of l is complete.
Expire(l) ==
    /\ alive[l]
    /\ forgotten[l]
    /\ alive' = [alive EXCEPT ![l] = FALSE]
    /\ UNCHANGED <<holder, used, status, forgotten, entry, monitored, last>>

\* The owner of the promise of a released lock stops: the promise stops.
OwnerStop(l) ==
    /\ alive[l]
    /\ l # holder
    /\ alive' = [alive EXCEPT ![l] = FALSE]
    /\ UNCHANGED <<holder, used, status, forgotten, entry, monitored, last>>

\* The stream gets the DOWN of the promise of l.
Down(l) ==
    /\ ~alive[l]
    /\ monitored[l]
    /\ monitored' = [monitored EXCEPT ![l] = FALSE]
    /\ entry' = [entry EXCEPT ![l] = entry[l] /\ Bug = "keep_entry"]
    /\ UNCHANGED <<holder, used, status, alive, forgotten, last>>

Next ==
    \/ \E l \in Locks : Acquire(l) \/ Ask(l) \/ End(l) \/ Expire(l) \/ OwnerStop(l) \/ Down(l)
    \/ Release

Spec == Init /\ [][Next]_vars /\ \A l \in Locks : WF_vars(Expire(l)) /\ WF_vars(Down(l))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ holder \in Locks \cup {None}
    /\ used \subseteq Locks
    /\ status \in [Locks -> {"none", "pending", "rejected", "settled"}]
    /\ alive \in [Locks -> BOOLEAN]
    /\ forgotten \in [Locks -> BOOLEAN]
    /\ entry \in [Locks -> BOOLEAN]
    /\ monitored \in [Locks -> BOOLEAN]
    /\ last \in [lock : Locks \cup {None}, result : Results]

\* No request gives a promise that stopped.
NoDeadPromise == last.result # "dead"

\* While the promise that the release rejected is alive, each request of
\* that reader gives it: the Standard keeps its identity.
IdentityKept ==
    (last.lock # None /\ last.result = "fresh" /\ status[last.lock] = "rejected")
        => ~alive[last.lock]

\* The release rejects the pending promise of the lock.
RejectedAtRelease ==
    \A l \in used \ {holder} : status[l] \in {"none", "rejected", "settled"}

\* The stream keeps the entry of a released lock only while the promise is
\* alive, or while its DOWN can come.
NoStaleEntry ==
    \A l \in used \ {holder} : entry[l] => (alive[l] \/ monitored[l])

\* Each entry of a released lock goes away, also when no process awaits the
\* promise. Thus a stream with many locks does not keep an entry for each.
EntryGoes ==
    \A l \in Locks : (l \in used /\ l # holder /\ status[l] = "rejected") ~> ~entry[l]
=============================================================================
