------------------------------ MODULE CacheStore ------------------------------
(* The table of the store of the Web.Cache objects, and its readers.        *)
(*                                                                          *)
(* One process, the store, writes the table. Each process reads the table   *)
(* with no message to the store: this is the path of a match with a URL.    *)
(* The table has two sorts of rows:                                         *)
(*   * the index row of a URL: a version, and the shapes of its items. The  *)
(*     shape of an item is the list of the names in the header Vary of its  *)
(*     response;                                                            *)
(*   * the row of an item. Its key is the URL, the shape, and the values of *)
(*     these header names in the request of the item.                       *)
(* Thus a reader finds the items of a request with one read of the index    *)
(* row, and one read for each shape, also when the URL has many items.      *)
(*                                                                          *)
(* The model has two URLs. The header has the value "a" or "b" in each      *)
(* request. An item has the shape "plain" (no header Vary), and matches     *)
(* each request, or the shape "vary", and matches the requests with its     *)
(* value. Thus a URL has three slots: "plain", "a", and "b". An item is the *)
(* number of its put: the items of a list are in the sequence of these      *)
(* numbers, and a match gives the first one. The number 0 is no item.       *)
(*                                                                          *)
(* A batch of operations is atomic, as the Service Workers Standard         *)
(* specifies: a reader sees all of the batch or nothing. The rules:         *)
(*   * the store calculates the batch first. A batch that fails writes      *)
(*     nothing;                                                             *)
(*   * one insert writes all the rows of the batch: ETS does it as one      *)
(*     atomic step. An item that goes away gets a mark in the same insert,  *)
(*     and an index with no shapes also. The store deletes these rows       *)
(*     after the insert;                                                    *)
(*   * each batch has a new version, which the store does not use again;    *)
(*   * a reader reads the index row, the rows of the items, and the index   *)
(*     row again. A different version starts the read again. After MaxTries *)
(*     reads, the reader asks the store, which answers between two batches; *)
(*   * the end of a cache with no name (see CacheLifetime.tla) deletes the  *)
(*     index row of a URL before the rows of its items.                     *)
(*                                                                          *)
(* A batch with two URLs is add_all. The other batches are for the URL "u1":*)
(* the two URLs are independent, thus the model stays small.                *)
(*                                                                          *)
(* The variable truth has the lists of the Standard. The variable valid of  *)
(* the reader has the result of its match for each moment of the match.     *)
(*                                                                          *)
(* The constant Bug is "none" for the design. Each other value removes one  *)
(* rule of the design. The tests use those values to make sure that the     *)
(* properties find a design that is not correct.                            *)

EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxBatches,  \* the count of the batches
    MaxTries,    \* the reads of a match before it asks the store
    Kinds,       \* the batches: "put", "two", "delete", "fails", and "drop"
    Bug          \* "none", or the name of a rule to remove

VARIABLES
    truth,     \* the items of each URL and slot, as the Standard specifies
    index,     \* the index rows: a version (0: no row) and the shapes
    row,       \* the rows of the items: a number, 0 (no row), or Removed
    wpc,       \* the step of the store: "idle", "second", "insert", "clean"
    pending,   \* the lists of a batch that the store did not write in full
    clock,     \* the last version and item number that the store used
    batches,   \* the count of the batches that started
    rpc,       \* the step of the reader
    query,     \* the URL and the value of the match of the reader
    seen,      \* the index row that the reader read
    todo,      \* the shapes that the reader must read
    found,     \* the items that the reader read
    tries,     \* the count of the reads of the match
    valid,     \* the results that the match can give
    result     \* the result of the match

store == <<truth, index, row, wpc, pending, clock, batches>>
reader == <<rpc, query, seen, todo, found, tries, valid, result>>
vars == <<truth, index, row, wpc, pending, clock, batches,
          rpc, query, seen, todo, found, tries, valid, result>>

Urls == {"u1", "u2"}
Values == {"a", "b"}
Shapes == {"plain", "vary"}
Slots == {"plain", "a", "b"}
Removed == 100

