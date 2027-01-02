defmodule Web.Internal.DOM.ParentNode do
  @moduledoc false
  # The functions of the mixin `ParentNode` of the DOM Standard, for the modules
  # of the nodes that have elements as children.

  defmacro __using__(_options) do
    quote do
      alias Web.Internal.DOM
      alias Web.Internal.DOM.Handle
      alias Web.Internal.DOM.Query

      @doc "The children that are elements."
      @spec children(t()) :: [Web.Element.t()]
      def children(%__MODULE__{} = node), do: Handle.many(node, &DOM.elements/2)

      @doc "The first child that is an element, or `nil`."
      @spec first_element_child(t()) :: Web.Element.t() | nil
      def first_element_child(%__MODULE__{} = node), do: Handle.one(node, &DOM.first_element/2)

      @doc "The last child that is an element, or `nil`."
      @spec last_element_child(t()) :: Web.Element.t() | nil
      def last_element_child(%__MODULE__{} = node), do: Handle.one(node, &DOM.last_element/2)

      @doc "The number of children that are elements."
      @spec child_element_count(t()) :: non_neg_integer()
      def child_element_count(%__MODULE__{} = node), do: Handle.value(node, &DOM.element_count/2)

      @doc """
      The first element below this node that the CSS selector finds, or `nil`.
      Raises a `Web.DOMException` with the name `"SyntaxError"` for a selector
      that is not correct. See "The selectors" in `Web.DOMParser`.
      """
      @spec query_selector(t(), String.t()) :: Web.Element.t() | nil
      def query_selector(%__MODULE__{} = node, selectors),
        do: Handle.one(node, &Query.first/3, [to_string(selectors)])

      @doc """
      The elements below this node that the CSS selector finds, in the sequence
      of the document. The errors are those of `query_selector/2`.
      """
      @spec query_selector_all(t(), String.t()) :: [Web.Element.t()]
      def query_selector_all(%__MODULE__{} = node, selectors),
        do: Handle.many(node, &Query.all/3, [to_string(selectors)])

      @doc """
      Adds nodes after the last child, and returns this node. `nodes` is a node, a
      text, or a list of them. A node that has a parent leaves it.
      """
      @spec append(t(), Web.Node.t() | String.t() | [Web.Node.t() | String.t()]) :: t()
      def append(%__MODULE__{} = node, nodes),
        do: Handle.update(node, :append, [Handle.nodes(nodes)])

      @doc "Adds nodes before the first child, as `append/2`."
      @spec prepend(t(), Web.Node.t() | String.t() | [Web.Node.t() | String.t()]) :: t()
      def prepend(%__MODULE__{} = node, nodes),
        do: Handle.update(node, :prepend, [Handle.nodes(nodes)])

      @doc "Replaces all children with these nodes, as `append/2`. `[]` removes them."
      @spec replace_children(t(), Web.Node.t() | String.t() | [Web.Node.t() | String.t()]) :: t()
      def replace_children(%__MODULE__{} = node, nodes),
        do: Handle.update(node, :replace_children, [Handle.nodes(nodes)])
    end
  end
end
