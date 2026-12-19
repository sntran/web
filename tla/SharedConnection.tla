-------------------------- MODULE SharedConnection --------------------------
(* The shared HTTP/2 connection of an origin, for the setting `[:http2]`:  *)
(* see Web.Dispatcher.HTTP.Multiplex and Web.Dispatcher.HTTP.Exchange.     *)
(*                                                                          *)
(* The requests of an origin use the current connection. A request waits in *)
(* the queue of its connection, and gets a stream when the server allows    *)
(* one more. The server processes the request of a stream, and the         *)
(* response comes.                                                          *)
(*                                                                          *)
(* The server can close a connection for new streams (GOAWAY): it tells     *)
(* the streams that it did not process. The connection can also fail. Its  *)
(* socket can close before the client knows it: the write of the next      *)
(* stream then fails, and the server did not get that request. The         *)
(* next requests then use a new connection. A request that did not go to   *)
(* the server, or that the server did not process, goes again on the new    *)
(* connection. A request that can have run gives an error, only when the   *)
(* connection failed.                                                       *)
(*                                                                          *)
(* The server can also refuse the stream of a request (RST_STREAM with      *)
(* REFUSED_STREAM). The client counts each new attempt of a request: after  *)
(* the refusal of a stream, after a GOAWAY frame, and after a failure that  *)
(* the server did not get the request in. A request goes again MaxRefusals *)
(* times at most, then it gives an error. A connection that showed a        *)
(* stream that the server accepted counts also: a server can accept one    *)
(* stream and take back the next one on each new connection. A connection  *)
(* shows an accepted stream when a response comes, and when its GOAWAY     *)
(* frame tells a stream that the server processed. With the Bug            *)
(* "no_count_with_progress", the new attempts from such a connection do    *)
(* not count, and the request can go again with no limit.                  *)
(*                                                                          *)
(* The first new attempt that counts goes at once. Before each later one,   *)
(* the request waits: a server can refuse for a short time.                 *)
(* The wait is a timer message (see `wait/2` in Exchange), thus the signal  *)
(* of the request can abort it in the wait, and its caller can stop. The    *)
(* request then ends at once, and the timer stops. The model has no time:   *)
(* the wait is a state of the request.                                      *)
(*                                                                          *)
(* A request sends its message to the process of the current connection:    *)
(* the message can wait in the mailbox before the process takes it. A       *)
(* connection with no stream and no request in its queue stops at its       *)
(* idle time (the setting `:pool_idle_timeout`): it leaves the registry,    *)
(* sends GOAWAY with NO_ERROR, closes its socket, and its process stops.    *)
(* The next requests then use a new connection. A request whose message     *)
(* comes after the stop gets the stop from its monitor, and goes again on   *)
(* the new connection. That new attempt is not a refusal of the server: it  *)
(* does not count, and it does not wait. The process of a request starts    *)
(* to read a body from a stream (the requests StreamBodies) only when the   *)
(* process of the connection took the request: thus such a request also     *)
(* goes again after the stop. A body from a stream that started cannot go   *)
(* again: such a request gives the error of the server at its first         *)
(* refusal. The model has no time: the idle time can end at each step       *)
(* where the connection has no stream and no request in its queue.          *)
(*                                                                          *)
(* The module shows that the server processes each request one time at     *)
(* most, that a connection has no more streams than the server allows,     *)
(* that a request gives an error only after a failure of a connection or    *)
(* at the limit of the new attempts, that a request has no more new         *)
(* attempts than the limit, that a request waits before each new attempt   *)
(* after the first one, that an abort in the wait ends the request at once, *)
(* that each request ends, that an idle connection stops, that a            *)
(* connection does not stop at its idle time while it has a stream or a     *)
(* request in its queue, that no request goes to a connection after its     *)
(* idle stop, and that the stop of an idle connection does not count as a   *)
(* refusal.                                                                 *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Requests,     \* the requests
    StreamBodies, \* the requests with a body from a stream
    MaxStreams,   \* the streams that the server allows on one connection
    MaxConns,     \* the number of the last connection: it does not close
    MaxRefusals,  \* the refusals after which a request goes again
    Bug           \* "none", or the name of a rule to remove

Conns == 0..MaxConns

VARIABLES
    req,      \* each request: "new", "sent" (its message goes to the process of
              \* its connection, which did not take it yet), "queued", "open",
              \* "processed", "done", "error", "waiting" (the wait before a new
              \* attempt), or "aborted"
    on,       \* the connection of each request
    runs,     \* the number of times that the server processed each request
    conn,     \* each connection: "none", "open", "broken", "goaway", "closed", or
              \* "stopped". "broken": the socket closed, and the client does not
              \* know it. "stopped": the client closed the connection at its idle
              \* time, and its process stopped.
    current,  \* the connection that new requests use
    broke,    \* each request: TRUE after its connection failed while the
              \* request was one of its streams
    accepted, \* each connection: TRUE after a response showed the client
              \* a stream that the server accepted
    refusals, \* the refusals that the client counted for each request
    denied,   \* the new attempts of each request that must count, from the
              \* facts and not from the variable `refusals`
    waited,   \* the waits of each request that ended with a new attempt
    aborted,  \* each request: TRUE after an abort in the wait
    read,     \* each request: TRUE after the stream of its body started
    late,     \* each request: TRUE after it went to a connection that stopped
              \* before
    kept      \* TRUE while the registry has a connection that stopped (the Bug
              \* "no_unregister")

vars == <<req, on, runs, conn, current, broke, accepted, refusals, denied, waited, aborted,
          read, late, kept>>

\* The variables of the wait, for the actions that do not change them.
waitVars == <<waited, aborted>>

\* The variables of the idle stop, for the actions that do not change them.
idleVars == <<read, late, kept>>

Init ==
    /\ req = [r \in Requests |-> "new"]
    /\ on = [r \in Requests |-> 0]
    /\ runs = [r \in Requests |-> 0]
    /\ conn = [c \in Conns |-> IF c = 0 THEN "open" ELSE "none"]
    /\ current = 0
    /\ broke = [r \in Requests |-> FALSE]
    /\ accepted = [c \in Conns |-> FALSE]
    /\ refusals = [r \in Requests |-> 0]
    /\ denied = [r \in Requests |-> 0]
    /\ waited = [r \in Requests |-> 0]
    /\ aborted = [r \in Requests |-> FALSE]
    /\ read = [r \in Requests |-> FALSE]
    /\ late = [r \in Requests |-> FALSE]
    /\ kept = FALSE

Streams(c) == {r \in Requests : on[r] = c /\ req[r] \in {"open", "processed"}}

\* The requests in the queue of a connection.
Queued(c) == {r \in Requests : on[r] = c /\ req[r] = "queued"}

\* The requests that the process of a connection took: its streams, and the
\* requests in its queue.
Taken(c) == Streams(c) \cup Queued(c)

Ended == {"done", "error", "aborted"}

\* The body of the request is from a stream, and the stream started: it
\* cannot go again.
Spent(r) == r \in StreamBodies /\ read[r]

\* The server processed a stream of the connection: its GOAWAY frame tells
\* this.
Served(c) == \E r \in Requests : on[r] = c /\ runs[r] > 0

\* The GOAWAY frame of a connection tells the last stream that the server
\* accepted: the connection shows an accepted stream when the server
\* processed one of its streams.
Shown(c) == accepted[c] \/ Served(c)

\* The client counts each request that goes again. With the Bug
\* "no_count_with_progress", it counts only a request whose connection
\* showed no stream that the server accepted.
Counts(shown) == ~shown \/ Bug # "no_count_with_progress"

\* The next state of a request that the server did not process: it goes
\* again, or it gives an error at the limit of the refusals. After a
\* refusal that counts, the first new attempt goes at once, and each later
\* one waits. With the Bug "no_wait", no new attempt waits. A body from a
\* stream that started does not go again: the request gives the error.
Again(r, shown) ==
    IF Spent(r)
      THEN "error"
      ELSE IF Counts(shown) /\ refusals[r] >= MaxRefusals /\ Bug # "no_refusal_limit"
        THEN "error"
        ELSE IF Counts(shown) /\ refusals[r] >= 1 /\ Bug # "no_wait"
          THEN "waiting"
          ELSE "new"

\* The refusals after the requests `back` did not run on a connection.
\* The two numbers stop after the limit: the model stays finite. A request
\* that does not go again counts nothing.
Counted(back, shown) ==
    [r \in Requests |->
        IF r \in back /\ ~Spent(r) /\ Counts(shown) /\ refusals[r] <= MaxRefusals
          THEN refusals[r] + 1
          ELSE refusals[r]]

\* The new attempts that must count: each request in `back` goes again.
\* The number stops after the limit: the model stays finite.
Denied(back) ==
    [r \in Requests |->
        IF r \in back /\ denied[r] <= MaxRefusals + 1
          THEN denied[r] + 1
          ELSE denied[r]]

\* A request finds the current connection in the registry, and sends its
\* message to the process of the connection. The client does not see a
\* socket that closed. With the Bug "no_unregister", the registry keeps a
\* connection that stopped at its idle time, and the request goes to it.
\* With the Bug "early_read", the body from a stream starts at the send.
Submit(r) ==
    /\ req[r] = "new" /\ (conn[current] \in {"open", "broken"} \/ kept)
    /\ req' = [req EXCEPT ![r] = "sent"]
    /\ on' = [on EXCEPT ![r] = current]
    /\ late' = [late EXCEPT ![r] = @ \/ conn[current] = "stopped"]
    /\ read' = [read EXCEPT ![r] = @ \/ (Bug = "early_read" /\ r \in StreamBodies)]
    /\ UNCHANGED <<runs, conn, current, broke, accepted, refusals, denied, waitVars, kept>>

\* The process of the connection takes the request: it goes to the queue,
\* and a body from a stream starts. The process of a connection that the
\* server closed for new streams gives the request back at once, as a
\* request in its queue at the GOAWAY frame.
Take(r) ==
    /\ req[r] = "sent" /\ conn[on[r]] \in {"open", "broken", "goaway"}
    /\ read' = [read EXCEPT ![r] = @ \/ r \in StreamBodies]
    /\ IF conn[on[r]] = "goaway"
         THEN IF r \in StreamBodies
                THEN /\ req' = [req EXCEPT ![r] = "error"]
                     /\ denied' = Denied({r})
                     /\ UNCHANGED refusals
                ELSE /\ req' = [req EXCEPT ![r] = Again(r, Shown(on[r]))]
                     /\ refusals' = Counted({r}, Shown(on[r]))
                     /\ denied' = Denied({r})
         ELSE /\ req' = [req EXCEPT ![r] = "queued"]
              /\ UNCHANGED <<refusals, denied>>
    /\ UNCHANGED <<on, runs, conn, current, broke, accepted, waitVars, late, kept>>

\* The process of the connection stopped before it took the request: the
\* request gets the stop from its monitor, and goes again on a new
\* connection. The server did not get the request, and a body from a
\* stream did not start. The new attempt is not a refusal of the server:
\* it does not count, and it does not wait. With the Bug "down_fails", the
\* request gives an error. With the Bug "down_counts", the new attempt
\* counts as a refusal. A body from a stream that started cannot go again.
Down(r) ==
    /\ req[r] = "sent" /\ conn[on[r]] \in {"closed", "stopped"}
    /\ IF Bug = "down_fails" \/ Spent(r)
         THEN /\ req' = [req EXCEPT ![r] = "error"]
              /\ UNCHANGED refusals
         ELSE IF Bug = "down_counts"
           THEN /\ req' = [req EXCEPT ![r] = Again(r, FALSE)]
                /\ refusals' = Counted({r}, FALSE)
           ELSE /\ req' = [req EXCEPT ![r] = "new"]
                /\ UNCHANGED refusals
    /\ UNCHANGED <<on, runs, conn, current, broke, accepted, denied, waitVars, idleVars>>

\* A request in the queue gets a stream when the server allows one more.
Start(r) ==
    /\ req[r] = "queued" /\ conn[on[r]] = "open"
    /\ Cardinality(Streams(on[r])) < MaxStreams \/ Bug = "no_limit"
    /\ req' = [req EXCEPT ![r] = "open"]
    /\ UNCHANGED <<on, runs, conn, current, broke, accepted, refusals, denied, waitVars, idleVars>>

\* The server processes the request of a stream.
Process(r) ==
    /\ req[r] = "open" /\ conn[on[r]] \in {"open", "goaway"}
    /\ req' = [req EXCEPT ![r] = "processed"]
    /\ runs' = [runs EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<on, conn, current, broke, accepted, refusals, denied, waitVars, idleVars>>

\* The response comes: the connection shows a stream that the server
\* accepted.
Respond(r) ==
    /\ req[r] = "processed" /\ conn[on[r]] \in {"open", "goaway"}
    /\ req' = [req EXCEPT ![r] = "done"]
    /\ accepted' = [accepted EXCEPT ![on[r]] = TRUE]
    /\ UNCHANGED <<on, runs, conn, current, broke, refusals, denied, waitVars, idleVars>>

\* The server refuses the stream of a request, and does not process it. The
\* refusal counts always.
Refuse(r) ==
    /\ req[r] = "open" /\ conn[on[r]] \in {"open", "goaway"}
    /\ req' = [req EXCEPT ![r] = Again(r, FALSE)]
    /\ refusals' = Counted({r}, FALSE)
    /\ denied' = Denied({r})
    /\ UNCHANGED <<on, runs, conn, current, broke, accepted, waitVars, idleVars>>

\* The socket of a connection closes, and the client does not know it yet.
SocketCloses(c) ==
    /\ conn[c] = "open" /\ c < MaxConns
    /\ conn' = [conn EXCEPT ![c] = "broken"]
    /\ UNCHANGED <<req, on, runs, current, broke, accepted, refusals, denied, waitVars, idleVars>>

\* The next request starts a new connection when the current one takes no
\* new streams, and left the registry.
NewConnection ==
    /\ conn[current] \in {"goaway", "closed", "stopped"} /\ ~kept /\ current < MaxConns
    /\ current' = current + 1
    /\ conn' = [conn EXCEPT ![current + 1] = "open"]
    /\ UNCHANGED <<req, on, runs, broke, accepted, refusals, denied, waitVars, idleVars>>

\* The requests that go again after the GOAWAY frame of a connection.
Back(c) == Queued(c) \cup {r \in Streams(c) : req[r] = "open"}

\* The next state of a request on a connection that closes for new streams.
\* A request in the queue did not go to the server, and the server tells
\* the streams that it did not process: the two go again.
AtGoAway(r, c) ==
    IF on[r] # c THEN req[r]
    ELSE CASE req[r] = "queued" -> IF Bug = "fail_queued" THEN "error" ELSE Again(r, Shown(c))
           [] req[r] = "open" -> Again(r, Shown(c))
           [] req[r] = "processed" -> IF Bug = "retry_processed" THEN "new" ELSE "processed"
           [] OTHER -> req[r]

GoAway(c) ==
    /\ conn[c] = "open" /\ c < MaxConns
    /\ conn' = [conn EXCEPT ![c] = "goaway"]
    /\ req' = [r \in Requests |-> AtGoAway(r, c)]
    /\ refusals' = Counted(Back(c), Shown(c))
    /\ denied' = Denied(Back(c))
    /\ UNCHANGED <<on, runs, current, broke, accepted, waitVars, idleVars>>

\* The next state of a request on a connection that fails. A stream can
\* have run on the server: it gives an error. A request in the queue did
\* not go to the server: it goes again. The client knows an accepted stream
\* of this connection only from a response.
AtFailure(r, c) ==
    IF on[r] # c THEN req[r]
    ELSE CASE req[r] = "queued" -> IF Bug = "fail_queued" THEN "error" ELSE Again(r, accepted[c])
           [] req[r] \in {"open", "processed"} -> "error"
           [] OTHER -> req[r]

Fail(c) ==
    /\ conn[c] \in {"open", "goaway"} /\ c < MaxConns
    /\ conn' = [conn EXCEPT ![c] = "closed"]
    /\ req' = [r \in Requests |-> AtFailure(r, c)]
    /\ refusals' = Counted(Queued(c), accepted[c])
    /\ denied' = Denied(Queued(c))
    /\ broke' = [r \in Requests |-> broke[r] \/ r \in Streams(c)]
    /\ UNCHANGED <<on, runs, current, accepted, waitVars, idleVars>>

\* The client reads the close of a socket that closed: the connection fails.
Notice(c) ==
    /\ conn[c] = "broken"
    /\ conn' = [conn EXCEPT ![c] = "closed"]
    /\ req' = [r \in Requests |-> AtFailure(r, c)]
    /\ refusals' = Counted(Queued(c), accepted[c])
    /\ denied' = Denied(Queued(c))
    /\ broke' = [r \in Requests |-> broke[r] \/ r \in Streams(c)]
    /\ UNCHANGED <<on, runs, current, accepted, waitVars, idleVars>>

\* The write of a request in the queue fails on a socket that closed. The
\* server did not get the request: it goes again, and the connection fails
\* for the other requests. With the Bug "fail_written", the request gives
\* the error of the write, and the connection takes the next requests.
WriteFails(r) ==
    /\ req[r] = "queued" /\ conn[on[r]] = "broken"
    /\ Cardinality(Streams(on[r])) < MaxStreams
    /\ IF Bug = "fail_written"
         THEN /\ req' = [req EXCEPT ![r] = "error"]
              /\ UNCHANGED <<conn, broke, refusals, denied>>
         ELSE /\ conn' = [conn EXCEPT ![on[r]] = "closed"]
              /\ req' = [q \in Requests |->
                           IF q = r THEN Again(r, accepted[on[r]]) ELSE AtFailure(q, on[r])]
              /\ refusals' = Counted(Queued(on[r]), accepted[on[r]])
              /\ denied' = Denied(Queued(on[r]))
              /\ broke' = [q \in Requests |-> broke[q] \/ q \in Streams(on[r])]
    /\ UNCHANGED <<on, runs, current, accepted, waitVars, idleVars>>

