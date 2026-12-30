------------------------------- MODULE HTTPCache -------------------------------
(* The store of the HTTP cache of Web.fetch, and the requests that use it.  *)
(*                                                                          *)
(* The model has one resource on a server. Its state is a version, which    *)
(* only grows. A write is an unsafe request of this node, for example POST: *)
(* it changes the version, and the store then removes the item. A change is *)
(* a new version from a different client: the cache does not know it, thus  *)
(* a fresh item can be old, as HTTP permits.                                *)
(*                                                                          *)
(* A fetch reads the item. It uses a fresh item. Else it sends a request:   *)
(* the server answers with the version, or with "not modified" when the     *)
(* item has this version. The answer can wait on the network for each time: *)
(* the oldest answer can come last. Then the fetch gives the answer to the  *)
(* store, and it is complete.                                               *)
(*                                                                          *)
(* The guarantee: time does not go back. A fetch that starts after the end  *)
(* of a different fetch, or after the end of a write, gives the version of  *)
(* that fetch or write, or a later one. The rules:                          *)
(*   * the time of a request is the time before it reads the item;          *)
(*   * the store refuses the answer to a request that started before the    *)
(*     last write;                                                          *)
(*   * the quota can remove an item at each time. The store then refuses    *)
(*     the answer to a request that started before the receipt of the item; *)
(*   * a new answer replaces the item when its request started after the    *)
(*     receipt of the item. Else the dates of the server give the sequence; *)
(*   * the answer "not modified" changes only the item that the request     *)
(*     validated. An item that is not in the store stays out of it.         *)
(*                                                                          *)
(* A refresher validates an item in the background, for                     *)
(* stale-while-revalidate. It claims the item, and the store monitors it.   *)
(*                                                                          *)
(* The date of an answer is exact here. A date of HTTP has the resolution   *)
(* of one second: two versions in one second have no sequence for a cache.  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The tests use those values to make sure that the     *)
(* properties find a design that is not correct.                            *)

EXTENDS Naturals, FiniteSets

CONSTANTS
    Slots,       \* the fetches at the same time
    MaxFetches,  \* the count of the fetches
    MaxWrites,   \* the count of the writes
    MaxChanges,  \* the count of the changes by a different client
    Refreshers,  \* the processes that refresh an item
    MaxRefresh,  \* the count of the refreshes
    Bug          \* "none", or the name of a rule to remove

VARIABLES
    version,     \* the version of the resource on the server
    clock,       \* the time: each step that reads the clock moves it
    item,        \* the stored response, or NoItem
    barrier,     \* the store refuses the answers to older requests
    seen,        \* the last version that a complete fetch or write gave
    back,        \* TRUE when a fetch gave an older version than its floor
    pc,          \* the step of each fetch
    floor,       \* the value of seen at the start of the fetch
    started,     \* the time of the request
    base,        \* the item that the request validates, or 0
    got,         \* the version of the answer, or of the item
    date,        \* the date of the answer
    received,    \* the time of the receipt of the answer
    wpc,         \* the step of the write
    fetches, writes, changes, refreshes, \* the counts
    claim,       \* the refresher that the store knows for the item, or 0
    rpc,         \* the step of each refresher: "idle", "active", or "dead"
    target       \* the item of each refresher

fetch == <<pc, floor, started, base, got, date, received, fetches>>
refresh == <<claim, rpc, target, refreshes>>
vars == <<version, clock, item, barrier, seen, back, pc, floor, started, base, got, date,
          received, wpc, fetches, writes, changes, refreshes, claim, rpc, target>>

NoItem == [id |-> 0, version |-> 0, date |-> 0, received |-> 0, fresh |-> FALSE]

Max(a, b) == IF a > b THEN a ELSE b

Init ==
    /\ version = 1
    /\ clock = 1
    /\ item = NoItem
    /\ barrier = 0
    /\ seen = 0
    /\ back = FALSE
    /\ pc = [f \in Slots |-> "idle"]
    /\ floor = [f \in Slots |-> 0]
    /\ started = [f \in Slots |-> 0]
    /\ base = [f \in Slots |-> 0]
    /\ got = [f \in Slots |-> 0]
    /\ date = [f \in Slots |-> 0]
    /\ received = [f \in Slots |-> 0]
    /\ wpc = "idle"
    /\ fetches = 0
    /\ writes = 0
    /\ changes = 0
    /\ refreshes = 0
    /\ claim = 0
    /\ rpc = [r \in Refreshers |-> "idle"]
    /\ target = [r \in Refreshers |-> 0]

-----------------------------------------------------------------------------
\* A fetch

Start(f) ==
    /\ pc[f] = "idle"
    /\ fetches < MaxFetches
    /\ fetches' = fetches + 1
    /\ clock' = clock + 1
    /\ pc' = [pc EXCEPT ![f] = "select"]
    /\ floor' = [floor EXCEPT ![f] = seen]
    /\ started' = [started EXCEPT ![f] = clock + 1]
    /\ UNCHANGED <<version, item, barrier, seen, back, base, got, date, received, wpc, writes, changes>>
    /\ UNCHANGED refresh

