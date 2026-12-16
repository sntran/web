---------------------------- MODULE FormDataParser ----------------------------
(* The live parser of a multipart body of Web.FormData: Web.FormData.parse  *)
(* and formData() of a body with the type multipart/form-data.              *)
(*                                                                          *)
(* The parser is a process. It holds the reader lock of the source, and it  *)
(* reads the body only when a call needs more of it. The body has a file    *)
(* part and then a field. The parse found the headers of the file part      *)
(* before it gave the form.                                                 *)
(*                                                                          *)
(* The file has no stream while no caller has it. Its stream, a process,    *)
(* starts when a caller gets the file before the end of its part: a get of  *)
(* the file before the other calls, or the iteration. Thus a file part that *)
(* no caller gets starts no process, whatever the number of the parts. The  *)
(* file stream sends a pull to the parser when its queue has space for a    *)
(* piece, and the parser reads a piece for the stream. The reader of the    *)
(* file stream can cancel the stream. It can also read nothing: for         *)
(* example, the process that holds the file waits for a get of the field.   *)
(*                                                                          *)
(* The callers are a get of the field, an iteration with next_entry, and a  *)
(* freeze into a static form (an append, a set, a delete, or Collectable).  *)
(* The parser does one call at a time: it reads the body until it has the   *)
(* answer. It waits for the source, but not for the reader of the file. The *)
(* iteration discards a file part that it goes past, and it stops the       *)
(* stream that it made, also when the part is complete. A get and a freeze  *)
(* keep the rest of the pieces of the file part: in the file stream, or in  *)
(* memory when the file has no stream. The file keeps its bytes.            *)
(*                                                                          *)
(* The parser stops for a cancel, an abort of its signal, a stop of its     *)
(* owner, an error of the source, a kill, and a freeze. The source can      *)
(* stall: it gives no more pieces. The parser then waits for the source,    *)
(* and it takes only a cancel, an abort, and the stop of its owner. A pull  *)
(* that the file stream sent before the stop of the parser gets no answer:  *)
(* the stream then gets an error, if it does not have its end.              *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    FileSize,  \* the number of pieces of the bytes of the file part
    Callers,   \* the callers: a subset of {"get", "iter", "freeze"}
    Bug        \* "none", or the name of a rule to remove

\* The parts of the body. Part N + 1 is the close delimiter.
Parts == <<"file", "field">>
N == Len(Parts)

\* The states of a caller. "asked": the call is in the mailbox of the
\* parser. "pending": the parser does the call, or keeps it (only with
\* Bug = "wait_for_reader"). "value": the answer. "error": the operation
\* failed (a raise or an exit with the reason of the failure). "gone": a
\* TypeError for a parser that stopped before it took the call. "crash": an
\* exit of OTP that is not an answer of the library. "ended": the iteration
\* got the end.
CallStates == {"idle", "asked", "pending", "value", "error", "gone", "crash", "ended"}

\* The requests that stop the parser: a cancel and an abort of the signal are
\* messages, the stop of the owner is the exit of the parent, and a kill
\* stops the parser at once with no terminate.
StopRequests == {"none", "cancel", "abort", "owner", "kill"}

VARIABLES
    part,      \* the part that the parser reads
    off,       \* the pieces of that part that the parser read
    src,       \* "open", "stalled" (it gives no more pieces), or "errored"
    ps,        \* the parser: "run" or "stopped"
    work,      \* the work of the parser in a call: "none", "query" (it reads
               \* for a query), or "pull" (it reads a piece for the file
               \* stream)
    fs,        \* the file stream: "none" (no stream), "readable", "closed",
               \* "errored", or "canceled" (its reader cancelled it)
    fgot,      \* the pieces that the file got: in its stream, or in memory
               \* when it has no stream
    inflight,  \* TRUE when the file stream sent a pull that the parser did
               \* not take
    discard,   \* why the parser drops the bytes of the file part: "none",
               \* "cancel" (its reader cancelled the stream), "iter" (the
               \* iteration went past it), or "freeze" (only with
               \* Bug = "freeze_discards")
    maker,     \* the caller that made the file stream: "none" (the file has
               \* no stream), "get" (a get of the file before the other
               \* calls), or "iter" (the iteration)
    alive,     \* TRUE while the process of the file stream runs
    iterPast,  \* TRUE after the parser took a call of the iteration for an
               \* entry after the file
    cs,        \* cs[c] is the state of caller c
    nxt,       \* the index of the entry that the iteration asks for
    seen,      \* the indexes of the entries that the iteration got
    stopReq,   \* the request that stops the parser, or "none"
    freezing,  \* TRUE after a freeze asked for all the entries
    failure    \* TRUE after a stop that is not a freeze

posVars == <<part, off>>
fileVars == <<fs, fgot, inflight, discard, maker, alive>>
callVars == <<cs, nxt, seen, iterPast>>
vars == <<part, off, src, ps, work, fs, fgot, inflight, discard, maker, alive, iterPast, cs,
          nxt, seen, stopReq, freezing, failure>>

\* The parse is complete: the parser read the close delimiter.
Done == part = N + 1 /\ off = 1

\* The number of entries that the parser found.
Found == IF part > N THEN N ELSE IF off > 0 THEN part ELSE part - 1

\* The parser is in the bytes of the file part.
InFile == part <= N /\ Parts[part] = "file" /\ off >= 1

\* The parser drops the rest of the file part.
Dropping == discard # "none"

\* The parser puts a piece of the file part in the file stream for a query.
\* With Bug = "no_buffer", a get drops the rest of the file part. With
\* Bug = "wait_for_reader", a get waits for the pulls of the reader.
Buffers == freezing \/ Bug \notin {"no_buffer", "wait_for_reader"}

\* A query cannot go past the file part: only with Bug = "wait_for_reader".
Blocked == InFile /\ ~Dropping /\ ~Buffers /\ Bug = "wait_for_reader"

\* The parser has the answer of the call of c.
Known(c) ==
    IF c = "get" THEN Found >= N
    ELSE IF c = "iter" THEN nxt <= Found \/ Done
    ELSE Done

Pending == {c \in Callers : cs[c] = "pending"}

\* The parser needs the next piece of the body for its work.
Wants ==
    \/ work = "pull"
    \/ work = "query" /\ ~Blocked /\ ~Done /\ \E c \in Pending : ~Known(c)

\* The parser waits for the source in a call.
ReadWait == ps = "run" /\ Wants /\ src = "stalled"

\* The parser takes a stop request when it has no work, or when it waits
\* for the source.
CanTakeStop == work = "none" \/ (ReadWait /\ Bug # "blocking_read")

\* The state of the file stream after the parser ends it: an error, thus a
\* reader does not see a short file as complete.
Ended == IF fs = "readable" THEN IF Bug = "cancel_child" THEN "closed" ELSE "errored" ELSE fs

Init ==
    /\ part = 1 /\ off = 1
    /\ src = "open"
    /\ ps = "run" /\ work = "none"
    \* A get of the file before the other calls made its stream, or no
    \* caller has the file. With Bug = "eager_stream", the parser makes the
    \* stream at the headers of the part, also when no caller has the file.
    /\ maker \in {"none", "get"}
    /\ fs = IF maker = "get" \/ Bug = "eager_stream" THEN "readable" ELSE "none"
    /\ alive = (fs = "readable")
    \* The file stream pulls when it starts: the parser took that pull, or
    \* it is in the mailbox of the parser.
    /\ inflight \in IF alive THEN BOOLEAN ELSE {FALSE}
    /\ fgot = 0 /\ discard = "none" /\ iterPast = FALSE
    /\ cs = [c \in Callers |-> "idle"] /\ nxt = 1 /\ seen = <<>>
    /\ stopReq = "none" /\ freezing = FALSE /\ failure = FALSE

-----------------------------------------------------------------------------
\* The source, the signal, and the owner

\* The source gives each piece when the parser reads, until it stalls or
\* has an error.
Stall ==
    /\ src = "open"
    /\ src' = "stalled"
    /\ UNCHANGED <<posVars, ps, work, fileVars, callVars, stopReq, freezing, failure>>

SourceError ==
    /\ src = "open"
    /\ src' = "errored"
    /\ UNCHANGED <<posVars, ps, work, fileVars, callVars, stopReq, freezing, failure>>

\* A cancel of the form, an abort of the signal, or the stop of the owner.
Request(r) ==
    /\ stopReq = "none" /\ r \in {"cancel", "abort", "owner"}
    /\ stopReq' = r
    /\ UNCHANGED <<posVars, src, ps, work, fileVars, callVars, freezing, failure>>

\* The steps of a stop for reason r: the abort of the parser and its
\* terminate. Each call that the parser does or keeps gets the error. The
\* file stream gets an error. A kill has no terminate: it keeps the file
\* stream, and a call in flight gets a TypeError.
StopFor(r) ==
    /\ ps' = "stopped" /\ work' = "none" /\ failure' = TRUE
    /\ cs' = [c \in Callers |->
                IF cs[c] = "pending" /\ Bug = "lost_pending" THEN "pending"
                ELSE IF cs[c] \in {"asked", "pending"}
                     THEN IF r = "owner" /\ Bug = "shutdown_exit" THEN "crash" ELSE "error"
                ELSE cs[c]]
    /\ fs' = IF r = "kill" \/ (r = "owner" /\ Bug = "kill_on_owner_down") THEN fs ELSE Ended
    /\ UNCHANGED <<posVars, src, fgot, inflight, discard, maker, alive, nxt, seen, iterPast,
                   freezing>>

Kill ==
    /\ ps = "run" /\ stopReq = "none"
    /\ stopReq' = "kill"
    /\ StopFor("kill")

-----------------------------------------------------------------------------
\* The callers and the file stream

\* Caller c sends its call. A parser that stopped gives a TypeError.
Ask(c) ==
    /\ cs[c] = "idle"
    /\ cs' = [cs EXCEPT ![c] =
                IF ps = "run" THEN "asked"
                ELSE IF Bug = "noproc_exit" THEN "crash"
                ELSE "gone"]
    /\ UNCHANGED <<posVars, src, ps, work, fileVars, nxt, seen, iterPast, stopReq, freezing,
                   failure>>

