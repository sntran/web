---------------------------- MODULE Http2Credit ----------------------------
(* The flow control by credit of the response bodies on the shared HTTP/2  *)
(* connection of an origin: see Web.Dispatcher.HTTP.HTTP2 (the option      *)
(* `flow: :credit`), Web.Dispatcher.HTTP.Multiplex, and                    *)
(* Web.Dispatcher.HTTP.Exchange.                                           *)
(*                                                                          *)
(* The process of the connection owns the socket. It gives the DATA of     *)
(* each stream to the process of its request, which holds the bytes for a  *)
(* reader. The window of a stream goes back to the server only for bytes   *)
(* that the reader took: the request collects them, and sends a credit     *)
(* message to the connection when it has a step of them. The connection    *)
(* then sends a WINDOW_UPDATE frame for the stream. The padding of a DATA  *)
(* frame has no reader: its bytes go back when the frame comes. The window *)
(* of the connection goes back when the data comes: thus a request with a  *)
(* reader that does not read does not stop the other requests.             *)
(*                                                                          *)
(* A server can send more than the window of a stream. The client then     *)
(* stops the stream with an error (FLOW_CONTROL_ERROR), and the request    *)
(* does not get the data.                                                  *)
(*                                                                          *)
(* The client tells the server its windows one time, before its first      *)
(* request. Thus the server has the window of a stream from the start of   *)
(* the stream. The module starts when each stream has the header section   *)
(* of its response.                                                        *)
(*                                                                          *)
(* The module shows that a request holds no more bytes than the window of  *)
(* a stream, that the windows of the two ends agree, that the time limit   *)
(* of a request does not apply while the server waits for the reader, and  *)
(* that each reader that reads gets its body to the end, also when a       *)
(* different reader does not read.                                         *)
(*                                                                          *)
(* The model check uses small numbers. The conformance test,               *)
(* test/tla/http2_credit_conformance_test.exs, uses the numbers of the     *)
(* client, and compares each step of the real connection with this module. *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one *)
(* rule of the design.                                                     *)
EXTENDS Integers, Sequences

CONSTANTS
    Streams,     \* the streams
    Readers,     \* the streams with a reader that reads
    Window,      \* the window that the client gives for each stream
    ConnWindow,  \* the window that the client gives for the connection
    Step,        \* the smallest credit that a request sends
    Limit,       \* the bytes that a request holds while its time limit applies
    Body,        \* the bytes of each response body
    Padding,     \* the bytes of padding that the server can send
    Bug          \* "none", or the name of a rule to remove

\* The name of the connection in a WINDOW_UPDATE frame: the stream 0.
Connection == "connection"

VARIABLES
    server,     \* each stream for the server: "open" or "closed"
    left,       \* the server: the bytes of each body that it did not send
    peer,       \* the server: the window of each stream for its DATA
    peerConn,   \* the server: the window of the connection for its DATA
    pad,        \* the bytes of padding that the server did not send
    wire,       \* the frames of the client that the server did not read:
                \* WINDOW_UPDATE and RST_STREAM
    conn,       \* each stream for the connection: "open" or "closed"
    recv,       \* the connection: the window of each stream
    recvConn,   \* the connection: the window of the connection
    mail,       \* the messages of the requests that the connection did not
                \* handle: credit and cancel
    request,    \* each request: "open", "ended" (the end of the body came),
                \* "failed" (an error came), or "stopped" (a cancel)
    held,       \* the request: the bytes that it holds for the reader
    taken,      \* the request: the bytes that the reader took, and whose
                \* credit did not go
    got         \* the bytes that the reader has

vars == <<server, left, peer, peerConn, pad, wire, conn, recv, recvConn, mail,
          request, held, taken, got>>

Init ==
    /\ server = [s \in Streams |-> "open"]
    /\ left = [s \in Streams |-> Body]
    /\ peer = [s \in Streams |-> Window]
    /\ peerConn = ConnWindow
    /\ pad = Padding
    /\ wire = <<>>
    /\ conn = [s \in Streams |-> "open"]
    /\ recv = [s \in Streams |-> Window]
    /\ recvConn = ConnWindow
    /\ mail = <<>>
    /\ request = [s \in Streams |-> "open"]
    /\ held = [s \in Streams |-> 0]
    /\ taken = [s \in Streams |-> 0]
    /\ got = [s \in Streams |-> 0]

