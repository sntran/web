defmodule Web.HTMLRewriter.EndTag do
  @moduledoc """
  The end tag of an element, for a handler of
  `Web.HTMLRewriter.Element.on_end_tag/2`.
  """
  alias Web.Internal.HTMLContent

  defstruct [:raw, :name, content: %HTMLContent{}]

  @type t :: %__MODULE__{}

  @doc "The name of the tag, in lower case."
  @spec name(t()) :: String.t()
  def name(%{name: nil, raw: "</" <> rest}) do
    [name | _rest] = :binary.split(rest, [" ", "\n", "\r", "\t", "\f", "/", ">"])
    String.downcase(name, :ascii)
  end

  def name(%{name: name}), do: String.downcase(name, :ascii)

  @doc "Changes the name of the end tag only."
  @spec name(t(), String.t()) :: t()
  def name(tag, name), do: %{tag | name: to_string(name)}

  @doc false
  def __bytes__(%{name: nil, raw: raw}), do: raw
  def __bytes__(%{name: name}), do: "</" <> name <> ">"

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

  @doc "Removes it."
  @spec remove(t()) :: t()
  def remove(token), do: %{token | content: HTMLContent.remove(token.content)}
end
