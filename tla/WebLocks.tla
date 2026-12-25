------------------------------ MODULE WebLocks ------------------------------
(* The lock manager of the Web Locks API, and the callback processes of its *)
(* locks: see Web.Internal.LockManager.                                     *)
(*                                                                          *)
(* The requests are for one name: the lock manager keeps each name apart.  *)
(* A client sends each request to the lock manager. A request that waits   *)
(* is in the queue of the lock manager, with no process. At the grant, the *)
(* lock manager starts the callback process of the request, and monitors   *)
(* it. The callback process runs the callback (with an event loop of the   *)
(* host, in a task of the loop), and sends the release when the result of  *)
(* the callback settles. The lock manager releases the lock, and then      *)
(* settles the promise of the request.                                     *)
(*                                                                          *)
(* The order of messages is fixed only for one sender and one receiver.    *)
(* Thus the module has one channel from each client, from each callback    *)
(* process, and from the process of each signal to the lock manager, and   *)
(* the subscription of the lock manager that waits at the process of each  *)
(* signal. The monitor message of a process comes after its other          *)
(* messages. A monitor that the lock manager stops sends no message        *)
(* ("flush").                                                              *)
(*                                                                          *)
(* A request with `if_available` that is not grantable does not wait: its  *)
(* callback process starts at once with no lock, and settles the promise.  *)
(* A request with `steal` takes the lock from its holders: their promises  *)
(* reject, and their callbacks continue. The signal of a request can abort *)
(* it: the calling process, the lock manager while the request waits, and  *)
(* the callback process until its task starts each see the abort.          *)
(*                                                                          *)
(* The calling process does the check of an aborted signal, and keeps the   *)
(* process of the signal until the subscription of the lock manager (see    *)
(* LazySignal.tla for the keep). The lock manager sends its subscription    *)
(* to the process of the signal, and puts the request in the queue at       *)
(* once: it does not wait for the answer. The process of a signal in        *)
(* Silent does not answer (for example, it is suspended). The answer        *)
(* "aborted" ends a request that waits, as an abort message does. The       *)
(* answer "ok" has the token of the subscription: the cast that stops the   *)
(* subscription must have it. When the lock manager stops a subscription    *)
(* before the answer, it sends that cast when the answer "ok" comes: the    *)
(* request does not wait any more. Thus each subscription of the lock       *)
(* manager ends at the process of the signal.                               *)
(*                                                                          *)
(* A client can stop. The lock manager then removes the requests of the    *)
(* client that wait, and stops the callback processes of the client. It    *)
(* releases a lock when the monitor of its callback process tells that the *)
(* process stopped. A callback process can also stop by an other cause.   *)
(*                                                                          *)
(* With Forge, a different process sends messages to the lock manager: a   *)
(* message of a different form, a monitor message of a monitor that the    *)
(* lock manager did not make, and an abort message of a signal that did    *)
(* not abort. The lock manager ignores them.                               *)
(*                                                                          *)
(* With Kill, the lock manager can stop one time (an exit with the reason  *)
(* `:kill`). Its supervisor starts a new lock manager with no state. The   *)
(* messages to the old lock manager go away, and the requests that waited  *)
(* go away. The lock manager links each callback process at its spawn:     *)
(* each callback process of the old lock manager gets an exit signal. A    *)
(* callback process registers, and then examines its lock manager: when    *)
(* the lock manager stopped, the callback does not run. The new lock       *)
(* manager monitors each registered callback process, and grants no lock   *)
(* until each of them sent its release or stopped (the "fence").           *)
(*                                                                          *)
(* The module shows that an exclusive lock has one holder, that no shared  *)
(* lock is held with an exclusive lock, that no two callbacks run with an  *)
(* exclusive lock (also across a stop of the lock manager), that a running *)
(* callback holds its lock, that the grants follow the queue, that the     *)
(* requests of a client go in the queue in their sequence, that a request  *)
(* with `if_available` or `steal` does not wait, that an abort ends a      *)
(* request that waits, that only the abort of the signal ends a request    *)
(* with "aborted", that no callback runs after an abort rejected its       *)
(* promise, that the promise of a lock settles after the release, that the *)
(* processes of a client that stopped stop, that the lock manager gets no  *)
(* monitor message of a request that it removed, that a message of a       *)
(* different process does not stop the lock manager, that each request     *)
(* ends (also with a signal that does not answer), that each subscription *)
(* of the lock manager ends at the process of the signal, and that an add  *)
(* to the queue costs constant time.                                       *)
(*                                                                          *)
(* The lock manager keeps the count of the shared locks with the held      *)
(* locks of a name, and the requests of each client. Thus a grant, a       *)
(* release, and the stop of a client do not read the other locks. The      *)
(* module shows that the count is the count of the held shared locks, and  *)
(* that the requests of each client are the requests that the lock manager *)
(* knows for it.                                                           *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one *)
(* rule of the design.                                                     *)
EXTENDS Naturals, Integers, Sequences, FiniteSets

CONSTANTS
    Requests,      \* the lock requests
    SecondClient,  \* the requests of the client "c2"; the others are of "c1"
    Shared,        \* the requests with the mode "shared"; the others are
                   \* "exclusive"
    Steal,         \* the requests with `steal`
    IfAvailable,   \* the requests with `if_available`
    Signal,        \* the requests with a signal
    Silent,        \* the requests whose signal process does not answer
    Stops,         \* the clients that can stop
    Crashes,       \* the requests whose callback process can stop by an
                   \* other cause
    Loop,          \* TRUE when the clients have an event loop of the host
    Forge,         \* TRUE when a different process sends messages to the
                   \* lock manager
    Kill,          \* TRUE when the lock manager can stop one time
    Bug            \* "none", or the name of a rule to remove

