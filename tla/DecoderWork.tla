----------------------------- MODULE DecoderWork -----------------------------
(* How the process of a request of Web.Dispatcher.HTTP gives the work of   *)
(* its content decoder to its mailbox: see Web.Dispatcher.HTTP.Exchange    *)
(* and Web.Internal.ContentDecoder.                                          *)
(*                                                                          *)
(* A chunk of the body can need much work with no output: for example a    *)
(* small chunk of brotli that expands to many MiB that a later coding     *)
(* drops. A chunk can also need much work for little output: for example *)
(* a meta-block of brotli with a large context map and one byte of        *)
(* output. The unit of work is a budget of steps of the decoder: the      *)
(* steps count the input, the output, and the work of the decoder in its  *)
(* headers, for example the values of a context map.                      *)
(*                                                                          *)
(* The process handles each message with a drain: it pulls the decoder,   *)
(* and pulls again after each piece of output, while the reader has      *)
(* space. The pulls of one drain share one unit of work. A drain that     *)
(* leaves work sends the message "decode" to the mailbox of the process,  *)
(* and sets the flag `decoding`. The process handles the messages in      *)
(* their sequence: the message "decode" clears the flag and drains again. *)
(* A message of the reader also drains. The process asks its socket for   *)
(* the next message only while the flag is clear. The user can abort the  *)
(* request: the abort is a message, and the process stops when it handles *)
(* it.                                                                     *)
(*                                                                          *)
(* A reader that waits for output sends the message "read". While no     *)
(* reader waits, the process counts the drains that did work and gave no  *)
(* output. After MaxIdle such drains, the process does not yield: the     *)
(* decoder waits with its work for the next message "read". Thus a body   *)
(* whose decode gives no output does not use the processor while no      *)
(* reader waits for it.                                                   *)
(*                                                                          *)
(* The module shows that the mailbox has one message "decode" at most,     *)
(* that the flag tells the truth, that the decoder keeps the work of one   *)
(* chunk at most, that the work after an abort and before its handling    *)
(* has a limit, that the work with no output and no reader has a limit,   *)
(* and that the decode ends or waits for a reader.                         *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    Chunks,   \* the number of chunks of the body
    MaxWork,  \* the most units of work of one chunk
    MaxIdle,  \* the most drains with no output while no reader waits
    Bug       \* "none", or the name of a rule to remove

VARIABLES
    sent,       \* the chunks that the server sent
    kernel,     \* the chunks in the socket, not yet in a message
    active,     \* TRUE while the socket can send one message
    mailbox,    \* the messages of the process, in their sequence
    handled,    \* the chunks that the process handled
    work,       \* the units of work that the decoder has
    output,     \* TRUE when each unit of that work gives a piece of output
    decoding,   \* the flag of the process: a message "decode" is on its way
    reading,    \* a message of the reader is in the mailbox
    waiting,    \* a reader waits for output
    idle,       \* the drains with no output while no reader waits
    aborted,    \* the user aborted the request
    stopped,    \* the process stopped
    late        \* the units of work while an abort is in the mailbox

vars == <<sent, kernel, active, mailbox, handled, work, output, decoding,
          reading, waiting, idle, aborted, stopped, late>>

Kinds == {"data", "decode", "read", "abort"}

\* A message: its kind, and for a chunk its units of work and its output.
Message(k) == <<k, 0, FALSE>>

\* The number of messages of the kind k in the sequence s.
Count(s, k) == Len(SelectSeq(s, LAMBDA m : m[1] = k))

\* After the head of the response, the process asks for the first message.
Init ==
    /\ sent = 0
    /\ kernel = <<>>
    /\ active = TRUE
    /\ mailbox = <<>>
    /\ handled = 0
    /\ work = 0
    /\ output = FALSE
    /\ decoding = FALSE
    /\ reading = FALSE
    /\ waiting = FALSE
    /\ idle = 0
    /\ aborted = FALSE
    /\ stopped = FALSE
    /\ late = 0

\* The server sends the next chunk: its decode needs w units of work, and
\* each unit gives a piece of output when p is TRUE.
ServerSend(w, p) ==
    /\ sent < Chunks
    /\ sent' = sent + 1
    /\ kernel' = Append(kernel, <<w, p>>)
    /\ UNCHANGED <<active, mailbox, handled, work, output, decoding, reading,
                   waiting, idle, aborted, stopped, late>>

\* The socket sends one message, and waits until the process asks again.
Deliver ==
    /\ active /\ kernel /= <<>>
    /\ mailbox' = Append(mailbox, <<"data", Head(kernel)[1], Head(kernel)[2]>>)
    /\ kernel' = Tail(kernel)
    /\ active' = FALSE
    /\ UNCHANGED <<sent, handled, work, output, decoding, reading, waiting,
                   idle, aborted, stopped, late>>

\* The user aborts the request: a message comes to the mailbox.
Abort ==
    /\ ~aborted /\ ~stopped
    /\ aborted' = TRUE
    /\ mailbox' = Append(mailbox, Message("abort"))
    /\ UNCHANGED <<sent, kernel, active, handled, work, output, decoding,
                   reading, waiting, idle, stopped, late>>

\* A reader that has no output asks for the next output, one message at a
\* time. It asks again only after output.
Read ==
    /\ ~reading /\ ~waiting /\ ~stopped
    /\ reading' = TRUE
    /\ mailbox' = Append(mailbox, Message("read"))
    /\ UNCHANGED <<sent, kernel, active, handled, work, output, decoding,
                   waiting, idle, aborted, stopped, late>>

\* The process stops at the abort. The socket closes with it.
HandleAbort(rest) ==
    /\ stopped' = TRUE
    /\ active' = FALSE
    /\ mailbox' = rest
    /\ UNCHANGED <<sent, kernel, handled, work, output, decoding, reading,
                   waiting, idle, aborted, late>>

\* The process handles a message of the socket, of the decoder, or of the
\* reader, and drains the decoder. A message of the reader drains only a
\* decoder that waits for a reader: work and no flag. A drain does one
\* unit of work. With the bug "no_yield", a drain does all the work. With
\* the bug "input_bytes", the budget counts the bytes of the input and not
\* the steps of the decoder: the drain that takes a chunk does all its
\* work. With the bug "pull_budget", each pull of a drain has its own
\* budget: a drain whose pulls give output pulls again and again, and does
\* all the work. With the bug "no_resume", the message "decode" clears the
\* flag and does not drain.
\*
\* A message of the reader sets `waiting`, and clears the count `idle`.
\* Output clears both. A drain that did work with no output and left work
\* adds one to `idle` while no reader waits. With the bug
\* "pause_while_waiting", it also adds one while a reader waits.
\*
\* A drain that leaves work yields: the process sets its flag and sends the
\* message "decode" to itself, when the flag is clear. After MaxIdle
\* drains with no output, the process does not yield: the decoder waits for
\* a reader. With the bug "no_idle_bound", the process always yields. With
\* the bug "double_yield", the process does not look at its flag. With the
\* bug "lost_yield", the process sets its flag and does not send the
\* message.
\*
\* Then the process asks its socket for the next message while its flag is
\* clear, and when it did not ask. With the bug "ask_while_busy", the
\* process does not look at its flag. The body does not end: the process
\* asks also after the last chunk.
HandleWork(m, rest) ==
    LET flag == IF m[1] = "decode" THEN FALSE ELSE decoding
        before == IF m[1] = "data" THEN work + m[2] ELSE work
        gives == IF m[1] = "data" THEN m[3] ELSE output
        pull == CASE m[1] = "decode" -> Bug /= "no_resume"
                  [] m[1] = "read" -> work > 0 /\ ~decoding
                  [] OTHER -> TRUE
        all == \/ Bug = "no_yield"
               \/ Bug = "input_bytes" /\ m[1] = "data"
               \/ Bug = "pull_budget" /\ gives
        done == IF ~pull \/ before = 0 THEN 0
                ELSE IF all THEN before ELSE 1
        after == before - done
        piece == done > 0 /\ gives
        asking == (m[1] = "read" \/ waiting) /\ ~piece
        base == IF m[1] = "read" THEN 0 ELSE idle
        count == IF done > 0 /\ after > 0 /\ ~piece
                    /\ (~asking \/ Bug = "pause_while_waiting")
                 THEN base + 1 ELSE base
        rest_idle == IF piece THEN 0 ELSE count
        pause == after > 0 /\ rest_idle >= MaxIdle /\ Bug /= "no_idle_bound"
        yield == after > 0 /\ ~pause
        send == yield /\ (~flag \/ Bug = "double_yield") /\ Bug /= "lost_yield"
        box == IF send THEN Append(rest, Message("decode")) ELSE rest
        busy == flag \/ after > 0
        chunks == handled + (IF m[1] = "data" THEN 1 ELSE 0)
        asked == active \/ Count(box, "data") > 0
        ask == (~busy \/ Bug = "ask_while_busy") /\ ~asked
    IN /\ work' = after
       /\ output' = gives
       /\ decoding' = (flag \/ yield)
       /\ mailbox' = box
       /\ handled' = chunks
       /\ active' = (active \/ ask)
       /\ reading' = IF m[1] = "read" THEN FALSE ELSE reading
       /\ waiting' = asking
       /\ idle' = rest_idle
       /\ late' = late + (IF Count(rest, "abort") > 0 THEN done ELSE 0)
       /\ UNCHANGED <<sent, kernel, aborted, stopped>>

Handle ==
    /\ ~stopped /\ mailbox /= <<>>
    /\ IF Head(mailbox)[1] = "abort"
       THEN HandleAbort(Tail(mailbox))
       ELSE HandleWork(Head(mailbox), Tail(mailbox))

\* The body ends, or the process stopped: nothing more occurs.
Finished == stopped \/ (handled = Chunks /\ work = 0)

\* The decoder has work, and waits for a reader: no message comes.
WaitsForRead ==
    /\ ~stopped /\ work > 0 /\ ~decoding /\ ~waiting /\ ~reading
    /\ idle >= MaxIdle /\ mailbox = <<>>

Done == Finished /\ UNCHANGED vars

Next ==
    \/ \E w \in 1..MaxWork, p \in BOOLEAN : ServerSend(w, p)
    \/ Deliver
    \/ Abort
    \/ Read
    \/ Handle
    \/ Done

\* The server, the socket, and the process are fair. The user and the
\* reader are not: a request can have no abort, and no reader.
Fairness ==
    /\ WF_vars(\E w \in 1..MaxWork, p \in BOOLEAN : ServerSend(w, p))
    /\ WF_vars(Deliver)
    /\ WF_vars(Handle)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ sent \in 0..Chunks
    /\ Len(kernel) <= Chunks
    /\ active \in BOOLEAN
    /\ \A i \in 1..Len(mailbox) : mailbox[i][1] \in Kinds
    /\ handled \in 0..Chunks
    /\ work \in Nat
    /\ output \in BOOLEAN
    /\ decoding \in BOOLEAN
    /\ reading \in BOOLEAN
    /\ waiting \in BOOLEAN
    /\ idle \in Nat
    /\ aborted \in BOOLEAN
    /\ stopped \in BOOLEAN
    /\ late \in Nat

\* The mailbox has one message "decode" at most.
MailboxBounded == Count(mailbox, "decode") <= 1

\* The flag of the process tells the truth: it is set when a message
\* "decode" is in the mailbox.
FlagMatchesMailbox == ~stopped => (decoding = (Count(mailbox, "decode") > 0))

\* The decoder keeps the work of one chunk at most: the process does not
\* read its socket while the decoder has work.
InputBounded == work <= MaxWork

\* The work with no output while no reader waits has a limit.
IdleBounded == idle <= MaxIdle

\* An abort waits for the messages before it: one message of the socket,
\* or one message "decode", and one message of the reader. Each one does
\* one unit of work at most.
AbortPrompt == late <= 2

\* The decode of the body ends, the process stops, or the decoder waits
\* for a reader.
DecodeEnds == <>(Finished \/ WaitsForRead)
=============================================================================
