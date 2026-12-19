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
(* Thus the module has one channel from each client and one channel from   *)
(* each callback process to the lock manager. The monitor message of a     *)
(* process comes after its other messages. A monitor that the lock manager *)
(* stops sends no message ("flush").                                       *)
(*                                                                          *)
(* A request with `if_available` that is not grantable does not wait: its  *)
(* callback process starts at once with no lock, and settles the promise.  *)
(* A request with `steal` takes the lock from its holders: their promises  *)
(* reject, and their callbacks continue. The signal of a request can abort *)
(* it: the calling process, the lock manager while the request waits, and  *)
(* the callback process until its task starts each see the abort.          *)
(*                                                                          *)
(* A client can stop. The lock manager then removes the requests of the    *)
(* client that wait, and stops the callback processes of the client. It    *)
(* releases a lock when the monitor of its callback process tells that the *)
(* process stopped. A callback process can also stop by an other cause.   *)
(*                                                                          *)
(* The module shows that an exclusive lock has one holder, that no shared  *)
(* lock is held with an exclusive lock, that a running callback holds its  *)
(* lock, that the grants follow the queue, that the requests of a client   *)
(* go in the queue in their sequence, that a request with `if_available`   *)
(* or `steal` does not wait, that an abort ends a request that waits, that *)
(* no callback runs after an abort rejected its promise, that the promise  *)
(* of a lock settles after the release, that the processes of a client     *)
(* that stopped stop, that the lock manager gets no monitor message of a   *)
(* request that it removed, that each request ends, and that an add to the *)
(* queue costs constant time.                                              *)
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
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Requests,      \* the lock requests
    SecondClient,  \* the requests of the client "c2"; the others are of "c1"
    Shared,        \* the requests with the mode "shared"; the others are
                   \* "exclusive"
    Steal,         \* the requests with `steal`
    IfAvailable,   \* the requests with `if_available`
    Signal,        \* the requests with a signal
    Stops,         \* the clients that can stop
    Crashes,       \* the requests whose callback process can stop by an
                   \* other cause
    Loop,          \* TRUE when the clients have an event loop of the host
    Bug            \* "none", or the name of a rule to remove

\* The errors of the method: `steal` only for an exclusive request with no
\* `if_available` and no signal, and `if_available` with no signal.
ASSUME Steal \cap (Shared \cup IfAvailable \cup Signal) = {}
ASSUME IfAvailable \cap Signal = {}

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
    sm,        \* sm[r] is TRUE while the abort message of the signal of r
               \* waits for the lock manager
    aborted,   \* aborted[r] is TRUE when the signal of r aborted
    phase,     \* phase[r] is the callback process of r: "none" (not
               \* started), "task" (waits for its task), "run" (runs the
               \* callback), "nil" (runs the callback with no lock), "end",
               \* or "dead"
    xrej,      \* xrej[r] is TRUE when the callback process of r got the
               \* abort before its task
    xm,        \* xm[r] is the channel from the callback process of r to the
               \* lock manager
    mon,       \* mon[r] is TRUE while the lock manager monitors the
               \* callback process of r
    killed,    \* the requests whose callback process the lock manager stops
    stolen,    \* the requests whose lock a steal took
    outcome,   \* outcome[r] is the promise of r: "none", "fulfilled",
               \* "rejected", or "aborted" (rejected with the abort reason)
    gone,      \* the clients whose stop the lock manager got
    crashed,   \* TRUE when the lock manager got a monitor message that it
               \* does not know: the lock manager then stops
    made,      \* the new cells of the queue that the last add of a request
               \* to the queue made
    shared,    \* the count of the shared locks that the lock manager keeps
               \* with the held locks
    known      \* known[c] is the requests of client c that the lock manager
               \* keeps for the stop of c

vars == <<alive, called, cm, entered, queue, held, unavail, msub, sm, aborted,
          phase, xrej, xm, mon, killed, stolen, outcome, gone, crashed, made,
          shared, known>>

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

