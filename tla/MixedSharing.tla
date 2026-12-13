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
(* The module shows that the registry has one shared connection at most,    *)
(* that a request has a slot only while it opens or uses a connection of    *)
(* the pool, that each connection that is open has an owner, and that each  *)
(* request gets one answer: `answers` counts them.                          *)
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
EXTENDS Naturals, FiniteSets

CONSTANTS
    Requests,    \* the requests
    Size,        \* the slots of the pool
    MaxGoaways,  \* the GOAWAY frames of the server
    MaxConns,    \* the connections that the model can open
    Bug          \* "none", or the name of a rule to remove

Conns == 1..MaxConns

VARIABLES
    req,      \* each request: "new", "waiting", "slot", "connecting",
              \* "h1", "opened", "giving", "queued", "lost", or "done"
    on,       \* the connection of each request, or 0
    held,     \* the requests that have a slot, for the pool
    conn,     \* each connection: "none", "opening", "h1", "pooled", "h2",
              \* "handover", "shared", or "closed"
    reg,      \* the connections in the registry
    goaways,  \* the GOAWAY frames until now
    answers   \* the answers of each request

vars == <<req, on, held, conn, reg, goaways, answers>>

Init ==
    /\ req = [r \in Requests |-> "new"]
    /\ on = [r \in Requests |-> 0]
    /\ held = {}
    /\ conn = [c \in Conns |-> "none"]
    /\ reg = {}
    /\ goaways = 0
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
    /\ UNCHANGED <<conn, reg, goaways, answers>>

\* A slot came back: the pool gives it to a request that waits.
Grant(r) ==
    /\ req[r] = "waiting" /\ Cardinality(held) < Size
    /\ req' = [req EXCEPT ![r] = "slot"]
    /\ held' = held \cup {r}
    /\ UNCHANGED <<on, conn, reg, goaways, answers>>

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
    /\ UNCHANGED <<reg, goaways, answers>>

\* The server selects the protocol of the new connection.
Connected(r, protocol) ==
    /\ req[r] = "connecting"
    /\ conn' = [conn EXCEPT ![on[r]] = protocol]
    /\ req' = [req EXCEPT ![r] = IF protocol = "h1" THEN "h1" ELSE "opened"]
    /\ UNCHANGED <<on, held, reg, goaways, answers>>

\* A request on a connection of HTTP/1.1: the answer comes, the connection
\* goes to the pool, and the slot goes back.
Finish(r) ==
    /\ req[r] = "h1"
    /\ req' = [req EXCEPT ![r] = "done"]
    /\ answers' = [answers EXCEPT ![r] = @ + 1]
    /\ conn' = [conn EXCEPT ![on[r]] = "pooled"]
    /\ held' = held \ {r}
    /\ UNCHANGED <<on, reg, goaways>>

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
    /\ UNCHANGED <<goaways, answers>>

\* The request gives the socket to the process of the shared connection,
\* and then sends its request: the process takes the socket.
Give(r) ==
    /\ req[r] = "giving"
    /\ conn' = [conn EXCEPT ![on[r]] = "shared"]
    /\ req' = [req EXCEPT ![r] = "queued"]
    /\ UNCHANGED <<on, held, reg, goaways, answers>>

\* A stream starts only when the process has the socket. The server
\* processes the request, and the answer comes.
Respond(r) ==
    /\ req[r] = "queued" /\ conn[on[r]] = "shared"
    /\ req' = [req EXCEPT ![r] = "done"]
    /\ answers' = [answers EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<on, held, conn, reg, goaways>>

\* The server closes the shared connection for new streams. The connection
\* leaves the registry. Its requests that the server did not process go
\* again. The streams that run end first: the model closes the connection
\* at once.
GoAway(c) ==
    /\ conn[c] = "shared" /\ goaways < MaxGoaways
    /\ conn' = [conn EXCEPT ![c] = "closed"]
    /\ reg' = reg \ {c}
    /\ goaways' = goaways + 1
    /\ req' = [r \in Requests |-> IF on[r] = c /\ req[r] = "queued" THEN "new" ELSE req[r]]
    /\ UNCHANGED <<on, held, answers>>

\* Each request ended: nothing more occurs. A request that the Bug
\* "lost_request" lost does not end.
Done ==
    /\ \A r \in Requests : req[r] \in {"done", "lost"}
    /\ UNCHANGED vars

Next ==
    \/ \E r \in Requests :
        \/ Attempt(r) \/ Grant(r) \/ Open(r) \/ Finish(r) \/ Share(r) \/ Give(r)
        \/ Respond(r)
        \/ \E protocol \in {"h1", "h2"} : Connected(r, protocol)
    \/ \E c \in Conns : GoAway(c)
    \/ Done

Fairness ==
    \A r \in Requests :
        /\ WF_vars(Attempt(r)) /\ WF_vars(Grant(r)) /\ WF_vars(Open(r))
        /\ WF_vars(\E protocol \in {"h1", "h2"} : Connected(r, protocol))
        /\ WF_vars(Finish(r)) /\ WF_vars(Share(r)) /\ WF_vars(Give(r))
        /\ WF_vars(Respond(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ req \in [Requests -> {"new", "waiting", "slot", "connecting", "h1", "opened",
                             "giving", "queued", "lost", "done"}]
    /\ on \in [Requests -> 0..MaxConns]
    /\ held \subseteq Requests
    /\ conn \in [Conns -> {"none", "opening", "h1", "pooled", "h2", "handover", "shared",
                           "closed"}]
    /\ reg \subseteq Conns
    /\ goaways \in 0..MaxGoaways
    /\ answers \in [Requests -> 0..1]

\* The registry has one shared connection at most.
OneShared == Cardinality(reg) <= 1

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