\* The errors of the method: `steal` only for an exclusive request with no
\* `if_available` and no signal, and `if_available` with no signal.
ASSUME Steal \cap (Shared \cup IfAvailable \cup Signal) = {}
ASSUME IfAvailable \cap Signal = {}
ASSUME Silent \subseteq Signal

Clients == {"c1", "c2"}
Client(r) == IF r \in SecondClient THEN "c2" ELSE "c1"
Mode(r) == IF r \in Shared THEN "shared" ELSE "exclusive"

VARIABLES
    alive,     \* alive[c] is TRUE while client c runs
    called,    \* the requests that the clients sent, in their sequence
    cm,        \* cm[c] is the channel from client c to the lock manager
    entered,   \* the requests that the lock manager got, in their sequence
    queue,     \* the lock request queue
    held,      \* the held lock set
    unavail,   \* the requests with `if_available` that got no lock, while
               \* the lock manager monitors their callback process
    msub,      \* msub[r] is TRUE while the lock manager subscribes to the
               \* signal of r
    ss,        \* ss[r] is TRUE while the subscription of the lock manager
               \* waits at the process of the signal of r
    sub,       \* sub[r] is TRUE while the process of the signal of r has
               \* the lock manager as a subscriber
    sc,        \* sc[r] is the channel from the process of the signal of r
               \* to the lock manager: the answer "ok" (with the token) or
               \* "aborted", and the abort message "abort"
    block,     \* the request whose answer the lock manager waits for, or
               \* "none"
    aborted,   \* aborted[r] is TRUE when the signal of r aborted
    phase,     \* phase[r] is the callback process of r: "none" (not
               \* started), "start" and "half" (the two steps before the
               \* callback), "task" (waits for its task), "run" (runs the
               \* callback), "nil" (runs the callback with no lock), "end",
               \* or "dead"
    nolock,    \* the requests whose callback process got no lock
    xrej,      \* xrej[r] is TRUE when the callback process of r got the
               \* abort before its task
    xm,        \* xm[r] is the channel from the callback process of r to the
               \* lock manager
    mon,       \* mon[r] is TRUE while the lock manager monitors the
               \* callback process of r
    killed,    \* the requests whose callback process gets an exit signal
    stolen,    \* the requests whose lock a steal took
    outcome,   \* outcome[r] is the promise of r: "none", "fulfilled",
               \* "rejected", or "aborted" (rejected with the abort reason)
    gone,      \* the clients whose stop the lock manager got
    crashed,   \* TRUE when a message of a different process stopped the
               \* lock manager
    stale,     \* TRUE when the lock manager got a monitor message of its
               \* own for a request that it removed
    made,      \* the new cells of the queue that the last add of a request
               \* to the queue made
    shared,    \* the count of the shared locks that the lock manager keeps
               \* with the held locks
    known,     \* known[c] is the requests of client c that the lock manager
               \* keeps for the stop of c
    gen,       \* the generation of the lock manager: 0, and 1 after a stop
    born,      \* born[r] is the generation of the lock manager that started
               \* the callback process of r, or -1
    reg,       \* the requests whose callback process registered
    fenced,    \* the callback processes of the old lock manager that the
               \* new lock manager waits for
    lost       \* the requests that went away with the old lock manager

vars == <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
          block, aborted, phase, nolock, xrej, xm, mon, killed, stolen, outcome,
          gone, crashed, stale, made, shared, known, gen, born, reg, fenced,
          lost>>

\* The variables of the stop of the lock manager.
kvars == <<gen, born, reg, fenced, lost>>

Range(s) == {s[i] : i \in DOMAIN s}

\* The sequence s with no element of the set S.
RECURSIVE Remove(_, _)
Remove(s, S) ==
    IF s = <<>> THEN <<>>
    ELSE IF Head(s) \in S THEN Remove(Tail(s), S)
    ELSE <<Head(s)>> \o Remove(Tail(s), S)

\* A monitor that stops removes its message from the channel. The monitor
\* message is the last message of a process.
Flush(s) == IF s # <<>> /\ s[Len(s)][1] = "down" THEN SubSeq(s, 1, Len(s) - 1) ELSE s

\* The monitor message of the callback process of r, when it stops.
Exit(r, reason) == IF mon[r] THEN <<<<"down", reason>>>> ELSE <<>>

\* A promise settles one time: a later settle has no effect.
Settle(r, value) == IF outcome[r] = "none" THEN value ELSE outcome[r]

\* The callback processes of the old lock manager stop the grants.
Fenced == fenced # {} /\ Bug # "no_fence"

\* The steps "lock request is grantable", for the first request of the
\* queue. A shared lock needs no held exclusive lock: the count of the
\* shared locks is the count of the held locks. The lock manager does not
\* read the held locks.
Grantable(r) ==
    /\ ~Fenced
    /\ IF Mode(r) = "exclusive"
       THEN held = {} \/ Bug = "exclusive_ignores_held"
       ELSE Cardinality(held) = shared \/ Bug = "shared_ignores_exclusive"

SharedIn(S) == Cardinality({s \in S : Mode(s) = "shared"})

