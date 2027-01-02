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
  alias Web.Internal.DOM.Handle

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
  def node_name(node) do
    case item(node) do
      {:element, _, _, _, _, _, _, _} -> Handle.value(node, &DOM.tag_name/2)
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
  Sets the data of a text, a comment, or a processing instruction, and returns the
  node. A different node stays as it is.
  """
  @spec node_value(t(), String.t() | nil) :: t()
  def node_value(%{} = node, value), do: Handle.update(node, :set_value, [to_string(value)])

  @doc """
  The text of the node and of each node below it. A document and a doctype have
  no text: the result is `nil`. The text of the contents of a `<template>` is not
  in the result.
  """
  @spec text_content(t()) :: String.t() | nil
  def text_content(node) do
    case Handle.value(node, &DOM.kind/2) do
      kind when kind in [:element, :fragment] -> Handle.value(node, &DOM.text/2)
      _ -> node_value(node)
    end
  end

  @doc """
  Replaces all children with one text, and returns the node. For a text, a comment, or
  a processing instruction, it sets the data. A document and a doctype stay as they
  are.

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<p>a<b>c</b></p>", "text/html")
      iex> p = Web.Document.query_selector(document, "p")
      iex> Web.Node.text_content(p, "1 < 2")
      iex> Web.Element.outer_html(p)
      "<p>1 &lt; 2</p>"
  """
  @spec text_content(t(), String.t() | nil) :: t()
  def text_content(%{} = node, text), do: Handle.update(node, :set_text, [to_string(text)])

  @doc "The document of the node, or `nil` for a document and for a node of a `<template>`."
  @spec owner_document(t()) :: Web.Document.t() | nil
  def owner_document(%{} = node), do: Handle.document(node)

  @doc "The parent, or `nil`."
  @spec parent_node(t()) :: t() | nil
  def parent_node(%{} = node), do: Handle.one(node, &DOM.parent/2)

  @doc "The parent if it is an element, else `nil`."
  @spec parent_element(t()) :: Web.Element.t() | nil
  def parent_element(%{} = node), do: Handle.one(node, &DOM.parent_element/2)

  @doc "The first node of the tree: a document, or the contents of a `<template>`."
  @spec get_root_node(t()) :: t()
  def get_root_node(%{} = node), do: Handle.one(node, &DOM.root/2)

  @doc "Tells if the node is in a document, and not in the contents of a `<template>`."
  @spec connected?(t()) :: boolean()
  def connected?(%{} = node), do: Handle.value(node, &DOM.connected?/2)

  @doc "The children."
  @spec child_nodes(t()) :: [t()]
  def child_nodes(%{} = node), do: Handle.many(node, &DOM.children/2)

  @doc "Tells if the node has a child."
  @spec has_child_nodes(t()) :: boolean()
  def has_child_nodes(%{} = node), do: Handle.value(node, &DOM.first_child/2) != nil

  @doc "The first child, or `nil`."
  @spec first_child(t()) :: t() | nil
  def first_child(%{} = node), do: Handle.one(node, &DOM.first_child/2)

  @doc "The last child, or `nil`."
  @spec last_child(t()) :: t() | nil
  def last_child(%{} = node), do: Handle.one(node, &DOM.last_child/2)

  @doc "The node before this node, with the same parent, or `nil`."
  @spec previous_sibling(t()) :: t() | nil
  def previous_sibling(%{} = node), do: Handle.one(node, &DOM.previous/2)

  @doc "The node after this node, with the same parent, or `nil`."
  @spec next_sibling(t()) :: t() | nil
  def next_sibling(%{} = node), do: Handle.one(node, &DOM.next/2)

  @doc "Tells if the other node is this node, or a node below it."
  @spec contains(t(), t() | nil) :: boolean()
  def contains(_node, nil), do: false

  def contains(%{} = node, %{} = other) do
    {tree, _} = Handle.place(node)
    {other_tree, at} = Handle.place(other)
    tree == other_tree and Handle.value(node, &DOM.contains?/3, [at])
  end

  @doc "Tells if the two nodes are one node of one document."
  @spec is_same_node(t(), t() | nil) :: boolean()
  def is_same_node(_node, nil), do: false

  def is_same_node(%{} = node, %{} = other), do: Handle.place(node) == Handle.place(other)

  @doc "Tells if the two nodes, and the nodes below them, have the same content."
  @spec is_equal_node(t(), t() | nil) :: boolean()
  def is_equal_node(_node, nil), do: false

  def is_equal_node(%{} = node, %{} = other), do: Handle.equal?(node, other)

  @doc """
  The position of the other node, as a sum of the constants
  `document_position_...`. For example, the result is
  `document_position_following/0` when the other node comes after this node.
  """
  @spec compare_document_position(t(), t()) :: non_neg_integer()
  def compare_document_position(%{} = node, %{} = other) do
    {tree, _} = place = Handle.place(node)
    {other_tree, at} = other_place = Handle.place(other)

    case tree == other_tree && Handle.value(node, &DOM.position/3, [at]) do
      :same -> 0
      :above -> 8 ||| 2
      :below -> 16 ||| 4
      :before -> 2
      :after -> 4
      _ -> 1 ||| 32 ||| if(place > other_place, do: 2, else: 4)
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
  def lookup_namespace_uri(%{} = node, prefix),
    do: Handle.value(node, &DOM.namespace_at/3, [if(prefix != "", do: prefix)])

  @doc "A prefix of this namespace at this node, or `nil`."
  @spec lookup_prefix(t(), String.t() | nil) :: String.t() | nil
  def lookup_prefix(_node, namespace) when namespace in [nil, ""], do: nil

  def lookup_prefix(%{} = node, namespace),
    do: Handle.value(node, &DOM.prefix_at/3, [namespace])

  @doc "Tells if the namespace is the default one at this node. `nil` is for no namespace."
  @spec is_default_namespace(t(), String.t() | nil) :: boolean()
  def is_default_namespace(node, namespace),
    do: lookup_namespace_uri(node, nil) == if(namespace != "", do: namespace)

  # The element where a lookup starts.
  # ---- Changes ----

  @doc """
  Adds a node after the last child, and returns the node that was added. A node that
  has a parent leaves it. A `Web.DocumentFragment` gives its children.

  A node that is not possible at this place raises a `Web.DOMException` with the name
  `"HierarchyRequestError"`, for example an element as a child of its own child.
  """
  @spec append_child(t(), node) :: node when node: t()
  def append_child(%{} = node, %{} = child), do: Handle.change(node, :insert_before, [child])

  @doc """
  Adds a node before a child, or after the last child for `nil`, as `append_child/2`. A
  `child` with a different parent raises a `Web.DOMException` with the name
  `"NotFoundError"`.
  """
  @spec insert_before(t(), node, t() | nil) :: node when node: t()
  def insert_before(%{} = node, %{} = new, child),
    do: Handle.change(node, :insert_before, [new, child])

  @doc "Puts a node in the place of a child, and returns the child. See `insert_before/3`."
  @spec replace_child(t(), t(), node) :: node when node: t()
  def replace_child(%{} = node, %{} = new, %{} = child),
    do: Handle.change(node, :replace_child, [new, child])

  @doc "Removes a child, and returns it. See `insert_before/3`."
  @spec remove_child(t(), node) :: node when node: t()
  def remove_child(%{} = node, %{} = child), do: Handle.change(node, :remove_child, [child])

  @doc """
  Joins each text below the node with the texts next to it, and removes the empty
  ones. Returns the node.
  """
  @spec normalize(t()) :: t()
  def normalize(%{} = node), do: Handle.update(node, :normalize)

  @doc """
  A copy of the node with no parent. `deep` tells to copy also the nodes below it.

  A copy of a document has no connection to the document: also a different process, or
  a different node of Erlang, can change it.
  """
  @spec clone_node(node, boolean()) :: node when node: t()
  def clone_node(%{} = node, deep \\ false),
    do: Handle.copy(node, deep, if(not is_struct(node, Web.Document), do: owner_document(node)))

  defp item(node), do: Handle.value(node, &DOM.item/2)
end
