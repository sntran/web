----------------------------- MODULE Http2Flow -----------------------------
(* The flow control of the HTTP/2 connection of the client (RFC 9113,       *)
(* sections 5.2, 6.9, and 6.9.2): see Web.Dispatcher.HTTP.HTTP2.            *)
(*                                                                          *)
(* The bytes of a DATA frame leave two windows of its sender: the window    *)
(* of the connection, and the window of the stream. The receiver gives      *)
(* the bytes back with a WINDOW_UPDATE frame. The server can change the     *)
(* window of each stream with SETTINGS_INITIAL_WINDOW_SIZE: a window can    *)
(* then be negative. No window can be larger than MaxWindow.                *)
(*                                                                          *)
(* The frames of the client that the server uses go to the wire, and the    *)
(* server reads them later, in their sequence. Thus the server can send a   *)
(* DATA frame on a stream that the client closed. The client handles a      *)
(* frame of the server in the step that sends it. The module starts after   *)
(* the client told the server its two windows.                              *)
(*                                                                          *)
(* The module shows that the client sends no DATA frame above a window,     *)
(* that no window of the client is larger than MaxWindow, and that each     *)
(* byte that the client took goes back to the server as window: the         *)
(* server, the client, and the wire always have the full window together,   *)
(* and the client keeps less than half of it.                               *)
(*                                                                          *)
(* The window of a stream goes back when the data comes: the option         *)
(* `flow: :arrival` of the connection. Http2Credit.tla is the option        *)
(* `flow: :credit`, where the window of a stream goes back only for the     *)
(* bytes that a reader took.                                                *)
(*                                                                          *)
(* The model check uses small numbers. The conformance test,                *)
(* test/tla/http2_flow_conformance_test.exs, uses the numbers of the        *)
(* protocol and of the client, and compares each step of the real           *)
(* connection with this module.                                             *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Integers, Sequences

CONSTANTS
    Streams,       \* the streams
    MaxWindow,     \* the largest window: 2^31-1 in the protocol
    Default,       \* the window of the connection, and of a stream, before a
                   \* frame of the server changes it: 65,535 in the protocol
    ConnWindow,    \* the window that the client gives for the connection
    StreamWindow,  \* the window that the client gives for each stream
    Padding,       \* the bytes of padding that the server can send
    Initials,      \* the values of SETTINGS_INITIAL_WINDOW_SIZE of the server
    Increments,    \* the increments of the WINDOW_UPDATE frames of the server
    Bug            \* "none", or the name of a rule to remove

\* The name of the connection in a WINDOW_UPDATE frame: the stream 0.
Connection == "connection"

VARIABLES
    open,       \* TRUE until a connection error
    client,     \* each stream for the client: "idle", "open", "half" (the
                \* request body ended), or "closed"
    server,     \* each stream for the server: "idle", "open", or "closed"
    wire,       \* the frames of the client that the server did not read:
                \* the requests, RST_STREAM, and WINDOW_UPDATE
    initial,    \* the SETTINGS_INITIAL_WINDOW_SIZE of the server
    sendConn,   \* the client: the window of the connection for its DATA
    send,       \* the client: the window of each stream for its DATA
    allowConn,  \* the protocol: the window of the connection for the DATA
                \* of the client
    allow,      \* the protocol: the window of each stream for the DATA of
                \* the client
    above,      \* TRUE after the client sent DATA above a window of the
                \* protocol
    recvConn,   \* the client: the window of the connection for the DATA of
                \* the server
    recv,       \* the client: the window of each stream for the DATA of the
                \* server
    peerConn,   \* the server: the window of the connection for its DATA
    peer,       \* the server: the window of each stream for its DATA
    pad         \* the bytes of padding that the server did not send

vars == <<open, client, server, wire, initial, sendConn, send, allowConn, allow,
          above, recvConn, recv, peerConn, peer, pad>>

Init ==
    /\ open = TRUE
    /\ client = [s \in Streams |-> "idle"]
    /\ server = [s \in Streams |-> "idle"]
    /\ wire = <<>>
    /\ initial = Default
    /\ sendConn = Default
    /\ send = [s \in Streams |-> 0]
    /\ allowConn = Default
    /\ allow = [s \in Streams |-> 0]
    /\ above = FALSE
    /\ recvConn = ConnWindow
    /\ recv = [s \in Streams |-> 0]
    /\ peerConn = ConnWindow
    /\ peer = [s \in Streams |-> 0]
    /\ pad = Padding

Frame(type, stream, size) == [type |-> type, stream |-> stream, size |-> size]

\* The client has the stream, and the server did not end it.
Live(s) == client[s] \in {"open", "half"}

Zero(f, s) == [f EXCEPT ![s] = 0]

\* The stream ends for the client: the client keeps no data of the stream.
Forget(s) ==
    /\ client' = [client EXCEPT ![s] = "closed"]
    /\ send' = Zero(send, s)
    /\ allow' = Zero(allow, s)
    /\ recv' = Zero(recv, s)

\* The client gives a window back when the window is at half of its size
\* or less.
Low(window, size) == window <= (IF Bug = "refill_at_zero" THEN 0 ELSE size \div 2)

\* The window with n more bytes is larger than MaxWindow. The comparison
\* has no sum: a sum can be larger than the largest number of the checker.
Over(window, n) == n > 0 /\ window > MaxWindow - n

-----------------------------------------------------------------------------
\* The client

\* The client starts a request with a body from a stream. The window of
\* the new stream is the SETTINGS_INITIAL_WINDOW_SIZE of the server.
Request(s) ==
    /\ open /\ client[s] = "idle"
    /\ client' = [client EXCEPT ![s] = "open"]
    /\ send' = [send EXCEPT ![s] = IF Bug = "new_stream_default" THEN Default ELSE initial]
    /\ allow' = [allow EXCEPT ![s] = initial]
    /\ recv' = [recv EXCEPT ![s] = StreamWindow]
    /\ wire' = Append(wire, Frame("request", s, 0))
    /\ UNCHANGED <<open, server, initial, sendConn, allowConn, above, recvConn,
                   peerConn, peer, pad>>

\* The client sends n bytes of a request body: the bytes must be in the
\* window of the stream and in the window of the connection.
Send(s, n) ==
    /\ open /\ client[s] = "open"
    /\ n >= 1
    /\ n <= send[s]
    /\ n <= sendConn \/ Bug = "connection_window_ignored"
    /\ send' = [send EXCEPT ![s] = @ - n]
    /\ sendConn' = sendConn - n
    /\ allow' = [allow EXCEPT ![s] = @ - n]
    /\ allowConn' = allowConn - n
    /\ above' = (above \/ n > allow[s] \/ n > allowConn)
    /\ UNCHANGED <<open, client, server, wire, initial, recvConn, recv, peerConn,
                   peer, pad>>

\* The client ends a request body. The empty DATA frame with END_STREAM
\* needs no window.
End(s) ==
    /\ open /\ client[s] = "open"
    /\ client' = [client EXCEPT ![s] = "half"]
    /\ UNCHANGED <<open, server, wire, initial, sendConn, send, allowConn, allow,
                   above, recvConn, recv, peerConn, peer, pad>>

\* The client stops a request: RST_STREAM.
Cancel(s) ==
    /\ open /\ Live(s)
    /\ Forget(s)
    /\ wire' = Append(wire, Frame("reset", s, 0))
    /\ UNCHANGED <<open, server, initial, sendConn, allowConn, above, recvConn,
                   peerConn, peer, pad>>

-----------------------------------------------------------------------------
\* The server

\* The server reads the next frame of the client. It answers a request
\* with the header section of the response: the stream is open for its
\* DATA frames.
ServerRead ==
    /\ open /\ wire /= <<>>
    /\ wire' = Tail(wire)
    /\ LET frame == Head(wire)
           s == frame.stream
       IN CASE frame.type = "request" ->
                 /\ server' = [server EXCEPT ![s] = "open"]
                 /\ peer' = [peer EXCEPT ![s] = StreamWindow]
                 /\ UNCHANGED peerConn
            [] frame.type = "reset" ->
                 /\ server' = [server EXCEPT ![s] = "closed"]
                 /\ peer' = Zero(peer, s)
                 /\ UNCHANGED peerConn
            [] frame.type = "update" /\ s = Connection ->
                 /\ peerConn' = peerConn + frame.size
                 /\ UNCHANGED <<server, peer>>
            [] OTHER ->
                 /\ peer' = IF server[s] = "open"
                            THEN [peer EXCEPT ![s] = @ + frame.size]
                            ELSE peer
                 /\ UNCHANGED <<server, peerConn>>
    /\ UNCHANGED <<open, client, initial, sendConn, send, allowConn, allow, above,
                   recvConn, recv, pad>>

\* The server sends a DATA frame with d bytes of a response body and p
\* bytes of padding, with END_STREAM when `fin` is TRUE. The two leave the
\* windows of the server. The client counts the two for the window of the
\* connection, also when it closed the stream. It gives the window of the
\* connection back first, then the window of the stream. At END_STREAM,
\* the client stops a request body that did not end: RST_STREAM.
ServerData(s, d, p, fin) ==
    /\ open /\ server[s] = "open"
    /\ d >= 0 /\ p >= 0 /\ p <= pad
    /\ fin \/ d + p > 0
    /\ d + p <= peerConn /\ d + p <= peer[s]
    /\ peerConn' = peerConn - (d + p)
    /\ pad' = pad - p
    /\ IF fin
       THEN /\ server' = [server EXCEPT ![s] = "closed"]
            /\ peer' = Zero(peer, s)
       ELSE /\ server' = server
            /\ peer' = [peer EXCEPT ![s] = @ - (d + p)]
    /\ LET size == IF Bug = "padding_not_counted" THEN d ELSE d + p
           counted == Live(s) \/ Bug /= "closed_stream_not_counted"
           conn == IF counted THEN recvConn - size ELSE recvConn
           back == IF Low(conn, ConnWindow)
                   THEN <<Frame("update", Connection, ConnWindow - conn)>>
                   ELSE <<>>
           stream == recv[s] - size
       IN /\ recvConn' = IF Low(conn, ConnWindow) THEN ConnWindow ELSE conn
          /\ CASE Live(s) /\ fin ->
                    /\ Forget(s)
                    /\ wire' = wire \o back \o
                               (IF client[s] = "open" THEN <<Frame("reset", s, 0)>> ELSE <<>>)
               [] Live(s) /\ ~fin /\ Low(stream, StreamWindow) ->
                    /\ recv' = [recv EXCEPT ![s] = StreamWindow]
                    /\ wire' = wire \o back \o
                               (IF Bug = "stream_update_not_sent"
                                THEN <<>>
                                ELSE <<Frame("update", s, StreamWindow - stream)>>)
                    /\ UNCHANGED <<client, send, allow>>
               [] Live(s) /\ ~fin /\ ~Low(stream, StreamWindow) ->
                    /\ recv' = [recv EXCEPT ![s] = stream]
                    /\ wire' = wire \o back
                    /\ UNCHANGED <<client, send, allow>>
               [] OTHER ->
                    /\ wire' = wire \o back
                    /\ UNCHANGED <<client, send, allow, recv>>
    /\ UNCHANGED <<open, initial, sendConn, allowConn, above>>

\* The server stops a stream: RST_STREAM.
ServerReset(s) ==
    /\ open /\ server[s] = "open"
    /\ server' = [server EXCEPT ![s] = "closed"]
    /\ peer' = Zero(peer, s)
    /\ IF Live(s) THEN Forget(s) ELSE UNCHANGED <<client, send, allow, recv>>
    /\ UNCHANGED <<open, wire, initial, sendConn, allowConn, above, recvConn,
                   peerConn, pad>>

\* The server sends a WINDOW_UPDATE frame for the connection, or for a
\* stream that it has. A window of the connection above MaxWindow is a
\* connection error. A window of a stream above MaxWindow is a stream
\* error: the client stops the stream with RST_STREAM.
ServerUpdate(t, n) ==
    /\ open /\ n >= 1
    /\ IF t = Connection
       THEN /\ IF Over(sendConn, n) /\ Bug /= "update_overflow"
               THEN open' = FALSE /\ UNCHANGED <<sendConn, allowConn>>
               ELSE /\ open' = open
                    /\ sendConn' = sendConn + n
                    /\ allowConn' = allowConn + n
            /\ UNCHANGED <<client, send, allow, recv, wire>>
       ELSE /\ server[t] /= "idle"
            /\ CASE Live(t) /\ Over(send[t], n) /\ Bug /= "update_overflow" ->
                      /\ Forget(t)
                      /\ wire' = Append(wire, Frame("reset", t, 0))
                 [] Live(t) /\ (~Over(send[t], n) \/ Bug = "update_overflow") ->
                      /\ send' = [send EXCEPT ![t] = @ + n]
                      /\ allow' = [allow EXCEPT ![t] = @ + n]
                      /\ UNCHANGED <<client, recv, wire>>
                 [] OTHER ->
                      UNCHANGED <<client, send, allow, recv, wire>>
            /\ UNCHANGED <<open, sendConn, allowConn>>
    /\ UNCHANGED <<server, initial, above, recvConn, peerConn, peer, pad>>

\* The client changes the window of the stream s for a new
\* SETTINGS_INITIAL_WINDOW_SIZE.
Changes(s) == Live(s) /\ Bug /= "settings_skip_streams"

\* The server changes SETTINGS_INITIAL_WINDOW_SIZE: the window of each
\* stream of the client changes by the difference. A window above
\* MaxWindow is a connection error.
ServerSettings(v) ==
    /\ open /\ v /= initial
    /\ LET change == v - initial
       IN IF (\E s \in Streams : Changes(s) /\ Over(send[s], change))
             /\ Bug /= "settings_overflow"
          THEN open' = FALSE /\ UNCHANGED <<initial, send, allow>>
          ELSE /\ open' = open
               /\ initial' = v
               /\ send' = [s \in Streams |->
                             IF Changes(s) THEN send[s] + change ELSE send[s]]
               /\ allow' = [s \in Streams |->
                              IF Live(s) THEN allow[s] + change ELSE allow[s]]
    /\ UNCHANGED <<client, server, wire, sendConn, allowConn, above, recvConn, recv,
                   peerConn, peer, pad>>