\* A frame of the client, or a message of a request.
Item(type, stream, size) == [type |-> type, stream |-> stream, size |-> size]

\* The connection has the stream.
Live(s) == conn[s] = "open"

Zero(f, s) == [f EXCEPT ![s] = 0]

\* The bytes of a DATA frame leave the window of the connection. The
\* client gives the window back when it is at half of its size or less.
Low(window) == window * 2 <= ConnWindow /\ Bug /= "connection_by_credit"

ConnLeft(size) == IF Low(recvConn - size) THEN ConnWindow ELSE recvConn - size

ConnBack(size) ==
    IF Low(recvConn - size)
    THEN <<Item("update", Connection, ConnWindow - (recvConn - size))>>
    ELSE <<>>

-----------------------------------------------------------------------------
\* The server

\* The server sends a DATA frame with d bytes of the body of a response and
\* p bytes of padding. The frame with the last byte of the body ends the
\* stream. The two leave the windows of the server. The connection counts
\* the two for its window, also for a stream that it does not have. It
\* gives the data to the request, and it gives the window of the padding
\* back at once.
ServerData(s, d, p) ==
    /\ server[s] = "open"
    /\ d >= 0 /\ p >= 0 /\ d + p >= 1
    /\ d <= left[s] /\ p <= pad
    /\ d + p <= peer[s] /\ d + p <= peerConn
    /\ LET fin == (d = left[s])
           back == CASE Bug = "arrival" -> d + p
                     [] Bug = "padding_kept" -> 0
                     [] OTHER -> p
       IN /\ left' = [left EXCEPT ![s] = @ - d]
          /\ pad' = pad - p
          /\ peerConn' = peerConn - (d + p)
          /\ recvConn' = ConnLeft(d + p)
          /\ server' = IF fin THEN [server EXCEPT ![s] = "closed"] ELSE server
          /\ peer' = IF fin THEN Zero(peer, s) ELSE [peer EXCEPT ![s] = @ - (d + p)]
          /\ IF Live(s)
             THEN /\ conn' = IF fin THEN [conn EXCEPT ![s] = "closed"] ELSE conn
                  /\ recv' = IF fin THEN Zero(recv, s)
                             ELSE [recv EXCEPT ![s] = @ - (d + p) + back]
                  /\ wire' = wire \o ConnBack(d + p) \o
                             (IF ~fin /\ back > 0 THEN <<Item("update", s, back)>> ELSE <<>>)
                  /\ IF request[s] = "open"
                     THEN /\ held' = [held EXCEPT ![s] = @ + d]
                          /\ request' = IF fin THEN [request EXCEPT ![s] = "ended"] ELSE request
                          /\ taken' = IF fin THEN Zero(taken, s) ELSE taken
                     ELSE UNCHANGED <<held, request, taken>>
             ELSE /\ wire' = wire \o ConnBack(d + p)
                  /\ UNCHANGED <<conn, recv, held, request, taken>>
    /\ UNCHANGED <<mail, got>>

\* The server does not obey the window of a stream: it sends d bytes, and
\* the window that the client has for the stream is smaller. The client
\* stops the stream with an error: RST_STREAM. The request does not get
\* the data. The bytes count for the window of the connection.
ServerOver(s, d) ==
    /\ server[s] = "open" /\ Live(s)
    /\ d >= 1 /\ d <= left[s]
    /\ d > recv[s] /\ d <= peerConn
    /\ left' = [left EXCEPT ![s] = @ - d]
    /\ peerConn' = peerConn - d
    /\ recvConn' = ConnLeft(d)
    /\ IF Bug = "over_window_accepted"
       THEN /\ recv' = [recv EXCEPT ![s] = @ - d]
            /\ wire' = wire \o ConnBack(d)
            /\ held' = IF request[s] = "open" THEN [held EXCEPT ![s] = @ + d] ELSE held
            /\ UNCHANGED <<conn, request, taken>>
       ELSE /\ conn' = [conn EXCEPT ![s] = "closed"]
            /\ recv' = Zero(recv, s)
            /\ wire' = wire \o ConnBack(d) \o <<Item("reset", s, 0)>>
            /\ request' = IF request[s] = "open"
                          THEN [request EXCEPT ![s] = "failed"]
                          ELSE request
            /\ taken' = Zero(taken, s)
            /\ UNCHANGED held
    /\ UNCHANGED <<server, peer, pad, mail, got>>

