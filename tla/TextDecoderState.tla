--------------------------- MODULE TextDecoderState ---------------------------
(* The state process of one Web.TextDecoder.                                *)
(*                                                                          *)
(* A decoder is data. It has a process only while its state is not the      *)
(* initial state: after a call with stream: true that keeps bytes, or that  *)
(* saw the first bytes (the byte order mark is then removed). The registry  *)
(* of the library finds the process by the reference of the decoder. A      *)
(* call that ends with the initial state (each call with no stream option,  *)
(* for example) stops the process. The process stops also when the owner   *)
(* of the decoder stops.                                                    *)
(*                                                                          *)
(* Each copy of the struct is the same decoder: two processes can decode    *)
(* with it at the same time. A call is one of these paths:                  *)
(*   * the registry has a live process: the call goes to the process;       *)
(*   * no process: the caller decodes from the initial state. A result     *)
(*     that is the initial state needs no process. A different result       *)
(*     starts a process with that state, with the name in the registry;     *)
(*   * the process stopped before the call, or a different caller started   *)
(*     a process first: the caller starts the call again.                   *)
(* With no process and no owner, the decoder cannot know if its state was   *)
(* lost: the call gives Web.TypeError, as before this design.               *)
(*                                                                          *)
(* The state of a decoder is "initial" or "kept". An operation is a call    *)
(* with stream: true and bytes ("bytes"), a call with stream: true and no   *)
(* bytes ("empty"), or a call with no stream option ("final"). The variable *)
(* truth is the state of a decoder that does each call in the order of the  *)
(* steps that apply them. The flag wrong is TRUE after a call applied to a  *)
(* state that is not truth: then a call lost bytes or used old bytes.       *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The tests use those values to make sure that the     *)
(* properties find a design that is not correct.                            *)

EXTENDS Naturals

CONSTANTS
    Callers,    \* the processes that decode with the decoder
    MaxCalls,   \* the calls of each caller
    Bug         \* "none", or the name of a rule to remove

VARIABLES
    pc,           \* the step of each caller
    op,           \* the operation of the call of each caller
    local,        \* the result that a caller decoded with no process
    entry,        \* the registry: "none", "live", or "dead" (not cleaned)
    pstate,       \* the state in the process
    owner_alive,  \* TRUE while the owner of the decoder is alive
    truth,        \* the state of a decoder that does the calls in order
    wrong,        \* TRUE after a call applied to a state that is not truth
    calls         \* the count of the calls of each caller

vars == <<pc, op, local, entry, pstate, owner_alive, truth, wrong, calls>>

States == {"initial", "kept"}
Ops == {"bytes", "empty", "final"}

Apply(s, o) ==
    CASE o = "bytes" -> "kept"
      [] o = "empty" -> s
      [] o = "final" -> "initial"

Init ==
    /\ pc = [c \in Callers |-> "idle"]
    /\ op = [c \in Callers |-> "final"]
    /\ local = [c \in Callers |-> "initial"]
    /\ entry = "none"
    /\ pstate = "initial"
    /\ owner_alive = TRUE
    /\ truth = "initial"
    /\ wrong = FALSE
    /\ calls = [c \in Callers |-> 0]

\* Caller c calls decode/3.
Call(c, o) ==
    /\ pc[c] = "idle"
    /\ calls[c] < MaxCalls
    /\ pc' = [pc EXCEPT ![c] = "lookup"]
    /\ op' = [op EXCEPT ![c] = o]
    /\ calls' = [calls EXCEPT ![c] = calls[c] + 1]
    /\ UNCHANGED <<local, entry, pstate, owner_alive, truth, wrong>>

\* The caller asks the registry for a live process. A dead entry is the
\* same as no entry. With no process, the caller decodes from the initial
\* state at once: the call applies now, before a different caller can start
\* a process.
Lookup(c) ==
    /\ pc[c] = "lookup"
    /\ IF entry = "live"
          THEN /\ pc' = [pc EXCEPT ![c] = "calling"]
               /\ UNCHANGED <<local, truth, wrong>>
          ELSE IF ~owner_alive /\ Bug # "no_owner_check"
          THEN /\ pc' = [pc EXCEPT ![c] = "error"]
               /\ UNCHANGED <<local, truth, wrong>>
          ELSE LET result == Apply("initial", op[c]) IN
               IF result = "initial" \/ Bug = "no_start"
                  THEN /\ pc' = [pc EXCEPT ![c] = "done"]
                       /\ wrong' = (wrong \/ truth # "initial")
                       /\ truth' = result
                       /\ UNCHANGED local
                  ELSE /\ pc' = [pc EXCEPT ![c] = "starting"]
                       /\ local' = [local EXCEPT ![c] = result]
                       /\ UNCHANGED <<truth, wrong>>
    /\ UNCHANGED <<op, entry, pstate, owner_alive, calls>>

