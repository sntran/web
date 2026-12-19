---------------------------- MODULE MixedSharing ----------------------------
(* The shared HTTP/2 connection of a TLS origin in the setting             *)
(* `[:http1, :http2]`: see Web.Dispatcher.HTTP.Exchange (`attempt/1`,      *)
(* `open/1`, and `share/2`) and Web.Dispatcher.HTTP.Multiplex (`share/2`). *)
(*                                                                          *)
(* A request first looks for the shared connection of the origin in the    *)
(* registry. When the registry has one, the request goes on it. Else the    *)
(* request asks the pool for a slot: it gets one, or it waits until a slot  *)
(* comes back. With its slot, the request looks in the registry again, and  *)
(* then it opens a new connection. The server selects the protocol of each  *)
(* new connection (ALPN):                                                   *)
(*                                                                          *)
(*   * HTTP/1.1: the request uses the connection of the pool, and the slot  *)
(*     goes back at the end. The connection stays in the pool.              *)
(*   * HTTP/2: the request starts the process of the shared connection,     *)
(*     and the start registers it. The slot goes back: the pool does not    *)
(*     own the connection. The request gives the socket to the process,     *)
(*     and then sends its request on it. When the registry has a shared     *)
(*     connection already (a race of two new connections), the start        *)
(*     fails: the new connection closes, and the request goes on the        *)
(*     shared connection.                                                   *)
(*                                                                          *)
(* The process of the shared connection reads the socket only after it has  *)
(* it: a stream starts after that. The server can close the shared          *)
(* connection for new streams (GOAWAY): it leaves the registry, and the     *)
(* requests on it that the server did not process go again. The next       *)
(* request then opens a new connection.                                     *)
(*                                                                          *)
(* A request sends its message to the process of the shared connection,    *)
(* and the process takes it later. A shared connection that has no request *)
(* stops at its idle time: it leaves the registry, and closes. A request    *)
(* whose message comes after the stop gets the stop from its monitor, and   *)
(* goes again: it looks in the registry, and then asks the pool. The idle   *)
(* time does not run before the process has the socket.                     *)
(*                                                                          *)
(* The module shows that the registry has one shared connection at most,    *)
(* that the registry has only a connection whose process runs, that a       *)
(* request has a slot only while it opens or uses a connection of the pool, *)
(* that each connection that is open has an owner, and that each request    *)
(* gets one answer: `answers` counts them.                                  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design:                                                      *)
(*                                                                          *)
(*   * "no_check": a new HTTP/2 connection registers also when the registry *)
(*     has a shared connection.                                             *)
(*   * "lost_request": the request of a connection that lost the race does  *)
(*     not go on the shared connection.                                     *)
(*   * "slot_leak": the slot of a new HTTP/2 connection does not go back.   *)
(*   * "open_conn": a connection that lost the race does not close.         *)
(*   * "down_lost": a request whose message comes after the idle stop of    *)
(*     the shared connection does not go again.                             *)
(*   * "no_unregister": the shared connection stops at its idle time before *)
(*     it leaves the registry.                                              *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Requests,    \* the requests
    Size,        \* the slots of the pool
    MaxGoaways,  \* the GOAWAY frames of the server
    MaxIdleStops, \* the idle stops of the shared connection
    MaxConns,    \* the connections that the model can open
    Bug          \* "none", or the name of a rule to remove

Conns == 1..MaxConns

VARIABLES
    req,      \* each request: "new", "waiting", "slot", "connecting",
              \* "h1", "opened", "giving", "queued" (its message goes to the
              \* process of the shared connection), "taken" (that process took
              \* it), "lost", or "done"
    on,       \* the connection of each request, or 0
    held,     \* the requests that have a slot, for the pool
    conn,     \* each connection: "none", "opening", "h1", "pooled", "h2",
              \* "handover", "shared", or "closed"
    reg,      \* the connections in the registry
    goaways,  \* the GOAWAY frames until now
    stops,    \* the idle stops until now
    answers   \* the answers of each request

vars == <<req, on, held, conn, reg, goaways, stops, answers>>

Init ==
    /\ req = [r \in Requests |-> "new"]
    /\ on = [r \in Requests |-> 0]
    /\ held = {}
    /\ conn = [c \in Conns |-> "none"]
    /\ reg = {}
    /\ goaways = 0
    /\ stops = 0
    /\ answers = [r \in Requests |-> 0]

\* The slots go back, or stay with the Bug "slot_leak".
Release(r) == IF Bug = "slot_leak" THEN held ELSE held \ {r}

\* A request looks in the registry. With a shared connection, it goes on
\* it. Else it asks the pool for a slot: a free slot, or a wait.
Attempt(r) ==
    /\ req[r] = "new"
    /\ IF reg # {}
       THEN \E c \in reg :
              /\ req' = [req EXCEPT ![r] = "queued"]
              /\ on' = [on EXCEPT ![r] = c]
              /\ UNCHANGED held
       ELSE IF Cardinality(held) < Size
       THEN /\ req' = [req EXCEPT ![r] = "slot"]
            /\ held' = held \cup {r}
            /\ UNCHANGED on
       ELSE /\ req' = [req EXCEPT ![r] = "waiting"]
            /\ UNCHANGED <<on, held>>
    /\ UNCHANGED <<conn, reg, goaways, stops, answers>>

\* A slot came back: the pool gives it to a request that waits.
Grant(r) ==
    /\ req[r] = "waiting" /\ Cardinality(held) < Size
    /\ req' = [req EXCEPT ![r] = "slot"]
    /\ held' = held \cup {r}
    /\ UNCHANGED <<on, conn, reg, goaways, stops, answers>>

\* With its slot, the request looks in the registry again: a shared
\* connection can be there after the wait. With one, the slot goes back.
\* Else the request opens a new connection.
Open(r) ==
    /\ req[r] = "slot"
    /\ IF reg # {}
       THEN \E c \in reg :
              /\ req' = [req EXCEPT ![r] = "queued"]
              /\ on' = [on EXCEPT ![r] = c]
              /\ held' = held \ {r}
              /\ UNCHANGED conn
       ELSE \E c \in Conns :
              /\ conn[c] = "none"
              /\ conn' = [conn EXCEPT ![c] = "opening"]
              /\ req' = [req EXCEPT ![r] = "connecting"]
              /\ on' = [on EXCEPT ![r] = c]
              /\ UNCHANGED held
    /\ UNCHANGED <<reg, goaways, stops, answers>>

\* The server selects the protocol of the new connection.
Connected(r, protocol) ==
    /\ req[r] = "connecting"
    /\ conn' = [conn EXCEPT ![on[r]] = protocol]
    /\ req' = [req EXCEPT ![r] = IF protocol = "h1" THEN "h1" ELSE "opened"]
    /\ UNCHANGED <<on, held, reg, goaways, stops, answers>>

\* A request on a connection of HTTP/1.1: the answer comes, the connection
\* goes to the pool, and the slot goes back.
Finish(r) ==
    /\ req[r] = "h1"
    /\ req' = [req EXCEPT ![r] = "done"]
    /\ answers' = [answers EXCEPT ![r] = @ + 1]
    /\ conn' = [conn EXCEPT ![on[r]] = "pooled"]
    /\ held' = held \ {r}
    /\ UNCHANGED <<on, reg, goaways, stops>>

\* A new connection selected HTTP/2. The start of the process of the
\* shared connection registers it, and the slot goes back. When the
\* registry has a shared connection, the start fails: the new connection
\* closes, and the request goes on the shared connection.
Share(r) ==
    /\ req[r] = "opened"
    /\ held' = Release(r)
    /\ IF reg = {} \/ Bug = "no_check"
       THEN /\ reg' = reg \cup {on[r]}
            /\ conn' = [conn EXCEPT ![on[r]] = "handover"]
            /\ req' = [req EXCEPT ![r] = "giving"]
            /\ UNCHANGED on
       ELSE \E c \in reg :
              /\ conn' = [conn EXCEPT ![on[r]] = IF Bug = "open_conn" THEN "h2" ELSE "closed"]
              /\ req' = [req EXCEPT ![r] = IF Bug = "lost_request" THEN "lost" ELSE "queued"]
              /\ on' = [on EXCEPT ![r] = c]
              /\ UNCHANGED reg
    /\ UNCHANGED <<goaways, stops, answers>>

\* The request gives the socket to the process of the shared connection,
\* and then sends its request: the process takes the socket.
Give(r) ==
    /\ req[r] = "giving"
    /\ conn' = [conn EXCEPT ![on[r]] = "shared"]
    /\ req' = [req EXCEPT ![r] = "queued"]
    /\ UNCHANGED <<on, held, reg, goaways, stops, answers>>

\* The process of the shared connection takes the request. It runs only
\* when it has the socket.
Take(r) ==
    /\ req[r] = "queued" /\ conn[on[r]] = "shared"
    /\ req' = [req EXCEPT ![r] = "taken"]
    /\ UNCHANGED <<on, held, conn, reg, goaways, stops, answers>>

\* A stream starts only when the process has the socket. The server
\* processes the request, and the answer comes.
Respond(r) ==
    /\ req[r] = "taken" /\ conn[on[r]] = "shared"
    /\ req' = [req EXCEPT ![r] = "done"]
    /\ answers' = [answers EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<on, held, conn, reg, goaways, stops>>

\* The server closes the shared connection for new streams. The connection
\* leaves the registry. Its requests that the server did not process go
\* again. The streams that run end first: the model closes the connection
\* at once.
GoAway(c) ==
    /\ conn[c] = "shared" /\ goaways < MaxGoaways
    /\ conn' = [conn EXCEPT ![c] = "closed"]
    /\ reg' = reg \ {c}
    /\ goaways' = goaways + 1
    /\ req' = [r \in Requests |->
                 IF on[r] = c /\ req[r] \in {"queued", "taken"} THEN "new" ELSE req[r]]
    /\ UNCHANGED <<on, held, stops, answers>>