\* The timer of the wait sends its message: the request goes again. The
\* count stops after the limit: the model stays finite.
Resume(r) ==
    /\ req[r] = "waiting"
    /\ req' = [req EXCEPT ![r] = "new"]
    /\ waited' = [waited EXCEPT ![r] = IF @ < MaxRefusals THEN @ + 1 ELSE @]
    /\ UNCHANGED <<on, runs, conn, current, broke, accepted, refusals, denied, aborted, idleVars>>

\* The signal of the request aborts it in the wait, or the caller of the
\* request stops. The request ends at once, and the timer stops. With the
\* Bug "abort_keeps_wait", the wait continues, and its end sends the
\* request again.
Abort(r) ==
    /\ req[r] = "waiting" /\ ~aborted[r]
    /\ aborted' = [aborted EXCEPT ![r] = TRUE]
    /\ req' = IF Bug = "abort_keeps_wait" THEN req ELSE [req EXCEPT ![r] = "aborted"]
    /\ UNCHANGED <<on, runs, conn, current, broke, accepted, refusals, denied, waited, idleVars>>

\* The idle time of the current connection ends: the connection has no
\* stream and no request in its queue. The process leaves the registry,
\* sends GOAWAY with NO_ERROR, closes the socket, and stops. It does not
\* know the messages of the requests that come after the stop. The last
\* connection stops only when each request ended: the model stays finite.
\* With the Bug "no_idle_stop", the connection stays. With the Bug
\* "stop_busy", the connection stops also with a stream or a request in its
\* queue. With the Bug "no_unregister", the process stops before it leaves
\* the registry: the registry keeps the connection until it sees the stop.
IdleStop(c) ==
    /\ Bug # "no_idle_stop"
    /\ c = current /\ conn[c] \in {"open", "broken"}
    /\ Taken(c) = {} \/ Bug = "stop_busy"
    /\ c < MaxConns \/ \A r \in Requests : req[r] \in Ended
    /\ conn' = [conn EXCEPT ![c] = "stopped"]
    /\ kept' = (Bug = "no_unregister")
    /\ UNCHANGED <<req, on, runs, current, broke, accepted, refusals, denied, waitVars, read,
                   late>>

