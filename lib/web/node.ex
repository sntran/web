# The name of a method is the name of the Standard, for example `isSameNode`.
# credo:disable-for-this-file Credo.Check.Readability.PredicateFunctionNames
defmodule Web.Node do
  @moduledoc """
  The functions for each node of a document, as `Node` of the DOM Standard.

  A node is a `Web.Document`, a `Web.Element`, a `Web.Text`, a `Web.CDATASection`, a
  `Web.Comment`, a `Web.ProcessingInstruction`, a `Web.DocumentType`, or a
  `Web.DocumentFragment`. See `Web.DOMParser`.

  `use Web` gives no alias for this module: the alias would hide the `Node` of
  Elixir.

      iex> parser = Web.DOMParser.new()
      iex> document = Web.DOMParser.parse_from_string(parser, "<p>a<!-- b --><b>c</b></p>", "text/html")
      iex> p = Web.Document.query_selector(document, "p")
      iex> for node <- Web.Node.child_nodes(p), do: Web.Node.node_name(node)
      ["#text", "#comment", "B"]
      iex> Web.Node.text_content(p)
      "ac"
  """
  import Bitwise

  alias Web.Internal.DOM

  @type t ::
          Web.Document.t()
          | Web.Element.t()
          | Web.Text.t()
          | Web.CDATASection.t()
          | Web.Comment.t()
          | Web.ProcessingInstruction.t()
          | Web.DocumentType.t()
          | Web.DocumentFragment.t()

  @types [
    element: 1,
    attribute: 2,
    text: 3,
    cdata_section: 4,
    processing_instruction: 7,
    comment: 8,
    document: 9,
    document_type: 10,
    document_fragment: 11
  ]

  for {name, value} <- @types do
    constant = name |> Atom.to_string() |> String.upcase()
    @doc "The constant `#{constant}_NODE`: #{value}."
    @spec unquote(:"#{name}_node")() :: unquote(value)
    def unquote(:"#{name}_node")(), do: unquote(value)
  end

  @positions [
    disconnected: 1,
    preceding: 2,
    following: 4,
    contains: 8,
    contained_by: 16,
    implementation_specific: 32
  ]

  for {name, value} <- @positions do
    constant = name |> Atom.to_string() |> String.upcase()
    @doc "The constant `DOCUMENT_POSITION_#{constant}`: #{value}."
    @spec unquote(:"document_position_#{name}")() :: unquote(value)
    def unquote(:"document_position_#{name}")(), do: unquote(value)
  end

  @doc "The type of the node, for example `1` for an element."
  @spec node_type(t()) :: 1..11
  def node_type(node) do
    case item(node) do
      {:element, _, _, _, _, _, _, _} -> 1
      {:text, _, _, _} -> 3
      {:cdata, _, _, _} -> 4
      {:processing_instruction, _, _, _, _} -> 7
      {:comment, _, _, _} -> 8
      {:document, _, _} -> 9
      {:doctype, _, _, _, _, _} -> 10
      {:fragment, _, _} -> 11
    end
  end

  @doc """
  The name of the node: the tag name of an element, the target of a processing
  instruction, the name of a doctype, or for example `"#text"`.
  """
  @spec node_name(t()) :: String.t()
  def node_name(%{tree: tree, index: index} = node) do
    case item(node) do
      {:element, _, _, _, _, _, _, _} -> DOM.tag_name(tree, index)
      {:text, _, _, _} -> "#text"
      {:cdata, _, _, _} -> "#cdata-section"
      {:processing_instruction, _, _, target, _} -> target
      {:comment, _, _, _} -> "#comment"
      {:document, _, _} -> "#document"
      {:doctype, _, _, name, _, _} -> name
      {:fragment, _, _} -> "#document-fragment"
    end
  end

  @doc "The data of a text, of a comment, or of a processing instruction, else `nil`."
  @spec node_value(t()) :: String.t() | nil
  def node_value(node) do
    case item(node) do
      {kind, _, _, data} when kind in [:text, :cdata, :comment] -> data
      {:processing_instruction, _, _, _, data} -> data
      _ -> nil
    end
  end

  @doc """
  The text of the node and of each node below it. A document and a doctype have
  no text: the result is `nil`. The text of the contents of a `<template>` is not
  in the result.
  """
  @spec text_content(t()) :: String.t() | nil
  def text_content(%{tree: tree, index: index} = node) do
    case elem(item(node), 0) do
      kind when kind in [:element, :fragment] -> DOM.text(tree, index)
      _ -> node_value(node)
    end
  end

  @doc "The document of the node, or `nil` for a document and for a node of a `<template>`."
  @spec owner_document(t()) :: Web.Document.t() | nil
  def owner_document(%{tree: tree, index: index}) do
    case elem(DOM.item(tree, 0), 0) do
      :document when index != 0 -> DOM.node(tree, 0)
      _ -> nil
    end
  end

  @doc "The parent, or `nil`."
  @spec parent_node(t()) :: t() | nil
  def parent_node(%{tree: tree, index: index}), do: DOM.node(tree, DOM.parent(tree, index))

  @doc "The parent if it is an element, else `nil`."
  @spec parent_element(t()) :: Web.Element.t() | nil
  def parent_element(%{tree: tree, index: index}) do
    parent = DOM.parent(tree, index)
    if DOM.element?(tree, parent), do: DOM.node(tree, parent)
  end

  @doc "The first node of the tree: a document, or the contents of a `<template>`."
  @spec get_root_node(t()) :: t()
  def get_root_node(%{tree: tree}), do: DOM.node(tree, 0)

  @doc "Tells if the node is in a document, and not in the contents of a `<template>`."
  @spec connected?(t()) :: boolean()
  def connected?(%{tree: tree}), do: elem(DOM.item(tree, 0), 0) == :document

  @doc "The children."
  @spec child_nodes(t()) :: [t()]
  def child_nodes(%{tree: tree, index: index}), do: DOM.nodes(tree, DOM.children(tree, index))

  @doc "Tells if the node has a child."
  @spec has_child_nodes(t()) :: boolean()
  def has_child_nodes(%{tree: tree, index: index}), do: DOM.last(tree, index) > index

  @doc "The first child, or `nil`."
  @spec first_child(t()) :: t() | nil
  def first_child(%{tree: tree, index: index} = node),
    do: if(has_child_nodes(node), do: DOM.node(tree, index + 1))

  @doc "The last child, or `nil`."
  @spec last_child(t()) :: t() | nil
  def last_child(%{tree: tree, index: index}),
    do: DOM.node(tree, tree |> DOM.children(index) |> List.last())

  @doc "The node before this node, with the same parent, or `nil`."
  @spec previous_sibling(t()) :: t() | nil
  def previous_sibling(%{tree: tree, index: index}),
    do: DOM.node(tree, DOM.previous(tree, index))

  @doc "The node after this node, with the same parent, or `nil`."
  @spec next_sibling(t()) :: t() | nil
  def next_sibling(%{tree: tree, index: index}), do: DOM.node(tree, DOM.next(tree, index))

  @doc "Tells if the other node is this node, or a node below it."
  @spec contains(t(), t() | nil) :: boolean()
  def contains(_node, nil), do: false

  def contains(%{tree: tree, index: index}, %{tree: other, index: at}),
    do: tree.id == other.id and at in index..DOM.last(tree, index)

  @doc "Tells if the two nodes are one node of one document."
  @spec is_same_node(t(), t() | nil) :: boolean()
  def is_same_node(_node, nil), do: false

  def is_same_node(%{tree: tree, index: index}, %{tree: other, index: at}),
    do: tree.id == other.id and index == at

  @doc "Tells if the two nodes, and the nodes below them, have the same content."
  @spec is_equal_node(t(), t() | nil) :: boolean()
  def is_equal_node(_node, nil), do: false

  def is_equal_node(%{tree: tree, index: index}, %{tree: other, index: at}),
    do: DOM.equal?(tree, index, other, at)

  @doc """
  The position of the other node, as a sum of the constants
  `document_position_...`. For example, the result is
  `document_position_following/0` when the other node comes after this node.
  """
  @spec compare_document_position(t(), t()) :: non_neg_integer()
  def compare_document_position(
        %{tree: tree, index: index} = node,
        %{tree: other, index: at} = to
      ) do
    cond do
      # The Standard asks for an order of two trees that stays the same.
      tree.id != other.id -> 1 ||| 32 ||| if(tree.id > other.id, do: 2, else: 4)
      index == at -> 0
      contains(to, node) -> 8 ||| 2
      contains(node, to) -> 16 ||| 4
      at < index -> 2
      true -> 4
    end
  end

  @doc """
  The namespace of a prefix at this node, or `nil`. The prefix `nil` is for the
  default namespace.

  ## Examples

      iex> xml = ~s(<feed xmlns="urn:a" xmlns:b="urn:b"/>)
      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), xml, "text/xml")
      iex> {Web.Node.lookup_namespace_uri(document, "b"), Web.Node.lookup_namespace_uri(document, nil)}
      {"urn:b", "urn:a"}
      iex> Web.Node.lookup_prefix(document, "urn:b")
      "b"
  """
  @spec lookup_namespace_uri(t(), String.t() | nil) :: String.t() | nil
  def lookup_namespace_uri(%{tree: tree} = node, prefix),
    do: DOM.lookup_namespace(tree, element(node), if(prefix != "", do: prefix))

  @doc "A prefix of this namespace at this node, or `nil`."
  @spec lookup_prefix(t(), String.t() | nil) :: String.t() | nil
  def lookup_prefix(_node, namespace) when namespace in [nil, ""], do: nil

  def lookup_prefix(%{tree: tree} = node, namespace),
    do: DOM.lookup_prefix(tree, element(node), namespace)

  @doc "Tells if the namespace is the default one at this node. `nil` is for no namespace."
  @spec is_default_namespace(t(), String.t() | nil) :: boolean()
  def is_default_namespace(node, namespace),
    do: lookup_namespace_uri(node, nil) == if(namespace != "", do: namespace)

  # The element where a lookup starts.
  defp element(%{tree: tree, index: index} = node) do
    case elem(item(node), 0) do
      :element -> index
      :document -> tree |> DOM.elements(0) |> List.first()
      _ -> DOM.parent(tree, index)
    end
  end

  defp item(%{tree: tree, index: index}), do: DOM.item(tree, index)
end