\* The server reads the next frame of the client.
ServerRead ==
    /\ wire /= <<>>
    /\ wire' = Tail(wire)
    /\ LET frame == Head(wire)
           s == frame.stream
       IN CASE frame.type = "update" /\ s = Connection ->
                 /\ peerConn' = peerConn + frame.size
                 /\ UNCHANGED <<server, peer>>
            [] frame.type = "update" /\ s /= Connection ->
                 /\ peer' = IF server[s] = "open"
                            THEN [peer EXCEPT ![s] = @ + frame.size]
                            ELSE peer
                 /\ UNCHANGED <<server, peerConn>>
            [] OTHER ->
                 /\ server' = [server EXCEPT ![s] = "closed"]
                 /\ peer' = Zero(peer, s)
                 /\ UNCHANGED peerConn
    /\ UNCHANGED <<left, pad, conn, recv, recvConn, mail, request, held, taken, got>>

-----------------------------------------------------------------------------
\* The process of the connection

\* The stream t gets n bytes of its window back: WINDOW_UPDATE.
Give(t, n) ==
    /\ recv' = [recv EXCEPT ![t] = @ + n]
    /\ IF Bug = "connection_by_credit"
       THEN /\ recvConn' = recvConn + n
            /\ wire' = wire \o <<Item("update", t, n), Item("update", Connection, n)>>
       ELSE /\ wire' = Append(wire, Item("update", t, n))
            /\ UNCHANGED recvConn
    /\ UNCHANGED conn

\* The connection handles the next message of a request. A credit of a
\* stream that it does not have has no effect. A cancel stops the stream:
\* RST_STREAM.
Take ==
    /\ mail /= <<>>
    /\ mail' = Tail(mail)
    /\ LET message == Head(mail)
           s == message.stream
       IN CASE message.type = "credit" /\ Live(s) ->
                 Give(s, message.size)
            [] message.type = "credit" /\ ~Live(s) ->
                 IF Bug = "stale_credit" /\ (\E t \in Streams : Live(t))
                 THEN \E t \in Streams : Live(t) /\ Give(t, message.size)
                 ELSE UNCHANGED <<wire, conn, recv, recvConn>>
            [] message.type = "cancel" /\ Live(s) ->
                 /\ conn' = [conn EXCEPT ![s] = "closed"]
                 /\ recv' = Zero(recv, s)
                 /\ wire' = Append(wire, Item("reset", s, 0))
                 /\ UNCHANGED recvConn
            [] OTHER ->
                 UNCHANGED <<wire, conn, recv, recvConn>>
    /\ UNCHANGED <<server, left, peer, peerConn, pad, request, held, taken, got>>

-----------------------------------------------------------------------------
\* The process of a request, and its reader

\* The reader takes n bytes. The request sends a credit message when the
\* bytes that the reader took are a step or more. After the end of the
\* body, the stream needs no credit.
Read(s, n) ==
    /\ s \in Readers
    /\ request[s] \in {"open", "ended"}
    /\ n >= 1 /\ n <= held[s]
    /\ held' = [held EXCEPT ![s] = @ - n]
    /\ got' = [got EXCEPT ![s] = @ + n]
    /\ LET sum == taken[s] + n
       IN CASE request[s] = "ended" ->
                 UNCHANGED <<taken, mail>>
            [] request[s] = "open" /\ sum < Step ->
                 /\ taken' = [taken EXCEPT ![s] = sum]
                 /\ UNCHANGED mail
            [] OTHER ->
                 /\ taken' = [taken EXCEPT ![s] = IF Bug = "credit_twice" THEN sum ELSE 0]
                 /\ mail' = IF Bug = "credit_lost"
                            THEN mail
                            ELSE Append(mail, Item("credit", s, sum))
    /\ UNCHANGED <<server, left, peer, peerConn, pad, wire, conn, recv, recvConn, request>>

\* The request stops: an abort, a cancel, or the end of its process. The
\* cancel comes to the connection after the credit messages of the request.
Cancel(s) ==
    /\ request[s] = "open"
    /\ request' = [request EXCEPT ![s] = "stopped"]
    /\ held' = Zero(held, s)
    /\ taken' = Zero(taken, s)
    /\ mail' = Append(mail, Item("cancel", s, 0))
    /\ UNCHANGED <<server, left, peer, peerConn, pad, wire, conn, recv, recvConn, got>>

