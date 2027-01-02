defmodule Web.Internal.DOM.TextData do
  @moduledoc false
  # The functions of `Text` of the DOM Standard, for `Web.Text` and
  # `Web.CDATASection`.

  defmacro __using__(_options) do
    quote do
      use Web.Internal.DOM.CharacterData

      alias Web.Internal.DOM
      alias Web.Internal.DOM.Handle

      @doc """
      Divides the text into two nodes at an offset, and returns the new node with
      the rest. The errors are those of `substring_data/3`.
      """
      @spec split_text(t(), non_neg_integer()) :: Web.Text.t()
      def split_text(%__MODULE__{} = text, offset),
        do: Handle.change(text, :split_text, [offset])

      @doc "The data of this text and of the texts next to it."
      @spec whole_text(t()) :: String.t()
      def whole_text(%__MODULE__{} = text), do: Handle.value(text, &DOM.whole_text/2)
    end
  end
end
