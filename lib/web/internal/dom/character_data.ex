defmodule Web.Internal.DOM.CharacterData do
  @moduledoc false
  # The functions of `CharacterData` of the DOM Standard, for `Web.Text` and the
  # others. An offset counts the code units of UTF-16, as a string of JavaScript.

  alias Web.DOMException

  defmacro __using__(_options) do
    quote do
      use Web.Internal.DOM.NonDocumentTypeChildNode

      alias Web.Internal.DOM.{CharacterData, Handle}

      @doc "The data: the text, with no character reference."
      @spec data(t()) :: String.t()
      def data(%__MODULE__{} = node), do: Web.Node.node_value(node)

      @doc "Sets the data, and returns the node."
      @spec data(t(), String.t()) :: t()
      def data(%__MODULE__{} = node, data), do: Web.Node.node_value(node, data)

      @doc "The number of the code units of UTF-16 in the data."
      @spec length(t()) :: non_neg_integer()
      def length(%__MODULE__{} = node), do: node |> data() |> CharacterData.size()

      @doc """
      A part of the data, from an offset and with a count of code units. An offset that
      is too large raises a `Web.DOMException` with the name `"IndexSizeError"`.
      """
      @spec substring_data(t(), non_neg_integer(), non_neg_integer()) :: String.t()
      def substring_data(%__MODULE__{} = node, offset, count),
        do: node |> data() |> CharacterData.split(offset, count) |> elem(1)

      @doc "Adds a text at the end of the data, and returns the node."
      @spec append_data(t(), String.t()) :: t()
      def append_data(%__MODULE__{} = node, data),
        do: Handle.update(node, :replace_data, [:end, 0, to_string(data)])

      @doc "Adds a text at an offset. The errors are those of `substring_data/3`."
      @spec insert_data(t(), non_neg_integer(), String.t()) :: t()
      def insert_data(%__MODULE__{} = node, offset, data), do: replace_data(node, offset, 0, data)

      @doc "Removes a part of the data. The errors are those of `substring_data/3`."
      @spec delete_data(t(), non_neg_integer(), non_neg_integer()) :: t()
      def delete_data(%__MODULE__{} = node, offset, count),
        do: replace_data(node, offset, count, "")

      @doc "Replaces a part of the data. The errors are those of `substring_data/3`."
      @spec replace_data(t(), non_neg_integer(), non_neg_integer(), String.t()) :: t()
      def replace_data(%__MODULE__{} = node, offset, count, data),
        do: Handle.update(node, :replace_data, [offset, count, to_string(data)])
    end
  end

  @doc "The number of the code units of UTF-16."
  @spec size(String.t()) :: non_neg_integer()
  def size(text), do: text |> utf16() |> byte_size() |> div(2)

  @doc """
  The text before an offset, the text of `count` code units, and the rest. Half of a
  character is U+FFFD.
  """
  @spec split(String.t(), non_neg_integer() | :end, non_neg_integer()) ::
          {String.t(), String.t(), String.t()}
  def split(text, :end, _count), do: {text, "", ""}

  def split(text, offset, count) do
    units = utf16(text)
    size = div(byte_size(units), 2)

    if offset > size do
      raise DOMException,
        name: "IndexSizeError",
        message: "The offset #{offset} is larger than the length #{size} of the data."
    end

    count = min(count, size - offset)

    <<before::binary-size(^offset * 2), part::binary-size(^count * 2), rest::binary>> = units
    {utf8(before), utf8(part), utf8(rest)}
  end

  defp utf16(text), do: :unicode.characters_to_binary(text, :utf8, {:utf16, :big})
  defp utf8(units), do: for(<<unit::16 <- units>>, do: unit) |> characters([])

  # A surrogate with no second part is U+FFFD.
  defp characters([high, low | rest], acc)
       when high in 0xD800..0xDBFF and low in 0xDC00..0xDFFF do
    character = 0x10000 + (high - 0xD800) * 0x400 + low - 0xDC00
    characters(rest, [acc | <<character::utf8>>])
  end

  defp characters([unit | rest], acc) when unit in 0xD800..0xDFFF,
    do: characters(rest, [acc | "\uFFFD"])

  defp characters([unit | rest], acc), do: characters(rest, [acc | <<unit::utf8>>])
  defp characters([], acc), do: IO.iodata_to_binary(acc)
end
