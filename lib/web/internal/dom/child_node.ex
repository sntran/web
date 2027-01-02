defmodule Web.Internal.DOM.ChildNode do
  @moduledoc false
  # The functions of the mixin `ChildNode` of the DOM Standard, for the modules of the
  # nodes that have a parent.

  defmacro __using__(_options) do
    quote do
      alias Web.Internal.DOM.Handle

      @doc """
      Adds nodes before this node, and returns this node. `nodes` is a node, a text,
      or a list of them. A node with no parent stays as it is.
      """
      @spec before(t(), Web.Node.t() | String.t() | [Web.Node.t() | String.t()]) :: t()
      def before(%__MODULE__{} = node, nodes),
        do: Handle.update(node, :before, [Handle.nodes(nodes)])

      @doc "Adds nodes after this node, as `before/2`."
      @spec unquote(:after)(t(), Web.Node.t() | String.t() | [Web.Node.t() | String.t()]) :: t()
      def unquote(:after)(%__MODULE__{} = node, nodes),
        do: Handle.update(node, :insert_after, [Handle.nodes(nodes)])

      @doc "Puts nodes in the place of this node, as `before/2`."
      @spec replace_with(t(), Web.Node.t() | String.t() | [Web.Node.t() | String.t()]) :: t()
      def replace_with(%__MODULE__{} = node, nodes),
        do: Handle.update(node, :replace_with, [Handle.nodes(nodes)])

      @doc "Removes this node from its parent, and returns it."
      @spec remove(t()) :: t()
      def remove(%__MODULE__{} = node), do: Handle.update(node, :remove)
    end
  end
end