Slot(shape, value) == IF shape = "plain" THEN "plain" ELSE value
ShapeOf(slot) == IF slot = "plain" THEN "plain" ELSE "vary"
ShapesOf(items) == {ShapeOf(s) : s \in {s \in Slots : items[s] # 0}}

\* The first item of a set of item numbers, or 0.
First(items) == IF items = {} THEN 0 ELSE CHOOSE n \in items : \A m \in items : n <= m

\* The algorithm "Query Cache" of the Standard, for one URL and one value.
Match(lists, q) == First({lists[q.url][s] : s \in {"plain", q.value}} \ {0})

\* The items that match go away, and the new item goes to the end.
Put(lists, url, value, shape, n) ==
    [lists EXCEPT ![url] = [s \in Slots |->
        IF s = Slot(shape, value) THEN n
        ELSE IF s \in {"plain", value} THEN 0
        ELSE lists[url][s]]]

Delete(lists, url, value) ==
    [lists EXCEPT ![url] = [s \in Slots |->
        IF s \in {"plain", value} THEN 0 ELSE lists[url][s]]]

NoItems == [s \in Slots |-> 0]
FirstItems == [s \in Slots |-> CASE s = "b" -> 1 [] s = "plain" -> 2 [] OTHER -> 0]

\* The URL "u1" has two items at the start: a match with the value "b" finds
\* the two, and a match with the value "a" finds the second one.
Init ==
    /\ truth = [u \in Urls |-> IF u = "u1" THEN FirstItems ELSE NoItems]
    /\ index = [u \in Urls |-> IF u = "u1"
                                 THEN [version |-> 2, shapes |-> Shapes]
                                 ELSE [version |-> 0, shapes |-> {}]]
    /\ row = [u \in Urls |-> IF u = "u1" THEN FirstItems ELSE NoItems]
    /\ wpc = "idle"
    /\ pending = truth
    /\ clock = 2
    /\ batches = 0
    /\ rpc = "idle"
    /\ query = [url |-> "u1", value |-> "a"]
    /\ seen = [version |-> 0, shapes |-> {}]
    /\ todo = {}
    /\ found = {}
    /\ tries = 0
    /\ valid = {}
    /\ result = 0

-----------------------------------------------------------------------------
\* The store

Changed(new) == {u \in Urls : new[u] # truth[u]}

\* The version of an index row. The bug counts the versions of each URL, and
\* starts again at 1 when the URL has no index row.
Version(u, n) == IF Bug = "reset_version" THEN index[u].version + 1 ELSE n

IndexRow(new, u, n) == [version |-> Version(u, n), shapes |-> ShapesOf(new[u])]

\* The row of a slot after the insert. An item that goes away gets a mark.
ItemRow(new, u, s) ==
    IF new[u][s] # 0 THEN new[u][s]
    ELSE IF truth[u][s] # 0 /\ Bug # "no_mark" THEN Removed
    ELSE row[u][s]

\* The insert of the rows of the URLs in us.
Insert(new, us, n) ==
    /\ index' = [u \in Urls |-> IF u \in us THEN IndexRow(new, u, n) ELSE index[u]]
    /\ row' = [u \in Urls |-> IF u \in us
                                THEN [s \in Slots |-> ItemRow(new, u, s)]
                                ELSE row[u]]

\* The lists change at one moment: the reader can give the result of its
\* match before that moment, or after it.
Commit(new) ==
    /\ truth' = new
    /\ valid' = IF rpc = "idle" THEN valid ELSE valid \cup {Match(new, query)}

\* One batch. new has the lists after the batch, and n is the last number
\* that the batch used.
Batch(new, n) ==
    /\ wpc = "idle"
    /\ batches < MaxBatches
    /\ batches' = batches + 1
    /\ clock' = n
    /\ LET us == Changed(new) IN
       CASE Bug = "delete_first" ->
              \* The rows of the items that go away, before the insert.
              /\ row' = [u \in Urls |-> [s \in Slots |->
                            IF new[u][s] = 0 THEN 0 ELSE row[u][s]]]
              /\ pending' = new
              /\ wpc' = "insert"
              /\ UNCHANGED <<truth, index, valid>>
         [] Bug = "insert_by_url" /\ us = Urls ->
              \* An insert for each URL.
              /\ Insert(new, {"u1"}, n)
              /\ Commit(new)
              /\ pending' = new
              /\ wpc' = "second"
         [] OTHER ->
              /\ Insert(new, us, n)
              /\ Commit(new)
              /\ wpc' = "clean"
              /\ UNCHANGED pending
    /\ UNCHANGED <<rpc, query, seen, todo, found, tries, result>>

