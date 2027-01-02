defmodule Web.Internal.DOM.ParentNode do
  @moduledoc false
  # The functions of the mixin `ParentNode` of the DOM Standard, for the modules
  # of the nodes that have elements as children.

  defmacro __using__(_options) do
    quote do
      alias Web.Internal.DOM
      alias Web.Internal.DOM.Query

      @doc "The children that are elements."
      @spec children(t()) :: [Web.Element.t()]
      def children(%__MODULE__{tree: tree, index: index}),
        do: DOM.nodes(tree, DOM.elements(tree, index))

      @doc "The first child that is an element, or `nil`."
      @spec first_element_child(t()) :: Web.Element.t() | nil
      def first_element_child(%__MODULE__{tree: tree, index: index}),
        do: DOM.node(tree, DOM.first_element(tree, index))

      @doc "The last child that is an element, or `nil`."
      @spec last_element_child(t()) :: Web.Element.t() | nil
      def last_element_child(%__MODULE__{tree: tree, index: index}),
        do: DOM.node(tree, DOM.last_element(tree, index))

      @doc "The number of children that are elements."
      @spec child_element_count(t()) :: non_neg_integer()
      def child_element_count(%__MODULE__{tree: tree, index: index}),
        do: DOM.element_count(tree, index)

      @doc """
      The first element below this node that the CSS selector finds, or `nil`.
      Raises a `Web.DOMException` with the name `"SyntaxError"` for a selector
      that is not correct. See "The selectors" in `Web.DOMParser`.
      """
      @spec query_selector(t(), String.t()) :: Web.Element.t() | nil
      def query_selector(%__MODULE__{tree: tree, index: index}, selectors),
        do: DOM.node(tree, Query.first(tree, index, to_string(selectors)))

      @doc """
      The elements below this node that the CSS selector finds, in the sequence
      of the document. The errors are those of `query_selector/2`.
      """
      @spec query_selector_all(t(), String.t()) :: [Web.Element.t()]
      def query_selector_all(%__MODULE__{tree: tree, index: index}, selectors),
        do: DOM.nodes(tree, Query.all(tree, index, to_string(selectors)))
    end
  end
end