\* The shared connection had no request for its idle time: no stream, and
\* no request in its queue. It leaves the registry, and closes. The process
\* does not know the messages of the requests that come after the stop.
\* With the Bug "no_unregister", it stays in the registry until the registry
\* sees the stop.
IdleStop(c) ==
    /\ conn[c] = "shared" /\ stops < MaxIdleStops
    /\ ~\E r \in Requests : on[r] = c /\ req[r] = "taken"
    /\ conn' = [conn EXCEPT ![c] = "closed"]
    /\ reg' = IF Bug = "no_unregister" THEN reg ELSE reg \ {c}
    /\ stops' = stops + 1
    /\ UNCHANGED <<req, on, held, goaways, answers>>

\* The registry sees the stop of a process, and removes its key.
Unregister(c) ==
    /\ c \in reg /\ conn[c] = "closed"
    /\ reg' = reg \ {c}
    /\ UNCHANGED <<req, on, held, conn, goaways, stops, answers>>

\* The process of the shared connection stopped before it took the
\* request: the request gets the stop from its monitor, and goes again.
\* With the Bug "down_lost", it does not go again.
Down(r) ==
    /\ req[r] = "queued" /\ conn[on[r]] = "closed"
    /\ req' = [req EXCEPT ![r] = IF Bug = "down_lost" THEN "lost" ELSE "new"]
    /\ UNCHANGED <<on, held, conn, reg, goaways, stops, answers>>

