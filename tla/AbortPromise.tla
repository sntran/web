----------------------------- MODULE AbortPromise -----------------------------
(* The promise of a public abort of a Web.WritableStream.                   *)
(*                                                                          *)
(* WritableStreamAbort gives the promise of [[pendingAbortRequest]] to each *)
(* abort that comes while the request is pending, also to the abort that    *)
(* signals abort when a listener aborts the stream again. A caller makes    *)
(* its promise in its own process, and then sends the abort. The stream     *)
(* does the abort and gives its answer in one step: it keeps the promise of *)
(* the caller with a new request, or with a request that has no promise,    *)
(* and answers with the promise of the request. The caller waits for the    *)
(* answer, gives that promise, and stops its own promise if the two are not *)
(* the same.                                                                *)
(*                                                                          *)
(* The callers "c1" and "c2" abort at the same time. A stream with a signal *)
(* keeps the signal in its process dictionary until the stream aborts it. A *)
(* caller that finds the signal asks the stream for its state first. The    *)
(* first caller opens a window and runs the listeners of the signal. A      *)
(* listener can abort the stream again: the caller "l". The owner of the    *)
(* window waits for the end of the listener, as for a listener in its own   *)
(* process or in a process that it waits for. The caller "c2" can stop in   *)
(* the listeners: then the stream aborts with no caller. A process of this  *)
(* library can abort the stream, as a pipe does. These two requests have no *)
(* promise. A listener that runs in a new process after an abort of this    *)
(* library is a caller as "c1" and "c2" are, thus the model does not have   *)
(* it. The function start of the sink is not complete at the start. An      *)
(* abort request waits for its end. After the start, an abort request       *)
(* finishes at once. Then the stream is errored, and an abort gives a       *)
(* promise that is not the promise of a request ("ok"). While a window is   *)
(* open, the stream keeps the end of start.                                 *)
(*                                                                          *)
(* The mailbox of the stream keeps the sequence of the messages of each     *)
(* process. The constant Bug is "none" for the design. Each other value     *)
(* removes one rule of the design.                                          *)
EXTENDS Naturals, Sequences

CONSTANTS
    Bug     \* "none", or the name of a rule to remove

Callers == {"c1", "c2", "l"}

VARIABLES
    signal,   \* "unknown" before the setup, "yes", or "no"
    dict,     \* TRUE while the process dictionary of the stream has the signal
    pc,       \* the step of each caller
    result,   \* the promise of each caller: "none", "ok", or the caller that made it
    made,     \* the callers that made a promise
    stopped,  \* the callers that stopped their promise
    box,      \* the mailbox of the stream
    started,  \* TRUE after the stream handled the end of start
    errored,  \* TRUE after the abort request finished
    request,  \* TRUE while the stream has an abort request
    promise,  \* the promise of the request: "none" or a caller
    window,   \* "none", or the caller that runs the listeners
    piped     \* TRUE after a process of this library aborted the stream

vars == <<signal, dict, pc, result, made, stopped, box, started, errored, request, promise,
          window, piped>>

Steps == {"absent", "idle", "first", "listeners", "signaled", "rest", "done", "stopped"}

Kinds == {"first", "rest", "down", "library", "answer", "answer_ok"}

Init ==
    /\ signal = "unknown" /\ dict = FALSE
    /\ pc = [c \in Callers |-> IF c = "l" THEN "absent" ELSE "idle"]
    /\ result = [c \in Callers |-> "none"] /\ made = {} /\ stopped = {}
    /\ box = <<>> /\ started = FALSE /\ errored = FALSE /\ request = FALSE
    /\ promise = "none" /\ window = "none" /\ piped = FALSE

\* The stream has a signal, or not.
Setup(s) ==
    /\ signal = "unknown"
    /\ signal' = s /\ dict' = (s = "yes")
    /\ UNCHANGED <<pc, result, made, stopped, box, started, errored, request, promise, window,
                   piped>>

\* The caller c makes its promise and sends the abort.
SendRest(c) ==
    /\ pc' = [pc EXCEPT ![c] = "rest"] /\ made' = made \cup {c}
    /\ box' = Append(box, <<"rest", c>>)

