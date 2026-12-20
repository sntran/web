---------------------------- MODULE RequestRetry ----------------------------
(* The new attempts of a request of fetch after the failure of a connection *)
(* of the pool: see `retry/3` and `reconnect/1` in                          *)
(* Web.Dispatcher.HTTP.Exchange.                                            *)
(*                                                                          *)
(* The pool has idle connections. Each attempt of the request gets an idle  *)
(* connection (a connection that was used), else a new connection. The     *)
(* server can close an idle connection at each time, and the client knows   *)
(* it only when it uses the connection:                                     *)
(*                                                                          *)
(*   * The socket is closed before the write of the request: no byte of    *)
(*     the request went on the network (Unsent).                            *)
(*   * The server read the request, or a part of it, and closed the         *)
(*     connection with no response (Lost). The server can have done the    *)
(*     request.                                                             *)
(*                                                                          *)
(* After such a failure on a connection that was idle, the request goes    *)
(* again (RFC 9110, section 9.2.2):                                         *)
(*                                                                          *)
(*   * with each method when no byte of it went on the network, and with   *)
(*     an idempotent method (GET, HEAD, OPTIONS, PUT, DELETE) also after   *)
(*     the server read it;                                                  *)
(*   * MaxReconnects times at most, for each method: a server can close    *)
(*     each idle connection of the pool.                                    *)
(*                                                                          *)
(* A failure on a new connection does not give a new attempt. The module    *)
(* has one request: the requests of a pool do not change the rule of a     *)
(* request. The new attempts after a refusal of an HTTP/2 server are in     *)
(* SharedConnection.tla.                                                    *)
(*                                                                          *)
(* The module shows that the server gets a request with a method that is   *)
(* not idempotent one time at most, that a request has no more new attempts *)
(* than the limit, that a request fails only when a new attempt is not      *)
(* safe or is over the limit, and that each request ends.                   *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    IdleMax, \* the largest number of idle connections at the start
    Bug      \* "none", "retry_after_write", "no_retry_limit", or "idempotent_only"

MaxReconnects == 1

VARIABLES
    idem,       \* TRUE for a request with an idempotent method
    idle,       \* the idle connections of the pool
    phase,      \* "setup", "checkout", "sending", "sent", "done", or "failed"
    conn,       \* the connection of the attempt: "none", "reused", or "new"
    served,     \* the attempts whose bytes went to the server
    reconnects, \* the new attempts after a failure
    failure     \* the last failure: "none", "unsent", or "lost"

vars == <<idem, idle, phase, conn, served, reconnects, failure>>

Init ==
    /\ idem = FALSE
    /\ idle = 0
    /\ phase = "setup"
    /\ conn = "none"
    /\ served = 0
    /\ reconnects = 0
    /\ failure = "none"

\* The method of the request, and the idle connections of the pool.
Prepare(i, k) ==
    /\ phase = "setup"
    /\ idem' = i
    /\ idle' = k
    /\ phase' = "checkout"
    /\ UNCHANGED <<conn, served, reconnects, failure>>

\* The pool gives an idle connection, else a new one.
Checkout ==
    /\ phase = "checkout"
    /\ IF idle > 0
       THEN /\ conn' = "reused"
            /\ idle' = idle - 1
       ELSE /\ conn' = "new"
            /\ UNCHANGED idle
    /\ phase' = "sending"
    /\ UNCHANGED <<idem, served, reconnects, failure>>

\* A new attempt is safe when the server did not get the request, or when
\* the method is idempotent. With the Bug "retry_after_write", each attempt
\* goes again. With the Bug "idempotent_only", a request that the server
\* did not get goes again only with an idempotent method.
Safe(sent) ==
    CASE Bug = "retry_after_write" -> TRUE
      [] Bug = "idempotent_only" -> idem
      [] OTHER -> ~sent \/ idem

\* The request goes again on a different connection, or fails. With the
\* Bug "no_retry_limit", the new attempts have no limit.
Decide(sent) ==
    IF /\ conn = "reused"
       /\ Safe(sent)
       /\ (reconnects < MaxReconnects \/ Bug = "no_retry_limit")
    THEN /\ phase' = "checkout"
         /\ reconnects' = reconnects + 1
    ELSE /\ phase' = "failed"
         /\ UNCHANGED reconnects

\* The socket is closed before the write: no byte of the request went on
\* the network.
Unsent ==
    /\ phase = "sending"
    /\ failure' = "unsent"
    /\ Decide(FALSE)
    /\ UNCHANGED <<idem, idle, conn, served>>

\* The request goes on the network: the server can do it.
Write ==
    /\ phase = "sending"
    /\ phase' = "sent"
    /\ served' = served + 1
    /\ UNCHANGED <<idem, idle, conn, reconnects, failure>>

\* The server closes the connection with no response, after it read the
\* request or a part of it.
Lost ==
    /\ phase = "sent"
    /\ failure' = "lost"
    /\ Decide(TRUE)
    /\ UNCHANGED <<idem, idle, conn, served>>

\* The response comes.
Respond ==
    /\ phase = "sent"
    /\ phase' = "done"
    /\ UNCHANGED <<idem, idle, conn, served, reconnects, failure>>

\* The request ended: nothing more occurs.
Done ==
    /\ phase \in {"done", "failed"}
    /\ UNCHANGED vars

Next ==
    \/ \E i \in BOOLEAN, k \in 0..IdleMax : Prepare(i, k)
    \/ Checkout \/ Unsent \/ Write \/ Lost \/ Respond \/ Done

Fairness ==
    /\ WF_vars(\E i \in BOOLEAN, k \in 0..IdleMax : Prepare(i, k))
    /\ WF_vars(Checkout)
    /\ WF_vars(Unsent \/ Write)
    /\ WF_vars(Lost \/ Respond)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ idem \in BOOLEAN
    /\ idle \in 0..IdleMax
    /\ phase \in {"setup", "checkout", "sending", "sent", "done", "failed"}
    /\ conn \in {"none", "reused", "new"}
    /\ served \in 0..(IdleMax + 1)
    /\ reconnects \in 0..IdleMax
    /\ failure \in {"none", "unsent", "lost"}

\* The server gets a request with a method that is not idempotent one time
\* at most.
AtMostOnce == ~idem => served <= 1

\* A request has no more new attempts than the limit.
RetryLimit == reconnects <= MaxReconnects

\* A request fails only on a new connection, at the limit, or when the
\* server can have done a request with a method that is not idempotent.
FailsOnlyWhenUnsafe ==
    phase = "failed" =>
        \/ conn = "new"
        \/ reconnects = MaxReconnects
        \/ (failure = "lost" /\ ~idem)

\* Each request ends.
Ends == <>(phase \in {"done", "failed"})

=============================================================================