\* The count of the shared locks when the held locks S go away. The lock
\* manager removes the name, and its count, with its last held lock.
CountWithout(S) ==
    IF held \ S = {} THEN 0
    ELSE IF Bug = "release_keeps_count" THEN shared
    ELSE shared - SharedIn(S)

\* The lock manager knows the request r no more.
Forget(r) == [known EXCEPT ![Client(r)] = @ \ {r}]

\* The lock manager has the token of the subscription of r: the answer "ok"
\* came, or no answer "ok" can come.
HasToken(r) == ~ss[r] /\ "ok" \notin Range(sc[r])

\* The lock manager stops its subscription to the signal of r. The cast
\* that stops it has the token. With no token, the call of the
\* subscription waits, and the lock manager sends the cast when the answer
\* "ok" comes (see MSignal).
Unsub(r) ==
    /\ ss' = ss
    /\ sub' = IF HasToken(r) THEN [sub EXCEPT ![r] = FALSE] ELSE sub

\* The places of the queue that the lock manager can grant.
GrantPlaces == {i \in 1..Len(queue) : (i = 1 \/ Bug = "grant_any") /\ Grantable(queue[i])}

\* The lock manager grants in the same step as the message that changed the
\* queue: it takes no message while it can grant. While it waits for the
\* answer of a signal, it takes no other message.
Ready == ~crashed /\ GrantPlaces = {} /\ block = "none"

\* The new cells of the queue for an add at its end. The queue is a list
\* with links in the index of the lock manager: an add makes one node, and
\* changes the link of the last node. A list with `++` copies each request
\* of the queue: the adds of many requests cost time that grows as the
\* square of their count.
AddCells == IF Bug = "append_copies" THEN Len(queue) + 1 ELSE 1

\* The phase of a callback process after its start: with Kill, it does two
\* steps before its callback.
Started(r) ==
    IF r \in nolock THEN "nil" ELSE IF Loop THEN "task" ELSE "run"

LivePhases == {"start", "half", "task", "run", "nil"}

Init ==
    /\ alive = [c \in Clients |-> TRUE]
    /\ called = <<>>
    /\ cm = [c \in Clients |-> <<>>]
    /\ entered = <<>>
    /\ queue = <<>>
    /\ held = {}
    /\ unavail = {}
    /\ msub = [r \in Requests |-> FALSE]
    /\ ss = [r \in Requests |-> FALSE]
    /\ sub = [r \in Requests |-> FALSE]
    /\ sc = [r \in Requests |-> <<>>]
    /\ block = "none"
    /\ aborted = [r \in Requests |-> FALSE]
    /\ phase = [r \in Requests |-> "none"]
    /\ nolock = {}
    /\ xrej = [r \in Requests |-> FALSE]
    /\ xm = [r \in Requests |-> <<>>]
    /\ mon = [r \in Requests |-> FALSE]
    /\ killed = {}
    /\ stolen = {}
    /\ outcome = [r \in Requests |-> "none"]
    /\ gone = {}
    /\ crashed = FALSE
    /\ stale = FALSE
    /\ made = 0
    /\ shared = 0
    /\ known = [c \in Clients |-> {}]
    /\ gen = 0
    /\ born = [r \in Requests |-> -1]
    /\ reg = {}
    /\ fenced = {}
    /\ lost = {}

-----------------------------------------------------------------------------
\* The clients and the signals

\* A client calls request. The calling process does the check of the
\* signal, and sends the request.
Request(r) ==
    /\ r \notin Range(called) /\ outcome[r] = "none" /\ alive[Client(r)]
    /\ IF r \in Signal /\ aborted[r]
       THEN /\ outcome' = [outcome EXCEPT ![r] = "aborted"]
            /\ UNCHANGED <<called, cm>>
       ELSE /\ called' = Append(called, r)
            /\ cm' = [cm EXCEPT ![Client(r)] = Append(@, <<"request", r>>)]
            /\ UNCHANGED outcome
    /\ UNCHANGED <<alive, entered, queue, held, unavail, msub, ss, sub, sc, block,
                   aborted, phase, nolock, xrej, xm, mon, killed, stolen, gone,
                   crashed, stale, made, shared, known>>
    /\ UNCHANGED kvars

\* The signal of r aborts. Its subscribers get a message. The abort is a
\* call to the process of the signal: a process that does not answer does
\* not abort.
Abort(r) ==
    /\ r \in Signal \ Silent /\ ~aborted[r]
    /\ aborted' = [aborted EXCEPT ![r] = TRUE]
    /\ sc' = [sc EXCEPT ![r] = IF sub[r] THEN Append(@, "abort") ELSE @]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub,
                   block, phase, nolock, xrej, xm, mon, killed, stolen, outcome,
                   gone, crashed, stale, made, shared, known>>
    /\ UNCHANGED kvars

\* The process of the signal of r answers the subscription, and adds the
\* subscriber when the signal did not abort.
SignalStep(r) ==
    /\ r \notin Silent /\ ss[r]
    /\ ss' = [ss EXCEPT ![r] = FALSE]
    /\ sub' = [sub EXCEPT ![r] = ~aborted[r]]
    /\ sc' = [sc EXCEPT ![r] = Append(@, IF aborted[r] THEN "aborted" ELSE "ok")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, block,
                   aborted, phase, nolock, xrej, xm, mon, killed, stolen, outcome,
                   gone, crashed, stale, made, shared, known>>
    /\ UNCHANGED kvars