\* The caller starts a process with its result. The registry takes one
\* process for the name: when a different caller was first, this caller
\* starts its call again. The process does not start when the owner
\* stopped, and the call gives Web.TypeError.
StartProcess(c) ==
    /\ pc[c] = "starting"
    /\ IF entry = "live"
          THEN IF Bug = "overwrite"
                  THEN /\ pc' = [pc EXCEPT ![c] = "done"]
                       /\ pstate' = local[c]
                       /\ wrong' = (wrong \/ truth # "initial")
                       /\ truth' = local[c]
                       /\ UNCHANGED <<entry>>
                  ELSE /\ pc' = [pc EXCEPT ![c] = "lookup"]
                       /\ UNCHANGED <<entry, pstate, truth, wrong>>
          ELSE IF ~owner_alive
          THEN /\ pc' = [pc EXCEPT ![c] = "error"]
               /\ UNCHANGED <<entry, pstate, truth, wrong>>
          ELSE /\ pc' = [pc EXCEPT ![c] = "done"]
               /\ entry' = "live"
               /\ pstate' = local[c]
               /\ wrong' = (wrong \/ truth # "initial")
               /\ truth' = local[c]
    /\ UNCHANGED <<op, local, owner_alive, calls>>

\* The process does the call. A result that is the initial state stops the
\* process: the process removes its name before the reply. A call to a
\* process that stopped exits: the caller starts the call again.
Handle(c) ==
    /\ pc[c] = "calling"
    /\ IF entry = "live"
          THEN LET result == Apply(pstate, op[c]) IN
               /\ pc' = [pc EXCEPT ![c] = "done"]
               /\ wrong' = (wrong \/ truth # pstate)
               /\ truth' = result
               /\ IF result = "initial" /\ Bug # "keep_initial"
                     THEN /\ entry' = "none"
                          /\ pstate' = "initial"
                     ELSE /\ pstate' = result
                          /\ UNCHANGED entry
          ELSE /\ pc' = [pc EXCEPT ![c] = IF Bug = "no_retry" THEN "error" ELSE "lookup"]
               /\ UNCHANGED <<entry, pstate, truth, wrong>>
    /\ UNCHANGED <<op, local, owner_alive, calls>>

\* The call returns to the caller.
Return(c) ==
    /\ pc[c] \in {"done", "error"}
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<op, local, entry, pstate, owner_alive, truth, wrong, calls>>

\* The owner of the decoder stops.
OwnerStop ==
    /\ owner_alive
    /\ owner_alive' = FALSE
    /\ UNCHANGED <<pc, op, local, entry, pstate, truth, wrong, calls>>

\* The process gets the message DOWN of the owner, and stops. Its state is
\* lost.
OwnerDown ==
    /\ ~owner_alive
    /\ entry = "live"
    /\ entry' = "dead"
    /\ pstate' = "initial"
    /\ UNCHANGED <<pc, op, local, owner_alive, truth, wrong, calls>>

\* The registry removes the entry of a process that stopped.
Clean ==
    /\ entry = "dead"
    /\ entry' = "none"
    /\ UNCHANGED <<pc, op, local, pstate, owner_alive, truth, wrong, calls>>

Next ==
    \/ \E c \in Callers :
          \/ \E o \in Ops : Call(c, o)
          \/ Lookup(c)
          \/ StartProcess(c)
          \/ Handle(c)
          \/ Return(c)
    \/ OwnerStop
    \/ OwnerDown
    \/ Clean
    \* The run ends after the last call: the checker does not report it as
    \* a deadlock.
    \/ UNCHANGED vars

Fairness ==
    /\ \A c \in Callers : WF_vars(Lookup(c)) /\ WF_vars(StartProcess(c)) /\ WF_vars(Handle(c))
    /\ WF_vars(OwnerDown)
    /\ WF_vars(Clean)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ pc \in [Callers -> {"idle", "lookup", "calling", "starting", "done", "error"}]
    /\ op \in [Callers -> Ops]
    /\ local \in [Callers -> States]
    /\ entry \in {"none", "live", "dead"}
    /\ pstate \in States
    /\ owner_alive \in BOOLEAN
    /\ truth \in States
    /\ wrong \in BOOLEAN
    /\ calls \in [Callers -> 0..MaxCalls]

\* Each call applies to the state that the calls before it left. Thus no
\* call loses the bytes that a different call kept, and the decoder is one
\* decoder for all its copies.
OneState == ~wrong

\* A call gives Web.TypeError only after the stop of the owner.
ErrorOnlyAfterOwner == \A c \in Callers : pc[c] = "error" => ~owner_alive

\* A decoder in the initial state has no process. Thus a decoder that a
\* process makes and uses with no stream option starts no process.
NoIdleProcess == entry = "live" => pstate # "initial"

\* The process keeps the state of the decoder.
ProcessHasState == (entry = "live") => (pstate = truth)

\* Each call ends.
CallEnds == \A c \in Callers : (pc[c] \in {"lookup", "calling", "starting"}) ~> (pc[c] \in {"done", "error", "idle"})

\* The process does not continue after the owner.
StopsWithOwner == ~owner_alive ~> entry # "live"
=============================================================================
