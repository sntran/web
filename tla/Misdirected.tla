---------------------------- MODULE Misdirected ----------------------------
(* The status 421 (Misdirected Request) in fetch: see send_request/4 in     *)
(* Web.Dispatcher.HTTP. The Fetch Standard, "HTTP-network-or-cache fetch",  *)
(* sends the request again one time, on a new connection. A request with a  *)
(* body from a stream cannot go again: the caller gets the response 421.    *)
(*                                                                          *)
(* With Shared = FALSE, a connection of HTTP/1.1 has one request at a time. *)
(* It comes from the pool of the origin: an idle connection, or a slot for  *)
(* a new connection. The origin has no more connections than Limit. The new *)
(* attempt closes an idle connection of the pool, and connects in its slot. *)
(*                                                                          *)
(* With Shared = TRUE, the requests share one HTTP/2 connection, which the  *)
(* registry has. A request finds the connection in the registry, and then   *)
(* sends its message to the process of the connection: that process can     *)
(* stop between the two steps, and then the request looks again. The        *)
(* process leaves the registry before it gives the status 421 to a request. *)
(* It stops when it has no more requests.                                   *)
(*                                                                          *)
(* The connections have their numbers in the sequence of their start.       *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Requests,  \* the requests of the origin
    Streams,   \* the requests with a body from a stream
    MaxConns,  \* the number of the connections of a run
    Idle,      \* the idle connections of the pool at the start
    Limit,     \* the largest number of connections of the pool
    Shared,    \* TRUE for the shared connection of HTTP/2
    Bug        \* "none", or the name of a rule to remove

VARIABLES
    conn,      \* the state of each connection: "none", "open", or "closed"
    registry,  \* the shared connection that the registry has, or 0
    leaves,    \* the shared connections that must leave the registry
    left,      \* the shared connections that gave the status 421
    req,       \* the step of each request
    on,        \* the connection of each request, or 0
    first,     \* the connection of the first attempt of each request, or 0
    attempts,  \* the number of the attempts of each request
    status,    \* the last status of each request, or 0
    users      \* the requests that each connection had

vars == <<conn, registry, leaves, left, req, on, first, attempts, status, users>>

Conns == 1..MaxConns

Init ==
    /\ conn = [c \in Conns |-> IF ~Shared /\ c <= Idle THEN "open" ELSE "none"]
    /\ registry = 0
    /\ leaves = {}
    /\ left = {}
    /\ req = [r \in Requests |-> "new"]
    /\ on = [r \in Requests |-> 0]
    /\ first = [r \in Requests |-> 0]
    /\ attempts = [r \in Requests |-> 0]
    /\ status = [r \in Requests |-> 0]
    /\ users = [c \in Conns |-> {}]

\* The requests on a connection, and the connections of the pool with none.
On(c) == {r \in Requests : on[r] = c /\ req[r] \in {"sent", "head"}}
Open == {c \in Conns : conn[c] = "open"}
IdleConns == {c \in Open : On(c) = {}}

Free == {c \in Conns : conn[c] = "none"}
Newest == CHOOSE c \in Free : \A d \in Free : c <= d

\* The request goes on a connection.
Send(r, c) ==
    /\ req' = [req EXCEPT ![r] = "sent"]
    /\ on' = [on EXCEPT ![r] = c]
    /\ first' = [first EXCEPT ![r] = IF @ = 0 THEN c ELSE @]
    /\ attempts' = [attempts EXCEPT ![r] = @ + 1]
    /\ users' = [users EXCEPT ![c] = @ \cup {r}]

-----------------------------------------------------------------------------
\* The pool

\* A first attempt uses an idle connection.
TakeIdle(r, c) ==
    /\ ~Shared /\ c \in IdleConns
    /\ req[r] = "new" \/ (req[r] = "again" /\ Bug = "reuse_idle")
    /\ Send(r, c)
    /\ UNCHANGED <<conn, registry, leaves, left, status>>

\* A slot for a new connection.
Connect(r) ==
    /\ ~Shared
    /\ req[r] \in {"new", "again"}
    /\ IdleConns = {} /\ Cardinality(Open) < Limit /\ Free # {}
    /\ conn' = [conn EXCEPT ![Newest] = "open"]
    /\ Send(r, Newest)
    /\ UNCHANGED <<registry, leaves, left, status>>

\* The new attempt gets an idle connection: the connection closes, and a new
\* one opens in its slot.
Replace(r, c) ==
    /\ ~Shared /\ c \in IdleConns
    /\ req[r] = "again" /\ Bug # "reuse_idle" /\ Free # {}
    /\ conn' = [conn EXCEPT
        ![c] = IF Bug = "keep_idle" THEN @ ELSE "closed",
        ![Newest] = "open"]
    /\ Send(r, Newest)
    /\ UNCHANGED <<registry, leaves, left, status>>

-----------------------------------------------------------------------------
\* The shared connection

\* The request looks in the registry. With no connection there, it starts
\* one.
Find(r) ==
    /\ Shared
    /\ req[r] \in {"new", "again"}
    /\ IF registry # 0
       THEN on' = [on EXCEPT ![r] = registry] /\ UNCHANGED <<conn, registry>>
       ELSE /\ Free # {}
            /\ conn' = [conn EXCEPT ![Newest] = "open"]
            /\ registry' = Newest
            /\ on' = [on EXCEPT ![r] = Newest]
    /\ req' = [req EXCEPT ![r] = "found"]
    /\ UNCHANGED <<leaves, left, first, attempts, status, users>>

