defmodule Web.TestBrotliBomb do
  @moduledoc false

  # Makes brotli streams (RFC 7932) whose meta-blocks need much work of the
  # decoder for one byte of output: the reproduction of the audit finding
  # H-1. Each meta-block has approximately 462 bytes:
  #
  #   * MLEN 1, and 256 block types of literals (NBLTYPESL) with a block
  #     count of 1;
  #   * a context mode for each block type;
  #   * 256 prefix codes of literals (NTREESL), thus a context map of
  #     64 * 256 = 16,384 values. The prefix code of the context map has
  #     one symbol: each value has 0 bits. The bit of the inverse
  #     move-to-front transform is set;
  #   * 256 prefix codes of literals with one symbol each, one code of the
  #     insert-and-copy lengths (insert 1, copy 2), and one code of the
  #     distances;
  #   * one command: its codes have 0 bits.
  #
  # Thus one meta-block makes the decoder read 16,384 values, do the
  # inverse move-to-front transform on them, and build 258 prefix codes and
  # the tables of 256 block types.
  #
  # The module also makes stacked brotli streams for stacked `br` codings:
  # see `stack/3`. They are the reproduction of the audit finding L-12.

  import Bitwise

  alias Web.TestBrotliWriter, as: B

  @doc """
  The fields of one meta-block, after the window size. The option
  `:literal` is the byte of the output (`?A` by default), and the option
  `:transform` sets the bit of the inverse move-to-front transform (`true`
  by default).
  """
  def meta_block(options \\ []) do
    literal = Keyword.get(options, :literal, ?A)
    transform = if Keyword.get(options, :transform, true), do: 1, else: 0

    [
      B.header(false, 1),
      # NBLTYPESL, its two prefix codes, and the first block count (1).
      B.count(256),
      code(0, 258),
      code(0, 26),
      {0, 2},
      # NBLTYPESI, NBLTYPESD, NPOSTFIX, and NDIRECT.
      B.count(1),
      B.count(1),
      {0, 2},
      {0, 4},
      List.duplicate({0, 2}, 256),
      # NTREESL, and the context map: no RLEMAX, a prefix code with the
      # symbol 255, and the transform.
      B.count(256),
      {0, 1},
      code(255, 256),
      {transform, 1},
      # NTREESD.
      B.count(1),
      List.duplicate(code(literal, 256), 256),
      code(8, 704),
      code(0, 64)
    ]
  end

  @doc "A stream of `count` meta-blocks: WBITS 16, and the last empty meta-block."
  def stream(count, options \\ []) do
    # One field for the meta-block: the list of fields stays short.
    fields = meta_block(options)
    field = {:binary.decode_unsigned(B.bytes(fields), :little), bits(options)}
    B.bytes([B.window(16), List.duplicate(field, count), B.last_empty()])
  end

  @doc "The number of bits of one meta-block."
  def bits(options \\ []) do
    options |> meta_block() |> List.flatten() |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  # A simple prefix code with one symbol: its code has 0 bits.
  defp code(symbol, size) do
    {fields, _table} = B.simple([symbol], size)
    fields
  end

  @doc "The number of meta-blocks in a stream of `size` bytes, at most."
  def count_for(size, options \\ []), do: max(div(size * 8 - 3, bits(options)), 0)

  @doc """
  Stacked brotli streams: one stream for each value of `wbits` (the window
  bits), from the outer stream. The inner stream gives `data`. Each other
  stream gives the next stream, in meta-blocks with no compression and in
  meta-blocks of zeros.

  The options:

    * `:fill` (`false` by default): each stream after the first starts with
      metadata blocks of 1.5 times the window of the stream before it. The
      decoder of the stream skips them. Thus each decoder but the last
      fills its window, and each stream has approximately 60 bytes more
      than the next stream.
    * `:end` (`true` by default): each stream ends with the last empty
      meta-block. With `false`, no stream ends.
  """
  def stack([first | rest] = wbits, data, options \\ []) do
    fill? = Keyword.get(options, :fill, false)
    last = if Keyword.get(options, :end, true), do: B.last_empty(), else: []
    inner = [B.header(false, byte_size(data), true), :align, {:bytes, data}]

    # From the inner stream: the fields that give each stream.
    fields =
      wbits
      |> Enum.zip(rest)
      |> Enum.reverse()
      |> Enum.reduce(inner, fn {before, wbits}, fields ->
        skip = if fill?, do: max(div(3 * ((1 <<< before) - 16), 2), 2119), else: 0
        wbits |> segments(skip, [fields, last]) |> Enum.map(&encode/1)
      end)

    B.bytes([B.window(first), fields, last])
  end

  # The bytes of a stream, as parts of bytes and of zeros. The metadata
  # blocks have 16 MiB at most each.
  defp segments(wbits, 0, fields), do: [{:bytes, B.bytes([B.window(wbits), fields])}]

  defp segments(wbits, skip, fields) do
    sizes = Enum.map(1..ceil(skip / (1 <<< 24))//1, &min(skip - ((&1 - 1) <<< 24), 1 <<< 24))

    skips =
      sizes
      |> Enum.with_index()
      |> Enum.flat_map(fn {size, index} ->
        window = if index == 0, do: B.window(wbits), else: []
        [{:bytes, B.bytes([window, metadata(size)])}, {:zeros, size}]
      end)

    skips ++ [{:bytes, B.bytes(fields)}]
  end

  # A metadata block of `size` bytes: MSKIPBYTES has the fewest bytes.
  defp metadata(size) do
    count = if size - 1 < 1 <<< 16, do: 2, else: 3
    [{0, 1}, {3, 2}, {0, 1}, {count, 2}, {size - 1, 8 * count}, :align]
  end

  defp encode({:bytes, bytes}),
    do: [B.header(false, byte_size(bytes), true), :align, {:bytes, bytes}]

  # A meta-block of `size` zeros (2,119 at least): one literal 0, and a copy
  # of `size - 1` bytes at the distance 1.
  defp encode({:zeros, size}) do
    {literal, _literals} = B.simple([0], 256)
    {command, commands} = B.simple([399], 704)
    {distance, distances} = B.simple([16], 64)

    [
      [B.header(false, size), B.one_of_each(literal, command, distance)],
      [B.symbol(commands, 399), {size - 1 - 2118, 24}, B.symbol(distances, 16), {0, 1}]
    ]
  end
end
