defmodule Web.Internal.ContentDecoderBrotliTest do
  # The settings `:brotli` and `:max_brotli_windows` of the application. A
  # setting is global, thus the tests do not run at the same time as other
  # tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  import Bitwise

  alias Web.Internal.Brotli.Encoder, as: Brotli
  alias Web.Internal.ContentDecoder, as: Decoder
  alias Web.Internal.ContentDecoder.Error
  alias Web.TestBrotliBomb, as: Bomb
  alias Web.TestBrotliWriter, as: B
  alias Web.TestFakeBrotliNif, as: FakeNif

  setup context do
    previous = Application.fetch_env(:web, :brotli)

    if setting = context[:brotli] do
      Application.put_env(:web, :brotli, setting)
    end

    # The module of the Hex package: see `Web.TestFakeBrotliNif`.
    if context[:fake] != false, do: FakeNif.install()

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:web, :brotli, value)
        :error -> Application.delete_env(:web, :brotli)
      end

      FakeNif.remove()
    end)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp brotli(data) do
    {first, encoder} = Brotli.push(Brotli.new(), data)
    first <> Brotli.finish(encoder)
  end

  defp br, do: Decoder.new([{"content-encoding", "br"}])

  defp decode(stages, chunks), do: stages |> pieces(chunks) |> IO.iodata_to_binary()

  defp pieces(stages, chunks) do
    {pieces, stages} =
      Enum.reduce(chunks, {[], stages}, fn chunk, {pieces, stages} ->
        {:more, pieces, stages} = drain(Decoder.push(stages, chunk), pieces)
        {pieces, stages}
      end)

    {:done, pieces, _stages} = drain(Decoder.finish(stages), pieces)
    Enum.reverse(pieces)
  end

  # The number of pulls with the result `:yield`, and the next result.
  defp count_yields(stages, count \\ 0) do
    case Decoder.pull(stages) do
      {:yield, stages} -> count_yields(stages, count + 1)
      other -> {count, other}
    end
  end

  defp drain(stages, pieces) do
    case Decoder.pull(stages) do
      {:piece, piece, stages} -> drain(stages, [piece | pieces])
      {:yield, stages} -> drain(stages, pieces)
      {status, stages} -> {status, pieces, stages}
    end
  end

  # Pulls with `budget` units until the end. Returns the pieces, and the
  # units that the pulls with a piece used.
  defp budget_pulls(stages, budget, pieces, used) do
    case Decoder.pull(stages, budget) do
      {:piece, piece, stages, left} ->
        budget_pulls(stages, budget, [pieces | piece], used + budget - left)

      {:yield, stages} ->
        budget_pulls(stages, budget, pieces, used)

      {:done, _stages} ->
        {pieces, used}
    end
  end

  defp split(binary, sizes) do
    {chunks, rest} =
      Enum.reduce(sizes, {[], binary}, fn size, {chunks, rest} ->
        size = min(size, byte_size(rest))
        <<chunk::binary-size(^size), rest::binary>> = rest
        {[chunk | chunks], rest}
      end)

    Enum.reverse([rest | chunks])
  end

  # ---------------------------------------------------------------------------
  # The settings
  # ---------------------------------------------------------------------------

  describe "the setting :brotli" do
    test "is :elixir when it is not set: the decoder in Elixir, and a request accepts br" do
      Application.delete_env(:web, :brotli)
      assert [%{kind: :brotli}] = br()
      assert [%{kind: :brotli}] = Decoder.format("brotli")
      assert Decoder.accept_encoding() == "gzip, deflate, br, zstd"
    end

    @tag brotli: :elixir
    test ":elixir uses the decoder in Elixir, also when the Hex package is there" do
      assert [%{kind: :brotli}] = br()
      assert Decoder.accept_encoding() == "gzip, deflate, br, zstd"
      assert decode(br(), [brotli("data")]) == "data"
      assert FakeNif.created() == 0
    end

    @tag brotli: :native
    test ":native uses the decoder of the Hex package brotli, and a request accepts br" do
      assert [%{kind: :native_brotli}] = br()
      assert [%{kind: :native_brotli}] = Decoder.format("brotli")
      assert Decoder.accept_encoding() == "gzip, deflate, br, zstd"
      assert decode(br(), [brotli("data")]) == "data"
      assert FakeNif.created() == 3
    end

    @tag brotli: :not_requested
    test ":not_requested removes br from the request, and decodes br in Elixir" do
      assert Decoder.accept_encoding() == "gzip, deflate, zstd"
      assert [%{kind: :brotli}] = br()
      assert [%{kind: :brotli}] = Decoder.format("brotli")
      assert decode(br(), [brotli("data")]) == "data"
      assert FakeNif.created() == 0
    end

    @tag brotli: :native, fake: false
    test ":native with no Hex package brotli raises" do
      message = ~r/needs the Hex package brotli/
      assert_raise ArgumentError, message, fn -> Decoder.accept_encoding() end
      assert_raise ArgumentError, message, fn -> br() end
    end

    @tag brotli: :zstd
    test "a value that is not known raises" do
      message = ~r/must be :elixir, :native, or :not_requested, got: :zstd/
      assert_raise ArgumentError, message, fn -> Decoder.accept_encoding() end
      assert_raise ArgumentError, message, fn -> Decoder.format("brotli") end
    end
  end

  # The first byte of each brotli stream gives the size of its window. The
  # check is the same for the decoder in Elixir and for the native decoder.
  describe "the setting :max_brotli_windows" do
    setup do
      previous = Application.fetch_env(:web, :max_brotli_windows)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:web, :max_brotli_windows, value)
          :error -> Application.delete_env(:web, :max_brotli_windows)
        end
      end)
    end

    property "refuses the br codings whose sum of windows is larger than the setting" do
      check all(
              wbits <- list_of(integer(10..24), min_length: 1, max_length: 5),
              sum = wbits |> Enum.map(&((1 <<< &1) - 16)) |> Enum.sum(),
              limit <- one_of([integer(1..50_000_000), member_of([sum - 1, sum, :infinity])]),
              setting <- member_of([:elixir, :native]),
              sizes <- list_of(integer(1..20), max_length: 10),
              max_runs: 100
            ) do
        Application.put_env(:web, :brotli, setting)
        Application.put_env(:web, :max_brotli_windows, limit)
        codings = Enum.map_join(wbits, ", ", fn _wbits -> "br" end)
        stages = Decoder.new([{"content-encoding", codings}])
        chunks = split(Bomb.stack(wbits, "data"), sizes)

        if sum > limit do
          error = assert_raise Error, fn -> decode(stages, chunks) end
          assert error.reason == {:max_brotli_windows, limit}
          assert error.coding == "br"
        else
          assert decode(stages, chunks) == "data"
        end
      end
    end

    test "a first stream with a larger window gives a decoder whose pull raises" do
      Application.put_env(:web, :max_brotli_windows, 1_000)
      failed = Decoder.push(br(), Bomb.stack([10], "data"))

      message =
        "The windows of the br codings are larger than the setting max_brotli_windows " <>
          "(1000 bytes)."

      assert_raise Error, message, fn -> Decoder.pull(failed) end
      assert Decoder.push(failed, "more") == failed
      assert Decoder.finish(failed) == failed
      assert Decoder.close(failed) == :ok
    end

    test "does not limit the format brotli of the Compression Standard" do
      Application.put_env(:web, :max_brotli_windows, 1)
      assert decode(Decoder.format("brotli"), [Bomb.stack([24], "data")]) == "data"
    end
  end

  # ---------------------------------------------------------------------------
  # The decoder of the Hex package
  # ---------------------------------------------------------------------------

  describe "the native decoder" do
    @describetag brotli: :native

    # A pull gives approximately 64 KiB: see `Web.Internal.ContentDecoder`.
    test "gives the data in pieces" do
      data = :crypto.strong_rand_bytes(20_000) <> :binary.copy("hello ", 50_000)
      pieces = pieces(br(), [brotli(data)])
      assert IO.iodata_to_binary(pieces) == data
      assert length(pieces) > 1
      assert Enum.all?(pieces, &(byte_size(&1) < 200_000))
    end

    test "accepts one byte at a time, and an empty body" do
      data = :binary.copy("one byte at a time ", 200)
      encoded = brotli(data)
      assert decode(br(), split(encoded, List.duplicate(1, byte_size(encoded)))) == data
      assert decode(br(), []) == ""
    end

    test "gives the end again after the end" do
      for stages <- [br(), Decoder.format("brotli")] do
        stages = stages |> Decoder.push(brotli("data")) |> Decoder.finish()
        assert {:piece, "data", stages} = Decoder.pull(stages)
        assert {:done, stages} = Decoder.pull(stages)
        assert {:done, _stages} = Decoder.pull(stages)
      end

      assert {:done, stages} = Decoder.pull(Decoder.finish(br()))
      assert {:done, _stages} = Decoder.pull(stages)
    end

    # The C library uses all the input of a step and gives no output: the
    # pull continues with the next step, and yields after its quantity of
    # work.
    test "skips a metadata block of 1 MiB in steps" do
      metadata = :binary.copy(<<0>>, 1_048_576)

      stream =
        IO.iodata_to_binary([
          B.bytes([B.window(16), {0, 1}, {3, 2}, {0, 1}, {3, 2}, {1_048_575, 24}, :align]),
          metadata,
          B.bytes([B.header(false, 5, true), :align, {:bytes, "hello"}, B.last_empty()])
        ])

      {yields, {:piece, "hello", _stages}} = count_yields(Decoder.push(br(), stream))
      assert yields >= 3
    end

    # One call of the C library can give the output of its window: 16 MiB
    # with a window of 16 MiB. The fake library gives 100,000 bytes. The
    # first piece after the call costs the units of the piece and of the
    # output of the call: thus the pull ends after that piece.
    test "a pull counts the output of a call of the C library" do
      stages = Decoder.push(br(), brotli(:binary.copy("x", 300_000)))
      budget = 1_000_000

      assert {:piece, piece, stages, left} = Decoder.pull(stages, budget)
      assert byte_size(piece) == 65_536
      assert left == budget - (16_384 + 65_536) - 100_000

      # The rest of the output of the first call costs its bytes only. Then
      # a second call gives 100,000 bytes.
      assert {:piece, piece, _stages, left} = Decoder.pull(stages, budget)
      assert byte_size(piece) == 100_000 - 65_536 + 65_536
      assert left == budget - (16_384 + 100_000 - 65_536) - (16_384 + 65_536) - 100_000
    end

    # Each byte of the output costs one unit in its call, and one unit in
    # its piece.
    property "the pulls with each budget give the data, and count the output of each call" do
      check all(
              unit <- binary(min_length: 1, max_length: 40),
              size <- integer(50_000..400_000),
              budget <- integer(1..400_000),
              max_runs: 15
            ) do
        data = unit |> :binary.copy(div(size, byte_size(unit)) + 1) |> binary_part(0, size)
        stages = Decoder.finish(Decoder.push(br(), brotli(data)))
        {pieces, used} = budget_pulls(stages, budget, [], 0)
        assert IO.iodata_to_binary(pieces) == data
        assert used >= 2 * size
      end
    end

    # The later stage drops the zeros after its end: the gzip stage stops,
    # and does not decode them.
    test "the stages before a stage that ended do not decode the data that it drops" do
      body = :zlib.gzip(brotli("hello") <> :binary.copy(<<0>>, 4_000_000))
      stages = Decoder.push(Decoder.new([{"content-encoding", "br, gzip"}]), body)
      assert {:piece, "hello", stages} = Decoder.pull(stages)
      assert {:more, [%{kind: :native_brotli}] = stages} = Decoder.pull(stages)
      assert {:done, _stages} = Decoder.pull(Decoder.finish(stages))
    end

    test "drops the data after the end of an HTTP body" do
      assert decode(br(), [brotli("data") <> "x", "more data"]) == "data"
      assert decode(br(), [brotli("data"), "x"]) == "data"
    end

    test "refuses data that is not valid, or not complete" do
      assert_raise Error, "The br data is not valid.", fn -> decode(br(), [<<0x11, 0, 0>>]) end
      encoded = brotli(:crypto.strong_rand_bytes(5_000))
      cut = binary_part(encoded, 0, byte_size(encoded) - 3)
      assert_raise Error, "The br data is not complete.", fn -> decode(br(), [cut]) end
    end

    test "the format brotli needs data, and refuses data after the end" do
      assert_raise Error, "The brotli data is not complete.", fn ->
        decode(Decoder.format("brotli"), [])
      end

      encoded = brotli("data")

      for chunks <- [[encoded <> "x"], [encoded, "x"], [encoded <> "xy"]] do
        assert_raise Error, "The brotli data is not valid.", fn ->
          decode(Decoder.format("brotli"), chunks)
        end
      end

      assert decode(Decoder.format("brotli"), split(encoded, [1, 2, 3])) == "data"
    end

    test "a pull gives the output before the error for data after the end" do
      stages = Decoder.push(Decoder.format("brotli"), brotli("data") <> "x")
      assert {:piece, "data", failed} = Decoder.pull(stages)
      assert_raise Error, ~r/is not valid/, fn -> Decoder.pull(failed) end
      assert Decoder.close(failed) == :ok
    end

    property "gives the input for each split of the data" do
      check all(
              parts <-
                list_of(
                  one_of([
                    binary(max_length: 3_000),
                    map(integer(1..200_000), &:binary.copy(<<0>>, &1))
                  ]),
                  max_length: 5
                ),
              strict? <- boolean(),
              sizes <- list_of(integer(1..8_192), max_length: 20),
              max_runs: 100
            ) do
        data = IO.iodata_to_binary(parts)
        stages = if strict?, do: Decoder.format("brotli"), else: br()
        pieces = pieces(stages, split(brotli(data), sizes))
        assert IO.iodata_to_binary(pieces) == data
        assert Enum.all?(pieces, &(byte_size(&1) < 200_000))

        # A piece does not keep the larger output of the C library.
        assert Enum.all?(pieces, &(:binary.referenced_byte_size(&1) == byte_size(&1)))
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The streams of the Compression Standard
  # ---------------------------------------------------------------------------

  @tag brotli: :native
  test "DecompressionStream uses the native decoder" do
    data = :binary.copy("decompress with the native decoder ", 1_000)
    encoded = brotli(data)

    output =
      split(encoded, [100, 1, 5_000])
      |> ReadableStream.from()
      |> ReadableStream.pipe_through(DecompressionStream.new("brotli"))
      |> Web.TestBytes.binaries()

    assert IO.iodata_to_binary(output) == data
    assert FakeNif.created() == 1
  end
end
