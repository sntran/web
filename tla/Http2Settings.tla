--------------------------- MODULE Http2Settings ---------------------------
(* The SETTINGS frames at the start of the HTTP/2 connection of the client  *)
(* (RFC 9113, sections 3.4 and 6.5.3, and RFC 9218, sections 2.1 and 7.1):  *)
(* see Web.Dispatcher.HTTP.HTTP2.                                           *)
(*                                                                          *)
(* The client connects, and then it sends its SETTINGS frame. The server    *)
(* must acknowledge the frame. The client keeps a time limit for the        *)
(* acknowledgement. The limit starts when the client sends the frame: the   *)
(* time of the connect is not a part of it. The client has no timer. It     *)
(* examines the limit after the frames of each message of the server: when  *)
(* the acknowledgement did not come and the limit is not in the future,     *)
(* the result is a connection error of type SETTINGS_TIMEOUT.               *)
(*                                                                          *)
(* The first frame of the server is a SETTINGS frame. The client keeps the  *)
(* value of SETTINGS_NO_RFC7540_PRIORITIES of that frame: a value in a      *)
(* subsequent frame has no effect. A value that is not 0 or 1, and a        *)
(* PRIORITY_UPDATE frame of the server, are connection errors of type       *)
(* PROTOCOL_ERROR.                                                          *)
(*                                                                          *)
(* The module shows that the client gives SETTINGS_TIMEOUT only at the      *)
(* time limit or after it, and only with no acknowledgement, that each      *)
(* message of the server at the limit or after it, with no                  *)
(* acknowledgement, is a connection error, that the client has no time      *)
(* limit after the acknowledgement, that the value of the first SETTINGS    *)
(* frame stays, and that a PRIORITY_UPDATE frame is always an error.        *)
(*                                                                          *)
(* The conformance test, test/tla/http2_settings_conformance_test.exs,      *)
(* compares each step of the real connection with this module.              *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design.                                                      *)
EXTENDS Integers, Sequences

CONSTANTS
    MaxTime,   \* the last time of the clock
    Lengths,   \* the lengths of the time limit: a number of times, or
               \* NoLimit
    Bug        \* "none", or the name of a rule to remove

\* The time limit of a connection that has none: the connect time limit
\* `:infinity`, and the limit after the acknowledgement.
NoLimit == -1

\* The frames of the server. "settings" has no value of
\* SETTINGS_NO_RFC7540_PRIORITIES, and "settings_0", "settings_1", and
\* "settings_2" have the values 0, 1, and 2. "ack" is the acknowledgement
\* of the SETTINGS frame of the client. "ping" is each frame that these
\* rules do not use.
Frames == {"settings", "settings_0", "settings_1", "settings_2", "ack",
           "priority_update", "ping"}

VARIABLES
    state,     \* the connection of the client: "connecting", "handshaking"
               \* (before the first frame of the server), "open", or "closed"
    clock,     \* the time
    deadline,  \* the client: the time limit for the acknowledgement, or
               \* NoLimit
    due,       \* the protocol: the time of the SETTINGS frame of the client
               \* plus the length of the limit, or NoLimit
    acked,     \* the protocol: the server sent the acknowledgement
    error,     \* the code of the connection error of the client, or "none"
    kept,      \* the client: the value of SETTINGS_NO_RFC7540_PRIORITIES of
               \* the server, "0" or "1"
    first,     \* the protocol: the value of the first SETTINGS frame of the
               \* server, or "none" before that frame
    missed,    \* TRUE after a message at the limit or after it, with no
               \* acknowledgement, that gave no connection error
    updated    \* TRUE after a message with a PRIORITY_UPDATE frame that
               \* gave no connection error

vars == <<state, clock, deadline, due, acked, error, kept, first, missed, updated>>

Init ==
    /\ state = "connecting"
    /\ clock = 0
    /\ deadline = NoLimit
    /\ due = NoLimit
    /\ acked = FALSE
    /\ error = "none"
    /\ kept = "0"
    /\ first = "none"
    /\ missed = FALSE
    /\ updated = FALSE

\* The time goes on. No step of the client reads the clock here: the
\* client has no timer.
Tick ==
    /\ state /= "closed"
    /\ clock < MaxTime
    /\ clock' = clock + 1
    /\ UNCHANGED <<state, deadline, due, acked, error, kept, first, missed, updated>>

\* The connect ended, and the client sends its SETTINGS frame. The time
\* limit has the length l, and starts now. The connect started at the
\* time 0.
Start(l) ==
    /\ state = "connecting"
    /\ state' = "handshaking"
    /\ due' = IF l = NoLimit THEN NoLimit ELSE clock + l
    /\ deadline' = CASE l = NoLimit /\ Bug = "no_limit_is_zero" -> clock
                     [] l = NoLimit -> NoLimit
                     [] Bug = "limit_from_connect" -> l
                     [] OTHER -> clock + l
    /\ UNCHANGED <<clock, acked, error, kept, first, missed, updated>>

