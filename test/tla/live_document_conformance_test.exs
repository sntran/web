defmodule Web.TLA.LiveDocumentConformanceTest do
  # Compares the process of a document that changed with the specification
  # `tla/LiveDocument.tla`.
  #
  # The property makes a random list of commands: three processes parse two
  # documents, read them, change them, and stop. A change uses one document,
  # or moves a node from one document to the other. The test does each
  # command on the real code and on the specification, and compares the
  # results and the states: the flags, the processes, and their documents.
  #
  # The commands `:change` and `:read` do an operation with all its steps.
  # The commands `:prepare`, `:send`, and `:call` do the steps of a change one
  # at a time, as `Web.Internal.DOM.Handle.change/3` does them. Thus a
  # different process can change the same document, or stop, between them.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Internal.DOM.Server
  alias Web.Internal.LazyStream
  alias Web.Test.Poll
  alias Web.Test.SpecModel

  @procs ["p1", "p2", "p3"]
  @docs ["d1", "d2"]
  @max_changes 5
  @config [
    {~s({"p1", "p2"}), ~s({"p1", "p2", "p3"})},
    {"MaxChanges = 1", "MaxChanges = #{@max_changes}"},
    {"Keep = FALSE", "Keep = TRUE"}
  ]

  # Each change of one document adds an `<i>`. A move takes a `<u>` from the
  # `<p>` of one document, and adds it to the `<div>` of the other one.
  @html "<p>" <> String.duplicate("<u></u>", 2 * @max_changes) <> "</p><div></div>"

  defp command do
    proc = member_of(@procs)
    doc = member_of(@docs)

    frequency([
      {3, tuple({constant(:parse), proc, doc})},
      {4, tuple({constant(:read), proc, doc})},
      {6, tuple({constant(:change), proc, doc, boolean()})},
      {4, tuple({constant(:prepare), proc, doc, boolean()})},
      {3, tuple({constant(:send), proc})},
      {4, tuple({constant(:call), proc})},
      {2, tuple({constant(:stop), proc})}
    ])
  end

  property "the documents do each step as the specification permits" do
    check all(
            first <-
              list_of(tuple({constant(:parse), member_of(@procs), member_of(@docs)}),
                max_length: 3
              ),
            commands <- list_of(command(), max_length: 16),
            max_runs: 1000
          ) do
      run_commands(first ++ commands)
    end
  end

  # Lists of commands that the random lists do not often give.
  test "the documents do the steps of known lists of commands" do
    for commands <- [
          # The document gets its flag, and its process stops, before the call.
          [
            {:parse, "p1", "d1"},
            {:parse, "p2", "d2"},
            {:prepare, "p2", "d2", true},
            {:send, "p2"},
            {:change, "p1", "d1", false},
            {:stop, "p1"},
            {:call, "p2"},
            {:read, "p2", "d2"}
          ],
          # The document gets a different process after the search.
          [
            {:parse, "p1", "d1"},
            {:parse, "p2", "d2"},
            {:prepare, "p2", "d2", true},
            {:change, "p1", "d1", false},
            {:send, "p2"},
            {:call, "p2"}
          ],
          # The document gets a different process before the call.
          [
            {:parse, "p1", "d1"},
            {:parse, "p2", "d2"},
            {:prepare, "p2", "d2", true},
            {:send, "p2"},
            {:change, "p1", "d1", false},
            {:call, "p2"},
            {:read, "p3", "d1"}
          ],
          # The owner stops before the call, and the document did not change.
          [{:parse, "p1", "d1"}, {:prepare, "p2", "d1", false}, {:stop, "p1"}, {:call, "p2"}],
          [
            {:parse, "p1", "d1"},
            {:prepare, "p2", "d1", false},
            {:send, "p2"},
            {:stop, "p1"},
            {:call, "p2"}
          ],
          # The same with a document that changed.
          [
            {:parse, "p1", "d1"},
            {:change, "p3", "d1", false},
            {:prepare, "p2", "d1", false},
            {:send, "p2"},
            {:stop, "p1"},
            {:call, "p2"},
            {:read, "p2", "d1"}
          ]
        ] do
      run_commands(commands)
    end
  end

  defp run_commands(commands) do
    procs = Map.new(@procs, fn name -> {name, spawn_link(&proc/0)} end)
    system = %{procs: procs, documents: %{}, prepared: %{}}
    model = SpecModel.start("LiveDocument", @config)

    {system, model} =
      Enum.reduce(commands, {system, model}, fn command, state ->
        {system, model} = run(command, state)
        model = settle(model)
        assert_same_state(system, model, command)
        {system, model}
      end)

    for {_name, pid} <- procs, do: stop(pid)
    {system, model}
  end

  # ---- The commands ----

  # A command that the specification does not permit does nothing.
  defp run({name, proc, doc}, {system, model} = state) when name in [:parse, :read] do
    action = %{parse: "Parse", read: "Read"}[name]
    enabled = SpecModel.enabled?(model, action, [proc, doc])
    if enabled, do: do_run({name, proc, doc}, system, model), else: state
  end

  defp run({name, proc, doc, move}, {system, model} = state) do
    docs = if move, do: [doc | @docs -- [doc]], else: [doc]
    arguments = [proc, doc, MapSet.new(docs)]

    if SpecModel.enabled?(model, "Change", arguments),
      do: do_run({name, proc, docs}, system, SpecModel.step!(model, "Change", arguments)),
      else: state
  end

  defp run({:send, proc}, {system, model} = state) do
    prepared = system.prepared[proc]

    if prepared == nil or is_map_key(prepared, :trees) do
      state
    else
      # The process of an owner that stopped gets its stop before the call.
      model = model |> SpecModel.step!("Send", [proc]) |> settle()
      do_run({:send, proc, prepared}, system, model)
    end
  end

  defp run({:call, proc}, state) do
    {system, model} = run({:send, proc}, state)

    case pop_in(system.prepared[proc]) do
      {nil, _system} ->
        {system, model}

      {prepared, system} ->
        model = follow(model, proc, prepared.docs)
        assert_result(system, model, proc, fn -> call(system.documents, prepared) end)
    end
  end

  # A process that prepared a call does the call before it stops.
  defp run({:stop, proc}, state) do
    {system, model} = run({:call, proc}, state)

    if SpecModel.enabled?(model, "Stop", [proc]) do
      stop(system.procs[proc])
      {system, SpecModel.step!(model, "Stop", [proc])}
    else
      {system, model}
    end
  end

  defp do_run({:parse, proc, doc}, system, model) do
    parse = fn -> DOMParser.parse_from_string(DOMParser.new(), @html, "text/html") end
    document = in_proc(system, proc, parse)
    {put_in(system.documents[doc], document), SpecModel.step!(model, "Parse", [proc, doc])}
  end

  defp do_run({:read, proc, doc}, system, model) do
    changes = made(model, doc)
    model = model |> SpecModel.step!("Read", [proc, doc]) |> follow(proc, [doc])
    result = in_proc(system, proc, fn -> result(fn -> changes(system.documents[doc]) end) end)
    out = SpecModel.get(model, "out")[proc]
    assert result == if(out == "ok", do: changes, else: out)
    {system, model}
  end

  defp do_run({:change, proc, docs}, system, model) do
    model = follow(model, proc, docs)
    assert_result(system, model, proc, fn -> change(system.documents, docs) end)
  end

  defp do_run({:prepare, proc, docs}, system, model) do
    model = SpecModel.step!(model, "FindHomes", [proc])

    if SpecModel.get(model, "pc")[proc] == "send" do
      prepared = %{docs: docs, pid: nil, found: SpecModel.get(model, "found")[proc]}
      prepared = in_proc(system, proc, fn -> prepare(system.documents, prepared) end)
      {put_in(system.prepared[proc], prepared), model}
    else
      {system, model}
    end
  end

  defp do_run({:send, proc, prepared}, system, model) do
    if SpecModel.get(model, "pc")[proc] == "call" do
      prepared = in_proc(system, proc, fn -> send_trees(system.documents, prepared) end)
      {put_in(system.prepared[proc], prepared), model}
    else
      # The process of a document stopped.
      system = %{system | prepared: Map.delete(system.prepared, proc)}
      assert_result(system, model, proc, fn -> change(system.documents, prepared.docs) end)
    end
  end

  defp assert_result(system, model, proc, fun) do
    assert in_proc(system, proc, fn -> result(fun) end) == SpecModel.get(model, "out")[proc]
    {system, model}
  end

  defp made(model, doc), do: SpecModel.get(model, "made")[doc]

  defp settle(model),
    do: SpecModel.settle(model, for(proc <- @procs, do: {"StopServer", [proc]}))

  # The steps of one operation, to its end. The process of the documents takes
  # them in the sequence of the nodes.
  defp follow(model, proc, docs) do
    steps = for doc <- docs, do: {"Take", [proc, doc]}
    steps = [{"Serve", [proc]} | steps] ++ [{"Apply", [proc]}]
    caller = for step <- ~w(FindHomes Send CallLost ReadFlag Ask), do: {step, [proc]}
    SpecModel.settle(model, steps ++ caller)
  end

  # ---- The real documents ----

  defp one(document, selector), do: Document.query_selector(document, selector)

  defp change(documents, [doc]) do
    document = documents[doc]
    Element.append(Document.body(document), Document.create_element(document, "i"))
    "ok"
  end

  defp change(documents, [to, from]) do
    Element.append(one(documents[to], "div"), one(documents[from], "p > u"))
    "ok"
  end

  # The number of changes of a document, from one read.
  defp changes(document) do
    html = Element.inner_html(Document.body(document))
    [p, rest] = String.split(html, "</p>")
    count = fn text, tag -> length(String.split(text, tag)) - 1 end
    2 * @max_changes - count.(p, "<u>") + count.(rest, "<u>") + count.(rest, "<i>")
  end

  defp result(fun) do
    fun.()
  rescue
    error in Web.DOMException ->
      case error.name do
        "InvalidStateError" -> "stopped"
        "WrongDocumentError" -> "wrong"
      end
  end

  # The steps of `Web.Internal.DOM.Handle.change/3` before the call: first the
  # owner of the process, or the process of a document.
  defp prepare(documents, %{docs: docs, found: true} = prepared) do
    %{prepared | pid: Enum.find_value(docs, &Server.find(documents[&1].tree.id))}
  end

  defp prepare(documents, %{docs: [doc | _]} = prepared) do
    owner = documents[doc].tree.owner
    Map.put(prepared, :owner, if(Process.alive?(owner), do: owner, else: self()))
  end

  # Then the values of the documents that did not change.
  defp send_trees(documents, %{docs: docs} = prepared) do
    pid = prepared.pid || Server.start(prepared.owner)
    trees = for doc <- docs, tree = documents[doc].tree, not flag?(tree), do: tree
    prepared |> Map.put(:pid, pid) |> Map.put(:trees, trees)
  end

  # The call, with a function that does nothing for a node with no parent: a
  # document. Then the change, which finds the process that the call found.
  defp call(documents, %{docs: docs, pid: pid, found: found, trees: trees}) do
    [to | from] = for doc <- docs, do: {:node, documents[doc].tree.id, 0}

    case Server.change(pid, trees, :before, [to, from]) do
      :stopped when found -> "stopped"
      result when result in [:stopped, :different, {:value, :ok}] -> change(documents, docs)
    end
  end

  defp flag?(tree), do: :atomics.get(tree.flag, 1) == 1

  # ---- The processes ----

  defp proc do
    receive do
      {:run, fun, from} ->
        send(from, {self(), fun.()})
        proc()

      :stop ->
        :ok
    end
  end

  defp in_proc(system, name, fun) do
    pid = system.procs[name]
    send(pid, {:run, fun, self()})
    assert_receive {^pid, result}, 5_000
    result
  end

  defp stop(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 5_000
  end

  # ---- The states ----

  defp assert_same_state(system, model, command) do
    expected = state(model)

    Poll.eventually(fn -> state(system, expected) == expected end,
      message: fn -> "#{inspect(command)}: #{inspect({state(system, expected), expected})}" end
    )
  end

  # The flags, the processes, and the process of each document.
  defp state(%SpecModel{} = model) do
    state = SpecModel.to_map(model)

    homes =
      for doc <- @docs, into: %{} do
        {doc, Enum.find(@procs, &(doc in state["has"][&1]))}
      end

    {state["flag"], state["srv"], homes}
  end

  defp state(system, _expected) do
    flag = fn doc ->
      if document = system.documents[doc], do: flag?(document.tree), else: false
    end

    servers =
      Map.new(system.procs, fn {name, pid} -> {name, LazyStream.whereis({Web.Document, pid})} end)

    home = fn doc ->
      pid = system.documents[doc] && Server.find(system.documents[doc].tree.id)
      pid && Enum.find(@procs, &(servers[&1] == pid))
    end

    {Map.new(@docs, &{&1, flag.(&1)}), Map.new(servers, fn {name, pid} -> {name, pid != nil} end),
     Map.new(@docs, &{&1, home.(&1)})}
  end
end