\* A client stops. The monitor message of the lock manager comes after the
\* requests of the client.
ClientStop(c) ==
    /\ c \in Stops /\ alive[c]
    /\ alive' = [alive EXCEPT ![c] = FALSE]
    /\ cm' = [cm EXCEPT ![c] = Append(@, <<"down", "client">>)]
    /\ UNCHANGED <<called, entered, queue, held, unavail, msub, ss, sub, sc, block,
                   aborted, phase, nolock, xrej, xm, mon, killed, stolen, outcome,
                   gone, crashed, stale, made, shared, known>>
    /\ UNCHANGED kvars

-----------------------------------------------------------------------------
\* The lock manager

\* The grant: the request stops its subscription, and its callback process
\* starts with a link and a monitor. The count of the shared locks changes
\* with the held locks.
MGrant ==
    /\ ~crashed
    /\ \E i \in GrantPlaces :
        LET r == queue[i] IN
        /\ queue' = SubSeq(queue, 1, i - 1) \o SubSeq(queue, i + 1, Len(queue))
        /\ held' = held \cup {r}
        /\ shared' = shared + SharedIn({r})
        /\ known' = IF Bug = "grant_drops_client" THEN Forget(r) ELSE known
        /\ msub' = [msub EXCEPT ![r] = FALSE]
        /\ Unsub(r)
        /\ phase' = [phase EXCEPT ![r] = IF Kill THEN "start" ELSE Started(r)]
        /\ born' = [born EXCEPT ![r] = gen]
        /\ mon' = [mon EXCEPT ![r] = TRUE]
        /\ xm' = IF Bug = "release_early" /\ ~Loop
                 THEN [xm EXCEPT ![r] = <<<<"release", "outcome">>>>]
                 ELSE xm
    /\ UNCHANGED <<alive, called, cm, entered, unavail, sc, block, aborted,
                   nolock, xrej, killed, stolen, outcome, gone, crashed, stale,
                   made, gen, reg, fenced, lost>>

\* The steps of `steal`: the held locks go away, and their promises reject.
\* The lock manager stops the monitors of their callback processes.
MSteal(r) ==
    IF Bug = "steal_keeps_held"
    THEN /\ queue' = <<r>> \o queue
         /\ made' = 1
         /\ known' = [known EXCEPT ![Client(r)] = @ \cup {r}]
         /\ UNCHANGED <<held, unavail, msub, ss, phase, nolock, born, mon, xm, stolen,
                        outcome, shared>>
    ELSE /\ queue' = <<r>> \o queue
         /\ made' = 1
         /\ held' = {}
         /\ shared' = 0
         /\ known' = [c \in Clients |->
                         (known[c] \ held) \cup (IF c = Client(r) THEN {r} ELSE {})]
         /\ stolen' = stolen \cup held
         /\ outcome' = [s \in Requests |->
                          IF s \in held /\ Bug # "steal_no_reject"
                          THEN Settle(s, "rejected") ELSE outcome[s]]
         /\ mon' = [s \in Requests |-> IF s \in held /\ Bug # "no_flush" THEN FALSE ELSE mon[s]]
         /\ xm' = [s \in Requests |-> IF s \in held /\ Bug # "no_flush" THEN Flush(xm[s]) ELSE xm[s]]
         /\ UNCHANGED <<unavail, msub, ss, phase, nolock, born>>

\* A request with `if_available` waits only when it is grantable at once.
\* Else its callback process starts with no lock.
MIfAvailable(r) ==
    /\ known' = [known EXCEPT ![Client(r)] = @ \cup {r}]
    /\ UNCHANGED <<shared, msub, ss>>
    /\ IF Bug = "if_available_waits" \/ (queue = <<>> /\ Grantable(r))
       THEN /\ queue' = Append(queue, r)
            /\ made' = AddCells
            /\ UNCHANGED <<held, unavail, phase, nolock, born, mon, xm, stolen, outcome>>
       ELSE /\ unavail' = unavail \cup {r}
            /\ nolock' = nolock \cup {r}
            /\ phase' = [phase EXCEPT ![r] = IF Kill THEN "start" ELSE "nil"]
            /\ born' = [born EXCEPT ![r] = gen]
            /\ mon' = [mon EXCEPT ![r] = TRUE]
            /\ UNCHANGED <<queue, held, xm, stolen, outcome, made>>

\* A request with no option waits in the queue. The lock manager sends its
\* subscription to the signal, and does not wait for the answer.
MEnqueue(r) ==
    /\ queue' = Append(queue, r)
    /\ made' = AddCells
    /\ msub' = [msub EXCEPT ![r] = r \in Signal]
    /\ ss' = [ss EXCEPT ![r] = r \in Signal]
    /\ known' = [known EXCEPT ![Client(r)] = @ \cup {r}]
    /\ UNCHANGED <<held, unavail, phase, nolock, born, mon, xm, stolen, outcome, shared>>

\* The lock manager takes the next request of client c.
MRequest(c) ==
    /\ Ready
    /\ \E i \in 1..Len(cm[c]) :
        /\ i = 1 \/ Bug = "any_order"
        /\ cm[c][i][1] = "request"
        /\ LET r == cm[c][i][2] IN
           /\ cm' = [cm EXCEPT ![c] = SubSeq(@, 1, i - 1) \o SubSeq(@, i + 1, Len(@))]
           /\ entered' = Append(entered, r)
           /\ block' = IF Bug = "wait_subscribe" /\ r \in Signal THEN r ELSE block
           /\ IF r \in Steal THEN MSteal(r)
              ELSE IF r \in IfAvailable THEN MIfAvailable(r)
              ELSE MEnqueue(r)
    /\ UNCHANGED <<alive, called, sub, sc, aborted, xrej, killed, gone, crashed, stale,
                   gen, reg, fenced, lost>>