-----------------------------------------------------------------------------
\* The frames of a message

\* The data of the client that a frame can change.
Client(s, d, k, e) == [state |-> s, deadline |-> d, kept |-> k, error |-> e]

\* A connection error: the client sends GOAWAY with the code, and closes.
Fail(c, code) == Client("closed", c.deadline, c.kept, code)

\* A SETTINGS frame that the codec does not refuse.
IsSettings(f) == f \in {"settings", "settings_0", "settings_1"}

\* The value of SETTINGS_NO_RFC7540_PRIORITIES of a SETTINGS frame: 0 for
\* a frame that does not have the setting.
Value(f) == IF f = "settings_1" THEN "1" ELSE "0"

\* The client after the frame f. After a connection error, the client
\* uses no more frames of the message.
Handle(c, f) ==
    CASE c.error /= "none" ->
           c
      [] f = "settings_2" ->
           Fail(c, "protocol_error")
      [] c.state = "handshaking" /\ IsSettings(f) ->
           Client("open", c.deadline, Value(f), "none")
      [] c.state = "handshaking" ->
           Fail(c, "protocol_error")
      [] IsSettings(f) ->
           Client("open", c.deadline,
                  IF Bug = "later_value_used" /\ f /= "settings" THEN Value(f) ELSE c.kept,
                  "none")
      [] f = "ack" ->
           Client("open", IF Bug = "ack_ignored" THEN c.deadline ELSE NoLimit, c.kept, "none")
      [] f = "priority_update" /\ Bug /= "priority_update_ignored" ->
           Fail(c, "protocol_error")
      [] OTHER ->
           c

RECURSIVE HandleAll(_, _)
HandleAll(c, frames) ==
    IF frames = <<>> THEN c ELSE HandleAll(Handle(c, Head(frames)), Tail(frames))

\* The time limit d is not in the future.
Late(d) ==
    IF d = NoLimit
    THEN FALSE
    ELSE IF Bug = "limit_excluded" THEN clock > d ELSE clock >= d

\* The check of the time limit, after the frames of a message. `before`
\* is the client before the frames.
Check(c, before) ==
    LET d == IF Bug = "check_before_frames" THEN before.deadline ELSE c.deadline
    IN IF c.error = "none" /\ Bug /= "no_check" /\ Late(d)
       THEN Fail(c, "settings_timeout")
       ELSE c

Has(frames, f) == \E i \in 1..Len(frames) : frames[i] = f

\* A message of the socket with the frames of the server.
Message(frames) ==
    /\ state \in {"handshaking", "open"}
    /\ frames /= <<>>
    /\ LET before == Client(state, deadline, kept, error)
           after == Check(HandleAll(before, frames), before)
           ack == acked \/ Has(frames, "ack")
       IN /\ state' = after.state
          /\ deadline' = after.deadline
          /\ kept' = after.kept
          /\ error' = after.error
          /\ acked' = ack
          /\ first' = IF state = "handshaking" /\ IsSettings(Head(frames))
                      THEN Value(Head(frames))
                      ELSE first
          /\ missed' = (missed \/ (after.error = "none" /\ ~ack /\ due /= NoLimit
                                   /\ clock >= due))
          /\ updated' = (updated \/ (after.error = "none" /\ Has(frames, "priority_update")))
    /\ UNCHANGED <<clock, due>>

\* The connection closed: nothing more must occur.
Done ==
    /\ state = "closed"
    /\ UNCHANGED vars

Next ==
    \/ Tick
    \/ \E l \in Lengths : Start(l)
    \/ \E a \in Frames : Message(<<a>>)
    \/ \E a \in Frames, b \in Frames : Message(<<a, b>>)
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Properties

Times == 0..(2 * MaxTime)

TypeOK ==
    /\ state \in {"connecting", "handshaking", "open", "closed"}
    /\ clock \in 0..MaxTime
    /\ deadline \in Times \cup {NoLimit}
    /\ due \in Times \cup {NoLimit}
    /\ acked \in BOOLEAN
    /\ error \in {"none", "protocol_error", "settings_timeout"}
    /\ kept \in {"0", "1"}
    /\ first \in {"none", "0", "1"}
    /\ missed \in BOOLEAN
    /\ updated \in BOOLEAN

\* The client gives SETTINGS_TIMEOUT only for a SETTINGS frame with a time
\* limit, at the limit or after it, and with no acknowledgement.
TimeoutIsLate ==
    error = "settings_timeout" => (due /= NoLimit /\ clock >= due /\ ~acked)

\* Each message at the limit or after it, with no acknowledgement, is a
\* connection error.
LateIsError == ~missed

\* After the acknowledgement, the client has no time limit: it reads no
\* clock.
NoLimitAfterAck == (acked /\ state = "open") => deadline = NoLimit

\* The client has the value of the first SETTINGS frame of the server.
FirstValueStays == first /= "none" => kept = first

\* A PRIORITY_UPDATE frame of the server is a connection error.
PriorityUpdateIsError == ~updated
=============================================================================
