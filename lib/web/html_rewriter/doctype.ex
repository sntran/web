defmodule Web.HTMLRewriter.Doctype do
  @moduledoc """
  The doctype of the document, for a handler of
  `Web.HTMLRewriter.on_document/2`. A handler can read it only.
  """
  defstruct [:name, :public_id, :system_id]

  @type t :: %__MODULE__{}

  @doc "The name, for example `\"html\"`, or `nil`."
  @spec name(t()) :: String.t() | nil
  def name(doctype), do: doctype.name

  @doc "The public identifier, or `nil`."
  @spec public_id(t()) :: String.t() | nil
  def public_id(doctype), do: doctype.public_id

  @doc "The system identifier, or `nil`."
  @spec system_id(t()) :: String.t() | nil
  def system_id(doctype), do: doctype.system_id
end