\* A fetch that ended keeps no value.
Reset(f) ==
    /\ pc' = [pc EXCEPT ![f] = "idle"]
    /\ floor' = [floor EXCEPT ![f] = 0]
    /\ started' = [started EXCEPT ![f] = 0]
    /\ base' = [base EXCEPT ![f] = 0]
    /\ got' = [got EXCEPT ![f] = 0]
    /\ date' = [date EXCEPT ![f] = 0]
    /\ received' = [received EXCEPT ![f] = 0]

\* The fetch gives the version v to its caller.
Complete(f, v) ==
    /\ back' = (back \/ v < floor[f])
    /\ seen' = Max(seen, v)
    /\ Reset(f)

\* A fresh item answers the fetch.
Use(f) ==
    /\ pc[f] = "select"
    /\ item.id # 0
    /\ item.fresh
    /\ Complete(f, item.version)
    /\ UNCHANGED <<version, clock, item, barrier, wpc, fetches, writes, changes>>
    /\ UNCHANGED refresh

\* The request goes to the server. It validates a stale item. The cache mode
\* "reload" does not look at the item.
Send(f, reload) ==
    /\ pc[f] = "select"
    /\ reload \/ item.id = 0 \/ ~item.fresh
    /\ pc' = [pc EXCEPT ![f] = "sent"]
    /\ base' = [base EXCEPT ![f] = IF reload THEN 0 ELSE item.id]
    /\ got' = [got EXCEPT ![f] = IF reload THEN 0 ELSE item.version]
    /\ UNCHANGED <<version, clock, item, barrier, seen, back, floor, started, date, received, wpc,
                   fetches, writes, changes>>
    /\ UNCHANGED refresh

\* The server answers. The base stays for the answer "not modified" only.
Answer(f) ==
    /\ pc[f] = "sent"
    /\ clock' = clock + 1
    /\ pc' = [pc EXCEPT ![f] = "answered"]
    /\ base' = [base EXCEPT ![f] = IF got[f] = version THEN base[f] ELSE 0]
    /\ got' = [got EXCEPT ![f] = version]
    /\ date' = [date EXCEPT ![f] = clock + 1]
    /\ UNCHANGED <<version, item, barrier, seen, back, floor, started, received, wpc, fetches,
                   writes, changes>>
    /\ UNCHANGED refresh

Receive(f) ==
    /\ pc[f] = "answered"
    /\ clock' = clock + 1
    /\ pc' = [pc EXCEPT ![f] = "received"]
    /\ received' = [received EXCEPT ![f] = clock + 1]
    /\ started' = [started EXCEPT ![f] = IF Bug = "late_start" THEN clock + 1 ELSE @]
    /\ UNCHANGED <<version, item, barrier, seen, back, floor, base, got, date, wpc, fetches,
                   writes, changes>>
    /\ UNCHANGED refresh

NewItem(f) ==
    [id |-> clock + 1, version |-> got[f], date |-> date[f], received |-> received[f],
     fresh |-> TRUE]

\* The store refuses the answer.
Refused(f) ==
    \/ Bug # "no_barrier" /\ started[f] <= barrier
    \/ /\ Bug # "no_date"
       /\ item.id # 0
       /\ started[f] <= item.received
       /\ date[f] < item.date

\* The answer goes to the store, and the fetch is complete.
Store(f) ==
    /\ pc[f] = "received"
    /\ Complete(f, got[f])
    /\ LET replaces ==
             IF base[f] # 0
               THEN item.id = base[f] \/ (Bug = "update_missing" /\ item.id = 0)
               ELSE ~Refused(f) IN
       IF replaces
         THEN /\ item' = NewItem(f)
              /\ clock' = clock + 1
              /\ claim' = 0
         ELSE UNCHANGED <<item, clock, claim>>
    /\ UNCHANGED <<version, barrier, wpc, fetches, writes, changes, rpc, target, refreshes>>

\* An abort, or an error of the network.
Fail(f) ==
    /\ pc[f] = "sent"
    /\ Reset(f)
    /\ UNCHANGED <<version, clock, item, barrier, seen, back, wpc, fetches, writes, changes>>
    /\ UNCHANGED refresh

-----------------------------------------------------------------------------
\* The other steps

\* The server does the unsafe request. Its response is on the network.
Write ==
    /\ wpc = "idle"
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ version' = version + 1
    /\ wpc' = "written"
    /\ UNCHANGED <<clock, item, barrier, seen, back, changes>>
    /\ UNCHANGED fetch
    /\ UNCHANGED refresh

\* The response comes: the store removes the item, and the write is complete.
Written ==
    /\ wpc = "written"
    /\ wpc' = "idle"
    /\ clock' = clock + 1
    /\ barrier' = clock + 1
    /\ item' = NoItem
    /\ claim' = 0
    /\ seen' = Max(seen, version)
    /\ UNCHANGED <<version, back, writes, changes, rpc, target, refreshes>>
    /\ UNCHANGED fetch

