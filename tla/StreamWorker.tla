---------------------------- MODULE StreamWorker ----------------------------
(* The worker of one readable stream of Web.Stream: the process that runs   *)
(* the callbacks of the source.                                            *)
(*                                                                          *)
(* The source keeps its state in the worker: its process dictionary, or a  *)
(* handle that belongs to the process. The Streams Standard clears the     *)
(* algorithms of a stream when it needs them no more (for example          *)
(* ReadableStreamDefaultControllerClearAlgorithms), and the state of the   *)
(* source can go away, also when a process still has the stream. Thus the  *)
(* stream stops its worker after the last callback:                         *)
(*   * An errored stream, and a closed stream with no chunks, calls no      *)
(*     callback. A closed stream with chunks is still readable in the       *)
(*     Standard: a cancel calls the callback of the source. That callback   *)
(*     must find the state of the source.                                   *)
(*   * The stream tells only an idle worker to stop. A callback of the user *)
(*     can receive each message of its process, thus it must not get this  *)
(*     message.                                                            *)
(*   * A callback that causes the error of its stream continues, and its   *)
(*     result has no effect: it is detached. The worker stops after it.    *)
(* A cancel, or an error from a different process, during a callback kills  *)
(* the worker.                                                             *)
(*                                                                          *)
(* The stream process is not in this module: it can stay with no end, for  *)
(* example while a process holds the reader lock. The worker does not wait  *)
(* for the stop of the stream. A writable stream and the two sides of a     *)
(* transform stream have the same worker, with no chunks after the close.  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals

CONSTANTS
    MaxQueue,  \* the largest number of chunks in the queue
    Bug        \* "none", or the name of a rule to remove

VARIABLES
    phase,     \* "active", "closed", or "errored"
    queue,     \* the number of chunks that are not read
    worker,    \* "none", "idle", or "busy"
    callback,  \* the callback that runs: "none", "work", or "cancel"
    waits,     \* TRUE while the stream waits for the result of a callback
    detached,  \* TRUE until the result of a detached callback comes
    result,    \* TRUE while a result is in a message to the stream
    known,     \* TRUE while the stream has a worker for its next callback
    told,      \* TRUE while the message "stop" is on its way to the worker
    made,      \* TRUE after a callback put the state of the source in a worker
    kept,      \* TRUE while the worker has the state of the source
    cut,       \* TRUE after a stop of a detached callback
    lost       \* TRUE after a cancel with no state, and with no kill

vars == <<phase, queue, worker, callback, waits, detached, result, known, told,
          made, kept, cut, lost>>

Init ==
    /\ phase = "active" /\ queue = 0
    /\ worker = "none" /\ callback = "none"
    /\ waits = FALSE /\ detached = FALSE /\ result = FALSE
    /\ known = FALSE /\ told = FALSE
    /\ made = FALSE /\ kept = FALSE /\ cut = FALSE /\ lost = FALSE

\* The stream calls no callback after this.
Final == phase = "errored" \/ (phase = "closed" /\ queue = 0)

\* The stream calls the callback `pull`. The next worker starts for the first
\* callback, and after a kill.
Work ==
    /\ phase = "active" /\ ~waits /\ ~detached
    /\ worker' = "busy" /\ callback' = "work" /\ waits' = TRUE /\ known' = TRUE
    /\ UNCHANGED <<phase, queue, detached, result, told, made, kept, cut, lost>>

\* The callback gives a chunk.
Enqueue ==
    /\ callback = "work" /\ waits /\ phase = "active" /\ queue < MaxQueue
    /\ queue' = queue + 1
    /\ UNCHANGED <<phase, worker, callback, waits, detached, result, known, told,
                   made, kept, cut, lost>>

\* The callback closes the stream, and continues.
Close ==
    /\ callback = "work" /\ waits /\ phase = "active"
    /\ phase' = "closed"
    /\ UNCHANGED <<queue, worker, callback, waits, detached, result, known, told,
                   made, kept, cut, lost>>

\* The callback causes the error of the stream, for example with a chunk
\* whose size is not valid, and continues. The bug "kill_detached" stops it.
FailOwn ==
    /\ callback = "work" /\ waits /\ phase = "active"
    /\ phase' = "errored" /\ queue' = 0 /\ waits' = FALSE
    /\ IF Bug = "kill_detached"
       THEN /\ worker' = "none" /\ callback' = "none" /\ known' = FALSE
            /\ kept' = FALSE /\ cut' = TRUE
            /\ UNCHANGED detached
       ELSE /\ detached' = TRUE
            /\ UNCHANGED <<worker, callback, known, kept, cut>>
    /\ UNCHANGED <<result, told, made, lost>>

\* A different process causes the error of the stream. The stream kills the
\* worker of a callback that runs, or whose result did not come yet.
FailOther ==
    /\ ~Final
    /\ phase' = "errored" /\ queue' = 0
    /\ IF waits
       THEN /\ worker' = "none" /\ callback' = "none" /\ waits' = FALSE
            /\ result' = FALSE /\ known' = FALSE /\ kept' = FALSE
       ELSE UNCHANGED <<worker, callback, waits, result, known, kept>>
    /\ UNCHANGED <<detached, told, made, cut, lost>>

\* A process cancels the stream: the stream calls the callback `cancel`. It
\* kills a callback that runs, and then starts a new worker.
Cancel ==
    /\ ~Final
    /\ phase' = "closed" /\ queue' = 0
    /\ worker' = "busy" /\ callback' = "cancel"
    /\ waits' = TRUE /\ result' = FALSE /\ known' = TRUE /\ told' = FALSE
    /\ kept' = (kept /\ ~waits /\ known)
    /\ lost' = (lost \/ (made /\ ~waits /\ ~kept'))
    /\ UNCHANGED <<detached, made, cut>>

