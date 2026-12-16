---------------------------- MODULE StreamTransfer ----------------------------
(* The transfer of a stream: Web.Internal.StreamTransfer, and "Transferred  *)
(* streams" in Web.Stream.                                                  *)
(*                                                                          *)
(* A transfer makes a new stream process (n) for the original stream (o).   *)
(* The new stream holds the lock of the original stream, and sends its      *)
(* requests to it directly. The messages between two processes come in the *)
(* sequence in which they were sent, and the monitor message of a stop      *)
(* comes after them.                                                        *)
(*                                                                          *)
(* Kind = "readable": the new readable stream has the high water mark 0. It *)
(* has one read of the original stream on its way, or it holds one answer  *)
(* of a read. The reader of the new stream reads (a pull) and cancels. The  *)
(* source of the original stream enqueues the chunks 1..Chunks in their     *)
(* sequence, and one chunk that the clone refuses (Bad), closes, and        *)
(* errors.                                                                  *)
(*                                                                          *)
(* Kind = "writable": the new writable stream has the high water mark 1.    *)
(* Each write asks the original stream if it is ready, and then sends the   *)
(* chunk with no wait. The close and the abort go after the writes. The     *)
(* writer writes the chunks 1..Chunks and Bad, closes, and aborts. The sink *)
(* of the original stream completes the writes, and the original stream    *)
(* can error.                                                               *)
(*                                                                          *)
(* For the two kinds, each process can stop at each time. The original     *)
(* stream releases the lock of a new stream that stopped.                  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    Kind,    \* "readable" or "writable"
    Chunks,  \* the number of chunks that the clone accepts
    OHWM,    \* the high water mark of the original writable stream
    Bug      \* "none", or the name of a rule to remove

\* The values of a chunk: 1..Chunks, and Bad.
Bad == 0
Values == 0..Chunks
\* The answers of a read, and the value of a variable with no chunk.
Nil == Chunks + 1
Done == Chunks + 2
Err == Chunks + 3
Gone == Chunks + 4
\* The requests of a new writable stream to the original stream, after the
\* chunks: the request `ready`, the close, and the abort with the reason
\* of the writer, with the DataCloneError, and the abort that the new
\* stream sends when it stops.
Ready == Chunks + 1
CloseMsg == Chunks + 2
AbortMsg == Chunks + 3
CloneMsg == Chunks + 4
StopMsg == Chunks + 5

VARIABLES
    \* The two kinds
    o_up,       \* TRUE while the original stream process runs
    n_up,       \* TRUE while the new stream process runs
    down_seen,  \* TRUE after the new stream got the monitor message of o
    locked,     \* TRUE while the original stream is locked
    left,       \* the next chunk of the source or of the writer
    bad_used,   \* TRUE after the source or the writer used Bad
    oq,         \* the chunks in the queue of the original stream
    n_why,      \* why the new stream ended: "none", "done", "error",
                \* "clone", "gone", "cancel", "abort", or "closed"
    \* Kind = "readable"
    o_state,    \* "readable", "closing" (a close with chunks), "closed",
                \* or "errored"
    o_cancel,   \* the cancel that the original stream got: "none",
                \* "cancel", or "clone"
    read,       \* TRUE while a read of n is on its way to o, or waits there
    reply,      \* the answer of o on its way to n, or Nil
    held,       \* the chunk that n holds, or Nil
    pulling,    \* TRUE while the reader of n waits for a chunk
    got,        \* the chunks that the reader of n got
    cancel_msg, \* the cancel on its way to o: "none", "cancel", or "clone"
    \* Kind = "writable"
    nq,         \* the chunks of the writer that n did not send
    n_state,    \* "writable", "erroring", "closed", or "errored"
    n_close,    \* TRUE after the close of the writer
    active,     \* TRUE while the write of n waits for the answer `ready`
    to_o,       \* the requests of n on their way to o
    from_o,     \* the answers of o on their way to n: "ok" and "no" (for
                \* `ready`), "ack" (a write is complete), and "error"
    writes,     \* the writes that n sent and that o did not complete
    abort_st,   \* the abort of o: "none", "pending" (after the writes), or
                \* "sent"
    abort_why,  \* the reason of the abort that waits: "abort" or "clone"
    w_state,    \* the original writable stream: "writable", "closing",
                \* "closed", or "errored"
    o_why,      \* why o ended: "none", "abort", "clone", "stop", "error",
                \* or "close"
    sink_got,   \* the chunks that the sink of o got
    lost        \* TRUE after an abort of a live n rejected a write that n
                \* sent

common == <<o_up, n_up, down_seen, locked, left, bad_used, oq, n_why>>
rvars == <<o_state, o_cancel, read, reply, held, pulling, got, cancel_msg>>
wvars == <<nq, n_state, n_close, active, to_o, from_o, writes, abort_st, abort_why,
           w_state, o_why, sink_got, lost>>
vars == <<common, rvars, wvars>>

Init ==
    /\ o_up = TRUE /\ n_up = TRUE /\ down_seen = FALSE /\ locked = TRUE
    /\ left = 1 /\ bad_used = FALSE /\ oq = <<>> /\ n_why = "none"
    \* The transfer starts the first read.
    /\ o_state = "readable" /\ o_cancel = "none" /\ read = (Kind = "readable")
    /\ reply = Nil /\ held = Nil /\ pulling = FALSE /\ got = <<>>
    /\ cancel_msg = "none"
    /\ nq = <<>> /\ n_state = "writable" /\ n_close = FALSE /\ active = FALSE
    /\ to_o = <<>> /\ from_o = <<>> /\ writes = 0
    /\ abort_st = "none" /\ abort_why = "abort" /\ w_state = "writable"
    /\ o_why = "none" /\ sink_got = <<>> /\ lost = FALSE

-----------------------------------------------------------------------------
\* The two kinds: the stops

\* The original stream process stops, for example with a failure.
OStops ==
    /\ o_up
    /\ o_up' = FALSE
    /\ UNCHANGED <<n_up, down_seen, locked, left, bad_used, oq, n_why, rvars, wvars>>

\* The new stream process stops: its holder stopped. A new writable stream
\* sends the abort that waits for the writes.
NStops ==
    /\ n_up
    /\ n_up' = FALSE
    /\ IF Kind = "writable" /\ abort_st = "pending"
          THEN to_o' = Append(to_o, StopMsg) /\ abort_st' = "sent"
          ELSE UNCHANGED <<to_o, abort_st>>
    /\ UNCHANGED <<o_up, down_seen, locked, left, bad_used, oq, n_why, rvars>>
    /\ UNCHANGED <<nq, n_state, n_close, active, from_o, writes, abort_why, w_state,
                   o_why, sink_got, lost>>

\* The original stream gets the monitor message of the new stream, and
\* releases its lock.
OReleases ==
    /\ o_up /\ ~n_up /\ locked /\ Bug # "keep_lock"
    /\ locked' = FALSE
    /\ UNCHANGED <<o_up, n_up, down_seen, left, bad_used, oq, n_why, rvars, wvars>>

-----------------------------------------------------------------------------
\* Kind = "readable": the source and the original stream

Enqueue ==
    /\ Kind = "readable" /\ o_up /\ o_state = "readable" /\ left <= Chunks
    /\ oq' = Append(oq, left) /\ left' = left + 1
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, bad_used, n_why, rvars, wvars>>

EnqueueBad ==
    /\ Kind = "readable" /\ o_up /\ o_state = "readable" /\ ~bad_used
    /\ oq' = Append(oq, Bad) /\ bad_used' = TRUE
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, n_why, rvars, wvars>>

\* The close of the source. The stream closes when its queue is empty.
SourceClose ==
    /\ Kind = "readable" /\ o_up /\ o_state = "readable"
    /\ o_state' = IF oq = <<>> THEN "closed" ELSE "closing"
    /\ UNCHANGED <<common, o_cancel, read, reply, held, pulling, got, cancel_msg, wvars>>

\* An error of the source discards the chunks of the queue.
SourceError ==
    /\ Kind = "readable" /\ o_up /\ o_state \in {"readable", "closing"}
    /\ o_state' = "errored" /\ oq' = <<>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, n_why>>
    /\ UNCHANGED <<o_cancel, read, reply, held, pulling, got, cancel_msg, wvars>>

\* The original stream answers the read: a chunk of its queue, or its end.
OAnswer ==
    /\ Kind = "readable" /\ o_up /\ read
    /\ oq # <<>> \/ o_state \in {"closed", "errored"}
    /\ read' = FALSE
    /\ IF oq # <<>>
          THEN /\ reply' = Head(oq) /\ oq' = Tail(oq)
               /\ o_state' = IF o_state = "closing" /\ Len(oq) = 1 THEN "closed" ELSE o_state
          ELSE /\ reply' = IF o_state = "closed" THEN Done ELSE Err
               /\ UNCHANGED <<oq, o_state>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, n_why>>
    /\ UNCHANGED <<o_cancel, held, pulling, got, cancel_msg, wvars>>

\* The original stream gets the cancel of the new stream. A read that waits
\* gets the end.
OTakeCancel ==
    /\ Kind = "readable" /\ o_up /\ cancel_msg # "none"
    /\ cancel_msg' = "none"
    /\ IF o_state \in {"readable", "closing"}
          THEN /\ o_state' = "closed" /\ oq' = <<>> /\ o_cancel' = cancel_msg
               /\ IF read THEN read' = FALSE /\ reply' = Done ELSE UNCHANGED <<read, reply>>
          ELSE UNCHANGED <<o_state, oq, o_cancel, read, reply>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, n_why>>
    /\ UNCHANGED <<held, pulling, got, wvars>>

-----------------------------------------------------------------------------
\* Kind = "readable": the new stream

\* The next read of the original stream. After the stop of the original
\* stream, the answer is Gone at once.
ReadAhead ==
    IF down_seen THEN read' = FALSE /\ reply' = Gone ELSE read' = TRUE /\ reply' = Nil

\* The new stream gives the chunk v to its reader, or errors with the
\* DataCloneError and cancels the original stream with it.
Deliver(v) ==
    /\ pulling' = FALSE /\ held' = Nil
    /\ IF v = Bad /\ Bug # "no_clone_check"
          THEN /\ n_why' = "clone" /\ UNCHANGED got
               /\ cancel_msg' = IF Bug = "bad_chunk_no_cancel" THEN cancel_msg ELSE "clone"
               /\ read' = FALSE /\ reply' = Nil
          ELSE /\ got' = Append(got, v) /\ UNCHANGED <<n_why, cancel_msg>>
               /\ ReadAhead

\* The reader reads: a pull of the new stream takes the chunk that it holds,
\* or waits for the answer of the read.
Pull ==
    /\ Kind = "readable" /\ n_up /\ n_why = "none" /\ ~pulling
    /\ IF held # Nil
          THEN Deliver(held)
          ELSE pulling' = TRUE /\ UNCHANGED <<held, got, n_why, cancel_msg, read, reply>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, oq, o_state, o_cancel, wvars>>

\* The new stream gets the answer of the read. A chunk waits for a pull. The
\* end does not wait.
TakeReply ==
    /\ Kind = "readable" /\ n_up /\ reply # Nil
    /\ CASE n_why # "none" ->
              reply' = Nil /\ UNCHANGED <<held, pulling, got, n_why, cancel_msg, read>>
         [] reply \in Values /\ ~pulling ->
              /\ held' = reply
              /\ IF Bug = "read_ahead_always" THEN ReadAhead ELSE reply' = Nil /\ UNCHANGED read
              /\ UNCHANGED <<pulling, got, n_why, cancel_msg>>
         [] reply \in Values ->
              Deliver(reply)
         [] OTHER ->
              /\ reply' = Nil /\ pulling' = FALSE
              /\ n_why' = CASE reply = Done -> "done" [] reply = Err -> "error" [] OTHER -> "gone"
              /\ UNCHANGED <<held, got, cancel_msg, read>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, oq, o_state, o_cancel, wvars>>

\* The reader cancels the new stream. The cancel goes to the original stream,
\* and the new stream does not wait for it.
Cancel ==
    /\ Kind = "readable" /\ n_up /\ n_why = "none"
    /\ n_why' = "cancel" /\ pulling' = FALSE /\ held' = Nil
    /\ cancel_msg' = IF Bug = "cancel_lost" THEN cancel_msg ELSE "cancel"
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, oq>>
    /\ UNCHANGED <<o_state, o_cancel, read, reply, got, wvars>>

\* The monitor message of the original stream comes after its answers. A
\* read that waits gets Gone.
TakeDownR ==
    /\ Kind = "readable" /\ n_up /\ ~o_up /\ ~down_seen /\ reply = Nil
    /\ down_seen' = TRUE
    /\ IF read /\ Bug # "down_ignored"
          THEN read' = FALSE /\ reply' = Gone
          ELSE UNCHANGED <<read, reply>>
    /\ UNCHANGED <<o_up, n_up, locked, left, bad_used, oq, n_why>>
    /\ UNCHANGED <<o_state, o_cancel, held, pulling, got, cancel_msg, wvars>>

-----------------------------------------------------------------------------
\* Kind = "writable": the writer and the new stream

\* The variables of the writable kind that most steps keep.
wkeep == <<n_close, from_o, w_state, o_why, sink_got, lost>>

Write ==
    /\ Kind = "writable" /\ n_up /\ n_state = "writable" /\ ~n_close /\ left <= Chunks
    /\ nq' = Append(nq, left) /\ left' = left + 1
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, bad_used, oq, n_why, rvars>>
    /\ UNCHANGED <<n_state, active, to_o, writes, abort_st, abort_why, wkeep>>

WriteBad ==
    /\ Kind = "writable" /\ n_up /\ n_state = "writable" /\ ~n_close /\ ~bad_used
    /\ nq' = Append(nq, Bad) /\ bad_used' = TRUE
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, oq, n_why, rvars>>
    /\ UNCHANGED <<n_state, active, to_o, writes, abort_st, abort_why, wkeep>>

WriterClose ==
    /\ Kind = "writable" /\ n_up /\ n_state = "writable" /\ ~n_close
    /\ n_close' = TRUE
    /\ UNCHANGED <<common, rvars>>
    /\ UNCHANGED <<nq, n_state, active, to_o, from_o, writes, abort_st, abort_why,
                   w_state, o_why, sink_got, lost>>

\* The abort of the original stream, after the `w` writes that n sent, and
\* only one time. `msgs` has the requests of the step before the abort.
AbortOriginal(why, msgs, w) ==
    CASE abort_st # "none" ->
           to_o' = msgs /\ UNCHANGED <<abort_st, abort_why>>
      [] w = 0 \/ Bug = "abort_at_once" ->
           /\ to_o' = Append(msgs, IF why = "clone" THEN CloneMsg ELSE AbortMsg)
           /\ abort_st' = "sent" /\ UNCHANGED abort_why
      [] OTHER ->
           to_o' = msgs /\ abort_st' = "pending" /\ abort_why' = why

\* The writer aborts. The write that waits for `ready` completes first: the
\* stream is "erroring". The chunks that n did not send are discarded.
WriterAbort ==
    /\ Kind = "writable" /\ n_up /\ n_state = "writable"
    /\ n_why' = "abort" /\ nq' = IF active THEN <<Head(nq)>> ELSE <<>>
    /\ IF active
          THEN n_state' = "erroring" /\ UNCHANGED <<to_o, abort_st, abort_why>>
          ELSE n_state' = "errored" /\ AbortOriginal("abort", to_o, writes)
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, oq, rvars>>
    /\ UNCHANGED <<active, writes, wkeep>>

\* The next write asks the original stream if it is ready.
StartWrite ==
    /\ Kind = "writable" /\ n_up /\ n_state = "writable" /\ ~active /\ nq # <<>>
    /\ Bug # "no_ready"
    /\ active' = TRUE /\ to_o' = Append(to_o, Ready)
    /\ UNCHANGED <<common, rvars>>
    /\ UNCHANGED <<nq, n_state, writes, abort_st, abort_why, wkeep>>

\* With no request `ready`: the write sends the chunk at once.
SendNoReady ==
    /\ Kind = "writable" /\ n_up /\ n_state = "writable" /\ ~active /\ nq # <<>>
    /\ Bug = "no_ready" /\ Head(nq) # Bad
    /\ nq' = Tail(nq) /\ to_o' = Append(to_o, Head(nq)) /\ writes' = writes + 1
    /\ UNCHANGED <<common, rvars>>
    /\ UNCHANGED <<n_state, active, abort_st, abort_why, wkeep>>

\* The end of an erroring stream: an abort of the writer aborts the
\* original stream. An error of the original stream needs no abort.
FinishErroring(msgs, w) ==
    IF n_state = "erroring"
       THEN /\ n_state' = "errored"
            /\ IF n_why = "abort" THEN AbortOriginal("abort", msgs, w)
                                  ELSE to_o' = msgs /\ UNCHANGED <<abort_st, abort_why>>
       ELSE to_o' = msgs /\ UNCHANGED <<n_state, abort_st, abort_why>>

\* The answer `ready`: the write sends a clone of the chunk, and is complete.
\* A chunk that the clone refuses errors the new stream, and aborts the
\* original stream with the DataCloneError. An original stream that is not
\* writable gets no chunk.
TakeReady ==
    /\ Kind = "writable" /\ n_up /\ from_o # <<>> /\ Head(from_o) \in {"ok", "no"}
    /\ from_o' = Tail(from_o) /\ active' = FALSE /\ nq' = Tail(nq)
    /\ CASE Head(from_o) = "ok" /\ Head(nq) = Bad ->
              /\ n_state' = "errored"
              /\ n_why' = IF n_why = "none" THEN "clone" ELSE n_why
              /\ IF Bug = "bad_chunk_no_abort"
                    THEN UNCHANGED <<to_o, abort_st, abort_why>>
                    ELSE AbortOriginal("clone", to_o, writes)
              /\ UNCHANGED writes
         [] Head(from_o) = "ok" ->
              /\ writes' = writes + 1 /\ UNCHANGED n_why
              /\ FinishErroring(Append(to_o, Head(nq)), writes + 1)
         [] OTHER ->
              /\ UNCHANGED <<writes, n_why>>
              /\ FinishErroring(to_o, writes)
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, oq, rvars>>
    /\ UNCHANGED <<n_close, w_state, o_why, sink_got, lost>>

\* The close goes to the original stream after the writes, and the new
\* stream does not wait for it.
Flush ==
    /\ Kind = "writable" /\ n_up /\ n_state = "writable" /\ n_close /\ ~active
    /\ nq = <<>> \/ Bug = "close_at_once"
    /\ n_state' = "closed" /\ n_why' = "closed" /\ nq' = <<>>
    /\ to_o' = Append(to_o, CloseMsg)
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, oq, rvars>>
    /\ UNCHANGED <<active, writes, abort_st, abort_why, wkeep>>

\* The answer of a write of the original stream. The abort that waits goes
\* after the last one.
TakeAck ==
    /\ Kind = "writable" /\ n_up /\ from_o # <<>> /\ Head(from_o) = "ack"
    /\ from_o' = Tail(from_o) /\ writes' = writes - 1
    /\ IF writes = 1 /\ abort_st = "pending" /\ Bug # "pending_abort_lost"
          THEN /\ to_o' = Append(to_o, IF abort_why = "clone" THEN CloneMsg ELSE AbortMsg)
               /\ abort_st' = "sent"
          ELSE UNCHANGED <<to_o, abort_st>>
    /\ UNCHANGED <<common, rvars>>
    /\ UNCHANGED <<nq, n_state, n_close, active, abort_why, w_state, o_why, sink_got, lost>>

\* The error of the original stream (the answer of `wait_closed`) errors the
\* new stream. A write that waits for `ready` completes first.
TakeError ==
    /\ Kind = "writable" /\ n_up /\ from_o # <<>> /\ Head(from_o) = "error"
    /\ from_o' = Tail(from_o)
    /\ IF n_state = "writable" /\ Bug # "ignore_error"
          THEN /\ n_state' = IF active THEN "erroring" ELSE "errored"
               /\ n_why' = "error" /\ nq' = IF active THEN <<Head(nq)>> ELSE <<>>
          ELSE UNCHANGED <<n_state, n_why, nq>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, oq, rvars>>
    /\ UNCHANGED <<n_close, active, to_o, writes, abort_st, abort_why, w_state, o_why,
                   sink_got, lost>>

\* The monitor message of the original stream comes after its answers: the
\* new stream errors, and the write that waits for `ready` completes.
TakeDownW ==
    /\ Kind = "writable" /\ n_up /\ ~o_up /\ ~down_seen /\ from_o = <<>>
    /\ down_seen' = TRUE
    /\ IF Bug = "down_ignored"
          THEN UNCHANGED <<n_state, n_why, nq, active>>
          ELSE /\ active' = FALSE /\ nq' = <<>>
               /\ n_state' = IF n_state \in {"writable", "erroring"} THEN "errored" ELSE n_state
               /\ n_why' = IF n_state = "writable" THEN "gone" ELSE n_why
    /\ UNCHANGED <<o_up, n_up, locked, left, bad_used, oq, rvars>>
    /\ UNCHANGED <<n_close, to_o, from_o, writes, abort_st, abort_why, w_state, o_why,
                   sink_got, lost>>

-----------------------------------------------------------------------------
\* Kind = "writable": the original stream and its sink

\* The original stream takes the next request of the new stream. A request
\* `ready` waits while the queue is full. A write to an original stream
\* that is not writable rejects at once.
OTake ==
    /\ Kind = "writable" /\ o_up /\ to_o # <<>>
    /\ LET m == Head(to_o) IN
       CASE m \in Values ->
              /\ IF w_state = "writable"
                    THEN oq' = Append(oq, m) /\ UNCHANGED from_o
                    ELSE from_o' = Append(from_o, "ack") /\ UNCHANGED oq
              /\ UNCHANGED <<w_state, o_why, lost>>
         [] m = Ready ->
              /\ w_state # "writable" \/ Len(oq) < OHWM
              /\ from_o' = Append(from_o, IF w_state = "writable" THEN "ok" ELSE "no")
              /\ UNCHANGED <<oq, w_state, o_why, lost>>
         [] m = CloseMsg ->
              /\ IF w_state = "writable"
                    THEN /\ w_state' = IF oq = <<>> THEN "closed" ELSE "closing"
                         /\ o_why' = IF oq = <<>> THEN "close" ELSE o_why
                    ELSE UNCHANGED <<w_state, o_why>>
              /\ UNCHANGED <<oq, from_o, lost>>
         [] OTHER ->
              IF w_state \in {"writable", "closing"}
                 THEN /\ w_state' = "errored"
                      /\ o_why' = CASE m = CloneMsg -> "clone" [] m = StopMsg -> "stop"
                                    [] OTHER -> "abort"
                      /\ lost' = (lost \/ (oq # <<>> /\ m # StopMsg))
                      /\ from_o' = from_o \o [i \in 1..Len(oq) |-> "ack"] \o <<"error">>
                      /\ oq' = <<>>
                 ELSE UNCHANGED <<w_state, o_why, lost, from_o, oq>>
    /\ to_o' = Tail(to_o)
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, n_why, rvars>>
    /\ UNCHANGED <<nq, n_state, n_close, active, writes, abort_st, abort_why, sink_got>>

\* The sink completes the first write of the queue. A close completes after
\* the writes.
SinkWrite ==
    /\ Kind = "writable" /\ o_up /\ w_state \in {"writable", "closing"} /\ oq # <<>>
    /\ sink_got' = Append(sink_got, Head(oq)) /\ oq' = Tail(oq)
    /\ from_o' = Append(from_o, "ack")
    /\ IF w_state = "closing" /\ Len(oq) = 1
          THEN w_state' = "closed" /\ o_why' = "close"
          ELSE UNCHANGED <<w_state, o_why>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, n_why, rvars>>
    /\ UNCHANGED <<nq, n_state, n_close, active, to_o, writes, abort_st, abort_why, lost>>

\* The controller of the sink errors the original stream. The writes of the
\* queue reject.
SinkError ==
    /\ Kind = "writable" /\ o_up /\ w_state \in {"writable", "closing"}
    /\ w_state' = "errored" /\ o_why' = "error"
    /\ from_o' = from_o \o [i \in 1..Len(oq) |-> "ack"] \o <<"error">>
    /\ oq' = <<>>
    /\ UNCHANGED <<o_up, n_up, down_seen, locked, left, bad_used, n_why, rvars>>
    /\ UNCHANGED <<nq, n_state, n_close, active, to_o, writes, abort_st, abort_why,
                   sink_got, lost>>

-----------------------------------------------------------------------------

\* The steps of the processes, with no operation of a user.
Internal ==
    \/ OReleases \/ OAnswer \/ OTakeCancel \/ TakeReply \/ TakeDownR
    \/ StartWrite \/ SendNoReady \/ TakeReady \/ Flush \/ TakeAck \/ TakeError
    \/ TakeDownW \/ OTake \/ SinkWrite

\* The operations of the users of the streams, and the stops.
External ==
    \/ OStops \/ NStops
    \/ Enqueue \/ EnqueueBad \/ SourceClose \/ SourceError \/ Pull \/ Cancel
    \/ Write \/ WriteBad \/ WriterClose \/ WriterAbort \/ SinkError

Next == Internal \/ External \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(OReleases) /\ WF_vars(OAnswer) /\ WF_vars(OTakeCancel)
    /\ WF_vars(TakeReply) /\ WF_vars(TakeDownR)
    /\ WF_vars(StartWrite) /\ WF_vars(SendNoReady) /\ WF_vars(TakeReady)
    /\ WF_vars(Flush) /\ WF_vars(TakeAck) /\ WF_vars(TakeError)
    /\ WF_vars(TakeDownW) /\ WF_vars(OTake) /\ WF_vars(SinkWrite)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ o_up \in BOOLEAN /\ n_up \in BOOLEAN /\ down_seen \in BOOLEAN
    /\ locked \in BOOLEAN /\ left \in 1..(Chunks + 1) /\ bad_used \in BOOLEAN
    /\ n_why \in {"none", "done", "error", "clone", "gone", "cancel", "abort", "closed"}
    /\ o_state \in {"readable", "closing", "closed", "errored"}
    /\ o_cancel \in {"none", "cancel", "clone"} /\ read \in BOOLEAN
    /\ reply \in Values \cup {Nil, Done, Err, Gone} /\ held \in Values \cup {Nil}
    /\ pulling \in BOOLEAN /\ cancel_msg \in {"none", "cancel", "clone"}
    /\ n_state \in {"writable", "erroring", "closed", "errored"}
    /\ n_close \in BOOLEAN /\ active \in BOOLEAN /\ writes \in Nat
    /\ abort_st \in {"none", "pending", "sent"} /\ abort_why \in {"abort", "clone"}
    /\ w_state \in {"writable", "closing", "closed", "errored"}
    /\ o_why \in {"none", "abort", "clone", "stop", "error", "close"}
    /\ lost \in BOOLEAN

\* Readable: the reader gets the chunks of the source one time, in their
\* sequence, with no chunk left out, and never Bad.
ChunksInOrder == \A i \in 1..Len(got) : got[i] = i

\* Readable: the new stream holds one chunk at most, and then it does not
\* read: the original stream keeps the next chunks.
OneAhead == held # Nil => (~read /\ reply = Nil)

\* Readable: the new stream closes after the reader got each chunk of the
\* source.
AllBeforeClose == n_why = "done" => Len(got) = left - 1

\* Writable: the sink gets the chunks of the writer one time, in their
\* sequence, and never Bad.
WritesInOrder == \A i \in 1..Len(sink_got) : sink_got[i] = i

\* Writable: the new stream writes only to an original stream that is ready.
QueueBound == Kind = "writable" => Len(oq) <= OHWM

\* Writable: an abort of a new stream that runs comes after the writes that
\* it sent.
AbortAfterWrites == ~lost

\* Writable: a close that the writer requested comes after each write.
CloseAfterWrites == (o_why = "close" /\ ~bad_used) => Len(sink_got) = left - 1

\* The ends that the other side must get, while the two processes run.
CloneEndsOriginal ==
    /\ (Kind = "readable" /\ n_why = "clone") ~> (~o_up \/ o_state \in {"closed", "errored"})
    /\ (Kind = "writable" /\ n_why = "clone") ~> (~o_up \/ w_state \in {"closed", "errored"})
CancelReaches == (n_why = "cancel") ~> (~o_up \/ o_state \in {"closed", "errored"})
AbortReaches == (n_why = "abort") ~> (~o_up \/ ~n_up \/ w_state \in {"closed", "errored"})
ErrorReaches ==
    (Kind = "writable" /\ w_state = "errored" /\ o_why = "error")
        ~> (~n_up \/ n_state \in {"closed", "errored"})

\* The stop of the original stream ends the wait of the new stream.
StopReaches ==
    /\ (Kind = "readable" /\ ~o_up /\ pulling) ~> (~n_up \/ ~pulling)
    /\ (Kind = "writable" /\ ~o_up) ~> (~n_up \/ n_state \in {"closed", "errored"})

\* The original stream releases the lock of a new stream that stopped.
LockReleased == (~n_up /\ o_up) ~> (~locked \/ ~o_up)
=============================================================================