\* The file stream sends a pull: its queue has space, for example after a
\* read of its reader. The reader can also read nothing.
SendPull ==
    /\ fs = "readable" /\ ~inflight
    /\ inflight' = TRUE
    /\ UNCHANGED <<posVars, src, ps, work, fs, fgot, discard, maker, alive, callVars, stopReq,
                   freezing, failure>>

\* The parser takes the pull, and reads a piece for the stream. A pull of a
\* part that is complete, or that the parser drops, has no effect.
TakePull ==
    /\ ps = "run" /\ work = "none" /\ inflight
    /\ inflight' = FALSE
    /\ work' = IF fs = "readable" /\ InFile /\ ~Dropping THEN "pull" ELSE "none"
    /\ UNCHANGED <<posVars, src, ps, fs, fgot, discard, maker, alive, callVars, stopReq,
                   freezing, failure>>

\* The pull gets no answer: the parser stopped. The stream gets an error, if
\* it does not have its end: the parser cannot give the rest of the file. A
\* stream that has its end stays closed.
LosePull ==
    /\ ps = "stopped" /\ inflight
    /\ inflight' = FALSE
    /\ fs' = CASE fs = "readable" -> IF Bug = "close_on_lost_parser" THEN "closed" ELSE "errored"
               [] fs = "closed" /\ Bug = "late_pull_errors" -> "errored"
               [] OTHER -> fs
    /\ UNCHANGED <<posVars, src, ps, work, fgot, discard, maker, alive, callVars, stopReq,
                   freezing, failure>>

