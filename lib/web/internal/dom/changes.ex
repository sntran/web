defmodule Web.Internal.DOM.Changes do
  @moduledoc false
  # What is different in a `Web.Internal.DOM` from the tree that the parser made.
  #
  #   * `items` has the items of new nodes and of nodes with new data.
  #   * `links` has the place of each node whose place is not the one of the
  #     parser: `{parent, previous, next}`. A node outside of the document has
  #     `{nil, nil, nil}`.
  #   * `ends` has `{first, last}` for each node whose children changed. Each of its
  #     children is in `links`.
  #   * `marked` has each node with a change in it or below it, and each new node.
  #     All nodes above a marked node are marked. Thus a search reads the items of
  #     the parser in a row below each node that is not marked.
  #   * `next` is the index of the next new node. The index of a node of the parser
  #     is its place in `nodes`, and it stays its number.
  #   * `moved` has the new place of each node that went to a different tree.
  #   * `given` has the new nodes that a program can have. Of the others, no entry
  #     stays when they leave the document: see `forget/2`.
  #
  # The functions here do not examine if a change is permitted: see
  # `Web.Internal.DOM.Mutation`.

  alias Web.Internal.DOM

  defstruct [:next, items: %{}, links: %{}, ends: %{}, marked: %{}, moved: %{}, given: %{}]

  @type t :: %__MODULE__{}

  @doc """
  Prepares a tree for changes. The attributes get the parts of their names, because
  an element can leave the elements that declare its prefixes.
  """
  @spec new(DOM.t()) :: DOM.t()
  def new(%{changes: nil, nodes: nodes} = tree) do
    named =
      for index <- 0..(tuple_size(nodes) - 1)//1,
          named?(elem(nodes, index)),
          do: {index, put_elem(elem(nodes, index), 5, DOM.named_attributes(tree, index))}

    nodes = Enum.reduce(named, nodes, fn {index, item}, nodes -> put_elem(nodes, index, item) end)
    %{tree | nodes: nodes, changes: %__MODULE__{next: tuple_size(nodes)}}
  end

  defp named?({:element, _, _, _, namespace, attributes, _, _}) when namespace != :html,
    do: Enum.any?(attributes, &name_with_parts?(elem(&1, 0)))

  defp named?({:element, _, _, _, _, attributes, _, _}),
    do: Enum.any?(attributes, &name_with_parts?(elem(&1, 0)))

  defp named?(_item), do: false

  defp name_with_parts?("xmlns"), do: true
  defp name_with_parts?(<<?:, _::binary>>), do: true
  defp name_with_parts?(<<_, rest::binary>>), do: name_with_parts?(rest)
  defp name_with_parts?(<<>>), do: false

  defp update(%{changes: changes} = tree, values), do: %{tree | changes: struct!(changes, values)}

  # ---- Data ----

  @doc "Gives a node a new item."
  @spec put_item(DOM.t(), DOM.index(), tuple()) :: DOM.t()
  def put_item(%{changes: changes} = tree, index, item),
    do: tree |> update(items: Map.put(changes.items, index, item)) |> mark(index)

  # Marks a node and the nodes above it.
  @spec mark(DOM.t(), DOM.index() | nil) :: DOM.t()
  def mark(tree, nil), do: tree
  def mark(%{changes: %{marked: marked}} = tree, index) when is_map_key(marked, index), do: tree

  def mark(%{changes: %{marked: marked}} = tree, index),
    do: tree |> update(marked: Map.put(marked, index, true)) |> mark(DOM.parent(tree, index))

  # ---- New nodes ----

  @doc """
  Makes nodes with no parent, from the form of `Web.Internal.DOM.Items`. Returns the
  index of the first one.
  """
  @spec add(DOM.t(), tuple()) :: {DOM.index(), DOM.t()}
  def add(tree, {kind, {prefix, name}, a, b, c, d}) do
    {index, tree} = add(tree, {kind, name, a, b, c, d})
    {index, %{tree | prefixes: Map.put(tree.prefixes, index, prefix)}}
  end

  def add(tree, {:element, name, namespace, attributes, _, children}) do
    {index, tree} = single(tree, {:element, nil, nil, name, namespace, attributes, nil, nil})
    {index, add_children(tree, index, children)}
  end

  def add(tree, {:template, name, scope, attributes, _, children}) do
    {index, tree} = single(tree, {:element, nil, nil, name, :html, attributes, nil, nil})
    options = %{type: tree.type, quirks: tree.quirks, scope: scope, owner: tree.owner}
    content = DOM.make({:fragment, children}, options)
    {index, %{tree | contents: Map.put(tree.contents, index, content)}}
  end

  def add(tree, {kind, children}) when kind == :fragment do
    {index, tree} = single(tree, {kind, nil, nil})
    {index, add_children(tree, index, children)}
  end

  def add(tree, {kind, data}), do: single(tree, {kind, nil, nil, data})
  def add(tree, {kind, target, data}), do: single(tree, {kind, nil, nil, target, data})

  defp single(%{changes: changes} = tree, item) do
    index = changes.next

    {index,
     update(tree,
       next: index + 1,
       items: Map.put(changes.items, index, item),
       links: Map.put(changes.links, index, {nil, nil, nil}),
       ends: Map.put(changes.ends, index, {nil, nil}),
       marked: Map.put(changes.marked, index, true)
     )}
  end

  # The last child is the first one in the form of `Items`.
  defp add_children(tree, parent, children) do
    children
    |> Enum.reverse()
    |> Enum.reduce(tree, fn child, tree ->
      {index, tree} = add(tree, child)
      insert(tree, parent, index, nil)
    end)
  end

  # ---- The place of a node ----

  # Puts all children of a node in `links`.
  defp touch(%{changes: %{ends: ends}} = tree, index) when is_map_key(ends, index), do: tree

  defp touch(%{changes: changes} = tree, index) do
    children = DOM.children(tree, index)
    links = link(children, nil, index, changes.links)
    ends = Map.put(changes.ends, index, {List.first(children), List.last(children)})
    tree |> update(links: links, ends: ends) |> mark(index)
  end

  defp link([], _previous, _parent, links), do: links

  defp link([index | rest], previous, parent, links),
    do: link(rest, index, parent, Map.put(links, index, {parent, previous, List.first(rest)}))

  @doc "Adds a node with no parent to the children of a node, before a child or as the last one."
  @spec insert(DOM.t(), DOM.index(), DOM.index(), DOM.index() | nil) :: DOM.t()
  def insert(tree, parent, index, next) do
    %{changes: %{links: links, ends: ends}} = tree = touch(tree, parent)
    {first, last} = Map.fetch!(ends, parent)
    previous = if next, do: elem(Map.fetch!(links, next), 1), else: last

    links =
      links
      |> Map.put(index, {parent, previous, next})
      |> put_link(previous, 2, index)
      |> put_link(next, 1, index)

    ends = Map.put(ends, parent, {if(previous, do: first, else: index), (next && last) || index})
    tree |> update(links: links, ends: ends) |> mark(parent)
  end

  @doc "Takes a node out of the children of its parent, if it has one."
  @spec detach(DOM.t(), DOM.index()) :: DOM.t()
  def detach(tree, index) do
    case DOM.parent(tree, index) do
      nil -> tree
      parent -> tree |> touch(parent) |> detach(index, parent)
    end
  end

  defp detach(%{changes: %{links: links, ends: ends}} = tree, index, parent) do
    {_, previous, next} = Map.fetch!(links, index)
    {first, last} = Map.fetch!(ends, parent)

    links =
      links
      |> Map.put(index, {nil, nil, nil})
      |> put_link(previous, 2, next)
      |> put_link(next, 1, previous)

    ends =
      Map.put(ends, parent, {
        if(previous, do: first, else: next),
        if(next, do: last, else: previous)
      })

    update(tree, links: links, ends: ends)
  end

  defp put_link(links, nil, _position, _value), do: links

  defp put_link(links, index, position, value),
    do: Map.update!(links, index, &put_elem(&1, position, value))

  # ---- Two trees ----

  @doc """
  Moves a node with no parent, and all nodes below it, to a different tree. Returns
  the two trees, and the new index. The old indexes stay in `moved`.
  """
  @spec move(DOM.t(), DOM.index(), DOM.t()) :: {DOM.t(), DOM.t(), DOM.index()}
  def move(from, index, %{changes: changes} = to) do
    indexes = order(from, index)
    numbers = indexes |> Enum.with_index(changes.next) |> Map.new()
    number = fn old -> old && Map.fetch!(numbers, old) end

    changes =
      Enum.reduce(indexes, %{changes | next: changes.next + length(indexes)}, fn old, changes ->
        new = Map.fetch!(numbers, old)
        link = if old == index, do: {nil, nil, nil}, else: place(from, old)

        %{
          changes
          | items: Map.put(changes.items, new, DOM.item(from, old)),
            links: Map.put(changes.links, new, map_link(link, number)),
            ends:
              Map.put(changes.ends, new, {
                number.(DOM.first_child(from, old)),
                number.(DOM.last_child(from, old))
              }),
            marked: Map.put(changes.marked, new, true),
            given: Map.put(changes.given, new, true)
        }
      end)

    to = %{
      to
      | changes: changes,
        prefixes: take(from.prefixes, to.prefixes, numbers),
        contents: take(from.contents, to.contents, numbers)
    }

    moved = Map.new(numbers, fn {old, new} -> {old, {to.id, new}} end)
    from = update(from, moved: Map.merge(from.changes.moved, moved))
    {from, to, Map.fetch!(numbers, index)}
  end

  defp place(tree, index),
    do: {DOM.parent(tree, index), DOM.previous(tree, index), DOM.next(tree, index)}

  defp map_link({parent, previous, next}, number),
    do: {number.(parent), number.(previous), number.(next)}

  # A tree of HTML has few prefixes and contents, and a part that moves is small.
  defp take(from, to, _numbers) when from == %{}, do: to

  defp take(from, to, numbers) do
    for {old, new} <- numbers, is_map_key(from, old), into: to, do: {new, Map.fetch!(from, old)}
  end

  @doc "A node and all nodes below it, in tree order."
  @spec order(DOM.t(), DOM.index()) :: [DOM.index()]
  def order(tree, index),
    do: [index | tree |> DOM.children(index) |> Enum.flat_map(&order(tree, &1))]

  # ---- Nodes that no program has ----

  @doc "Keeps in mind that a program has a node."
  @spec give(DOM.t(), DOM.index()) :: DOM.t()
  def give(%{nodes: nodes} = tree, index) when index < tuple_size(nodes), do: tree
  def give(%{changes: %{given: given}} = tree, index) when is_map_key(given, index), do: tree

  def give(%{changes: changes} = tree, index),
    do: update(tree, given: Map.put(changes.given, index, true))

  @doc """
  Removes the entries of a node with no parent, and of the nodes below it, when no
  program can have one of them. Without it, a document that gets a new text again and
  again keeps all the texts.
  """
  @spec forget(DOM.t(), DOM.index()) :: DOM.t()
  def forget(%{nodes: nodes, changes: changes} = tree, index) do
    indexes = order(tree, index)

    if Enum.all?(indexes, &(&1 >= tuple_size(nodes) and not is_map_key(changes.given, &1))) do
      tree = %{
        tree
        | contents: Map.drop(tree.contents, indexes),
          prefixes: Map.drop(tree.prefixes, indexes)
      }

      update(tree,
        items: Map.drop(changes.items, indexes),
        links: Map.drop(changes.links, indexes),
        ends: Map.drop(changes.ends, indexes),
        marked: Map.drop(changes.marked, indexes)
      )
    else
      tree
    end
  end
end
