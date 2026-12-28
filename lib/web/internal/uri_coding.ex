defmodule Web.Internal.URICoding do
  @moduledoc false

  # The abstract operations Encode and Decode of ECMAScript (ECMA-262, "URI
  # Handling Functions"): see `Web.encode_uri/1`.
  #
  # A string of ECMAScript has code units of UTF-16, and a string of Elixir
  # has bytes of UTF-8. Thus the encoder needs no conversion: it writes one
  # escape for each byte. The code units that cannot be UTF-8, the
  # surrogates with no pair, are here the bytes that are not valid UTF-8:
  # the encoder refuses them, and the decoder does not change them.

  alias Web.URIError

  # uriUnescaped: the ASCII letters, the digits, and the marks.
  @unescaped Enum.concat([?a..?z, ?A..?Z, ?0..?9, ~c"-_.!~*'()"])

  # uriReserved and "#": `encodeURI` does not encode them, and `decodeURI`
  # does not decode them.
  @reserved ~c";/?:@&=+$,#"

  # The text of each byte.
  @component List.to_tuple(
               for byte <- 0..255 do
                 if byte in @unescaped, do: <<byte>>, else: "%" <> Base.encode16(<<byte>>)
               end
             )
  @uri Enum.reduce(@reserved, @component, &put_elem(&2, &1, <<&1>>))

  @doc "Encode, with the characters `:reserved` or `:none` that also stay."
  @spec encode(String.t(), :reserved | :none) :: String.t()
  def encode(string, keep) do
    if String.valid?(string),
      do: encode_bytes(string, if(keep == :reserved, do: @uri, else: @component), ""),
      else: raise(URIError, "The text is not valid UTF-8.")
  end

  defp encode_bytes(<<byte, rest::binary>>, texts, acc),
    do: encode_bytes(rest, texts, <<acc::binary, elem(texts, byte)::binary>>)

  defp encode_bytes(<<>>, _texts, acc), do: acc

  @doc "Decode, with the characters `:reserved` or `:none` whose escapes stay."
  @spec decode(String.t(), :reserved | :none) :: String.t()
  def decode(string, keep), do: decode_bytes(string, keep, "")

  # A byte that is not in an escape stays, also when it is not valid UTF-8.
  defp decode_bytes(<<?%, high, low, rest::binary>>, keep, acc) do
    case digit!(high) * 16 + digit!(low) do
      byte when keep == :reserved and byte in @reserved ->
        decode_bytes(rest, keep, <<acc::binary, ?%, high, low>>)

      byte when byte < 0x80 ->
        decode_bytes(rest, keep, <<acc::binary, byte>>)

      byte ->
        {code_point, rest} = character(<<byte>>, sequence_size(byte), rest)
        decode_bytes(rest, keep, <<acc::binary, code_point::utf8>>)
    end
  end

  defp decode_bytes(<<?%, _short::binary>>, _keep, _acc), do: malformed!()

  defp decode_bytes(<<byte, rest::binary>>, keep, acc),
    do: decode_bytes(rest, keep, <<acc::binary, byte>>)

  defp decode_bytes(<<>>, _keep, acc), do: acc

  # The escapes of the other bytes of one character. The complete sequence
  # must be valid UTF-8: thus an overlong sequence, a surrogate, and a code
  # point above U+10FFFF are errors.
  defp character(bytes, size, rest) when byte_size(bytes) == size do
    case bytes do
      <<code_point::utf8>> -> {code_point, rest}
      _not_utf8 -> malformed!()
    end
  end

  defp character(bytes, size, <<?%, high, low, rest::binary>>),
    do: character(<<bytes::binary, digit!(high) * 16 + digit!(low)>>, size, rest)

  defp character(_bytes, _size, _rest), do: malformed!()

  # The count of the bytes of a character, from its first byte.
  defp sequence_size(byte) when byte in 0xC0..0xDF, do: 2
  defp sequence_size(byte) when byte in 0xE0..0xEF, do: 3
  defp sequence_size(byte) when byte in 0xF0..0xF7, do: 4
  defp sequence_size(_byte), do: malformed!()

  defp digit!(digit) when digit in ?0..?9, do: digit - ?0
  defp digit!(digit) when digit in ?a..?f, do: digit - ?a + 10
  defp digit!(digit) when digit in ?A..?F, do: digit - ?A + 10
  defp digit!(_other), do: malformed!()

  defp malformed!,
    do: raise(URIError, "The text has an escape that is not valid percent-encoded UTF-8.")
end