\* The reader cancels the file stream. The parser takes the cancel: it
\* discards the rest of the file part, and the calls that wait continue.
CancelFile ==
    /\ fs = "readable"
    /\ fs' = "canceled"
    /\ IF ps = "run"
          THEN /\ work = "none"
               /\ discard' = IF InFile /\ ~Dropping THEN "cancel" ELSE discard
               /\ work' = IF Pending # {} THEN "query" ELSE "none"
          ELSE UNCHANGED <<discard, work>>
    /\ UNCHANGED <<posVars, src, ps, fgot, inflight, maker, alive, callVars, stopReq, freezing,
                   failure>>

-----------------------------------------------------------------------------
\* The parser

\* The parser takes a stop request.
TakeStop ==
    /\ ps = "run" /\ stopReq \in {"cancel", "abort", "owner"} /\ CanTakeStop
    /\ StopFor(stopReq)
    /\ UNCHANGED stopReq

\* The query of caller c stops the process of the file stream. d is TRUE
\* when the query discards the file part. The iteration stops the stream of
\* a file part that it discards. It also stops the stream that it made when
\* the part is complete: with Bug = "iteration_keeps_stream", that stream
\* stays.
StopsStream(c, d) ==
    /\ c = "iter" /\ nxt > 1 /\ alive
    /\ \/ d /\ fs = "readable"
       \/ maker = "iter" /\ Bug # "iteration_keeps_stream"

