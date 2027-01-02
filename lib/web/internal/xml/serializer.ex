defmodule Web.Internal.XML.Serializer do
  @moduledoc false
  # The XML serialization of the specification "DOM Parsing and Serialization",
  # section 5.2, for the nodes of a `Web.Internal.DOM`. The nodes of an XML
  # document are always correct, so there is no step for "require well-formed".
  #
  # As in browsers, there are two differences from the specification:
  #
  #   * An element with no prefix, whose own `xmlns` has its namespace, gets no
  #     prefix of an ancestor (the issue 52 of the specification).
  #   * An element does not use a prefix that it, or an element between, gives to
  #     a different namespace. The algorithm of the specification writes such an
  #     element with the wrong namespace.
  #
  # `prefixes` is the namespace prefix map: a namespace, or `nil`, and its
  # prefixes, the last one first. `index` is the number of the next prefix that
  # the algorithm makes (`ns1`, `ns2`, ...), so each function returns it.

  alias Web.Internal.DOM
  alias Web.Internal.HTMLContent

  @xml "http://www.w3.org/XML/1998/namespace"
  @xmlns "http://www.w3.org/2000/xmlns/"

  @void ~w(area base basefont bgsound br col embed frame hr img input keygen link menuitem meta param
    source track wbr)

  @doc "The XML of a node."
  @spec to_iodata(DOM.t(), DOM.index()) :: iodata()
  def to_iodata(tree, at), do: tree |> node(at, nil, add(%{}, @xml, "xml"), 1) |> elem(0)

  defp node(tree, at, inherited, prefixes, index),
    do: node(tree, at, DOM.item(tree, at), inherited, prefixes, index)

  defp node(tree, at, item, inherited, prefixes, index) do
    case item do
      {:element, _, _, _, _, _, _, _} = item ->
        element(tree, at, item, inherited, prefixes, index)

      {:text, _, _, data} ->
        {HTMLContent.xml(data), index}

      {:cdata, _, _, data} ->
        {["<![CDATA[", data, "]]>"], index}

      {:comment, _, _, data} ->
        {["<!--", data, "-->"], index}

      {:processing_instruction, _, _, target, data} ->
        {["<?", target, " ", data, "?>"], index}

      {:doctype, _, _, name, public, system} ->
        {doctype(name, public, system), index}

      {_root, _, _} ->
        below(tree, at, inherited, prefixes, index)
    end
  end

  # The nodes below a node.
  defp below(tree, at, inherited, prefixes, index) do
    case DOM.range(tree, at) do
      {first, last} ->
        nodes(%{tree | changes: nil}, first, last, inherited, prefixes, index)

      nil ->
        tree
        |> DOM.children(at)
        |> Enum.map_reduce(index, &node(tree, &1, inherited, prefixes, &2))
    end
  end

  # The nodes from `at` to `last`, and the nodes below them.
  defp nodes(_tree, at, last, _inherited, _prefixes, index) when at > last, do: {[], index}

  defp nodes(tree, at, last, inherited, prefixes, index) do
    item = DOM.item(tree, at)
    {node, index} = node(tree, at, item, inherited, prefixes, index)
    {rest, index} = nodes(tree, elem(item, 2) + 1, last, inherited, prefixes, index)
    {[node | rest], index}
  end

  defp doctype(name, "", ""), do: ["<!DOCTYPE ", name, ">"]
  defp doctype(name, "", system), do: ["<!DOCTYPE ", name, " SYSTEM \"", system, "\">"]
  defp doctype(name, public, ""), do: ["<!DOCTYPE ", name, " PUBLIC \"", public, "\">"]

  defp doctype(name, public, system),
    do: ["<!DOCTYPE ", name, " PUBLIC \"", public, "\" \"", system, "\">"]

  # ---- 5.2.1.1: an element ----

  # Most elements have the namespace of their parent, no prefix, and no attribute.
  defp element(
         tree,
         at,
         {:element, _, _, name, uri, [], _, _} = item,
         inherited,
         prefixes,
         index
       )
       when not is_map_key(tree.prefixes, at) do
    if DOM.namespace_uri(uri) == inherited and DOM.first_child(tree, at) != nil and
         DOM.content(tree, at) == nil do
      {content, index} = below(tree, at, inherited, prefixes, index)
      {["<", name, ">", content, "</", name, ">"], index}
    else
      each_element(tree, at, item, inherited, prefixes, index)
    end
  end

  defp element(tree, at, item, inherited, prefixes, index),
    do: each_element(tree, at, item, inherited, prefixes, index)

  defp each_element(
         tree,
         at,
         {:element, _, _, name, namespace, attributes, _, _},
         inherited,
         prefixes,
         index
       ) do
    namespace = DOM.namespace_uri(namespace)

    attributes =
      for attribute <- attributes,
          do: {DOM.attribute_name(tree, at, attribute), elem(attribute, 1)}

    {default, prefixes, local} = record(attributes, prefixes)

    names = %{
      name: name,
      prefix: tree.prefixes[at],
      namespace: namespace,
      default: default,
      inherited: inherited
    }

    {qualified, declaration, inherited, skip_default, prefixes, local, index} =
      start(names, prefixes, local, index)

    {attributes, prefixes, index} = attributes(attributes, prefixes, local, skip_default, index)
    start = ["<", qualified, declaration, attributes]

    {content, index} =
      case DOM.content(tree, at) do
        %{} = content -> node(content, 0, inherited, prefixes, index)
        nil -> below(tree, at, inherited, prefixes, index)
      end

    # A `<template>` has no child, and its contents are not its children.
    html = namespace == DOM.namespace_uri(:html)
    empty = DOM.first_child(tree, at) == nil
    {[start | close(qualified, content, html, empty and name in @void, empty)], index}
  end

  # The end of the start tag, the content, and the end tag.
  defp close(_qualified, _content, true, true, _empty), do: " />"
  defp close(_qualified, _content, false, _void, true), do: "/>"
  defp close(qualified, content, _html, _void, _empty), do: [">", content, "</", qualified, ">"]

  # The name of the element, and the declaration of its namespace if it needs
  # one. Returns also the namespace for the children, and if the attribute
  # `xmlns` of the element has no effect.
  defp start(%{namespace: namespace, inherited: namespace} = names, prefixes, local, index) do
    name = if namespace == @xml, do: "xml:" <> names.name, else: names.name
    {name, "", namespace, names.default != nil, prefixes, local, index}
  end

  defp start(%{namespace: namespace, default: default} = names, prefixes, local, index) do
    own = (namespace || "") == default

    # The default namespace of the element comes before the prefix of an
    # ancestor.
    candidate =
      if names.prefix == nil and own,
        do: nil,
        else: preferred(prefixes, namespace, names.prefix)

    cond do
      candidate != nil ->
        {candidate <> ":" <> names.name, "", inherited(names), false, prefixes, local, index}

      names.prefix != nil ->
        {prefix, prefixes, index} = free(names.prefix, namespace, prefixes, local, index)
        declaration = written("xmlns:" <> prefix, namespace)
        local = Map.put(local, prefix, namespace)

        {prefix <> ":" <> names.name, declaration, inherited(names), false, prefixes, local,
         index}

      own ->
        {names.name, "", namespace, false, prefixes, local, index}

      true ->
        {names.name, written("xmlns", namespace || ""), namespace, true, prefixes, local, index}
    end
  end

  # The default namespace for the children of an element with a prefix.
  defp inherited(%{default: default} = names) when default in [nil, @xml], do: names.inherited
  defp inherited(%{default: ""}), do: nil
  defp inherited(%{default: default}), do: default

  # The prefix, or a new one when there is none, or when the element gives it a
  # different namespace.
  defp free(prefix, namespace, prefixes, local, index) do
    if prefix == nil or is_map_key(local, prefix),
      do: generate(namespace, prefixes, index),
      else: {prefix, add(prefixes, namespace, prefix), index}
  end

  # ---- 5.2.1.1.1: the declarations of an element ----

  # Returns the value of `xmlns` or `nil`, the prefixes, and the prefixes that
  # this element declares.
  defp record(attributes, prefixes) do
    Enum.reduce(attributes, {nil, prefixes, %{}}, fn
      {{@xmlns, nil, _}, value}, {_default, prefixes, local} ->
        {value, prefixes, local}

      {{@xmlns, _, prefix}, value}, {default, prefixes, local} = acc ->
        namespace = if value != "", do: value

        if value == @xml or found?(prefixes, namespace, prefix),
          do: acc,
          else: {default, add(prefixes, namespace, prefix), Map.put(local, prefix, value)}

      _attribute, acc ->
        acc
    end)
  end

  # ---- 5.2.1.1.2: the namespace prefix map ----

  #
  # A prefix has one namespace only: `{:prefix, prefix}` has the last one. A
  # list can still have the prefix of a namespace before it.

  defp preferred(prefixes, namespace, prefix) do
    if found?(prefixes, namespace, prefix),
      do: prefix,
      else: prefixes |> Map.get(namespace, []) |> Enum.find(&found?(prefixes, namespace, &1))
  end

  defp found?(prefixes, namespace, prefix),
    do: match?(%{{:prefix, ^prefix} => ^namespace}, prefixes)

  defp add(prefixes, namespace, prefix) do
    prefixes
    |> Map.put({:prefix, prefix}, namespace)
    |> Map.update(namespace, [prefix], &[prefix | &1])
  end

  defp generate(namespace, prefixes, index) do
    prefix = "ns#{index}"
    {prefix, add(prefixes, namespace, prefix), index + 1}
  end

  # ---- 5.2.1.1.3: the attributes ----

  defp attributes(attributes, prefixes, local, skip_default, index) do
    {result, {prefixes, _local, index}} =
      Enum.map_reduce(attributes, {prefixes, local, index}, fn attribute, acc ->
        attribute(attribute, acc, skip_default)
      end)

    {result, prefixes, index}
  end

  defp attribute({{nil, _, name}, value}, acc, _skip_default), do: {written(name, value), acc}

  defp attribute({{@xmlns, nil, name}, value}, acc, skip_default) do
    if skip_default or value == @xml, do: {"", acc}, else: {written(name, value), acc}
  end

  defp attribute({{@xmlns, _, name}, value}, {prefixes, local, _} = acc, _skip_default) do
    declared = is_map_key(local, name)

    if value == @xml or not declared or
         (local[name] != value and found?(prefixes, value, name)),
       do: {"", acc},
       else: {written("xmlns:" <> name, value), acc}
  end

  defp attribute({{namespace, prefix, name}, value}, {prefixes, local, index} = acc, _skip) do
    case preferred(prefixes, namespace, prefix) do
      nil ->
        {prefix, prefixes, index} = unused(prefix, namespace, prefixes, index)
        local = Map.put(local, prefix, namespace)
        declaration = written("xmlns:" <> prefix, namespace)
        {[declaration, written(prefix <> ":" <> name, value)], {prefixes, local, index}}

      prefix ->
        {written(prefix <> ":" <> name, value), acc}
    end
  end

  # The prefix, or a new one when there is none, or when it has a different
  # namespace here.
  defp unused(prefix, namespace, prefixes, index) do
    if prefix == nil or is_map_key(prefixes, {:prefix, prefix}),
      do: generate(namespace, prefixes, index),
      else: {prefix, add(prefixes, namespace, prefix), index}
  end

  defp written(name, value), do: [" ", name, "=\"", value(value), "\""]

  @special ["&", "\"", "<", ">", "\t", "\n", "\r"]

  defp value(value) do
    if special?(value), do: String.replace(value, @special, &escape/1), else: value
  end

  defp special?(<<c, _::binary>>) when c in [?&, ?", ?<, ?>, ?\t, ?\n, ?\r], do: true
  defp special?(<<_, rest::binary>>), do: special?(rest)
  defp special?(<<>>), do: false

  defp escape("&"), do: "&amp;"
  defp escape("\""), do: "&quot;"
  defp escape("<"), do: "&lt;"
  defp escape(">"), do: "&gt;"
  defp escape("\t"), do: "&#9;"
  defp escape("\n"), do: "&#xA;"
  defp escape("\r"), do: "&#xD;"
end
