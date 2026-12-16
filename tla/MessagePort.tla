----------------------------- MODULE MessagePort -----------------------------
(* The two ports of one channel of Web.MessageChannel.                      *)
(*                                                                          *)
(* The module shows the messages from port a to port b. Port b has the port *)
(* message queue of the HTML Standard: it keeps the messages until it       *)
(* starts. A transfer moves port b to a new holder: the port gets a new     *)
(* listener process, and it does not deliver until its new holder starts    *)
(* it.                                                                      *)
(*                                                                          *)
(* The server of a port keeps the queue. The listener process fires the     *)
(* events of the items: it runs the listeners, which a store keeps (see     *)
(* EventTarget.tla). The server gives one item at a time to the listener    *)
(* process, and waits for its answer. A listener process that a transfer or *)
(* a close stopped gives the item back.                                     *)
(*                                                                          *)
(* A port does not tell the other port that it closes: the HTML Standard    *)
(* has no event for it. Port b delivers the messages that port a sent       *)
(* before its close.                                                        *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxMessages,   \* the largest number of messages that port a sends
    MaxTransfers,  \* the largest number of transfers of port b
    Bug            \* "none", or the name of a rule to remove

\* An item of the queue is the number of a message.
Messages == 1..MaxMessages
\* The value of a variable that has no item.
Nil == MaxMessages + 1

VARIABLES
    a_open,      \* TRUE while port a is open
    sent,        \* the number of messages that port a sent
    wire,        \* the messages from port a that port b did not get
    b_open,      \* TRUE while port b is open
    started,     \* TRUE after the holder of port b started the port
    gen,         \* the number of transfers of port b
    queue,       \* the port message queue of port b
    received,    \* the number of messages that port b got
    flight,      \* the item that the listener process has, or Nil
    task,        \* the item in the mailbox of the listener process, or Nil
    task_gen,    \* the listener process that has the task
    answer,      \* the answer of the listener process on its way to b
    delivered    \* the events that the listeners of port b got

vars == <<a_open, sent, wire, b_open, started, gen, queue, received, flight,
          task, task_gen, answer, delivered>>

a_vars == <<a_open, sent>>
listener_vars == <<task, task_gen, answer, delivered>>

Init ==
    /\ a_open = TRUE /\ sent = 0 /\ wire = <<>>
    /\ b_open = TRUE /\ started = FALSE /\ gen = 0
    /\ queue = <<>> /\ received = 0 /\ flight = Nil
    /\ task = Nil /\ task_gen = 0 /\ answer = "none"
    /\ delivered = <<>>

-----------------------------------------------------------------------------
\* Port a

\* A process sends a message on port a. A message to a port that closed is
\* lost: port b does not take it.
Post ==
    /\ a_open /\ sent < MaxMessages
    /\ sent' = sent + 1
    /\ wire' = Append(wire, sent + 1)
    /\ UNCHANGED <<a_open, b_open, started, gen, queue, received, flight>>
    /\ UNCHANGED listener_vars

\* Port a closes. The messages that it sent stay on their way to port b.
CloseA ==
    /\ a_open
    /\ a_open' = FALSE
    /\ wire' = IF Bug = "close_drops_sent" THEN <<>> ELSE wire
    /\ UNCHANGED <<sent, b_open, started, gen, queue, received, flight>>
    /\ UNCHANGED listener_vars

-----------------------------------------------------------------------------
\* The server of port b

\* The server gets the next message from port a, and puts it into the queue.
Receive ==
    /\ b_open /\ wire # <<>>
    /\ wire' = Tail(wire)
    /\ queue' = Append(queue, Head(wire))
    /\ received' = received + 1
    /\ UNCHANGED <<a_open, sent, b_open, started, gen, flight>>
    /\ UNCHANGED listener_vars

\* The holder of port b starts the port.
Start ==
    /\ b_open /\ ~started
    /\ started' = TRUE
    /\ UNCHANGED <<wire, b_open, gen, queue, received, flight>>
    /\ UNCHANGED a_vars
    /\ UNCHANGED listener_vars

\* The server gives the next item to the listener process.
Pump ==
    /\ b_open /\ started /\ flight = Nil /\ queue # <<>>
    /\ flight' = Head(queue)
    /\ task' = Head(queue)
    /\ task_gen' = gen
    /\ queue' = Tail(queue)
    /\ UNCHANGED <<wire, b_open, started, gen, received, answer, delivered>>
    /\ UNCHANGED a_vars

\* The server gets the answer of the listener process. An item that came
\* back goes to the head of the queue.
Answer ==
    /\ b_open /\ answer # "none"
    /\ answer' = "none"
    /\ flight' = Nil
    /\ queue' =
         IF answer = "done" \/ Bug = "returned_item_is_lost" THEN queue
         ELSE IF Bug = "returned_item_to_tail" THEN Append(queue, flight)
         ELSE <<flight>> \o queue
    /\ UNCHANGED <<wire, b_open, started, gen, received, task, task_gen,
                   delivered>>
    /\ UNCHANGED a_vars

\* A transfer moves port b to a new holder. The port gets a new listener
\* process, and it waits for a start. The queue stays.
Transfer ==
    /\ b_open /\ gen < MaxTransfers
    /\ gen' = gen + 1
    /\ started' = FALSE
    /\ UNCHANGED <<wire, b_open, queue, received, flight>>
    /\ UNCHANGED a_vars
    /\ UNCHANGED listener_vars

\* Port b closes.
CloseB ==
    /\ b_open
    /\ b_open' = FALSE
    /\ UNCHANGED <<wire, started, gen, queue, received, flight>>
    /\ UNCHANGED a_vars
    /\ UNCHANGED listener_vars

-----------------------------------------------------------------------------
\* The listener processes of port b

\* The gate of a listener process is open while its port is open and no
\* transfer moved the port.
GateOpen(g) == b_open /\ g = gen

\* A listener process takes its task. It runs the listeners when its gate is
\* open. If not, it gives the item back.
Run ==
    /\ task # Nil
    /\ task' = Nil
    /\ IF GateOpen(task_gen) \/ Bug = "no_gate"
       THEN /\ delivered' = Append(delivered, task)
            /\ answer' = "done"
       ELSE /\ answer' = IF Bug = "no_answer_at_closed_gate" THEN answer ELSE "returned"
            /\ UNCHANGED delivered
    /\ UNCHANGED <<wire, b_open, started, gen, queue, received, flight, task_gen>>
    /\ UNCHANGED a_vars

Next ==
    \/ Post \/ CloseA
    \/ Receive \/ Start \/ Pump \/ Answer \/ Transfer \/ CloseB
    \/ Run
    \/ UNCHANGED vars

\* The processes do their work. A user does an operation or does not.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Receive) /\ WF_vars(Pump) /\ WF_vars(Answer) /\ WF_vars(Run)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ a_open \in BOOLEAN
    /\ sent \in 0..MaxMessages
    /\ b_open \in BOOLEAN /\ started \in BOOLEAN
    /\ gen \in 0..MaxTransfers
    /\ received \in 0..MaxMessages
    /\ flight \in Messages \cup {Nil}
    /\ task \in Messages \cup {Nil}
    /\ task_gen \in 0..MaxTransfers
    /\ answer \in {"none", "done", "returned"}

\* The listeners get the messages one time, in the sequence in which port a
\* sent them, and with no message left out.
MessagesInOrder ==
    \A i \in 1..Len(delivered) : delivered[i] = i

\* While port b is open, each message that it got is in one place: in the
\* queue, with the listener process, or delivered. Thus a transfer loses no
\* message.
NothingLost ==
    b_open =>
        received = Len(delivered) + Len(queue)
                   + (IF flight \in Messages /\ answer # "done" THEN 1 ELSE 0)

\* While port b is open, each message that port a sent is on its way, or
\* port b got it. Thus the close of port a loses no message.
SentNotLost == b_open => sent = received + Len(wire)

\* A port that closed delivers no event.
NoEventAfterClose == [][~b_open => delivered' = delivered]_vars

\* The listeners get a message only from a port that started.
MessageOnlyAfterStart ==
    [][Len(delivered') > Len(delivered) => started]_vars

\* A port that started, and that stays with its holder, delivers each
\* message that it got, also after the close of port a.
Idle == wire = <<>> /\ queue = <<>> /\ flight = Nil
Drains == []<>(~b_open \/ ~started \/ Idle)
=============================================================================