\* The parser takes a query. The iteration discards a file part before the
\* entry that it asks for. The freeze keeps the bytes of the file part: it
\* discards them only with Bug = "freeze_discards". Then the parser does
\* the call until it has the answer.
TakeQuery(c) ==
    /\ ps = "run" /\ work = "none" /\ cs[c] = "asked"
    /\ LET d == InFile /\ ~Dropping
                /\ ((c = "freeze" /\ Bug = "freeze_discards") \/ (c = "iter" /\ part < nxt))
           stop == StopsStream(c, d)
       IN /\ discard' = IF d THEN IF c = "iter" THEN "iter" ELSE "freeze" ELSE discard
          /\ fs' = IF d \/ stop THEN Ended ELSE fs
          /\ alive' = (alive /\ ~stop)
          /\ nxt' = IF d /\ Bug = "discard_skips_entry" THEN nxt + 1 ELSE nxt
    /\ iterPast' = (iterPast \/ (c = "iter" /\ nxt > 1))
    /\ freezing' = (freezing \/ c = "freeze")
    /\ cs' = [cs EXCEPT ![c] = "pending"]
    /\ work' = "query"
    /\ UNCHANGED <<posVars, src, ps, fgot, inflight, maker, seen, stopReq, failure>>

\* The parser reads the next piece of the body. A piece of the file part
\* goes to the file stream, for a pull or for a query, or the parser drops
\* it. The last piece of the file part ends the stream.
Read ==
    /\ ps = "run" /\ Wants /\ src = "open"
    /\ IF InFile
          THEN /\ IF Dropping \/ (work = "query" /\ ~Buffers)
                     THEN UNCHANGED <<fgot, fs>>
                     \* A file with no stream keeps the piece in memory.
                     ELSE /\ fgot' = fgot + 1
                          /\ fs' = IF off = FileSize /\ fs = "readable" THEN "closed" ELSE fs
               \* A get goes past the rest of the file part only with
               \* Bug = "no_buffer".
               /\ IF off = FileSize \/ (work = "query" /\ ~Dropping /\ ~Buffers)
                     THEN part' = part + 1 /\ off' = 0
                     ELSE off' = off + 1 /\ UNCHANGED part
               \* With Bug = "wait_for_reader", the end of the file part
               \* lets the calls that wait continue.
               /\ work' = IF work = "query" \/ (off = FileSize /\ Pending # {})
                             THEN "query" ELSE "none"
          ELSE /\ IF part <= N
                     THEN part' = part + 1 /\ off' = 0
                     ELSE off' = 1 /\ UNCHANGED part
               /\ UNCHANGED <<fgot, fs, work>>
    /\ UNCHANGED <<src, ps, inflight, discard, maker, alive, callVars, stopReq, freezing,
                   failure>>

\* The source has an error: the read of the parser fails.
ReadError ==
    /\ ps = "run" /\ Wants /\ src = "errored"
    /\ StopFor("error")
    /\ UNCHANGED stopReq

\* The answer of a query: the value, the next entry of the iteration, or the
\* end of the iteration.
AnswerOf(c) ==
    IF c = "iter" THEN IF nxt <= Found THEN "idle" ELSE "ended" ELSE "value"

\* The iteration gets its entry when its answer is not the end.
IterGets(c) == c = "iter" /\ nxt <= Found

\* The iteration gets the file before the end of its part, and the file has
\* no stream: the parser makes the stream now. The new stream pulls.
MakeStream(c) ==
    IF IterGets(c) /\ nxt = 1 /\ InFile /\ fs = "none"
       THEN /\ fs' = "readable" /\ alive' = TRUE /\ maker' = "iter" /\ inflight' = TRUE
       ELSE UNCHANGED <<fs, alive, maker, inflight>>

\* The parser gives its answer to a call that it does or keeps. The freeze
\* stops the parser: each other call that the parser keeps gets its answer,
\* and a call in the mailbox gets a TypeError.
Answer(c) ==
    /\ ps = "run" /\ work = "query" /\ c \in Pending /\ Known(c)
    /\ IF c = "freeze"
          THEN /\ ps' = "stopped" /\ work' = "none"
               /\ cs' = [o \in Callers |->
                           IF o = "freeze" THEN "value"
                           ELSE IF cs[o] = "pending" THEN AnswerOf(o)
                           ELSE IF cs[o] = "asked" THEN "gone"
                           ELSE cs[o]]
               /\ IF "iter" \in Pending /\ IterGets("iter")
                     THEN seen' = Append(seen, nxt) /\ nxt' = nxt + 1
                     ELSE UNCHANGED <<seen, nxt>>
               /\ UNCHANGED <<fs, alive, maker, inflight>>
          ELSE /\ cs' = [cs EXCEPT ![c] = AnswerOf(c)]
               /\ IF IterGets(c)
                     THEN seen' = Append(seen, nxt) /\ nxt' = nxt + 1
                     ELSE UNCHANGED <<seen, nxt>>
               /\ MakeStream(c)
               /\ UNCHANGED <<ps, work>>
    /\ UNCHANGED <<posVars, src, fgot, discard, iterPast, stopReq, freezing, failure>>

