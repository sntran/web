defmodule Web.Internal.DOM do
  @moduledoc false
  # A tree of nodes, as the public modules `Web.Document`, `Web.Element`, and the
  # others show it.
  #
  # `nodes` is a tuple of all nodes in tree order, and a node is the index of
  # its item. Each item starts with its kind, its parent, and its last
  # descendant (its own index when it has no child):
  #
  #     {:document, nil, last}
  #     {:fragment, nil, last}
  #     {:element, parent, last, name, namespace, attributes, previous, position}
  #     {:text, parent, last, data}
  #     {:cdata, parent, last, data}
  #     {:comment, parent, last, data}
  #     {:processing_instruction, parent, last, target, data}
  #     {:doctype, parent, last, name, public_id, system_id}
  #
  # Thus the descendants of a node are the items after it up to its last one, a
  # comparison of two numbers gives the tree order, and the next sibling comes
  # after the last descendant. `previous` is the element before an element, with
  # the same parent, or `nil`, and `position` is its place between them, from 1.
  #
  # The contents of a `<template>` are a separate tree, in `contents`. In an XML
  # document, `scope` has the namespaces of the prefixes outside of this tree.
  #
  # The namespace is `:html`, `:svg`, `:math`, `nil`, or a URL. `name` has no
  # prefix: only an element of an XML document can have one, and it is in
  # `prefixes`. An attribute has its whole name, and `attribute_name/4` finds its
  # namespace. An attribute that a program made, or that has left its document, is
  # `{name, value, {namespace, prefix, local name}}`.
  #
  # ## A tree that changed
  #
  # The parser gives a value. The first change moves the tree to a process, and
  # `changes` then has what is different from `nodes`: see
  # `Web.Internal.DOM.Changes`. The index of a node never changes. The functions of
  # this module read both forms of a tree, so the other modules must not use the
  # sequence of the indexes: `range/2` tells where they can.
  #
  # ## A node for the user
  #
  # It is a struct with `tree` and `index`: see `Web.Internal.DOM.Handle`. The
  # user gets it when a function returns it: the tree has no struct. `id` makes
  # the trees of two equal documents different, and `flag` is an `:atomics` array
  # that tells all processes if the tree changed. `owner` is the process that the
  # changes live with. `document` is the tree of `Web.Node.owner_document/1` for a
  # node that a program made, and `host` is the template of a fragment:
  # `{tree, index}`.

  alias Web.Internal.DOM.Items
  alias Web.Internal.HTML.{Selector, TreeBuilder}
  alias Web.Internal.HTMLContent
  alias Web.Internal.XML.{Parser, Serializer}

  @enforce_keys [:id, :type, :nodes, :contents, :prefixes, :quirks]
  defstruct [
    :id,
    :type,
    :nodes,
    :contents,
    :prefixes,
    :quirks,
    :flag,
    :owner,
    :pid,
    :document,
    :host,
    :changes,
    scope: %{}
  ]

  @type t :: %__MODULE__{}
  @type index :: non_neg_integer()

  @xml "http://www.w3.org/XML/1998/namespace"
  @xmlns "http://www.w3.org/2000/xmlns/"
  @xlink "http://www.w3.org/1999/xlink"

  @void ~w(area base basefont bgsound br col embed frame hr img input keygen link meta param source
    track wbr)
  # Scripting is disabled, so a `<noscript>` has elements.
  @raw ~w(style script xmp iframe noembed noframes plaintext)

  # ---- From the parser ----

  @doc "Parses an HTML document."
  @spec parse(String.t()) :: t()
  def parse(html) do
    with_room(html, fn ->
      {children, quirks} = TreeBuilder.parse(html)
      tree(:document, children, "text/html", quirks, %{})
    end)
  end

  # A parser makes data, and most of it stays. A process starts with a small
  # heap, and each time the heap grows, the garbage collector copies the tree that
  # is there. For a large document, this is more than half of the time. Thus the
  # process gets a large heap for the time of the work: one word for each byte of
  # the document, which is near the size of most trees.
  #
  # A process with a limit for its heap keeps its flags: the limit must be larger
  # than the first size.
  defp with_room(text, fun) do
    words = byte_size(text)

    [min_heap_size: min, max_heap_size: max] =
      Process.info(self(), [:min_heap_size, :max_heap_size])

    if words > min and max.size == 0 do
      Process.flag(:min_heap_size, words)

      try do
        fun.()
      after
        Process.flag(:min_heap_size, min)
      end
    else
      fun.()
    end
  end

  @parser_error "http://www.mozilla.org/newlayout/xml/parsererror.xml"

  @doc """
  Parses an XML document of this type. Text that is not correct gives a document
  with an element `<parsererror>`.
  """
  @spec parse(String.t(), String.t()) :: t()
  def parse(xml, type) do
    with_room(xml, fn ->
      children =
        case Parser.parse(xml) do
          {:ok, children} -> children
          {:error, text} -> [Items.element("parsererror", @parser_error, [], [{:text, text}])]
        end

      tree(:document, children, type, :no, %{})
    end)
  end

  defp tree(kind, children, type, quirks, scope),
    do: make({kind, children}, %{type: type, quirks: quirks, scope: scope})

  @doc """
  Makes a tree from nodes in the form of `Web.Internal.DOM.Items`. The root is
  `{:document | :fragment, children}`, or one node. `options` has the type, the
  quirks mode, and the scope.
  """
  @spec make(tuple(), map()) :: t()
  def make(root, %{type: type, quirks: quirks} = options) do
    {nodes, prefixes, templates} = Items.items(root)

    contents =
      Map.new(templates, fn {index, scope, children} ->
        {index, tree(:fragment, children, type, quirks, scope)}
      end)

    %__MODULE__{
      id: make_ref(),
      type: type,
      nodes: nodes,
      contents: contents,
      prefixes: prefixes,
      quirks: quirks,
      flag: :atomics.new(1, signed: false),
      owner: options[:owner] || Web.Promise.owner(),
      document: options[:document],
      scope: Map.get(options, :scope, %{})
    }
  end

  # ---- The tree ----

  @doc "The item of a node. Only its data are correct in a tree that changed."
  @spec item(t(), index()) :: tuple()
  def item(%{changes: nil, nodes: nodes}, index), do: elem(nodes, index)

  def item(%{changes: %{items: items}, nodes: nodes}, index) do
    case items do
      %{^index => item} -> item
      _ -> elem(nodes, index)
    end
  end

  @doc "The kind of a node, for example `:element`."
  @spec kind(t(), index()) :: atom()
  def kind(tree, index), do: tree |> item(index) |> elem(0)

  @doc """
  The indexes below a node, `{first, last}`, when the part of the tree below it is
  as the parser made it, else `nil`. `nodes` then has the correct items.
  """
  @spec range(t(), index()) :: {index(), index()} | nil
  def range(%{changes: %{marked: marked}}, index) when is_map_key(marked, index), do: nil
  def range(tree, index), do: {index + 1, last(tree, index)}

  # The last descendant of a node, for the parser.
  defp last(tree, index), do: elem(elem(tree.nodes, index), 2)

  @doc """
  The place of a node that is not the one of the parser: `{parent, previous, next}`,
  or `nil`.
  """
  @spec link(t(), index()) :: tuple() | nil
  def link(%{changes: nil}, _index), do: nil
  def link(%{changes: %{links: links}}, index), do: Map.get(links, index)

  # The first and the last child of a node whose children changed, or `nil`.
  defp ends(%{changes: nil}, _index), do: nil
  defp ends(%{changes: %{ends: ends}}, index), do: Map.get(ends, index)

  @spec parent(t(), index()) :: index() | nil
  def parent(tree, index) do
    case link(tree, index) do
      nil -> elem(elem(tree.nodes, index), 1)
      {parent, _, _} -> parent
    end
  end

  @spec parent_element(t(), index()) :: index() | nil
  def parent_element(tree, index) do
    parent = parent(tree, index)
    if element?(tree, parent), do: parent
  end

  @doc "The node above all others: a document, a fragment, or a node with no parent."
  @spec root(t(), index()) :: index()
  def root(%{changes: nil}, _index), do: 0

  def root(tree, index) do
    case parent(tree, index) do
      nil -> index
      parent -> root(tree, parent)
    end
  end

  @spec element?(t(), index() | nil) :: boolean()
  def element?(_tree, nil), do: false
  def element?(tree, index), do: kind(tree, index) == :element

  @spec first_child(t(), index()) :: index() | nil
  def first_child(tree, index) do
    case ends(tree, index) do
      nil -> if last(tree, index) > index, do: index + 1
      {first, _} -> first
    end
  end

  @spec last_child(t(), index()) :: index() | nil
  def last_child(tree, index) do
    case ends(tree, index) do
      nil -> if last(tree, index) > index, do: child(tree.nodes, last(tree, index), index)
      {_, last} -> last
    end
  end

  @doc "The children of a node."
  @spec children(t(), index()) :: [index()]
  def children(tree, index) do
    case ends(tree, index) do
      nil -> siblings(tree.nodes, index + 1, last(tree, index))
      {first, _} -> chain(tree, first)
    end
  end

  defp siblings(_nodes, index, last) when index > last, do: []

  defp siblings(nodes, index, last),
    do: [index | siblings(nodes, elem(elem(nodes, index), 2) + 1, last)]

  defp chain(_tree, nil), do: []
  defp chain(tree, index), do: [index | chain(tree, next(tree, index))]

  @spec next(t(), index()) :: index() | nil
  def next(tree, index) do
    case link(tree, index) do
      nil ->
        item = elem(tree.nodes, index)
        next = elem(item, 2) + 1
        parent = elem(item, 1)
        if parent && next <= last(tree, parent), do: next

      {_, _, next} ->
        next
    end
  end

  # For the parser, the node before a node is its previous sibling, or the last
  # descendant of that sibling.
  @spec previous(t(), index()) :: index() | nil
  def previous(tree, index) do
    case link(tree, index) do
      nil ->
        case elem(elem(tree.nodes, index), 1) do
          nil -> nil
          parent when parent == index - 1 -> nil
          parent -> child(tree.nodes, index - 1, parent)
        end

      {_, previous, _} ->
        previous
    end
  end

  # The child of `parent` that is this node, or that has it below it.
  defp child(nodes, index, parent) do
    case elem(elem(nodes, index), 1) do
      ^parent -> index
      above -> child(nodes, above, parent)
    end
  end

  @doc "The children that are elements."
  @spec elements(t(), index()) :: [index()]
  def elements(tree, index) do
    case ends(tree, index) do
      nil -> elements(tree.nodes, index + 1, last(tree, index))
      {first, _} -> tree |> chain(first) |> Enum.filter(&element?(tree, &1))
    end
  end

  defp elements(_nodes, index, last) when index > last, do: []

  defp elements(nodes, index, last) do
    case elem(nodes, index) do
      {:element, _, end_of, _, _, _, _, _} -> [index | elements(nodes, end_of + 1, last)]
      _ -> elements(nodes, index + 1, last)
    end
  end

  @doc "The element, and its siblings that are elements. An element can have no parent."
  @spec same_level(t(), index()) :: [index()]
  def same_level(tree, index) do
    case parent(tree, index) do
      nil -> [index]
      parent -> elements(tree, parent)
    end
  end

  @doc "The first child that is an element, or `nil`."
  @spec first_element(t(), index()) :: index() | nil
  def first_element(tree, index) do
    first = first_child(tree, index)
    if first == nil or element?(tree, first), do: first, else: next_element(tree, first)
  end

  @doc "The last child that is an element, or `nil`."
  @spec last_element(t(), index()) :: index() | nil
  def last_element(tree, index) do
    last = last_child(tree, index)
    if last == nil or element?(tree, last), do: last, else: previous_element(tree, last)
  end

  @doc "The number of the children that are elements."
  @spec element_count(t(), index()) :: non_neg_integer()
  def element_count(tree, index) do
    case {ends(tree, index), last_element(tree, index)} do
      {_, nil} -> 0
      {nil, last} -> elem(elem(tree.nodes, last), 7)
      _ -> length(elements(tree, index))
    end
  end

  @doc "The next sibling that is an element."
  @spec next_element(t(), index()) :: index() | nil
  def next_element(tree, index) do
    next = next(tree, index)
    if next == nil or element?(tree, next), do: next, else: next_element(tree, next)
  end

  @doc "The previous sibling that is an element."
  @spec previous_element(t(), index()) :: index() | nil
  def previous_element(tree, index) do
    with nil <- link(tree, index),
         {:element, _, _, _, _, _, previous, _} <- elem(tree.nodes, index) do
      previous
    else
      _ ->
        previous = previous(tree, index)

        if previous == nil or element?(tree, previous),
          do: previous,
          else: previous_element(tree, previous)
    end
  end

  @doc "Tells if the second node is the first one, or below it."
  @spec contains?(t(), index(), index() | nil) :: boolean()
  def contains?(_tree, _index, nil), do: false
  def contains?(%{changes: nil} = tree, index, at), do: at in index..last(tree, index)
  def contains?(_tree, index, index), do: true
  def contains?(tree, index, at), do: contains?(tree, index, parent(tree, at))

  @doc """
  Tells if the first node comes before the second one. They have the same root, and
  none of them is below the other one.
  """
  @spec before?(t(), index(), index()) :: boolean()
  def before?(%{changes: nil}, index, at), do: index < at
  def before?(tree, index, at), do: before?(tree, path(tree, index, []), path(tree, at, []), nil)

  defp before?(tree, [same | path], [same | other], _above), do: before?(tree, path, other, same)

  defp before?(tree, [index | _], [at | _], above),
    do: index == tree |> children(above) |> Enum.find(&(&1 in [index, at]))

  # The nodes from the root to a node.
  defp path(_tree, nil, path), do: path
  defp path(tree, index, path), do: path(tree, parent(tree, index), [index | path])

  @doc "The elements below a node for which the function gives true, in tree order."
  @spec find_all(t(), index(), (tuple(), index() -> boolean())) :: [index()]
  def find_all(tree, index, fun) do
    case range(tree, index) do
      {first, last} ->
        find_all(tree.nodes, first, last, fun)

      nil ->
        for child <- children(tree, index),
            found <- own(tree, child, fun) ++ find_all(tree, child, fun),
            do: found
    end
  end

  defp own(tree, index, fun) do
    item = item(tree, index)
    if elem(item, 0) == :element and fun.(item, index), do: [index], else: []
  end

  defp find_all(_nodes, index, last, _fun) when index > last, do: []

  defp find_all(nodes, index, last, fun) do
    item = elem(nodes, index)

    if elem(item, 0) == :element and fun.(item, index),
      do: [index | find_all(nodes, index + 1, last, fun)],
      else: find_all(nodes, index + 1, last, fun)
  end

  @doc "The first element below a node for which the function gives true, or `nil`."
  @spec find(t(), index(), (tuple(), index() -> boolean())) :: index() | nil
  def find(tree, index, fun) do
    case range(tree, index) do
      {first, last} ->
        find(tree.nodes, first, last, fun)

      nil ->
        tree
        |> children(index)
        |> Enum.find_value(&(List.first(own(tree, &1, fun)) || find(tree, &1, fun)))
    end
  end

  defp find(_nodes, index, last, _fun) when index > last, do: nil

  defp find(nodes, index, last, fun) do
    item = elem(nodes, index)

    if elem(item, 0) == :element and fun.(item, index),
      do: index,
      else: find(nodes, index + 1, last, fun)
  end

  @doc "The contents of a template, as they are now, or `nil`."
  @spec content(t(), index()) :: t() | nil
  def content(%{changes: nil, contents: contents}, index), do: Map.get(contents, index)

  # A template can change after its document moved to a process.
  def content(%{contents: contents}, index) do
    case contents do
      %{^index => content} -> Process.get({__MODULE__, content.id}, content)
      _ -> nil
    end
  end

  @doc "The value of an attribute, or `nil`."
  @spec attribute(tuple(), String.t()) :: String.t() | nil
  def attribute({:element, _, _, _, _, attributes, _, _}, name) do
    case List.keyfind(attributes, name, 0) do
      nil -> nil
      attribute -> elem(attribute, 1)
    end
  end

  @doc "Tells if it is an HTML element in an HTML document: the case of its names has no effect."
  @spec html?(t(), tuple()) :: boolean()
  def html?(tree, item), do: elem(item, 4) == :html and tree.type == "text/html"

  @doc "The value of an attribute with this name in the tag, or `nil`."
  @spec get_attribute(t(), index(), String.t()) :: String.t() | nil
  def get_attribute(tree, index, name) do
    item = item(tree, index)
    attribute(item, if(html?(tree, item), do: down(name), else: name))
  end

  @spec prefix(t(), index()) :: String.t() | nil
  def prefix(tree, index), do: tree.prefixes[index]

  @doc "The name of an element, with its prefix."
  @spec qualified_name(t(), index()) :: String.t()
  def qualified_name(tree, index) do
    name = elem(item(tree, index), 3)

    case tree.prefixes do
      %{^index => prefix} -> prefix <> ":" <> name
      _ -> name
    end
  end

  @doc "The tag name of an element: an HTML element of an HTML document has it in upper case."
  @spec tag_name(t(), index()) :: String.t()
  def tag_name(tree, index) do
    name = qualified_name(tree, index)
    if html?(tree, item(tree, index)), do: String.upcase(name, :ascii), else: name
  end

  @doc "The first element of the tree with this `id`, or `nil`."
  @spec by_id(t(), index(), String.t()) :: index() | nil
  def by_id(_tree, _root, ""), do: nil
  def by_id(tree, root, id), do: find(tree, root, fn item, _ -> attribute(item, "id") == id end)

  # ---- A document ----

  @doc """
  The id of the tree with the document of a node, or `nil` for the document itself and
  for a node with none.
  """
  @spec document(t(), index()) :: reference() | nil
  def document(tree, index) do
    case {kind(tree, 0), tree.document} do
      {:document, _} -> if index != 0, do: tree.id
      {_, %{id: id}} -> id
      {_, id} -> id
    end
  end

  @doc "Tells if the document has the node."
  @spec connected?(t(), index()) :: boolean()
  def connected?(tree, index), do: kind(tree, root(tree, index)) == :document

  @spec doctype(t(), index()) :: index() | nil
  def doctype(tree, index),
    do: tree |> children(index) |> Enum.find(&(kind(tree, &1) == :doctype))

  @doc "A child of `<html>` with one of these names, or `nil`."
  @spec section(t(), index(), [String.t()]) :: index() | nil
  def section(tree, index, names) do
    top = first_element(tree, index)

    if top && named?(item(tree, top), ["html"]),
      do: tree |> elements(top) |> Enum.find(&named?(item(tree, &1), names))
  end

  @doc "The element with the title of a document, or `nil`."
  @spec title(t(), index()) :: index() | nil
  def title(tree, index) do
    top = first_element(tree, index)

    if top && match?({:element, _, _, "svg", :svg, _, _, _}, item(tree, top)) do
      tree
      |> elements(top)
      |> Enum.find(&match?({:element, _, _, "title", :svg, _, _, _}, item(tree, &1)))
    else
      find(tree, index, fn item, _ -> named?(item, ["title"]) end)
    end
  end

  @spec title_text(t(), index()) :: String.t()
  def title_text(tree, index) do
    title = title(tree, index)
    if title, do: tree |> child_text(title) |> collapse(), else: ""
  end

  @doc "The HTML elements with one of these names, and with an attribute if it is not `nil`."
  @spec html_elements(t(), index(), [String.t()], String.t() | nil) :: [index()]
  def html_elements(tree, index, names, name) do
    find_all(tree, index, fn item, _ ->
      named?(item, names) and (name == nil or attribute(item, name) != nil)
    end)
  end

  @doc "The HTML elements with this value of the attribute `name`."
  @spec by_name(t(), index(), String.t()) :: [index()]
  def by_name(tree, index, name) do
    find_all(tree, index, fn item, _ ->
      elem(item, 4) == :html and attribute(item, "name") == name
    end)
  end

  defp named?({:element, _, _, name, namespace, _, _, _}, names),
    do: namespace == :html and name in names

  defp named?(_item, _names), do: false

  @doc "The position of the second node, as `Node.compareDocumentPosition()`, or `nil`."
  @spec position(t(), index(), index()) :: :before | :after | :above | :below | :same | nil
  def position(tree, index, at) do
    cond do
      index == at -> :same
      contains?(tree, at, index) -> :above
      contains?(tree, index, at) -> :below
      root(tree, index) != root(tree, at) -> nil
      before?(tree, index, at) -> :after
      true -> :before
    end
  end

  # ---- Markup for an element ----

  @doc """
  What a parser must know to parse the content of an element, or `nil` for a node
  that is not an element.
  """
  @spec context(t(), index()) :: map() | nil
  def context(tree, index) do
    {:element, _, _, name, namespace, attributes, _, _} = item(tree, index)

    %{
      type: tree.type,
      quirks: tree.quirks,
      name: name,
      namespace: namespace,
      attributes: attributes,
      form: tree |> path(index, []) |> Enum.any?(&named?(item(tree, &1), ["form"])),
      scope: if(tree.type != "text/html", do: namespaces(tree, index))
    }
  end

  @doc "The context for `outerHTML`, or `nil` for an element with no parent."
  @spec outer_context(t(), index()) :: map() | nil
  def outer_context(tree, index) do
    parent = parent(tree, index)
    parent && parent_context(tree, parent, &context/2)
  end

  @doc "The context for `insertAdjacentHTML()`."
  @spec adjacent_context(t(), index(), atom()) :: map()
  def adjacent_context(tree, index, position) when position in [:afterbegin, :beforeend] do
    case context(tree, index) do
      # The content of `<html>` would get a `<head>` and a `<body>`.
      %{type: "text/html", name: "html", namespace: :html} = context -> %{context | name: "body"}
      context -> context
    end
  end

  def adjacent_context(tree, index, _position),
    do: parent_context(tree, parent(tree, index), &adjacent_context(&1, &2, :beforeend))

  # The parent can be a fragment: the content of a `<body>` is then the context.
  defp parent_context(tree, parent, context) do
    case parent && kind(tree, parent) do
      :element ->
        context.(tree, parent)

      :fragment ->
        scope =
          if tree.type != "text/html", do: Map.merge(%{nil => "", "xml" => @xml}, tree.scope)

        %{
          type: tree.type,
          quirks: tree.quirks,
          name: "body",
          namespace: :html,
          attributes: [],
          form: false,
          scope: scope
        }

      _ ->
        raise Web.DOMException,
          name: "NoModificationAllowedError",
          message: "The element has no parent that can change."
    end
  end

  # The namespaces of the prefixes at an element. `nil` is for the default one.
  defp namespaces(tree, index) do
    tree
    |> path(index, [])
    |> Enum.filter(&element?(tree, &1))
    |> Enum.reduce(Map.put(tree.scope, "xml", @xml), &namespaces(tree, &1, &2))
  end

  # The same, with the namespaces of the elements around the element.
  defp namespaces(tree, index, scope) do
    {:element, _, _, _, namespace, attributes, _, _} = item(tree, index)
    scope = Map.put(scope, tree.prefixes[index], namespace_uri(namespace) || "")

    Enum.reduce(attributes, scope, fn attribute, scope ->
      case attribute_name(tree, index, attribute) do
        {@xmlns, nil, _} -> Map.put(scope, nil, elem(attribute, 1))
        {@xmlns, _, prefix} -> Map.put(scope, prefix, elem(attribute, 1))
        _ -> scope
      end
    end)
  end

  @doc """
  Parses the content of an element with this context. Returns the nodes in the form
  of `Web.Internal.DOM.Items`, or the message of an error of XML.
  """
  @spec parse_content(String.t(), map()) :: {:ok, [tuple()]} | {:error, String.t()}
  def parse_content(text, %{type: "text/html"} = context) do
    children = TreeBuilder.parse_fragment(text, context)
    # Only these attributes have a namespace.
    if String.contains?(text, ["xlink", "XLINK", "xml", "XML"]),
      do: {:ok, with_names(children, context)},
      else: {:ok, children}
  end

  def parse_content(text, context) do
    with {:ok, children} <- Parser.parse_fragment(text, context.scope),
         do: {:ok, with_names(children, context)}
  end

  # An attribute needs the parts of its name before it goes to a different tree.
  defp with_names(children, %{type: type, quirks: quirks, scope: scope}) do
    options = %{type: type, quirks: quirks, scope: scope || %{}}
    {{:fragment, children}, _options} = {:fragment, children} |> make(options) |> copy(0, true)
    children
  end

  # ---- Copies ----

  @doc """
  A copy of a node, in the form of `Web.Internal.DOM.Items`, and the options for
  `make/2`.
  """
  @spec copy(t(), index(), boolean()) :: {tuple(), map()}
  def copy(tree, index, deep) do
    {copy_node(tree, index, deep), %{type: tree.type, quirks: tree.quirks, scope: tree.scope}}
  end

  defp copy_node(tree, index, deep) do
    case item(tree, index) do
      {:element, _, _, name, namespace, _, _, _} ->
        attributes = named_attributes(tree, index)
        name = prefixed(tree, index, name)
        children = copies(tree, index, deep)

        case content(tree, index) do
          nil ->
            Items.element(name, namespace, attributes, children)

          content ->
            Items.template(name, content.scope, attributes, copies(content, 0, deep), children)
        end

      {kind, _, _} ->
        {kind, copies(tree, index, deep)}

      {kind, _, _, data} ->
        {kind, data}

      {kind, _, _, target, data} ->
        {kind, target, data}

      {:doctype, _, _, name, public, system} ->
        {:doctype, name, public, system}
    end
  end

  # The last child is the first one.
  defp copies(_tree, _index, false), do: []

  defp copies(tree, index, true),
    do: tree |> children(index) |> Enum.reverse() |> Enum.map(&copy_node(tree, &1, true))

  defp prefixed(tree, index, name) do
    case tree.prefixes do
      %{^index => prefix} -> {prefix, name}
      _ -> name
    end
  end

  # ---- Searches ----

  @doc "The elements below a node with this tag name."
  @spec by_tag_name(t(), index(), String.t()) :: [index()]
  def by_tag_name(tree, index, "*"), do: find_all(tree, index, fn _, _ -> true end)

  def by_tag_name(tree, index, name) do
    lower = if tree.type == "text/html", do: down(name), else: name

    if tree.prefixes == %{},
      do: find_all(tree, index, fn item, _ -> elem(item, 3) == cased(item, name, lower) end),
      else:
        find_all(tree, index, fn item, at ->
          qualified_name(tree, at) == cased(item, name, lower)
        end)
  end

  defp cased(item, name, lower), do: if(elem(item, 4) == :html, do: lower, else: name)

  @doc "The elements below a node with this namespace and this name. `\"*\"` is for each one."
  @spec by_tag_name_ns(t(), index(), String.t() | nil, String.t()) :: [index()]
  def by_tag_name_ns(tree, index, namespace, name) do
    namespace = if namespace == "", do: nil, else: namespace

    find_all(tree, index, fn item, _ ->
      (name == "*" or elem(item, 3) == name) and
        (namespace == "*" or namespace_uri(elem(item, 4)) == namespace)
    end)
  end

  @doc "The URL of a namespace, or `nil`."
  @spec namespace_uri(atom() | String.t()) :: String.t() | nil
  def namespace_uri(:html), do: "http://www.w3.org/1999/xhtml"
  def namespace_uri(:svg), do: "http://www.w3.org/2000/svg"
  def namespace_uri(:math), do: "http://www.w3.org/1998/Math/MathML"
  def namespace_uri(namespace), do: namespace

  @doc "The namespace of an element for a URL: the opposite of `namespace_uri/1`."
  @spec namespace(String.t() | nil) :: atom() | String.t()
  def namespace("http://www.w3.org/1999/xhtml"), do: :html
  def namespace("http://www.w3.org/2000/svg"), do: :svg
  def namespace("http://www.w3.org/1998/Math/MathML"), do: :math
  def namespace(url), do: url

  @doc """
  The parts of the name of an attribute of an element: `{namespace, prefix, local name}`.

  The parser does not give the namespace. In an HTML document, only some attributes
  of SVG and MathML have one. In an XML document, the elements around the attribute
  declare it. A tree that changed has the parts in each attribute with a namespace,
  because an element can leave the elements around it.
  """
  @spec attribute_name(t(), index(), tuple()) ::
          {String.t() | nil, String.t() | nil, String.t()}
  def attribute_name(_tree, _index, {_name, _value, parts}), do: parts

  def attribute_name(%{changes: nil} = tree, index, {name, _value}),
    do: parsed_name(tree, index, name)

  def attribute_name(_tree, _index, {name, _value}), do: {nil, nil, name}

  defp parsed_name(%{type: "text/html"} = tree, index, name) do
    case {elem(item(tree, index), 4), name} do
      {:html, _} ->
        {nil, nil, name}

      {_, "xmlns"} ->
        {@xmlns, nil, name}

      {_, "xmlns:xlink"} ->
        {@xmlns, "xmlns", "xlink"}

      {_, "xml:" <> local} when local in ["lang", "space"] ->
        {@xml, "xml", local}

      {_, "xlink:" <> local} when local in ~w(actuate arcrole href role show title type) ->
        {@xlink, "xlink", local}

      _ ->
        {nil, nil, name}
    end
  end

  defp parsed_name(_tree, _index, "xmlns"), do: {@xmlns, nil, "xmlns"}

  defp parsed_name(tree, index, name) do
    case :binary.split(name, ":") do
      [name] -> {nil, nil, name}
      [prefix, local] -> {attribute_namespace(tree, index, prefix), prefix, local}
    end
  end

  defp attribute_namespace(tree, index, prefix),
    do: lookup_namespace(tree, index, prefix) || Map.fetch!(tree.scope, prefix)

  @doc """
  The attributes of an element, with the parts of each name that has a namespace or a
  colon.
  """
  @spec named_attributes(t(), index()) :: [tuple()]
  def named_attributes(tree, index) do
    for attribute <- elem(item(tree, index), 5),
        do: named(attribute, attribute_name(tree, index, attribute))
  end

  defp named(attribute, {nil, _, name}) do
    if String.contains?(name, ":"),
      do: {name, elem(attribute, 1), {nil, nil, name}},
      else: attribute
  end

  defp named(attribute, parts), do: {elem(attribute, 0), elem(attribute, 1), parts}

  @doc "The value of an attribute with this namespace and this local name, or `nil`."
  @spec attribute_ns(t(), index(), String.t() | nil, String.t()) :: String.t() | nil
  def attribute_ns(tree, index, namespace, local) do
    namespace = if namespace == "", do: nil, else: namespace

    case find_attribute_ns(tree, index, namespace, local) do
      nil -> nil
      attribute -> elem(attribute, 1)
    end
  end

  @doc "The attribute with this namespace, or `nil`, and this local name, or `nil`."
  @spec find_attribute_ns(t(), index(), String.t() | nil, String.t()) :: tuple() | nil
  def find_attribute_ns(tree, index, namespace, local) do
    Enum.find(elem(item(tree, index), 5), fn attribute ->
      String.ends_with?(elem(attribute, 0), local) and
        match?({^namespace, _, ^local}, attribute_name(tree, index, attribute))
    end)
  end

  @doc "The namespace of a prefix at a node, or `nil`."
  @spec namespace_at(t(), index(), String.t() | nil) :: String.t() | nil
  def namespace_at(tree, index, prefix),
    do: lookup_namespace(tree, lookup_start(tree, index), prefix)

  @doc "A prefix of a namespace at a node, or `nil`."
  @spec prefix_at(t(), index(), String.t()) :: String.t() | nil
  def prefix_at(tree, index, namespace),
    do: lookup_prefix(tree, lookup_start(tree, index), namespace)

  # The element where a lookup starts, or `nil`.
  defp lookup_start(tree, index) do
    case kind(tree, index) do
      :element -> index
      :document -> first_element(tree, index)
      _ -> parent_element(tree, index)
    end
  end

  @doc """
  The namespace of a prefix at an element, or `nil`. The prefix `nil` is for the
  default namespace.
  """
  @spec lookup_namespace(t(), index() | nil, String.t() | nil) :: String.t() | nil
  def lookup_namespace(_tree, _index, "xml"), do: @xml
  def lookup_namespace(_tree, _index, "xmlns"), do: @xmlns
  def lookup_namespace(_tree, nil, _prefix), do: nil

  def lookup_namespace(tree, index, prefix) do
    case own_namespace(tree, index, item(tree, index), prefix) do
      nil -> lookup_namespace(tree, parent(tree, index), prefix)
      "" -> nil
      namespace -> namespace
    end
  end

  # The namespace that an element gives to a prefix, or `nil`. An empty text is
  # for no namespace.
  defp own_namespace(tree, index, {:element, _, _, _, namespace, _, _, _} = item, prefix) do
    name = if prefix, do: "xmlns:" <> prefix, else: "xmlns"

    if namespace != nil and tree.prefixes[index] == prefix,
      do: namespace_uri(namespace),
      else: declared(tree, index, List.keyfind(elem(item, 5), name, 0))
  end

  # A document and a fragment end the lookup.
  defp own_namespace(_tree, _index, _item, _prefix), do: ""

  defp declared(_tree, _index, nil), do: nil

  defp declared(tree, index, attribute) do
    if elem(attribute_name(tree, index, attribute), 0) == @xmlns, do: elem(attribute, 1)
  end

  @doc "A prefix of a namespace at an element, or `nil`."
  @spec lookup_prefix(t(), index() | nil, String.t()) :: String.t() | nil
  def lookup_prefix(_tree, nil, _namespace), do: nil

  def lookup_prefix(tree, index, namespace) do
    case item(tree, index) do
      {:element, _, _, _, own, attributes, _, _} ->
        prefix = if namespace_uri(own) == namespace, do: tree.prefixes[index]

        prefix || Enum.find_value(attributes, &declared_prefix(tree, index, &1, namespace)) ||
          lookup_prefix(tree, parent(tree, index), namespace)

      _ ->
        nil
    end
  end

  # The prefix that an attribute gives to a namespace, or `nil`.
  defp declared_prefix(tree, index, attribute, namespace) do
    with {@xmlns, "xmlns", prefix} <- attribute_name(tree, index, attribute),
         true <- elem(attribute, 1) == namespace,
         do: prefix,
         else: (_ -> nil)
  end

  @doc "The elements below a node that have each class."
  @spec by_class_name(t(), index(), String.t()) :: [index()]
  def by_class_name(tree, index, names) do
    form = if tree.quirks == :quirks, do: &down/1, else: & &1

    case names |> form.() |> words() do
      [] -> []
      names -> find_all(tree, index, fn item, _ -> classes?(item, names, form) end)
    end
  end

  defp classes?(item, names, form) do
    value = attribute(item, "class")
    value != nil and words?(form.(value), names)
  end

  defp words?(value, names), do: Enum.all?(names, &Selector.word?(value, &1))

  @doc """
  Tells if two nodes, and the nodes below them, have the same content. As in the
  Standard, the contents of a template are not below it.
  """
  @spec equal?(t(), index(), t(), index()) :: boolean()
  def equal?(tree, index, other, at) do
    children = children(tree, index)
    others = children(other, at)

    same(tree, index, item(tree, index)) == same(other, at, item(other, at)) and
      tree.prefixes[index] == other.prefixes[at] and length(children) == length(others) and
      children |> Enum.zip(others) |> Enum.all?(fn {a, b} -> equal?(tree, a, other, b) end)
  end

  # The sequence of the attributes has no effect, and the prefix of an attribute.
  defp same(tree, index, {:element, _, _, name, namespace, attributes, _, _}) do
    attributes =
      for attribute <- attributes do
        {namespace, _prefix, local} = attribute_name(tree, index, attribute)
        {namespace, local, elem(attribute, 1)}
      end

    {name, namespace, Enum.sort(attributes)}
  end

  defp same(_tree, _index, item), do: item |> Tuple.delete_at(2) |> Tuple.delete_at(1)

  @doc "A text with its ASCII letters in lower case."
  @spec down(String.t()) :: String.t()
  def down(text), do: String.downcase(text, :ascii)

  @doc "The data of the texts below a node, or the data of a node with no child."
  @spec text(t(), index()) :: String.t()
  def text(tree, index), do: tree |> texts(index) |> IO.iodata_to_binary()

  defp texts(tree, index) do
    case range(tree, index) do
      {first, last} -> data_between(tree.nodes, first, last)
      nil -> tree |> children(index) |> Enum.map(&[own_text(item(tree, &1)) | texts(tree, &1)])
    end
  end

  defp data_between(_nodes, index, last) when index > last, do: []

  defp data_between(nodes, index, last) do
    case elem(nodes, index) do
      {kind, _, _, data} when kind in [:text, :cdata] ->
        [data | data_between(nodes, index + 1, last)]

      _ ->
        data_between(nodes, index + 1, last)
    end
  end

  defp own_text({kind, _, _, data}) when kind in [:text, :cdata], do: data
  defp own_text(_item), do: []

  @doc "The data of a text and of the texts next to it."
  @spec whole_text(t(), index()) :: String.t()
  def whole_text(tree, index) do
    before = tree |> texts(index, &previous/2) |> Enum.reverse()
    IO.iodata_to_binary([before, elem(item(tree, index), 3) | texts(tree, index, &next/2)])
  end

  defp texts(tree, index, step) do
    at = step.(tree, index)

    if at != nil and kind(tree, at) in [:text, :cdata],
      do: [elem(item(tree, at), 3) | texts(tree, at, step)],
      else: []
  end

  @spaces [" ", "\n", "\t", "\f", "\r"]

  @doc "The words of a list with spaces, each one time."
  @spec words(String.t() | nil) :: [String.t()]
  def words(nil), do: []
  def words(value), do: value |> String.split(@spaces, trim: true) |> Enum.uniq()

  @doc "The data of the texts that are children of a node."
  @spec child_text(t(), index()) :: String.t()
  def child_text(tree, index) do
    for child <- children(tree, index),
        {kind, _, _, data} when kind in [:text, :cdata] <- [item(tree, child)],
        into: "",
        do: data
  end

  @doc "A text with no space at its borders, and with one space between two words."
  @spec collapse(String.t()) :: String.t()
  def collapse(text), do: text |> String.split(@spaces, trim: true) |> Enum.join(" ")

  # ---- 13.3: the serialization ----

  @doc "The HTML or the XML of the children of a node."
  @spec inner_html(t(), index()) :: iodata()
  def inner_html(tree, index) do
    case {content(tree, index), item(tree, index)} do
      {nil, item} -> if void?(tree, item), do: [], else: below(tree, index, raw?(item))
      {content, _} -> inner_html(content, 0)
    end
  end

  # The HTML or the XML of the nodes below a node.
  defp below(%{type: "text/html"} = tree, index, raw) do
    case range(tree, index) do
      {first, last} -> markup(%{tree | changes: nil}, first, last, raw)
      nil -> tree |> children(index) |> Enum.map(&markup(tree, &1, raw))
    end
  end

  defp below(tree, index, _raw),
    do: tree |> children(index) |> Enum.map(&Serializer.to_iodata(tree, &1))

  @doc "The HTML or the XML of a node."
  @spec outer_html(t(), index()) :: iodata()
  def outer_html(%{type: type} = tree, index) when type != "text/html",
    do: Serializer.to_iodata(tree, index)

  def outer_html(tree, index), do: markup(tree, index, raw_parent?(tree, index))

  defp raw_parent?(tree, index) do
    parent = parent(tree, index)
    parent != nil and raw?(item(tree, parent))
  end

  # A node of a tree that changed, or not.
  defp markup(tree, index, raw) do
    if range(tree, index),
      do: markup(%{tree | changes: nil}, index, index, raw),
      else: changed(tree, index, item(tree, index), raw)
  end

  defp changed(tree, index, {:element, _, _, name, namespace, attributes, _, _} = item, _raw) do
    name = tag(tree, index, name, namespace)
    end_tag = if void?(tree, item), do: [], else: ["</", name, ">"]
    ["<", name, attributes(attributes), ">", inner_html(tree, index) | end_tag]
  end

  defp changed(_tree, _index, {:text, _, _, data}, raw),
    do: if(raw, do: data, else: HTMLContent.text(data))

  defp changed(_tree, _index, item, _raw), do: leaf(item)

  # Only an element that a program made can have a different namespace here.
  defp tag(_tree, _index, name, namespace) when namespace in [:html, :svg, :math], do: name
  defp tag(tree, index, _name, _namespace), do: qualified_name(tree, index)

  # The nodes up to `last`. `raw` tells if their texts have no character
  # references.
  defp markup(_tree, index, last, _raw) when index > last, do: []

  defp markup(tree, index, last, raw) do
    case item(tree, index) do
      {:element, _, stop, name, namespace, attributes, _, _} = item ->
        rest = markup(tree, stop + 1, last, raw)
        name = tag(tree, index, name, namespace)
        ["<", name, attributes(attributes), ">" | content(tree, index, item, name, rest)]

      {:text, _, _, data} ->
        rest = markup(tree, index + 1, last, raw)
        [if(raw, do: data, else: HTMLContent.text(data)) | rest]

      item ->
        [leaf(item) | markup(tree, index + 1, last, raw)]
    end
  end

  # The content of an element, its end tag, and what comes after it.
  defp content(tree, index, {:element, _, stop, name, :html, _, _, _} = item, _tag, rest) do
    cond do
      void?(name) -> rest
      # It can also have children, which are not in the HTML.
      name == "template" -> [inner_html(tree, index), "</template>" | rest]
      stop > index -> [markup(tree, index + 1, stop, raw?(item)), "</", name, ">" | rest]
      true -> ["</", name, ">" | rest]
    end
  end

  defp content(tree, index, {:element, _, stop, _, _, _, _, _}, tag, rest),
    do: [markup(tree, index + 1, stop, false), "</", tag, ">" | rest]

  # A void element has no content in HTML, also when a program gave it a child.
  defp void?(%{type: "text/html"}, {:element, _, _, name, :html, _, _, _}), do: void?(name)
  defp void?(_tree, _item), do: false

  for name <- @void, do: defp(void?(unquote(name)), do: true)
  defp void?(_name), do: false

  @doc "The start tag of an element, or the HTML of a node with no child."
  @spec start_html(t(), index()) :: iodata()
  def start_html(tree, index) do
    case item(tree, index) do
      {:element, _, _, _, _, attributes, _, _} ->
        ["<", qualified_name(tree, index), attributes(attributes), ">"]

      {:text, _, _, data} ->
        if raw_parent?(tree, index), do: data, else: HTMLContent.text(data)

      item ->
        leaf(item)
    end
  end

  @doc "The start of a node, for `inspect/2`."
  @spec summary(t(), index()) :: iodata()
  def summary(tree, index) do
    if kind(tree, index) in [:document, :fragment],
      do: tree |> children(index) |> Enum.map(&start_html(tree, &1)),
      else: start_html(tree, index)
  end

  defp attributes([]), do: []

  defp attributes([attribute | rest]) do
    value = attribute |> elem(1) |> HTMLContent.attribute()
    [" ", written_name(attribute), "=\"", value, "\"" | attributes(rest)]
  end

  # "An attribute's serialized name". A program can give these namespaces to a name
  # with a different prefix.
  defp written_name({_name, _value, {@xml, _, local}}), do: ["xml:", local]
  defp written_name({_name, _value, {@xmlns, _, "xmlns"}}), do: "xmlns"
  defp written_name({_name, _value, {@xmlns, _, local}}), do: ["xmlns:", local]
  defp written_name({_name, _value, {@xlink, _, local}}), do: ["xlink:", local]
  defp written_name(attribute), do: elem(attribute, 0)

  defp leaf({:cdata, _, _, data}), do: ["<![CDATA[", data, "]]>"]
  defp leaf({:comment, _, _, data}), do: ["<!--", data, "-->"]
  defp leaf({:processing_instruction, _, _, target, data}), do: ["<?", target, " ", data, "?>"]
  defp leaf({:doctype, _, _, name, _, _}), do: ["<!DOCTYPE ", name, ">"]

  # Tells if the texts of a node have no character references.
  defp raw?({:element, _, _, name, :html, _, _, _}), do: name in @raw
  defp raw?(_item), do: false
end

defimpl Inspect,
  for: [
    Web.CDATASection,
    Web.Comment,
    Web.Document,
    Web.DocumentFragment,
    Web.DocumentType,
    Web.Element,
    Web.ProcessingInstruction,
    Web.Text
  ] do
  alias Web.Internal.DOM
  alias Web.Internal.DOM.Handle

  # A node has its whole tree, so the text has only the start of the node.
  def inspect(node, _opts) do
    html =
      try do
        node |> Handle.value(&DOM.summary/2) |> IO.iodata_to_binary()
      rescue
        # The process of the document stopped.
        _error in Web.DOMException -> "..."
      end

    "##{inspect(node.__struct__)}<#{html}>"
  end
end
