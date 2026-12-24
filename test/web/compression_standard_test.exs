defmodule Web.CompressionStandardTest do
  # The behaviour of the compression streams that the Compression Standard
  # specifies for data that is not complete or not valid.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Internal.Brotli.Encoder
  alias Web.Test.Poll

  # The format "zstd" is a proposal: it has the same rules here.
  @formats ~w[brotli gzip deflate deflate-raw zstd]

  # Gives the chunks of the readable side as binaries.
  defp through(chunks, transform) do
    chunks
    |> ReadableStream.from()
    |> ReadableStream.pipe_through(transform)
    |> Web.TestBytes.binaries()
  end

  defp compress(data, format),
    do: [data] |> through(CompressionStream.new(format)) |> IO.iodata_to_binary()

  defp decompress(chunks, format),
    do: chunks |> through(DecompressionStream.new(format)) |> IO.iodata_to_binary()

  # Splits a binary at the given positions.
  defp split(binary, []), do: [binary]

  defp split(binary, [size | sizes]) do
    size = min(size, byte_size(binary))
    <<head::binary-size(^size), rest::binary>> = binary
    [head | split(rest, sizes)]
  end

  # Reads until the end of the stream. The last result has `done: true`.
  defp read_to_end(reader) do
    case await(ReadableStreamDefaultReader.read(reader)) do
      %{done: true} = result -> [result]
      result -> [result | read_to_end(reader)]
    end
  end

  describe "a decompression stream" do
    test "gives TypeError when the stream closes before the end of the data" do
      for format <- @formats do
        compressed = compress(String.duplicate("payload ", 2_000), format)

        for size <- [0, 1, 10, div(byte_size(compressed), 2), byte_size(compressed) - 1] do
          assert_raise TypeError, ~r/not complete|invalid data/, fn ->
            decompress([binary_part(compressed, 0, size)], format)
          end
        end
      end
    end

    test "gives TypeError when the stream closes with no data" do
      for format <- @formats do
        assert_raise TypeError, ~r/not complete/, fn -> decompress([], format) end
      end
    end

    test "gives TypeError for data after the end of the compressed data" do
      for format <- @formats do
        compressed = compress("payload", format)

        # In the same chunk, in a later chunk, and a second compressed stream.
        # A second frame of zstd is valid: see the next test.
        for chunks <- [[compressed <> "x"], [compressed, "x"], [compressed <> compressed]],
            format != "zstd" or chunks != [compressed <> compressed] do
          assert_raise TypeError, ~r/invalid data/, fn -> decompress(chunks, format) end
        end
      end
    end

    # RFC 8878, section 3: "Zstandard compressed data is made up of one or
    # more frames", and a frame can be a skippable frame.
    test "takes one or more frames of zstd" do
      frame = compress("payload", "zstd")
      skippable = <<0x184D2A50::32-little, 3::32-little, "abc">>

      assert decompress([frame <> frame], "zstd") == "payloadpayload"
      assert decompress([frame, skippable, frame, skippable], "zstd") == "payloadpayload"
      assert decompress([skippable], "zstd") == ""
    end

    # The limit of the library and of the program of zstd: 2^27 bytes. The
    # limit of RFC 9659 (8 MiB) is only for HTTP. The program `zstd --long=27`
    # makes frames with a window of 128 MiB. A window of 128 MiB and 1/8 is
    # larger.
    test "takes a frame of zstd with a window of 128 MiB, and refuses a larger window" do
      frame = fn exponent, mantissa ->
        <<0xFD2FB528::32-little, 0, exponent::5, mantissa::3, 1 + Bitwise.bsl(5, 3)::24-little,
          "hello">>
      end

      for {exponent, mantissa} <- [{0, 0}, {13, 0}, {13, 1}, {14, 0}, {16, 7}, {17, 0}],
          do: assert(decompress([frame.(exponent, mantissa)], "zstd") == "hello")

      for {exponent, mantissa} <- [{17, 1}, {18, 0}, {31, 7}] do
        assert_raise TypeError, ~r/invalid data/, fn ->
          decompress([frame.(exponent, mantissa)], "zstd")
        end
      end
    end

    test "puts the two sides in the errored state for data that is not valid" do
      stream = DecompressionStream.new("gzip")
      writer = WritableStream.get_writer(stream.writable)
      read = ReadableStreamDefaultReader.read(ReadableStream.get_reader(stream.readable))

      assert %TypeError{} =
               catch_exit(await(WritableStreamDefaultWriter.write(writer, "not gzip")))

      assert %TypeError{} = catch_exit(await(read))
      assert %TypeError{} = catch_exit(await(WritableStreamDefaultWriter.write(writer, "more")))
    end

    property "gives the data for each division of the compressed bytes into chunks" do
      check all(
              data <- binary(max_length: 2_000),
              format <- member_of(@formats),
              sizes <- list_of(integer(1..64), max_length: 20),
              max_runs: 60
            ) do
        compressed = compress(data, format)
        assert decompress(split(compressed, sizes), format) == data
      end
    end

    property "gives TypeError for each prefix of the compressed bytes" do
      check all(
              data <- binary(min_length: 1, max_length: 500),
              format <- member_of(@formats),
              cut <- integer(1..40),
              max_runs: 60
            ) do
        compressed = compress(data, format)
        prefix = binary_part(compressed, 0, max(byte_size(compressed) - cut, 0))

        assert_raise TypeError, fn -> decompress([prefix], format) end
      end
    end
  end

  describe "a chunk of bytes" do
    test "can be a binary, a Uint8Array, or an ArrayBuffer" do
      for format <- @formats do
        chunks = ["ab", Uint8Array.new(ArrayBuffer.new("xcdx"), 1, 2), ArrayBuffer.new("ef")]
        compressed = chunks |> through(CompressionStream.new(format)) |> IO.iodata_to_binary()

        assert decompress([compressed], format) == "abcdef"
        assert decompress([ArrayBuffer.new(compressed)], format) == "abcdef"
        assert decompress([Uint8Array.new(ArrayBuffer.new(compressed))], format) == "abcdef"
      end
    end

    test "that is a different term gives TypeError" do
      for make <- [&CompressionStream.new/1, &DecompressionStream.new/1],
          chunk <- [123, :atom, %{}] do
        assert_raise TypeError, ~r/chunk must be a binary/, fn ->
          through([chunk], make.("gzip"))
        end
      end
    end
  end

  describe "the format" do
    test "must be one of the four formats of the Standard, or zstd of the proposal" do
      for make <- [&CompressionStream.new/1, &DecompressionStream.new/1] do
        for format <- @formats, do: assert(%{readable: _, writable: _} = make.(format))

        for format <- ["br", "BROTLI", "GZIP", "ZSTD", "", :gzip, :zstd, nil],
            do: assert_raise(TypeError, fn -> make.(format) end)
      end
    end
  end

  # The proposal of issue 22 of the Compression Standard: `new
  # CompressionStream(format, {level})`.
  describe "the level" do
    @levels %{
      "brotli" => 0..11,
      "deflate" => 0..9,
      "deflate-raw" => 0..9,
      "gzip" => 0..9,
      "zstd" => 1..22
    }

    defp compress(data, format, options),
      do: [data] |> through(CompressionStream.new(format, options)) |> IO.iodata_to_binary()

    property "of each format gives the data again" do
      check all(
              data <- binary(max_length: 2_000),
              format <- member_of(@formats),
              level <- @levels |> Map.fetch!(format) |> integer(),
              max_runs: 60
            ) do
        assert [compress(data, format, level: level)] |> decompress(format) == data
      end
    end

    # The levels are the levels of zlib and of zstd, and no option is the
    # default level. An encoder with a different level gives different bytes.
    test "goes to the encoder" do
      data = for(i <- 1..20_000, into: "", do: "#{:erlang.phash2(i, 700)} ")

      for level <- 0..9 do
        zlib = :zlib.open()
        :ok = :zlib.deflateInit(zlib, level, :deflated, 31, 8, :default)
        expected = zlib |> :zlib.deflate(data, :finish) |> IO.iodata_to_binary()
        :zlib.close(zlib)

        assert compress(data, "gzip", level: level) == expected
        if level == 6, do: assert(compress(data, "gzip") == expected)
      end

      for level <- [1, 3, 9, 19] do
        expected = zstd(data, %{compressionLevel: level})
        assert compress(data, "zstd", level: level) == expected
        if level == 3, do: assert(compress(data, "zstd") == expected)
      end

      for level <- 0..11 do
        expected = brotli(data, Encoder.new(level))
        assert compress(data, "brotli", level: level) == expected
        if level == 5, do: assert(compress(data, "brotli") == expected)
      end

      sizes = for level <- [1, 9, 19], do: byte_size(compress(data, "zstd", level: level))
      assert sizes == Enum.sort(sizes, :desc)
      assert length(Enum.uniq(sizes)) == 3
    end

    defp brotli(data, encoder) do
      {out, encoder} = Encoder.push(encoder, data)
      out <> Encoder.finish(encoder)
    end

    test "is a member of a dictionary: a keyword list, or a map" do
      data = String.duplicate("payload ", 500)
      stored = compress(data, "gzip", level: 0)
      default = compress(data, "gzip")

      assert byte_size(stored) > byte_size(data)
      assert compress(data, "gzip", %{level: 0}) == stored

      for options <- [[], %{}, [level: nil], %{level: nil}, [different: 1], %{"level" => 0}] do
        assert compress(data, "gzip", options) == default
      end
    end

    test "that the format does not have gives RangeError" do
      for {format, first..last//1} <- @levels, level <- [first - 1, last + 1, -1, 1_000] do
        error =
          assert_raise RangeError, fn -> CompressionStream.new(format, level: level) end

        assert error.message ==
                 "The level of the format #{inspect(format)} must be an integer from " <>
                   "#{first} to #{last}, got: #{level}"
      end
    end

    # Bun gives a RangeError for each of the two.
    test "that is not an integer gives RangeError" do
      for level <- [5.0, "5", :best, [], false] do
        assert_raise RangeError, ~r/must be an integer from 0 to 9, got: /, fn ->
          CompressionStream.new("gzip", level: level)
        end
      end
    end

    test "with options that are not a dictionary gives TypeError" do
      for options <- [5, nil, "level", :level, [5], [{"level", 5}]] do
        assert_raise TypeError, ~r/options must be a keyword list or a map/, fn ->
          CompressionStream.new("gzip", options)
        end
      end

      # The format comes first, as in the conversion of the arguments.
      assert_raise TypeError, ~r/Unsupported compression format/, fn ->
        CompressionStream.new("lzma", level: 100)
      end
    end

    # RFC 9659 permits a window of 8 MiB at most for HTTP: the document tells
    # that the levels up to 19 have such a window. The decoder takes each
    # window that the encoder makes.
    test "of zstd selects the window of the frame" do
      windows =
        for level <- [nil, 1, 9, 19, 20, 21, 22] do
          frame = compress("payload", "zstd", level: level)
          assert decompress([frame], "zstd") == "payload"
          assert {:ok, %{windowSize: window}} = :zstd.get_frame_header(frame)
          div(window, 1024 * 1024)
        end

      assert [default, 0, _level_9, 8, 32, 64, 128] = windows
      assert default <= 8
    end

    defp zstd(data, parameters) do
      {:ok, context} = :zstd.context(:compress, parameters)
      out = zstd_stream(context, data)
      {:done, last} = :zstd.finish(context, <<>>)
      IO.iodata_to_binary([out, last])
    end

    defp zstd_stream(context, data) do
      case :zstd.stream(context, data) do
        {:continue, rest, out} -> [out | zstd_stream(context, rest)]
        {:continue, out} -> [out]
      end
    end
  end

  describe "a large chunk" do
    # The encoder divides the chunk, and its output buffer is full many
    # times: the output is the output of one frame, with no byte lost.
    test "goes through each format" do
      random = :crypto.strong_rand_bytes(700_000)
      text = String.duplicate("the same text again and again ", 40_000)

      for format <- @formats, data <- [random, text, random <> text] do
        assert [compress(data, format)] |> decompress(format) == data
      end

      # The sizes around the parts of 64 KiB.
      for size <- [65_535, 65_536, 65_537, 131_072, 131_073] do
        data = binary_part(random, 0, size)
        assert [compress(data, "zstd")] |> decompress("zstd") == data
      end
    end
  end

  describe "the backpressure" do
    # The Compression Standard sets up each stream with the steps "set up a
    # TransformStream" of the Streams Standard: the writable side has the
    # high water mark 1, the readable side has the high water mark 0, and
    # the size of each chunk is 1.
    test "gives the two sides the high water marks and the sizes of the Standard" do
      for make <- [&CompressionStream.new/1, &DecompressionStream.new/1] do
        stream = make.("gzip")
        pid = stream.readable.controller_pid
        writer = WritableStream.get_writer(stream.writable)
        assert WritableStreamDefaultWriter.desired_size(writer) == 1
        assert ReadableStream.__get_slots__(pid).readable_desired_size == 0

        # A small chunk and a large chunk have the same size.
        for chunk <- ["x", :binary.copy("x", 100_000)],
            do: WritableStreamDefaultWriter.write(writer, chunk)

        assert WritableStreamDefaultWriter.desired_size(writer) == -1
      end

      # A close with no write puts the last chunks of the compressed data in
      # the queue of the readable side, with no read.
      stream = CompressionStream.new("gzip")
      writer = WritableStream.get_writer(stream.writable)
      assert :ok = await(WritableStreamDefaultWriter.close(writer))

      slots = ReadableStream.__get_slots__(stream.readable.controller_pid)
      chunks = :queue.to_list(slots.queue)
      assert chunks != []
      assert Enum.sum_by(chunks, fn {chunk, _size} -> chunk.byte_length end) > length(chunks)
      assert slots.total_queued_size == length(chunks)
    end

    # The step "compress and enqueue a chunk" puts all the output of a chunk
    # in the queue. Thus a read that waits lets a write complete, also when
    # the write gives more than one chunk.
    property "lets a write of a compression stream complete when a read waits" do
      check all(
              format <- member_of(@formats),
              sizes <- list_of(integer(0..100_000), min_length: 1, max_length: 3),
              seed <- integer(),
              max_runs: 30
            ) do
        :rand.seed(:exsss, seed)
        chunks = Enum.map(sizes, &:rand.bytes/1)
        stream = CompressionStream.new(format)
        pid = stream.readable.controller_pid
        writer = WritableStream.get_writer(stream.writable)
        reader = ReadableStream.get_reader(stream.readable)

        reads =
          Enum.flat_map(chunks, fn chunk ->
            # The reads take the chunks of the queue first. Then a read
            # waits for a chunk.
            queued = :queue.len(ReadableStream.__get_slots__(pid).queue)
            reads = for _ <- 0..queued//1, do: ReadableStreamDefaultReader.read(reader)
            assert :ok = await(WritableStreamDefaultWriter.write(writer, chunk))
            reads
          end)

        close = WritableStreamDefaultWriter.close(writer)
        output = Enum.map(reads, &await/1) ++ read_to_end(reader)
        assert :ok = await(close)

        compressed =
          for %{done: false, value: chunk} <- output,
              into: "",
              do: Uint8Array.to_binary(chunk)

        assert decompress([compressed], format) == IO.iodata_to_binary(chunks)
      end
    end

    test "holds the writes of a compression stream that no process reads" do
      stream = CompressionStream.new("gzip")
      pid = stream.readable.controller_pid
      writer = WritableStream.get_writer(stream.writable)

      writes =
        for _ <- 1..50,
            do: WritableStreamDefaultWriter.write(writer, :crypto.strong_rand_bytes(20_000))

      # The transform of a chunk waits for a read: no transform starts.
      slots = ReadableStream.__get_slots__(pid)
      assert slots.active_task == nil
      assert :queue.len(slots.queued_write_requests) == 50
      assert :queue.is_empty(slots.queue)
      assert Enum.all?(writes, &(Promise.peek(&1) == :pending))

      # A read starts the transforms. The read takes the first chunk of the
      # output, and the other chunks of that write go to the queue. Then
      # the stream does no more work before a read.
      read = ReadableStreamDefaultReader.read(ReadableStream.get_reader(stream.readable))
      assert %{done: false, value: %Uint8Array{}} = await(read)
      Poll.eventually(fn -> ReadableStream.__get_slots__(pid).active_task == nil end)

      slots = ReadableStream.__get_slots__(pid)
      assert Enum.count(writes, &(Promise.peek(&1) == :pending)) >= 45
      assert :queue.len(slots.queued_write_requests) >= 45
      assert :queue.len(slots.queue) <= 2
    end
  end
end