\* The parser has no answer that it can give, and it cannot read for the
\* calls: it waits for a message. With Bug = "wait_for_reader", it keeps a
\* get that waits for the pulls of the reader.
Rest ==
    /\ ps = "run" /\ work = "query" /\ ~Wants
    /\ ~(\E c \in Pending : Known(c))
    /\ work' = "none"
    /\ UNCHANGED <<posVars, src, ps, fileVars, callVars, stopReq, freezing, failure>>

Next ==
    \/ Stall \/ SourceError \/ Kill
    \/ \E r \in StopRequests : Request(r)
    \/ \E c \in Callers : Ask(c) \/ TakeQuery(c) \/ Answer(c)
    \/ SendPull \/ TakePull \/ LosePull \/ CancelFile
    \/ TakeStop \/ Read \/ ReadError \/ Rest
    \* The parser stopped, and no process has a step: the system rests.
    \/ (ps = "stopped" /\ UNCHANGED vars)

\* The parser does each step that it can do, and a pull that the stream
\* sent gets its answer or its error. The reader of the file stream does
\* not have to read: SendPull has no fairness.
Fairness ==
    /\ WF_vars(TakePull)
    /\ WF_vars(LosePull)
    /\ WF_vars(TakeStop)
    /\ WF_vars(Read)
    /\ WF_vars(ReadError)
    /\ WF_vars(Rest)
    /\ \A c \in Callers : WF_vars(TakeQuery(c)) /\ WF_vars(Answer(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ part \in 1..N + 1 /\ off \in 0..FileSize
    /\ src \in {"open", "stalled", "errored"}
    /\ ps \in {"run", "stopped"} /\ work \in {"none", "query", "pull"}
    /\ fs \in {"none", "readable", "closed", "errored", "canceled"}
    /\ fgot \in 0..FileSize /\ inflight \in BOOLEAN
    /\ discard \in {"none", "cancel", "iter", "freeze"}
    /\ maker \in {"none", "get", "iter"} /\ alive \in BOOLEAN /\ iterPast \in BOOLEAN
    /\ cs \in [Callers -> CallStates]
    /\ nxt \in 1..N + 2 /\ seen \in Seq(1..N)
    /\ stopReq \in StopRequests
    /\ freezing \in BOOLEAN /\ failure \in BOOLEAN

\* The iteration gets the entries in the sequence of the body, and each
\* entry before its end.
EntriesInOrder ==
    /\ \A k \in 1..Len(seen) : seen[k] = k
    /\ ("iter" \in Callers /\ cs["iter"] = "ended") => Len(seen) = N

\* The parser reads the next part only after the file stream got each piece
\* of the file part, or after a cancel of the stream or the iteration made
\* the parser drop the rest of the part. Thus a get and a freeze keep the
\* bytes of the file.
KeepsFileBytes == part > 1 => (fgot = FileSize \/ discard \in {"cancel", "iter"})

\* The parser makes the stream of a file, and its process, only for a caller
\* that gets the file. Thus a file part that a get goes past, and that no
\* caller has, starts no process: the file keeps its bytes in memory.
StreamOnlyForCaller == alive => maker # "none"

\* The iteration stops the stream that it made when it asks for a later
\* entry. Thus the iteration of a form keeps one file stream at most.
IterationStopsItsStream == (iterPast /\ maker = "iter") => ~alive

\* A file stream that closes has each byte of its part. A stream that does
\* not get each byte gets an error, or its reader cancelled it.
FileIntegrity == fs = "closed" => fgot = FileSize

\* A file stream that has its end keeps it: no later step discards its
\* bytes.
ClosedStaysClosed == [][fs = "closed" => fs' = "closed"]_vars

\* Each call gets an answer of the library: no caller gets an exit of OTP.
NoCrash == \A c \in Callers : cs[c] # "crash"

\* A call gets an error only from a parse that failed.
NoWrongError == \A c \in Callers : cs[c] = "error" => failure

\* A stop of the parser with its terminate ends the file stream: a reader
\* does not wait for bytes that no process will give.
StreamEndsWithParser == (ps = "stopped" /\ stopReq # "kill") => fs # "readable"

\* Each call gets an answer, also when the reader of the file reads nothing.
\* Only a source that stalls keeps a call.
NoLostReply ==
    \A c \in Callers :
        cs[c] \in {"asked", "pending"} ~> (cs[c] \notin {"asked", "pending"} \/ src = "stalled")

\* A cancel, an abort, and the stop of the owner stop the parser, also when
\* the source stalls.
PromptStop == stopReq # "none" ~> ps = "stopped"

\* A parser that stopped does not start again.
StaysStopped == [][ps = "stopped" => ps' = "stopped"]_vars
=============================================================================
