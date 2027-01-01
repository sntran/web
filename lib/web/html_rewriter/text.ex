defmodule Web.HTMLRewriter.Text do
  @moduledoc """
  A part of a text. A long text can have more than one part: the parts come
  as the document comes from the network. `last_in_text_node?/1` is true for
  the last part, which can be empty.
  """
  alias Web.Internal.HTMLContent

  defstruct [:text, last: false, content: %HTMLContent{}]

  @type t :: %__MODULE__{}

  @doc "The text, as it is in the document: `&amp;` stays `&amp;`."
  @spec text(t()) :: String.t()
  def text(%{text: text}), do: text

  @doc "Tells if this is the last part of the text."
  @spec last_in_text_node?(t()) :: boolean()
  def last_in_text_node?(%{last: last}), do: last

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
