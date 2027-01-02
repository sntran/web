defmodule Web.DocumentType do
  @moduledoc """
  The doctype of a document, as `DocumentType` of the DOM Standard. `Web.Node`
  has the functions for each node.
  """
  use Web.Internal.DOM.ChildNode

  alias Web.Internal.DOM

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A doctype. The fields are private."
  @type t :: %__MODULE__{}

  @doc "The name, for example `\"html\"`."
  @spec name(t()) :: String.t()
  def name(%__MODULE__{} = doctype), do: doctype |> item() |> elem(3)

  @doc "The public identifier, or `\"\"`."
  @spec public_id(t()) :: String.t()
  def public_id(%__MODULE__{} = doctype), do: doctype |> item() |> elem(4)

  @doc "The system identifier, or `\"\"`."
  @spec system_id(t()) :: String.t()
  def system_id(%__MODULE__{} = doctype), do: doctype |> item() |> elem(5)

  defp item(doctype), do: Handle.value(doctype, &DOM.item/2)
end