\* A caller that finds the signal asks for the state of the stream first.
Begin(c) ==
    IF dict
      THEN /\ pc' = [pc EXCEPT ![c] = "first"] /\ box' = Append(box, <<"first", c>>)
           /\ UNCHANGED made
      ELSE SendRest(c)

Others == <<signal, dict, result, stopped, started, errored, request, promise, window, piped>>

Ask(c) ==
    /\ signal # "unknown" /\ c # "l" /\ pc[c] = "idle"
    /\ Begin(c)
    /\ UNCHANGED Others

\* The listener did not abort the stream, or its abort gave its promise.
ListenerEnded == pc["l"] \in {"absent", "done"}

\* A listener of the signal aborts the stream while the owner of the window
\* runs the listeners.
Listen ==
    /\ window # "none" /\ pc[window] = "listeners" /\ pc["l"] = "absent"
    /\ Begin("l")
    /\ UNCHANGED Others

\* The listeners are complete: the owner sends the abort.
AfterListeners(c) ==
    /\ pc[c] = "listeners" /\ ListenerEnded
    /\ SendRest(c)
    /\ UNCHANGED Others

\* A caller in the window signals abort with no effect, and sends the abort.
Signaled(c) ==
    /\ pc[c] = "signaled"
    /\ SendRest(c)
    /\ UNCHANGED Others

\* The caller "c2" stops in the listeners.
Stop ==
    /\ pc["c2"] = "listeners" /\ ListenerEnded
    /\ pc' = [pc EXCEPT !["c2"] = "stopped"] /\ box' = Append(box, <<"down", "c2">>)
    /\ UNCHANGED <<signal, dict, result, made, stopped, started, errored, request, promise,
                   window, piped>>

\* A process of this library aborts the stream.
Library ==
    /\ signal # "unknown" /\ ~piped
    /\ piped' = TRUE /\ box' = Append(box, <<"library", "none">>)
    /\ UNCHANGED <<signal, dict, pc, result, made, stopped, started, errored, request, promise,
                   window>>

\* The stream handles the end of start. An abort request finishes.
Start ==
    /\ signal # "unknown" /\ ~started /\ window = "none"
    /\ started' = TRUE
    /\ IF request
         THEN errored' = TRUE /\ request' = FALSE /\ promise' = "none"
         ELSE UNCHANGED <<errored, request, promise>>
    /\ UNCHANGED <<signal, dict, pc, result, made, stopped, box, window, piped>>

-----------------------------------------------------------------------------
\* The steps of the stream

\* Step 1 of a public abort.
First(c) ==
    /\ CASE errored ->
              /\ pc' = [pc EXCEPT ![c] = "done"] /\ result' = [result EXCEPT ![c] = "ok"]
              /\ UNCHANGED window
         [] window # "none" ->
              /\ pc' = [pc EXCEPT ![c] = "signaled"]
              /\ UNCHANGED <<result, window>>
         [] OTHER ->
              /\ pc' = [pc EXCEPT ![c] = "listeners"] /\ window' = c
              /\ UNCHANGED result
    /\ UNCHANGED <<dict, made, stopped, errored, request, promise>>

\* WritableStreamAbort with the promise p of a caller, or with no promise
\* ("none"). The stream aborts the signal. A new request after the start
\* finishes at once. With Bug "no_attach", a new request keeps no promise.
\* With Bug "no_late_attach", a request with no promise keeps no promise.
\* With Bug "two_steps", the stream keeps the promise in a later step.
Abort(p) ==
    /\ dict' = FALSE
    /\ CASE errored -> UNCHANGED <<errored, request, promise>>
         [] request ->
              /\ promise' = IF promise = "none" /\ Bug \notin {"no_late_attach", "two_steps"}
                              THEN p
                              ELSE promise
              /\ UNCHANGED <<errored, request>>
         [] started ->
              /\ errored' = TRUE
              /\ UNCHANGED <<request, promise>>
         [] OTHER ->
              /\ request' = TRUE
              /\ promise' = IF Bug \in {"no_attach", "two_steps"} THEN "none" ELSE p
              /\ UNCHANGED errored

\* The caller c gives the promise g. It stops its own promise if it does
\* not give it. With Bug "keep_unused", it does not stop its promise.
Give(c, g) ==
    /\ pc' = [pc EXCEPT ![c] = "done"] /\ result' = [result EXCEPT ![c] = g]
    /\ stopped' = IF g \in Callers \ {c} /\ Bug # "keep_unused" THEN stopped \cup {c}
                  ELSE stopped

