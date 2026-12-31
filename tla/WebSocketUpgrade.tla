--------------------------- MODULE WebSocketUpgrade --------------------------
(* The upgrade of the connection of a request that a handler accepted as a  *)
(* WebSocket: the exchange goes from the process of the plug to the process *)
(* of the connection. WebSocketServer.tla has the socket after the upgrade, *)
(* and ServerExchange.tla has an exchange with no WebSocket. The processes: *)
(*                                                                          *)
(*   R - the process of the plug (Web.Internal.PlugExchange);               *)
(*   P - the process of the connection. It runs the callbacks of            *)
(*       Web.Internal.WebSocket.Server;                                     *)
(*   E - the engine of the socket (Web.Internal.WebSocket);                 *)
(*   W - the watcher of the exchange (Web.Internal.FetchEvent). It aborts   *)
(*       the signal of the request when the client goes away.               *)
(*                                                                          *)
(* With Bandit, R and P are one process (Moves = FALSE). With Cowboy, R     *)
(* stops after the return of the plug, and P continues (Moves = TRUE).      *)
(* Cowboy can also refuse the upgrade after the return of the plug: then P  *)
(* continues with the next request of the client, and tells nobody.         *)
(*                                                                          *)
(* Each of E and W monitors one process. E monitors R, and then P: a time   *)
(* limits the upgrade. W monitors R, then E, and then P: E always stops     *)
(* when there is no upgrade. P tells E that it is open, and E tells W. Thus *)
(* W gets this message before the stop of E.                                *)
(*                                                                          *)
(* The messages from one process to a different one keep their sequence.    *)
(* The messages from two processes have no sequence. The notice of a stop   *)
(* comes after the messages of the process.                                 *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    Moves,  \* TRUE when the callbacks run in a different process than the plug
    Bug     \* "none", or the name of a rule to remove

VARIABLES
    r,      \* R: "plug" (before the upgrade), "telling" (it told W), "told"
            \* (it told E also), or "ended"
    p,      \* P: "http" (before the upgrade), "socket" (it runs the
            \* callbacks), "next" (it continues with a different request), or
            \* "stopped"
    e,      \* E: "connecting", "moving" (it waits for P), "open", "stopped"
    w,      \* what W monitors: "plug", "engine", "connection", or "ended"
    toP,    \* the messages of R to P
    re, pe, \* the messages of R and of P to E
    rw, pw, ew,  \* the messages of R, of P, and of E to W
    aborted,     \* TRUE when W aborted the signal
    clean,       \* TRUE when P stopped after a usual end of the socket
    opened,      \* TRUE when E was open
    cause        \* why E stopped: "none", "handler", "time", "failed",
                 \* "down", or "end"

vars == <<r, p, e, w, toP, re, pe, rw, pw, ew, aborted, clean, opened, cause>>

Init ==
    /\ r = "plug"
    /\ p = "http"
    /\ e = "connecting"
    /\ w = "plug"
    /\ toP = <<>>
    /\ re = <<>>
    /\ pe = <<>>
    /\ rw = <<>>
    /\ pw = <<>>
    /\ ew = <<>>
    /\ aborted = FALSE
    /\ clean = FALSE
    /\ opened = FALSE
    /\ cause = "none"

\* R stopped. With Bandit, it stops with the connection.
PlugDown == IF Moves THEN r = "ended" ELSE p = "stopped"

-----------------------------------------------------------------------------
\* R, the process of the plug

\* The server knows the upgrade. R tells W, and then E.
TellWatcher ==
    /\ r = "plug"
    /\ r' = "telling"
    /\ rw' = IF Bug = "watch_plug" THEN rw ELSE Append(rw, "upgraded")
    /\ UNCHANGED <<p, e, w, toP, re, pe, pw, ew, aborted, clean, opened, cause>>

TellEngine ==
    /\ r = "telling"
    /\ r' = "told"
    /\ re' = IF Bug = "watch_plug" THEN re ELSE Append(re, "upgrade")
    /\ UNCHANGED <<p, e, w, toP, pe, rw, pw, ew, aborted, clean, opened, cause>>

\* The server refuses the upgrade in the plug: R tells it, and it ends the
\* exchange.
PlugFails ==
    /\ r = "plug"
    /\ r' = "ended"
    /\ p' = IF p = "http" THEN "next" ELSE p
    /\ re' = Append(re, "failed")
    /\ rw' = Append(rw, "abort")
    /\ UNCHANGED <<e, w, toP, pe, pw, ew, aborted, clean, opened, cause>>

\* The return of the plug: the server sends the response 101.
Switch ==
    /\ r = "told"
    /\ r' = "ended"
    /\ toP' = Append(toP, "switch")
    /\ UNCHANGED <<p, e, w, re, pe, rw, pw, ew, aborted, clean, opened, cause>>

\* The server refuses the upgrade after the return of the plug, or a
\* different plug fails, or R stops with the connection.
PlugStops ==
    /\ r /= "ended"
    /\ Moves \/ p = "stopped"
    /\ r' = "ended"
    /\ p' = IF p = "http" THEN "next" ELSE p
    /\ UNCHANGED <<e, w, toP, re, pe, rw, pw, ew, aborted, clean, opened, cause>>

-----------------------------------------------------------------------------
\* P, the process of the connection

\* The callback init/1.
Open ==
    /\ p = "http"
    /\ toP /= <<>>
    /\ p' = "socket"
    /\ toP' = <<>>
    /\ pe' = Append(pe, "open")
    /\ pw' = IF Bug = "server_tells_watcher" THEN Append(pw, "opened") ELSE pw
    /\ UNCHANGED <<r, e, w, re, rw, ew, aborted, clean, opened, cause>>

\* The callback terminate/2, after the close frame of the client, or after
\* the loss of the client.
Terminate(message, usual) ==
    /\ p = "socket"
    /\ p' = "stopped"
    /\ pe' = Append(pe, "end")
    /\ pw' = Append(pw, message)
    /\ clean' = usual
    /\ UNCHANGED <<r, e, w, toP, re, rw, ew, aborted, opened, cause>>

ClientCloses == Terminate("ended", TRUE)

ClientGone == Terminate("abort", FALSE)

\* P monitors E: it closes the connection.
EngineDown == e = "stopped" /\ Terminate("ended", TRUE)

\* P stops with no callback.
ConnectionKilled ==
    /\ p \in {"http", "socket"}
    /\ p' = "stopped"
    /\ UNCHANGED <<r, e, w, toP, re, pe, rw, pw, ew, aborted, clean, opened, cause>>

-----------------------------------------------------------------------------
\* E, the engine

StopE(why) ==
    /\ e' = "stopped"
    /\ cause' = why

EngineTakesPlug ==
    /\ e /= "stopped"
    /\ re /= <<>>
    /\ re' = Tail(re)
    /\ IF Head(re) = "upgrade"
       THEN /\ e' = IF e = "connecting" THEN "moving" ELSE e
            /\ UNCHANGED cause
       ELSE StopE("failed")
    /\ UNCHANGED <<r, p, w, toP, pe, rw, pw, ew, aborted, clean, opened>>

EngineTakesConnection ==
    /\ e /= "stopped"
    /\ pe /= <<>>
    /\ pe' = Tail(pe)
    /\ IF Head(pe) = "open"
       THEN /\ e' = "open"
            /\ ew' = IF Bug = "server_tells_watcher" THEN ew ELSE Append(ew, "opened")
            /\ opened' = TRUE
            /\ UNCHANGED cause
       ELSE /\ StopE("end")
            /\ UNCHANGED <<ew, opened>>
    /\ UNCHANGED <<r, p, w, toP, re, rw, pw, aborted, clean>>

\* E monitors R, and then P.
EngineSeesStop ==
    /\ \/ e = "connecting" /\ PlugDown /\ re = <<>>
       \/ e \in {"moving", "open"} /\ p = "stopped" /\ pe = <<>>
    /\ StopE("down")
    /\ UNCHANGED <<r, p, w, toP, re, pe, rw, pw, ew, aborted, clean, opened>>

\* The time for the upgrade.
UpgradeTime ==
    /\ e = "moving"
    /\ Bug /= "no_time"
    /\ StopE("time")
    /\ UNCHANGED <<r, p, w, toP, re, pe, rw, pw, ew, aborted, clean, opened>>

\* The handler closes the socket, or its process stops.
HandlerCloses ==
    /\ e /= "stopped"
    /\ StopE("handler")
    /\ UNCHANGED <<r, p, w, toP, re, pe, rw, pw, ew, aborted, clean, opened>>

-----------------------------------------------------------------------------
\* W, the watcher

End(abort) ==
    /\ w' = "ended"
    /\ aborted' = abort

WatcherTakesPlug ==
    /\ w /= "ended"
    /\ rw /= <<>>
    /\ rw' = Tail(rw)
    /\ IF Head(rw) = "upgraded"
       THEN /\ w' = IF w /= "plug" THEN w
                    ELSE IF Bug = "watch_connection" THEN "connection" ELSE "engine"
            /\ UNCHANGED aborted
       ELSE End(TRUE)
    /\ UNCHANGED <<r, p, e, toP, re, pe, pw, ew, clean, opened, cause>>

WatcherTakesEngine ==
    /\ w /= "ended"
    /\ ew /= <<>>
    /\ ew' = Tail(ew)
    /\ w' = "connection"
    /\ UNCHANGED <<r, p, e, toP, re, pe, rw, pw, aborted, clean, opened, cause>>

WatcherTakesConnection ==
    /\ w /= "ended"
    /\ pw /= <<>>
    /\ pw' = Tail(pw)
    /\ IF Head(pw) = "opened"
       THEN w' = "connection" /\ UNCHANGED aborted
       ELSE End(Head(pw) = "abort")
    /\ UNCHANGED <<r, p, e, toP, re, pe, rw, ew, clean, opened, cause>>

WatcherSeesStop ==
    /\ \/ w = "plug" /\ PlugDown /\ rw = <<>>
       \/ w = "engine" /\ e = "stopped" /\ ew = <<>>
       \/ w = "connection" /\ p = "stopped" /\ pw = <<>>
    /\ End(TRUE)
    /\ UNCHANGED <<r, p, e, toP, re, pe, rw, pw, ew, clean, opened, cause>>

-----------------------------------------------------------------------------

Finished == r = "ended" /\ p \in {"next", "stopped"} /\ e = "stopped" /\ w = "ended"

Done == Finished /\ UNCHANGED vars

Next ==
    \/ TellWatcher \/ TellEngine \/ PlugFails \/ Switch \/ PlugStops
    \/ Open \/ ClientCloses \/ ClientGone \/ EngineDown \/ ConnectionKilled
    \/ EngineTakesPlug \/ EngineTakesConnection \/ EngineSeesStop \/ UpgradeTime
    \/ HandlerCloses
    \/ WatcherTakesPlug \/ WatcherTakesEngine \/ WatcherTakesConnection \/ WatcherSeesStop
    \/ Done

\* The steps of the library and of the server occur when they stay possible.
\* The steps of the client, of the handler, and of a failure can never occur.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(TellWatcher \/ PlugFails) /\ WF_vars(TellEngine)
    /\ WF_vars(Switch \/ PlugStops) /\ WF_vars(PlugStops /\ p = "stopped")
    /\ WF_vars(Open) /\ WF_vars(EngineDown)
    /\ WF_vars(EngineTakesPlug) /\ WF_vars(EngineTakesConnection)
    /\ WF_vars(EngineSeesStop) /\ WF_vars(UpgradeTime)
    /\ WF_vars(WatcherTakesPlug) /\ WF_vars(WatcherTakesEngine)
    /\ WF_vars(WatcherTakesConnection) /\ WF_vars(WatcherSeesStop)

-----------------------------------------------------------------------------
\* The properties

TypeOK ==
    /\ r \in {"plug", "telling", "told", "ended"}
    /\ p \in {"http", "socket", "next", "stopped"}
    /\ e \in {"connecting", "moving", "open", "stopped"}
    /\ w \in {"plug", "engine", "connection", "ended"}
    /\ aborted \in BOOLEAN
    /\ clean \in BOOLEAN
    /\ opened \in BOOLEAN
    /\ cause \in {"none", "handler", "time", "failed", "down", "end"}

\* The stop of R does not close the socket.
SocketLives == p = "socket" => cause \notin {"down", "failed", "end"}

\* The exchange lives as long as its socket: the signal of the request is not
\* aborted, and the event of the handler is active.
ExchangeLives == (p = "socket" /\ e /= "stopped") => w /= "ended"

\* A usual end of the socket does not abort the signal of the request.
CleanEnd == (clean /\ opened) => ~aborted

\* The loss of the client aborts it.
LossAborts == (p = "stopped" /\ ~clean /\ w = "ended") => aborted

\* With no connection, no process of the exchange stays. This is also true
\* when the server refuses the upgrade after the return of the plug.
ConnectionEnds == (p \in {"next", "stopped"}) ~> (e = "stopped" /\ w = "ended")

\* With no engine, no process of the exchange stays.
EngineEnds == (e = "stopped") ~> (w = "ended")

=============================================================================