\* The steps "lock request is grantable", for the first request of the
\* queue. A shared lock needs no held exclusive lock: the count of the
\* shared locks is the count of the held locks. The lock manager does not
\* read the held locks.
Grantable(r) ==
    IF Mode(r) = "exclusive"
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

\* The places of the queue that the lock manager can grant.
GrantPlaces == {i \in 1..Len(queue) : (i = 1 \/ Bug = "grant_any") /\ Grantable(queue[i])}

\* The lock manager grants in the same step as the message that changed the
\* queue: it takes no message while it can grant.
Ready == ~crashed /\ GrantPlaces = {}

\* The new cells of the queue for an add at its end. The queue is a list
\* with links in the index of the lock manager: an add makes one node, and
\* changes the link of the last node. A list with `++` copies each request
\* of the queue: the adds of many requests cost time that grows as the
\* square of their count.
AddCells == IF Bug = "append_copies" THEN Len(queue) + 1 ELSE 1

Init ==
    /\ alive = [c \in Clients |-> TRUE]
    /\ called = <<>>
    /\ cm = [c \in Clients |-> <<>>]
    /\ entered = <<>>
    /\ queue = <<>>
    /\ held = {}
    /\ unavail = {}
    /\ msub = [r \in Requests |-> FALSE]
    /\ sm = [r \in Requests |-> FALSE]
    /\ aborted = [r \in Requests |-> FALSE]
    /\ phase = [r \in Requests |-> "none"]
    /\ xrej = [r \in Requests |-> FALSE]
    /\ xm = [r \in Requests |-> <<>>]
    /\ mon = [r \in Requests |-> FALSE]
    /\ killed = {}
    /\ stolen = {}
    /\ outcome = [r \in Requests |-> "none"]
    /\ gone = {}
    /\ crashed = FALSE
    /\ made = 0
    /\ shared = 0
    /\ known = [c \in Clients |-> {}]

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
    /\ UNCHANGED <<alive, entered, queue, held, unavail, msub, sm, aborted, phase,
                   xrej, xm, mon, killed, stolen, gone, crashed, made, shared, known>>

\* The signal of r aborts. Its subscribers get a message.
Abort(r) ==
    /\ r \in Signal /\ ~aborted[r]
    /\ aborted' = [aborted EXCEPT ![r] = TRUE]
    /\ sm' = [sm EXCEPT ![r] = msub[r]]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, phase,
                   xrej, xm, mon, killed, stolen, outcome, gone, crashed, made, shared,
                   known>>

\* A client stops. The monitor message of the lock manager comes after the
\* requests of the client.
ClientStop(c) ==
    /\ c \in Stops /\ alive[c]
    /\ alive' = [alive EXCEPT ![c] = FALSE]
    /\ cm' = [cm EXCEPT ![c] = Append(@, <<"down", "client">>)]
    /\ UNCHANGED <<called, entered, queue, held, unavail, msub, sm, aborted, phase,
                   xrej, xm, mon, killed, stolen, outcome, gone, crashed, made, shared,
                   known>>

-----------------------------------------------------------------------------
\* The lock manager

\* The grant: the request stops its subscription, and its callback process
\* starts with a monitor. The count of the shared locks changes with the
\* held locks.
MGrant ==
    /\ ~crashed
    /\ \E i \in GrantPlaces :
        LET r == queue[i] IN
        /\ queue' = SubSeq(queue, 1, i - 1) \o SubSeq(queue, i + 1, Len(queue))
        /\ held' = held \cup {r}
        /\ shared' = shared + SharedIn({r})
        /\ known' = IF Bug = "grant_drops_client" THEN Forget(r) ELSE known
        /\ msub' = [msub EXCEPT ![r] = FALSE]
        /\ phase' = [phase EXCEPT ![r] = IF Loop THEN "task" ELSE "run"]
        /\ mon' = [mon EXCEPT ![r] = TRUE]
        /\ xm' = IF Bug = "release_early" /\ ~Loop
                 THEN [xm EXCEPT ![r] = <<<<"release", "outcome">>>>]
                 ELSE xm
    /\ UNCHANGED <<alive, called, cm, entered, unavail, sm, aborted, xrej, killed,
                   stolen, outcome, gone, crashed, made>>

