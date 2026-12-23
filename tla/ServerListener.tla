--------------------------- MODULE ServerListener ---------------------------
(* The TCP listener of `Web.child_spec/1`: one connection, from its accept  *)
(* to its end, and the stop of the listener. See `Web.Internal.Listener`.   *)
(*                                                                          *)
(* The processes:                                                           *)
(*                                                                          *)
(*   * A, the acceptor. It accepts a connection, and starts the process of  *)
(*     the connection. Then it gives the transport to that process, and     *)
(*     accepts again. The supervisor of the listener starts A again after   *)
(*     a failure.                                                           *)
(*   * C, the process of the connection. It takes the transport from A,     *)
(*     and makes a `Web.Socket` with it: C is the process that holds the    *)
(*     socket. After the promise `opened`, C calls `connect/2` of the       *)
(*     handler. Then C waits for the promise `closed`. After the close of   *)
(*     the socket, C stays until each promise of `waitUntil()` settled: C   *)
(*     owns the promises of the handler, and they stop with it.             *)
(*   * S, the server of the socket. C gives the transport to S. For TLS, S  *)
(*     does the handshake, and then fulfils `opened`.                       *)
(*   * K, the keeper of the event of the handler. C starts it before the    *)
(*     call of `connect/2`. It gets each promise of `waitUntil()`, also     *)
(*     while the code of the handler runs in C. See `Web.Internal.Lifetime`.*)
(*                                                                          *)
(* A transport closes when it closes, or when the process that owns it      *)
(* stops: Erlang/OTP links a port to its owner.                             *)
(*                                                                          *)
(* The supervisor of the listener stops the acceptor first, and then the    *)
(* processes of the connections.                                            *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    Tls,        \* TRUE for a TLS listener: the handshake can fail
    MaxWork,    \* the largest number of promises of `waitUntil()`
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    l,          \* the listener: "up", "stopping", or "stopped"
    a,          \* A: "accepting", "accepted" (it has the transport of the
                \* connection, and must give it to C), or "stopped"
    c,          \* C: "none" (no connection yet), "go" (it waits for the
                \* transport), "start" (it starts S), "give" (it gives the
                \* transport to S), "open" (it waits for `opened`),
                \* "handler" (`connect/2` runs), "closing" (the handler
                \* failed: C closes the socket), "wait" (for `closed`),
                \* "idle" (the socket is closed: C waits for the stop of K),
                \* "done", or "stopped" (a failure, or a kill)
    s,          \* S: "none", "handover" (it waits for the transport),
                \* "handshake", "open", or "closed"
    owner,      \* the owner of the transport: "none", "A", "C", or "S"
    topen,      \* TRUE while the transport is open
    opened,     \* the promise `opened`: "pending", "fulfilled", "rejected"
    closed,     \* the promise `closed`: "pending", or "settled"
    calls,      \* the number of calls of `connect/2`
    failed,     \* TRUE after `connect/2` failed
    peer,       \* the peer: "open", or "closed"
    k,          \* K: "none", "up" (the event is active), or "done"
    accepted,   \* the number of promises that K took
    pending,    \* the number of these promises that did not settle
    lost        \* the number of these promises that stopped with C

work == <<k, accepted, pending, lost>>

vars == <<l, a, c, s, owner, topen, opened, closed, calls, failed, peer, work>>

\* The states of C while its process is alive.
Live == {"go", "start", "give", "open", "handler", "closing", "wait", "idle"}

\* The states of S while its process is alive.
SLive == {"handover", "handshake", "open"}

TypeOK ==
    /\ l \in {"up", "stopping", "stopped"}
    /\ a \in {"accepting", "accepted", "stopped"}
    /\ c \in {"none", "done", "stopped"} \cup Live
    /\ s \in {"none", "closed"} \cup SLive
    /\ owner \in {"none", "A", "C", "S"}
    /\ topen \in BOOLEAN
    /\ opened \in {"pending", "fulfilled", "rejected"}
    /\ closed \in {"pending", "settled"}
    /\ calls \in 0..2
    /\ failed \in BOOLEAN
    /\ peer \in {"open", "closed"}
    /\ k \in {"none", "up", "done"}
    /\ accepted \in 0..MaxWork
    /\ pending \in 0..MaxWork
    /\ lost \in 0..MaxWork

Init ==
    /\ l = "up"
    /\ a = "accepting"
    /\ c = "none"
    /\ s = "none"
    /\ owner = "none"
    /\ topen = FALSE
    /\ opened = "pending"
    /\ closed = "pending"
    /\ calls = 0
    /\ failed = FALSE
    /\ peer = "open"
    /\ k = "none"
    /\ accepted = 0
    /\ pending = 0
    /\ lost = 0

\* C stops: the promises that did not settle stop with it.
LoseWork ==
    /\ lost' = pending
    /\ pending' = 0
    /\ UNCHANGED <<k, accepted>>

\* The transport closes: its owner closed it, or its owner stopped.
CloseTransport ==
    /\ topen' = FALSE
    /\ owner' = "none"

\* S closes: the transport closes, and the promises settle.
CloseS ==
    /\ s' = "closed"
    /\ IF owner = "S" THEN CloseTransport ELSE UNCHANGED <<topen, owner>>
    /\ opened' = IF opened = "pending" THEN "rejected" ELSE opened
    /\ closed' = "settled"

-----------------------------------------------------------------------------
(* The acceptor. *)

\* A accepts the connection, and starts C.
Accept ==
    /\ l = "up"
    /\ a = "accepting"
    /\ c = "none"
    /\ a' = "accepted"
    /\ c' = "go"
    /\ owner' = "A"
    /\ topen' = TRUE
    /\ UNCHANGED <<l, s, opened, closed, calls, failed, peer, work>>

\* A gives the transport to C. When C stopped, the give fails, and A closes
\* the transport.
GiveC ==
    /\ a = "accepted"
    /\ a' = "accepting"
    /\ IF c = "go"
       THEN /\ owner' = "C"
            /\ c' = "start"
            /\ UNCHANGED topen
       ELSE /\ IF Bug = "no_close_on_failed_give"
               THEN UNCHANGED <<owner, topen>>
               ELSE CloseTransport
            /\ UNCHANGED c
    /\ UNCHANGED <<l, s, opened, closed, calls, failed, peer, work>>

\* A fails, for example on an error of the system. The transport of A
\* closes, and the supervisor starts A again.
CrashA ==
    /\ l = "up"
    /\ a \in {"accepting", "accepted"}
    /\ a' = "accepting"
    /\ IF owner = "A" THEN CloseTransport ELSE UNCHANGED <<owner, topen>>
    /\ UNCHANGED <<l, c, s, opened, closed, calls, failed, peer, work>>

-----------------------------------------------------------------------------
(* The process of the connection. *)

\* C monitors A. When A stops before it gives the transport, C stops: no
\* transport comes.
GiveUp ==
    /\ c = "go"
    /\ a /= "accepted"
    /\ Bug /= "go_waits_for_stopped_acceptor"
    /\ c' = "stopped"
    /\ UNCHANGED <<l, a, s, owner, topen, opened, closed, calls, failed, peer, work>>

\* C starts S. S monitors C, the process that holds the socket.
StartS ==
    /\ c = "start"
    /\ c' = "give"
    /\ s' = "handover"
    /\ UNCHANGED <<l, a, owner, topen, opened, closed, calls, failed, peer, work>>

\* C gives the transport to S. Then S starts the handshake.
GiveS ==
    /\ c = "give"
    /\ s = "handover"
    /\ c' = "open"
    /\ s' = "handshake"
    /\ owner' = "S"
    /\ UNCHANGED <<l, a, topen, opened, closed, calls, failed, peer, work>>

\* C starts K, and calls `connect/2` after `opened` fulfils.
CallHandler ==
    /\ c = "open"
    /\ \/ opened = "fulfilled"
       \/ Bug = "call_before_open" /\ opened = "pending"
    /\ c' = "handler"
    /\ calls' = calls + 1
    /\ k' = "up"
    /\ UNCHANGED <<l, a, s, owner, topen, opened, closed, failed, peer>>
    /\ UNCHANGED <<accepted, pending, lost>>

\* `opened` rejects: C does not call the handler.
NoCall ==
    /\ c = "open"
    /\ opened = "rejected"
    /\ c' = "done"
    /\ UNCHANGED <<l, a, s, owner, topen, opened, closed, calls, failed, peer, work>>

\* `connect/2` returns, or its promise fulfils: C waits for `closed`.
HandlerReturns ==
    /\ c = "handler"
    /\ c' = "wait"
    /\ UNCHANGED <<l, a, s, owner, topen, opened, closed, calls, failed, peer, work>>

\* `connect/2` fails, or its promise rejects.
HandlerFails ==
    /\ c = "handler"
    /\ c' = "closing"
    /\ failed' = TRUE
    /\ UNCHANGED <<l, a, s, owner, topen, opened, closed, calls, peer, work>>

\* After a failure of the handler, C closes the socket. The promises of
\* `waitUntil()` can stay for a long time: C does not wait for them first.
CloseOnFailure ==
    /\ c = "closing"
    /\ IF Bug = "keep_open_on_failure"
       THEN /\ c' = "wait"
            /\ UNCHANGED <<s, owner, topen, opened, closed>>
       ELSE /\ c' = "idle"
            /\ IF s \in SLive /\ Bug /= "close_waits_for_work"
               THEN CloseS
               ELSE UNCHANGED <<s, owner, topen, opened, closed>>
    /\ UNCHANGED <<l, a, calls, failed, peer, work>>

\* `closed` settles: C tells K that it did all its work.
SocketClosed ==
    /\ c = "wait"
    /\ closed = "settled"
    /\ c' = "idle"
    /\ UNCHANGED <<l, a, s, owner, topen, opened, closed, calls, failed, peer, work>>

\* K stopped: C ends.
EndC ==
    /\ c = "idle"
    /\ k = "done" \/ Bug = "end_with_work"
    /\ c' = "done"
    /\ LoseWork
    /\ UNCHANGED <<l, a, s, owner, topen, opened, closed, calls, failed, peer>>

\* C fails, or a process kills it. Its transport closes.
CrashC ==
    /\ c \in Live
    /\ c' = "stopped"
    /\ IF owner = "C" THEN CloseTransport ELSE UNCHANGED <<owner, topen>>
    /\ LoseWork
    /\ UNCHANGED <<l, a, s, opened, closed, calls, failed, peer>>

-----------------------------------------------------------------------------
(* The keeper of the event, and the promises of `waitUntil()`. *)

\* A process calls `waitUntil()`, and K takes the promise. After the stop of
\* K, the call raises an InvalidStateError: no step.
WaitUntil ==
    /\ k = "up" \/ (Bug = "take_after_stop" /\ k = "done")
    /\ c \in Live
    /\ accepted < MaxWork
    /\ accepted' = accepted + 1
    /\ pending' = pending + 1
    /\ UNCHANGED <<l, a, c, s, owner, topen, opened, closed, calls, failed, peer, k, lost>>

\* A promise settles, at each time, or never.
WorkSettles ==
    /\ pending > 0
    /\ pending' = pending - 1
    /\ UNCHANGED <<l, a, c, s, owner, topen, opened, closed, calls, failed, peer>>
    /\ UNCHANGED <<k, accepted, lost>>

\* C did all its work, and each promise settled: K stops.
KeeperEnds ==
    /\ k = "up"
    /\ c = "idle"
    /\ pending = 0
    /\ k' = "done"
    /\ UNCHANGED <<l, a, c, s, owner, topen, opened, closed, calls, failed, peer>>
    /\ UNCHANGED <<accepted, pending, lost>>

\* K monitors C, the owner of the promises. When C stops, K stops.
OwnerDown ==
    /\ k = "up"
    /\ c \in {"done", "stopped"}
    /\ Bug /= "keeper_outside_owner"
    /\ k' = "done"
    /\ UNCHANGED <<l, a, c, s, owner, topen, opened, closed, calls, failed, peer>>
    /\ UNCHANGED <<accepted, pending, lost>>

-----------------------------------------------------------------------------
(* The server of the socket, and the peer. *)

HandshakeOk ==
    /\ s = "handshake"
    /\ s' = "open"
    /\ opened' = "fulfilled"
    /\ UNCHANGED <<l, a, c, owner, topen, closed, calls, failed, peer, work>>

\* Only a TLS handshake can fail.
HandshakeFails ==
    /\ Tls
    /\ s = "handshake"
    /\ CloseS
    /\ UNCHANGED <<l, a, c, calls, failed, peer, work>>

\* The peer closes the connection: S closes (no `allowHalfOpen`).
PeerCloses ==
    /\ peer = "open"
    /\ s = "open"
    /\ peer' = "closed"
    /\ CloseS
    /\ UNCHANGED <<l, a, c, calls, failed, work>>

\* S monitors the process that holds the socket, also before the transport
\* comes. When C stops, S closes.
HolderDown ==
    /\ s \in SLive
    /\ c \in {"done", "stopped"}
    /\ ~(Bug = "handover_waits" /\ s = "handover")
    /\ CloseS
    /\ UNCHANGED <<l, a, c, calls, failed, peer, work>>

-----------------------------------------------------------------------------
(* The stop of the listener. *)

StopListener ==
    /\ l = "up"
    /\ l' = "stopping"
    /\ UNCHANGED <<a, c, s, owner, topen, opened, closed, calls, failed, peer, work>>

\* The supervisor stops A first: the listen socket closes, or the supervisor
\* kills A. The transport of A closes.
StopAcceptor ==
    /\ l = "stopping"
    /\ a /= "stopped"
    /\ a' = "stopped"
    /\ IF owner = "A" THEN CloseTransport ELSE UNCHANGED <<owner, topen>>
    /\ UNCHANGED <<l, c, s, opened, closed, calls, failed, peer, work>>

\* Then it stops the processes of the connections.
StopConnections ==
    /\ l = "stopping"
    /\ a = "stopped"
    /\ l' = "stopped"
    /\ IF c \in Live /\ Bug /= "connections_outside_listener"
       THEN /\ c' = "stopped"
            /\ IF owner = "C" THEN CloseTransport ELSE UNCHANGED <<owner, topen>>
            /\ LoseWork
       ELSE UNCHANGED <<c, owner, topen, work>>
    /\ UNCHANGED <<a, s, opened, closed, calls, failed, peer>>

-----------------------------------------------------------------------------

\* The end: no step of the library is possible.
Finished ==
    /\ l = "stopped"
    /\ c \notin Live
    /\ s \notin SLive
    /\ k /= "up"

Done == Finished /\ UNCHANGED vars

Next ==
    \/ Accept \/ GiveC \/ CrashA
    \/ GiveUp \/ StartS \/ GiveS \/ CallHandler \/ NoCall
    \/ HandlerReturns \/ HandlerFails \/ CloseOnFailure \/ SocketClosed
    \/ EndC \/ CrashC
    \/ WaitUntil \/ WorkSettles \/ KeeperEnds \/ OwnerDown
    \/ HandshakeOk \/ HandshakeFails \/ PeerCloses \/ HolderDown
    \/ StopListener \/ StopAcceptor \/ StopConnections
    \/ Done

Spec == Init /\ [][Next]_vars

\* The steps of the library occur when they stay possible. The steps of the
\* peer, of a failure, and of the application that stops the listener can
\* never occur. The handler returns or fails, and the handshake ends. A
\* promise of `waitUntil()` can stay pending.
FairSpec ==
    /\ Spec
    /\ WF_vars(GiveC) /\ WF_vars(GiveUp) /\ WF_vars(StartS) /\ WF_vars(GiveS)
    /\ WF_vars(CallHandler) /\ WF_vars(NoCall)
    /\ WF_vars(HandlerReturns \/ HandlerFails)
    /\ WF_vars(CloseOnFailure) /\ WF_vars(SocketClosed) /\ WF_vars(EndC)
    /\ WF_vars(KeeperEnds) /\ WF_vars(OwnerDown)
    /\ WF_vars(HandshakeOk \/ HandshakeFails) /\ WF_vars(HolderDown)
    /\ WF_vars(StopAcceptor) /\ WF_vars(StopConnections)

-----------------------------------------------------------------------------
(* The properties. *)

\* `connect/2` runs one time at most, and only after `opened` fulfils.
OneCall == calls <= 1

HandlerAfterOpen == calls > 0 => opened = "fulfilled"

\* A transport that is open has an owner that uses it: A has the transport
\* only while it must give it to C.
NoOrphan ==
    /\ topen => owner /= "none"
    /\ topen /\ owner = "A" => a = "accepted"
    /\ topen /\ owner = "C" => c \in Live
    /\ topen /\ owner = "S" => s \in SLive

\* A promise of `waitUntil()` stops before it settles only with a failure of
\* C, or with the stop of the listener.
WorkContinues == lost > 0 => c = "stopped"

\* A failure of the handler closes the connection, also while a promise of
\* `waitUntil()` is pending.
FailureCloses == failed ~> ~topen

\* C does not wait for a transport that cannot come.
GoEnds == (c = "go") ~> (c /= "go")

\* S stops after C.
ServerFollowsHolder == (c = "stopped" /\ s \in SLive) ~> (s = "closed")

\* K stops after C.
KeeperFollowsOwner == (k = "up" /\ c \in {"done", "stopped"}) ~> (k = "done")

\* When each promise settled after the close of the socket, C ends.
ConnectionEnds == (c = "idle" /\ pending = 0) ~> (pending > 0 \/ c \in {"done", "stopped"})

\* After the stop of the listener, no process and no transport stays.
StopEnds == (l = "stopped") ~> (Finished /\ ~topen)

=============================================================================