\* The registry sees the stop of a process, and removes its key.
Unregister ==
    /\ kept
    /\ kept' = FALSE
    /\ UNCHANGED <<req, on, runs, conn, current, broke, accepted, refusals, denied, waitVars,
                   read, late>>

\* Each request ended: nothing more occurs.
Done ==
    /\ \A r \in Requests : req[r] \in Ended
    /\ UNCHANGED vars

Next ==
    \/ \E r \in Requests :
        Submit(r) \/ Take(r) \/ Down(r) \/ Start(r) \/ Process(r) \/ Respond(r) \/ Refuse(r)
        \/ WriteFails(r) \/ Resume(r) \/ Abort(r)
    \/ \E c \in Conns : GoAway(c) \/ Fail(c) \/ SocketCloses(c) \/ Notice(c) \/ IdleStop(c)
    \/ NewConnection \/ Unregister
    \/ Done

\* The idle time of a connection ends some time, as each timer.
Fairness ==
    /\ \A r \in Requests :
        /\ WF_vars(Submit(r)) /\ WF_vars(Take(r)) /\ WF_vars(Down(r)) /\ WF_vars(Start(r))
        /\ WF_vars(Process(r)) /\ WF_vars(Respond(r)) /\ WF_vars(WriteFails(r))
        /\ WF_vars(Resume(r))
    /\ \A c \in Conns : WF_vars(Notice(c)) /\ WF_vars(IdleStop(c))
    /\ WF_vars(NewConnection) /\ WF_vars(Unregister)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ req \in [Requests ->
                {"new", "sent", "queued", "open", "processed", "done", "error", "waiting",
                 "aborted"}]
    /\ on \in [Requests -> Conns]
    /\ runs \in [Requests -> 0..2]
    /\ conn \in [Conns -> {"none", "open", "broken", "goaway", "closed", "stopped"}]
    /\ current \in Conns
    /\ broke \in [Requests -> BOOLEAN]
    /\ accepted \in [Conns -> BOOLEAN]
    /\ refusals \in [Requests -> 0..(MaxRefusals + 1)]
    /\ denied \in [Requests -> 0..(MaxRefusals + 2)]
    /\ waited \in [Requests -> 0..MaxRefusals]
    /\ aborted \in [Requests -> BOOLEAN]
    /\ read \in [Requests -> BOOLEAN]
    /\ late \in [Requests -> BOOLEAN]
    /\ kept \in BOOLEAN