\* The steps of `steal`: the held locks go away, and their promises reject.
\* The lock manager stops the monitors of their callback processes.
MSteal(r) ==
    IF Bug = "steal_keeps_held"
    THEN /\ queue' = <<r>> \o queue
         /\ made' = 1
         /\ known' = [known EXCEPT ![Client(r)] = @ \cup {r}]
         /\ UNCHANGED <<held, unavail, msub, phase, mon, xm, stolen, outcome, shared>>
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
         /\ UNCHANGED <<unavail, msub, phase>>

\* A request with `if_available` waits only when it is grantable at once.
\* Else its callback process starts with no lock.
MIfAvailable(r) ==
    /\ known' = [known EXCEPT ![Client(r)] = @ \cup {r}]
    /\ UNCHANGED shared
    /\ IF Bug = "if_available_waits" \/ (queue = <<>> /\ Grantable(r))
       THEN /\ queue' = Append(queue, r)
            /\ made' = AddCells
            /\ UNCHANGED <<held, unavail, msub, phase, mon, xm, stolen, outcome>>
       ELSE /\ unavail' = unavail \cup {r}
            /\ phase' = [phase EXCEPT ![r] = "nil"]
            /\ mon' = [mon EXCEPT ![r] = TRUE]
            /\ UNCHANGED <<queue, held, msub, xm, stolen, outcome, made>>

\* A request with no option waits in the queue. The lock manager subscribes
\* to its signal.
MEnqueue(r) ==
    /\ queue' = Append(queue, r)
    /\ made' = AddCells
    /\ msub' = [msub EXCEPT ![r] = r \in Signal]
    /\ known' = [known EXCEPT ![Client(r)] = @ \cup {r}]
    /\ UNCHANGED <<held, unavail, phase, mon, xm, stolen, outcome, shared>>

\* The lock manager takes the next request of client c. Its subscription to
\* the signal finds an abort that came after the check of the client.
MRequest(c) ==
    /\ Ready
    /\ \E i \in 1..Len(cm[c]) :
        /\ i = 1 \/ Bug = "any_order"
        /\ cm[c][i][1] = "request"
        /\ LET r == cm[c][i][2] IN
           /\ cm' = [cm EXCEPT ![c] = SubSeq(@, 1, i - 1) \o SubSeq(@, i + 1, Len(@))]
           /\ entered' = Append(entered, r)
           /\ IF r \in Signal /\ aborted[r]
              THEN /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "aborted")]
                   /\ UNCHANGED <<queue, held, unavail, msub, phase, mon, xm, stolen,
                                  made, shared, known>>
              ELSE IF r \in Steal THEN MSteal(r)
              ELSE IF r \in IfAvailable THEN MIfAvailable(r)
              ELSE MEnqueue(r)
    /\ UNCHANGED <<alive, called, sm, aborted, xrej, killed, gone, crashed>>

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
       /\ killed' = IF Bug = "client_stop_keeps" THEN killed
                    ELSE killed \cup (mine \cap (held \cup unavail))
       /\ IF Bug = "client_stop_releases_at_once"
          THEN /\ held' = held \ holding
               /\ shared' = CountWithout(holding)
               /\ mon' = [r \in Requests |-> IF r \in holding THEN FALSE ELSE mon[r]]
               /\ xm' = [r \in Requests |-> IF r \in holding THEN Flush(xm[r]) ELSE xm[r]]
          ELSE UNCHANGED <<held, mon, xm, shared>>
    /\ UNCHANGED <<alive, called, entered, unavail, sm, aborted, phase, xrej, stolen,
                   outcome, crashed, made>>

