defmodule Web.Internal.DOM.Handle do
  @moduledoc false
  # A node for the user: a struct such as `Web.Element`, with a tree and an index.
  #
  # A document that never changed is a value, and a function reads it in the
  # process of the caller. After the first change, a process has the document:
  # see `Web.Internal.DOM.Server`. The flag of the tree tells it to each node that
  # came before the change, in each process of this node of Erlang. Such a node
  # asks the registry for the process, and the nodes that it gives have only the
  # process and no tree.
  #
  # A function of a module such as `Web.Node` gives a function of `Web.Internal.DOM`
  # with its arguments, never a closure: a closure would copy the document of the
  # caller to the process.
  #
  # On a different node of Erlang, a node that came before the change reads the
  # document as it was, and it cannot change it.

  alias Web.DOMException
  alias Web.Internal.DOM
  alias Web.Internal.DOM.Server

  @type t :: struct()
  @typedoc "A node of a tree in a process: the tree, the kind, and the index."
  @type place :: {reference(), atom(), DOM.index()}

  @doc "The node of a tree with this index, or `nil`."
  @spec node(DOM.t(), DOM.index() | nil) :: t() | nil
  def node(_tree, nil), do: nil

  # Each module has the same two fields. `struct!/2` would take most of the time
  # of a search with many results.
  def node(tree, index),
    do: %{__struct__: module(DOM.kind(tree, index)), tree: tree, index: index}

  defp module(:element), do: Web.Element
  defp module(:text), do: Web.Text
  defp module(:cdata), do: Web.CDATASection
  defp module(:comment), do: Web.Comment
  defp module(:processing_instruction), do: Web.ProcessingInstruction
  defp module(:doctype), do: Web.DocumentType
  defp module(:document), do: Web.Document
  defp module(:fragment), do: Web.DocumentFragment

  # ---- Reads ----

  @doc "The result of a function of the tree and the index, with more arguments."
  @spec value(t(), function(), [term()]) :: term()
  def value(node, fun, args \\ [])

  def value(%{tree: tree, index: index}, fun, args) do
    case process(tree) do
      nil -> call(fun, tree, index, args)
      pid -> Server.read(pid, :value, {tree.id, index}, fun, args)
    end
  end

  @doc "The node that a function finds, or `nil`."
  @spec one(t(), function(), [term()]) :: t() | nil
  def one(%{tree: tree, index: index}, fun, args \\ []) do
    case process(tree) do
      nil -> node(tree, call(fun, tree, index, args))
      pid -> wrap(tree, pid, Server.read(pid, :one, {tree.id, index}, fun, args))
    end
  end

  @doc "The nodes that a function finds."
  @spec many(t(), function(), [term()]) :: [t()]
  def many(%{tree: tree, index: index}, fun, args \\ []) do
    case process(tree) do
      nil ->
        Enum.map(call(fun, tree, index, args), &node(tree, &1))

      pid ->
        pid |> Server.read(:many, {tree.id, index}, fun, args) |> Enum.map(&wrap(tree, pid, &1))
    end
  end

  defp call(fun, tree, index, []), do: fun.(tree, index)
  defp call(fun, tree, index, [a]), do: fun.(tree, index, a)
  defp call(fun, tree, index, args), do: apply(fun, [tree, index | args])

  @doc "The process that has the document, or `nil` when it never changed."
  @spec process(DOM.t()) :: pid() | nil
  def process(%{pid: pid}) when is_pid(pid), do: pid

  def process(%{id: id, flag: flag}) do
    if node(id) == node() and :atomics.get(flag, 1) == 1, do: Server.find!(id)
  end

  @doc "A node of a tree in a process. `tree` is the tree of a node that led to it."
  @spec wrap(DOM.t(), pid(), place() | nil) :: t() | nil
  def wrap(_tree, _pid, nil), do: nil

  def wrap(%{id: id, pid: pid} = tree, pid, {id, kind, index}),
    do: %{__struct__: module(kind), tree: tree, index: index}

  def wrap(tree, pid, {id, kind, index}) do
    tree = %{
      tree
      | id: id,
        pid: pid,
        nodes: nil,
        contents: nil,
        prefixes: nil,
        flag: nil,
        host: nil,
        scope: nil
    }

    %{__struct__: module(kind), tree: tree, index: index}
  end

  @doc """
  The tree and the index that a node has now. A node that went to a different
  document has the place in that document.
  """
  @spec place(t()) :: {reference(), DOM.index()}
  def place(%{tree: tree, index: index}) do
    case process(tree) do
      nil -> {tree.id, index}
      pid -> Server.place(pid, {tree.id, index})
    end
  end

  @doc "The document of a node, also for a node that a program made, or `nil`."
  @spec document(t()) :: Web.Document.t() | nil
  def document(%{tree: tree} = node) do
    id = value(node, &DOM.document/2)

    cond do
      id == nil ->
        nil

      tree.document != nil and tree.document.id == id ->
        %Web.Document{tree: tree.document, index: 0}

      tree.id == id ->
        %Web.Document{tree: tree, index: 0}

      # The node is now in a tree of a different document, which is in a process.
      true ->
        wrap(tree, Server.find!(id), {id, :document, 0})
    end
  end

  @doc "Tells if two nodes have the same content."
  @spec equal?(t(), t()) :: boolean()
  def equal?(%{tree: tree, index: index} = node, %{tree: other, index: at} = to) do
    if process(tree) || process(other) do
      %{tree: tree} = copy(node, true, nil)
      %{tree: other} = copy(to, true, nil)
      DOM.equal?(tree, 0, other, 0)
    else
      DOM.equal?(tree, index, other, at)
    end
  end

  @doc "The contents of a template, or `nil` for a different element."
  @spec content(t()) :: Web.DocumentFragment.t() | nil
  def content(%{tree: tree, index: index} = node) do
    case process(tree) do
      nil ->
        content = DOM.content(tree, index)
        content && node(%{content | host: {tree, index}}, 0)

      _pid ->
        change(node, :content)
    end
  end

  # ---- Copies ----

  @doc """
  A copy of a node, as a tree of its own. `deep` tells to copy also the nodes below
  it. `document` is the document of the copy, or `nil`.
  """
  @spec copy(t(), boolean(), Web.Document.t() | nil) :: t()
  def copy(%{tree: tree} = node, deep, document) do
    {root, options} = value(node, &DOM.copy/3, [deep])
    options = if document, do: Map.merge(options, kind(document)), else: options
    root |> DOM.make(Map.put_new(options, :owner, tree.owner)) |> node(0)
  end

  @doc "A new node of a document, or a new node with no document for `nil`."
  @spec make(Web.Document.t() | nil, tuple()) :: t()
  def make(nil, root), do: root |> DOM.make(%{type: "text/html", quirks: :no}) |> node(0)
  def make(document, root), do: root |> DOM.make(kind(document)) |> node(0)

  defp kind(%Web.Document{tree: tree}),
    do: %{type: tree.type, quirks: tree.quirks, document: tree, owner: tree.owner}

  # ---- Changes ----

  @doc """
  Changes a document with a function of `Web.Internal.DOM.Mutation`, and returns its
  result. A node between the arguments can be from a different document.
  """
  @spec change(t(), atom(), [term()]) :: term()
  def change(%{} = node, name, args \\ []), do: node |> run(name, args) |> elem(1)

  defp run(node, name, args) do
    nodes = [node | Enum.filter(List.flatten(args), &is_struct/1)]

    case nodes |> Enum.map(&home(&1.tree)) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> run(Server.start(owner(node.tree)), nodes, node, name, args)
      [pid] -> run(pid, nodes, node, name, args)
      _ -> different_owners!()
    end
  end

  @doc "As `change/3`, for a function with no result. Returns the node."
  @spec update(t(), atom(), [term()]) :: t()
  def update(%{tree: tree, index: index} = node, name, args \\ []) do
    {pid, _result} = run(node, name, args)
    %{node | tree: wrap(tree, pid, {tree.id, :element, index}).tree}
  end

  @doc "The nodes of an argument: a node, a text, or a list of them."
  @spec nodes(t() | term() | [t() | term()]) :: [t() | String.t()]
  def nodes(nodes) do
    for node <- List.wrap(nodes), do: if(node?(node), do: node, else: to_string(node))
  end

  defp node?(node), do: match?(%{tree: %DOM{}, index: _}, node)

  defp run(pid, nodes, node, name, args) do
    trees =
      for tree <- Enum.map(nodes, & &1.tree) ++ documents(nodes),
          process(tree) == nil,
          uniq: true,
          do: for_server(tree)

    case Server.change(pid, trees, name, [pointer(node) | pointers(args)]) do
      # Another process took one of the trees after the search of the process.
      :different ->
        run(node, name, args)

      # The owner stopped after the search of the owner. The tree of each node
      # says if it was in the process.
      :stopped ->
        if Enum.any?(nodes, &in?(&1.tree, pid)),
          do: Server.stopped!(),
          else: run(node, name, args)

      {:value, value} ->
        {pid, value}

      {:node, place} ->
        {pid, wrap(node.tree, pid, place)}
    end
  end

  # The documents of the nodes that a program made, when a node can go from one
  # document to a different one. Such a node then finds its new document in the
  # process.
  defp documents(nodes) do
    documents = for %{tree: tree} <- nodes, uniq: true, do: tree.document || tree

    if match?([_, _ | _], Enum.uniq_by(documents, & &1.id)),
      do: for(%{tree: %{document: %{} = document}} <- nodes, do: document),
      else: []
  end

  # The process of a tree, or of the document around a fragment of a template.
  defp home(%{host: {tree, _index}} = fragment), do: process(fragment) || home(tree)

  defp home(%{id: id} = tree) do
    if node(id) != node() and tree.pid == nil do
      raise DOMException,
        name: "InvalidStateError",
        message:
          "The document is from a different node of Erlang, and it cannot change here. " <>
            "Make a copy with Web.Node.clone_node/2."
    end

    # A node that a program made goes to the process of its document.
    process(tree) || (tree.document && process(tree.document))
  end

  defp in?(%{pid: pid}, pid), do: true
  defp in?(%{document: %{pid: pid}}, pid), do: true
  defp in?(_tree, _pid), do: false

  # The owner can stop before the first change, for example a `Task` that parsed
  # the document.
  defp owner(%{owner: owner}),
    do:
      Enum.find(
        [owner, Web.Promise.owner()],
        self(),
        &(node(&1) == node() and Process.alive?(&1))
      )

  defp different_owners! do
    raise DOMException,
      name: "WrongDocumentError",
      message:
        "The nodes are in two documents that changed and that have different owners. " <>
          "Make a copy with Web.Node.clone_node/2."
  end

  # The process needs only the id of the document of a node that a program made.
  defp for_server(%{host: {host, index}} = tree),
    do: for_server(%{tree | host: nil}) |> Map.put(:host, {for_server(host), index})

  defp for_server(%{document: %{id: id}} = tree), do: %{tree | document: id}
  defp for_server(tree), do: tree

  defp pointer(%{tree: tree, index: index}), do: {:node, tree.id, index}

  defp pointers(args) do
    Enum.map(args, fn
      list when is_list(list) -> pointers(list)
      %{tree: _, index: _} = node -> pointer(node)
      other -> other
    end)
  end
end
