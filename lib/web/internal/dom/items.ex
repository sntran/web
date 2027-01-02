defmodule Web.Internal.DOM.Items do
  @moduledoc false
  # The nodes that a parser gives, and the items of a `Web.Internal.DOM` from
  # them.
  #
  # A parser gives the children of the document as a list. The last child is the
  # first one, because a parser adds a node at the start of a list. A node is:
  #
  #     {:element, name, namespace, attributes, size, children}
  #     {:template, name, scope, attributes, size, children}
  #     {:text, data}
  #     {:cdata, data}
  #     {:comment, data}
  #     {:processing_instruction, target, data}
  #     {:doctype, name, public_id, system_id}
  #
  # A `:template` is a `<template>` of HTML, and its children are its template
  # contents. `scope` has the namespaces of the prefixes in an XML document. The
  # name of an element with a prefix is `{prefix, name}`.
  #
  # `size` is the number of the nodes of an element with its descendants, and a
  # template has the size 1, because its contents are a separate tree. It
  # makes the items possible in one step: with it, the index of each node is
  # known before the nodes below it. The step goes from the last node to the
  # first one, so the list of the items gets its first item last, and no map and
  # no second list is necessary.

  @type item :: tuple()

  @doc "Makes an element."
  @spec element(name, namespace, attributes, [tuple()]) :: tuple()
        when name: term(), namespace: atom() | String.t(), attributes: [{String.t(), String.t()}]
  def element("template", :html, attributes, children),
    do: template("template", %{}, attributes, children)

  def element(name, namespace, attributes, children),
    do: {:element, name, namespace, attributes, size(children, 1), children}

  @doc "Makes a `<template>` of HTML."
  @spec template(term(), map(), [{String.t(), String.t()}], [tuple()]) :: tuple()
  def template(name, scope, attributes, children),
    do: {:template, name, scope, attributes, 1, children}

  defp size([{:element, _, _, _, size, _} | rest], sum), do: size(rest, sum + size)
  defp size([child | rest], sum) when is_tuple(child), do: size(rest, sum + 1)
  defp size([], sum), do: sum

  @doc """
  The items of a tree with this root and these children, the prefixes by index,
  and the templates: `{index, scope, children}`.
  """
  @spec items(:document | :fragment, [tuple()]) ::
          {items :: tuple(), prefixes :: map(), templates :: [{non_neg_integer(), map(), list()}]}
  def items(kind, children) do
    last = size(children, 0)
    {items, prefixes, templates} = items(children, 0, last, count(children, 0), {[], [], []})
    {List.to_tuple([{kind, nil, last} | items]), Map.new(prefixes), templates}
  end

  # `last` is the index of the last node of the list, and `position` is the
  # number of its elements.
  defp items([], _parent, _last, _position, acc), do: acc

  defp items([{kind, {prefix, name}, a, b, size, c} | older], parent, last, position, acc) do
    {items, prefixes, templates} = acc
    acc = {items, [{last - size + 1, prefix} | prefixes], templates}
    items([{kind, name, a, b, size, c} | older], parent, last, position, acc)
  end

  defp items(
         [{:element, name, namespace, attributes, size, children} | older],
         parent,
         last,
         position,
         acc
       ) do
    index = last - size + 1
    {items, prefixes, templates} = items(children, index, last, count(children, 0), acc)
    previous = previous(older, index - 1)
    item = {:element, parent, last, name, namespace, attributes, previous, position}
    items(older, parent, index - 1, position - 1, {[item | items], prefixes, templates})
  end

  defp items(
         [{:template, name, scope, attributes, _, children} | older],
         parent,
         index,
         position,
         {items, prefixes, templates}
       ) do
    previous = previous(older, index - 1)
    item = {:element, parent, index, name, :html, attributes, previous, position}
    acc = {[item | items], prefixes, [{index, scope, children} | templates]}
    items(older, parent, index - 1, position - 1, acc)
  end

  defp items([node | older], parent, index, position, {items, prefixes, templates}) do
    item =
      case node do
        {kind, data} -> {kind, parent, index, data}
        {kind, target, data} -> {kind, parent, index, target, data}
        {:doctype, name, public, system} -> {:doctype, parent, index, name, public, system}
      end

    items(older, parent, index - 1, position, {[item | items], prefixes, templates})
  end

  # The index of the first element of a list, or `nil`.
  defp previous([{:element, _, _, _, size, _} | _], last), do: last - size + 1
  defp previous([{:template, _, _, _, _, _} | _], last), do: last
  defp previous([_ | older], last), do: previous(older, last - 1)
  defp previous([], _last), do: nil

  defp count([{_, _, _, _, _, _} | rest], count), do: count(rest, count + 1)
  defp count([_ | rest], count), do: count(rest, count)
  defp count([], count), do: count
end