\* The client c stopped: its requests that wait go away, and its callback
\* processes stop. Their locks are released at their monitor messages. The
\* lock manager finds the requests of c in the requests that it knows for
\* c, and forgets c.
MClientDown(c) ==
    /\ Ready
    /\ cm[c] # <<>> /\ Head(cm[c])[1] = "down"
    /\ cm' = [cm EXCEPT ![c] = Tail(@)]
    /\ gone' = gone \cup {c}
    /\ known' = [known EXCEPT ![c] = {}]
    /\ LET mine == known[c]
           waiting == mine \cap Range(queue)
           holding == mine \cap held
       IN
       /\ queue' = Remove(queue, waiting)
       /\ msub' = [r \in Requests |-> IF r \in waiting THEN FALSE ELSE msub[r]]
       /\ ss' = ss
       /\ sub' = [r \in Requests |-> IF r \in waiting /\ HasToken(r) THEN FALSE ELSE sub[r]]
       /\ killed' = IF Bug = "client_stop_keeps" THEN killed
                    ELSE killed \cup (mine \cap (held \cup unavail))
       /\ IF Bug = "client_stop_releases_at_once"
          THEN /\ held' = held \ holding
               /\ shared' = CountWithout(holding)
               /\ mon' = [r \in Requests |-> IF r \in holding THEN FALSE ELSE mon[r]]
               /\ xm' = [r \in Requests |-> IF r \in holding THEN Flush(xm[r]) ELSE xm[r]]
          ELSE UNCHANGED <<held, mon, xm, shared>>
    /\ UNCHANGED <<alive, called, entered, unavail, sc, block, aborted, phase,
                   nolock, xrej, stolen, outcome, crashed, stale, made>>
    /\ UNCHANGED kvars

\* The next message of the process of the signal of r: an answer, or an
\* abort message. The answer "aborted" and the abort message do the steps
\* "abort the request" for a request that waits. The answer "ok" for a
\* subscription that the lock manager stopped makes it send the cast with
\* the token. While the lock manager waits for the answer of r, it takes
\* only that answer.
MSignal(r) ==
    /\ ~crashed /\ GrantPlaces = {} /\ block \in {"none", r}
    /\ sc[r] # <<>>
    /\ sc' = [sc EXCEPT ![r] = Tail(@)]
    /\ block' = IF Head(sc[r]) # "abort" THEN "none" ELSE block
    /\ IF Head(sc[r]) # "ok" /\ r \in Range(queue) /\ Bug # "abort_ignored"
       THEN /\ queue' = Remove(queue, {r})
            /\ msub' = [msub EXCEPT ![r] = FALSE]
            /\ Unsub(r)
            /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "aborted")]
            /\ known' = Forget(r)
       ELSE /\ sub' = IF Head(sc[r]) = "ok" /\ ~msub[r] /\ Bug # "drop_answer"
                      THEN [sub EXCEPT ![r] = FALSE] ELSE sub
            /\ UNCHANGED <<queue, msub, ss, outcome, known>>
    /\ UNCHANGED <<alive, called, cm, entered, held, unavail, aborted, phase,
                   nolock, xrej, xm, mon, killed, stolen, gone, crashed, stale, made,
                   shared>>
    /\ UNCHANGED kvars

\* The next message of the callback process of r: its release, or its
\* monitor message. The release of a stolen lock has no effect. A callback
\* process of the old lock manager settles its promise at its release, and
\* rejects it at its stop. A monitor message of a request that the lock
\* manager removed has no effect.
MCallback(r) ==
    /\ Ready /\ xm[r] # <<>>
    /\ LET m == Head(xm[r]) IN
       IF m[1] = "release"
       THEN IF r \in held
            THEN /\ held' = held \ {r}
                 /\ shared' = CountWithout({r})
                 /\ known' = Forget(r)
                 /\ mon' = [mon EXCEPT ![r] = Bug = "no_flush" /\ @]
                 /\ xm' = [xm EXCEPT ![r] = IF Bug = "no_flush" THEN Tail(@) ELSE Flush(Tail(@))]
                 /\ outcome' = IF m[2] = "outcome"
                               THEN [outcome EXCEPT ![r] = Settle(r, "fulfilled")]
                               ELSE outcome
                 /\ UNCHANGED <<unavail, stale, fenced>>
            ELSE IF r \in fenced
            THEN /\ fenced' = fenced \ {r}
                 /\ mon' = [mon EXCEPT ![r] = FALSE]
                 /\ xm' = [xm EXCEPT ![r] = Flush(Tail(@))]
                 /\ outcome' = IF m[2] = "outcome"
                               THEN [outcome EXCEPT ![r] = Settle(r, "fulfilled")]
                               ELSE outcome
                 /\ UNCHANGED <<held, unavail, stale, shared, known>>
            ELSE /\ xm' = [xm EXCEPT ![r] = Tail(@)]
                 /\ UNCHANGED <<held, unavail, mon, outcome, stale, shared, known, fenced>>
       ELSE IF r \in fenced
            THEN /\ fenced' = fenced \ {r}
                 /\ xm' = [xm EXCEPT ![r] = Tail(@)]
                 /\ mon' = [mon EXCEPT ![r] = FALSE]
                 /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "rejected")]
                 /\ UNCHANGED <<held, unavail, stale, shared, known>>
       ELSE IF r \notin held \cup unavail
            THEN /\ stale' = TRUE
                 /\ xm' = [xm EXCEPT ![r] = Tail(@)]
                 /\ UNCHANGED <<held, unavail, mon, outcome, shared, known, fenced>>
            ELSE /\ xm' = [xm EXCEPT ![r] = Tail(@)]
                 /\ mon' = [mon EXCEPT ![r] = FALSE]
                 /\ IF Bug = "down_keeps_lock" /\ r \in held
                    THEN UNCHANGED <<held, shared, known>>
                    ELSE /\ held' = held \ {r}
                         /\ shared' = CountWithout({r} \cap held)
                         /\ known' = Forget(r)
                 /\ unavail' = unavail \ {r}
                 /\ outcome' = IF m[2] = "abnormal"
                               THEN [outcome EXCEPT ![r] = Settle(r, "rejected")]
                               ELSE outcome
                 /\ UNCHANGED <<stale, fenced>>
    /\ UNCHANGED <<alive, called, cm, entered, queue, msub, ss, sub, sc, block, aborted,
                   phase, nolock, xrej, killed, stolen, gone, crashed, made, gen, born,
                   reg, lost>>