BatchPut(u, value, shape) == Batch(Put(truth, u, value, shape, clock + 1), clock + 1)

\* add_all with two requests, for two URLs.
BatchTwo(shape1, shape2) ==
    Batch(Put(Put(truth, "u1", "a", shape1, clock + 1), "u2", "a", shape2, clock + 2), clock + 2)

BatchDelete(u, value) == Batch(Delete(truth, u, value), clock + 1)

\* A batch with two puts, where the second matches the item of the first: it
\* fails, and changes nothing. The bug writes the rows of the first put.
BatchFails(u) ==
    /\ wpc = "idle"
    /\ batches < MaxBatches
    /\ batches' = batches + 1
    /\ clock' = clock + 1
    /\ IF Bug = "no_roll_back"
          THEN Insert(Put(truth, u, "a", "plain", clock + 1), {u}, clock + 1)
          ELSE UNCHANGED <<index, row>>
    /\ UNCHANGED <<truth, wpc, pending>>
    /\ UNCHANGED reader

\* The end of a cache with no name: all the items go away. The bug deletes the
\* rows of the items first.
Drop(u) ==
    /\ wpc = "idle"
    /\ batches < MaxBatches
    /\ index[u].shapes # {}
    /\ batches' = batches + 1
    /\ LET new == [truth EXCEPT ![u] = NoItems] IN
       IF Bug = "items_first"
          THEN /\ row' = [row EXCEPT ![u] = NoItems]
               /\ pending' = new
               /\ wpc' = "insert"
               /\ UNCHANGED <<truth, index, valid>>
          ELSE /\ index' = [index EXCEPT ![u] = [version |-> 0, shapes |-> {}]]
               /\ Commit(new)
               /\ wpc' = "clean"
               /\ UNCHANGED <<row, pending>>
    /\ UNCHANGED <<clock, rpc, query, seen, todo, found, tries, result>>

InsertSecond ==
    /\ wpc = "second"
    /\ index' = [index EXCEPT !["u2"] = IndexRow(pending, "u2", clock)]
    /\ row' = [row EXCEPT !["u2"] = [s \in Slots |-> pending["u2"][s]]]
    /\ wpc' = "clean"
    /\ UNCHANGED <<truth, pending, clock, batches>>
    /\ UNCHANGED reader

InsertAfterDelete ==
    /\ wpc = "insert"
    /\ Insert(pending, Changed(pending), clock)
    /\ Commit(pending)
    /\ wpc' = "clean"
    /\ UNCHANGED <<pending, clock, batches, rpc, query, seen, todo, found, tries, result>>

\* The store deletes the rows with a mark, and the index rows with no shapes.
Clean ==
    /\ wpc = "clean"
    /\ row' = truth
    /\ index' = [u \in Urls |-> IF index[u].shapes = {}
                                  THEN [version |-> 0, shapes |-> {}]
                                  ELSE index[u]]
    /\ wpc' = "idle"
    /\ UNCHANGED <<truth, pending, clock, batches>>
    /\ UNCHANGED reader

-----------------------------------------------------------------------------
\* The reader

Start(q) ==
    /\ rpc = "idle"
    /\ rpc' = "index"
    /\ query' = q
    /\ tries' = 0
    /\ valid' = {Match(truth, q)}
    /\ UNCHANGED <<seen, todo, found, result>>
    /\ UNCHANGED store

ReadIndex ==
    /\ rpc = "index"
    /\ seen' = index[query.url]
    /\ todo' = index[query.url].shapes
    /\ found' = {}
    /\ tries' = tries + 1
    /\ rpc' = "items"
    /\ UNCHANGED <<query, valid, result>>
    /\ UNCHANGED store