\* The message of the request comes to the process of the connection, or
\* that process stopped: then the request looks again.
Take(r) ==
    /\ req[r] = "found"
    /\ IF conn[on[r]] = "open"
       THEN Send(r, on[r])
       ELSE /\ req' = [req EXCEPT ![r] = IF attempts[r] = 0 THEN "new" ELSE "again"]
            /\ on' = [on EXCEPT ![r] = 0]
            /\ UNCHANGED <<first, attempts, users>>
    /\ UNCHANGED <<conn, registry, leaves, left, status>>

\* With "late_leave", the process leaves some time after the status.
Leave(c) ==
    /\ c \in leaves
    /\ leaves' = leaves \ {c}
    /\ registry' = IF registry = c THEN 0 ELSE registry
    /\ UNCHANGED <<conn, left, req, on, first, attempts, status, users>>

\* A connection that left the registry stops when it has no request.
Stop(c) ==
    /\ Shared
    /\ c \in left \ leaves /\ conn[c] = "open" /\ On(c) = {}
    /\ Bug # "no_stop"
    /\ conn' = [conn EXCEPT ![c] = "closed"]
    /\ UNCHANGED <<registry, leaves, left, req, on, first, attempts, status, users>>

-----------------------------------------------------------------------------
\* The response

\* The server gives a status to each request that it gets.
Answer(r, value) ==
    /\ req[r] = "sent"
    /\ req' = [req EXCEPT ![r] = "head"]
    /\ status' = [status EXCEPT ![r] = value]
    /\ IF Shared /\ value = 421
       THEN /\ left' = left \cup {on[r]}
            /\ IF Bug = "late_leave"
               THEN leaves' = leaves \cup {on[r]} /\ UNCHANGED registry
               ELSE /\ registry' = IF registry = on[r] THEN 0 ELSE registry
                    /\ UNCHANGED leaves
       ELSE UNCHANGED <<registry, leaves, left>>
    /\ UNCHANGED <<conn, on, first, attempts, users>>

Again(r) ==
    /\ status[r] = 421
    /\ attempts[r] = 1 \/ Bug = "no_limit"
    /\ r \notin Streams \/ Bug = "stream_again"
    /\ Bug # "no_new_attempt"

\* The process of the request gets the head. A new attempt closes the
\* connection of the pool, or stops its stream of the shared connection.
Head(r) ==
    /\ req[r] = "head"
    /\ req' = [req EXCEPT ![r] = IF Again(r) THEN "again" ELSE "done"]
    /\ on' = [on EXCEPT ![r] = 0]
    /\ conn' = IF Again(r) /\ ~Shared
               THEN [conn EXCEPT ![on[r]] = "closed"]
               ELSE conn
    /\ UNCHANGED <<registry, leaves, left, first, attempts, status, users>>

Next ==
    \/ \E r \in Requests :
        \/ Connect(r) \/ Find(r) \/ Take(r) \/ Head(r)
        \/ \E c \in IdleConns : TakeIdle(r, c) \/ Replace(r, c)
        \/ \E value \in {200, 421} : Answer(r, value)
    \/ \E c \in Conns : Leave(c) \/ Stop(c)

Fairness ==
    /\ \A r \in Requests :
        /\ WF_vars(Connect(r) \/ \E c \in IdleConns : TakeIdle(r, c) \/ Replace(r, c))
        /\ WF_vars(Find(r))
        /\ WF_vars(Take(r))
        /\ WF_vars(Head(r))
        /\ WF_vars(\E value \in {200, 421} : Answer(r, value))
    /\ \A c \in Conns : WF_vars(Leave(c)) /\ WF_vars(Stop(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ conn \in [Conns -> {"none", "open", "closed"}]
    /\ registry \in 0..MaxConns
    /\ leaves \subseteq Conns
    /\ left \subseteq Conns
    /\ req \in [Requests -> {"new", "found", "sent", "head", "again", "done"}]
    /\ on \in [Requests -> 0..MaxConns]
    /\ first \in [Requests -> 0..MaxConns]
    /\ status \in [Requests -> {0, 200, 421}]
    /\ users \in [Conns -> SUBSET Requests]

\* The new attempt goes on a connection that started after the connection of
\* the status 421.
NewerConnection ==
    \A r \in Requests :
        (attempts[r] > 1 /\ req[r] \in {"sent", "head"}) => on[r] > first[r]

\* The new attempt is the first request of its connection of the pool.
NewConnection ==
    \A r \in Requests :
        (~Shared /\ attempts[r] > 1 /\ req[r] \in {"sent", "head"}) => users[on[r]] = {r}

\* One new attempt at most.
OneMoreTime == \A r \in Requests : attempts[r] <= 2

\* A body from a stream goes one time.
StreamOneTime == \A r \in Streams : attempts[r] <= 1

\* The caller gets the status 421 only when no new attempt is possible.
LastStatus ==
    \A r \in Requests :
        (req[r] = "done" /\ status[r] = 421) => (attempts[r] = 2 \/ r \in Streams)

\* The pool has no more connections than its limit, and a connection of the
\* pool has one request at a time.
PoolLimit ==
    ~Shared => (Cardinality(Open) <= Limit /\ \A c \in Conns : Cardinality(On(c)) <= 1)

\* The registry has no connection that gave the status 421.
NoMisdirectedShared == registry \notin left \ leaves

\* Each request ends.
EachRequestEnds == \A r \in Requests : <>(req[r] = "done")

\* A shared connection that gave the status 421 closes.
LeftCloses == \A c \in Conns : (c \in left) ~> (conn[c] = "closed")
=============================================================================
