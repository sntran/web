defmodule Web.Internal.HTML.Characters do
  @moduledoc false
  # Makes the text of a part of an HTML document that the tokenizer found: the
  # character references (sections 13.2.5.77 to 13.2.5.84 of the HTML
  # Standard), U+0000, and the newlines (section 13.2.3.5).
  #
  # `entities.txt` has the table of the named character references of the
  # Standard, one name and its code points on each line.

  @entities Path.join(__DIR__, "entities.txt")
  @external_resource @entities

  @table @entities
         |> File.read!()
         |> String.split("\n", trim: true)
         |> Map.new(fn line ->
           [name | points] = String.split(line, " ")
           {name, points |> Enum.map(&String.to_integer(&1, 16)) |> List.to_string()}
         end)

  # The longest name with no semicolon at its end, such as `&Agrave`.
  @longest_short @table
                 |> Map.keys()
                 |> Enum.reject(&String.ends_with?(&1, ";"))
                 |> Enum.map(&byte_size/1)
                 |> Enum.max()

  @replacement "\u{FFFD}"

  # Numbers of Windows-1252 that the Standard changes.
  @windows %{
    0x80 => 0x20AC,
    0x82 => 0x201A,
    0x83 => 0x0192,
    0x84 => 0x201E,
    0x85 => 0x2026,
    0x86 => 0x2020,
    0x87 => 0x2021,
    0x88 => 0x02C6,
    0x89 => 0x2030,
    0x8A => 0x0160,
    0x8B => 0x2039,
    0x8C => 0x0152,
    0x8E => 0x017D,
    0x91 => 0x2018,
    0x92 => 0x2019,
    0x93 => 0x201C,
    0x94 => 0x201D,
    0x95 => 0x2022,
    0x96 => 0x2013,
    0x97 => 0x2014,
    0x98 => 0x02DC,
    0x99 => 0x2122,
    0x9A => 0x0161,
    0x9B => 0x203A,
    0x9C => 0x0153,
    0x9E => 0x017E,
    0x9F => 0x0178
  }

  defguardp alphanumeric?(c) when c in ?a..?z or c in ?A..?Z or c in ?0..?9

  @doc """
  The text of a part. The kind is the kind of a text token of the tokenizer,
  or `:attribute` for the value of an attribute.

  A part with nothing to change is returned as it is, with no copy.
  """
  @spec text(binary(), :data | :rcdata | :rawtext | :cdata | :attribute) :: String.t()
  def text(part, kind) do
    references = kind in [:data, :rcdata, :attribute]
    null = if kind in [:data, :cdata], do: <<0>>, else: @replacement

    if plain?(part),
      do: part,
      else: part |> text(references, null, kind == :attribute, []) |> IO.iodata_to_binary()
  end

  @doc "The characters of a named character reference, for example `nbsp`, or `nil`."
  @spec entity(String.t()) :: String.t() | nil
  def entity(name), do: Map.get(@table, name <> ";")

  @doc "The name of a tag, of an attribute or of a DOCTYPE, in lower case."
  @spec name(binary()) :: String.t()
  def name(part),
    do: if(lower?(part), do: part, else: part |> String.downcase(:ascii) |> text(:rawtext))

  defguardp plain(c) when c not in [?&, ?\r, 0]

  defp plain?(<<a, b, c, d, rest::binary>>) when plain(a) and plain(b) and plain(c) and plain(d),
    do: plain?(rest)

  defp plain?(<<c, _::binary>>) when c in [?&, ?\r, 0], do: false
  defp plain?(<<_, rest::binary>>), do: plain?(rest)
  defp plain?(<<>>), do: true

  defp lower?(<<c, _::binary>>) when c in ?A..?Z or c == 0, do: false
  defp lower?(<<_, rest::binary>>), do: lower?(rest)
  defp lower?(<<>>), do: true

  # `r` tells if the part has character references, and `a` if it is the value of
  # an attribute.
  defp text(part, r, null, a, acc) do
    size = run(part, r, 0)
    <<same::binary-size(^size), rest::binary>> = part
    acc = [acc | same]

    case rest do
      <<>> ->
        acc

      <<"\r\n", rest::binary>> ->
        text(rest, r, null, a, [acc | "\n"])

      <<?\r, rest::binary>> ->
        text(rest, r, null, a, [acc | "\n"])

      <<0, rest::binary>> ->
        text(rest, r, null, a, [acc | null])

      <<?&, rest::binary>> ->
        {characters, rest} = reference(rest, a)
        text(rest, r, null, a, [acc | characters])
    end
  end

  # The number of the bytes that do not change.
  defp run(<<c, rest::binary>>, r, size) when plain(c) or (c == ?& and not r),
    do: run(rest, r, size + 1)

  defp run(_rest, _r, size), do: size

  # ---- 13.2.5.77 Character reference state ----
  #
  # Returns the characters, and the rest. A "&" that starts no reference is
  # the character "&".

  defp reference(<<?#, x, c, _::binary>> = part, _a)
       when x in [?x, ?X] and (c in ?0..?9 or c in ?a..?f or c in ?A..?F) do
    <<_, _, rest::binary>> = part
    number(rest, 16, 0)
  end

  defp reference(<<?#, c, _::binary>> = part, _a) when c in ?0..?9 do
    <<_, rest::binary>> = part
    number(rest, 10, 0)
  end

  defp reference(<<c, _::binary>> = part, a) when alphanumeric?(c) do
    length = run(part, 0)

    # A name with its semicolon is the longest match, if there is one.
    with <<name::binary-size(^length), ?;, rest::binary>> <- part,
         {:ok, characters} <- Map.fetch(@table, name <> ";") do
      {characters, rest}
    else
      _ -> short(part, min(length, @longest_short), a)
    end
  end

  defp reference(part, _a), do: {"&", part}

  defp run(<<c, rest::binary>>, length) when alphanumeric?(c), do: run(rest, length + 1)
  defp run(_rest, length), do: length

  # ---- 13.2.5.78 Named character reference state ----
  #
  # The names with no semicolon. In an attribute, `&copy=` and `&copyx` are
  # not references: old pages have them in the query of a URL.

  defp short(part, 0, _a), do: {"&", part}

  defp short(part, length, a) do
    <<name::binary-size(^length), rest::binary>> = part

    case @table do
      %{^name => characters} -> if a and more?(rest), do: {"&", part}, else: {characters, rest}
      _ -> short(part, length - 1, a)
    end
  end

  defp more?(<<c, _::binary>>) when c == ?= or alphanumeric?(c), do: true
  defp more?(_rest), do: false

  # ---- 13.2.5.80 to 13.2.5.84: a number ----

  defp number(<<c, rest::binary>>, base, n) when c in ?0..?9, do: digit(rest, base, n, c - ?0)
  defp number(<<c, rest::binary>>, 16, n) when c in ?a..?f, do: digit(rest, 16, n, c - ?a + 10)
  defp number(<<c, rest::binary>>, 16, n) when c in ?A..?F, do: digit(rest, 16, n, c - ?A + 10)
  defp number(<<?;, rest::binary>>, _base, n), do: {character(n), rest}
  defp number(rest, _base, n), do: {character(n), rest}

  # A number that is too large stays too large, and it does not grow: a long
  # row of digits then costs linear time.
  defp digit(rest, base, n, _digit) when n > 0x10FFFF, do: number(rest, base, n)
  defp digit(rest, base, n, digit), do: number(rest, base, n * base + digit)

  defp character(n) when n == 0 or n > 0x10FFFF or n in 0xD800..0xDFFF, do: @replacement
  defp character(n) when is_map_key(@windows, n), do: <<Map.fetch!(@windows, n)::utf8>>
  defp character(n), do: <<n::utf8>>
end
