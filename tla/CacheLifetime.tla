---------------------------- MODULE CacheLifetime ----------------------------
(* The lifetime of a Web.Cache in the store, and the quota of the store.    *)
(*                                                                          *)
(* A cache with a name stays until CacheStorage.delete/1. The Service       *)
(* Workers Standard specifies that a Cache object continues to work after   *)
(* the delete. On the BEAM, a Cache object is a value: the store cannot     *)
(* know when the last copy of it goes away. Thus the items of a cache with  *)
(* no name have a time:                                                     *)
(*   * the delete starts a timer for the cache, and each write to a cache   *)
(*     with no name starts a new one;                                       *)
(*   * the end of the timer is a message to the store. It has the token of  *)
(*     its timer: a message of a timer that is not the last one of the      *)
(*     cache has no effect, because a cancel can come after the message;    *)
(*   * the store then removes the items. The object continues to work, with *)
(*     an empty cache.                                                      *)
(*                                                                          *)
(* The store counts the size of all the items. A put that is more than the  *)
(* quota first removes the other caches with no name. If this is not        *)
(* sufficient, the put fails, and changes nothing.                          *)
(*                                                                          *)
(* The model has one name. Each open after a delete makes a new cache. Each *)
(* item has the size 1.                                                     *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The tests use those values to make sure that the     *)
(* properties find a design that is not correct.                            *)

EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxCaches,   \* the count of the caches
    MaxWrites,   \* the count of the puts and the deletes of an item
    Quota,       \* the largest size of all the items
    Bug          \* "none", or the name of a rule to remove

VARIABLES
    name,      \* the cache with the name, or 0
    opened,    \* the count of the caches that open made
    items,     \* the count of the items of each cache
    timer,     \* the token of the last timer of each cache, or 0
    running,   \* the timers that did not end: pairs of a cache and a token
    mailbox,   \* the messages of the timers that ended
    used,      \* the size of the items, as the store counts it
    token,     \* the last token
    writes,    \* the count of the writes
    early,     \* TRUE after a cache lost its items before its time
    refused    \* TRUE after a put failed while there was space for it

vars == <<name, opened, items, timer, running, mailbox, used, token, writes, early, refused>>

Caches == 1..MaxCaches

Init ==
    /\ name = 0
    /\ opened = 0
    /\ items = [c \in Caches |-> 0]
    /\ timer = [c \in Caches |-> 0]
    /\ running = {}
    /\ mailbox = {}
    /\ used = 0
    /\ token = 0
    /\ writes = 0
    /\ early = FALSE
    /\ refused = FALSE

RECURSIVE Sum(_, _)
Sum(f, set) == IF set = {} THEN 0
               ELSE LET c == CHOOSE c \in set : TRUE IN f[c] + Sum(f, set \ {c})

\* The timers of the other caches, and a new timer of cache c.
Restart(c) ==
    /\ token' = token + 1
    /\ timer' = [timer EXCEPT ![c] = token + 1]
    /\ running' = {p \in running : p[1] # c} \cup {<<c, token + 1>>}

Open ==
    /\ name = 0
    /\ opened < MaxCaches
    /\ opened' = opened + 1
    /\ name' = opened + 1
    /\ UNCHANGED <<items, timer, running, mailbox, used, token, writes, early, refused>>

\* CacheStorage.delete/1. A cache with no items needs no timer.
DeleteName ==
    /\ name # 0
    /\ name' = 0
    /\ IF items[name] = 0 \/ Bug = "no_timer"
          THEN UNCHANGED <<timer, running, token>>
          ELSE Restart(name)
    /\ UNCHANGED <<opened, items, mailbox, used, writes, early, refused>>

\* The caches with no name that a put to cache c can remove.
Others(c) ==
    IF Bug = "evict_all" THEN Caches \ {c}
    ELSE IF Bug = "no_evict" THEN {}
    ELSE Caches \ {c, name}

\* A put of one item with a Cache object of cache c.
Put(c) ==
    /\ c <= opened
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ LET full == used + 1 > Quota
           others == IF full THEN Others(c) ELSE {}
           kept == used - Sum(items, others) IN
       IF kept + 1 > Quota
          THEN /\ refused' = (refused \/ Sum(items, {c, name} \ {0}) + 1 <= Quota)
               /\ UNCHANGED <<items, timer, running, used, token, early>>
          ELSE /\ items' = [d \in Caches |->
                              IF d = c THEN items[d] + 1
                              ELSE IF d \in others THEN 0 ELSE items[d]]
               /\ used' = kept + 1
               /\ early' = (early \/ (name \in others /\ items[name] > 0))
               /\ UNCHANGED refused
               /\ IF c = name \/ (Bug = "write_no_timer" /\ timer[c] = 0)
                     THEN UNCHANGED <<timer, running, token>>
                     ELSE Restart(c)
    /\ UNCHANGED <<name, opened, mailbox>>

\* A delete of one item with a Cache object of cache c.
DeleteItem(c) ==
    /\ items[c] > 0
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ items' = [items EXCEPT ![c] = items[c] - 1]
    /\ used' = IF Bug = "keep_used" THEN used ELSE used - 1
    /\ IF c = name THEN UNCHANGED <<timer, running, token>> ELSE Restart(c)
    /\ UNCHANGED <<name, opened, mailbox, early, refused>>

\* The end of a timer.
Ends(p) ==
    /\ p \in running
    /\ running' = running \ {p}
    /\ mailbox' = mailbox \cup {p}
    /\ UNCHANGED <<name, opened, items, timer, used, token, writes, early, refused>>

\* The store takes the message of a timer.
Expire(p) ==
    /\ p \in mailbox
    /\ mailbox' = mailbox \ {p}
    /\ IF timer[p[1]] = p[2] \/ Bug = "no_token"
          THEN /\ items' = [items EXCEPT ![p[1]] = 0]
               /\ used' = used - items[p[1]]
               /\ timer' = [timer EXCEPT ![p[1]] = 0]
               /\ early' = (early \/ (timer[p[1]] # p[2] /\ items[p[1]] > 0))
          ELSE UNCHANGED <<items, used, timer, early>>
    /\ UNCHANGED <<name, opened, running, token, writes, refused>>

Next ==
    \/ Open
    \/ DeleteName
    \/ \E c \in Caches : Put(c) \/ DeleteItem(c)
    \/ \E p \in running : Ends(p)
    \/ \E p \in mailbox : Expire(p)
    \* The run ends after the last write: the checker does not report it as
    \* a deadlock.
    \/ UNCHANGED vars

Fairness ==
    /\ WF_vars(\E p \in running : Ends(p))
    /\ WF_vars(\E p \in mailbox : Expire(p))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ name \in 0..MaxCaches
    /\ opened \in 0..MaxCaches
    /\ items \in [Caches -> 0..Quota]
    /\ timer \in [Caches -> 0..token]
    /\ used \in 0..Quota
    /\ early \in BOOLEAN
    /\ refused \in BOOLEAN

\* The store counts each item one time.
UsedIsSum == used = Sum(items, Caches)

\* A cache with a name does not lose its items, and a cache with no name
\* keeps them for the full time after its last write.
FullTime == ~early

\* A put fails only when the cache with the name and the cache of the put
\* have no space for it.
RefusedOnlyWhenFull == ~refused

\* The items of a cache with no name go away: they do not stay for an object
\* that no process has.
NoLeak == \A c \in Caches : (c # name /\ items[c] > 0) ~> (items[c] = 0)
=============================================================================
