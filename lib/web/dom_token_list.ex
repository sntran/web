defmodule Web.DOMTokenList do
  @moduledoc """
  The words of an attribute, as `DOMTokenList` of the DOM Standard.
  `Web.Element.class_list/1` gives the classes of an element.

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<p class='a b'>", "text/html")
      iex> p = Web.Document.query_selector(document, "p")
      iex> list = Web.Element.class_list(p)
      iex> Web.DOMTokenList.contains(list, "a")
      true
      iex> list |> Web.DOMTokenList.add("c") |> Web.DOMTokenList.remove("a")
      iex> Enum.to_list(list)
      ["b", "c"]
      iex> Web.Element.class_name(p)
      "b c"

  The list is live: it has the words that the attribute has now. It is `Enumerable`.
  """
  alias Web.DOMException
  alias Web.Internal.DOM
  alias Web.Internal.DOM.Handle
  alias Web.Internal.DOM.Names

  @enforce_keys [:element, :attribute]
  defstruct [:element, :attribute]

  @typedoc "A list of words. The fields are private."
  @type t :: %__MODULE__{}

  @doc "The value of the attribute, or `\"\"`."
  @spec value(t()) :: String.t()
  def value(%__MODULE__{element: element, attribute: name}),
    do: Web.Element.get_attribute(element, name) || ""

  @doc "Sets the value of the attribute, and returns the list."
  @spec value(t(), String.t()) :: t()
  def value(%__MODULE__{element: element, attribute: name} = list, value) do
    Web.Element.set_attribute(element, name, value)
    list
  end

  @doc "The number of the words. Each word counts one time."
  @spec length(t()) :: non_neg_integer()
  def length(%__MODULE__{} = list), do: list |> words() |> Kernel.length()

  @doc "The word at an index from 0, or `nil`."
  @spec item(t(), non_neg_integer()) :: String.t() | nil
  def item(%__MODULE__{} = list, index), do: list |> words() |> Enum.at(index)

  @doc "Tells if the list has the word."
  @spec contains(t(), String.t()) :: boolean()
  def contains(%__MODULE__{} = list, token), do: to_string(token) in words(list)

  @doc """
  Adds one word, or a list of words, and returns the list. An empty word raises a
  `Web.DOMException` with the name `"SyntaxError"`, and a word with a space one with the
  name `"InvalidCharacterError"`.
  """
  @spec add(t(), String.t() | [String.t()]) :: t()
  def add(%__MODULE__{} = list, tokens) do
    :ok = change(list, :add, valid!(tokens))
    list
  end

  @doc "Removes one word, or a list of words, as `add/2`."
  @spec remove(t(), String.t() | [String.t()]) :: t()
  def remove(%__MODULE__{} = list, tokens) do
    :ok = change(list, :remove, valid!(tokens))
    list
  end

  @doc """
  Removes the word, or adds it when the list does not have it. Returns `true` when the
  list has the word after it. `force` tells to only add (`true`) or to only remove
  (`false`). The errors are those of `add/2`.
  """
  @spec toggle(t(), String.t(), boolean() | nil) :: boolean()
  def toggle(%__MODULE__{} = list, token, force \\ nil),
    do: change(list, :toggle, valid!(token) ++ [force])

  @doc """
  Puts a word in the place of a different one. Returns `false` when the list does not
  have the word. The errors are those of `add/2`.
  """
  @spec replace(t(), String.t(), String.t()) :: boolean()
  def replace(%__MODULE__{} = list, token, new), do: change(list, :replace, valid!([token, new]))

  @doc false
  @spec words(t()) :: [String.t()]
  def words(%__MODULE__{} = list), do: list |> value() |> DOM.words()

  defp change(%{element: element, attribute: name}, method, arguments),
    do: Handle.change(element, :change_tokens, [name, method, arguments])

  defp valid!(tokens) do
    for token <- List.wrap(tokens), token = to_string(token) do
      if token == "", do: raise(DOMException, name: "SyntaxError", message: "The word is empty.")
      if token =~ ~r/[\t\n\f\r ]/, do: Names.invalid!(token)
      token
    end
  end
end

defimpl Enumerable, for: Web.DOMTokenList do
  alias Web.DOMTokenList

  def count(list), do: {:ok, DOMTokenList.length(list)}
  def member?(list, token), do: {:ok, token in DOMTokenList.words(list)}
  def slice(_list), do: {:error, __MODULE__}
  def reduce(list, acc, fun), do: list |> DOMTokenList.words() |> Enumerable.reduce(acc, fun)
end

defimpl String.Chars, for: Web.DOMTokenList do
  def to_string(list), do: Web.DOMTokenList.value(list)
end

defimpl Inspect, for: Web.DOMTokenList do
  def inspect(%{attribute: name}, _opts), do: "#Web.DOMTokenList<#{name}>"
end
