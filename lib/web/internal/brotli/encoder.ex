defmodule Web.Internal.Brotli.Encoder do
  @moduledoc false

  # An encoder of the brotli format of RFC 7932, in Elixir: Erlang/OTP has no
  # brotli.
  #
  # The encoder keeps the input until it has a block, and makes one
  # meta-block for each block. It finds repeated strings with LZ77: see "The
  # LZ77 parse". One prefix code codes the insert-and-copy lengths, and one
  # the distances. The literals have one prefix code, or a prefix code for
  # each group of contexts: see "The literal contexts". A copy can refer to
  # the earlier blocks in the window. A block that does not compress becomes
  # an uncompressed meta-block.
  #
  # The encoder uses no block switch and one distance context, and NPOSTFIX
  # and NDIRECT are 0. From the static dictionary, it uses the words with 0 to
  # 9 bytes cut at the end.
  #
  # ## The levels
  #
  # A level from 0 to 11 selects how much work the encoder does. The levels
  # have the numbers of the quality of the reference encoder, but not its
  # output: RFC 7932 specifies only the format. A level is
  #
  #   * `window_bits`: the bits of the window (WBITS);
  #   * `table_bits`: the bits of the hash table of the positions;
  #   * `candidates`: the number of the candidates of a search;
  #   * `good`: a search ends at a copy of this length;
  #   * `lazy`: the number of positions that a lazy parse looks ahead;
  #   * `shift`: the shift of the acceleration, see `step/2`;
  #   * `text?`: the contexts of the literals, and the words of the static
  #     dictionary.

  import Bitwise

  alias Web.Internal.Brotli.Decoder
  alias Web.Internal.Brotli.Dictionary

  @compile {:inline, bits: 3, symbol: 3, hash: 2, add: 4, longer?: 5, step: 2, previous: 3}

  @block 65_536

  @levels [
            {18, 15, 1, 16, 0, 4, false},
            {18, 15, 1, 32, 0, 6, false},
            {18, 15, 2, 32, 0, 7, false},
            {18, 16, 4, 32, 1, 8, false},
            {18, 16, 8, 64, 1, 9, true},
            {19, 16, 16, 64, 2, 9, true},
            {20, 16, 24, 96, 3, 10, true},
            {20, 17, 48, 128, 4, 10, true},
            {21, 17, 96, 256, 4, 12, true},
            {22, 17, 192, 512, 4, 16, true},
            {22, 17, 512, 1024, 4, 16, true},
            {22, 17, 2048, 4096, 4, 16, true}
          ]
          |> Enum.map(fn {window_bits, table_bits, candidates, good, lazy, shift, text?} ->
            %{
              window_bits: window_bits,
              table_bits: table_bits,
              candidates: candidates,
              good: good,
              lazy: lazy,
              shift: shift,
              text?: text?
            }
          end)
          |> List.to_tuple()

  # The default level gives a smaller output than gzip at its default level,
  # for each file of the measurements.
  @default_level 5

  # The fixed code of the code length code lengths, section 3.5: the bits,
  # first bit in the least significant position, and the number of bits.
  @code_length_code {{0, 2}, {7, 4}, {3, 3}, {2, 2}, {1, 2}, {15, 4}}
  @code_length_order [1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15]

  # The offset and the number of extra bits of the insert length codes and
  # the copy length codes of section 5.
  @insert_length {{0, 0}, {1, 0}, {2, 0}, {3, 0}, {4, 0}, {5, 0}, {6, 1}, {8, 1}, {10, 2},
                  {14, 2}, {18, 3}, {26, 3}, {34, 4}, {50, 4}, {66, 5}, {98, 5}, {130, 6},
                  {194, 7}, {322, 8}, {578, 9}, {1090, 10}, {2114, 12}, {6210, 14}, {22_594, 24}}

  @copy_length {{2, 0}, {3, 0}, {4, 0}, {5, 0}, {6, 0}, {7, 0}, {8, 0}, {9, 0}, {10, 1}, {12, 1},
                {14, 2}, {18, 2}, {22, 3}, {30, 3}, {38, 4}, {54, 4}, {70, 5}, {102, 5}, {134, 6},
                {198, 7}, {326, 8}, {582, 9}, {1094, 10}, {2118, 24}}

  # The position of the highest bit that is 1 in each byte (0 for 0 and 1).
  @log2 List.to_tuple(for value <- 0..255, do: max(length(Integer.digits(value, 2)) - 1, 0))

  @typedoc "The state of an encoder."
  @type t :: map()

  @doc "A new encoder of a level from 0 to 11."
  @spec new(0..11) :: t()
  def new(level \\ @default_level) do
    %{
      writer: {0, 0, []},
      level: elem(@levels, level),
      # The tables of the search: `nil` before the first block.
      search: nil,
      pending: <<>>,
      buffer: <<>>,
      base: 0,
      ring: {4, 11, 15, 16}
    }
  end

  @doc "Adds input. Returns the output that is ready, which can be empty."
  @spec push(t(), binary()) :: {binary(), t()}
  def push(state, data) do
    %{state | pending: state.pending <> data}
    |> full_blocks()
    |> flush()
  end

  @doc "Ends the stream, and returns the last output."
  @spec finish(t()) :: binary()
  def finish(state) do
    state = start(state, byte_size(state.pending))

    %{writer: {acc, used, out}} =
      case state.pending do
        <<>> -> %{state | writer: bits(state.writer, 0b11, 2)}
        data -> block(%{state | pending: <<>>}, data, true)
      end

    # The bits after the last meta-block are zero, up to the byte boundary.
    IO.iodata_to_binary([out, <<acc::size(div(used + 7, 8) * 8)-little>>])
  end

  # Before the first block: the stream header, which is WBITS of section 9.1
  # for 18 to 24 bits, and the tables of the search. When the first block is
  # also the last one, the encoder knows the size of the stream (`size`, else
  # `nil`), and the tables have the size for it: a small stream uses little
  # memory.
  defp start(%{search: nil, level: level} = state, size) do
    needed = if size, do: log2(size) + 1, else: level.window_bits
    chain_bits = min(level.window_bits, needed)
    table_bits = min(level.table_bits, needed + 1)

    # The hash table has the last position of each hash, and the chain has the
    # position before each position with the same hash.
    search =
      Map.merge(level, %{
        table: :atomics.new(1 <<< table_bits, signed: true),
        chain: :atomics.new(1 <<< chain_bits, signed: true),
        mask: (1 <<< chain_bits) - 1,
        hash_shift: 32 - table_bits,
        window: (1 <<< level.window_bits) - 16
      })

    %{state | search: search, writer: bits(state.writer, 1 ||| (level.window_bits - 17) <<< 1, 4)}
  end

  defp start(state, _size), do: state

  defp full_blocks(%{pending: pending} = state) when byte_size(pending) >= @block do
    data = binary_part(pending, 0, @block)
    rest = binary_part(pending, @block, byte_size(pending) - @block)
    %{state | pending: rest} |> start(nil) |> block(data, false) |> full_blocks()
  end

  defp full_blocks(state), do: state

  # Gives the whole bytes. The bits of the last byte stay in the writer.
  defp flush(%{writer: {acc, used, out}} = state) do
    size = div(used, 8) * 8
    output = IO.iodata_to_binary([out, <<acc::size(size)-little>>])
    {output, %{state | writer: {acc >>> size, used - size, []}}}
  end

  # ---------------------------------------------------------------------------
  # The bit writer
  #
  # A writer is `{acc, used, out}`: `used` bits that are not in the output
  # yet, the first bit in the least significant position, and the output as
  # an iolist. A write has 24 bits at most, thus `acc` stays a small integer.
  # ---------------------------------------------------------------------------

  defp bits({acc, used, out}, value, count) do
    acc = acc ||| value <<< used
    used = used + count

    if used >= 32,
      do: {acc >>> 32, used - 32, [out | <<acc::32-little>>]},
      else: {acc, used, out}
  end

  defp size({_acc, used, out}), do: IO.iodata_length(out) * 8 + used

  # ---------------------------------------------------------------------------
  # The meta-blocks, section 9.2
  # ---------------------------------------------------------------------------

  defp block(state, data, last?) do
    %{base: base, writer: {acc, used, out}, ring: ring} = state
    buffer = state.buffer <> data
    start = byte_size(state.buffer)
    search = Map.put(state.search, :literal, literal_score(data))
    {commands, next} = commands({search, buffer, base, byte_size(buffer)}, start, ring)

    compressed =
      compressed({acc, used, []}, buffer, commands, byte_size(data), last?, state.search.text?)

    raw = raw({acc, used, []}, data, last?)

    # An uncompressed meta-block has no distances: the last distances of the
    # decoder do not change.
    {{acc, used, block_out}, ring} =
      if size(raw) < size(compressed), do: {raw, ring}, else: {compressed, next}

    # The buffer grows to two windows and a block, then it keeps one window:
    # thus the copies of the window cost a constant time for each byte.
    {buffer, base} = trim(buffer, base, state.search.window)
    %{state | writer: {acc, used, [out | block_out]}, ring: ring, buffer: buffer, base: base}
  end

  defp trim(buffer, base, window) when byte_size(buffer) > 2 * window do
    drop = byte_size(buffer) - window
    {:binary.copy(binary_part(buffer, drop, window)), base + drop}
  end

  defp trim(buffer, base, _window), do: {buffer, base}

  # ISLAST, ISLASTEMPTY, MNIBBLES, and MLEN - 1. A block has 64 KiB at
  # most: MLEN has 4 nibbles.
  defp length_header(writer, last?, length) do
    writer = if last?, do: bits(writer, 0b01, 2), else: bits(writer, 0, 1)
    writer |> bits(0, 2) |> bits(length - 1, 16)
  end

  # An uncompressed meta-block is never the last one: the last meta-block is
  # then an empty one.
  defp raw(writer, data, last?) do
    writer = writer |> length_header(false, byte_size(data)) |> bits(1, 1)
    {acc, used, out} = bits(writer, 0, rem(8 - rem(writer |> elem(1), 8), 8))
    writer = {0, 0, [out, <<acc::size(used)-little>>, data]}
    if last?, do: bits(writer, 0b11, 2), else: writer
  end

  defp compressed(writer, buffer, commands, length, last?, contexts?) do
    writer = length_header(writer, last?, length)
    writer = if last?, do: writer, else: bits(writer, 0, 1)
    # NBLTYPESL, NBLTYPESI, and NBLTYPESD are 1, and NPOSTFIX and NDIRECT are
    # 0.
    writer = bits(writer, 0, 9)
    command_counts = :counters.new(704, [])
    distance_counts = :counters.new(64, [])

    for {_start, _insert, _copy, _insert_code, _copy_code, code, distance} <- commands do
      :counters.add(command_counts, code + 1, 1)
      if distance, do: :counters.add(distance_counts, elem(distance, 0) + 1, 1)
    end

    {writer, literals} = literal_codes(writer, buffer, commands, contexts?)
    {writer, codes} = prefix_code(writer, counts(command_counts, 704), 704)
    {writer, distances} = prefix_code(writer, counts(distance_counts, 64), 64)
    write_commands(commands, buffer, writer, {literals, codes, distances})
  end

  # ---------------------------------------------------------------------------
  # The literal contexts, section 7
  #
  # In the context mode UTF8 of section 7.1, the context ID of a literal comes
  # from the two bytes before it. The encoder uses only the class of the last
  # byte, which is the upper 4 of the 6 bits: for example, the space, the
  # digits, and the lower case vowels are classes. The classes with almost the
  # same literals share a prefix code, because each code has its header: see
  # `join/1`.
  # ---------------------------------------------------------------------------

  # The class of each byte.
  @classes Decoder.__tables__()
           |> elem(0)
           |> :binary.bin_to_list()
           |> Enum.map(&(&1 >>> 2))
           |> List.to_tuple()

  # The context mode, NTREESL, the context map, NTREESD, and the prefix codes
  # of the literals. Gives the table of the code, or `{:contexts, tables}` with
  # the table for each value of the last byte.
  defp literal_codes(writer, buffer, commands, false) do
    counters = :counters.new(256, [])

    for {start, insert, _copy, _insert_code, _copy_code, _code, _distance} <- commands,
        do: count_bytes(binary_part(buffer, start, insert), counters)

    writer |> bits(0, 4) |> prefix_code(counts(counters, 256), 256)
  end

  defp literal_codes(writer, buffer, commands, true) do
    counters = :counters.new(16 * 256, [])

    for {start, insert, _copy, _insert_code, _copy_code, _code, _distance} <- commands do
      count_classes(binary_part(buffer, start, insert), last_byte(buffer, start), counters)
    end

    clusters =
      for class <- 0..15,
          counts = for(byte <- 1..256, do: :counters.get(counters, class * 256 + byte)),
          cost = cost(counts),
          cost > 0,
          do: {cost, counts, [class]}

    case join(clusters) do
      [] ->
        writer |> bits(0, 4) |> prefix_code([], 256)

      [{_cost, counts, _classes}] ->
        writer |> bits(0, 4) |> prefix_code(counts, 256)

      clusters ->
        write_clusters(writer, clusters)
    end
  end

  defp write_clusters(writer, clusters) do
    size = length(clusters)

    trees =
      for {{_cost, _counts, classes}, tree} <- Enum.with_index(clusters),
          class <- classes,
          into: %{},
          do: {class, tree}

    # A class with no literal has the first code.
    map = for id <- 0..63, do: Map.get(trees, id >>> 2, 0)
    writer = writer |> bits(2, 2) |> tree_count(size) |> context_map(map, size) |> bits(0, 1)

    {tables, writer} =
      Enum.map_reduce(clusters, writer, fn {_cost, counts, _classes}, writer ->
        {writer, table} = prefix_code(writer, counts, 256)
        {table, writer}
      end)

    tables = List.to_tuple(tables)
    by_byte = for byte <- 0..255, do: elem(tables, Map.get(trees, elem(@classes, byte), 0))
    {writer, {:contexts, List.to_tuple(by_byte)}}
  end

  # The byte before a position. It is 0 at the start of the stream.
  defp last_byte(_buffer, 0), do: 0
  defp last_byte(buffer, start), do: :binary.at(buffer, start - 1)

  # NTREESL from 2 to 16: the code of section 9.2.
  defp tree_count(writer, count) do
    bits = log2(count - 1)
    writer |> bits(1, 1) |> bits(bits, 3) |> bits(count - 1 - (1 <<< bits), bits)
  end

  # The context map of section 7.3, with no run-length code (RLEMAX) and no
  # move-to-front transform (IMTF).
  defp context_map(writer, map, size) do
    frequencies = Enum.frequencies(map)
    counts = for tree <- 0..(size - 1), do: Map.get(frequencies, tree, 0)
    {writer, table} = writer |> bits(0, 1) |> prefix_code(counts, size)
    map |> Enum.reduce(writer, &symbol(&2, table, &1)) |> bits(0, 1)
  end

  # Joins the two clusters that save the most bits, until no pair saves bits.
  defp join(clusters), do: join(clusters, pairs(clusters))

  defp join(clusters, []), do: clusters

  defp join(clusters, pairs) do
    {saved, a, b, joined} = Enum.max_by(pairs, &elem(&1, 0))

    if saved > 0 do
      rest = clusters -- [a, b]
      pairs = for {_, c, d, _} = pair <- pairs, c not in [a, b], d not in [a, b], do: pair
      join([joined | rest], for(cluster <- rest, do: pair(joined, cluster)) ++ pairs)
    else
      clusters
    end
  end

  defp pairs([]), do: []
  defp pairs([a | rest]), do: for(b <- rest, do: pair(a, b)) ++ pairs(rest)

  defp pair({cost_a, counts_a, classes_a} = a, {cost_b, counts_b, classes_b} = b) do
    counts = add_counts(counts_a, counts_b)
    cost = cost(counts)
    {cost_a + cost_b - cost, a, b, {cost, counts, classes_a ++ classes_b}}
  end

  defp add_counts([a | as], [b | bs]), do: [a + b | add_counts(as, bs)]
  defp add_counts([], []), do: []

  # The bits of the literals with a good prefix code, and approximately of the
  # header of the code.
  defp cost(counts), do: cost(counts, 0, 0, 0.0)
  defp cost([], 0, _symbols, _sum), do: 0.0
  defp cost([], total, symbols, sum), do: total * :math.log2(total) - sum + 60 + 6 * symbols
  defp cost([0 | counts], total, symbols, sum), do: cost(counts, total, symbols, sum)

  defp cost([count | counts], total, symbols, sum),
    do: cost(counts, total + count, symbols + 1, sum + count * :math.log2(count))

  defp count_classes(<<byte, rest::binary>>, last, counters) do
    :counters.add(counters, elem(@classes, last) * 256 + byte + 1, 1)
    count_classes(rest, byte, counters)
  end

  defp count_classes(<<>>, _last, _counters), do: :ok

  defp count_bytes(<<byte, rest::binary>>, counters) do
    :counters.add(counters, byte + 1, 1)
    count_bytes(rest, counters)
  end

  defp count_bytes(<<>>, _counters), do: :ok

  defp counts(counters, size), do: for(index <- 1..size, do: :counters.get(counters, index))

  defp write_commands([], _buffer, writer, _tables), do: writer

  defp write_commands([command | rest], buffer, writer, tables) do
    {start, insert, copy, insert_code, copy_code, code, distance} = command
    {literals, codes, distances} = tables
    {insert_offset, insert_bits} = elem(@insert_length, insert_code)
    {copy_offset, copy_bits} = elem(@copy_length, copy_code)

    writer =
      writer
      |> symbol(codes, code)
      |> bits(insert - insert_offset, insert_bits)
      |> bits(copy - copy_offset, copy_bits)

    literal_bytes = binary_part(buffer, start, insert)

    writer =
      case literals do
        {:contexts, tables} ->
          write_literals(literal_bytes, last_byte(buffer, start), writer, tables)

        table ->
          write_literals(literal_bytes, writer, table)
      end

    writer =
      case distance do
        {symbol, count, extra} -> writer |> symbol(distances, symbol) |> bits(extra, count)
        nil -> writer
      end

    write_commands(rest, buffer, writer, tables)
  end

  defp write_literals(<<byte, rest::binary>>, writer, literals),
    do: write_literals(rest, symbol(writer, literals, byte), literals)

  defp write_literals(<<>>, writer, _literals), do: writer

  defp write_literals(<<byte, rest::binary>>, last, writer, tables),
    do: write_literals(rest, byte, symbol(writer, elem(tables, last), byte), tables)

  defp write_literals(<<>>, _last, writer, _tables), do: writer

  defp symbol(writer, table, value) do
    {code, length} = elem(table, value)
    bits(writer, code, length)
  end

  # ---------------------------------------------------------------------------
  # The LZ77 parse
  #
  # A hash of 4 bytes gives the last position with the same hash, and the
  # chain gives the positions before it. A search looks at some of these
  # candidates, and at the last distance. The score of a copy is an estimate
  # of the bits that it saves, 30 for each bit: the bits of its literals minus
  # the bits of its distance. The weights are the weights of the reference
  # encoder, but the score of a literal comes from the data: see
  # `literal_score/1`. A lazy parse looks for a better copy at the next
  # position before it takes a copy.
  #
  # A position in the tables is a position in the stream, plus 1: 0 is no
  # position. The position in the buffer is the position in the stream minus
  # `base`.
  # ---------------------------------------------------------------------------

  # A copy with a score of `@least_score` or less does not save bits.
  @least_score 100
  @no_copy {0, 0, @least_score}
  # The next position must have a score that is this much larger: it costs a
  # literal more.
  @lazy_score 175

  # The score of a literal of a block, from the entropy of its bytes. For
  # text, it is the score of the reference encoder. The literals of data with
  # few different bytes, for example digits, have few bits: a short copy with a
  # large distance does not save bits there.
  defp literal_score(data) do
    counters = :counters.new(256, [])
    count_bytes(data, counters)
    bits = cost(counts(counters, 256)) / byte_size(data)
    round(min(max(24 * bits, 20), 135))
  end

  # Returns the commands of the block from `start` to the end of the buffer in
  # their sequence, and the last distances after them. A command is `{start,
  # insert, copy, insert_code, copy_code, code, distance}`: the position of its
  # literals in the buffer, the insert length, the copy length, their codes,
  # the insert-and-copy length code, and the distance code with its extra bits
  # (`nil` for the last distance that the code gives).
  defp commands(context, start, ring), do: parse(start, start, ring, [], context)

  defp parse(position, start, ring, acc, {_search, _buffer, _base, stop} = context)
       when position + 4 <= stop do
    case find(position, ring, context) do
      nil ->
        parse(position + step(position - start, context), start, ring, acc, context)

      copy ->
        {position, copy, added} = lazy(position, copy, ring, context, lazy(context))
        next = position + elem(copy, 0)
        add_positions(added, next, context)
        {command, ring} = command(start, position - start, copy, ring)
        parse(next, next, ring, [command | acc], context)
    end
  end

  # The literals at the end of the block: the meta-block ends after them,
  # thus the copy length is not used.
  defp parse(_position, start, ring, acc, {_search, _buffer, _base, stop}) do
    acc =
      if start < stop do
        insert = stop - start
        insert_code = insert_code(insert)
        [{start, insert, 2, insert_code, 0, code(insert_code, 0, insert_code < 8), nil} | acc]
      else
        acc
      end

    {Enum.reverse(acc), ring}
  end

  # The acceleration: data with no copy for long probably does not compress,
  # and the parse then looks at fewer positions.
  defp step(literals, {%{shift: shift}, _buffer, _base, _stop}), do: 1 + (literals >>> shift)

  defp lazy({%{lazy: lazy}, _buffer, _base, _stop}), do: lazy

  # Returns the position and the copy to take, and the first position that is
  # not in the hash table.
  defp lazy(position, {_length, _distance, score} = copy, ring, context, lazy)
       when lazy > 0 and position + 5 <= elem(context, 3) do
    case find(position + 1, ring, context) do
      {_, _, next_score} = next when next_score >= score + @lazy_score ->
        lazy(position + 1, next, ring, context, lazy - 1)

      _not_better ->
        {position, copy, position + 2}
    end
  end

  defp lazy(position, copy, _ring, _context, _lazy), do: {position, copy, position + 1}

  # Adds a position to the hash table, and finds the best copy there:
  # `{length, distance, score}`, or `nil`.
  defp find(position, ring, {search, buffer, base, _stop} = context) do
    <<_skip::binary-size(^position), key::32-little, _rest::binary>> = buffer
    candidate = add(key, position, search, base)
    best = last_distance(position, ring, context)

    case candidates(candidate, position, search.candidates, best, context) do
      @no_copy when search.text? -> word(position, key, context)
      @no_copy -> nil
      best -> best
    end
  end

  # The best word of the static dictionary, for a position with no copy:
  # `{length, {distance, word_length}, score}`, or `nil`. The words come after
  # the largest distance of a copy: see section 8. The command has the length
  # of the word before its transform.
  defp word(position, key, {search, buffer, base, stop}) do
    largest = min(base + position, search.window)

    words =
      for {length, word_length, word_id} <- Dictionary.matches(buffer, position, stop, key),
          distance = largest + 1 + word_id,
          score = search.literal * length - 30 * log2(distance),
          score > @least_score,
          do: {length, {distance, word_length}, score}

    Enum.max_by(words, &elem(&1, 2), fn -> nil end)
  end

  # Returns the position before it with the same hash.
  defp add(key, position, search, base) do
    absolute = base + position + 1
    previous = :atomics.exchange(search.table, hash(key, search.hash_shift), absolute)
    :atomics.put(search.chain, (absolute &&& search.mask) + 1, previous)
    previous - 1 - base
  end

  # A copy with the last distance is good: the distance has almost no bits.
  defp last_distance(position, {distance, _b, _c, _d}, {search, buffer, _base, stop}) do
    candidate = position - distance

    if candidate >= 0 and distance <= search.window and
         longer?(buffer, candidate, position, 0, stop) do
      length = common(buffer, candidate, position, stop)
      score = search.literal * length + 15
      if length >= 3 and score > @least_score, do: {length, distance, score}, else: @no_copy
    else
      @no_copy
    end
  end

  # The candidates of the chain, from the nearest one.
  defp candidates(candidate, position, count, {length, _, _} = best, context) do
    {search, buffer, base, stop} = context
    distance = position - candidate

    if candidate < 0 or distance > search.window or length >= search.good do
      best
    else
      best =
        if longer?(buffer, candidate, position, length, stop),
          do: better(common(buffer, candidate, position, stop), distance, search.literal, best),
          else: best

      if count == 1,
        do: best,
        else: candidates(previous(candidate, search, base), position, count - 1, best, context)
    end
  end

  defp better(length, distance, literal, {_length, _distance, score} = best) do
    new = literal * length - 30 * log2(distance)
    if length >= 4 and new > score, do: {length, distance, new}, else: best
  end

  # The entry of a position stays until the position one window later: a
  # candidate is in the window, thus its entry is correct.
  defp previous(candidate, search, base),
    do: :atomics.get(search.chain, (base + candidate + 1 &&& search.mask) + 1) - 1 - base

  # A copy that is longer than `length` has the byte of the position at
  # `length`.
  defp longer?(buffer, candidate, position, length, stop) do
    position + length < stop and
      :binary.at(buffer, candidate + length) == :binary.at(buffer, position + length)
  end

  defp common(buffer, candidate, position, stop) do
    size = stop - position

    :binary.longest_common_prefix([
      binary_part(buffer, candidate, size),
      binary_part(buffer, position, size)
    ])
  end

  # The positions in a copy. The levels with one candidate add some positions
  # only.
  defp add_positions(position, next, {search, buffer, base, stop}) do
    last = min(next, stop - 3)
    last = if search.candidates > 2, do: last, else: min(last, position + 16)
    add_positions(position, last, buffer, search, base)
  end

  defp add_positions(position, last, buffer, search, base) when position < last do
    <<_skip::binary-size(^position), key::32-little, _rest::binary>> = buffer
    add(key, position, search, base)
    add_positions(position + 1, last, buffer, search, base)
  end

  defp add_positions(_position, _last, _buffer, _search, _base), do: :ok

  # The slot of 4 bytes in the hash table: a multiplicative hash. The
  # product has less than 59 bits, thus it stays a small integer.
  defp hash(key, shift), do: ((key * 0x2F0_A3C5 &&& 0xFFFF_FFFF) >>> shift) + 1

  # The insert-and-copy length codes 0 to 127 use the last distance with no
  # distance code. The distance code 0 is also the last distance. A different
  # distance goes into the ring buffer of the decoder.
  # The distance of a word of the static dictionary does not go there.
  defp command(start, insert, {_length, {distance, word_length}, _score}, ring) do
    {command, _ring} = command(start, insert, word_length, distance, ring)
    {command, ring}
  end

  defp command(start, insert, {length, distance, _score}, ring),
    do: command(start, insert, length, distance, ring)

  defp command(start, insert, copy, distance, {last, b, c, _d} = ring) do
    insert_code = insert_code(insert)
    copy_code = copy_code(copy)

    cond do
      distance == last and insert_code < 8 and copy_code < 16 ->
        {{start, insert, copy, insert_code, copy_code, code(insert_code, copy_code, true), nil},
         ring}

      distance == last ->
        {{start, insert, copy, insert_code, copy_code, code(insert_code, copy_code, false),
          {0, 0, 0}}, ring}

      true ->
        {{start, insert, copy, insert_code, copy_code, code(insert_code, copy_code, false),
          distance_code(distance, ring)}, {distance, last, b, c}}
    end
  end

  # The insert-and-copy length code of section 5.
  defp code(insert_code, copy_code, true) do
    if(copy_code < 8, do: 0, else: 64) + ((insert_code &&& 7) <<< 3) + (copy_code &&& 7)
  end

  # The first code of each cell, for the insert length codes 0-7, 8-15,
  # and 16-23, and the copy length codes 0-7, 8-15, and 16-23.
  defp code(insert_code, copy_code, false) do
    cell =
      elem(
        {128, 192, 384, 256, 320, 512, 448, 576, 640},
        3 * (insert_code >>> 3) + (copy_code >>> 3)
      )

    cell + ((insert_code &&& 7) <<< 3) + (copy_code &&& 7)
  end

  @doc false
  def __insert_code__(length), do: insert_code(length)
  @doc false
  def __copy_code__(length), do: copy_code(length)

  defp insert_code(length) when length < 6, do: length

  defp insert_code(length) when length < 130 do
    bits = log2(length - 2) - 1
    (bits <<< 1) + ((length - 2) >>> bits) + 2
  end

  defp insert_code(length) when length < 2114, do: log2(length - 66) + 10
  defp insert_code(length) when length < 6210, do: 21
  defp insert_code(length) when length < 22_594, do: 22
  defp insert_code(_length), do: 23

  defp copy_code(length) when length < 10, do: length - 2

  defp copy_code(length) when length < 134 do
    bits = log2(length - 6) - 1
    (bits <<< 1) + ((length - 6) >>> bits) + 4
  end

  defp copy_code(length) when length < 2118, do: log2(length - 70) + 12
  defp copy_code(_length), do: 23

  # The distance codes 1 to 15 of section 4: the last distances, and the
  # distances near the last two.
  defp distance_code(distance, {_a, distance, _c, _d}), do: {1, 0, 0}
  defp distance_code(distance, {_a, _b, distance, _d}), do: {2, 0, 0}
  defp distance_code(distance, {_a, _b, _c, distance}), do: {3, 0, 0}

  defp distance_code(distance, {a, _b, _c, _d}) when abs(distance - a) <= 3,
    do: near(distance - a, 4)

  defp distance_code(distance, {_a, b, _c, _d}) when abs(distance - b) <= 3,
    do: near(distance - b, 10)

  defp distance_code(distance, _ring), do: distance_code(distance)

  # The sequence of the codes: -1, +1, -2, +2, -3, +3.
  defp near(difference, first) when difference < 0, do: {first - 2 * difference - 2, 0, 0}
  defp near(difference, first), do: {first + 2 * difference - 1, 0, 0}

  # The distance code of section 4 with NPOSTFIX = 0 and NDIRECT = 0, and
  # its extra bits: `{code, bits, extra}`.
  defp distance_code(distance) do
    value = distance + 3
    bits = log2(value) - 1
    top = value >>> bits
    {16 + 2 * (bits - 1) + top - 2, bits, value - (top <<< bits)}
  end

  # The position of the highest bit that is 1.
  defp log2(value) when value < 256, do: elem(@log2, value)
  defp log2(value), do: 8 + log2(value >>> 8)

  # ---------------------------------------------------------------------------
  # The prefix codes, section 3
  # ---------------------------------------------------------------------------

  # Writes the prefix code for the counts of an alphabet of `size` symbols.
  # Returns the writer and a table of `{bits, length}` for each symbol.
  defp prefix_code(writer, counts, size) do
    used = for {count, symbol} <- Enum.with_index(counts), count > 0, do: {symbol, count}

    case used do
      [] -> simple_code(writer, [{0, 0}], size)
      [{symbol, _count}] -> simple_code(writer, [{symbol, 0}], size)
      used when length(used) <= 4 -> simple_code(writer, lengths(used, 15), size)
      used -> complex_code(writer, lengths(used, 15), size)
    end
  end

  # A simple prefix code of section 3.4: the symbols in the sequence of
  # their lengths.
  defp simple_code(writer, lengths, size) do
    lengths = Enum.sort_by(lengths, fn {symbol, length} -> {length, symbol} end)
    alphabet_bits = log2(size - 1) + 1
    writer = writer |> bits(1, 2) |> bits(length(lengths) - 1, 2)

    writer =
      Enum.reduce(lengths, writer, fn {symbol, _length}, w -> bits(w, symbol, alphabet_bits) end)

    writer =
      case Enum.map(lengths, &elem(&1, 1)) do
        [2, 2, 2, 2] -> bits(writer, 0, 1)
        [1, 2, 3, 3] -> bits(writer, 1, 1)
        _other -> writer
      end

    {writer, table(lengths, size)}
  end

  # A complex prefix code of section 3.5: the code lengths, coded with
  # the code length code and with runs (the method of the reference
  # encoder).
  defp complex_code(writer, lengths, size) do
    by_symbol = Map.new(lengths)
    last = lengths |> Enum.map(&elem(&1, 0)) |> Enum.max()
    sequence = rle(for(symbol <- 0..last, do: Map.get(by_symbol, symbol, 0)))

    {code_lengths, code_table} =
      case Enum.frequencies_by(sequence, &elem(&1, 0)) |> Enum.to_list() do
        [{symbol, _count}] -> {%{symbol => 1}, table([{symbol, 0}], 18)}
        counts -> counts |> lengths(5) |> then(&{Map.new(&1), table(&1, 18)})
      end

    writer
    |> code_length_lengths(code_lengths)
    |> code_length_symbols(sequence, code_table)
    |> then(&{&1, table(lengths, size)})
  end

  # HSKIP and the code lengths of the code length code, in the sequence of
  # section 3.5. The decoder reads up to the last length that is not zero,
  # or all the lengths for a code with one symbol.
  defp code_length_lengths(writer, code_lengths) do
    order = Enum.map(@code_length_order, &Map.get(code_lengths, &1, 0))

    skip =
      case order do
        [0, 0, 0 | _rest] -> 3
        [0, 0 | _rest] -> 2
        _other -> 0
      end

    written = Enum.drop(order, skip)

    written =
      if map_size(code_lengths) == 1,
        do: written,
        else: written |> Enum.reverse() |> Enum.drop_while(&(&1 == 0)) |> Enum.reverse()

    Enum.reduce(written, bits(writer, skip, 2), fn length, writer ->
      {code, count} = elem(@code_length_code, length)
      bits(writer, code, count)
    end)
  end

  defp code_length_symbols(writer, sequence, code_table) do
    Enum.reduce(sequence, writer, fn {code, extra}, writer ->
      writer = symbol(writer, code_table, code)

      case code do
        16 -> bits(writer, extra, 2)
        17 -> bits(writer, extra, 3)
        _length -> writer
      end
    end)
  end

  # The code length symbols for the code lengths: `{symbol, extra}`. A run
  # of zeros uses the symbol 17, and a run of the previous length uses 16.
  defp rle(lengths) do
    lengths
    |> Enum.chunk_by(& &1)
    |> Enum.map_reduce(8, fn [value | _rest] = run, previous ->
      if value == 0,
        do: {zeros(length(run)), previous},
        else: {repeats(previous, value, length(run)), value}
    end)
    |> elem(0)
    |> Enum.concat()
  end

  defp zeros(count) when count < 3, do: List.duplicate({0, 0}, count)
  defp zeros(count), do: for(digit <- digits(count - 3, 3, []), do: {17, digit})

  defp repeats(previous, value, count) when previous != value,
    do: [{value, 0} | repeats(value, value, count - 1)]

  defp repeats(_previous, value, count) when count < 3, do: List.duplicate({value, 0}, count)

  defp repeats(_previous, _value, count),
    do: for(digit <- digits(count - 3, 2, []), do: {16, digit})

  # The extra bits of a chain of repeat codes: the decoder multiplies the
  # count of the code before by 4 (or 8) for each code that follows.
  defp digits(value, bits, acc) do
    acc = [value &&& (1 <<< bits) - 1 | acc]

    case value >>> bits do
      0 -> acc
      next -> digits(next - 1, bits, acc)
    end
  end

  # The canonical codes of section 3.2, with the first bit of each code in
  # the least significant position.
  defp table(lengths, size) do
    codes =
      lengths
      |> Enum.sort_by(fn {symbol, length} -> {length, symbol} end)
      |> Enum.map_reduce({0, 0}, fn {symbol, length}, {code, previous} ->
        code = code <<< (length - previous)
        {{symbol, {reverse(code, length, 0), length}}, {code + 1, length}}
      end)
      |> elem(0)
      |> Map.new()

    List.to_tuple(for symbol <- 0..(size - 1), do: Map.get(codes, symbol, {0, 0}))
  end

  defp reverse(_code, 0, acc), do: acc
  defp reverse(code, length, acc), do: reverse(code >>> 1, length - 1, acc <<< 1 ||| (code &&& 1))

  @doc false
  # For a test of the lengths of a prefix code.
  def __lengths__(counts, limit), do: lengths(counts, limit)

  # The lengths of a prefix code with at most `limit` bits, for the counts
  # of two or more symbols. The method of the reference encoder: when the
  # tree is too deep, the smallest counts become larger, and the tree is
  # made again.
  defp lengths(counts, limit, minimum \\ 1) do
    leaves =
      counts
      |> Enum.map(fn {symbol, count} -> {max(count, minimum), {:leaf, symbol}} end)
      |> Enum.sort()

    depths = depths(huffman(leaves, :queue.new(), length(leaves)), 0, [])

    if Enum.any?(depths, fn {_symbol, depth} -> depth > limit end),
      do: lengths(counts, limit, minimum * 2),
      else: depths
  end

  # The two-queue method: the leaves in the sequence of their counts, and
  # the new nodes in the sequence in which they come.
  # The last node is the root: the leaves are two or more.
  defp huffman([], nodes, 1), do: nodes |> :queue.head() |> elem(1)

  defp huffman(leaves, nodes, count) do
    {{first, a}, leaves, nodes} = smallest(leaves, nodes)
    {{second, b}, leaves, nodes} = smallest(leaves, nodes)
    huffman(leaves, :queue.in({first + second, {:node, a, b}}, nodes), count - 1)
  end

  defp smallest([{count, _tree} = leaf | leaves] = all, nodes) do
    case :queue.peek(nodes) do
      {:value, {node_count, _tree} = node} when node_count < count ->
        {node, all, :queue.drop(nodes)}

      _other ->
        {leaf, leaves, nodes}
    end
  end

  defp smallest([], nodes), do: {:queue.head(nodes), [], :queue.drop(nodes)}

  defp depths({:leaf, symbol}, depth, acc), do: [{symbol, depth} | acc]

  defp depths({:node, a, b}, depth, acc),
    do: depths(a, depth + 1, depths(b, depth + 1, acc))
end
