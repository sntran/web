defmodule Web.URL.IDNA do
  @moduledoc false

  # The properties of a code point for the "domain to ASCII" operation of the
  # URL Standard: the status and the mapping of Unicode Technical Standard
  # #46, the bidirectional class, the type of joining, and the combining
  # marks. `Web.URL.Punycode` uses this module.
  #
  # The data comes from `idna.txt`, which this module reads when it compiles.
  # The code points are in runs of one class. The table is one binary, with
  # an entry of 6 bytes for each run: a lookup is a binary search with 12
  # steps. The targets of the mapped code points are one binary in UTF-8, and
  # a second binary has the place of each target. Thus the tables have less
  # than 60 KB.

  import Bitwise

  @data_file Path.join(__DIR__, "idna.txt")
  @external_resource @data_file

  runs =
    @data_file
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> Enum.map(fn line ->
      [start, status | rest] = String.split(line, " ")
      {String.to_integer(start, 16), status, rest}
    end)

  # The status, the bidirectional class, the type of joining, and the kind of
  # mark of each class.
  classes =
    runs
    |> Enum.map(fn
      {_start, "V", [bidi, joining, mark]} ->
        {:valid, String.to_atom(bidi), String.to_atom(joining), mark}

      {_start, "M", _targets} ->
        {:mapped, nil, :U, "-"}

      {_start, "I", []} ->
        {:ignored, nil, :U, "-"}

      {_start, "X", []} ->
        {:disallowed, nil, :U, "-"}
    end)

  numbers = classes |> Enum.uniq() |> Enum.with_index() |> Map.new()
  @classes classes |> Enum.uniq() |> List.to_tuple()

  # The entries: the first code point of the run (24 bits), the number of its
  # class (8 bits), and the number of its first target (16 bits).
  {entries, targets} =
    runs
    |> Enum.zip(classes)
    |> Enum.map_reduce({0, []}, fn {{start, status, rest}, class}, {count, targets} ->
      entry = <<start::24, Map.fetch!(numbers, class)::8, count::16>>
      rest = if status == "M", do: rest, else: []
      {entry, {count + length(rest), Enum.reverse(rest, targets)}}
    end)

  @runs IO.iodata_to_binary(entries)
  @last length(entries) - 1

  # The place of a target is its first byte, and the next place is its end.
  {places, texts} =
    targets
    |> elem(1)
    |> Enum.reverse()
    |> Enum.map_reduce("", fn target, texts ->
      text =
        for hex <- String.split(target, "+"), into: "", do: <<String.to_integer(hex, 16)::utf8>>

      {<<byte_size(texts)::16>>, texts <> text}
    end)

  @texts texts
  @places IO.iodata_to_binary([places, <<byte_size(texts)::16>>])

  @type status :: :valid | {:mapped, [non_neg_integer()]} | :ignored | :disallowed

  @doc "The status of a code point: see UTS #46, section 5."
  @spec status(non_neg_integer()) :: status()
  def status(code_point) do
    {start, class, target} = run(code_point)

    case elem(@classes, class) do
      {:mapped, _bidi, _joining, _mark} -> {:mapped, target(target + code_point - start)}
      {status, _bidi, _joining, _mark} -> status
    end
  end

  @doc "The bidirectional class of a valid code point."
  @spec bidi_class(non_neg_integer()) :: atom()
  def bidi_class(code_point), do: code_point |> class() |> elem(1)

  @doc """
  The type of joining: `:L`, `:R`, `:D`, `:T`, or `:U`. The type `:C` is
  `:U`.
  """
  @spec joining_type(non_neg_integer()) :: :L | :R | :D | :T | :U
  def joining_type(code_point), do: code_point |> class() |> elem(2)

  @doc "`true` for a combining mark: the general category Mn, Mc, or Me."
  @spec mark?(non_neg_integer()) :: boolean()
  def mark?(code_point), do: code_point |> class() |> elem(3) != "-"

  @doc "`true` for a virama: the canonical combining class 9."
  @spec virama?(non_neg_integer()) :: boolean()
  def virama?(code_point), do: code_point |> class() |> elem(3) == "V"

  defp class(code_point) do
    {_start, class, _target} = run(code_point)
    elem(@classes, class)
  end

  defp run(code_point), do: search(code_point, 0, @last)

  # The last run that starts at the code point or before it. The first run
  # starts at 0.
  defp search(_code_point, low, low) do
    <<start::24, class::8, target::16>> = binary_part(@runs, low * 6, 6)
    {start, class, target}
  end

  defp search(code_point, low, high) do
    middle = (low + high + 1) >>> 1
    <<start::24>> = binary_part(@runs, middle * 6, 3)

    if code_point < start,
      do: search(code_point, low, middle - 1),
      else: search(code_point, middle, high)
  end

  defp target(number) do
    <<start::16, stop::16>> = binary_part(@places, number * 2, 4)
    @texts |> binary_part(start, stop - start) |> String.to_charlist()
  end
end
