defmodule Web.Internal.ContentDecoderTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Web.Internal.Brotli.Encoder, as: Brotli
  alias Web.Internal.ContentDecoder, as: Decoder
  alias Web.Internal.ContentDecoder.Error
  alias Web.TestBrotliBomb, as: Bomb
  alias Web.TestBrotliWriter, as: B

  @codings ["gzip", "x-gzip", "deflate", "raw deflate", "br", "zstd", "deflate, gzip", "gzip, br"]

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp encode("gzip", data), do: :zlib.gzip(data)
  defp encode("x-gzip", data), do: :zlib.gzip(data)
  defp encode("deflate", data), do: :zlib.compress(data)
  defp encode("raw deflate", data), do: :zlib.zip(data)
  defp encode("br", data), do: brotli(data)
  defp encode("zstd", data), do: Web.TestZstd.compress(data)
  defp encode("deflate, gzip", data), do: data |> :zlib.compress() |> :zlib.gzip()
  defp encode("gzip, br", data), do: data |> :zlib.gzip() |> brotli()

  defp brotli(data) do
    {first, encoder} = Brotli.push(Brotli.new(), data)
    first <> Brotli.finish(encoder)
  end

  defp header("raw deflate"), do: "deflate"
  defp header(coding), do: coding

  defp decoder(coding), do: Decoder.new([{"content-encoding", header(coding)}])

  # Decodes the chunks, and returns the output.
  defp decode(stages, chunks) do
    stages |> pieces(chunks) |> IO.iodata_to_binary()
  end

  # Gives each chunk, and takes the pieces after each chunk.
  defp pieces(stages, chunks) do
    {pieces, stages} =
      Enum.reduce(chunks, {[], stages}, fn chunk, {pieces, stages} ->
        {:more, pieces, stages} = drain(Decoder.push(stages, chunk), pieces)
        {pieces, stages}
      end)

    {:done, pieces, _stages} = drain(Decoder.finish(stages), pieces)
    Enum.reverse(pieces)
  end

  defp drain(stages, pieces) do
    case Decoder.pull(stages) do
      {:piece, piece, stages} -> drain(stages, [piece | pieces])
      {:yield, stages} -> drain(stages, pieces)
      {status, stages} -> {status, pieces, stages}
    end
  end

  defp split(binary, sizes) do
    Enum.reduce(sizes, {[], binary}, fn
      _size, {chunks, <<>>} ->
        {chunks, <<>>}

      size, {chunks, rest} ->
        size = min(size, byte_size(rest))
        <<chunk::binary-size(^size), rest::binary>> = rest
        {[chunk | chunks], rest}
    end)
    |> then(fn {chunks, rest} -> Enum.reverse([rest | chunks]) end)
  end

  defp decode_error(coding, encoded) do
    assert_raise Error, fn -> decode(decoder(coding), [encoded]) end
  end

  # ---------------------------------------------------------------------------
  # The codings
  # ---------------------------------------------------------------------------

  describe "new/1" do
    test "knows gzip, x-gzip, deflate, br, and zstd" do
      for coding <- ["gzip", "x-gzip", "deflate", "br", "zstd", "deflate, gzip"] do
        assert [_stage | _rest] = decoder(coding)
      end
    end

    test "gives no decoder for no coding, for identity, and for a coding that it does not know" do
      assert Decoder.new([{"content-type", "text/plain"}]) == nil
      assert Decoder.new([{"content-encoding", "identity"}]) == nil
      assert Decoder.new([{"content-encoding", " , "}]) == nil
      assert Decoder.new([{"content-encoding", "compress"}]) == nil
      # One coding that the decoder does not know: no decoding.
      assert Decoder.new([{"content-encoding", "gzip, compress"}]) == nil
    end

    test "reads each header line, with no case and no space" do
      assert [%{coding: "deflate"}, %{coding: "gzip"}] =
               Decoder.new([{"Content-Encoding", " GZIP "}, {"content-encoding", "Deflate"}])
    end

    test "the request header has the codings that the decoder knows" do
      assert Decoder.accept_encoding() == "gzip, deflate, br, zstd"
    end
  end

  # The setting `max_content_codings` is 5 by default, as in curl. See
  # `Web.FetchContentEncodingTest` for a change of the setting.
  describe "new/1 and the limit of the codings" do
    test "accepts 5 codings, and refuses 6 codings" do
      assert [_, _, _, _, _] = Decoder.new([{"content-encoding", codings(5)}])

      assert Decoder.new([{"content-encoding", codings(6)}]) ==
               {:error, :too_many_content_codings}
    end

    test "counts the codings of all the fields together" do
      assert [_, _, _, _, _] =
               Decoder.new([
                 {"content-encoding", "gzip, br"},
                 {"Content-Encoding", "zstd, br, gzip"}
               ])

      assert Decoder.new([
               {"content-encoding", "gzip, br, zstd"},
               {"content-encoding", "br, gzip, br"}
             ]) ==
               {:error, :too_many_content_codings}
    end

    test "does not count identity and empty items, and counts the codings that it does not know" do
      header = "identity, , gzip,identity,gzip , , gzip, gzip, gzip, identity"
      assert [_, _, _, _, _] = Decoder.new([{"content-encoding", header}])

      assert Decoder.new([{"content-encoding", Enum.join(List.duplicate("compress", 5), ",")}]) ==
               nil

      assert Decoder.new([{"content-encoding", Enum.join(List.duplicate("compress", 6), ",")}]) ==
               {:error, :too_many_content_codings}
    end

    test "the parse of a long header costs time linear in its size" do
      cost = fn count ->
        header = [{"content-encoding", String.duplicate("identity, ", count)}]
        {:reductions, before} = Process.info(self(), :reductions)
        nil = Decoder.new(header)
        {:reductions, later} = Process.info(self(), :reductions)
        later - before
      end

      small = cost.(20_000)
      large = cost.(40_000)
      assert large < 2.5 * small, "20,000 items cost #{small}, and 40,000 items cost #{large}"
    end
  end

  # RFC 9659, section 3: a decoder of zstd in HTTP needs a window of 8 MB
  # at most, and can refuse a larger window.
  describe "the window of zstd" do
    test "a frame with a window of 8 MiB is valid" do
      for {exponent, mantissa} <- [{12, 7}, {13, 0}] do
        assert decode(decoder("zstd"), [zstd_window(exponent, mantissa, "hello")]) == "hello"
      end
    end

    test "a frame with a window larger than 8 MiB is not valid" do
      for {exponent, mantissa} <- [{13, 1}, {14, 0}, {17, 0}] do
        error = decode_error("zstd", zstd_window(exponent, mantissa, "hello"))
        assert error.message == "The zstd data is not valid."
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The work of a pull
  # ---------------------------------------------------------------------------

  # One pull does `@budget` units of work at most: a step of a stage takes
  # 16 KiB of input at most, and costs 16 KiB and the bytes of its output.
  @budget 262_144

  describe "the work of a pull" do
    test "a pull with no output gives :yield after its quantity of work" do
      # zlib drops the data after the end of a gzip member.
      dropped = 4 * 1_048_576
      stages = Decoder.push(decoder("gzip"), :zlib.gzip("hello") <> :binary.copy(<<0>>, dropped))

      assert {:piece, "hello", stages} = Decoder.pull(stages)
      {yields, {:more, stages}} = count_yields(stages)
      assert yields >= div(dropped, @budget) - 1

      assert {:done, _stages} = Decoder.pull(Decoder.finish(stages))
    end

    test "a stage makes output only as the next stage takes it" do
      # The coding br gives 64 MiB of zeros after the gzip member, and the
      # coding gzip drops them.
      stages = Decoder.push(decoder("gzip, br"), brotli_after(:zlib.gzip("hello"), 4))

      assert {:piece, "hello", stages} = Decoder.pull(stages)
      {yields, {:more, _stages}} = count_yields(stages)
      assert yields >= div(64 * 1_048_576, 2 * @budget)
    end

    # The coding br of the body holds a stream of br that ends after
    # "hello", and 64 MiB of zeros after it. The later stage drops the
    # zeros: the first stage stops, and does not decode them.
    test "the stages before a stage that ended do not decode the data that it drops" do
      inner = brotli("hello")

      for {codings, body} <- [
            {"br, br", brotli_after(inner, 4)},
            {"br, gzip", :zlib.gzip(inner <> :binary.copy(<<0>>, 4_000_000))}
          ] do
        stages = Decoder.push(decoder(codings), body)
        assert {:piece, "hello", stages} = Decoder.pull(stages)
        assert {:more, [%{kind: :brotli}] = stages} = Decoder.pull(stages)
        assert {:done, _stages} = Decoder.pull(Decoder.finish(stages)), codings
      end
    end

    # The data after the end of the later stream can be any data: the stages
    # before do not read it.
    property "a later stage that ended drops the rest of each earlier coding" do
      check all(
              data <- binary(max_length: 2_000),
              rest <- binary(max_length: 2_000),
              coding <- member_of(["br", "gzip"]),
              sizes <- list_of(integer(1..500), max_length: 8),
              max_runs: 50
            ) do
        body = encode(coding, brotli(data) <> rest)
        stages = decoder("br, " <> coding)
        assert decode(stages, split(body, sizes)) == data
      end
    end

    test "zstd skips a skippable frame, and brotli skips a metadata block, in steps" do
      skippable =
        <<0x184D2A50::32-little, 1_048_576::32-little>> <> :binary.copy(<<0>>, 1_048_576)

      zstd = IO.iodata_to_binary([skippable, skippable, :zstd.compress("hello")])

      # A metadata block of 1 MiB: its header ends at a byte boundary.
      brotli =
        IO.iodata_to_binary([
          B.bytes([B.window(16), {0, 1}, {3, 2}, {0, 1}, {3, 2}, {1_048_575, 24}, :align]),
          :binary.copy(<<0>>, 1_048_576),
          B.bytes([B.header(false, 5, true), :align, {:bytes, "hello"}, B.last_empty()])
        ])

      for {coding, data} <- [{"zstd", zstd}, {"br", brotli}] do
        {yields, {:piece, "hello", _stages}} = count_yields(Decoder.push(decoder(coding), data))
        assert yields >= 3, coding
      end
    end
  end

  describe "the work of a pull of brotli" do
    # Each meta-block of `Web.TestBrotliBomb` needs approximately 50,000
    # steps of the brotli decoder, and gives one byte. Before the budget of
    # steps, the first pull did the work of all the meta-blocks of its
    # input: 2.6 billion reductions for a body of 265 KB.
    test "a pull of meta-blocks with large headers does a limited quantity of work" do
      stages = Decoder.finish(Decoder.push(decoder("br"), Bomb.stream(40)))
      {turns, output, _stages} = turns(stages, @budget)
      assert output == String.duplicate("A", 40)
      assert length(turns) > 8
      assert Enum.max(turns) < 2_000_000
    end

    # A turn pulls again after each piece, with the budget that the pieces
    # before did not use, as the process of a request does.
    property "the pulls of a turn share one budget, and each budget gives the same output" do
      check all(
              count <- integer(0..6),
              options <- member_of([[], [transform: false]]),
              sizes <- list_of(integer(1..2_000), max_length: 4),
              budget <- one_of([integer(1..2_000), integer(1..@budget)]),
              max_runs: 30
            ) do
        chunks = split(Bomb.stream(count, options), sizes)

        {turns, output, stages} =
          Enum.reduce(chunks, {[], "", decoder("br")}, fn chunk, {turns, output, stages} ->
            {more, piece, stages} = turns(Decoder.push(stages, chunk), budget, :more)
            {turns ++ more, output <> piece, stages}
          end)

        {last, piece, _stages} = turns(Decoder.finish(stages), budget, :done)
        assert output <> piece == String.duplicate("A", count)
        assert Enum.all?(turns ++ last, &(&1 < 2_000_000))
      end
    end
  end

  # The turns of a process that drains the decoder: each turn pulls with
  # `budget` units, and pulls again after a piece with the units that are
  # left. Returns the reductions of each turn, the output, and the stages
  # after the result `status`.
  defp turns(stages, budget, status \\ :done), do: turns(stages, budget, status, [], [])

  defp turns(stages, budget, status, turns, output) do
    {:reductions, start} = Process.info(self(), :reductions)
    {result, stages, pieces} = turn(stages, budget, [])
    {:reductions, stop} = Process.info(self(), :reductions)
    turns = [stop - start | turns]
    output = [output | pieces]

    case result do
      :yield -> turns(stages, budget, status, turns, output)
      ^status -> {Enum.reverse(turns), IO.iodata_to_binary(output), stages}
    end
  end

  defp turn(stages, budget, pieces) when budget <= 0, do: {:yield, stages, Enum.reverse(pieces)}

  defp turn(stages, budget, pieces) do
    case Decoder.pull(stages, budget) do
      {:piece, piece, stages, left} -> turn(stages, left, [piece | pieces])
      {status, stages} -> {status, stages, Enum.reverse(pieces)}
    end
  end

  defp codings(count), do: Enum.join(List.duplicate("gzip", count), ", ")

  # A zstd frame with the window of the descriptor, and one raw block.
  defp zstd_window(exponent, mantissa, data) do
    block = byte_size(data) <<< 3 ||| 1
    <<0xFD2FB528::32-little, 0x00, exponent <<< 3 ||| mantissa, block::24-little, data::binary>>
  end

  # The number of pulls with the result `:yield`, and the next result.
  defp count_yields(stages, count \\ 0) do
    case Decoder.pull(stages) do
      {:yield, stages} -> count_yields(stages, count + 1)
      other -> {count, other}
    end
  end

  # A brotli stream: a meta-block with `prefix` and no compression, then
  # `count` meta-blocks of 16 MiB of zeros, the last one with ISLAST.
  defp brotli_after(prefix, count) do
    size = 1 <<< 24
    {literal, _literals} = B.simple([0], 256)
    {command, commands} = B.simple([399, 391], 704)
    {distance, distances} = B.simple([16, 0], 64)

    zeros =
      for block <- 1..count do
        [
          B.header(block == count, size),
          B.one_of_each(literal, command, distance),
          if(block == 1,
            do: [B.symbol(commands, 399), {size - 1 - 2118, 24}, B.symbol(distances, 16), {0, 1}],
            else: [B.symbol(commands, 391), {size - 2118, 24}, B.symbol(distances, 0)]
          )
        ]
      end

    B.bytes([
      B.window(16),
      [B.header(false, byte_size(prefix), true), :align, {:bytes, prefix}],
      zeros
    ])
  end

  describe "push/2 and pull/1" do
    test "gives the data of each coding" do
      data = :crypto.strong_rand_bytes(20_000) <> :binary.copy("hello ", 50_000)

      for coding <- @codings do
        assert decode(decoder(coding), [encode(coding, data)]) == data, coding
      end
    end

    test "accepts a split at each byte position" do
      data = "a short body, " <> :binary.copy("x", 300)

      for coding <- @codings do
        encoded = encode(coding, data)

        for position <- 0..byte_size(encoded) do
          <<first::binary-size(^position), second::binary>> = encoded
          assert decode(decoder(coding), [first, second]) == data, "#{coding} at #{position}"
        end
      end
    end

    test "accepts one byte at a time" do
      data = :binary.copy("one byte at a time ", 200)

      for coding <- @codings do
        encoded = encode(coding, data)

        assert decode(decoder(coding), split(encoded, List.duplicate(1, byte_size(encoded)))) ==
                 data
      end
    end

    test "gives the output in pieces, also for a small chunk that expands much" do
      for coding <- @codings do
        encoded = encode(coding, :binary.copy(<<0>>, 2_000_000))
        sizes = decoder(coding) |> pieces([encoded]) |> Enum.map(&byte_size/1)

        assert Enum.sum(sizes) == 2_000_000, coding
        assert Enum.max(sizes) < 200_000, coding
      end
    end

    test "gives an empty body for each coding" do
      for coding <- @codings, do: assert(decode(decoder(coding), [<<>>]) == <<>>)
    end

    test "decodes only the piece that a pull takes" do
      data = :binary.copy(<<0>>, 1_000_000)

      for coding <- @codings do
        stages = Decoder.push(decoder(coding), encode(coding, data))
        assert {:piece, first, stages} = Decoder.pull(stages)
        assert byte_size(first) < 200_000, coding

        # The rest of the output comes with the subsequent pulls.
        assert {:piece, _second, _stages} = Decoder.pull(stages)
      end
    end
  end

  describe "the formats of the Compression Standard" do
    test "brotli needs data, and refuses data after the end" do
      assert_raise Error, "The brotli data is not complete.", fn ->
        decode(Decoder.format("brotli"), [])
      end

      encoded = encode("br", "data")

      for chunks <- [[encoded <> "x"], [encoded, "x"]] do
        assert_raise Error, "The brotli data is not valid.", fn ->
          decode(Decoder.format("brotli"), chunks)
        end
      end

      assert decode(Decoder.format("brotli"), split(encoded, [1, 2, 3])) == "data"
    end

    # The Compression Standard enqueues the output of a chunk before the
    # error for the data after the end.
    test "a pull gives the output before the error for data after the end" do
      for {format, encoded} <- [{"gzip", :zlib.gzip("data")}, {"brotli", encode("br", "data")}] do
        stages = Decoder.push(Decoder.format(format), encoded <> "x")
        assert {:piece, "data", failed} = Decoder.pull(stages)

        # The decoder keeps the error: it takes no more input.
        assert Decoder.push(failed, "more") == failed
        assert Decoder.finish(failed) == failed
        assert_raise Error, ~r/is not valid/, fn -> Decoder.pull(failed) end
        assert Decoder.close(failed) == :ok
      end
    end

    test "the error keeps the zlib handle, and a close closes it" do
      stages = Decoder.push(Decoder.format("deflate-raw"), :zlib.zip("data") <> "x")
      [%{zlib: zlib}] = stages
      assert {:piece, "data", failed} = Decoder.pull(stages)
      assert Decoder.close(failed) == :ok
      assert_raise ErlangError, fn -> :zlib.inflateReset(zlib) end
    end
  end

  describe "the coding br of an HTTP body" do
    test "drops the data after the end, as the zlib codings do" do
      encoded = encode("br", "data")
      assert decode(decoder("br"), [encoded <> "x", "more data"]) == "data"
    end

    test "with no data is an empty body" do
      assert decode(decoder("br"), []) == ""
    end
  end

  describe "close/1" do
    test "closes the zlib handles of a decoder that did not end" do
      stages = Decoder.push(Decoder.format("gzip"), :zlib.gzip("data"))
      [%{zlib: zlib}] = stages

      assert Decoder.close(stages) == :ok
      assert_raise ErlangError, fn -> :zlib.inflateReset(zlib) end
    end

    test "accepts a decoder that ended, with its handles closed already" do
      stages = Decoder.push(Decoder.format("deflate"), :zlib.compress("data"))
      {:done, ["data"], stages} = drain(Decoder.finish(stages), [])

      assert Decoder.close(stages) == :ok
    end
  end

  describe "data that is not correct" do
    test "data that is not valid raises" do
      assert decode_error("gzip", "not gzip data").message == "The gzip data is not valid."
      assert decode_error("deflate", "xx not deflate").message == "The deflate data is not valid."
      assert decode_error("zstd", "not zstd data").message == "The data is not a zstd frame."
      assert decode_error("br", <<0x11>>).message == "The br data is not valid."
    end

    test "data that is cut raises at the end" do
      data = :crypto.strong_rand_bytes(5_000)

      for coding <- @codings do
        encoded = encode(coding, data)
        cut = binary_part(encoded, 0, byte_size(encoded) - 3)
        error = decode_error(coding, cut)
        assert error.message =~ "is not complete", coding
      end
    end

    test "a zstd frame with a correct structure and data that is not correct raises" do
      data = :binary.copy("some text that compresses ", 2_000)
      {:ok, context} = :zstd.context(:compress, %{checksumFlag: true})
      {:done, frame} = :zstd.finish(context, data)
      frame = IO.iodata_to_binary(frame)

      # A byte in the middle of the block. The checksum of the frame is not
      # the checksum of the output.
      position = div(byte_size(frame), 2)
      <<head::binary-size(^position), byte, tail::binary>> = frame
      corrupt = head <> <<Bitwise.bxor(byte, 0xFF)>> <> tail

      assert decode_error("zstd", corrupt).message == "The zstd data is not valid."
    end

    test "one byte of deflate data is not complete" do
      assert decode_error("deflate", "x").message == "The deflate data is not complete."
    end

    test "a zlib stream that needs a dictionary is not valid" do
      zlib = :zlib.open()
      :ok = :zlib.deflateInit(zlib)
      _adler = :zlib.deflateSetDictionary(zlib, "a dictionary")
      encoded = IO.iodata_to_binary(:zlib.deflate(zlib, "data", :finish))
      :zlib.close(zlib)

      assert decode_error("deflate", encoded).message == "The deflate data is not valid."
    end

    test "a zstd frame header with the reserved bit is not valid" do
      frame = <<0xFD2FB528::32-little, 0x08, 0>>
      assert decode_error("zstd", frame).message == "The zstd frame header is not valid."
    end

    test "a zstd block of the reserved type is not valid" do
      # A frame with one segment and a content size of one byte, then a
      # block header of type 3.
      frame = <<0xFD2FB528::32-little, 0x20, 1, 0b111::24-little>>
      assert decode_error("zstd", frame).message == "The zstd block type is not valid."
    end
  end

  describe "zstd frames" do
    test "two frames, a skippable frame, a checksum, and a block of one repeated byte" do
      data = :crypto.strong_rand_bytes(1_000) <> :binary.copy("r", 300_000)
      plain = IO.iodata_to_binary(:zstd.compress(data))

      {:ok, context} = :zstd.context(:compress, %{checksumFlag: true})
      {:done, with_checksum} = :zstd.finish(context, data)
      with_checksum = IO.iodata_to_binary(with_checksum)

      skippable = <<0x184D2A50::32-little, 5::32-little, "skip!">>
      body = skippable <> plain <> with_checksum

      for sizes <- [[byte_size(body)], List.duplicate(3, div(byte_size(body), 3) + 1)] do
        assert decode(decoder("zstd"), split(body, sizes)) == data <> data
      end

      # A frame that ends in its checksum is not complete.
      cut = binary_part(with_checksum, 0, byte_size(with_checksum) - 2)
      assert decode_error("zstd", cut).message == "The zstd data is not complete."
    end
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  property "each coding gives the input, for each split of the data" do
    check all(
            data <- binary(max_length: 20_000),
            coding <- member_of(@codings),
            sizes <- list_of(integer(1..4_096), max_length: 20),
            max_runs: 200
          ) do
      encoded = encode(coding, data)
      assert decode(decoder(coding), split(encoded, sizes)) == data
    end
  end

  # The process of a request pulls only while its reader has space: the
  # pulls come at random times between the chunks. See
  # `tla/SocketFlow.tla`.
  property "each sequence of pushes and pulls gives the input, in small pieces" do
    check all(
            parts <-
              list_of(
                one_of([
                  binary(max_length: 3_000),
                  map(integer(1..200_000), &:binary.copy(<<0>>, &1))
                ]),
                max_length: 6
              ),
            coding <- member_of(@codings),
            sizes <- list_of(integer(1..8_192), max_length: 20),
            pulls <- list_of(integer(0..3), min_length: 1, max_length: 20),
            max_runs: 150
          ) do
      data = IO.iodata_to_binary(parts)
      chunks = split(encode(coding, data), sizes)

      {pieces, stages} =
        chunks
        |> Enum.zip(Stream.cycle(pulls))
        |> Enum.reduce({[], decoder(coding)}, fn {chunk, count}, {pieces, stages} ->
          pull_times(Decoder.push(stages, chunk), pieces, count)
        end)

      {:done, pieces, _stages} = drain(Decoder.finish(stages), pieces)
      pieces = Enum.reverse(pieces)

      assert IO.iodata_to_binary(pieces) == data
      assert Enum.all?(pieces, &(byte_size(&1) < 200_000))
    end
  end

  # Data after the end of a gzip member, and a body with no change: the
  # decoder drops the data, and each pull takes `@budget` bytes of the
  # input at most. Thus the work of a pull has a limit, whatever the size
  # of the chunk.
  property "a pull takes a limited quantity of input, and the output stays the same" do
    check all(
            data <- binary(max_length: 5_000),
            dropped <- integer(0..2_000_000),
            sizes <- list_of(integer(1..1_000_000), max_length: 4),
            max_runs: 30
          ) do
      body = :zlib.gzip(data) <> :binary.copy(<<7>>, dropped)

      {pieces, stages} =
        Enum.reduce(split(body, sizes), {[], decoder("gzip")}, fn chunk, {pieces, stages} ->
          limited_drain(Decoder.push(stages, chunk), pieces)
        end)

      {pieces, _stages} = limited_drain(Decoder.finish(stages), pieces)
      assert pieces |> Enum.reverse() |> IO.iodata_to_binary() == data
    end
  end

  defp limited_drain(stages, pieces) do
    before = input_size(stages)

    case Decoder.pull(stages) do
      {:piece, piece, stages} ->
        assert before - input_size(stages) <= @budget
        limited_drain(stages, [piece | pieces])

      {:yield, stages} ->
        assert before - input_size(stages) <= @budget
        limited_drain(stages, pieces)

      {status, stages} when status in [:more, :done] ->
        {pieces, stages}
    end
  end

  # The bytes in the input of the first stage.
  defp input_size([%{input: input} | _rest]),
    do: input |> :queue.to_list() |> IO.iodata_length()

  # A valid brotli body with bytes that the test changed: the decoder of
  # an HTTP body gives its output, or raises `Error`. It does not raise
  # another exception.
  property "a brotli body with changed bytes gives its output or raises Error" do
    check all(
            data <- binary(max_length: 2_000),
            changes <- list_of(tuple({integer(0..10_000), byte()}), min_length: 1, max_length: 4),
            max_runs: 200
          ) do
      encoded = brotli(data)

      changed =
        Enum.reduce(changes, encoded, fn {position, byte}, binary ->
          position = rem(position, byte_size(binary))
          <<before::binary-size(^position), _old, rest::binary>> = binary
          <<before::binary, byte, rest::binary>>
        end)

      try do
        bounded_pulls(Decoder.finish(Decoder.push(decoder("br"), changed)), 256)
      rescue
        error in Error ->
          assert error.message in ["The br data is not valid.", "The br data is not complete."]
      end
    end
  end

  defp bounded_pulls(_stages, 0), do: :limit

  defp bounded_pulls(stages, count) do
    case Decoder.pull(stages) do
      {:done, _stages} -> :done
      {_piece_or_yield, stages} when is_list(stages) -> bounded_pulls(stages, count - 1)
      {:piece, _piece, stages} -> bounded_pulls(stages, count - 1)
    end
  end

  # Pulls at most `count` pieces. The decoder keeps the rest.
  defp pull_times(stages, pieces, 0), do: {pieces, stages}

  defp pull_times(stages, pieces, count) do
    case Decoder.pull(stages) do
      {:piece, piece, stages} -> pull_times(stages, [piece | pieces], count - 1)
      {:yield, stages} -> pull_times(stages, pieces, count - 1)
      {:more, stages} -> {pieces, stages}
    end
  end
end