\* The row of the item with the shape, and with the values of the request.
ReadItem(shape) ==
    /\ rpc = "items"
    /\ shape \in todo
    /\ LET n == row[query.url][Slot(shape, query.value)] IN
       found' = IF n \in {0, Removed} THEN found ELSE found \cup {n}
    /\ todo' = todo \ {shape}
    /\ UNCHANGED <<rpc, query, seen, tries, valid, result>>
    /\ UNCHANGED store

\* A URL with no index row, or with no shapes, has no item: the reader does
\* not read the index row again.
CheckIndex ==
    /\ rpc = "items"
    /\ todo = {}
    /\ IF seen.shapes = {} \/ index[query.url] = seen \/ Bug = "no_version_check"
          THEN /\ rpc' = "done"
               /\ result' = First(found)
          ELSE /\ rpc' = IF tries < MaxTries THEN "index" ELSE "ask"
               /\ UNCHANGED result
    /\ UNCHANGED <<query, seen, todo, found, tries, valid>>
    /\ UNCHANGED store

\* The store answers between two batches.
Ask ==
    /\ rpc = "ask"
    /\ wpc = "idle"
    /\ rpc' = "done"
    /\ result' = Match(row, query)
    /\ UNCHANGED <<query, seen, todo, found, tries, valid>>
    /\ UNCHANGED store

Return ==
    /\ rpc = "done"
    /\ rpc' = "idle"
    /\ valid' = {}
    /\ found' = {}
    /\ result' = 0
    /\ tries' = 0
    /\ seen' = [version |-> 0, shapes |-> {}]
    /\ query' = [url |-> "u1", value |-> "a"]
    /\ UNCHANGED todo
    /\ UNCHANGED store

-----------------------------------------------------------------------------

Next ==
    \/ "put" \in Kinds /\ \E v \in Values, s \in Shapes : BatchPut("u1", v, s)
    \/ "two" \in Kinds /\ \E s1 \in Shapes, s2 \in Shapes : BatchTwo(s1, s2)
    \/ "delete" \in Kinds /\ \E v \in Values : BatchDelete("u1", v)
    \/ "fails" \in Kinds /\ BatchFails("u1")
    \/ "drop" \in Kinds /\ Drop("u1")
    \/ InsertSecond
    \/ InsertAfterDelete
    \/ Clean
    \/ \E u \in Urls, v \in Values : Start([url |-> u, value |-> v])
    \/ ReadIndex
    \/ \E s \in Shapes : ReadItem(s)
    \/ CheckIndex
    \/ Ask
    \/ Return

Fairness ==
    /\ WF_vars(InsertSecond)
    /\ WF_vars(InsertAfterDelete)
    /\ WF_vars(Clean)
    /\ WF_vars(ReadIndex)
    /\ \A s \in Shapes : WF_vars(ReadItem(s))
    /\ WF_vars(CheckIndex)
    /\ WF_vars(Ask)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ truth \in [Urls -> [Slots -> 0..clock]]
    /\ wpc \in {"idle", "second", "insert", "clean"}
    /\ batches \in 0..MaxBatches
    /\ rpc \in {"idle", "index", "items", "ask", "done"}
    /\ query \in [url : Urls, value : Values]
    /\ todo \subseteq Shapes
    /\ found \subseteq 1..clock
    /\ tries \in 0..MaxTries

\* The result of a match is the result of the algorithm of the Standard at
\* one moment of the match. Thus a reader never sees a part of a batch.
MatchIsAtomic == rpc = "done" => result \in valid

\* Between two batches, the table has the items of the lists, and no more.
TableIsTruth ==
    wpc = "idle" =>
        /\ row = truth
        /\ \A u \in Urls : index[u].shapes = ShapesOf(truth[u])

\* Each match ends, also when the store writes all the time.
MatchEnds == (rpc = "index") ~> (rpc = "done")

\* The store becomes ready for the next batch.
BatchEnds == (wpc # "idle") ~> (wpc = "idle")
=============================================================================