\* Step 3: the abort of the caller c, with its promise. In the design, the
\* answer is in the same step: the promise of the request, or the promise
\* of the caller when the request has no promise. The promise of a caller
\* of an errored stream is not the promise of a request.
Rest(c) ==
    /\ Abort(c)
    /\ window' = IF window = c THEN "none" ELSE window
    /\ IF Bug = "two_steps"
         THEN /\ box' = Append(Tail(box), <<IF errored THEN "answer_ok" ELSE "answer", c>>)
              /\ UNCHANGED <<pc, result, stopped>>
         ELSE /\ box' = Tail(box)
              /\ Give(c, IF errored THEN "ok" ELSE IF promise' = "none" THEN c ELSE promise')
    /\ UNCHANGED made

\* With Bug "two_steps": the answer to the caller c in a later step. The
\* request keeps the promise of the caller if it has no promise. The caller
\* of a request that finished gave its own promise to the request.
Answer(c) ==
    /\ promise' = IF request /\ promise = "none" THEN c ELSE promise
    /\ Give(c, IF Head(box)[1] = "answer_ok" THEN "ok" ELSE IF request THEN promise' ELSE c)
    /\ box' = Tail(box)
    /\ UNCHANGED <<dict, made, errored, request, window>>

\* The owner c of the window stopped: the stream aborts with no caller.
Down(c) ==
    /\ IF window = c THEN Abort("none") ELSE UNCHANGED <<dict, errored, request, promise>>
    /\ window' = IF window = c THEN "none" ELSE window
    /\ box' = Tail(box)
    /\ UNCHANGED <<pc, result, made, stopped>>

\* The abort of a process of this library.
LibraryAbort ==
    /\ Abort("none")
    /\ box' = Tail(box)
    /\ UNCHANGED <<pc, result, made, stopped, window>>

\* The stream handles the next message of its mailbox.
Handle ==
    /\ box # <<>>
    /\ LET kind == Head(box)[1]
           c == Head(box)[2]
       IN CASE kind = "first" -> First(c) /\ box' = Tail(box)
            [] kind = "rest" -> Rest(c)
            [] kind = "down" -> Down(c)
            [] kind = "library" -> LibraryAbort
            [] kind \in {"answer", "answer_ok"} -> Answer(c)
    /\ UNCHANGED <<signal, started, piped>>

Next ==
    \/ \E s \in {"yes", "no"} : Setup(s)
    \/ \E c \in Callers : Ask(c) \/ AfterListeners(c) \/ Signaled(c)
    \/ Listen \/ Stop \/ Library \/ Start \/ Handle
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(\E s \in {"yes", "no"} : Setup(s))
    /\ \A c \in Callers : WF_vars(Ask(c)) /\ WF_vars(AfterListeners(c)) /\ WF_vars(Signaled(c))
    /\ WF_vars(Handle)

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ signal \in {"unknown", "yes", "no"} /\ dict \in BOOLEAN
    /\ \A c \in Callers : pc[c] \in Steps /\ result[c] \in Callers \cup {"none", "ok"}
    /\ made \subseteq Callers /\ stopped \subseteq Callers
    /\ \A i \in 1..Len(box) : box[i][1] \in Kinds /\ box[i][2] \in Callers \cup {"none"}
    /\ started \in BOOLEAN /\ errored \in BOOLEAN /\ request \in BOOLEAN
    /\ promise \in Callers \cup {"none"} /\ window \in Callers \cup {"none"}
    /\ piped \in BOOLEAN

\* The callers that give the promise of an abort request give the same
\* promise.
OnePromise ==
    \A c, d \in Callers : result[c] \in Callers /\ result[d] \in Callers => result[c] = result[d]

\* A caller that made a promise stops it if it does not give it, and only
\* then.
NoUnused ==
    \A c \in made : pc[c] = "done" => (c \in stopped <=> result[c] \in Callers \ {c})

\* Each abort gives its promise.
Progress == <>(\A c \in Callers : pc[c] \in {"absent", "done", "stopped"})
=============================================================================
