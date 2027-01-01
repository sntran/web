defmodule Web.HTMLRewriter.Comment do
  @moduledoc """
  A comment of the document.
  """
  alias Web.Internal.HTMLContent

  defstruct [:raw, :text, changed: false, content: %HTMLContent{}]

  @type t :: %__MODULE__{}

  @doc "The text of the comment."
  @spec text(t()) :: String.t()
  def text(%{text: text}), do: text

  @doc "Changes the text of the comment."
  @spec text(t(), String.t()) :: t()
  def text(comment, text) do
    if text =~ ~r/\A-?>|--!?>/,
      do: raise(Web.TypeError, "The text of a comment cannot have the end of a comment.")

    %{comment | text: text, changed: true}
  end

  @doc false
  def __bytes__(%{changed: false, raw: raw}), do: raw
  def __bytes__(%{text: text}), do: "<!--" <> text <> "-->"

  @doc "Tells if a handler removed or replaced it."
  @spec removed?(t()) :: boolean()
  def removed?(token), do: token.content.removed

  @doc "Adds content before it. The content and the options are as in `Web.HTMLRewriter.Element`."
  @spec before(t(), Web.HTMLRewriter.Element.content(), Web.HTMLRewriter.Element.options()) :: t()
  def before(token, content, options \\ []),
    do: %{token | content: HTMLContent.before(token.content, content, options)}

  @doc "Adds content after it. The content and the options are as in `Web.HTMLRewriter.Element`."
  @spec unquote(:after)(
          t(),
          Web.HTMLRewriter.Element.content(),
          Web.HTMLRewriter.Element.options()
        ) :: t()
  def unquote(:after)(token, content, options \\ []),
    do: %{token | content: HTMLContent.after_(token.content, content, options)}

  @doc "Puts content in its place. The content and the options are as in `Web.HTMLRewriter.Element`."
  @spec replace(t(), Web.HTMLRewriter.Element.content(), Web.HTMLRewriter.Element.options()) ::
          t()
  def replace(token, content, options \\ []),
    do: %{token | content: HTMLContent.replace(token.content, content, options)}

  @doc "Removes it."
  @spec remove(t()) :: t()
  def remove(token), do: %{token | content: HTMLContent.remove(token.content)}
end