\* No request waits for its body, and no frame or message is on its way:
\* nothing more must occur.
Done ==
    /\ wire = <<>> /\ mail = <<>>
    /\ \A s \in Streams : request[s] /= "open"
    /\ UNCHANGED vars

ServerSends(s) == \E d \in 0..Window, p \in 0..Padding : ServerData(s, d, p)
Reads(s) == \E n \in 1..Window : Read(s, n)

Next ==
    \/ \E s \in Streams : ServerSends(s) \/ Reads(s) \/ Cancel(s)
    \/ \E s \in Streams, d \in 1..Body : ServerOver(s, d)
    \/ ServerRead
    \/ Take
    \/ Done

\* The server sends the data that its windows permit, the two ends handle
\* the frames and the messages, and a reader that reads takes the bytes. A
\* cancel, and a server that does not obey a window, are not necessary.
Fairness ==
    /\ WF_vars(ServerRead)
    /\ WF_vars(Take)
    /\ \A s \in Streams : WF_vars(ServerSends(s))
    /\ \A s \in Readers : WF_vars(Reads(s))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

States == {"open", "closed"}

TypeOK ==
    /\ server \in [Streams -> States]
    /\ left \in [Streams -> 0..Body]
    /\ peer \in [Streams -> 0..(Window + Body)]
    /\ peerConn \in 0..(ConnWindow + Body * 2)
    /\ pad \in 0..Padding
    /\ \A i \in 1..Len(wire) :
          /\ wire[i].type \in {"update", "reset"}
          /\ wire[i].stream \in Streams \cup {Connection}
    /\ conn \in [Streams -> States]
    /\ recv \in [Streams -> (0 - Body)..(Window + Body)]
    /\ recvConn \in 0..(ConnWindow + Body * 2)
    /\ \A i \in 1..Len(mail) :
          /\ mail[i].type \in {"credit", "cancel"}
          /\ mail[i].stream \in Streams
    /\ request \in [Streams -> {"open", "ended", "failed", "stopped"}]
    /\ held \in [Streams -> 0..(Body * 2)]
    /\ taken \in [Streams -> 0..Body]
    /\ got \in [Streams -> 0..Body]

\* The bytes of the items of the type `type` for t in a sequence.
RECURSIVE Sum(_, _, _)
Sum(items, type, t) ==
    IF items = <<>>
    THEN 0
    ELSE (IF Head(items).type = type /\ Head(items).stream = t
          THEN Head(items).size
          ELSE 0) + Sum(Tail(items), type, t)

\* The memory limit: a request holds no more bytes than the window of a
\* stream.
HeldBounded == \A s \in Streams : held[s] <= Window

\* The window that the connection has for a stream, the bytes that the
\* request holds, and the bytes whose credit is on its way are the full
\* window together. Thus each byte goes back one time.
WindowAgrees ==
    \A s \in Streams :
        (Live(s) /\ request[s] = "open") =>
            recv[s] + held[s] + taken[s] + Sum(mail, "credit", s) = Window

\* The window of the server for a stream is the window of the connection
\* for it, less the WINDOW_UPDATE frames on their way. Thus a server that
\* obeys its window does not send more than the window of the client.
ServerWithinClient ==
    \A s \in Streams :
        (Live(s) /\ server[s] = "open") =>
            peer[s] + Sum(wire, "update", s) = recv[s]

\* The time limit of a request applies while the request waits for the
\* network: it holds less than its limit of bytes for the reader.
TimeLimit(s) ==
    request[s] = "open" /\ (held[s] < Limit \/ Bug = "time_limit_always")

\* The server cannot send on the stream, and no credit is on its way: the
\* server waits for the reader.
WaitsForReader(s) ==
    /\ request[s] = "open" /\ Live(s)
    /\ recv[s] = 0
    /\ Sum(mail, "credit", s) = 0

\* The time limit does not apply while the server waits for the reader.
NoTimeLimitAtReader == \A s \in Streams : WaitsForReader(s) => ~TimeLimit(s)

\* The reader has the full body, or the request stopped.
Finished(s) ==
    \/ request[s] \in {"failed", "stopped"}
    \/ request[s] = "ended" /\ got[s] = Body

\* Each reader that reads gets its body to the end, also when a different
\* reader does not read.
ReaderGetsBody == \A s \in Readers : <>Finished(s)
=============================================================================
