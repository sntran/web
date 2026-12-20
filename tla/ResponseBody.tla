---------------------------- MODULE ResponseBody ----------------------------
(* The body of a response of Web.Dispatcher.HTTP that the process of the  *)
(* request holds.                                                          *)
(*                                                                          *)
(* The process of the request, the holder, owns the socket of its           *)
(* connection. It reads the socket only while its buffer is below its       *)
(* limit: each read gives one chunk. This is the backpressure. It keeps     *)
(* the chunks in its buffer until a reader starts a stream read. Then it    *)
(* gives each chunk to the stream when the queue of the stream has space,   *)
(* and the chunk leaves the buffer. The stream monitors the holder, and     *)
(* the socket closes when the holder stops.                                 *)
(*                                                                          *)
(* A chunk is also a piece of the content decoder: the decoder gives a      *)
(* piece only while the buffer is below its limit.                          *)
(*                                                                          *)
(* A body that is complete 1 ms after its headers has no process: it is in  *)
(* the struct of the response, and this module does not apply to it.       *)
(*                                                                          *)
(* A reader can also read all the bytes (for example text/1): the holder   *)
(* gives the chunks of its buffer to the read, and each later chunk at      *)
(* once, thus the read has no backpressure. The process of the read can     *)
(* stop, for example because its owner stopped. The holder monitors it: it  *)
(* gets the stop before the next message of its socket (the socket gives    *)
(* one message at a time), and it closes the connection.                    *)
(*                                                                          *)
(* The module shows that the reader gets the full body or an error, also    *)
(* when the holder stops with no message, that a cancel closes the          *)
(* connection, and that the holder reads one chunk at most after the stop   *)
(* of the process of a read of all the bytes.                               *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    Chunks,   \* the number of chunks of the full body
    Limit,    \* the number of chunks that the buffer and the queue keep
    Bug       \* "none", or the name of a rule to remove

VARIABLES
    conn,       \* the connection: "open", "done", "failed", or "closed"
    holder,     \* "alive", "crashed", or "stopped"
    ended,      \* the end that the holder knows: "no", "done", or "error"
    produced,   \* the number of chunks that the holder read
    buffer,     \* the number of chunks in the buffer of the holder
    queue,      \* the number of chunks in the queue of the stream
    stream,     \* "none", "readable", "closed", "errored", or "cancelled"
    got,        \* the number of chunks that the reader has
    result,     \* the end that the reader got: "none", "done", or "error"
    taker,      \* the process of a read of all the bytes: "none", "reading",
                \* or "stopped"
    extra       \* the chunks that the holder read after that process stopped

vars == <<conn, holder, ended, produced, buffer, queue, stream, got, result, taker, extra>>

\* The variables of a read of all the bytes, for the actions that do not
\* change them.
takeVars == <<taker, extra>>

Init ==
    /\ conn = "open"
    /\ holder = "alive"
    /\ ended = "no"
    /\ produced = 0
    /\ buffer = 0
    /\ queue = 0
    /\ stream = "none"
    /\ got = 0
    /\ result = "none"
    /\ taker = "none"
    /\ extra = 0

\* The holder reads a chunk while its buffer is below its limit. This is the
\* backpressure. A read of all the bytes takes each chunk at once: the
\* buffer stays empty. After the stop of the process of that read, the
\* holder reads one chunk at most: the chunk of the message that came
\* before the stop. Then it gets the stop from its monitor. With the Bug
\* "taker_unwatched", the holder has no monitor, and reads to the end of
\* the body.
Read ==
    /\ conn = "open" /\ holder = "alive" /\ produced < Chunks
    /\ taker # "none" \/ buffer < Limit \/ Bug = "no_backpressure"
    /\ taker = "stopped" => (extra = 0 \/ Bug = "taker_unwatched")
    /\ produced' = produced + 1
    /\ IF taker = "none"
       THEN /\ buffer' = buffer + 1
            /\ UNCHANGED got
       ELSE /\ got' = got + 1
            /\ UNCHANGED buffer
    /\ extra' = IF taker = "stopped" THEN extra + 1 ELSE extra
    /\ UNCHANGED <<conn, holder, ended, queue, stream, result, taker>>

\* The holder read the full body.
ConnDone ==
    /\ conn = "open" /\ holder = "alive" /\ produced = Chunks
    /\ conn' = "done"
    /\ ended' = "done"
    /\ UNCHANGED <<holder, produced, buffer, queue, stream, got, result, takeVars>>

\* The connection fails, or the body cannot be decoded. The socket gives
\* the failure to the holder as a message.
ConnFail ==
    /\ conn = "open" /\ holder = "alive"
    /\ conn' = "failed"
    /\ ended' = IF Bug = "failure_ignored" THEN ended ELSE "error"
    /\ UNCHANGED <<holder, produced, buffer, queue, stream, got, result, takeVars>>

\* The holder stops with no message, for example because a different
\* process kills it. The socket closes with its owner.
HolderCrash ==
    /\ holder = "alive"
    /\ holder' = "crashed"
    /\ conn' = IF conn = "open" THEN "closed" ELSE conn
    /\ UNCHANGED <<ended, produced, buffer, queue, stream, got, result, takeVars>>

\* The reader starts a stream read: the stream exists from this time.
ReaderStart ==
    /\ stream = "none" /\ result = "none" /\ taker = "none"
    /\ stream' = "readable"
    /\ UNCHANGED <<conn, holder, ended, produced, buffer, queue, got, result, takeVars>>

\* The holder gives a chunk to the stream when the queue has space. The
\* chunk leaves the buffer: the holder can read one more.
HolderForward ==
    /\ holder = "alive" /\ stream = "readable" /\ buffer > 0 /\ queue < Limit
    /\ buffer' = buffer - 1
    /\ queue' = queue + 1
    /\ UNCHANGED <<conn, holder, ended, produced, stream, got, result, takeVars>>

\* At the end of the body, the holder closes the stream, and stops. A
\* stream that closes with chunks in its queue stays readable until a read
\* takes the last chunk.
HolderClose ==
    /\ holder = "alive" /\ stream = "readable" /\ buffer = 0
    /\ ended = "done" \/ (Bug = "close_on_failure" /\ ended = "error")
    /\ stream' = "closed"
    /\ holder' = "stopped"
    /\ UNCHANGED <<conn, ended, produced, buffer, queue, got, result, takeVars>>

\* A failure of the body puts the stream in the errored state.
HolderFail ==
    /\ Bug # "close_on_failure"
    /\ holder = "alive" /\ stream = "readable" /\ ended = "error"
    /\ stream' = "errored"
    /\ queue' = 0
    /\ holder' = "stopped"
    /\ UNCHANGED <<conn, ended, produced, buffer, got, result, takeVars>>

\* The stream monitors the holder. A holder that stops before the end of
\* the stream puts the stream in the errored state.
StreamSeesHolderCrash ==
    /\ Bug # "no_source_watch"
    /\ holder = "crashed" /\ stream = "readable"
    /\ stream' = "errored"
    /\ queue' = 0
    /\ UNCHANGED <<conn, holder, ended, produced, buffer, got, result, takeVars>>

\* The reader takes a chunk from the queue.
ReaderRead ==
    /\ result = "none" /\ stream \in {"readable", "closed"} /\ queue > 0
    /\ got' = got + 1
    /\ queue' = queue - 1
    /\ UNCHANGED <<conn, holder, ended, produced, buffer, stream, result, takeVars>>

\* The reader gets the end of the stream.
ReaderEnd ==
    /\ result = "none" /\ queue = 0 /\ stream \in {"closed", "errored"}
    /\ result' = IF stream = "closed" THEN "done" ELSE "error"
    /\ UNCHANGED <<conn, holder, ended, produced, buffer, queue, stream, got, takeVars>>

\* The reader stops. The stream is cancelled.
ReaderStop ==
    /\ result = "none" /\ stream = "readable"
    /\ stream' = "cancelled"
    /\ queue' = 0
    /\ result' = "error"
    /\ UNCHANGED <<conn, holder, ended, produced, buffer, got, takeVars>>

\* The cancel callback of the stream stops the holder, and the holder
\* closes the connection.
CancelStopsHolder ==
    /\ Bug # "cancel_ignored"
    /\ stream = "cancelled" /\ holder = "alive"
    /\ holder' = "stopped"
    /\ conn' = IF conn = "open" THEN "closed" ELSE conn
    /\ UNCHANGED <<ended, produced, buffer, queue, stream, got, result, takeVars>>

-----------------------------------------------------------------------------
\* A read of all the bytes

\* The reader starts a read of all the bytes, in a process of its own. The
\* holder gives the chunks of its buffer to the read.
TakeStart ==
    /\ stream = "none" /\ result = "none" /\ taker = "none" /\ holder = "alive"
    /\ taker' = "reading"
    /\ got' = got + buffer
    /\ buffer' = 0
    /\ UNCHANGED <<conn, holder, ended, produced, queue, stream, result, extra>>

\* At the end of the body, the holder gives the bytes, or the error, to the
\* read, and stops.
TakeEnd ==
    /\ taker = "reading" /\ holder = "alive" /\ ended # "no"
    /\ result' = IF ended = "done" THEN "done" ELSE "error"
    /\ holder' = "stopped"
    /\ UNCHANGED <<conn, ended, produced, buffer, queue, stream, got, takeVars>>

\* The read monitors the holder: a holder that stops with no message gives
\* an error to the read.
TakerSeesHolderCrash ==
    /\ taker = "reading" /\ holder = "crashed" /\ result = "none"
    /\ result' = "error"
    /\ UNCHANGED <<conn, holder, ended, produced, buffer, queue, stream, got, takeVars>>

\* The process of the read stops, for example because its owner stopped.
TakerStop ==
    /\ taker = "reading" /\ result = "none"
    /\ taker' = "stopped"
    /\ result' = "error"
    /\ UNCHANGED <<conn, holder, ended, produced, buffer, queue, stream, got, extra>>

\* The holder monitors the process of the read. It gets the stop, closes
\* the connection, and stops.
HolderSeesTakerStop ==
    /\ Bug # "taker_unwatched"
    /\ taker = "stopped" /\ holder = "alive"
    /\ holder' = "stopped"
    /\ conn' = IF conn = "open" THEN "closed" ELSE conn
    /\ UNCHANGED <<ended, produced, buffer, queue, stream, got, result, takeVars>>

Next ==
    \/ Read \/ ConnDone \/ ConnFail \/ HolderCrash
    \/ ReaderStart \/ HolderForward \/ HolderClose
    \/ HolderFail \/ StreamSeesHolderCrash \/ CancelStopsHolder
    \/ ReaderRead \/ ReaderEnd \/ ReaderStop
    \/ TakeStart \/ TakeEnd \/ TakerSeesHolderCrash \/ TakerStop \/ HolderSeesTakerStop
    \/ UNCHANGED vars

\* The connection makes progress, the holder and the stream act, and the
\* reader starts a read and continues to read. The reader does not have to
\* stop.
Fairness ==
    /\ WF_vars(Read \/ ConnDone)
    /\ WF_vars(HolderForward \/ HolderClose \/ HolderFail)
    /\ WF_vars(StreamSeesHolderCrash)
    /\ WF_vars(CancelStopsHolder)
    /\ WF_vars(ReaderStart)
    /\ WF_vars(ReaderRead \/ ReaderEnd)
    /\ WF_vars(TakeEnd) /\ WF_vars(TakerSeesHolderCrash) /\ WF_vars(HolderSeesTakerStop)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ conn \in {"open", "done", "failed", "closed"}
    /\ holder \in {"alive", "crashed", "stopped"}
    /\ ended \in {"no", "done", "error"}
    /\ produced \in 0..Chunks
    /\ buffer \in 0..Chunks
    /\ queue \in 0..Chunks
    /\ stream \in {"none", "readable", "closed", "errored", "cancelled"}
    /\ got \in 0..Chunks
    /\ result \in {"none", "done", "error"}
    /\ taker \in {"none", "reading", "stopped"}
    /\ extra \in 0..Chunks

\* The holder does not keep more chunks than its limit.
BufferBounded == buffer <= Limit

\* The queue does not have more chunks than its limit.
QueueBounded == queue <= Limit

\* The reader does not get more chunks than the holder read.
NoExtraChunk == got + queue + buffer <= produced

\* When the reader gets the end of the body, it has all the chunks. A body
\* that is not complete gives an error.
FullBodyOrError == result = "done" => got = Chunks

\* The reader gets an end: the end of the body, or an error.
ReaderGetsAnEnd == <>(result # "none")

\* After a cancel, the connection closes: it does not stay.
CancelClosesConnection == (stream = "cancelled") ~> (conn # "open")

\* After the stop of the process of a read of all the bytes, the holder
\* reads one chunk at most: it does not read the body for a reader that
\* stopped. A read of all the bytes has no backpressure to stop it.
TakerStopEndsReads == extra <= 1
=============================================================================