\* A message of a different process: a message of a different form, or a
\* monitor message of a monitor that the lock manager did not make. The
\* lock manager ignores it. A call of a different form gets an error answer:
\* the answer goes to the caller, and the lock manager changes no variable.
MStray ==
    /\ Forge /\ Ready
    /\ IF Bug = "stray_stops" THEN crashed' = TRUE ELSE UNCHANGED crashed
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, phase, nolock, xrej, xm, mon, killed, stolen, outcome,
                   gone, stale, made, shared, known>>
    /\ UNCHANGED kvars

\* An abort message of the signal of r from a different process, while the
\* signal did not abort. The state of the signal is not "aborted": the lock
\* manager ignores the message.
MForgedAbort(r) ==
    /\ Forge /\ Ready /\ r \in Signal /\ ~aborted[r]
    /\ IF Bug = "forged_abort" /\ r \in Range(queue)
       THEN /\ queue' = Remove(queue, {r})
            /\ msub' = [msub EXCEPT ![r] = FALSE]
            /\ Unsub(r)
            /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "aborted")]
            /\ known' = Forget(r)
       ELSE UNCHANGED <<queue, msub, ss, sub, outcome, known>>
    /\ UNCHANGED <<alive, called, cm, entered, held, unavail, sc, block, aborted,
                   phase, nolock, xrej, xm, mon, killed, stolen, gone, crashed, stale,
                   made, shared>>
    /\ UNCHANGED kvars

\* The lock manager stops with the reason `:kill`, and its supervisor
\* starts a new lock manager. The messages to the old lock manager go away,
\* and the processes of the signals remove it as a subscriber. Each
\* callback process of the old lock manager that has the link gets an exit
\* signal. The new lock manager reads the registry, and monitors each
\* callback process that it finds there. Each request that did not settle,
\* and that has no process in the registry, goes away.
MKill ==
    /\ Kill /\ gen = 0 /\ ~crashed
    /\ LET doomed == {r \in Requests : phase[r] \in LivePhases}
           found == IF Bug = "no_fence" THEN {} ELSE {r \in reg : phase[r] \in LivePhases}
       IN
       /\ gen' = 1
       /\ killed' = killed \cup doomed
       /\ fenced' = found
       /\ mon' = [r \in Requests |-> r \in found]
       /\ lost' = {r \in Range(called) : outcome[r] = "none"} \ found
    /\ cm' = [c \in Clients |-> <<>>]
    /\ xm' = [r \in Requests |-> <<>>]
    /\ ss' = [r \in Requests |-> FALSE]
    /\ sc' = [r \in Requests |-> <<>>]
    /\ sub' = [r \in Requests |-> FALSE]
    /\ msub' = [r \in Requests |-> FALSE]
    /\ queue' = <<>>
    /\ held' = {}
    /\ unavail' = {}
    /\ shared' = 0
    /\ known' = [c \in Clients |-> {}]
    /\ block' = "none"
    /\ made' = 0
    /\ UNCHANGED <<alive, called, entered, aborted, phase, nolock, xrej, stolen, outcome,
                   gone, crashed, stale, born, reg>>

-----------------------------------------------------------------------------
\* The callback processes

\* The first step of a callback process: it registers. With the Bug
\* "check_first", it examines its lock manager first.
XFirst(r) ==
    /\ phase[r] = "start"
    /\ IF Bug = "check_first"
       THEN /\ phase' = [phase EXCEPT ![r] = IF born[r] = gen THEN "half" ELSE "dead"]
            /\ xm' = IF born[r] = gen THEN xm ELSE [xm EXCEPT ![r] = @ \o Exit(r, "normal")]
            /\ UNCHANGED reg
       ELSE /\ phase' = [phase EXCEPT ![r] = "half"]
            /\ reg' = reg \cup {r}
            /\ UNCHANGED xm
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, nolock, xrej, mon, killed, stolen, outcome, gone,
                   crashed, stale, made, shared, known, gen, born, fenced, lost>>

