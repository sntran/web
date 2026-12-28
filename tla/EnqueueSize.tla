----------------------------- MODULE EnqueueSize -----------------------------
(* The size function of an enqueue of a Web.ReadableStream, and a read     *)
(* that comes while the function runs.                                      *)
(*                                                                          *)
(* ReadableStreamDefaultControllerEnqueue calls the size function of the    *)
(* user, and then puts the chunk in the queue. In JavaScript, no other step *)
(* runs between the two. The size function runs in the process P that does *)
(* the enqueue of the chunk "a". The stream answers other processes at the  *)
(* same time.                                                               *)
(*                                                                          *)
(* While the size function runs, it or another process makes a reader of   *)
(* the stream. Kind tells which reader:                                     *)
(*   "tee"  - a tee. The process of the tee sends its read at a later time. *)
(*            In the Standard, the read comes in a later reaction: it gets  *)
(*            the chunk of the enqueue.                                     *)
(*   "user" - a reader of the user. P sends the read. In the Standard, the  *)
(*            read gets the next chunk: the chunk of the enqueue goes to    *)
(*            the queue after it.                                           *)
(* The queue can have the chunk "x" at the start. Then the size function    *)
(* of a tee waits for the first chunk of a branch, as an Elixir function    *)
(* can. P can stop in its size function. After the end of P, a source Q     *)
(* enqueues the chunk "b" (its size function does nothing).                 *)
(*                                                                          *)
(* The mailbox of the stream keeps the sequence of the messages of each     *)
(* process. The stop of P comes to the mailbox only while the stream        *)
(* monitors P.                                                              *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    Bug     \* "none", or the name of a rule to remove

VARIABLES
    kind,     \* "none" before the setup, "tee", or "user"
    start,    \* the queue at the start
    sizer,    \* P: "begin", "asked", "sizing", "done", "stopped", or "gone"
    reader,   \* "none", "made" (the tee is made), "sent", or "got"
    got,      \* the chunk that the reader got, or "none"
    source,   \* Q: "waits" or "done"
    box,      \* the mailbox of the stream
    queue,    \* the chunks of the stream
    waiting,  \* TRUE while the read waits for a chunk
    sizing,   \* TRUE while the stream counts the size function of P
    held,     \* TRUE while the stream keeps the read
    monitor   \* TRUE while the stream monitors P

vars == <<kind, start, sizer, reader, got, source, box, queue, waiting, sizing, held, monitor>>

Chunks == {"x", "a", "b"}

Init ==
    /\ kind = "none" /\ start = <<>> /\ sizer = "begin" /\ reader = "none"
    /\ got = "none" /\ source = "waits" /\ box = <<>> /\ queue = <<>>
    /\ waiting = FALSE /\ sizing = FALSE /\ held = FALSE /\ monitor = FALSE

\* The reader of the run, and the queue at the start.
Setup(k, s) ==
    /\ kind = "none"
    /\ kind' = k /\ start' = s /\ queue' = s
    /\ UNCHANGED <<sizer, reader, got, source, box, waiting, sizing, held, monitor>>

\* P enqueues the chunk "a", and waits for the answer of the stream.
Enqueue ==
    /\ kind # "none" /\ sizer = "begin"
    /\ sizer' = "asked" /\ box' = Append(box, "enqueue")
    /\ UNCHANGED <<kind, start, reader, got, source, queue, waiting, sizing, held, monitor>>

\* The reader is made while the size function runs. P sends the read of a
\* reader of the user: the stream gets it before the end of the function.
MakeReader ==
    /\ sizer = "sizing" /\ reader = "none"
    /\ IF kind = "tee"
         THEN reader' = "made" /\ box' = box
         ELSE reader' = "sent" /\ box' = Append(box, "read")
    /\ UNCHANGED <<kind, start, sizer, got, source, queue, waiting, sizing, held, monitor>>

\* The process of the tee sends its read, at any time after the tee.
TeeReads ==
    /\ reader = "made"
    /\ reader' = "sent" /\ box' = Append(box, "read")
    /\ UNCHANGED <<kind, start, sizer, got, source, queue, waiting, sizing, held, monitor>>

\* P returns from its size function. The size function of a tee waits for
\* the first chunk of a branch when the queue had a chunk at the start.
Sized ==
    /\ sizer = "sizing" /\ reader # "none"
    /\ (kind = "tee" /\ start # <<>>) => got # "none"
    /\ sizer' = "done" /\ box' = Append(box, "sized")
    /\ UNCHANGED <<kind, start, reader, got, source, queue, waiting, sizing, held, monitor>>

\* P stops in its size function.
Stop ==
    /\ sizer = "sizing"
    /\ sizer' = "stopped"
    /\ UNCHANGED <<kind, start, reader, got, source, box, queue, waiting, sizing, held, monitor>>

\* The stream gets the stop of P when it monitors P, also when P stopped
\* before the start of the monitor.
Down ==
    /\ sizer = "stopped" /\ monitor
    /\ sizer' = "gone" /\ box' = Append(box, "down")
    /\ UNCHANGED <<kind, start, reader, got, source, queue, waiting, sizing, held, monitor>>

\* The enqueue of P is complete: P stopped, or the stream answered it.
Ended == sizer \in {"stopped", "gone"} \/ (sizer = "done" /\ ~\E i \in 1..Len(box) : box[i] = "sized")

\* Q enqueues the chunk "b" after the end of P.
Later ==
    /\ Ended /\ source = "waits"
    /\ source' = "done" /\ box' = Append(box, "later")
    /\ UNCHANGED <<kind, start, sizer, reader, got, queue, waiting, sizing, held, monitor>>

\* The read takes the first chunk of the queue q, or waits.
Take(q) ==
    IF q # <<>>
      THEN /\ got' = Head(q) /\ reader' = "got" /\ queue' = Tail(q) /\ waiting' = FALSE
      ELSE /\ waiting' = TRUE /\ queue' = q /\ UNCHANGED <<got, reader>>

\* The stream keeps a read of the tee that would wait while a size function
\* runs. A read of a reader of the user gets the steps of the Standard. A
\* read that finds a chunk takes it at once.
Hold ==
    /\ sizing
    /\ kind = "tee" \/ Bug = "hold_user"
    /\ queue = <<>> \/ Bug = "hold_with_chunk"
    /\ Bug # "no_hold"

\* After the end of the size function, the read that the stream kept takes
\* a chunk of the queue q, or waits.
Release(q) ==
    IF held
      THEN /\ held' = FALSE /\ monitor' = FALSE /\ Take(q)
      ELSE /\ queue' = q /\ UNCHANGED <<held, monitor, got, reader, waiting>>

\* The stream handles the next message of its mailbox.
Handle ==
    /\ box # <<>>
    /\ box' = Tail(box)
    /\ LET m == Head(box) IN
       CASE m = "enqueue" ->
              /\ sizing' = TRUE /\ sizer' = "sizing"
              /\ UNCHANGED <<got, reader, queue, waiting, held, monitor, source>>
         [] m = "read" /\ Hold ->
              /\ held' = TRUE /\ monitor' = (Bug # "no_monitor")
              /\ UNCHANGED <<got, reader, queue, waiting, sizing, sizer, source>>
         [] m = "read" ->
              /\ Take(queue)
              /\ UNCHANGED <<held, monitor, sizing, sizer, source>>
         \* The chunk goes to the end of the queue, also when a read waits.
         [] m = "sized" ->
              /\ sizing' = FALSE /\ Release(Append(queue, "a"))
              /\ UNCHANGED <<sizer, source>>
         [] m = "down" ->
              /\ sizing' = FALSE /\ Release(queue)
              /\ UNCHANGED <<sizer, source>>
         \* A read that waits takes the chunk with no call of the size.
         [] m = "later" ->
              /\ IF waiting
                   THEN /\ got' = "b" /\ reader' = "got" /\ waiting' = FALSE /\ queue' = queue
                   ELSE /\ queue' = Append(queue, "b") /\ UNCHANGED <<got, reader, waiting>>
              /\ UNCHANGED <<held, monitor, sizing, sizer, source>>
    /\ UNCHANGED <<kind, start>>

Next ==
    \/ \E k \in {"tee", "user"}, s \in {<<>>, <<"x">>} : Setup(k, s)
    \/ Enqueue \/ MakeReader \/ TeeReads \/ Sized \/ Stop \/ Down \/ Later \/ Handle
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(\E k \in {"tee", "user"}, s \in {<<>>, <<"x">>} : Setup(k, s))
    /\ WF_vars(Enqueue) /\ WF_vars(MakeReader) /\ WF_vars(TeeReads)
    /\ WF_vars(Sized) /\ WF_vars(Down) /\ WF_vars(Later) /\ WF_vars(Handle)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ kind \in {"none", "tee", "user"}
    /\ start \in {<<>>, <<"x">>}
    /\ sizer \in {"begin", "asked", "sizing", "done", "stopped", "gone"}
    /\ reader \in {"none", "made", "sent", "got"}
    /\ got \in Chunks \cup {"none"}
    /\ source \in {"waits", "done"}
    /\ \A i \in 1..Len(box) : box[i] \in {"enqueue", "read", "sized", "down", "later"}
    /\ \A i \in 1..Len(queue) : queue[i] \in Chunks
    /\ waiting \in BOOLEAN /\ sizing \in BOOLEAN /\ held \in BOOLEAN /\ monitor \in BOOLEAN

\* The read of a tee does not wait while the queue has a chunk: it gets the
\* chunk of the enqueue, as in the Standard.
TeeTakes == ~(kind = "tee" /\ waiting /\ queue # <<>>)

\* The read that the size function does with a reader of the user does not
\* get the chunk of the enqueue, as in the Standard.
UserGetsNext == kind = "user" => got # "a"

\* Each read that the stream gets ends with a chunk.
ReadEnds == reader = "sent" ~> reader = "got"
=============================================================================