\* A process reads a chunk.
Read ==
    /\ queue > 0
    /\ queue' = queue - 1
    /\ UNCHANGED <<phase, worker, callback, waits, detached, result, known, told,
                   made, kept, cut, lost>>

\* The callback returns, or it fails. The worker sends the result.
Done ==
    /\ callback # "none"
    /\ worker' = "idle" /\ callback' = "none" /\ result' = TRUE
    /\ made' = (made \/ callback = "work")
    /\ kept' = (kept \/ callback = "work")
    /\ UNCHANGED <<phase, queue, waits, detached, known, told, cut, lost>>

\* The stream gets the result. The bug "lost_result" forgets the result of a
\* detached callback.
GetResult ==
    /\ result
    /\ result' = FALSE /\ waits' = FALSE
    /\ detached' = (detached /\ Bug = "lost_result")
    /\ UNCHANGED <<phase, queue, worker, callback, known, told, made, kept, cut, lost>>

\* The stream gets a failure of `pull`: a stream that is still readable in the
\* Standard gets the error, also a closed stream with chunks.
GetFailure ==
    /\ result /\ waits /\ ~Final
    /\ phase' = "errored" /\ queue' = 0
    /\ result' = FALSE /\ waits' = FALSE
    /\ UNCHANGED <<worker, callback, detached, known, told, made, kept, cut, lost>>

\* The stream needs no more callback, and it tells its worker to stop. In the
\* code, this step is a part of the step before it. The bug "no_stop" keeps
\* the worker for the life of the stream. The bug "stop_at_close" does not
\* wait for the chunks of a closed stream. The bug "ignore_detached" does not
\* wait for a detached callback.
Release ==
    /\ known /\ ~waits /\ Bug # "no_stop"
    /\ ~detached \/ Bug = "ignore_detached"
    /\ Final \/ (phase = "closed" /\ Bug = "stop_at_close")
    /\ known' = FALSE /\ told' = TRUE
    /\ UNCHANGED <<phase, queue, worker, callback, waits, detached, result, made,
                   kept, cut, lost>>

\* The worker gets the message "stop".
WorkerStop ==
    /\ told /\ worker = "idle"
    /\ worker' = "none" /\ told' = FALSE /\ kept' = FALSE
    /\ UNCHANGED <<phase, queue, callback, waits, detached, result, known, made,
                   cut, lost>>

Next ==
    \/ Work \/ Enqueue \/ Close \/ FailOwn \/ FailOther \/ Cancel \/ Read
    \/ Done \/ GetResult \/ GetFailure \/ Release \/ WorkerStop
    \/ UNCHANGED vars

\* Each callback has an end, and the two processes do their steps.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Done) /\ WF_vars(GetResult) /\ WF_vars(Release) /\ WF_vars(WorkerStop)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ phase \in {"active", "closed", "errored"}
    /\ queue \in 0..MaxQueue
    /\ worker \in {"none", "idle", "busy"}
    /\ callback \in {"none", "work", "cancel"}
    /\ (worker = "busy") = (callback # "none")
    /\ \A flag \in {waits, detached, result, known, told, made, kept, cut, lost} :
        flag \in BOOLEAN
    /\ ~(waits /\ detached)

\* A callback of the user gets no message of the stream.
StopToIdle == told => worker = "idle"

\* The Standard lets a callback continue after an error that it causes.
NotCut == ~cut

\* A cancel finds the state that the callbacks before it put in the worker,
\* unless the cancel killed a callback.
CancelHasState == ~lost

\* The worker, and the state of the source, go away after the last callback.
WorkerGoes == Final ~> worker = "none"
=============================================================================
