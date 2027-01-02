----------------------------- MODULE LiveDocument -----------------------------
(* The process of a document of Web.DOMParser that changed.                 *)
(*                                                                          *)
(* The parser gives a value: each process that gets it reads it with no     *)
(* process. A value has a flag, which each process can read. The first      *)
(* change starts the process of the owner of the document, or finds it, and *)
(* gives it the value. All documents of one owner are in one process,       *)
(* because a change can move a node from one document to another.           *)
(*                                                                          *)
(* A change has these steps, in the process of the caller p:                *)
(*   1. Homes: p searches the process of each document whose flag is set.   *)
(*      No process for such a document is the error "stopped", and two      *)
(*      processes are the error "wrong". With no flag, p takes the process  *)
(*      of the owner of the first document, or its own one when that owner  *)
(*      stopped.                                                            *)
(*   2. Send: that process starts, when p found none. p sends the change,  *)
(*      with the value of each document whose flag is not set now. A        *)
(*      document can get its flag between the steps 1 and 2.                *)
(* The process of the documents then does these steps for one call at a     *)
(* time:                                                                    *)
(*   3. Take: it registers the name of each value that p sent, and sets the *)
(*      flag of the document. One process can have a name. When a different *)
(*      process has it, p starts again. The same when the flag is set: a    *)
(*      process that stopped after step 2 had the document, and the value   *)
(*      does not have its changes. Here this is one step. A process that    *)
(*      comes between the name and the flag starts again until it finds the *)
(*      flag.                                                               *)
(*   4. Apply: it does the change, when it has each document of the change. *)
(*      Else p starts again.                                                *)
(* A read is one call, or a read of the value when the flag is not set.     *)
(*                                                                          *)
(* The process stops some time after the stop of its owner, also when the   *)
(* owner stopped before the start. The changes are then lost, and the flag  *)
(* stays: each later read and change is an error, never the document as it  *)
(* was before the changes. A call that the process did not do is not an     *)
(* error when the document had no change: p starts again.                   *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design:                                                      *)
(*   "late_flag"      the flag comes after step 4, in a step of its own.    *)
(*   "no_name"        step 3 does not examine if a process has the name.    *)
(*   "no_flag"        step 3 does not examine the flag.                     *)
(*   "no_known"       step 4 does not examine if the process has each       *)
(*                    document of the change.                               *)
(*   "old_value"      a read of a document whose process stopped gives the  *)
(*                    value.                                                *)
(*   "new_process"    a change of a document whose process stopped starts a *)
(*                    process with the value.                               *)
(*   "no_retry"       a call that the process did not do is always an error.*)
(*   "no_monitor"     the process does not stop with its owner.             *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,      \* the processes that parse, read, and change
    Docs,       \* the documents
    MaxChanges, \* the largest number of changes of each document
    Keep,       \* TRUE to keep the result of each operation, for a test
    Bug         \* "none", or the name of a rule to remove

ASSUME Keep \in BOOLEAN

None == "none"

VARIABLES
    live,       \* the processes of Procs that are alive
    owner,      \* owner[d]: the process that parsed d, or None before that
    flag,       \* flag[d]: TRUE when d has the mark that it changed
    srv,        \* srv[o]: TRUE while the process of the documents of o runs
    has,        \* has[o]: the documents whose name this process has
    busy,       \* busy[o]: the process whose call this process does, or None
    val,        \* val[d]: the changes that the process of d did to its copy
    made,       \* made[d]: the changes of d that a caller knows of
    pc,         \* pc[p]: the step of p
    arg,        \* arg[p]: the documents of the change or of the read of p
    first,      \* first[p]: the document that gives the owner
    home,       \* home[p]: the owner of the process that p calls
    found,      \* found[p]: TRUE when a document of p was in that process
    sent,       \* sent[p]: the documents whose value p sent, and that the
                \* process did not take yet
    low,        \* low[p]: made[d] at the start of the read of p
    out,        \* out[p]: the result of the last operation of p, with Keep
    wrong       \* the rules that an operation broke

vars == <<live, owner, flag, srv, has, busy, val, made, pc, arg, first, home, found, sent,
          low, out, wrong>>

Steps == {"idle", "homes", "send", "call", "serve", "late", "read", "ask"}
Results == {None, "ok", "stopped", "wrong"}

Init ==
    /\ live = Procs
    /\ owner = [d \in Docs |-> None]
    /\ flag = [d \in Docs |-> FALSE]
    /\ srv = [o \in Procs |-> FALSE]
    /\ has = [o \in Procs |-> {}]
    /\ busy = [o \in Procs |-> None]
    /\ val = [d \in Docs |-> 0]
    /\ made = [d \in Docs |-> 0]
    /\ pc = [p \in Procs |-> "idle"]
    /\ arg = [p \in Procs |-> {}]
    /\ first = [p \in Procs |-> None]
    /\ home = [p \in Procs |-> None]
    /\ found = [p \in Procs |-> FALSE]
    /\ sent = [p \in Procs |-> {}]
    /\ low = [p \in Procs |-> 0]
    /\ out = [p \in Procs |-> None]
    /\ wrong = {}

Parsed == {d \in Docs : owner[d] # None}

\* The owners whose process has the name of d: one at most.
Homes(d) == {o \in Procs : srv[o] /\ d \in has[o]}

-----------------------------------------------------------------------------
\* The caller

Parse(p, d) ==
    /\ p \in live /\ pc[p] = "idle" /\ owner[d] = None
    /\ owner' = [owner EXCEPT ![d] = p]
    /\ UNCHANGED <<live, flag, srv, has, busy, val, made, pc, arg, first, home, found, sent, low,
                   out, wrong>>

\* The end of an operation of p. The other fields go back to their first
\* values, so equal states are one state.
Finish(p, result) ==
    /\ pc' = [pc EXCEPT ![p] = "idle"]
    /\ out' = [out EXCEPT ![p] = IF Keep THEN result ELSE None]
    /\ arg' = [arg EXCEPT ![p] = {}]
    /\ first' = [first EXCEPT ![p] = None]
    /\ home' = [home EXCEPT ![p] = None]
    /\ found' = [found EXCEPT ![p] = FALSE]
    /\ sent' = [sent EXCEPT ![p] = {}]
    /\ low' = [low EXCEPT ![p] = 0]

\* A change of the documents of D. The document d is the one of the node that
\* the function is called on.
Change(p, d, D) ==
    /\ p \in live /\ pc[p] = "idle"
    /\ d \in D /\ D \subseteq Parsed
    /\ \A e \in D : made[e] < MaxChanges
    /\ pc' = [pc EXCEPT ![p] = "homes"]
    /\ arg' = [arg EXCEPT ![p] = D]
    /\ first' = [first EXCEPT ![p] = d]
    /\ out' = [out EXCEPT ![p] = None]
    /\ UNCHANGED <<live, owner, flag, srv, has, busy, val, made, home, found, sent, low, wrong>>

\* The documents of p that have the mark and no process.
Lost(p) == {d \in arg[p] : flag[d] /\ Homes(d) = {}}

FindHomes(p) ==
    /\ p \in live /\ pc[p] = "homes"
    /\ LET homes == UNION {Homes(d) : d \in {e \in arg[p] : flag[e]}}
           own == owner[first[p]]
       IN IF Lost(p) # {} /\ Bug # "new_process"
             THEN Finish(p, "stopped")
          ELSE IF Cardinality(homes) > 1
             THEN Finish(p, "wrong")
          ELSE /\ home' = [home EXCEPT ![p] = IF homes # {} THEN CHOOSE o \in homes : TRUE
                                               ELSE IF own \in live THEN own ELSE p]
               /\ found' = [found EXCEPT ![p] = homes # {}]
               /\ pc' = [pc EXCEPT ![p] = "send"]
               /\ UNCHANGED <<arg, first, sent, low, out>>
    /\ UNCHANGED <<live, owner, flag, srv, has, busy, val, made, wrong>>

\* The process starts, or p finds it. Its owner can be a process that stopped
\* after step 1.
Send(p) ==
    /\ p \in live /\ pc[p] = "send"
    /\ IF Lost(p) # {} /\ Bug # "new_process"
          THEN Finish(p, "stopped") /\ UNCHANGED srv
          ELSE /\ srv' = [srv EXCEPT ![home[p]] = @ \/ ~found[p]]
               /\ sent' = [sent EXCEPT ![p] = {d \in arg[p] : ~flag[d] \/ Homes(d) = {}}]
               /\ pc' = [pc EXCEPT ![p] = "call"]
               /\ UNCHANGED <<arg, first, home, found, low, out>>
    /\ UNCHANGED <<live, owner, flag, has, busy, val, made, wrong>>

\* p searches the process again, when it is alive.
Again(p) ==
    /\ pc' = [pc EXCEPT ![p] = IF p \in live THEN "homes" ELSE "idle"]
    /\ home' = [home EXCEPT ![p] = None]
    /\ found' = [found EXCEPT ![p] = FALSE]
    /\ sent' = [sent EXCEPT ![p] = {}]
    /\ arg' = [arg EXCEPT ![p] = IF p \in live THEN @ ELSE {}]
    /\ first' = [first EXCEPT ![p] = IF p \in live THEN @ ELSE None]
    /\ UNCHANGED <<low, out>>

\* The process stopped before it did the change.
CallLost(p) ==
    /\ p \in live /\ pc[p] = "call" /\ ~srv[home[p]]
    /\ IF found[p] \/ Bug = "no_retry"
          THEN /\ Finish(p, "stopped")
               /\ wrong' = IF \E d \in arg[p] : flag[d] THEN wrong ELSE wrong \cup {"error"}
          ELSE Again(p) /\ UNCHANGED wrong
    /\ UNCHANGED <<live, owner, flag, srv, has, busy, val, made>>

-----------------------------------------------------------------------------
\* The process of the documents

\* It does one call at a time.
Serve(p) ==
    /\ pc[p] = "call" /\ srv[home[p]] /\ busy[home[p]] = None
    /\ busy' = [busy EXCEPT ![home[p]] = p]
    /\ pc' = [pc EXCEPT ![p] = "serve"]
    /\ UNCHANGED <<live, owner, flag, srv, has, val, made, arg, first, home, found, sent, low,
                   out, wrong>>

EndCall(p) == busy' = [busy EXCEPT ![home[p]] = None]

Take(p, d) ==
    /\ pc[p] = "serve" /\ d \in sent[p]
    /\ IF \/ Homes(d) \ {home[p]} # {} /\ Bug # "no_name"
          \/ /\ flag[d] /\ Homes(d) = {}
             /\ Bug \notin {"no_name", "no_flag", "new_process"}
          THEN Again(p) /\ EndCall(p) /\ UNCHANGED <<flag, has, val>>
          ELSE /\ has' = [has EXCEPT ![home[p]] = @ \cup {d}]
               /\ val' = [val EXCEPT ![d] = IF d \in has[home[p]] THEN @ ELSE 0]
               /\ flag' = [flag EXCEPT ![d] = @ \/ Bug # "late_flag"]
               /\ sent' = [sent EXCEPT ![p] = @ \ {d}]
               /\ UNCHANGED <<busy, pc, arg, first, home, found, low, out>>
    /\ UNCHANGED <<live, owner, srv, made, wrong>>

Apply(p) ==
    /\ pc[p] = "serve" /\ sent[p] = {}
    /\ EndCall(p)
    /\ LET known == arg[p] \subseteq has[home[p]] IN
       IF ~known /\ Bug # "no_known"
          THEN Again(p) /\ UNCHANGED <<val, made, wrong>>
          ELSE /\ val' = [d \in Docs |-> IF d \in arg[p] THEN val[d] + 1 ELSE val[d]]
               /\ made' = [d \in Docs |-> IF d \in arg[p] THEN made[d] + 1 ELSE made[d]]
               /\ wrong' = IF known THEN wrong ELSE wrong \cup {"unknown"}
               /\ IF Bug = "late_flag"
                     THEN /\ pc' = [pc EXCEPT ![p] = "late"]
                          /\ UNCHANGED <<arg, first, home, found, sent, low, out>>
                     ELSE Finish(p, "ok")
    /\ UNCHANGED <<live, owner, flag, srv, has>>

\* Only with the bug "late_flag".
LateFlag(p) ==
    /\ pc[p] = "late"
    /\ flag' = [d \in Docs |-> flag[d] \/ d \in arg[p]]
    /\ Finish(p, "ok")
    /\ UNCHANGED <<live, owner, srv, has, busy, val, made, wrong>>

-----------------------------------------------------------------------------
\* Reads

Read(p, d) ==
    /\ p \in live /\ pc[p] = "idle" /\ d \in Parsed
    /\ pc' = [pc EXCEPT ![p] = "read"]
    /\ arg' = [arg EXCEPT ![p] = {d}]
    /\ low' = [low EXCEPT ![p] = made[d]]
    /\ out' = [out EXCEPT ![p] = None]
    /\ UNCHANGED <<live, owner, flag, srv, has, busy, val, made, first, home, found, sent, wrong>>

\* The read gives the document with n changes.
Give(p, n) ==
    /\ Finish(p, "ok")
    /\ wrong' = IF n < low[p] THEN wrong \cup {"stale"} ELSE wrong

\* p reads the flag, and then searches the process.
ReadFlag(p) ==
    /\ p \in live /\ pc[p] = "read"
    /\ \E d \in arg[p] :
         IF ~flag[d]
            THEN Give(p, 0)
         ELSE IF Homes(d) = {}
            THEN IF Bug = "old_value" THEN Give(p, 0)
                 ELSE Finish(p, "stopped") /\ UNCHANGED wrong
         ELSE /\ home' = [home EXCEPT ![p] = CHOOSE o \in Homes(d) : TRUE]
              /\ pc' = [pc EXCEPT ![p] = "ask"]
              /\ UNCHANGED <<arg, first, found, sent, low, out, wrong>>
    /\ UNCHANGED <<live, owner, flag, srv, has, busy, val, made>>

Ask(p) ==
    /\ p \in live /\ pc[p] = "ask"
    /\ \E d \in arg[p] :
         IF srv[home[p]] THEN busy[home[p]] = None /\ Give(p, val[d])
                         ELSE Finish(p, "stopped") /\ UNCHANGED wrong
    /\ UNCHANGED <<live, owner, flag, srv, has, busy, val, made>>

-----------------------------------------------------------------------------
\* Stops

\* A process stops between two operations, or in one of them. The process of
\* the documents continues a call that it has.
Stop(p) ==
    /\ p \in live
    /\ live' = live \ {p}
    /\ IF pc[p] \in {"call", "serve", "late"}
          THEN UNCHANGED <<pc, arg, first, home, found, sent, low, out>>
          ELSE Finish(p, None)
    /\ UNCHANGED <<owner, flag, srv, has, busy, val, made, wrong>>

\* The process of the documents gets the stop of its owner between two calls.
StopServer(o) ==
    /\ srv[o] /\ o \notin live /\ Bug # "no_monitor"
    /\ busy[o] = None
    /\ srv' = [srv EXCEPT ![o] = FALSE]
    /\ has' = [has EXCEPT ![o] = {}]
    /\ val' = [d \in Docs |-> IF d \in has[o] THEN 0 ELSE val[d]]
    /\ UNCHANGED <<live, owner, flag, busy, made, pc, arg, first, home, found, sent, low,
                   out, wrong>>

CallSteps(p) ==
    Serve(p) \/ (\E d \in Docs : Take(p, d)) \/ Apply(p) \/ LateFlag(p)

CallerSteps(p) ==
    FindHomes(p) \/ Send(p) \/ CallLost(p) \/ ReadFlag(p) \/ Ask(p)

\* The end: no process can do an operation.
Done == live = {} /\ UNCHANGED vars

Next ==
    \/ \E p \in Procs, d \in Docs : Parse(p, d) \/ Read(p, d)
    \/ \E p \in Procs, d \in Docs, D \in SUBSET Docs : Change(p, d, D)
    \/ \E p \in Procs : CallerSteps(p) \/ CallSteps(p) \/ Stop(p) \/ StopServer(p)
    \/ Done

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A p \in Procs :
         /\ WF_vars(CallerSteps(p)) /\ WF_vars(CallSteps(p)) /\ WF_vars(StopServer(p))

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ live \subseteq Procs
    /\ owner \in [Docs -> Procs \cup {None}]
    /\ flag \in [Docs -> BOOLEAN]
    /\ srv \in [Procs -> BOOLEAN]
    /\ has \in [Procs -> SUBSET Docs]
    /\ busy \in [Procs -> Procs \cup {None}]
    /\ val \in [Docs -> 0..(2 * MaxChanges)]
    /\ made \in [Docs -> 0..(2 * MaxChanges)]
    /\ pc \in [Procs -> Steps]
    /\ arg \in [Procs -> SUBSET Docs]
    /\ first \in [Procs -> Docs \cup {None}]
    /\ home \in [Procs -> Procs \cup {None}]
    /\ found \in [Procs -> BOOLEAN]
    /\ sent \in [Procs -> SUBSET Docs]
    /\ out \in [Procs -> Results]

\* One process at most has a document.
OneHome == \A d \in Docs : Cardinality(Homes(d)) <= 1

\* The process of a document has all its changes.
AllChanges == \A d \in Docs : Homes(d) # {} => val[d] = made[d]

\* A read gives each change that ended before the read began.
NoStaleRead == "stale" \notin wrong

\* A change does not use a document that the process does not have.
NoUnknownDocument == "unknown" \notin wrong

\* The stop of a process is an error only for a document that changed.
NoFalseError == "error" \notin wrong

\* Each operation of a live process ends.
Ends == \A p \in Procs : (pc[p] # "idle") ~> (pc[p] = "idle" \/ p \notin live)

\* No process stays after its owner.
NoProcessStays == \A o \in Procs : (o \notin live) ~> (~srv[o])
=============================================================================
