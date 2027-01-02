defmodule Web.Text do
  @moduledoc """
  A text of a document, as `Text` of the DOM Standard. `Web.Node` has the
  functions for each node.
  """
  use Web.Internal.DOM.TextData

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A text. The fields are private."
  @type t :: %__MODULE__{}

  @doc """
  Makes a text with no document.

      iex> Web.Text.new("a") |> Web.Text.data()
      "a"
  """
  @spec new(String.t()) :: t()
  def new(data \\ ""), do: Handle.make(nil, {:text, to_string(data)})
end
