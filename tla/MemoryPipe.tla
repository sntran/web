----------------------------- MODULE MemoryPipe -----------------------------
(* A pipe with no process: ReadableStream.pipe_through/3 with a source that *)
(* has all its chunks in memory. See "A pipe with no process" in           *)
(* Web.Stream.                                                              *)
(*                                                                          *)
(* The process of the destination takes the chunks of the source with one   *)
(* call, and writes them itself. The source has one atomic cell, which all  *)
(* its copies share: a different process can read a copy at the same time.  *)
(* The destination has the high water mark 1: a write starts only when no   *)
(* write is in progress. An event of the destination that finds it ready    *)
(* asks for one step of the pipe. A different event can come before that    *)
(* step.                                                                    *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    Count,     \* the number of the chunks of the source
    MaxSteps,  \* the largest number of steps that wait
    Bug        \* "none", or the name of a rule to remove

VARIABLES
    cell,     \* the source: "readable", "locked", or "consumed"
    copy,     \* TRUE after a different process took the chunks of a copy
    dest,     \* the state of the destination
    lock,     \* the writer lock of the destination
    pipe,     \* "none", "looked", "on", "ended", or "refused"
    rest,     \* the chunks that the pipe did not write
    flight,   \* the writes in progress
    written,  \* the chunks of the writes that are complete
    steps     \* the number of steps that wait

\* The chunks of the source, in their sequence.
Chunks == [i \in 1..Count |-> i]

vars == <<cell, copy, dest, lock, pipe, rest, flight, written, steps>>

Init ==
    /\ cell = "readable"
    /\ copy = FALSE
    /\ dest = "writable"
    /\ lock = "free"
    /\ pipe = "none"
    /\ rest = <<>>
    /\ flight = <<>>
    /\ written = <<>>
    /\ steps = 0

\* The pipe can write a chunk, or close the destination.
Ready == pipe = "on" /\ dest = "writable" /\ flight = <<>>

\* Each event of the destination asks for a step when the pipe is ready.
AskStep ==
    steps' = IF Ready' /\ steps < MaxSteps /\ Bug # "no_step" THEN steps + 1 ELSE steps

Possible == dest = "writable" /\ lock = "free"

Start ==
    /\ cell' = "locked"
    /\ lock' = "pipe"
    /\ pipe' = "on"
    /\ rest' = Chunks

\* The call of the pipe: the look at the destination, and one
\* compare-exchange of the cell. In each other state, the usual pipe starts.
PipeStart ==
    /\ pipe = "none"
    /\ IF Possible /\ cell = "readable"
       THEN IF Bug = "no_claim"
            THEN pipe' = "looked" /\ UNCHANGED <<cell, lock, rest>>
            ELSE Start
       ELSE pipe' = "refused" /\ UNCHANGED <<cell, lock, rest>>
    /\ UNCHANGED <<copy, dest, flight, written>>
    /\ AskStep

\* With no compare-exchange, the pipe takes the cell some time after its look.
PipeTake ==
    /\ pipe = "looked"
    /\ IF Possible THEN Start ELSE pipe' = "refused" /\ UNCHANGED <<cell, lock, rest>>
    /\ UNCHANGED <<copy, dest, flight, written>>
    /\ AskStep

\* A different process reads all the chunks of a copy of the source.
CopyRead ==
    /\ cell = "readable"
    /\ cell' = "locked"
    /\ copy' = TRUE
    /\ UNCHANGED <<dest, lock, pipe, rest, flight, written, steps>>

\* A different process takes and releases the writer lock.
WriterLock ==
    /\ lock = "free" /\ dest = "writable"
    /\ lock' = "writer"
    /\ UNCHANGED <<cell, copy, dest, pipe, rest, flight, written, steps>>

WriterRelease ==
    /\ lock = "writer"
    /\ lock' = "free"
    /\ UNCHANGED <<cell, copy, dest, pipe, rest, flight, written, steps>>

\* An event that changes nothing.
OtherEvent ==
    /\ Ready /\ steps < MaxSteps
    /\ UNCHANGED <<cell, copy, dest, lock, pipe, rest, flight, written>>
    /\ AskStep

\* A step of the pipe: the next write, or the close after the last chunk. The
\* step examines the state again.
Step ==
    /\ steps > 0
    /\ steps' = steps - 1
    /\ IF Ready \/ Bug = "old_step"
       THEN IF Len(rest) > (IF Bug = "early_close" THEN 1 ELSE 0)
            THEN /\ flight' = Append(flight, Head(rest))
                 /\ rest' = Tail(rest)
                 /\ UNCHANGED dest
            ELSE dest' = "closing" /\ UNCHANGED <<flight, rest>>
       ELSE UNCHANGED <<dest, flight, rest>>
    /\ UNCHANGED <<cell, copy, lock, pipe, written>>

\* The end of the destination is the end of the pipe: the two locks are free,
\* and the source is closed.
End(state) ==
    /\ dest' = state
    /\ rest' = <<>>
    /\ IF pipe = "on"
       THEN /\ pipe' = "ended"
            /\ lock' = IF Bug = "keep_writer" THEN lock ELSE "free"
            /\ cell' = IF Bug = "keep_source" THEN cell ELSE "consumed"
       ELSE UNCHANGED <<pipe, lock, cell>>

\* The write in progress is complete. An error that came during the write is
\* then complete too.
WriteDone ==
    /\ flight # <<>>
    /\ flight' = Tail(flight)
    /\ written' = Append(written, Head(flight))
    /\ IF dest = "erroring"
       THEN End("errored")
       ELSE UNCHANGED <<cell, dest, lock, pipe, rest>>
    /\ UNCHANGED copy
    /\ AskStep

WriteFails ==
    /\ flight # <<>>
    /\ flight' = <<>>
    /\ End("errored")
    /\ UNCHANGED <<copy, written, steps>>

\* The sink, or a cancel of the other side, errors the destination.
Error ==
    /\ dest = "writable"
    /\ IF flight = <<>>
       THEN End("errored")
       ELSE dest' = "erroring" /\ UNCHANGED <<cell, lock, pipe, rest>>
    /\ UNCHANGED <<copy, flight, written, steps>>

CloseDone ==
    /\ dest = "closing" /\ flight = <<>>
    /\ End("closed")
    /\ UNCHANGED <<copy, flight, written, steps>>

CloseFails ==
    /\ dest = "closing" /\ flight = <<>>
    /\ End("errored")
    /\ UNCHANGED <<copy, flight, written, steps>>

Next ==
    \/ PipeStart \/ PipeTake \/ CopyRead \/ WriterLock \/ WriterRelease \/ OtherEvent
    \/ Step \/ WriteDone \/ WriteFails \/ Error \/ CloseDone \/ CloseFails

\* The sink completes each write and the close.
Spec == Init /\ [][Next]_vars /\ WF_vars(Step) /\ WF_vars(WriteDone) /\ WF_vars(CloseDone)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ cell \in {"readable", "locked", "consumed"}
    /\ copy \in BOOLEAN
    /\ dest \in {"writable", "closing", "closed", "erroring", "errored"}
    /\ lock \in {"free", "pipe", "writer"}
    /\ pipe \in {"none", "looked", "on", "ended", "refused"}
    /\ steps \in 0..MaxSteps

\* The chunks go to one reader only.
OneReader == ~(copy /\ pipe \in {"on", "ended"})

\* The pipe obeys the backpressure: one write at most is in progress.
OneWrite == Len(flight) <= 1

\* The destination gets the chunks in their sequence.
InSequence ==
    LET all == written \o flight
    IN  Len(all) <= Len(Chunks) /\ all = SubSeq(Chunks, 1, Len(all))

\* A destination that the pipe closed has all the chunks.
CompleteClose == (dest = "closed" /\ pipe = "ended") => written = Chunks

\* The pipe holds the two locks until its end, and none after it.
Locks ==
    /\ pipe = "on" => (cell = "locked" /\ lock = "pipe")
    /\ pipe = "ended" => (cell = "consumed" /\ lock # "pipe")

\* The pipe ends together with the destination.
EndTogether == dest \in {"closed", "errored"} => pipe # "on"

\* A destination that ended does not start again.
Final == [][dest \in {"closed", "errored"} => dest' = dest]_vars

\* Each pipe ends.
PipeEnds == (pipe = "on") ~> (pipe = "ended")
=============================================================================