\* The server processes each request one time at most: a request goes
\* again only when the server did not process it.
AtMostOnce == \A r \in Requests : runs[r] <= 1

\* A connection has no more streams than the server allows.
StreamsBounded == \A c \in Conns : Cardinality(Streams(c)) <= MaxStreams

\* A request gives an error only after a failure of its connection while
\* the request was a stream, or after more new attempts than the limit: a
\* connection that closes for new streams or fails gives no error to the
\* requests that the server did not get, until the limit. The stop of an
\* idle connection gives no error. A body from a stream that started
\* cannot go again: such a request gives the error of the server at its
\* first refusal.
ErrorOnlyAfterFailure ==
    \A r \in Requests :
        req[r] = "error" => broke[r] \/ denied[r] > MaxRefusals \/ (Spent(r) /\ denied[r] > 0)

\* A request goes again MaxRefusals times at most after the server did not
\* process it: a server that refuses or takes back each attempt gets a
\* limited number of attempts.
RefusalsBounded == \A r \in Requests : denied[r] <= MaxRefusals + 1

\* A request goes again after its second refusal that counts only after a
\* wait: the first new attempt goes at once, and each later one waits.
WaitBeforeAgain ==
    \A r \in Requests :
        req[r] \in {"new", "queued", "open", "processed", "done"} =>
            waited[r] + 1 >= refusals[r]

\* An abort in the wait ends the request at once: no new attempt of the
\* request goes to the server.
AbortEndsRequest == \A r \in Requests : aborted[r] => req[r] = "aborted"

\* The client counts only the refusals and the GOAWAY frames of the server:
\* a new attempt after the idle stop of a connection does not count.
OnlyServerRefusalsCount == \A r \in Requests : refusals[r] <= denied[r]

\* A connection stops at its idle time only with no stream and no request
\* in its queue.
NoStopWithStream ==
    \A r \in Requests : req[r] \in {"queued", "open", "processed"} => conn[on[r]] # "stopped"

\* No request goes to a connection after its idle stop: the connection
\* left the registry before it stopped.
NoRequestAfterStop == \A r \in Requests : ~late[r]

\* Each request ends.
EachRequestEnds == \A r \in Requests : <>(req[r] \in Ended)

\* A connection with no stream and no request in its queue stops, or takes
\* a request.
IdleConnectionStops ==
    \A c \in Conns :
        (conn[c] \in {"open", "broken"} /\ Taken(c) = {})
            ~> (conn[c] \notin {"open", "broken"} \/ Taken(c) # {})
=============================================================================
