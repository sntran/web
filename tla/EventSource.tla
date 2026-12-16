----------------------------- MODULE EventSource -----------------------------
(* One Web.EventSource: the steps "processing model" of the HTML Standard   *)
(* (section 9.2.3), as the process of the event source does them.          *)
(*                                                                           *)
(* The ready state is an :atomics cell. The process of the event source     *)
(* changes it with a compare-exchange. close/1 writes CLOSED in the calling *)
(* process, and then sends a message: the process does other steps before   *)
(* it gets that message. The variable phase is the connection of the       *)
(* process:                                                                  *)
(*                                                                           *)
(*   "fetching" - the fetch runs, and the response did not come;            *)
(*   "reading"  - the body of the response comes;                           *)
(*   "waiting"  - the wait before the next fetch: a timer of the process;   *)
(*   "idle"     - no connection: the connection failed, or the close came   *)
(*                in a step that changed the ready state;                   *)
(*   "stopped"  - the process stopped.                                      *)
(*                                                                           *)
(* Each action of the network (a response, an event of the body, the end of *)
(* the body, a network error) is the step of the process that gets its      *)
(* message. The listeners run in that step.                                 *)
(*                                                                           *)
(* The wait before a new connection is a number of reconnection times. An   *)
(* attempt fails when its fetch gives a network error before a response.    *)
(* The first failed attempt waits one reconnection time; each next failed   *)
(* attempt in a row doubles the wait, up to Cap reconnection times. A       *)
(* response that opens the connection starts the count again. A line or    *)
(* the data of an event that is larger than the limit of the setting        *)
(* event_source_max_event_size fails the connection.                        *)
(*                                                                           *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                       *)
EXTENDS Naturals, Sequences

CONSTANTS
    Ids,          \* the values of the fields id of the stream; "" clears the ID
    MaxFetches,   \* the largest number of fetches
    MaxEvents,    \* the largest number of blocks of the streams
    Cap,          \* the longest wait of the backoff, in reconnection times
    Bug           \* "none", or the name of a rule to remove

VARIABLES
    ready,        \* the ready state: "connecting", "open", or "closed"
    phase,        \* the connection of the process: see above
    fetches,      \* the number of fetches that run
    timer,        \* TRUE while the timer of the reconnection runs
    events,       \* the events that the listeners got, in sequence: the
                  \* type, and the last event ID of a message
    lastId,       \* the last event ID string of the event source
    streamId,     \* the ID that the last field id of the streams gave
    header,       \* the header Last-Event-ID of the request, or ""
    requests,     \* the requests: <<header, last event ID string>> of each
    blocks,       \* the number of blocks of the streams
    closeCalled,  \* TRUE after close/1 returned
    closeSent,    \* TRUE while the message of close/1 is in the mailbox
    refused,      \* TRUE after a failure of the connection
    failures,     \* the count of failed attempts in a row of the process
    wait,         \* the time of the last wait, in reconnection times
    lastFailed    \* TRUE when the last attempt failed (for the properties)

vars == <<ready, phase, fetches, timer, events, lastId, streamId, header,
          requests, blocks, closeCalled, closeSent, refused, failures, wait,
          lastFailed>>

RECURSIVE Pow2(_)
Pow2(n) == IF n = 0 THEN 1 ELSE 2 * Pow2(n - 1)

Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b

\* The wait after `n` failed attempts in a row, in reconnection times.
Delay(n) ==
    CASE Bug = "no_backoff" -> 1
      [] Bug = "no_cap" -> Pow2(Max(n - 1, 0))
      [] OTHER -> Max(1, Min(Pow2(Max(n - 1, 0)), Cap))

Init ==
    /\ ready = "connecting"
    /\ phase = "fetching"
    /\ fetches = 1
    /\ timer = FALSE
    /\ events = <<>>
    /\ lastId = ""
    /\ streamId = ""
    /\ header = ""
    /\ requests = <<<<"", "">>>>
    /\ blocks = 0
    /\ closeCalled = FALSE
    /\ closeSent = FALSE
    /\ refused = FALSE
    /\ failures = 0
    /\ wait = 1
    /\ lastFailed = FALSE

\* The process does a step: it did not stop.
Running == phase # "stopped"

\* The steps "announce the connection": a compare-exchange from CONNECTING.
\* A ready state of CLOSED gives no event.
Announce ==
    IF ready = "connecting" \/ Bug = "open_after_close"
    THEN /\ ready' = "open"
         /\ events' = Append(events, <<"open", "">>)
    ELSE UNCHANGED <<ready, events>>

\* The steps "fail the connection": a compare-exchange from the ready state
\* `from` to CLOSED. The process does not connect again.
FailSteps(from) ==
    /\ IF ready = from
       THEN /\ ready' = "closed"
            /\ events' = Append(events, <<"error", "">>)
       ELSE UNCHANGED <<ready, events>>
    /\ phase' = "idle"
    /\ fetches' = 0
    /\ UNCHANGED timer