\* Each request ended: nothing more occurs. A request that the Bug
\* "lost_request" lost does not end.
Done ==
    /\ \A r \in Requests : req[r] \in {"done", "lost"}
    /\ UNCHANGED vars

Next ==
    \/ \E r \in Requests :
        \/ Attempt(r) \/ Grant(r) \/ Open(r) \/ Finish(r) \/ Share(r) \/ Give(r)
        \/ Take(r) \/ Respond(r) \/ Down(r)
        \/ \E protocol \in {"h1", "h2"} : Connected(r, protocol)
    \/ \E c \in Conns : GoAway(c) \/ IdleStop(c) \/ Unregister(c)
    \/ Done

Fairness ==
    /\ \A r \in Requests :
        /\ WF_vars(Attempt(r)) /\ WF_vars(Grant(r)) /\ WF_vars(Open(r))
        /\ WF_vars(\E protocol \in {"h1", "h2"} : Connected(r, protocol))
        /\ WF_vars(Finish(r)) /\ WF_vars(Share(r)) /\ WF_vars(Give(r))
        /\ WF_vars(Take(r)) /\ WF_vars(Respond(r)) /\ WF_vars(Down(r))
    /\ \A c \in Conns : WF_vars(Unregister(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ req \in [Requests -> {"new", "waiting", "slot", "connecting", "h1", "opened",
                             "giving", "queued", "taken", "lost", "done"}]
    /\ on \in [Requests -> 0..MaxConns]
    /\ held \subseteq Requests
    /\ conn \in [Conns -> {"none", "opening", "h1", "pooled", "h2", "handover", "shared",
                           "closed"}]
    /\ reg \subseteq Conns
    /\ goaways \in 0..MaxGoaways
    /\ stops \in 0..MaxIdleStops
    /\ answers \in [Requests -> 0..1]

\* The registry has one shared connection at most.
OneShared == Cardinality(reg) <= 1

\* The registry has only a connection whose process runs: a request that
\* looks in the registry after the stop of the shared connection does not
\* find it.
RegistryLive == \A c \in reg : conn[c] \in {"handover", "shared"}

\* A request has a slot only while it opens a connection of the pool, or
\* uses one: the slot of a request on the shared connection went back.
SlotsBack == \A r \in held : req[r] \in {"slot", "connecting", "h1", "opened"}

\* Each open connection has an owner: the request that opens or uses it,
\* the pool, or the process of the shared connection. A connection that
\* lost the race is closed.
NoOrphan ==
    \A c \in Conns :
        conn[c] \in {"opening", "h1", "h2"} =>
            \E r \in Requests : on[r] = c /\ req[r] \in {"connecting", "h1", "opened"}

\* Each request gets its answer.
EachRequestAnswered == \A r \in Requests : <>(answers[r] = 1)
=============================================================================