\* The connection closed, or each stream ended: nothing more must occur.
Done ==
    /\ ~open \/ \A s \in Streams : client[s] = "closed"
    /\ UNCHANGED vars

Next ==
    \/ \E s \in Streams : Request(s) \/ End(s) \/ Cancel(s) \/ ServerReset(s)
    \/ \E s \in Streams, n \in 1..MaxWindow : Send(s, n)
    \/ \E s \in Streams, d \in 0..StreamWindow, p \in 0..Padding, fin \in BOOLEAN :
          ServerData(s, d, p, fin)
    \/ \E t \in Streams \cup {Connection}, n \in Increments : ServerUpdate(t, n)
    \/ \E v \in Initials : ServerSettings(v)
    \/ ServerRead
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Properties

Windows == (0 - 2 * MaxWindow)..(2 * MaxWindow)

TypeOK ==
    /\ open \in BOOLEAN
    /\ client \in [Streams -> {"idle", "open", "half", "closed"}]
    /\ server \in [Streams -> {"idle", "open", "closed"}]
    /\ \A i \in 1..Len(wire) :
          /\ wire[i].type \in {"request", "reset", "update"}
          /\ wire[i].stream \in Streams \cup {Connection}
          /\ wire[i].size \in 0..ConnWindow
    /\ initial \in Initials \cup {Default}
    /\ sendConn \in Windows
    /\ send \in [Streams -> Windows]
    /\ allowConn \in Windows
    /\ allow \in [Streams -> Windows]
    /\ above \in BOOLEAN
    /\ recvConn \in 0..ConnWindow
    /\ recv \in [Streams -> 0..StreamWindow]
    /\ peerConn \in 0..ConnWindow
    /\ peer \in [Streams -> 0..StreamWindow]
    /\ pad \in 0..Padding

