defmodule Web.MIME do
  @moduledoc false

  # The MIME types of the MIME Sniffing Standard.
  #
  # A header value is bytes. The Fetch Standard parses the isomorphic
  # decode of these bytes: each byte is one code point, from U+0000 to
  # U+00FF. Thus this module reads each byte as one code point, and a
  # serialization gives the same bytes again (the isomorphic encode). Each
  # binary is a valid input, also a binary that is not UTF-8: RFC 9110,
  # section 5.5, permits the bytes 0x80 to 0xFF (obs-text) in a field
  # value. These bytes are not valid in a type or a subtype, and they are
  # valid in a parameter value. A code point above U+00FF cannot come from
  # a header: each byte of its UTF-8 form is from 0x80 to 0xFF.

  alias Web.Internal.Ascii

  @sniff_bytes 1445

  @typedoc """
  A MIME type record: the type and the subtype in ASCII lower case, and
  the parameters in their sequence. Each parameter name is in ASCII lower
  case, and comes one time: the first parameter with a name wins.
  """
  @type t :: %{type: binary(), subtype: binary(), parameters: [{binary(), binary()}]}

  @doc "The serialization of the parse of `value`, or `nil` for a failure."
  @spec parse(binary() | nil) :: binary() | nil
  def parse(value), do: value |> record() |> serialize()

  @doc """
  The steps "parse a MIME type" of the MIME Sniffing Standard, on the bytes
  of `value`. Returns `nil` for a failure.
  """
  @spec record(binary() | nil) :: t() | nil
  def record(nil), do: nil

  def record(value) when is_binary(value) do
    input = trim_http_whitespace(value)

    with [type, rest] <- :binary.split(input, "/"),
         true <- Ascii.token?(type),
         {subtype, rest} = collect_until_semicolon(rest),
         subtype = trim_http_whitespace_trailing(subtype),
         true <- Ascii.token?(subtype) do
      %{
        type: Ascii.downcase(type),
        subtype: Ascii.downcase(subtype),
        parameters: next_parameter(rest, MapSet.new(), [])
      }
    else
      _failure -> nil
    end
  end

  @doc "The essence of a MIME type: the type, \"/\", and the subtype."
  @spec essence(t() | binary() | nil) :: binary() | nil
  def essence(nil), do: nil
  def essence(%{type: type, subtype: subtype}), do: type <> "/" <> subtype
  def essence(value) when is_binary(value), do: value |> record() |> essence()

  @doc "The value of the parameter `name` of a record, or `nil`."
  @spec parameter(t(), binary()) :: binary() | nil
  def parameter(%{parameters: parameters}, name) do
    case List.keyfind(parameters, name, 0) do
      {^name, value} -> value
      nil -> nil
    end
  end

  @doc """
  The steps "serialize a MIME type" of the MIME Sniffing Standard. A value
  that is empty, or that is not a token, goes in quotation marks, with a
  backslash before each quotation mark and each backslash.
  """
  @spec serialize(t() | nil) :: binary() | nil
  def serialize(nil), do: nil

  def serialize(%{type: type, subtype: subtype, parameters: parameters}) do
    IO.iodata_to_binary([
      type,
      ?/,
      subtype,
      for({name, value} <- parameters, do: [?;, name, ?=, serialize_value(value)])
    ])
  end

  @spec sniff(binary() | iodata()) :: String.t()
  def sniff(binary) when is_binary(binary) do
    sample = binary_part(binary, 0, min(byte_size(binary), @sniff_bytes))

    cond do
      html_signature?(sample) -> "text/html"
      xml_signature?(sample) -> "text/xml"
      png_signature?(sample) -> "image/png"
      jpeg_signature?(sample) -> "image/jpeg"
      gif_signature?(sample) -> "image/gif"
      pdf_signature?(sample) -> "application/pdf"
      json_signature?(sample) -> "application/json"
      true -> "application/octet-stream"
    end
  end

  def sniff(iodata) when is_list(iodata), do: iodata |> IO.iodata_to_binary() |> sniff()

  @spec generic_binary?(String.t() | nil) :: boolean()
  def generic_binary?(nil), do: true

  def generic_binary?(mime) do
    normalized =
      mime
      |> to_string()
      |> String.downcase()
      |> String.split(";", parts: 2)
      |> hd()
      |> String.trim()

    normalized in ["", "application/octet-stream"]
  end

  # Step 11 of "parse a MIME type": the input after a ";", or the end of
  # the input. A backslash has no special meaning here: only a value in
  # quotation marks has escapes. `seen` has the names of the parameters.
  defp next_parameter(<<>>, _seen, acc), do: :lists.reverse(acc)
  defp next_parameter(";" <> rest, seen, acc), do: parameter_name(rest, seen, acc)

  defp parameter_name(input, seen, acc) do
    {name, rest} = input |> trim_http_whitespace_leading() |> collect_until([";", "="])

    case rest do
      ";" <> _rest -> next_parameter(rest, seen, acc)
      "=" <> value -> parameter_value(Ascii.downcase(name), value, seen, acc)
      <<>> -> :lists.reverse(acc)
    end
  end

  defp parameter_value(_name, <<>>, _seen, acc), do: :lists.reverse(acc)

  defp parameter_value(name, "\"" <> rest, seen, acc) do
    {value, rest} = collect_quoted(rest, [])
    {_ignored, rest} = collect_until_semicolon(rest)
    add_parameter(name, value, rest, seen, acc)
  end

  defp parameter_value(name, input, seen, acc) do
    {value, rest} = collect_until_semicolon(input)

    case trim_http_whitespace_trailing(value) do
      <<>> -> next_parameter(rest, seen, acc)
      value -> add_parameter(name, value, rest, seen, acc)
    end
  end

  # The first parameter with a name wins. A name that is not a token, and
  # a value with a byte that is not an HTTP quoted-string token code point,
  # give no parameter.
  defp add_parameter(name, value, rest, seen, acc) do
    if Ascii.token?(name) and quoted_string_token?(value) and not MapSet.member?(seen, name),
      do: next_parameter(rest, MapSet.put(seen, name), [{name, value} | acc]),
      else: next_parameter(rest, seen, acc)
  end

  # "Collect a sequence of code points that are not U+003B (;)": the bytes
  # before the first ";", and the rest from that ";".
  defp collect_until_semicolon(input), do: collect_until(input, ";")

  # The bytes before the first of `stops`, and the rest from that byte.
  defp collect_until(input, stops) do
    case :binary.match(input, stops) do
      {at, _size} -> {binary_part(input, 0, at), binary_part(input, at, byte_size(input) - at)}
      :nomatch -> {input, <<>>}
    end
  end

  # "Collect an HTTP quoted string" with the extract-value flag, after the
  # first quotation mark. A backslash takes the next byte as it is. A
  # backslash at the end of the input stays.
  defp collect_quoted(<<?", rest::binary>>, acc), do: {quoted_value(acc), rest}
  defp collect_quoted(<<?\\, char, rest::binary>>, acc), do: collect_quoted(rest, [char | acc])
  defp collect_quoted(<<?\\>>, acc), do: {quoted_value([?\\ | acc]), <<>>}
  defp collect_quoted(<<char, rest::binary>>, acc), do: collect_quoted(rest, [char | acc])
  defp collect_quoted(<<>>, acc), do: {quoted_value(acc), <<>>}

  defp quoted_value(acc), do: acc |> :lists.reverse() |> :erlang.list_to_binary()

  defp serialize_value(value) do
    if Ascii.token?(value) do
      value
    else
      [?", value |> :binary.replace("\\", "\\\\", [:global]) |> escape_quotes(), ?"]
    end
  end

  defp escape_quotes(value), do: :binary.replace(value, "\"", "\\\"", [:global])

  # The HTTP quoted-string token code points: tab, U+0020 to U+007E, and
  # U+0080 to U+00FF. Thus each byte but a C0 control other than tab, and
  # the delete character.
  defp quoted_string_token?(<<char, _rest::binary>>)
       when char in 0x00..0x08 or char in 0x0A..0x1F or char == 0x7F,
       do: false

  defp quoted_string_token?(<<_char, rest::binary>>), do: quoted_string_token?(rest)
  defp quoted_string_token?(<<>>), do: true

  defp trim_http_whitespace(value) do
    value |> trim_http_whitespace_leading() |> trim_http_whitespace_trailing()
  end

  defp trim_http_whitespace_leading(value), do: Ascii.trim_leading(value, &http_whitespace?/1)
  defp trim_http_whitespace_trailing(value), do: Ascii.trim_trailing(value, &http_whitespace?/1)

  defp http_whitespace?(char), do: char in [0x09, 0x0A, 0x0D, 0x20]

  defp html_signature?(sample) do
    if String.valid?(sample) do
      normalized = sample |> trim_http_whitespace_leading() |> String.upcase()

      String.starts_with?(normalized, "<!DOCTYPE HTML") or
        String.starts_with?(normalized, "<HTML")
    else
      false
    end
  end

  defp xml_signature?(sample) do
    if String.valid?(sample) do
      sample
      |> trim_http_whitespace_leading()
      |> String.downcase()
      |> String.starts_with?("<?xml")
    else
      false
    end
  end

  defp png_signature?(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>), do: true
  defp png_signature?(_), do: false

  defp jpeg_signature?(<<0xFF, 0xD8, 0xFF, _::binary>>), do: true
  defp jpeg_signature?(_), do: false

  defp gif_signature?("GIF87a" <> _), do: true
  defp gif_signature?("GIF89a" <> _), do: true
  defp gif_signature?(_), do: false

  defp pdf_signature?("%PDF-" <> _), do: true
  defp pdf_signature?(_), do: false

  defp json_signature?(sample) do
    if String.valid?(sample) do
      trimmed = trim_http_whitespace(sample)
      String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[")
    else
      false
    end
  end
end