\* The abort message of the signal of r: the steps "abort the request" for a
\* request that waits.
MSignal(r) ==
    /\ Ready /\ sm[r]
    /\ sm' = [sm EXCEPT ![r] = FALSE]
    /\ IF r \in Range(queue) /\ Bug # "abort_ignored"
       THEN /\ queue' = Remove(queue, {r})
            /\ msub' = [msub EXCEPT ![r] = FALSE]
            /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "aborted")]
            /\ known' = Forget(r)
       ELSE UNCHANGED <<queue, msub, outcome, known>>
    /\ UNCHANGED <<alive, called, cm, entered, held, unavail, aborted, phase, xrej, xm,
                   mon, killed, stolen, gone, crashed, made, shared>>

\* The next message of the callback process of r: its release, or its
\* monitor message. The release of a stolen lock has no effect. A monitor
\* message of a request that the lock manager removed stops the lock
\* manager.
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
                 /\ UNCHANGED <<unavail, crashed>>
            ELSE /\ xm' = [xm EXCEPT ![r] = Tail(@)]
                 /\ UNCHANGED <<held, unavail, mon, outcome, crashed, shared, known>>
       ELSE IF r \notin held \cup unavail
            THEN /\ crashed' = TRUE
                 /\ xm' = [xm EXCEPT ![r] = Tail(@)]
                 /\ UNCHANGED <<held, unavail, mon, outcome, shared, known>>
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
                 /\ UNCHANGED crashed
    /\ UNCHANGED <<alive, called, cm, entered, queue, msub, sm, aborted, phase, xrej,
                   killed, stolen, gone, made>>

-----------------------------------------------------------------------------
\* The callback processes

\* With an event loop, the abort of the signal before the task rejects the
\* promise at once.
XAbort(r) ==
    /\ phase[r] = "task" /\ aborted[r] /\ ~xrej[r]
    /\ xrej' = [xrej EXCEPT ![r] = TRUE]
    /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "aborted")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, sm, aborted,
                   phase, xm, mon, killed, stolen, gone, crashed, made,
                   shared, known>>

\* The task of the lock starts. After an abort, the lock is released and the
\* callback does not run.
XRun(r) ==
    /\ phase[r] = "task"
    /\ IF xrej[r] /\ Bug # "no_abort_check"
       THEN /\ phase' = [phase EXCEPT ![r] = "end"]
            /\ xm' = [xm EXCEPT ![r] = @ \o <<<<"release", "none">>>> \o Exit(r, "normal")]
       ELSE /\ phase' = [phase EXCEPT ![r] = "run"]
            /\ UNCHANGED xm
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, sm, aborted,
                   xrej, mon, killed, stolen, outcome, gone, crashed, made,
                   shared, known>>

\* The result of the callback settles: the process sends the release with
\* the outcome, and stops.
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
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, sm, aborted,
                   xrej, mon, killed, stolen, gone, crashed, made,
                   shared, known>>

\* The callback with no lock ends: the process settles the promise, and
\* stops.
XNil(r) ==
    /\ phase[r] = "nil"
    /\ phase' = [phase EXCEPT ![r] = "end"]
    /\ outcome' = [outcome EXCEPT ![r] = Settle(r, "fulfilled")]
    /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "normal")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, sm, aborted,
                   xrej, mon, killed, stolen, gone, crashed, made,
                   shared, known>>

\* The stop of the lock manager comes to a callback process of a client
\* that stopped. With an event loop of the host, the client is the event
\* loop: a callback process that waits for its task stops this way.
XKilled(r) ==
    /\ r \in killed /\ phase[r] \in {"task", "run", "nil"}
    /\ phase' = [phase EXCEPT ![r] = "dead"]
    /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "abnormal")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, sm, aborted,
                   xrej, mon, killed, stolen, outcome, gone, crashed, made,
                   shared, known>>

