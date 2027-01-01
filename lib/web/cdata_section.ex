defmodule Web.CDATASection do
  @moduledoc """
  A part `<![CDATA[...]]>` of an XML document, as `CDATASection` of the DOM
  Standard. `Web.Node` has the functions for each node.
  """
  alias Web.Internal.DOM

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A CDATA section. The fields are private."
  @type t :: %__MODULE__{}

  @doc "The text of the section."
  @spec data(t()) :: String.t()
  def data(%__MODULE__{} = node), do: Web.Node.node_value(node)

  @doc "The element before this node, with the same parent, or `nil`."
  @spec previous_element_sibling(t()) :: Web.Element.t() | nil
  def previous_element_sibling(%__MODULE__{tree: tree, index: index}),
    do: DOM.node(tree, DOM.previous_element(tree, index))

  @doc "The element after this node, with the same parent, or `nil`."
  @spec next_element_sibling(t()) :: Web.Element.t() | nil
  def next_element_sibling(%__MODULE__{tree: tree, index: index}),
    do: DOM.node(tree, DOM.next_element(tree, index))
end