\* The steps "reestablish the connection" from the ready state `from`: the
\* fetch ends, the event error fires, and the wait starts. Its time comes
\* from `n`, the count of failed attempts after the step. A ready state of
\* CLOSED stops the two tasks.
Reestablish(from, n) ==
    /\ fetches' = IF Bug = "keep_fetch" /\ from = "open" THEN fetches ELSE 0
    /\ IF ready = from
       THEN /\ ready' = IF Bug = "no_connecting_on_error" THEN ready ELSE "connecting"
            /\ events' = Append(events, <<"error", "">>)
            /\ phase' = "waiting"
            /\ timer' = TRUE
            /\ wait' = Delay(n)
       ELSE /\ phase' = "idle"
            /\ UNCHANGED <<ready, events, timer, wait>>

\* The response is the status 200 with the MIME type text/event-stream. The
\* count of failed attempts starts again.
RespondOk ==
    /\ Running /\ phase = "fetching"
    /\ Announce
    /\ phase' = "reading"
    /\ failures' = IF Bug = "no_reset" THEN failures ELSE 0
    /\ lastFailed' = FALSE
    /\ UNCHANGED <<fetches, timer, lastId, streamId, header, requests, blocks,
                   closeCalled, closeSent, refused, wait>>

\* A different response fails the connection.
RespondBad ==
    /\ Running /\ phase = "fetching"
    /\ refused' = TRUE
    /\ IF Bug = "reconnect_after_fail" THEN Reestablish("connecting", failures) ELSE FailSteps("connecting")
    /\ IF Bug = "reconnect_after_fail" THEN TRUE ELSE UNCHANGED wait
    /\ UNCHANGED <<lastId, streamId, header, requests, blocks, closeCalled, closeSent,
                   failures, lastFailed>>

\* A network error before the response is a failed attempt: it
\* reestablishes the connection.
NetworkError ==
    /\ Running /\ phase = "fetching"
    /\ failures' = failures + 1
    /\ lastFailed' = TRUE
    /\ Reestablish("connecting", failures + 1)
    /\ UNCHANGED <<lastId, streamId, header, requests, blocks, closeCalled, closeSent,
                   refused>>

\* A network error that each attempt gives again, such as a URL that is not
\* HTTP(S): it fails the connection.
Futile ==
    /\ Running /\ phase = "fetching"
    /\ FailSteps("connecting")
    /\ UNCHANGED <<lastId, streamId, header, requests, blocks, closeCalled, closeSent,
                   refused, failures, wait, lastFailed>>

\* The steps "dispatch the event" for a block with data. `id` is the value
\* of its field id, or "none" for a block with no field id. The last event
\* ID string changes, then the event fires unless the ready state is CLOSED.
\* A body that ended gives no more blocks: its process stopped.
Message(id) ==
    /\ Running /\ blocks < MaxEvents
    /\ phase = "reading" \/ (Bug = "stale_body" /\ phase = "waiting")
    /\ blocks' = blocks + 1
    /\ lastId' = IF id = "none" THEN lastId ELSE id
    /\ streamId' = IF id = "none" THEN streamId ELSE id
    /\ events' = IF ready # "closed" \/ Bug = "event_after_close"
                 THEN Append(events, <<"message", lastId'>>)
                 ELSE events
    /\ UNCHANGED <<ready, phase, fetches, timer, header, requests, closeCalled,
                   closeSent, refused, failures, wait, lastFailed>>

\* A block with a field id and no data: the last event ID string changes
\* (step 1 of "dispatch the event"), and no event fires (step 2).
NoData(id) ==
    /\ Running /\ phase = "reading" /\ blocks < MaxEvents
    /\ blocks' = blocks + 1
    /\ lastId' = IF Bug = "id_after_empty_check" THEN lastId ELSE id
    /\ streamId' = id
    /\ UNCHANGED <<ready, phase, fetches, timer, events, header, requests,
                   closeCalled, closeSent, refused, failures, wait, lastFailed>>

\* The end of the body, or a network error in the body.
BodyEnd ==
    /\ Running /\ phase = "reading"
    /\ Reestablish("open", failures)
    /\ UNCHANGED <<lastId, streamId, header, requests, blocks, closeCalled, closeSent,
                   refused, failures, lastFailed>>

\* A line or the data of an event that is larger than the limit: the steps
\* "fail the connection". A new connection would give the same stream.
TooLarge ==
    /\ Running /\ phase = "reading"
    /\ refused' = TRUE
    /\ IF Bug = "reconnect_after_too_large" THEN Reestablish("open", failures) ELSE FailSteps("open")
    /\ IF Bug = "reconnect_after_too_large" THEN TRUE ELSE UNCHANGED wait
    /\ UNCHANGED <<lastId, streamId, header, requests, blocks, closeCalled, closeSent,
                   failures, lastFailed>>

\* The end of the wait: a fetch of the request if the ready state is still
\* CONNECTING, with the header Last-Event-ID when the last event ID string
\* is not empty. The header stays in the request.
Timeout ==
    /\ Running /\ phase = "waiting" /\ timer
    /\ Len(requests) < MaxFetches
    /\ timer' = FALSE
    /\ IF ready = "connecting" \/ Bug = "no_ready_check"
       THEN /\ header' = IF lastId # "" /\ Bug # "no_last_event_id" THEN lastId ELSE header
            /\ requests' = Append(requests, <<header', lastId>>)
            /\ fetches' = fetches + 1
            /\ phase' = "fetching"
       ELSE /\ phase' = "idle"
            /\ UNCHANGED <<header, requests, fetches>>
    /\ UNCHANGED <<ready, events, lastId, streamId, blocks, closeCalled, closeSent,
                   refused, failures, wait, lastFailed>>