\* The second step: the process examines its lock manager, and runs its
\* callback only when that lock manager runs.
XSecond(r) ==
    /\ phase[r] = "half"
    /\ IF Bug = "check_first"
       THEN /\ phase' = [phase EXCEPT ![r] = Started(r)]
            /\ reg' = reg \cup {r}
            /\ UNCHANGED xm
       ELSE IF born[r] = gen \/ Bug = "no_alive_check"
       THEN /\ phase' = [phase EXCEPT ![r] = Started(r)]
            /\ UNCHANGED <<xm, reg>>
       ELSE /\ phase' = [phase EXCEPT ![r] = "dead"]
            /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "normal")]
            /\ UNCHANGED reg
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, nolock, xrej, mon, killed, stolen, outcome, gone,
                   crashed, stale, made, shared, known, gen, born, fenced, lost>>

\* With an event loop, the abort of the signal before the task rejects the
\* promise at once.
XAbort(r) ==
    /\ phase[r] = "task" /\ aborted[r] /\ ~xrej[r]
    /\ xrej' = [xrej EXCEPT ![r] = TRUE]
    /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "aborted")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, phase, nolock, xm, mon, killed, stolen, gone, crashed,
                   stale, made, shared, known>>
    /\ UNCHANGED kvars

\* The task of the lock starts. After an abort, the lock is released and the
\* callback does not run.
XRun(r) ==
    /\ phase[r] = "task"
    /\ IF xrej[r] /\ Bug # "no_abort_check"
       THEN /\ phase' = [phase EXCEPT ![r] = "end"]
            /\ xm' = [xm EXCEPT ![r] = @ \o <<<<"release", "none">>>> \o Exit(r, "normal")]
       ELSE /\ phase' = [phase EXCEPT ![r] = "run"]
            /\ UNCHANGED xm
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, nolock, xrej, mon, killed, stolen, outcome, gone,
                   crashed, stale, made, shared, known>>
    /\ UNCHANGED kvars

\* The result of the callback settles: the process removes its link, sends
\* the release with the outcome, and stops.
XEnd(r) ==
    /\ phase[r] = "run"
    /\ phase' = [phase EXCEPT ![r] = "end"]
    /\ CASE Bug = "holder_settles" ->
              /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "fulfilled")]
              /\ xm' = [xm EXCEPT ![r] = @ \o <<<<"release", "none">>>> \o Exit(r, "normal")]
         [] Bug = "release_early" /\ ~Loop ->
              /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "normal")]
              /\ UNCHANGED outcome
         [] OTHER ->
              /\ xm' = [xm EXCEPT ![r] = @ \o <<<<"release", "outcome">>>> \o Exit(r, "normal")]
              /\ UNCHANGED outcome
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, nolock, xrej, mon, killed, stolen, gone, crashed, stale,
                   made, shared, known>>
    /\ UNCHANGED kvars

\* The callback with no lock ends: the process settles the promise, and
\* stops.
XNil(r) ==
    /\ phase[r] = "nil"
    /\ phase' = [phase EXCEPT ![r] = "end"]
    /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "fulfilled")]
    /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "normal")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, nolock, xrej, mon, killed, stolen, gone, crashed, stale,
                   made, shared, known>>
    /\ UNCHANGED kvars

\* An exit signal comes to a callback process: from the lock manager at the
\* stop of its client, or through the link at the stop of the lock
\* manager. With an event loop of the host, the client is the event loop:
\* a callback process that waits for its task stops this way.
XKilled(r) ==
    /\ r \in killed /\ phase[r] \in LivePhases
    /\ phase' = [phase EXCEPT ![r] = "dead"]
    /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "abnormal")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, nolock, xrej, mon, killed, stolen, outcome, gone,
                   crashed, stale, made, shared, known>>
    /\ UNCHANGED kvars

\* A callback process stops by an other cause while its callback runs.
Crash(r) ==
    /\ r \in Crashes /\ phase[r] = "run"
    /\ phase' = [phase EXCEPT ![r] = "dead"]
    /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "abnormal")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, ss, sub, sc,
                   block, aborted, nolock, xrej, mon, killed, stolen, outcome, gone,
                   crashed, stale, made, shared, known>>
    /\ UNCHANGED kvars

-----------------------------------------------------------------------------

Next ==
    \/ MGrant \/ MStray \/ MKill
    \/ \E c \in Clients : ClientStop(c) \/ MRequest(c) \/ MClientDown(c)
    \/ \E r \in Requests :
          \/ Request(r) \/ Abort(r) \/ SignalStep(r) \/ MSignal(r) \/ MCallback(r)
          \/ MForgedAbort(r)
          \/ XFirst(r) \/ XSecond(r) \/ XAbort(r) \/ XRun(r) \/ XEnd(r) \/ XNil(r)
          \/ XKilled(r) \/ Crash(r)
    \/ UNCHANGED vars

