defmodule Web.Internal.DOM do
  @moduledoc false
  # A tree of nodes that does not change, as the public modules `Web.Document`,
  # `Web.Element`, and the others show it.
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
  # namespace.
  #
  # A node for the user is a struct with `tree` and `index`. The user gets it
  # when a function returns it: the tree has no struct. `id` makes the trees of
  # two equal documents different.

  alias Web.Internal.HTML.TreeBuilder
  alias Web.Internal.HTMLContent
  alias Web.Internal.XML.{Parser, Serializer}

  @enforce_keys [:id, :type, :nodes, :contents, :prefixes, :quirks]
  defstruct [:id, :type, :nodes, :contents, :prefixes, :quirks, scope: %{}]

  @type t :: %__MODULE__{}
  @type index :: non_neg_integer()

  @void ~w(area base basefont bgsound br col embed frame hr img input keygen link meta param source
    track wbr)
  # Scripting is disabled, so a `<noscript>` has elements.
  @raw ~w(style script xmp iframe noembed noframes plaintext)

  # ---- From the parser ----

  @doc "Parses an HTML document."
  @spec parse(String.t()) :: t()
  def parse(html) do
    {nodes, quirks} = TreeBuilder.parse(html)
    tree(:document, 0, nodes, %{type: "text/html", quirks: quirks})
  end

  @parser_error "http://www.mozilla.org/newlayout/xml/parsererror.xml"

  @doc """
  Parses an XML document of this type. Text that is not correct gives a document
  with an element `<parsererror>`.
  """
  @spec parse(String.t(), String.t()) :: t()
  def parse(xml, type) do
    nodes =
      case Parser.parse(xml) do
        {:ok, nodes} ->
          nodes

        {:error, message} ->
          %{
            0 => {:document, nil, nil, [], nil, [1]},
            1 => {:element, "parsererror", @parser_error, [], nil, [{:text, message}]}
          }
      end

    tree(:document, 0, nodes, %{type: type, quirks: :no})
  end

  defp tree(kind, root, source, options) do
    acc = {0, [], %{contents: %{}, prefixes: %{}}}
    {last, items, maps} = children(root, 0, acc, source, options)
    nodes = :erlang.make_tuple(last + 1, nil, [{1, {kind, nil, last}} | items])
    struct!(__MODULE__, Map.merge(options, maps) |> Map.merge(%{id: make_ref(), nodes: nodes}))
  end

  # The accumulator is {last index, items, contents and prefixes}.
  defp children(id, parent, acc, source, options) do
    {_, _, _, _, _, children} = Map.fetch!(source, id)

    {acc, _, _} =
      children
      |> Enum.reverse()
      |> Enum.reduce({acc, nil, 1}, fn child, {acc, previous, position} ->
        index = elem(acc, 0) + 1

        case is_integer(child) && Map.fetch!(source, child) do
          {:element, name, namespace, attributes, scope, _} ->
            {name, acc} = name(name, index, put_elem(acc, 0, index))
            acc = content({name, namespace}, child, index, acc, source, scope(options, scope))
            last = elem(acc, 0)
            item = {:element, parent, last, name, namespace, attributes, previous, position}
            {add(acc, last, index, item), index, position + 1}

          {:processing_instruction, target, _, data, _, _} ->
            item = {:processing_instruction, parent, index, target, data}
            {add(acc, index, index, item), previous, position}

          false ->
            {add(acc, index, index, item(child, parent, index)), previous, position}
        end
      end)

    acc
  end

  # `:erlang.make_tuple/3` counts from 1.
  defp add({_, items, maps}, last, index, item), do: {last, [{index + 1, item} | items], maps}

  defp name({prefix, name}, index, acc), do: {name, put(acc, :prefixes, index, prefix)}
  defp name(name, _index, acc), do: {name, acc}

  # Only an element of an XML document has a scope.
  defp scope(options, nil), do: options
  defp scope(options, parent) when is_integer(parent), do: options
  defp scope(options, scope), do: Map.put(options, :scope, scope)

  defp put({last, items, maps}, key, index, value),
    do: {last, items, Map.update!(maps, key, &Map.put(&1, index, value))}

  defp content({"template", :html}, id, index, acc, source, options),
    do: put(acc, :contents, index, tree(:fragment, id, source, options))

  defp content(_name, id, index, acc, source, options),
    do: children(id, index, acc, source, options)

  defp item({kind, data}, parent, index), do: {kind, parent, index, data}
  defp item({kind, target, data}, parent, index), do: {kind, parent, index, target, data}

  defp item({:doctype, name, public, system}, parent, index),
    do: {:doctype, parent, index, name, public, system}

  # ---- The structs ----

  @doc "The node with this index, as a struct."
  @spec node(t(), index() | nil) :: struct() | nil
  def node(_tree, nil), do: nil

  def node(tree, index),
    do: struct!(module(elem(item(tree, index), 0)), tree: tree, index: index)

  defp module(:element), do: Web.Element
  defp module(:text), do: Web.Text
  defp module(:cdata), do: Web.CDATASection
  defp module(:comment), do: Web.Comment
  defp module(:processing_instruction), do: Web.ProcessingInstruction
  defp module(:doctype), do: Web.DocumentType
  defp module(:document), do: Web.Document
  defp module(:fragment), do: Web.DocumentFragment

  @doc "The nodes with these indexes."
  @spec nodes(t(), [index()]) :: [struct()]
  def nodes(tree, indexes), do: Enum.map(indexes, &node(tree, &1))

  @doc "The item of a node."
  @spec item(t(), index()) :: tuple()
  def item(tree, index), do: elem(tree.nodes, index)

  # ---- The tree ----

  @spec parent(t(), index()) :: index() | nil
  def parent(tree, index), do: elem(item(tree, index), 1)

  @spec last(t(), index()) :: index()
  def last(tree, index), do: elem(item(tree, index), 2)

  @spec element?(t(), index() | nil) :: boolean()
  def element?(_tree, nil), do: false
  def element?(tree, index), do: elem(item(tree, index), 0) == :element

  @doc "The children of a node."
  @spec children(t(), index()) :: [index()]
  def children(tree, index), do: siblings(tree, index + 1, last(tree, index))

  defp siblings(_tree, index, last) when index > last, do: []
  defp siblings(tree, index, last), do: [index | siblings(tree, last(tree, index) + 1, last)]

  @spec next(t(), index()) :: index() | nil
  def next(tree, index) do
    next = last(tree, index) + 1
    parent = parent(tree, index)
    if parent && next <= last(tree, parent), do: next
  end

  @spec previous(t(), index()) :: index() | nil
  def previous(tree, index) do
    if parent = parent(tree, index),
      do: tree |> children(parent) |> Enum.take_while(&(&1 < index)) |> List.last()
  end

  @doc "The children that are elements."
  @spec elements(t(), index()) :: [index()]
  def elements(tree, index), do: tree |> children(index) |> Enum.filter(&element?(tree, &1))

  @doc "The next sibling that is an element."
  @spec next_element(t(), index()) :: index() | nil
  def next_element(tree, index) do
    next = next(tree, index)
    if next == nil or element?(tree, next), do: next, else: next_element(tree, next)
  end

  @doc "The elements below a node for which the function gives true, in tree order."
  @spec find_all(t(), index(), (tuple(), index() -> boolean())) :: [index()]
  def find_all(tree, index, fun), do: find_all(tree, index + 1, last(tree, index), fun)

  defp find_all(_tree, index, last, _fun) when index > last, do: []

  defp find_all(tree, index, last, fun) do
    item = item(tree, index)

    if elem(item, 0) == :element and fun.(item, index),
      do: [index | find_all(tree, index + 1, last, fun)],
      else: find_all(tree, index + 1, last, fun)
  end

  @doc "The first element below a node for which the function gives true, or `nil`."
  @spec find(t(), index(), (tuple(), index() -> boolean())) :: index() | nil
  def find(tree, index, fun), do: find(tree, index + 1, last(tree, index), fun)

  defp find(_tree, index, last, _fun) when index > last, do: nil

  defp find(tree, index, last, fun) do
    item = item(tree, index)

    if elem(item, 0) == :element and fun.(item, index),
      do: index,
      else: find(tree, index + 1, last, fun)
  end

  @doc "The value of an attribute, or `nil`."
  @spec attribute(tuple(), String.t()) :: String.t() | nil
  def attribute({:element, _, _, _, _, attributes, _, _}, name) do
    case List.keyfind(attributes, name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end

  @doc "The previous sibling that is an element."
  @spec previous_element(t(), index()) :: index() | nil
  def previous_element(tree, index) do
    case item(tree, index) do
      {:element, _, _, _, _, _, previous, _} -> previous
      item -> tree |> elements(elem(item, 1)) |> Enum.take_while(&(&1 < index)) |> List.last()
    end
  end

  @doc "Tells if it is an HTML element in an HTML document: the case of its names has no effect."
  @spec html?(t(), tuple()) :: boolean()
  def html?(tree, item), do: elem(item, 4) == :html and tree.type == "text/html"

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
  @spec by_id(t(), String.t()) :: index() | nil
  def by_id(_tree, ""), do: nil
  def by_id(tree, id), do: find(tree, 0, fn item, _ -> attribute(item, "id") == id end)

  @doc "The elements below a node with this tag name."
  @spec by_tag_name(t(), index(), String.t()) :: [index()]
  def by_tag_name(tree, index, "*"), do: find_all(tree, index, fn _, _ -> true end)

  def by_tag_name(tree, index, name) do
    lower = down(name)

    find_all(tree, index, fn item, at ->
      qualified_name(tree, at) == if(html?(tree, item), do: lower, else: name)
    end)
  end

  @doc "The elements below a node with this namespace and this name. `\"*\"` is for each one."
  @spec by_tag_name_ns(t(), index(), String.t() | nil, String.t()) :: [index()]
  def by_tag_name_ns(tree, index, namespace, name) do
    namespace = if namespace == "", do: nil, else: namespace

    find_all(tree, index, fn item, _ ->
      (name == "*" or elem(item, 3) == name) and
        (namespace == "*" or namespace_uri(elem(item, 4)) == namespace)
    end)
  end

  @xml "http://www.w3.org/XML/1998/namespace"
  @xmlns "http://www.w3.org/2000/xmlns/"
  @xlink "http://www.w3.org/1999/xlink"

  @doc "The URL of a namespace, or `nil`."
  @spec namespace_uri(atom() | String.t()) :: String.t() | nil
  def namespace_uri(:html), do: "http://www.w3.org/1999/xhtml"
  def namespace_uri(:svg), do: "http://www.w3.org/2000/svg"
  def namespace_uri(:math), do: "http://www.w3.org/1998/Math/MathML"
  def namespace_uri(namespace), do: namespace

  @doc """
  The parts of the name of an attribute of an element: `{namespace, prefix, local name}`.

  In an HTML document, only some attributes of SVG and MathML have a namespace.
  """
  @spec attribute_name(t(), index(), String.t()) ::
          {String.t() | nil, String.t() | nil, String.t()}
  def attribute_name(%{type: "text/html"} = tree, index, name) do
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

  def attribute_name(_tree, _index, "xmlns"), do: {@xmlns, nil, "xmlns"}

  def attribute_name(tree, index, name) do
    case :binary.split(name, ":") do
      [name] -> {nil, nil, name}
      [prefix, local] -> {attribute_namespace(tree, index, prefix), prefix, local}
    end
  end

  defp attribute_namespace(tree, index, prefix),
    do: lookup_namespace(tree, index, prefix) || Map.fetch!(tree.scope, prefix)

  @doc "The value of an attribute with this namespace and this local name, or `nil`."
  @spec attribute_ns(t(), index(), String.t() | nil, String.t()) :: String.t() | nil
  def attribute_ns(tree, index, namespace, local) do
    namespace = if namespace == "", do: nil, else: namespace

    tree
    |> item(index)
    |> elem(5)
    |> Enum.find_value(fn {name, value} ->
      String.ends_with?(name, local) and
        match?({^namespace, _, ^local}, attribute_name(tree, index, name)) and {:ok, value}
    end)
    |> then(&(&1 && elem(&1, 1)))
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

    cond do
      namespace != nil and tree.prefixes[index] == prefix -> namespace_uri(namespace)
      elem(attribute_name(tree, index, name), 0) == @xmlns -> attribute(item, name)
      true -> nil
    end
  end

  # A document and a fragment end the lookup.
  defp own_namespace(_tree, _index, _item, _prefix), do: ""

  @doc "A prefix of a namespace at an element, or `nil`."
  @spec lookup_prefix(t(), index() | nil, String.t()) :: String.t() | nil
  def lookup_prefix(_tree, nil, _namespace), do: nil

  def lookup_prefix(tree, index, namespace) do
    case item(tree, index) do
      {:element, parent, _, _, own, attributes, _, _} ->
        prefix = tree.prefixes[index]

        declared =
          Enum.find_value(attributes, fn {name, value} ->
            value == namespace and
              match?({@xmlns, "xmlns", _}, attribute_name(tree, index, name)) and
              String.replace_prefix(name, "xmlns:", "")
          end)

        cond do
          prefix != nil and namespace_uri(own) == namespace -> prefix
          declared -> declared
          true -> lookup_prefix(tree, parent, namespace)
        end

      _ ->
        nil
    end
  end

  @doc "The elements below a node that have each class."
  @spec by_class_name(t(), index(), String.t()) :: [index()]
  def by_class_name(tree, index, names) do
    form = if tree.quirks == :quirks, do: &down/1, else: & &1

    case names |> form.() |> words() do
      [] ->
        []

      names ->
        find_all(tree, index, fn item, _ ->
          value = attribute(item, "class")
          value != nil and names -- (value |> form.() |> words()) == []
        end)
    end
  end

  @doc "Tells if two nodes, and the nodes below them, have the same content."
  @spec equal?(t(), index(), t(), index()) :: boolean()
  def equal?(tree, index, other, at) do
    children = children(tree, index)
    others = children(other, at)

    same(item(tree, index)) == same(item(other, at)) and
      tree.prefixes[index] == other.prefixes[at] and length(children) == length(others) and
      children |> Enum.zip(others) |> Enum.all?(fn {a, b} -> equal?(tree, a, other, b) end) and
      equal_contents?(tree.contents[index], other.contents[at])
  end

  defp equal_contents?(nil, nil), do: true
  defp equal_contents?(content, other), do: equal?(content, 0, other, 0)

  # The sequence of the attributes has no effect.
  defp same({:element, _, _, name, namespace, attributes, _, _}),
    do: {name, namespace, Enum.sort(attributes)}

  defp same(item), do: item |> Tuple.delete_at(2) |> Tuple.delete_at(1)

  @doc "A text with its ASCII letters in lower case."
  @spec down(String.t()) :: String.t()
  def down(text), do: String.downcase(text, :ascii)

  @doc "The data of the texts below a node, or the data of a node with no child."
  @spec text(t(), index()) :: String.t()
  def text(tree, index) do
    tree |> texts(index + 1, last(tree, index)) |> IO.iodata_to_binary()
  end

  defp texts(_tree, index, last) when index > last, do: []

  defp texts(tree, index, last) do
    case item(tree, index) do
      {kind, _, _, data} when kind in [:text, :cdata] -> [data | texts(tree, index + 1, last)]
      _ -> texts(tree, index + 1, last)
    end
  end

  @doc "The words of a list with spaces, each one time."
  @spec words(String.t() | nil) :: [String.t()]
  def words(nil), do: []
  def words(value), do: value |> String.split(~r/[ \n\t\f\r]+/, trim: true) |> Enum.uniq()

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
  def collapse(text), do: text |> String.split(~r/[ \n\t\f\r]+/, trim: true) |> Enum.join(" ")

  # ---- 13.3: the serialization ----

  @doc "The HTML or the XML of the children of a node."
  @spec inner_html(t(), index()) :: iodata()
  def inner_html(%{type: type} = tree, index) when type != "text/html" do
    case tree.contents do
      %{^index => content} -> Serializer.to_iodata(content, 0)
      _ -> tree |> children(index) |> Enum.map(&Serializer.to_iodata(tree, &1))
    end
  end

  def inner_html(tree, index) do
    case {tree.contents, item(tree, index)} do
      {%{^index => content}, _} -> inner_html(content, 0)
      {_, {:element, _, _, name, :html, _, _, _}} when name in @void -> []
      _ -> tree |> children(index) |> Enum.map(&outer_html(tree, &1))
    end
  end

  @doc "The HTML or the XML of a node."
  @spec outer_html(t(), index()) :: iodata()
  def outer_html(%{type: type} = tree, index) when type != "text/html",
    do: Serializer.to_iodata(tree, index)

  def outer_html(tree, index) do
    case item(tree, index) do
      {:element, _, _, name, :html, _, _, _} when name in @void ->
        start_html(tree, index)

      {:element, _, _, name, _, _, _, _} ->
        [start_html(tree, index), inner_html(tree, index), "</", name, ">"]

      _ ->
        start_html(tree, index)
    end
  end

  @doc "The start tag of an element, or the HTML of a node with no child."
  @spec start_html(t(), index()) :: iodata()
  def start_html(tree, index) do
    case item(tree, index) do
      {:element, _, _, _, _, attributes, _, _} ->
        attributes =
          for {name, value} <- attributes,
              do: [" ", name, "=\"", HTMLContent.attribute(value), "\""]

        ["<", qualified_name(tree, index), attributes, ">"]

      {:text, parent, _, data} ->
        if raw?(item(tree, parent)), do: data, else: HTMLContent.text(data)

      {:cdata, _, _, data} ->
        ["<![CDATA[", data, "]]>"]

      {:comment, _, _, data} ->
        ["<!--", data, "-->"]

      {:processing_instruction, _, _, target, data} ->
        ["<?", target, " ", data, "?>"]

      {:doctype, _, _, name, _, _} ->
        ["<!DOCTYPE ", name, ">"]
    end
  end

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

  # A node has its whole tree, so the text has only the start of the node.
  def inspect(%{tree: tree, index: index} = node, _opts) do
    html =
      case DOM.item(tree, index) do
        {kind, _, _} when kind in [:document, :fragment] ->
          tree |> DOM.children(index) |> Enum.map(&DOM.start_html(tree, &1))

        _ ->
          DOM.start_html(tree, index)
      end

    "##{inspect(node.__struct__)}<#{html}>"
  end
end