\* A callback process stops by an other cause while its callback runs.
Crash(r) ==
    /\ r \in Crashes /\ phase[r] = "run"
    /\ phase' = [phase EXCEPT ![r] = "dead"]
    /\ xm' = [xm EXCEPT ![r] = @ \o Exit(r, "abnormal")]
    /\ UNCHANGED <<alive, called, cm, entered, queue, held, unavail, msub, sm, aborted,
                   xrej, mon, killed, stolen, outcome, gone, crashed, made,
                   shared, known>>

-----------------------------------------------------------------------------

Next ==
    \/ MGrant
    \/ \E c \in Clients : ClientStop(c) \/ MRequest(c) \/ MClientDown(c)
    \/ \E r \in Requests :
          \/ Request(r) \/ Abort(r) \/ MSignal(r) \/ MCallback(r)
          \/ XAbort(r) \/ XRun(r) \/ XEnd(r) \/ XNil(r) \/ XKilled(r) \/ Crash(r)
    \/ UNCHANGED vars

\* The lock manager and the callback processes do their work. Each callback
\* ends.
Fairness ==
    /\ WF_vars(MGrant)
    /\ \A c \in Clients : WF_vars(MRequest(c)) /\ WF_vars(MClientDown(c))
    /\ \A r \in Requests :
          /\ WF_vars(MSignal(r)) /\ WF_vars(MCallback(r))
          /\ WF_vars(XRun(r)) /\ WF_vars(XEnd(r)) /\ WF_vars(XNil(r))
          /\ WF_vars(XKilled(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

Phases == {"none", "task", "run", "nil", "end", "dead"}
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

\* An exclusive lock has one holder.
OneExclusiveHolder == Cardinality({r \in held : Mode(r) = "exclusive"}) <= 1

\* No shared lock is held with an exclusive lock.
NoSharedWithExclusive ==
    (\E r \in held : Mode(r) = "exclusive") => \A r \in held : Mode(r) = "exclusive"

\* A callback runs only while the lock manager holds its lock, or after a
\* steal took the lock.
CallbackHoldsLock == \A r \in Requests : phase[r] = "run" /\ r \notin stolen => r \in held

\* Each grant takes the first request of the queue.
GrantOrder ==
    [][\A r \in Requests : r \notin held /\ r \in held' => queue # <<>> /\ r = Head(queue)]_vars

\* The requests of a client go to the lock manager in the sequence of the
\* calls.
ClientOrder ==
    \A i, j \in 1..Len(called) :
        (i < j /\ Client(called[i]) = Client(called[j]) /\ called[j] \in Range(entered))
        => \E k, l \in 1..Len(entered) : k < l /\ entered[k] = called[i] /\ entered[l] = called[j]

\* A request with `if_available` or `steal` does not wait.
NoWaitForOptions ==
    \A r \in IfAvailable \cup Steal :
        r \in Range(queue) => r = Head(queue) /\ Grantable(r)

\* A steal rejects the promises of the locks that it takes.
StolenRejected == \A r \in stolen : outcome[r] = "rejected"

\* After the lock manager got the stop of a client, each callback process of
\* the client that runs has a stop on its way.
ClientProcessesStop ==
    \A r \in Requests :
        Client(r) \in gone /\ phase[r] \in {"task", "run", "nil"} /\ r \notin stolen
        => r \in killed

\* The lock manager gets no monitor message of a request that it removed.
ManagerRuns == ~crashed

\* No callback runs after an abort rejected its promise.
NoCallbackAfterAbort == \A r \in Requests : phase[r] = "run" => outcome[r] # "aborted"

\* An abort message ends a request that waits.
AbortEndsWait ==
    [][\A r \in Requests :
          sm[r] /\ ~sm'[r] /\ r \in Range(queue)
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

\* Each request that a client sent settles, or its client stopped.
NoLostRequest ==
    \A r \in Requests :
        r \in Range(called) ~> (outcome[r] # "none" \/ ~alive[Client(r)])

\* At the end, no lock is held and no request waits.
AllReleased == <>[](held = {} /\ queue = <<>> /\ unavail = {})
=============================================================================
