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
      content -> content |> to_string() |> escape(:content)
    end
  end

  def chunk(chunk, true), do: Bytes.to_binary!(chunk, "HTMLRewriter")
  def chunk(chunk, false), do: chunk |> Bytes.to_binary!("HTMLRewriter") |> escape(:content)

  defp html?(%{} = options), do: Map.get(options, :html, false) == true
  defp html?(options) when is_list(options), do: Keyword.get(options, :html, false) == true

  @doc """
  The value of an attribute between two characters `"`, as "escaping a string"
  in the attribute mode of the HTML Standard.
  """
  def attribute(value), do: escape(value, :attribute)

  @doc "The data of a text, as \"escaping a string\" of the HTML Standard."
  def text(data), do: escape(data, :text)

  @doc "The data of a text in XML."
  def xml(data), do: escape(data, :content)

  # A text with no special character needs no copy.
  defp escape(text, kind) do
    case plain(text, kind, 0) do
      size when size == byte_size(text) -> text
      size -> text |> escape(size, kind, []) |> IO.iodata_to_binary()
    end
  end

  defp escape(text, size, kind, acc) do
    <<plain::binary-size(^size), rest::binary>> = text

    case rest do
      <<?&, rest::binary>> ->
        escape(rest, plain(rest, kind, 0), kind, [acc, plain | "&amp;"])

      <<?<, rest::binary>> ->
        escape(rest, plain(rest, kind, 0), kind, [acc, plain | "&lt;"])

      <<?>, rest::binary>> ->
        escape(rest, plain(rest, kind, 0), kind, [acc, plain | "&gt;"])

      <<?", rest::binary>> ->
        escape(rest, plain(rest, kind, 0), kind, [acc, plain | "&quot;"])

      <<"\u00A0", rest::binary>> ->
        escape(rest, plain(rest, kind, 0), kind, [acc, plain | "&nbsp;"])

      <<>> ->
        [acc | plain]
    end
  end

  # 0xC2 is the first byte of U+00A0.
  defguardp always_plain(c) when c not in [?&, ?<, ?>, ?", 0xC2]

  # The number of the bytes before the next character to escape.
  defp plain(<<a, b, c, d, rest::binary>>, kind, size)
       when always_plain(a) and always_plain(b) and always_plain(c) and always_plain(d),
       do: plain(rest, kind, size + 4)

  defp plain(<<c, _::binary>>, _kind, size) when c in [?&, ?<, ?>], do: size
  defp plain(<<?", _::binary>>, :attribute, size), do: size
  defp plain(<<"\u00A0", _::binary>>, kind, size) when kind != :content, do: size
  defp plain(<<_, rest::binary>>, kind, size), do: plain(rest, kind, size + 1)
  defp plain(<<>>, _kind, size), do: size
end