\* close/1 in a process: CLOSED, then the message. A second call does the
\* same.
Close ==
    /\ ~closeCalled
    /\ ready' = "closed"
    /\ closeCalled' = TRUE
    /\ closeSent' = Running
    /\ UNCHANGED <<phase, fetches, timer, events, lastId, streamId, header,
                   requests, blocks, refused, failures, wait, lastFailed>>

\* The process gets the message of close/1: it stops the fetch and the
\* timer, and stops.
HandleClose ==
    /\ closeSent /\ Running /\ Bug # "close_ignored"
    /\ closeSent' = FALSE
    /\ phase' = "stopped"
    /\ fetches' = 0
    /\ timer' = (Bug = "timer_after_close" /\ timer)
    /\ UNCHANGED <<ready, events, lastId, streamId, header, requests, blocks,
                   closeCalled, refused, failures, wait, lastFailed>>

\* The holder stopped: the process writes CLOSED, stops the fetch and the
\* timer, and stops.
HolderStops ==
    /\ Running
    /\ ready' = "closed"
    /\ phase' = "stopped"
    /\ fetches' = 0
    /\ timer' = FALSE
    /\ closeSent' = FALSE
    /\ UNCHANGED <<events, lastId, streamId, header, requests, blocks, closeCalled,
                   refused, failures, wait, lastFailed>>

Next ==
    \/ RespondOk \/ RespondBad \/ NetworkError \/ Futile
    \/ \E id \in Ids \cup {"none"} : Message(id)
    \/ \E id \in Ids : NoData(id)
    \/ BodyEnd \/ TooLarge \/ Timeout \/ Close \/ HandleClose \/ HolderStops
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars /\ WF_vars(HandleClose)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ ready \in {"connecting", "open", "closed"}
    /\ phase \in {"fetching", "reading", "waiting", "idle", "stopped"}
    /\ fetches \in 0..2
    /\ timer \in BOOLEAN
    /\ lastId \in Ids
    /\ header \in Ids
    /\ blocks \in 0..MaxEvents
    /\ failures \in 0..MaxFetches
    /\ wait \in 1..Pow2(MaxFetches)

\* At each time one fetch at most runs.
OneFetch == fetches <= 1

\* The ready state agrees with the connection.
ReadyState ==
    /\ phase \in {"fetching", "waiting"} => ready \in {"connecting", "closed"}
    /\ phase = "reading" => ready \in {"open", "closed"}

\* The last event ID string is the value of the last field id, also of a
\* block with no data.
IdFollowsStream == lastId = streamId

\* The request of each new connection has the header Last-Event-ID with the
\* last event ID string, when it is not empty.
LastEventIdSent ==
    \A i \in 1..Len(requests) :
        requests[i][2] # "" => requests[i][1] = requests[i][2]

\* The type of the last event open or error before position j.
Before(j) ==
    LET is == {i \in 1..(j - 1) : events[i][1] \in {"open", "error"}}
    IN IF is = {} THEN "none"
       ELSE events[CHOOSE i \in is : \A k \in is : k <= i][1]

\* The events come in the sequence of the Standard: a message only while
\* the connection is open, and open only at the start or after an error.
EventOrder ==
    \A j \in 1..Len(events) :
        /\ events[j][1] = "open" => Before(j) \in {"none", "error"}
        /\ events[j][1] = "message" => Before(j) = "open"

\* No event fires after close/1 returned, or after the process stopped.
NoEventAfterClose ==
    [][(closeCalled \/ ~Running) => events' = events]_vars

\* A failure of the connection gives no other request: a response that is
\* not an event stream, or a line or an event that is too large.
NoReconnectAfterFail ==
    [][refused => requests' = requests]_vars

\* No request after close/1 returned.
NoFetchAfterClose ==
    [][closeCalled => requests' = requests]_vars

\* A process that stopped has no fetch and no timer.
StoppedIsClean == ~Running => (fetches = 0 /\ ~timer)

\* After close/1, the process stops.
CloseStops == closeCalled ~> ~Running

\* The first wait after a connection that opened is one reconnection time.
WaitAfterOpen == (phase = "waiting" /\ ~lastFailed) => wait = 1

\* The backoff: a failed attempt after a failed attempt doubles the wait, up
\* to Cap reconnection times. The first failed attempt waits one
\* reconnection time.
Backoff ==
    [][(phase = "fetching" /\ phase' = "waiting" /\ lastFailed')
       => wait' = IF lastFailed THEN Min(2 * wait, Cap) ELSE 1]_vars

\* The backoff stops at Cap reconnection times.
WaitBound == wait <= Cap
=============================================================================
