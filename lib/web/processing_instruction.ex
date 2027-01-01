defmodule Web.ProcessingInstruction do
  @moduledoc """
  A processing instruction of a document, for example `<?marker name="a">`, as
  `ProcessingInstruction` of the DOM Standard. `Web.Node` has the functions for
  each node.
  """
  alias Web.Internal.DOM
  alias Web.Internal.HTML.TreeBuilder

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A processing instruction. The fields are private."
  @type t :: %__MODULE__{}

  @doc "The target: the word after `<?`."
  @spec target(t()) :: String.t()
  def target(%__MODULE__{} = node), do: Web.Node.node_name(node)

  @doc "The data: the text after the target."
  @spec data(t()) :: String.t()
  def data(%__MODULE__{} = node), do: Web.Node.node_value(node)

  @doc "The names of the attributes. Data that has no correct attributes has no name."
  @spec get_attribute_names(t()) :: [String.t()]
  def get_attribute_names(%__MODULE__{} = node),
    do: for({name, _value} <- attributes(node), do: name)

  @doc "The value of an attribute, or `nil`."
  @spec get_attribute(t(), String.t()) :: String.t() | nil
  def get_attribute(%__MODULE__{} = node, name) do
    {_, value} = node |> attributes() |> List.keyfind(name, 0, {name, nil})
    value
  end

  @doc "Tells if the node has the attribute."
  @spec has_attribute(t(), String.t()) :: boolean()
  def has_attribute(%__MODULE__{} = node, name), do: get_attribute(node, name) != nil

  @doc "Tells if the node has an attribute."
  @spec has_attributes(t()) :: boolean()
  def has_attributes(%__MODULE__{} = node), do: attributes(node) != []

  defp attributes(node), do: node |> data() |> TreeBuilder.pseudo_attributes()

  @doc "The element before this node, with the same parent, or `nil`."
  @spec previous_element_sibling(t()) :: Web.Element.t() | nil
  def previous_element_sibling(%__MODULE__{tree: tree, index: index}),
    do: DOM.node(tree, DOM.previous_element(tree, index))

  @doc "The element after this node, with the same parent, or `nil`."
  @spec next_element_sibling(t()) :: Web.Element.t() | nil
  def next_element_sibling(%__MODULE__{tree: tree, index: index}),
    do: DOM.node(tree, DOM.next_element(tree, index))
end