Change ==
    /\ wpc = "idle"
    /\ changes < MaxChanges
    /\ changes' = changes + 1
    /\ version' = version + 1
    /\ UNCHANGED <<clock, item, barrier, seen, back, wpc, writes>>
    /\ UNCHANGED fetch
    /\ UNCHANGED refresh

\* The end of the freshness lifetime.
Expire ==
    /\ item.fresh
    /\ item' = [item EXCEPT !.fresh = FALSE]
    /\ UNCHANGED <<version, clock, barrier, seen, back, wpc, writes, changes>>
    /\ UNCHANGED fetch
    /\ UNCHANGED refresh

\* The quota removes the item.
Evict ==
    /\ item.id # 0
    /\ item' = NoItem
    /\ claim' = 0
    /\ barrier' = IF Bug = "quiet_evict" THEN barrier ELSE Max(barrier, item.received)
    /\ UNCHANGED <<version, clock, seen, back, wpc, writes, changes, rpc, target, refreshes>>
    /\ UNCHANGED fetch

-----------------------------------------------------------------------------
\* The refreshers

Claim(r) ==
    /\ rpc[r] = "idle"
    /\ refreshes < MaxRefresh
    /\ item.id # 0
    /\ ~item.fresh
    /\ claim = 0 \/ Bug = "no_claim"
    /\ refreshes' = refreshes + 1
    /\ claim' = r
    /\ rpc' = [rpc EXCEPT ![r] = "active"]
    /\ target' = [target EXCEPT ![r] = item.id]
    /\ UNCHANGED <<version, clock, item, barrier, seen, back, wpc, writes, changes>>
    /\ UNCHANGED fetch

\* The server gives "not modified": the item is fresh again.
Refreshed(r) ==
    /\ rpc[r] = "active"
    /\ rpc' = [rpc EXCEPT ![r] = "dead"]
    /\ IF item.id = target[r] /\ item.version = version
         THEN /\ item' = [item EXCEPT !.fresh = TRUE, !.id = clock + 1]
              /\ clock' = clock + 1
              /\ claim' = 0
         ELSE UNCHANGED <<item, clock, claim>>
    /\ UNCHANGED <<version, barrier, seen, back, wpc, writes, changes, target, refreshes>>
    /\ UNCHANGED fetch

\* The process stops at each time, for example for an error of the network.
Dies(r) ==
    /\ rpc[r] = "active"
    /\ rpc' = [rpc EXCEPT ![r] = "dead"]
    /\ UNCHANGED <<version, clock, item, barrier, seen, back, wpc, writes, changes, claim, target,
                   refreshes>>
    /\ UNCHANGED fetch

\* The monitor tells the store the end of the process.
Down(r) ==
    /\ rpc[r] = "dead"
    /\ rpc' = [rpc EXCEPT ![r] = "idle"]
    /\ claim' = IF claim = r /\ Bug # "no_monitor" THEN 0 ELSE claim
    /\ UNCHANGED <<version, clock, item, barrier, seen, back, wpc, writes, changes, target, refreshes>>
    /\ UNCHANGED fetch

-----------------------------------------------------------------------------

Next ==
    \/ \E f \in Slots : \/ Start(f)
                        \/ Use(f)
                        \/ Send(f, TRUE)
                        \/ Send(f, FALSE)
                        \/ Answer(f)
                        \/ Receive(f)
                        \/ Store(f)
                        \/ Fail(f)
    \/ Write
    \/ Written
    \/ Change
    \/ Expire
    \/ Evict
    \/ \E r \in Refreshers : Claim(r) \/ Refreshed(r) \/ Dies(r) \/ Down(r)

Fairness ==
    /\ \A r \in Refreshers : WF_vars(Refreshed(r) \/ Dies(r))
    /\ \A r \in Refreshers : WF_vars(Down(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ version \in 1..(1 + MaxWrites + MaxChanges)
    /\ item.version \in 0..version
    /\ barrier \in 0..clock
    /\ seen \in 0..version
    /\ \A f \in Slots : pc[f] \in {"idle", "select", "sent", "answered", "received"}
    /\ wpc \in {"idle", "written"}
    /\ \A r \in Refreshers : rpc[r] \in {"idle", "active", "dead"}

\* Time does not go back.
Monotonic == ~back

\* The item is never older than a version that a complete write gave.
NoOldItem == wpc = "idle" /\ MaxChanges = 0 /\ item.id # 0 => item.version = version

\* Two processes do not refresh the same item.
OneRefresh ==
    \A r, s \in Refreshers :
        r # s /\ rpc[r] = "active" /\ rpc[s] = "active" => target[r] # target[s]

\* A claim ends: a refresher that stopped does not keep the item stale.
ClaimEnds == (claim # 0) ~> (claim = 0)
=============================================================================
