defmodule Web.Internal.HTMLContent do
  @moduledoc false
  # The content that a handler adds around a token, as the "mutations" of
  # lol_html. `before` and `after` are lists of pieces in the sequence of the
  # output. A piece is a binary, or `{:stream, stream, html?}`.

  alias Web.Internal.Bytes

  defstruct before: [], after: [], replacement: [], removed: false

  def before(c, content, options), do: %{c | before: c.before ++ [piece(content, options)]}
  def after_(c, content, options), do: %{c | after: [piece(content, options) | c.after]}

  def replace(c, content, options),
    do: %{c | removed: true, replacement: [piece(content, options)]}

  def remove(c), do: %{c | removed: true}

  @doc "The pieces of a token, whose own bytes are `bytes`."
  def pieces(%{before: [], after: [], removed: false}, bytes), do: [bytes]
  def pieces(%{removed: false} = c, bytes), do: c.before ++ [bytes | c.after]
  def pieces(c, _bytes), do: c.before ++ c.replacement ++ c.after

  @doc "The content of a handler. Text content is escaped, as lol_html does it."
  def piece(content, options) do
    html? = html?(options)

    case content do
      %Web.ReadableStream{} = stream -> {:stream, stream, html?}
      %Web.Response{body: nil} -> ""
      %Web.Response{body: stream} -> {:stream, stream, html?}
      content when html? -> to_string(content)
      content -> content |> to_string() |> escape()
    end
  end

  def chunk(chunk, true), do: Bytes.to_binary!(chunk, "HTMLRewriter")
  def chunk(chunk, false), do: chunk |> Bytes.to_binary!("HTMLRewriter") |> escape()

  defp html?(%{} = options), do: Map.get(options, :html, false) == true
  defp html?(options) when is_list(options), do: Keyword.get(options, :html, false) == true

  @doc """
  The value of an attribute between two characters `"`, as "escaping a string"
  in the attribute mode of the HTML Standard.
  """
  def attribute(value), do: if(safe?(value), do: value, else: attribute(value, ""))

  defp attribute(<<?&, rest::binary>>, acc), do: attribute(rest, acc <> "&amp;")
  defp attribute(<<"\u00A0", rest::binary>>, acc), do: attribute(rest, acc <> "&nbsp;")
  defp attribute(<<?<, rest::binary>>, acc), do: attribute(rest, acc <> "&lt;")
  defp attribute(<<?>, rest::binary>>, acc), do: attribute(rest, acc <> "&gt;")
  defp attribute(<<?", rest::binary>>, acc), do: attribute(rest, acc <> "&quot;")
  defp attribute(<<byte, rest::binary>>, acc), do: attribute(rest, <<acc::binary, byte>>)
  defp attribute(<<>>, acc), do: acc

  # A value with no special character needs no copy. 0xC2 is the first byte of
  # U+00A0.
  defp safe?(<<byte, _::binary>>) when byte in [?&, ?<, ?>, ?", 0xC2], do: false
  defp safe?(<<_, rest::binary>>), do: safe?(rest)
  defp safe?(<<>>), do: true

  @doc "The data of a text, as \"escaping a string\" of the HTML Standard."
  def text(data), do: data |> escape() |> String.replace("\u00A0", "&nbsp;")

  # A text with no special character needs no copy.
  defp escape(text), do: if(plain?(text), do: text, else: escape(text, ""))

  defp escape(<<?<, rest::binary>>, acc), do: escape(rest, acc <> "&lt;")
  defp escape(<<?>, rest::binary>>, acc), do: escape(rest, acc <> "&gt;")
  defp escape(<<?&, rest::binary>>, acc), do: escape(rest, acc <> "&amp;")
  defp escape(<<byte, rest::binary>>, acc), do: escape(rest, <<acc::binary, byte>>)
  defp escape(<<>>, acc), do: acc

  defp plain?(<<byte, _::binary>>) when byte in ~c"<>&", do: false
  defp plain?(<<_, rest::binary>>), do: plain?(rest)
  defp plain?(<<>>), do: true
end
