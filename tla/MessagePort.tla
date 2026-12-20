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
(* Each item that the server gives to the listener process has a new tag,   *)
(* and the answer has the tag. Each process of the node can send an answer  *)
(* to the server: with Forge, a different process sends answers. Such a     *)
(* process cannot know a tag of the server. The server takes an answer only *)
(* with the tag of the item that the listener process has.                  *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxMessages,   \* the largest number of messages that port a sends
    MaxTransfers,  \* the largest number of transfers of port b
    Forge,         \* TRUE when a different process sends answers to port b
    Bug            \* "none", or the name of a rule to remove

\* An item of the queue is the number of a message.
Messages == 1..MaxMessages
\* The value of a variable that has no item.
Nil == MaxMessages + 1
\* The largest number of answers that a different process sends.
MaxForges == 2
\* The answers of the listener process.
Kinds == {"done", "returned"}
\* The tags that a different process can send. The tags of the server start
\* at 1. With the bug "counter_tag", the tag is the number of the item, as
\* a counter: a process can send each number.
ForgeTags(next) == IF Bug = "counter_tag" THEN 1..next ELSE {0}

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
    flight_tag,  \* the tag of that item
    next_tag,    \* the last tag that the server made
    tasks,       \* the items in the mailbox of the listener processes
    inbox,       \* the answers on their way to b
    forges,      \* the number of answers that a different process sent
    delivered    \* the events that the listeners of port b got

vars == <<a_open, sent, wire, b_open, started, gen, queue, received, flight,
          flight_tag, next_tag, tasks, inbox, forges, delivered>>

a_vars == <<a_open, sent>>
listener_vars == <<tasks, inbox, forges, delivered>>
tag_vars == <<flight_tag, next_tag>>

Init ==
    /\ a_open = TRUE /\ sent = 0 /\ wire = <<>>
    /\ b_open = TRUE /\ started = FALSE /\ gen = 0
    /\ queue = <<>> /\ received = 0 /\ flight = Nil
    /\ flight_tag = 0 /\ next_tag = 0
    /\ tasks = <<>> /\ inbox = <<>> /\ forges = 0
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
    /\ UNCHANGED tag_vars

\* Port a closes. The messages that it sent stay on their way to port b.
CloseA ==
    /\ a_open
    /\ a_open' = FALSE
    /\ wire' = IF Bug = "close_drops_sent" THEN <<>> ELSE wire
    /\ UNCHANGED <<sent, b_open, started, gen, queue, received, flight>>
    /\ UNCHANGED listener_vars
    /\ UNCHANGED tag_vars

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
    /\ UNCHANGED tag_vars

\* The holder of port b starts the port.
Start ==
    /\ b_open /\ ~started
    /\ started' = TRUE
    /\ UNCHANGED <<wire, b_open, gen, queue, received, flight>>
    /\ UNCHANGED a_vars
    /\ UNCHANGED listener_vars
    /\ UNCHANGED tag_vars

\* The server gives the next item to the listener process, with a new tag.
Pump ==
    /\ b_open /\ started /\ flight = Nil /\ queue # <<>>
    /\ flight' = Head(queue)
    /\ next_tag' = next_tag + 1
    /\ flight_tag' = next_tag + 1
    /\ tasks' = Append(tasks, [item |-> Head(queue), gen |-> gen, tag |-> next_tag + 1])
    /\ queue' = Tail(queue)
    /\ UNCHANGED <<wire, b_open, started, gen, received, inbox, forges, delivered>>
    /\ UNCHANGED a_vars

\* The server gets the next answer. It takes the answer only with the tag of
\* the item that the listener process has, and ignores each other answer.
\* An item that came back goes to the head of the queue.
Answer ==
    /\ b_open /\ inbox # <<>>
    /\ inbox' = Tail(inbox)
    /\ IF flight # Nil /\ Head(inbox).tag = flight_tag
       THEN /\ flight' = Nil
            /\ queue' =
                 IF Head(inbox).kind = "done" \/ Bug = "returned_item_is_lost" THEN queue
                 ELSE IF Bug = "returned_item_to_tail" THEN Append(queue, flight)
                 ELSE <<flight>> \o queue
       ELSE UNCHANGED <<flight, queue>>
    /\ UNCHANGED <<wire, b_open, started, gen, received, tasks, forges, delivered>>
    /\ UNCHANGED tag_vars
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
    /\ UNCHANGED tag_vars

\* Port b closes.
CloseB ==
    /\ b_open
    /\ b_open' = FALSE
    /\ UNCHANGED <<wire, started, gen, queue, received, flight>>
    /\ UNCHANGED a_vars
    /\ UNCHANGED listener_vars
    /\ UNCHANGED tag_vars

-----------------------------------------------------------------------------
\* The listener processes of port b

\* The gate of a listener process is open while its port is open and no
\* transfer moved the port.
GateOpen(g) == b_open /\ g = gen

\* A listener process takes its task. It runs the listeners when its gate is
\* open. If not, it gives the item back. The answer has the tag of the task.
Run ==
    /\ tasks # <<>>
    /\ tasks' = Tail(tasks)
    /\ LET t == Head(tasks) IN
       IF GateOpen(t.gen) \/ Bug = "no_gate"
       THEN /\ delivered' = Append(delivered, t.item)
            /\ inbox' = Append(inbox, [kind |-> "done", tag |-> t.tag])
       ELSE /\ inbox' =
                 IF Bug = "no_answer_at_closed_gate" THEN inbox
                 ELSE Append(inbox, [kind |-> "returned", tag |-> t.tag])
            /\ UNCHANGED delivered
    /\ UNCHANGED <<wire, b_open, started, gen, queue, received, flight, forges>>
    /\ UNCHANGED tag_vars
    /\ UNCHANGED a_vars

\* A different process sends an answer to the server of port b. It can send
\* each tag of ForgeTags.
ForgeAnswer(kind, tag) ==
    /\ Forge /\ forges < MaxForges
    /\ kind \in Kinds /\ tag \in ForgeTags(next_tag)
    /\ forges' = forges + 1
    /\ inbox' = Append(inbox, [kind |-> kind, tag |-> tag])
    /\ UNCHANGED <<wire, b_open, started, gen, queue, received, flight, tasks,
                   delivered>>
    /\ UNCHANGED tag_vars
    /\ UNCHANGED a_vars

Next ==
    \/ Post \/ CloseA
    \/ Receive \/ Start \/ Pump \/ Answer \/ Transfer \/ CloseB
    \/ Run
    \/ \E kind \in Kinds, tag \in ForgeTags(next_tag) : ForgeAnswer(kind, tag)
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
    /\ flight_tag \in 0..next_tag
    /\ forges \in 0..MaxForges
    /\ \A i \in 1..Len(tasks) :
         tasks[i].item \in Messages /\ tasks[i].gen \in 0..MaxTransfers
         /\ tasks[i].tag \in 1..next_tag
    /\ \A i \in 1..Len(inbox) : inbox[i].kind \in Kinds /\ inbox[i].tag \in 0..next_tag

\* The listeners get the messages one time, in the sequence in which port a
\* sent them, and with no message left out.
MessagesInOrder ==
    \A i \in 1..Len(delivered) : delivered[i] = i

\* The answer "done" of the item that the listener process has is on its way.
FlightDone ==
    \E i \in 1..Len(inbox) : inbox[i].kind = "done" /\ inbox[i].tag = flight_tag

\* While port b is open, each message that it got is in one place: in the
\* queue, with the listener process, or delivered. Thus a transfer loses no
\* message.
NothingLost ==
    b_open =>
        received = Len(delivered) + Len(queue)
                   + (IF flight \in Messages /\ ~FlightDone THEN 1 ELSE 0)

\* The listener processes have at most one item. Thus the listeners get the
\* events one at a time, and the server knows the item that they have.
OneTask == Len(tasks) <= 1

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
