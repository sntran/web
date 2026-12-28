defmodule Web.URL.Encoding do
  @moduledoc false

  import Bitwise

  alias Web.Internal.Ascii

  defguardp hex?(char) when char in ?0..?9 or char in ?a..?f or char in ?A..?F

  # Removes the C0 control characters and the spaces at the start and at the
  # end. Raises `Web.TypeError` for a value that is not valid UTF-8.
  @spec trim_c0_whitespace(term()) :: String.t()
  def trim_c0_whitespace(value), do: value |> to_string() |> valid_utf8!() |> trim_c0()

  # `trim_c0_whitespace/1` for a binary that is valid UTF-8 already.
  @spec trim_c0(binary()) :: binary()
  def trim_c0(value) do
    value
    |> Ascii.trim_leading(&c0_or_space?/1)
    |> Ascii.trim_trailing(&c0_or_space?/1)
  end

  defp c0_or_space?(char), do: char <= 0x20

  # Removes each tab, line feed, and carriage return. Raises `Web.TypeError`
  # for a value that is not valid UTF-8.
  @spec strip_ascii_tab_and_newline(term()) :: String.t()
  def strip_ascii_tab_and_newline(value) do
    value |> to_string() |> valid_utf8!() |> strip_tab_newline()
  end

  # `strip_ascii_tab_and_newline/1` for a binary that is valid UTF-8 already.
  @spec strip_tab_newline(binary()) :: binary()
  def strip_tab_newline(value) do
    if tab_or_newline?(value),
      do: :binary.replace(value, ["\t", "\n", "\r"], "", [:global]),
      else: value
  end

  defp tab_or_newline?(<<char, _rest::binary>>) when char in [?\t, ?\n, ?\r], do: true
  defp tab_or_newline?(<<_char, rest::binary>>), do: tab_or_newline?(rest)
  defp tab_or_newline?(<<>>), do: false

  @spec valid_utf8!(binary()) :: binary()
  def valid_utf8!(value) do
    if String.valid?(value),
      do: value,
      else: raise(Web.TypeError, "The URL is not valid UTF-8.")
  end

  # The type of a path segment: "." and ".." are dot segments, also when a
  # dot is written as "%2e" or "%2E".
  @spec dot_segment_type(String.t()) :: :single | :double | :none
  def dot_segment_type(segment) do
    case count_dots(segment, 0) do
      1 -> :single
      2 -> :double
      _other -> :none
    end
  end

  defp count_dots(<<>>, count), do: count
  defp count_dots(<<?., rest::binary>>, count) when count < 2, do: count_dots(rest, count + 1)

  defp count_dots(<<?%, ?2, e, rest::binary>>, count) when e in [?e, ?E] and count < 2,
    do: count_dots(rest, count + 1)

  defp count_dots(_segment, _count), do: 3

  @spec normalize_special_path_separators(term(), boolean()) :: String.t()
  def normalize_special_path_separators(value, false), do: to_string(value)

  def normalize_special_path_separators(value, true) do
    value
    |> to_string()
    |> do_normalize_special_path_separators(:path, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  @spec encode_userinfo_component(term()) :: String.t()
  def encode_userinfo_component(value) do
    URI.encode(to_string(value), &userinfo_char?/1)
  end

  @spec encode_query_component(term(), boolean()) :: String.t()
  def encode_query_component(value, special? \\ false) do
    percent_encode_with_set(to_string(value), &query_char_requires_encoding?(&1, special?))
  end

  @spec encode_fragment_component(term()) :: String.t()
  def encode_fragment_component(value) do
    percent_encode_with_set(to_string(value), &fragment_char_requires_encoding?/1)
  end

  @spec encode_path_component(term()) :: String.t()
  def encode_path_component(value) do
    percent_encode_with_set(to_string(value), &path_char_requires_encoding?/1)
  end

  @spec percent_encode_non_ascii(String.t()) :: String.t()
  def percent_encode_non_ascii(input), do: percent_encode_with_set(input, &non_ascii?/1)

  # The UTF-8 percent-encode with the C0 control percent-encode set: the C0
  # controls, and each code point after U+007E (~).
  @spec percent_encode_c0_control(String.t()) :: String.t()
  def percent_encode_c0_control(input),
    do: percent_encode_with_set(input, &c0_control_percent_encode?/1)

  @spec percent_encode_utf8(String.t()) :: String.t()
  def percent_encode_utf8(input), do: percent_encode_with_set(input, &utf8_requires_encoding?/1)

  defp do_normalize_special_path_separators("", _state, acc), do: acc

  defp do_normalize_special_path_separators("?" <> rest, :path, acc) do
    do_normalize_special_path_separators(rest, :query, ["?" | acc])
  end

  defp do_normalize_special_path_separators("#" <> rest, state, acc)
       when state in [:path, :query] do
    do_normalize_special_path_separators(rest, :fragment, ["#" | acc])
  end

  defp do_normalize_special_path_separators("\\" <> rest, :path, acc) do
    do_normalize_special_path_separators(rest, :path, ["/" | acc])
  end

  defp do_normalize_special_path_separators(<<char::utf8, rest::binary>>, state, acc) do
    do_normalize_special_path_separators(rest, state, [<<char::utf8>> | acc])
  end

  # The percent-encode of the URL Standard, with the set as a predicate. A
  # "%" is not in a percent-encode set: it stays, also when no two hex
  # digits come after it (the Standard reports a validation error only).
  #
  # The function copies each run of code points that stay with one
  # `binary_part/3`, and keeps the parts in a list. Thus the cost is linear
  # in the length of the input. Before, a "%" with no two hex digits after
  # it made the rest of the input again, and the cost was quadratic.
  defp percent_encode_with_set(input, predicate),
    do: percent_encode_with_set(input, input, 0, predicate, [])

  defp percent_encode_with_set(
         <<char::utf8, rest::binary>> = current,
         input,
         start,
         predicate,
         acc
       ) do
    if predicate.(char) do
      at = byte_size(input) - byte_size(current)
      acc = [acc, binary_part(input, start, at - start) | percent_encode_codepoint(char)]
      percent_encode_with_set(rest, input, byte_size(input) - byte_size(rest), predicate, acc)
    else
      percent_encode_with_set(rest, input, start, predicate, acc)
    end
  end

  defp percent_encode_with_set(<<>>, input, 0, _predicate, []), do: input

  defp percent_encode_with_set(<<>>, input, start, _predicate, acc),
    do: IO.iodata_to_binary([acc | binary_part(input, start, byte_size(input) - start)])

  # "%" and two upper-case hex digits for each byte of the UTF-8 encoding.
  defp percent_encode_codepoint(char),
    do: for(<<(byte <- <<char::utf8>>)>>, do: [?%, hex_digit(byte >>> 4), hex_digit(byte &&& 15)])

  # The percent-decode of the URL Standard: "%" and two hexadecimal digits is
  # one byte. Each other byte stays, also a "%" with no two such digits
  # after it.
  @spec percent_decode(binary()) :: binary()
  def percent_decode(bytes) do
    if :binary.match(bytes, "%") == :nomatch, do: bytes, else: percent_decode(bytes, <<>>)
  end

  defp percent_decode(<<?%, high, low, rest::binary>>, acc) when hex?(high) and hex?(low),
    do: percent_decode(rest, <<acc::binary, hex_value(high) <<< 4 ||| hex_value(low)>>)

  defp percent_decode(<<byte, rest::binary>>, acc),
    do: percent_decode(rest, <<acc::binary, byte>>)

  defp percent_decode(<<>>, acc), do: acc

  defp hex_value(char) when char in ?0..?9, do: char - ?0
  defp hex_value(char) when char in ?a..?f, do: char - ?a + 10
  defp hex_value(char), do: char - ?A + 10

  defp hex_digit(value) when value < 10, do: ?0 + value
  defp hex_digit(value), do: ?A + value - 10

  defp non_ascii?(char), do: char > 0x7F

  defp utf8_requires_encoding?(char), do: char > 0x7F or char <= 0x20 or char == 0x7F

  defp query_char_requires_encoding?(char, special?) do
    c0_control_percent_encode?(char) or char in [0x20, 0x22, 0x23, 0x3C, 0x3E] or
      (special? and char == 0x27)
  end

  defp fragment_char_requires_encoding?(char) do
    c0_control_percent_encode?(char) or char in [0x20, 0x22, 0x3C, 0x3E, 0x60]
  end

  defp path_char_requires_encoding?(char) do
    query_char_requires_encoding?(char, false) or char in [0x3F, 0x5E, 0x60, 0x7B, 0x7D]
  end

  defp c0_control_percent_encode?(char), do: char <= 0x1F or char > 0x7E

  defp userinfo_char?(char)
       when (char >= ?a and char <= ?z) or (char >= ?A and char <= ?Z) or
              (char >= ?0 and char <= ?9) do
    true
  end

  defp userinfo_char?(char)
       when char in [?-, ?., ?_, ?~, ?!, ?$, ?%, ?&, ?', ?(, ?), ?*, ?+, ?,], do: true

  defp userinfo_char?(_char), do: false
end
