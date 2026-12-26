----------------------------- MODULE Http2Tunnel -----------------------------
(* A tunnel of the extended CONNECT (RFC 8441) on the shared HTTP/2         *)
(* connection of an origin: see Web.Dispatcher.HTTP.Tunnel,                 *)
(* Web.Dispatcher.HTTP.Multiplex, and Web.Dispatcher.HTTP.HTTP2.            *)
(*                                                                          *)
(* The owner of the tunnel sends its messages to the process of the         *)
(* connection: open, write, credit, finish, cancel. When the owner stops,   *)
(* its monitor tells the process. The process owns the socket. It sends     *)
(* the extended CONNECT only after the first SETTINGS frame of the server,  *)
(* and only when the server sent SETTINGS_ENABLE_CONNECT_PROTOCOL with the  *)
(* value 1. The tunnel is a stream of the connection: it counts for the     *)
(* limit of the streams of the server, and a request can use the            *)
(* connection at the same time.                                             *)
(*                                                                          *)
(* The data goes in the two directions in the windows of flow control. The  *)
(* window of the tunnel for the data of the server goes back only for the   *)
(* bytes that the owner took (the credit, as Http2Credit.tla). The window   *)
(* of the connection goes back when the data comes: an owner that does not  *)
(* read does not stop the request. The writes of the owner wait in the      *)
(* process for the window of the server, in their sequence, and the owner   *)
(* gets one acknowledgement for each write when its last byte is on the     *)
(* network.                                                                 *)
(*                                                                          *)
(* Each side ends its side with END_STREAM: the other side continues. The   *)
(* stream is closed when the two sides ended, at a RST_STREAM frame, and    *)
(* when the connection closes. A final status that is not 2xx closes the    *)
(* stream. A GOAWAY frame of the server stops a tunnel that the server did  *)
(* not read, and a tunnel that the server read continues. After a GOAWAY    *)
(* frame, a tunnel or a request in the queue gets its error at once: it     *)
(* does not wait for the end of a tunnel. A server that sends the value 0   *)
(* after the value 1 makes a connection error.                              *)
(*                                                                          *)
(* The process sends its messages to an alias of the owner. A cancel stops  *)
(* the alias, and the owner removes the messages in its mailbox: thus no    *)
(* message of the tunnel comes after the cancel. The owner gets the         *)
(* messages of the process in the step that sends them; a message after     *)
(* the cancel goes away. To make the model smaller, the owner sends a       *)
(* message only when the messages that wait are fewer than Mail.            *)
(*                                                                          *)
(* The frames of the server come to the process in the step that sends      *)
(* them. The frames of the client go to the wire, and the server reads them *)
(* later, in their sequence. The window of the server for the data of the   *)
(* client goes back in the step that the server reads the data. The model   *)
(* has one stream that sends data: the window of the connection for the     *)
(* data of the client is the window of the stream.                          *)
(*                                                                          *)
(* The module shows that the client sends no extended CONNECT that the      *)
(* server did not permit, that a change of the setting from 1 to 0 closes   *)
(* the connection, that the tunnel counts for the limit of the streams,     *)
(* that the owner holds no more than one window, that the windows agree,    *)
(* that the client does not send above a window and sends no data after     *)
(* its END_STREAM flag, that an acknowledgement comes only after the bytes  *)
(* went, that each write gets its acknowledgement, that no message comes    *)
(* after the last message or after a cancel, that the owner gets an error   *)
(* only for a cause, that the owner learns the end of a connection that     *)
(* closed or of a tunnel that a GOAWAY frame stopped, that the process      *)
(* stops after the connection closed, that the stream of an owner that      *)
(* stopped closes, that the request ends also when the owner does not       *)
(* read, and that a request in the queue of a connection that takes no      *)
(* new stream gets its error.                                               *)
(*                                                                          *)
(* The conformance test, test/tla/http2_tunnel_conformance_test.exs,        *)
(* compares each step of the real process of the connection with this       *)
(* module.                                                                  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Integers, Sequences

CONSTANTS
    Window,      \* the window of the client for the DATA of the server on a stream
    ConnWindow,  \* the window of the client for the DATA of the server on the connection
    Initial,     \* the window of the server for the DATA of the client
    Step,        \* the smallest credit that the owner sends
    Body,        \* the bytes of the data of the server on the tunnel
    Writes,      \* the writes of the owner that have bytes
    Size,        \* the bytes of each of these writes
    Empty,       \* TRUE when the owner makes one more write, with no bytes
    MaxStreams,  \* the streams that the server allows on the connection
    Request,     \* TRUE when a request uses the connection also
    Mail,        \* the messages of the owner that can wait for the process
    Cancels,     \* the ends of the owner: "cancel" (Tunnel.cancel/1), "down"
                 \* (the process of the owner stopped)
    Bug          \* "none", or the name of a rule to remove

VARIABLES
    setting,   \* SETTINGS_ENABLE_CONNECT_PROTOCOL of the server: "none"
               \* before its first SETTINGS frame, "off", or "on"
    dropped,   \* the server sent the value 0 after the value 1
    conn,      \* the connection: "open", "goaway", or "closed"
    proc,      \* the process of the connection: "up" or "down"
    stream,    \* the tunnel for the process: "none" (no tunnel), "queued",
               \* "connect" (the CONNECT went), "open" (a 2xx response
               \* came), "remote" (the server ended its side), "local" (the
               \* owner ended its side), "refused", or "closed"
    recv,      \* the process: the window of the tunnel for the DATA of the
               \* server
    recvConn,  \* the process: the window of the connection for the DATA of
               \* the server
    send,      \* the process: the window of the server for the DATA of the
               \* tunnel
    queue,     \* the process: the bytes of each write that waits
    fin,       \* the process: the end of the side of the owner: "waiting",
               \* "ready" (the owner ended its side), or "sent"
    flushed,   \* the process: the writes whose last byte went
    wire,      \* the frames of the client that the server did not read
    mail,      \* the messages of the owner that the process did not handle
    peer,      \* the server: the tunnel: "idle", "connect" (it read the
               \* CONNECT), "open", "refused", "remote" (it ended its side),
               \* "local" (the client ended its side), or "closed"
    excluded,  \* the server: its GOAWAY frame did not include the tunnel
    reset,     \* the server: it reset the tunnel
    malformed, \* the server: it read a CONNECT that it did not permit
    left,      \* the server: the bytes of the tunnel that it did not send
    peerWin,   \* the server: the window of the tunnel for its DATA
    peerConn,  \* the server: the window of the connection for its DATA
    afterEnd,  \* the process: it sent DATA after the END_STREAM flag of the
               \* tunnel
    owner,     \* the owner: "idle", "waiting", "open", "ended" (it got its
               \* last message), "cancelled", or "stopped"
    failed,    \* the owner: it got an error
    writes,    \* the owner: the writes that it made
    acks,      \* the owner: the acknowledgements of its writes
    held,      \* the owner: the bytes that it holds
    taken,     \* the owner: the bytes that it took, and whose credit did not
               \* go
    finished,  \* the owner: it ended its side
    late,      \* a message came to the owner after its last message or
               \* after its cancel
    req        \* the request: "none", "queued", "open", "done" (the server
               \* sent its response), or "failed"

vars == <<setting, dropped, conn, proc, stream, recv, recvConn, send, queue, fin,
          flushed, wire, mail, peer, excluded, reset, malformed, left, peerWin,
          peerConn, afterEnd, owner, failed, writes, acks, held, taken, finished,
          late, req>>

server == <<peer, excluded, reset, malformed, left, peerWin, peerConn>>
process == <<recv, recvConn, send, queue, fin, flushed, afterEnd>>
holder == <<owner, failed, writes, acks, held, taken, finished, late>>

Init ==
    /\ setting = "none"
    /\ dropped = FALSE
    /\ conn = "open"
    /\ proc = "up"
    /\ stream = "none"
    /\ recv = Window
    /\ recvConn = ConnWindow
    /\ send = Initial
    /\ queue = <<>>
    /\ fin = "waiting"
    /\ flushed = 0
    /\ wire = <<>>
    /\ mail = <<>>
    /\ peer = "idle"
    /\ excluded = FALSE
    /\ reset = FALSE
    /\ malformed = FALSE
    /\ left = Body
    /\ peerWin = Window
    /\ peerConn = ConnWindow
    /\ afterEnd = FALSE
    /\ owner = "idle"
    /\ failed = FALSE
    /\ writes = 0
    /\ acks = 0
    /\ held = 0
    /\ taken = 0
    /\ finished = FALSE
    /\ late = FALSE
    /\ req = IF Request THEN "queued" ELSE "none"

\* The sizes of the writes of the owner, in their sequence.
Sizes == [k \in 1..(Writes + (IF Empty THEN 1 ELSE 0)) |-> IF k <= Writes THEN Size ELSE 0]

\* A frame of the client, or a message of the owner.
Item(type, size) == [type |-> type, size |-> size]

\* The process has a stream for the tunnel.
Live == stream \in {"connect", "open", "remote", "local"}
\* The tunnel takes data of the server.
Takes == stream \in {"open", "local"}
\* The tunnel sends data to the server.
Sends == stream \in {"open", "remote"}

\* The streams of the connection.
Streams == (IF Live THEN 1 ELSE 0) + (IF req = "open" THEN 1 ELSE 0)

\* The owner gets the messages of its tunnel.
Listening == owner \in {"waiting", "open"}

\* A message to an owner that cannot get it. After its last message, the
\* owner gets none. After a cancel, the alias is not active: the message
\* goes away. A process that stopped gets nothing.
Late == owner = "ended" \/ (owner = "cancelled" /\ Bug = "message_after_cancel")

\* The owner gets its last message: an error, or a final status that is
\* not 2xx.
Last(error) ==
    IF Listening
    THEN /\ owner' = "ended"
         /\ failed' = (failed \/ error)
         /\ UNCHANGED late
    ELSE /\ late' = (late \/ Late)
         /\ UNCHANGED <<owner, failed>>

\* The process stops. A tunnel that it has gets the error. The owner gets
\* the message :DOWN of its monitor also with no tunnel.
Stops(tunnel) ==
    IF Listening
    THEN /\ owner' = "ended"
         /\ failed' = (failed \/ tunnel)
         /\ UNCHANGED late
    ELSE /\ late' = (late \/ (tunnel /\ Late))
         /\ UNCHANGED <<owner, failed>>

\* The bytes of a DATA frame leave the window of the connection. The client
\* gives the window back when it is at half of its size or less.
Low(window) == window * 2 <= ConnWindow /\ Bug /= "connection_by_credit"

ConnLeft(size) == IF Low(recvConn - size) THEN ConnWindow ELSE recvConn - size

ConnBack(size) ==
    IF Low(recvConn - size)
    THEN <<Item("update_conn", ConnWindow - (recvConn - size))>>
    ELSE <<>>

-----------------------------------------------------------------------------
\* The server

\* The first SETTINGS frame of the server, and a later frame with the value
\* 0 after the value 1: a connection error. The process gives each stream
\* the error, and the frames on the wire go away.
ServerSettings(value) ==
    /\ conn /= "closed"
    /\ \/ /\ setting = "none"
          /\ setting' = value
          /\ UNCHANGED <<dropped, conn, wire>>
       \/ /\ setting = "on" /\ value = "off"
          /\ dropped' = TRUE
          /\ IF Bug = "drop_accepted"
             THEN /\ setting' = "off"
                  /\ UNCHANGED <<conn, wire>>
             ELSE /\ conn' = "closed"
                  /\ wire' = <<>>
                  /\ UNCHANGED setting
    /\ UNCHANGED <<proc, stream, mail, req>>
    /\ UNCHANGED server /\ UNCHANGED process /\ UNCHANGED holder

\* The server reads the next frame of the client. A CONNECT after its
\* GOAWAY frame has no effect. The server gives the window of the DATA of
\* the client back at once.
ServerRead ==
    /\ conn /= "closed"
    /\ wire /= <<>>
    /\ wire' = Tail(wire)
    /\ LET frame == Head(wire)
       IN CASE frame.type = "connect" ->
                 /\ IF excluded
                    THEN UNCHANGED <<peer, malformed>>
                    ELSE /\ peer' = "connect"
                         /\ malformed' = (malformed \/ setting /= "on")
                 /\ UNCHANGED <<send, peerWin, peerConn>>
            [] frame.type = "data" ->
                 /\ send' = send + frame.size
                 /\ UNCHANGED <<peer, malformed, peerWin, peerConn>>
            [] frame.type = "end" ->
                 /\ peer' = CASE peer = "open" -> "local"
                              [] peer = "remote" -> "closed"
                              [] OTHER -> peer
                 /\ UNCHANGED <<malformed, send, peerWin, peerConn>>
            [] frame.type = "reset" ->
                 /\ peer' = "closed"
                 /\ UNCHANGED <<malformed, send, peerWin, peerConn>>
            [] frame.type = "update" ->
                 /\ peerWin' = IF peer \in {"open", "local"} THEN peerWin + frame.size
                               ELSE peerWin
                 /\ UNCHANGED <<peer, malformed, send, peerConn>>
            [] OTHER ->
                 /\ peerConn' = peerConn + frame.size
                 /\ UNCHANGED <<peer, malformed, send, peerWin>>
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, recv, recvConn, queue, fin,
                   flushed, afterEnd, mail, excluded, reset, left, req>>
    /\ UNCHANGED holder

\* The server answers the CONNECT. A 2xx status opens the tunnel. A
\* different status has a body: the client resets the stream, and gives
\* the owner no data of the body.
ServerRespond(ok) ==
    /\ conn /= "closed"
    /\ peer = "connect"
    /\ peer' = IF ok THEN "open" ELSE "refused"
    /\ IF stream = "connect"
       THEN IF ok
            THEN /\ stream' = "open"
                 /\ IF Listening
                    THEN /\ owner' = "open"
                         /\ UNCHANGED late
                    ELSE /\ late' = (late \/ Late)
                         /\ UNCHANGED owner
                 /\ UNCHANGED <<failed, wire>>
            ELSE /\ stream' = IF Bug = "data_after_refusal" THEN "refused" ELSE "closed"
                 /\ wire' = IF Bug = "data_after_refusal" THEN wire
                            ELSE Append(wire, Item("reset", 0))
                 /\ Last(FALSE)
       ELSE UNCHANGED <<stream, wire, owner, failed, late>>
    /\ UNCHANGED <<setting, dropped, conn, proc, mail, req>>
    /\ UNCHANGED <<excluded, reset, malformed, left, peerWin, peerConn>>
    /\ UNCHANGED process
    /\ UNCHANGED <<writes, acks, held, taken, finished>>

\* The server sends n bytes of data on the tunnel, in its windows, also the
\* body of a status that is not 2xx. The data of a stream that the client
\* closed counts for the window of the connection.
ServerData(n) ==
    /\ conn /= "closed"
    /\ peer \in {"open", "local", "refused"}
    /\ n >= 1 /\ n <= left /\ n <= peerWin /\ n <= peerConn
    /\ left' = left - n
    /\ peerWin' = peerWin - n
    /\ peerConn' = peerConn - n
    /\ recvConn' = ConnLeft(n)
    /\ IF Takes \/ stream = "refused"
       THEN /\ recv' = IF Bug = "credit_on_arrival" THEN recv ELSE recv - n
            /\ wire' = wire \o ConnBack(n) \o
                       (IF Bug = "credit_on_arrival" THEN <<Item("update", n)>> ELSE <<>>)
            /\ IF Listening
               THEN /\ held' = held + n
                    /\ UNCHANGED late
               ELSE /\ late' = (late \/ Late)
                    /\ UNCHANGED held
       ELSE /\ wire' = wire \o ConnBack(n)
            /\ UNCHANGED <<recv, held, late>>
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, send, queue, fin, flushed, mail>>
    /\ UNCHANGED <<peer, excluded, reset, malformed, afterEnd, req>>
    /\ UNCHANGED <<owner, failed, writes, acks, taken, finished>>

\* The server ends its side of the tunnel: END_STREAM. The side of the
\* owner stays open.
ServerEnd ==
    /\ conn /= "closed"
    /\ peer \in {"open", "local"}
    /\ peer' = IF peer = "open" THEN "remote" ELSE "closed"
    /\ IF Takes
       THEN /\ stream' = CASE stream = "local" -> "closed"
                         [] Bug = "end_resets" -> "closed"
                         [] OTHER -> "remote"
            /\ wire' = IF stream = "open" /\ Bug = "end_resets"
                       THEN Append(wire, Item("reset", 0))
                       ELSE wire
            /\ late' = (late \/ (~Listening /\ Late))
       ELSE UNCHANGED <<stream, wire, late>>
    /\ UNCHANGED <<setting, dropped, conn, proc, mail, req>>
    /\ UNCHANGED <<excluded, reset, malformed, left, peerWin, peerConn>>
    /\ UNCHANGED process
    /\ UNCHANGED <<owner, failed, writes, acks, held, taken, finished>>

\* The server resets the tunnel: the owner gets the error.
ServerReset ==
    /\ conn /= "closed"
    /\ peer \in {"connect", "open", "remote", "local"}
    /\ peer' = "closed"
    /\ reset' = TRUE
    /\ IF Live
       THEN /\ stream' = "closed"
            /\ Last(TRUE)
       ELSE UNCHANGED <<stream, owner, failed, late>>
    /\ UNCHANGED <<setting, dropped, conn, proc, wire, mail, req>>
    /\ UNCHANGED <<excluded, malformed, left, peerWin, peerConn>>
    /\ UNCHANGED process
    /\ UNCHANGED <<writes, acks, held, taken, finished>>

\* The GOAWAY frame of the server. It includes the tunnel when the server
\* read the CONNECT. A tunnel that the server did not read gets an error:
\* the owner can open a new tunnel. A tunnel that the server read
\* continues. The connection takes no new stream.
ServerGoaway ==
    /\ conn = "open"
    /\ conn' = "goaway"
    /\ excluded' = (peer = "idle")
    /\ LET stops == IF Bug = "goaway_fails_accepted" THEN Live
                    ELSE stream = "connect" /\ peer = "idle" /\ Bug /= "goaway_keeps_unaccepted"
       IN IF stops
          THEN /\ stream' = "closed"
               /\ Last(TRUE)
          ELSE UNCHANGED <<stream, owner, failed, late>>
    /\ UNCHANGED <<setting, dropped, proc, wire, mail, req>>
    /\ UNCHANGED <<peer, reset, malformed, left, peerWin, peerConn>>
    /\ UNCHANGED process
    /\ UNCHANGED <<writes, acks, held, taken, finished>>

\* The connection fails: the socket closes. The frames on the wire go away.
ServerClose ==
    /\ conn /= "closed"
    /\ conn' = "closed"
    /\ wire' = <<>>
    /\ UNCHANGED <<setting, dropped, proc, stream, mail, req>>
    /\ UNCHANGED server /\ UNCHANGED process /\ UNCHANGED holder

\* The server sends the response of the request: one byte in the window of
\* the connection. The reader of the request takes it.
ServerAnswer ==
    /\ conn /= "closed"
    /\ req = "open" /\ peerConn >= 1
    /\ peerConn' = peerConn - 1
    /\ recvConn' = ConnLeft(1)
    /\ wire' = wire \o ConnBack(1)
    /\ req' = "done"
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, recv, send, queue, fin, flushed, mail>>
    /\ UNCHANGED <<peer, excluded, reset, malformed, left, peerWin, afterEnd>>
    /\ UNCHANGED holder

-----------------------------------------------------------------------------
\* The process of the connection

\* The process handles the next message of the owner. A message for a
\* tunnel that ended has no effect. A cancel, and the stop of the owner,
\* reset a stream that is open.
Take ==
    /\ proc = "up"
    /\ mail /= <<>>
    /\ mail' = Tail(mail)
    /\ LET message == Head(mail)
       IN CASE message.type = "open" ->
                 /\ stream' = "queued"
                 /\ UNCHANGED <<recv, queue, fin, wire, acks>>
            [] message.type = "write" /\ (Sends \/ stream = "connect") ->
                 /\ queue' = Append(queue, message.size)
                 /\ acks' = IF Bug = "ack_early" /\ Listening THEN acks + 1 ELSE acks
                 /\ UNCHANGED <<stream, recv, fin, wire>>
            [] message.type = "credit" /\ Takes ->
                 /\ recv' = recv + message.size
                 /\ wire' = Append(wire, Item("update", message.size))
                 /\ UNCHANGED <<stream, queue, fin, acks>>
            [] message.type = "finish" /\ Live ->
                 /\ fin' = "ready"
                 /\ UNCHANGED <<stream, recv, queue, wire, acks>>
            [] message.type \in {"cancel", "down"} /\ stream = "queued" ->
                 /\ stream' = "none"
                 /\ UNCHANGED <<recv, queue, fin, wire, acks>>
            [] message.type \in {"cancel", "down"} /\ Live
                 /\ (message.type = "cancel" \/ Bug /= "owner_stop_kept") ->
                 /\ stream' = "closed"
                 /\ wire' = Append(wire, Item("reset", 0))
                 /\ UNCHANGED <<recv, queue, fin, acks>>
            [] OTHER ->
                 UNCHANGED <<stream, recv, queue, fin, wire, acks>>
    /\ UNCHANGED <<setting, dropped, conn, proc, recvConn, send, flushed, afterEnd>>
    /\ UNCHANGED req
    /\ UNCHANGED server
    /\ UNCHANGED <<owner, failed, writes, held, taken, finished, late>>

\* The tunnel in the queue starts after the first SETTINGS frame of the
\* server, when the server permits the extended CONNECT and one more
\* stream.
Start ==
    /\ proc = "up" /\ conn = "open"
    /\ stream = "queued"
    /\ IF Bug = "connect_before_setting" THEN setting /= "off" ELSE setting = "on"
    /\ Streams < MaxStreams \/ Bug = "tunnel_not_counted"
    /\ stream' = "connect"
    /\ wire' = Append(wire, Item("connect", 0))
    /\ UNCHANGED <<setting, dropped, conn, proc, mail, req>>
    /\ UNCHANGED server /\ UNCHANGED process /\ UNCHANGED holder

\* The server does not permit the extended CONNECT: the owner gets the
\* error, and no stream opens.
Refuse ==
    /\ proc = "up" /\ conn = "open"
    /\ stream = "queued"
    /\ setting = "off"
    /\ stream' = "none"
    /\ Last(TRUE)
    /\ UNCHANGED <<setting, dropped, conn, proc, wire, mail, req>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<writes, acks, held, taken, finished>>

\* The process sends the bytes of the first write that the window of the
\* server permits. The owner gets the acknowledgement of a write when its
\* last byte went. A write with no bytes sends nothing.
Flush ==
    /\ proc = "up" /\ conn /= "closed"
    /\ Sends \/ (stream = "local" /\ Bug = "finish_before_writes")
    /\ queue /= <<>>
    /\ LET size == Head(queue)
           n == IF Bug = "write_ignores_window" THEN size
                ELSE IF size < send THEN size ELSE send
       IN /\ n = size \/ n >= 1
          /\ send' = send - n
          /\ wire' = IF n = 0 THEN wire ELSE Append(wire, Item("data", n))
          /\ afterEnd' = (afterEnd \/ (n > 0 /\ fin = "sent"))
          /\ IF n = size
             THEN /\ queue' = Tail(queue)
                  /\ flushed' = flushed + 1
                  /\ IF Bug = "ack_early" THEN UNCHANGED <<acks, late>>
                     ELSE IF Listening
                     THEN /\ acks' = acks + 1
                          /\ UNCHANGED late
                     ELSE /\ late' = (late \/ Late)
                          /\ UNCHANGED acks
             ELSE /\ queue' = [queue EXCEPT ![1] = size - n]
                  /\ UNCHANGED <<flushed, acks, late>>
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, recv, recvConn, fin, mail>>
    /\ UNCHANGED server
    /\ UNCHANGED <<req, owner, failed, writes, held, taken, finished>>

\* The END_STREAM flag of the owner goes after its last write. The stream
\* is closed when the server ended its side.
FlushEnd ==
    /\ proc = "up" /\ conn /= "closed"
    /\ Sends /\ fin = "ready"
    /\ queue = <<>> \/ Bug = "finish_before_writes"
    /\ fin' = "sent"
    /\ stream' = IF stream = "remote" THEN "closed" ELSE "local"
    /\ wire' = Append(wire, Item("end", 0))
    /\ UNCHANGED <<setting, dropped, conn, proc, mail, req>>
    /\ UNCHANGED server
    /\ UNCHANGED <<recv, recvConn, send, queue, flushed, afterEnd>>
    /\ UNCHANGED holder

\* The connection closed: each stream gets the error, and the process
\* stops. A tunnel does not keep the process.
Fail ==
    /\ proc = "up" /\ conn = "closed"
    /\ ~(Live /\ Bug = "tunnel_keeps_process")
    /\ proc' = "down"
    /\ stream' = CASE stream = "queued" -> "none" [] Live -> "closed" [] OTHER -> stream
    /\ Stops(stream = "queued" \/ Live)
    /\ req' = IF req \in {"queued", "open"} THEN "failed" ELSE req
    /\ UNCHANGED <<setting, dropped, conn, wire, mail>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<writes, acks, held, taken, finished>>

\* After a GOAWAY frame, a tunnel or a request in the queue gets the error
\* at once, and the owner can open a new tunnel on a new connection. They
\* do not wait for the end of the streams that run: a tunnel has no time
\* limit.
Drop ==
    /\ proc = "up" /\ conn = "goaway"
    /\ stream = "queued" \/ req = "queued"
    /\ Bug = "queue_waits" => ~Live /\ req /= "open"
    /\ IF stream = "queued"
       THEN /\ stream' = "none"
            /\ Last(TRUE)
       ELSE UNCHANGED <<stream, owner, failed, late>>
    /\ req' = IF req = "queued" THEN "failed" ELSE req
    /\ UNCHANGED <<setting, dropped, conn, proc, wire, mail>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<writes, acks, held, taken, finished>>

\* After a GOAWAY frame, the process stops when no stream runs.
Leave ==
    /\ proc = "up" /\ conn = "goaway"
    /\ ~Live /\ req /= "open" /\ stream /= "queued" /\ req /= "queued"
    /\ proc' = "down"
    /\ Stops(FALSE)
    /\ UNCHANGED <<setting, dropped, conn, stream, wire, mail, req>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<writes, acks, held, taken, finished>>

\* The request starts when the server permits one more stream. Before the
\* first SETTINGS frame of the server, the connection has one stream.
StartRequest ==
    /\ req = "queued" /\ proc = "up" /\ conn = "open"
    /\ Streams < (IF setting = "none" THEN 1 ELSE MaxStreams)
    /\ req' = "open"
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, wire, mail>>
    /\ UNCHANGED server /\ UNCHANGED process /\ UNCHANGED holder

-----------------------------------------------------------------------------
\* The owner

Open ==
    /\ owner = "idle" /\ proc = "up" /\ conn = "open"
    /\ owner' = "waiting"
    /\ mail' = Append(mail, Item("open", 0))
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, wire, req>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<failed, writes, acks, held, taken, finished, late>>

\* The owner writes after the 2xx response, and before the end of its side.
Write ==
    /\ owner = "open" /\ Len(mail) < Mail /\ ~finished /\ writes < Len(Sizes)
    /\ writes' = writes + 1
    /\ mail' = Append(mail, Item("write", Sizes[writes + 1]))
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, wire, req>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<owner, failed, acks, held, taken, finished, late>>

\* The owner takes n bytes. The credit goes when the bytes that it took are
\* a step or more.
Read(n) ==
    /\ n >= 1 /\ n <= held
    /\ owner \in {"open", "ended"}
    /\ held' = held - n
    /\ owner = "open" => Len(mail) < Mail
    /\ IF owner = "open" /\ taken + n >= Step
       THEN /\ mail' = Append(mail, Item("credit", IF Bug = "credit_lost" THEN n ELSE taken + n))
            /\ taken' = 0
       ELSE /\ taken' = IF owner = "open" THEN taken + n ELSE taken
            /\ UNCHANGED mail
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, wire, req>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<owner, failed, writes, acks, finished, late>>

Finish ==
    /\ owner = "open" /\ ~finished /\ Len(mail) < Mail
    /\ finished' = TRUE
    /\ mail' = Append(mail, Item("finish", 0))
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, wire, req>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<owner, failed, writes, acks, held, taken, late>>

\* A cancel, or the stop of the process of the owner: its monitor tells
\* the process of the connection.
Cancel(type) ==
    /\ Listening /\ Len(mail) < Mail
    /\ owner' = IF type = "cancel" THEN "cancelled" ELSE "stopped"
    /\ held' = 0
    /\ taken' = 0
    /\ mail' = Append(mail, Item(type, 0))
    /\ UNCHANGED <<setting, dropped, conn, proc, stream, wire, req>>
    /\ UNCHANGED server /\ UNCHANGED process
    /\ UNCHANGED <<failed, writes, acks, finished, late>>

\* The process of the connection stopped, and the owner has nothing more to
\* do: nothing more must occur.
Done ==
    /\ proc = "down"
    /\ UNCHANGED vars

Next ==
    \/ \E value \in {"off", "on"} : ServerSettings(value)
    \/ ServerRead
    \/ \E ok \in BOOLEAN : ServerRespond(ok)
    \/ \E n \in 1..Body : ServerData(n)
    \/ ServerEnd \/ ServerReset \/ ServerGoaway \/ ServerClose \/ ServerAnswer
    \/ Take \/ Start \/ Refuse \/ Flush \/ FlushEnd \/ Fail \/ Drop \/ Leave
    \/ StartRequest
    \/ Open \/ Write \/ \E n \in 1..Window : Read(n) \/ Finish
    \/ \E type \in Cancels : Cancel(type)
    \/ Done

\* The process handles each message and each change, and the server reads
\* the frames of the client and answers the request. The server does not
\* have to answer the CONNECT, to send data, or to end its side: a tunnel
\* has no time limit. The owner does not have to read.
Fairness ==
    WF_vars(Take \/ Start \/ Refuse \/ Flush \/ FlushEnd \/ Fail \/ Drop \/ Leave \/ StartRequest \/
            ServerRead \/ ServerAnswer)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ setting \in {"none", "off", "on"}
    /\ conn \in {"open", "goaway", "closed"}
    /\ proc \in {"up", "down"}
    /\ stream \in {"none", "queued", "connect", "open", "remote", "local", "refused", "closed"}
    /\ recv \in 0..(Window + Body)
    /\ recvConn \in 0..ConnWindow
    /\ fin \in {"waiting", "ready", "sent"}
    /\ \A i \in 1..Len(wire) :
          wire[i].type \in {"connect", "data", "end", "reset", "update", "update_conn"}
    /\ \A i \in 1..Len(mail) :
          mail[i].type \in {"open", "write", "credit", "finish", "cancel", "down"}
    /\ peer \in {"idle", "connect", "open", "refused", "remote", "local", "closed"}
    /\ left \in 0..Body
    /\ owner \in {"idle", "waiting", "open", "ended", "cancelled", "stopped"}
    /\ held \in 0..(Window + Body)
    /\ req \in {"none", "queued", "open", "done", "failed"}

\* The bytes of the items of the type `type` in a sequence.
RECURSIVE Sum(_, _)
Sum(items, type) ==
    IF items = <<>>
    THEN 0
    ELSE (IF Head(items).type = type THEN Head(items).size ELSE 0) + Sum(Tail(items), type)

\* RFC 8441, section 3: the server reads no extended CONNECT that it did
\* not permit.
ConnectPermitted == ~malformed

\* RFC 8441, section 3: a server that sends the value 0 after the value 1
\* makes a connection error.
DropIsError == dropped => conn = "closed"

\* The tunnel is a stream of the connection: the streams are not more than
\* the server allows.
StreamsBounded == Streams <= MaxStreams

\* The memory limit: the owner holds no more bytes than the window of a
\* stream.
HeldBounded == held <= Window

\* The window of the process for the tunnel, the bytes that the owner
\* holds, and the credit on its way are the full window together. Thus each
\* byte goes back one time.
WindowAgrees ==
    (Takes /\ owner = "open") =>
        recv + held + taken + Sum(mail, "credit") = Window

\* The client sends no DATA above the window of the server.
SendWithinWindow == send >= 0

\* The client sends no DATA after its END_STREAM flag.
NoDataAfterEnd == ~afterEnd

\* An acknowledgement comes only after the last byte of its write went.
AckAfterBytes == acks <= flushed

\* No message comes after the last message of the tunnel, or after a
\* cancel.
NoLateMessage == ~late

\* The owner gets an error only for a cause: a RST_STREAM frame of the
\* server, a connection that closed, a GOAWAY frame that did not include
\* the tunnel, or a server that does not permit the extended CONNECT.
ErrorHasCause ==
    failed => (reset \/ conn = "closed" \/ excluded \/ setting = "off")

\* The owner learns the end of a connection that closed, and of a tunnel
\* that a GOAWAY frame did not include: it does not wait with no end.
Doomed == conn = "closed" \/ (excluded /\ peer = "idle")
OwnerLearns == (Doomed /\ Listening) ~> ~Listening

\* Each write of an owner that listens gets its acknowledgement: also a
\* write after the end of the side of the server.
WriteAnswered == (Listening /\ acks < writes) ~> (~Listening \/ acks = writes)

\* A tunnel does not keep the process after the connection closed.
ProcessStops == (conn = "closed") ~> (proc = "down")

\* The stream of an owner that stopped closes.
StreamCloses == (owner = "stopped") ~> ~Live

\* A request that started ends, also when the owner does not read.
RequestEnds == (req = "open") ~> (req \in {"done", "failed"})

\* A request in the queue of a connection that takes no new stream gets
\* its error: it does not wait for the end of the tunnel.
RequestLeaves == (req = "queued" /\ conn /= "open") ~> (req /= "queued")
=============================================================================