\* The lock manager, the processes of the signals, and the callback
\* processes do their work. Each callback ends.
Fairness ==
    /\ WF_vars(MGrant)
    /\ \A c \in Clients : WF_vars(MRequest(c)) /\ WF_vars(MClientDown(c))
    /\ \A r \in Requests :
          /\ WF_vars(SignalStep(r)) /\ WF_vars(MSignal(r)) /\ WF_vars(MCallback(r))
          /\ WF_vars(XFirst(r)) /\ WF_vars(XSecond(r))
          /\ WF_vars(XRun(r)) /\ WF_vars(XEnd(r)) /\ WF_vars(XNil(r))
          /\ WF_vars(XKilled(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

Phases == {"none", "start", "half", "task", "run", "nil", "end", "dead"}
Outcomes == {"none", "fulfilled", "rejected", "aborted"}

TypeOK ==
    /\ alive \in [Clients -> BOOLEAN]
    /\ Range(queue) \subseteq Requests
    /\ held \subseteq Requests
    /\ unavail \subseteq IfAvailable
    /\ phase \in [Requests -> Phases]
    /\ outcome \in [Requests -> Outcomes]
    /\ killed \subseteq Requests
    /\ stolen \subseteq Requests
    /\ gone \subseteq Clients
    /\ made \in Nat
    /\ shared \in Nat
    /\ known \in [Clients -> SUBSET Requests]
    /\ block \in Requests \cup {"none"}
    /\ gen \in {0, 1}
    /\ fenced \subseteq reg

\* An exclusive lock has one holder.
OneExclusiveHolder == Cardinality({r \in held : Mode(r) = "exclusive"}) <= 1

\* No shared lock is held with an exclusive lock.
NoSharedWithExclusive ==
    (\E r \in held : Mode(r) = "exclusive") => \A r \in held : Mode(r) = "exclusive"

\* No two callbacks run while one of them has an exclusive lock, also when
\* one of them is a callback of the old lock manager.
Exclusion ==
    \A r, s \in Requests :
        r # s /\ phase[r] = "run" /\ phase[s] = "run" /\ r \notin stolen /\ s \notin stolen
        => Mode(r) = "shared" /\ Mode(s) = "shared"

\* A callback of the lock manager runs only while the lock manager holds
\* its lock, or after a steal took the lock.
CallbackHoldsLock ==
    \A r \in Requests : phase[r] = "run" /\ r \notin stolen /\ born[r] = gen => r \in held

\* Each grant takes the first request of the queue.
GrantOrder ==
    [][\A r \in Requests : r \notin held /\ r \in held' => queue # <<>> /\ r = Head(queue)]_vars

\* The requests of a client go to the lock manager in the sequence of the
\* calls. A request that went away with the old lock manager has no place.
ClientOrder ==
    \A i, j \in 1..Len(called) :
        (i < j /\ Client(called[i]) = Client(called[j]) /\ called[j] \in Range(entered)
         /\ called[i] \notin lost)
        => \E k, l \in 1..Len(entered) : k < l /\ entered[k] = called[i] /\ entered[l] = called[j]

\* A request with `if_available` or `steal` does not wait, except for the
\* fence: a steal then waits at the start of the queue.
NoWaitForOptions ==
    \A r \in IfAvailable \cup Steal :
        r \in Range(queue) => r = Head(queue) /\ (Grantable(r) \/ Fenced)

\* A steal rejects the promises of the locks that it takes.
StolenRejected == \A r \in stolen : outcome[r] = "rejected"

\* After the lock manager got the stop of a client, each callback process of
\* the client that runs has a stop on its way.
ClientProcessesStop ==
    \A r \in Requests :
        Client(r) \in gone /\ phase[r] \in LivePhases /\ r \notin stolen
        => r \in killed

\* A message of a different process does not stop the lock manager.
ManagerRuns == ~crashed

\* The lock manager gets no monitor message of a request that it removed.
NoStaleMonitor == ~stale

\* No callback runs after an abort rejected its promise.
NoCallbackAfterAbort == \A r \in Requests : phase[r] = "run" => outcome[r] # "aborted"

\* Only the abort of its signal rejects a promise with the abort reason.
AbortOnlyBySignal == \A r \in Requests : outcome[r] = "aborted" => aborted[r]

\* An abort message, or the answer "aborted", ends a request that waits.
AbortEndsWait ==
    [][\A r \in Requests :
          sc[r] # <<>> /\ Head(sc[r]) \in {"abort", "aborted"} /\ sc'[r] = Tail(sc[r])
          /\ r \in Range(queue) /\ gen' = gen
          => r \notin Range(queue') /\ outcome'[r] = "aborted"]_vars

\* The promise of a request fulfills after the release of its lock.
ReleaseBeforeSettle == \A r \in held : outcome[r] # "fulfilled"

\* The lock manager adds a request to the queue in constant time: an add
\* makes one new cell, whatever the length of the queue.
ConstantAdd == made <= 1

\* The count of the shared locks that the lock manager keeps is the count of
\* the held shared locks. Thus a shared request that reads the count finds
\* each held exclusive lock.
SharedCount == shared = SharedIn(held)

\* The lock manager knows each request of a client that waits, holds its
\* lock, or got no lock while its callback runs, and no other request, until
\* it gets the stop of the client. Thus the stop of a client finds each of
\* its requests.
ClientIndex ==
    \A c \in Clients \ gone :
        known[c] = {r \in Range(queue) \cup held \cup unavail : Client(r) = c}

\* Each request that a client sent settles, or its client stopped, or it
\* went away with the old lock manager.
NoLostRequest ==
    \A r \in Requests :
        r \in Range(called) ~> (outcome[r] # "none" \/ ~alive[Client(r)] \/ r \in lost)

\* Each subscription that the lock manager stopped ends at the process of
\* the signal, also when the lock manager stopped it before the answer.
SubscriptionEnds == \A r \in Requests : (~msub[r] /\ sub[r]) ~> ~sub[r]

\* At the end, no lock is held, no request waits, and the fence is open.
AllReleased == <>[](held = {} /\ queue = <<>> /\ unavail = {} /\ fenced = {})
=============================================================================
