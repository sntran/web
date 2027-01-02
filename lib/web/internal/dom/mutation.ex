defmodule Web.Internal.DOM.Mutation do
  @moduledoc false
  # The algorithms of the DOM Standard that change a document. They run in the
  # process of `Web.Internal.DOM.Server`, which has the trees in its dictionary.
  #
  # A node is a place: `{tree id, index}`. Each public function gets the place of
  # the node that it is called on, and its other arguments, and returns
  # `{:node, place}` or `{:value, value}`.

  alias Web.DOMException
  alias Web.Internal.DOM
  alias Web.Internal.DOM.{Changes, CharacterData}

  @type place :: {reference(), DOM.index()}
  @type result :: {:node, place()} | {:value, term()}

  # ---- The trees ----

  @doc "A tree of this process."
  @spec tree(reference()) :: DOM.t()
  def tree(id), do: Process.get({DOM, id})

  @doc "Keeps a tree in this process."
  @spec put(DOM.t()) :: :ok
  def put(tree) do
    Process.put({DOM, tree.id}, tree)
    :ok
  end

  @doc "The place that a node has now."
  @spec resolve(place()) :: place()
  def resolve({id, index} = place) do
    case tree(id).changes.moved do
      %{^index => place} -> resolve(place)
      _ -> place
    end
  end

  # A change of the contents of a template is also a change of its document. A
  # template with a mark is the end, because all nodes above it have a mark. It can
  # also be in its own contents, but not below the first node: the error of
  # `append/2` leaves it in a fragment there.
  defp changed(tree) do
    put(tree)

    with {_, _} = host <- tree.host do
      {id, index} = resolve(host)
      tree = tree(id)
      if not is_map_key(tree.changes.marked, index), do: tree |> Changes.mark(index) |> changed()
    end

    :ok
  end

  defp kind({id, index}), do: DOM.kind(tree(id), index)
  defp item({id, index}), do: DOM.item(tree(id), index)

  defp parent({id, index}) do
    parent = DOM.parent(tree(id), index)
    parent && {id, parent}
  end

  defp next({id, index}) do
    next = DOM.next(tree(id), index)
    next && {id, next}
  end

  defp kinds({id, index}) do
    tree = tree(id)
    for child <- DOM.children(tree, index), do: {child, DOM.kind(tree, child)}
  end

  defp children({id, index}), do: for(child <- DOM.children(tree(id), index), do: {id, child})

  defp error!(name, message), do: raise(DOMException, name: name, message: message)

  # ---- 4.2.3: mutation algorithms ----

  # "Ensure pre-insertion validity", and the same steps of "replace". `old` is the
  # child that the node replaces, or `nil`.
  defp validate!(node, parent, child, old) do
    if kind(parent) not in [:document, :fragment, :element],
      do: error!("HierarchyRequestError", "This kind of node cannot have a child.")

    if inclusive_ancestor?(node, parent),
      do: error!("HierarchyRequestError", "The new child contains the parent.")

    if child != nil and parent(child) != parent,
      do: error!("NotFoundError", "The node is not a child of this node.")

    if not child?(kind(node), kind(parent), node, parent, child, old),
      do: error!("HierarchyRequestError", "The node is not possible at this place.")
  end

  defp child?(:document, _kind, _node, _parent, _child, _old), do: false

  defp child?(kind, :document, node, parent, child, old),
    do: kind not in [:text, :cdata] and document_child?(kind, node, kinds(parent), child, old)

  defp child?(kind, _kind, _node, _parent, _child, _old), do: kind != :doctype

  # The rules for the children of a document: one doctype, and after it one
  # element.
  defp document_child?(:fragment, node, siblings, child, old) do
    case for {_, kind} <- kinds(node), kind in [:element, :text, :cdata], do: kind do
      [] -> true
      [:element] -> document_child?(:element, node, siblings, child, old)
      _ -> false
    end
  end

  defp document_child?(:element, _node, siblings, child, old) do
    {_before, rest} = split(siblings, child)
    after_child = if old, do: Enum.drop(rest, 1), else: rest
    not has?(others(siblings, old), :element) and not has?(after_child, :doctype)
  end

  defp document_child?(:doctype, _node, siblings, child, old) do
    {before, _rest} = split(siblings, child)
    not has?(others(siblings, old), :doctype) and not has?(before, :element)
  end

  defp document_child?(_kind, _node, _siblings, _child, _old), do: true

  defp others(siblings, nil), do: siblings
  defp others(siblings, {_id, old}), do: Enum.reject(siblings, &(elem(&1, 0) == old))

  defp split(siblings, nil), do: {siblings, []}
  defp split(siblings, {_id, child}), do: Enum.split_while(siblings, &(elem(&1, 0) != child))

  defp has?(kinds, kind), do: List.keymember?(kinds, kind, 1)

  # "Host-including inclusive ancestor": the contents of a template are below it.
  defp inclusive_ancestor?(node, node), do: true

  defp inclusive_ancestor?(node, {id, index} = place) do
    case parent(place) do
      nil ->
        host = tree(id).host
        index == 0 and host != nil and inclusive_ancestor?(node, resolve(host))

      parent ->
        inclusive_ancestor?(node, parent)
    end
  end

  # "Insert" a node, or the children of a fragment, before a child or at the end.
  defp insert(node, parent, child) do
    if kind(node) == :fragment do
      node |> children() |> Enum.each(&insert_node(&1, parent, child))
      forget(node)
    else
      insert_node(node, parent, child)
    end
  end

  defp forget({id, index}), do: id |> tree() |> Changes.forget(index) |> put()

  defp insert_node(node, {id, index}, child) do
    {id, node} = node |> take() |> adopt(id)
    id |> tree() |> Changes.insert(index, node, child && elem(child, 1)) |> changed()
  end

  # "Remove" a node from its parent.
  defp take({id, index} = node) do
    id |> tree() |> Changes.detach(index) |> changed()
    node
  end

  # "Adopt" a node with no parent: it goes to the tree with this id.
  defp adopt({id, _index} = node, id), do: node

  defp adopt({from, index}, id) do
    {from, to, index} = Changes.move(tree(from), index, tree(id))
    put(from)
    put(to)

    # The contents that a program changed know their template.
    for {at, content} <- to.contents, live = tree(content.id), live.host != {id, at} do
      put(%{live | host: {id, at}})
    end

    {id, index}
  end

  # "Replace all" children with a node, or with none.
  defp replace_all(node, parent) do
    old = children(parent)
    Enum.each(old, &take/1)
    if node, do: insert(node, parent, nil)
    Enum.each(old, &forget/1)
  end

  # A new node with no parent, in the tree of a place.
  defp create({id, _index}, node) do
    {index, tree} = Changes.add(tree(id), node)
    put(tree)
    {id, index}
  end

  # ---- `Node` ----

  @spec insert_before(place(), place(), place() | nil) :: result()
  def insert_before(parent, node, child \\ nil) do
    validate!(node, parent, child, nil)
    child = if child == node, do: next(node), else: child
    insert(node, parent, child)
    {:node, resolve(node)}
  end

  @spec replace_child(place(), place(), place()) :: result()
  def replace_child(parent, node, child) do
    validate!(node, parent, child, child)
    next = next(child)
    next = if next == node, do: next(node), else: next
    take(child)
    insert(node, parent, next)
    {:node, child}
  end

  @spec remove_child(place(), place()) :: result()
  def remove_child(parent, child) do
    if parent(child) != parent,
      do: error!("NotFoundError", "The node is not a child of this node.")

    {:node, take(child)}
  end

  @doc "Sets the text of an element or of a fragment, or the data of a different node."
  @spec set_text(place(), String.t()) :: result()
  def set_text(place, text) do
    case kind(place) do
      kind when kind in [:element, :fragment] ->
        replace_all(if(text != "", do: create(place, {:text, text})), place)

      kind when kind in [:document, :doctype] ->
        :ok

      _ ->
        set_data(place, text)
    end

    {:value, :ok}
  end

  @doc "`nodeValue`: only some kinds of nodes have a value."
  @spec set_value(place(), String.t()) :: result()
  def set_value(place, value) do
    if kind(place) in [:text, :cdata, :comment, :processing_instruction],
      do: set_data(place, value),
      else: {:value, :ok}
  end

  @spec set_data(place(), String.t()) :: result()
  def set_data({id, index} = place, data) do
    case item(place) do
      {kind, _, _, _} -> {kind, nil, nil, data}
      {kind, _, _, target, _} -> {kind, nil, nil, target, data}
    end
    |> then(&Changes.put_item(tree(id), index, &1))
    |> changed()

    {:value, :ok}
  end

  @doc "`replaceData()`. The offset `:end` is for `appendData()`."
  @spec replace_data(place(), non_neg_integer() | :end, non_neg_integer(), String.t()) ::
          result()
  def replace_data(place, offset, count, data) do
    {before, _, rest} = CharacterData.split(data(place), offset, count)
    set_data(place, before <> data <> rest)
  end

  @doc "`splitText()`."
  @spec split_text(place(), non_neg_integer()) :: result()
  def split_text(place, offset) do
    data = data(place)
    {before, rest, _} = CharacterData.split(data, offset, byte_size(data))
    new = create(place, {:text, rest})
    if parent(place), do: insert(new, parent(place), next(place))
    set_data(place, before)
    {:node, new}
  end

  defp data(place) do
    case item(place) do
      {_, _, _, data} -> data
      {_, _, _, _, data} -> data
    end
  end

  @doc "`normalize()`: joins the texts below a node, and removes the empty ones."
  @spec normalize(place()) :: result()
  def normalize(place) do
    place |> children() |> join()
    {:value, :ok}
  end

  defp join([]), do: :ok

  defp join([first | rest]) do
    case item(first) do
      {:text, _, _, ""} ->
        take(first)
        join(rest)

      {:text, _, _, _} ->
        {texts, rest} = Enum.split_while(rest, &(kind(&1) == :text))
        if texts != [], do: set_data(first, Enum.map_join([first | texts], &data/1))
        Enum.each(texts, &take/1)
        join(rest)

      _ ->
        normalize(first)
        join(rest)
    end
  end

  # ---- `ParentNode` and `ChildNode` ----

  # "Convert nodes into a node": a text stands for a text node, and more than one
  # node go to a fragment first.
  defp convert([node], place), do: text_node(node, place)

  defp convert(nodes, place) do
    fragment = create(place, {:fragment, []})
    for node <- nodes, do: insert_before(fragment, node |> text_node(place) |> resolve())
    fragment
  end

  defp text_node(text, place) when is_binary(text), do: create(place, {:text, text})
  defp text_node(node, _place), do: node

  @spec append(place(), [place() | String.t()]) :: result()
  def append(parent, nodes) do
    insert_before(parent, convert(nodes, parent))
    {:value, :ok}
  end

  @spec prepend(place(), [place() | String.t()]) :: result()
  def prepend({id, index} = parent, nodes) do
    node = convert(nodes, parent)
    first = DOM.first_child(tree(id), index)
    insert_before(parent, node, first && {id, first})
    {:value, :ok}
  end

  @spec replace_children(place(), [place() | String.t()]) :: result()
  def replace_children(parent, nodes) do
    node = convert(nodes, parent)
    validate!(node, parent, nil, nil)
    replace_all(resolve(node), parent)
    {:value, :ok}
  end

  @spec before(place(), [place() | String.t()]) :: result()
  def before(place, nodes) do
    if parent = parent(place) do
      {id, _} = place
      previous = sibling(place, nodes, &DOM.previous/2)
      node = convert(nodes, parent)

      {_, index} = parent
      # The node itself is a child, if it is not one of the nodes.
      first = DOM.first_child(tree(id), index)
      insert_before(parent, node, if(previous, do: next(previous), else: first && {id, first}))
    end

    {:value, :ok}
  end

  @spec insert_after(place(), [place() | String.t()]) :: result()
  def insert_after(place, nodes) do
    if parent = parent(place) do
      next = sibling(place, nodes, &DOM.next/2)
      insert_before(parent, convert(nodes, parent), next)
    end

    {:value, :ok}
  end

  @spec replace_with(place(), [place() | String.t()]) :: result()
  def replace_with(place, nodes) do
    if parent = parent(place) do
      next = sibling(place, nodes, &DOM.next/2)
      node = convert(nodes, parent)

      if parent(place) == parent,
        do: replace_child(parent, node, place),
        else: insert_before(parent, node, next)
    end

    {:value, :ok}
  end

  # The first sibling in one direction that is not one of the nodes.
  defp sibling({id, index}, nodes, step) do
    case step.(tree(id), index) do
      nil -> nil
      at -> if {id, at} in nodes, do: sibling({id, at}, nodes, step), else: {id, at}
    end
  end

  @spec remove(place()) :: result()
  def remove(place) do
    take(place)
    {:value, :ok}
  end

  @doc "`insertAdjacentElement()` and `insertAdjacentText()`."
  @spec insert_adjacent(place(), atom(), place() | String.t()) :: result()
  def insert_adjacent({id, index} = place, position, node) do
    first = DOM.first_child(tree(id), index)

    {parent, child} =
      case position do
        :beforebegin -> {parent(place), place}
        :afterbegin -> {place, first && {id, first}}
        :beforeend -> {place, nil}
        :afterend -> {parent(place), next(place)}
      end

    if parent, do: insert_before(parent, text_node(node, place), child), else: {:value, nil}
  end

  @doc "No change, for a caller that already did it."
  @spec nothing(place()) :: result()
  def nothing(_place), do: {:value, :ok}

  # ---- Nodes from a parser ----

  @doc "Replaces the children with nodes in the form of `Web.Internal.DOM.Items`."
  @spec set_children(place(), {:parsed, [tuple()]}) :: result()
  def set_children(place, {:parsed, children}) do
    replace_all(create(place, {:fragment, children}), place)
    {:value, :ok}
  end

  @doc "`insertAdjacentHTML()`, and `outerHTML` for `:replace`."
  @spec insert_parsed(place(), atom(), {:parsed, [tuple()]}) :: result()
  def insert_parsed({id, index} = place, position, {:parsed, children}) do
    if position in [:beforebegin, :afterend, :replace] and parent(place) == nil,
      do: error!("NoModificationAllowedError", "The element has no parent.")

    fragment = create(place, {:fragment, children})
    first = DOM.first_child(tree(id), index)

    case position do
      :beforebegin -> insert(fragment, parent(place), place)
      :afterbegin -> insert(fragment, place, first && {id, first})
      :beforeend -> insert(fragment, place, nil)
      :afterend -> insert(fragment, parent(place), next(place))
      :replace -> replace_child(parent(place), fragment, place)
    end

    {:value, :ok}
  end

  # ---- Attributes ----

  defp put_attributes({id, index} = place, attributes) do
    item = put_elem(item(place), 5, attributes)
    id |> tree() |> Changes.put_item(index, item) |> changed()
    {:value, :ok}
  end

  # The name of an attribute of an HTML element in an HTML document is in lower
  # case.
  defp written({id, _index} = place, name),
    do: if(DOM.html?(tree(id), item(place)), do: DOM.down(name), else: name)

  @spec set_attribute(place(), String.t(), String.t()) :: result()
  def set_attribute(place, name, value) do
    name = written(place, name)
    attributes = elem(item(place), 5)

    attribute =
      case List.keyfind(attributes, name, 0) do
        nil -> {name, value}
        old -> put_elem(old, 1, value)
      end

    put_attributes(place, List.keystore(attributes, name, 0, attribute))
  end

  @spec remove_attribute(place(), String.t()) :: result()
  def remove_attribute(place, name),
    do: put_attributes(place, List.keydelete(elem(item(place), 5), written(place, name), 0))

  @doc "Sets the attribute with this namespace and this local name."
  @spec set_attribute_ns(place(), String.t(), tuple()) :: result()
  def set_attribute_ns({id, index} = place, value, {namespace, prefix, local} = parts) do
    name = if prefix, do: prefix <> ":" <> local, else: local
    attributes = elem(item(place), 5)

    case DOM.find_attribute_ns(tree(id), index, namespace, local) do
      nil ->
        attribute = if namespace, do: {name, value, parts}, else: {name, value}
        put_attributes(place, attributes ++ [attribute])

      old ->
        new = put_elem(old, 1, value)
        put_attributes(place, Enum.map(attributes, &if(&1 == old, do: new, else: &1)))
    end
  end

  @spec remove_attribute_ns(place(), String.t() | nil, String.t()) :: result()
  def remove_attribute_ns({id, index} = place, namespace, local) do
    old = DOM.find_attribute_ns(tree(id), index, namespace, local)
    put_attributes(place, List.delete(elem(item(place), 5), old))
  end

  @spec toggle_attribute(place(), String.t(), boolean() | nil) :: result()
  def toggle_attribute(place, name, force) do
    has = List.keymember?(elem(item(place), 5), written(place, name), 0)

    cond do
      has and force != true ->
        remove_attribute(place, name)
        {:value, false}

      not has and force != false ->
        set_attribute(place, name, "")
        {:value, true}

      true ->
        {:value, has}
    end
  end

  # ---- `DOMTokenList` ----

  @doc "Changes the words of an attribute, and returns the result of the method."
  @spec change_tokens(place(), String.t(), atom(), [term()]) :: result()
  def change_tokens(place, name, method, arguments) do
    value = DOM.attribute(item(place), name)
    words = DOM.words(value)
    {result, words} = tokens(method, words, arguments)

    # "The update steps": no attribute, and no word.
    if words != :same and not (value == nil and words == []),
      do: set_attribute(place, name, Enum.join(words, " "))

    {:value, result}
  end

  defp tokens(:add, words, tokens), do: {:ok, Enum.uniq(words ++ tokens)}
  defp tokens(:remove, words, tokens), do: {:ok, words -- tokens}

  defp tokens(:toggle, words, [token, force]) do
    case {token in words, force} do
      {true, true} -> {true, :same}
      {true, _} -> {false, List.delete(words, token)}
      {false, false} -> {false, :same}
      {false, _} -> {true, words ++ [token]}
    end
  end

  defp tokens(:replace, words, [token, new]) do
    if token in words,
      do: {true, words |> Enum.map(&if(&1 == token, do: new, else: &1)) |> Enum.uniq()},
      else: {false, :same}
  end

  # ---- Others ----

  @doc "The contents of a template. They are in this process from now on."
  @spec content(place()) :: result()
  def content({id, index}) do
    case DOM.content(tree(id), index) do
      nil -> {:value, nil}
      content -> {:content, %{content | host: {id, index}}}
    end
  end

  @doc "`adoptNode()`: the node leaves its parent and goes to the document."
  @spec adopt_node(place(), place()) :: result()
  def adopt_node({id, _index}, node) do
    if kind(node) == :document,
      do: error!("NotSupportedError", "A document cannot go to a different document.")

    {:node, node |> take() |> adopt(id)}
  end

  @doc "Sets `document.title`."
  @spec set_title(place(), String.t()) :: result()
  def set_title({id, index} = document, text) do
    tree = tree(id)
    top = DOM.first_element(tree, index)
    title = DOM.title(tree, index)

    case top && DOM.item(tree, top) do
      {:element, _, _, "svg", :svg, _, _, _} ->
        title = title || svg_title(document, {id, top})
        set_text({id, elem(title_place(title, id), 1)}, text)

      {:element, _, _, _, :html, _, _, _} ->
        head = DOM.section(tree, index, ["head"])
        title = if title, do: {id, title}, else: head && html_title(document, {id, head})
        title && set_text(title, text)

      _ ->
        nil
    end

    {:value, :ok}
  end

  defp title_place({_, _} = place, _id), do: place
  defp title_place(index, id), do: {id, index}

  defp svg_title(document, {id, top} = svg) do
    title = create(document, {:element, "title", :svg, [], 1, []})
    first = DOM.first_child(tree(id), top)
    insert(title, svg, first && {id, first})
    title
  end

  defp html_title(document, head) do
    title = create(document, {:element, "title", :html, [], 1, []})
    insert(title, head, nil)
    title
  end

  @doc "Sets `document.body`."
  @spec set_body(place(), place()) :: result()
  def set_body({id, index} = document, body) do
    if not match?(
         {:element, _, _, name, :html, _, _, _} when name in ["body", "frameset"],
         item(body)
       ),
       do: error!("HierarchyRequestError", "The node is not a <body> or a <frameset>.")

    tree = tree(id)
    top = DOM.first_element(tree, index)

    case DOM.section(tree, index, ["body", "frameset"]) do
      nil when top == nil -> error!("HierarchyRequestError", "The document has no element.")
      nil -> insert_before({id, top}, body)
      old when {id, old} == body -> :ok
      old -> replace_child({id, top}, body, {id, old})
    end

    _ = document
    {:value, :ok}
  end
end