\* The client sends no DATA frame above a window of the protocol.
SendWithinWindow == ~above

\* No window of the client is larger than MaxWindow.
WindowBounded ==
    /\ sendConn <= MaxWindow
    /\ \A s \in Streams : send[s] <= MaxWindow

\* The bytes that the WINDOW_UPDATE frames of the wire give back for t.
RECURSIVE Back(_, _)
Back(frames, t) ==
    IF frames = <<>>
    THEN 0
    ELSE (IF Head(frames).type = "update" /\ Head(frames).stream = t
          THEN Head(frames).size
          ELSE 0) + Back(Tail(frames), t)

\* Each byte of the connection that the client took goes back to the
\* server: the server, the client, and the wire have the full window of
\* the connection together.
ConnectionCredit ==
    peerConn + (ConnWindow - recvConn) + Back(wire, Connection) = ConnWindow

\* The same for a stream, while the client and the server have it.
StreamCredit ==
    \A s \in Streams :
        (Live(s) /\ server[s] = "open") =>
            peer[s] + (StreamWindow - recv[s]) + Back(wire, s) = StreamWindow

\* The client keeps less than half of a window.
KeepsLessThanHalf ==
    /\ (ConnWindow - recvConn) * 2 < ConnWindow
    /\ \A s \in Streams : Live(s) => (StreamWindow - recv[s]) * 2 < StreamWindow
=============================================================================
