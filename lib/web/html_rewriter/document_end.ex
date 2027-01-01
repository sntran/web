defmodule Web.HTMLRewriter.DocumentEnd do
  @moduledoc """
  The end of the document, for a handler of `Web.HTMLRewriter.on_document/2`.
  """
  alias Web.Internal.HTMLContent

  defstruct content: %HTMLContent{}

  @type t :: %__MODULE__{}

  @doc "Adds content at the end of the document."
  @spec append(t(), Web.HTMLRewriter.Element.content(), Web.HTMLRewriter.Element.options()) :: t()
  def append(token, content, options \\ []),
    do: %{token | content: HTMLContent.before(token.content, content, options)}
end
