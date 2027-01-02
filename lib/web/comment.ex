defmodule Web.Comment do
  @moduledoc """
  A comment of a document, as `Comment` of the DOM Standard. `Web.Node` has the
  functions for each node.
  """
  use Web.Internal.DOM.CharacterData

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A comment. The fields are private."
  @type t :: %__MODULE__{}

  @doc """
  Makes a comment with no document.

      iex> Web.Comment.new("a") |> Web.Comment.data()
      "a"
  """
  @spec new(String.t()) :: t()
  def new(data \\ ""), do: Handle.make(nil, {:comment, to_string(data)})
end
