defmodule Web.Internal.DOM.NonDocumentTypeChildNode do
  @moduledoc false
  # The functions of the mixins `ChildNode` and `NonDocumentTypeChildNode` of the DOM
  # Standard, for the modules of the nodes that have a parent, but not for a doctype.

  defmacro __using__(_options) do
    quote do
      use Web.Internal.DOM.ChildNode

      alias Web.Internal.DOM
      alias Web.Internal.DOM.Handle

      @doc "The element before this node, with the same parent, or `nil`."
      @spec previous_element_sibling(t()) :: Web.Element.t() | nil
      def previous_element_sibling(%__MODULE__{} = node),
        do: Handle.one(node, &DOM.previous_element/2)

      @doc "The element after this node, with the same parent, or `nil`."
      @spec next_element_sibling(t()) :: Web.Element.t() | nil
      def next_element_sibling(%__MODULE__{} = node),
        do: Handle.one(node, &DOM.next_element/2)
    end
  end
end
