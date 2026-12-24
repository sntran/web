defmodule Web.CompressionStream do
  @moduledoc """
  A transform stream that compresses bytes, as `CompressionStream` of the
  Compression Standard.

  Write bytes to the field `writable`, and read the compressed bytes from
  the field `readable`. The two fields are the attributes of the Standard:
  a `Web.WritableStream` and a `Web.ReadableStream`. The stream is a
  process.

  ## The formats

    * `"brotli"` - the brotli format (RFC 7932). The encoder is in Elixir,
      because Erlang/OTP has no brotli;
    * `"gzip"` - the gzip format (RFC 1952), from `:zlib` (window bits 31);
    * `"deflate"` - the zlib format (RFC 1950), from `:zlib` (window bits
      15);
    * `"deflate-raw"` - the deflate format (RFC 1951) with no wrapper, from
      `:zlib` (window bits -15);
    * `"zstd"` - the Zstandard format (RFC 8878), from `:zstd`: one frame
      with no checksum. The Compression Standard does not have this format
      yet: it is a proposal (issue 54 of the Standard), and Bun has it.

  ## The compression level

  The option `:level` of `new/2` selects the balance between the time and
  the size of the output. The Compression Standard has no level yet: it is a
  proposal (issue 22 of the Standard).

  | Format | Levels | Default |
  | --- | --- | --- |
  | `"gzip"`, `"deflate"`, `"deflate-raw"` | 0 (no compression) to 9 | 6 |
  | `"zstd"` | 1 to 22 | 3 |
  | `"brotli"` | 0 to 11 | 5 |

  The levels of `"brotli"` have the numbers of the quality of the C encoder
  of brotli, but not its output. For text, HTML, and JSON, the output of the
  default level is smaller than the output of `"gzip"`, and near the output
  of the C encoder at the quality 5. The output of the levels 10 and 11 is
  larger than the output of the C encoder at these qualities. The encoder in
  Elixir compresses approximately 5 to 10 MB each second at the level 1, 2
  to 4 MB at the level 5, and 1 to 2 MB at the level 9. A long stream has
  approximately 10 MiB of memory at the level 1, 16 MiB at the level 5, and
  60 MiB from the level 9, which has a window of 4 MiB.

  The window of `"zstd"` is 8 MiB at most up to the level 19, and 32, 64,
  and 128 MiB at the levels 20, 21, and 22. Do not use these three levels for
  a body with the header `Content-Encoding: zstd`: RFC 9659 permits a window
  of 8 MiB at most for HTTP, and a client refuses a larger one.

  A high level of `"zstd"` has a cost. `:zstd` compresses each block of 128
  KiB in one call, and a scheduler of the BEAM does no other work during the
  call. The call takes approximately 1 ms at the level 3, 8 ms at the level
  9, 50 ms at the level 15, and 400 ms at the level 22. The encoder of the
  level 22 can have 700 MiB of memory. Thus use the levels above 9 only for
  data that you compress one time and send many times.

  ## The handle of the encoder

  A handle of `:zlib` or `:zstd` belongs to the process that opens it. The
  stream opens its handle in its worker process, which runs each callback,
  at the first chunk. The handle closes at the end of the stream.

  ## Example

      iex> cs = Web.CompressionStream.new("gzip")
      iex> writer = Web.WritableStream.get_writer(cs.writable)
      iex> write = Web.WritableStreamDefaultWriter.write(writer, "hello")
      iex> close = Web.WritableStreamDefaultWriter.close(writer)
      iex> [%Web.Uint8Array{} | _] = chunks = Enum.to_list(cs.readable)
      iex> chunks |> Enum.map_join(&to_string/1) |> :zlib.gunzip()
      "hello"
      iex> {Web.await(write), Web.await(close)}
      {:ok, :ok}

  The transform of a chunk starts only when a read asks for a chunk, as the
  Compression Standard specifies: the readable side has the high water mark
  0, and the writable side has the high water mark 1. Thus start the read
  before you wait for a write.

  Each chunk of the readable side is a `Web.Uint8Array`, as the Compression
  Standard specifies. A chunk for the writable side is a binary, a
  `Web.Uint8Array`, or a `Web.ArrayBuffer`.
  """

  use Web.Stream

  alias Web.CountQueuingStrategy
  alias Web.Internal.Brotli.Encoder
  alias Web.Internal.Bytes
  alias Web.RangeError
  alias Web.TypeError
  alias Web.Uint8Array

  defstruct [:readable, :writable]

  @typedoc "A compression stream: the two sides of the transform."
  @type t :: %__MODULE__{
          readable: Web.ReadableStream.t(),
          writable: Web.WritableStream.t()
        }

  # The formats and their levels. The C library of zstd also has the level 0,
  # which is the default level, and negative levels: the proposal has no such
  # levels.
  @levels %{
    "brotli" => 0..11,
    "deflate" => 0..9,
    "deflate-raw" => 0..9,
    "gzip" => 0..9,
    "zstd" => 1..22
  }

  # One call of `:zstd` gets this many bytes of input at most. A call
  # compresses each complete block of 128 KiB of its input, and it stops only
  # when its output buffer is full. Thus a large chunk that compresses well
  # would hold a scheduler for the time of all its blocks.
  @zstd_slice 65_536

  # The Compression Standard sets up the stream with the steps "set up a
  # TransformStream" of the Streams Standard. These steps give the writable
  # side the high water mark 1 and the readable side the high water mark 0.
  # The size of each chunk is 1 on the two sides. Thus the transform of a
  # chunk starts only when a reader asks for a chunk.
  @queuing [
    high_water_mark: 1,
    writable_size: :count,
    strategy: %CountQueuingStrategy{high_water_mark: 0}
  ]

  @doc """
  Makes a stream that compresses with the given `format`, as the
  constructor `new CompressionStream(format)`.

  ## Options

    * `:level` - the compression level, as `new CompressionStream(format,
      {level})` of the proposal. The default, or `nil`, is the default level
      of the format. See "The compression level".

  Raises `Web.TypeError` if `format` is not one of `"brotli"`, `"gzip"`,
  `"deflate"`, `"deflate-raw"`, or `"zstd"`. Raises `Web.RangeError` for a
  level that is not an integer, and for a level that the format does not
  have.

  ## Examples

      iex> data = Enum.map_join(1..5_000, " ", &Integer.to_string/1)
      iex> [stored, small] =
      ...>   for level <- [0, 9] do
      ...>     [data]
      ...>     |> Web.ReadableStream.from()
      ...>     |> Web.ReadableStream.pipe_through(Web.CompressionStream.new("gzip", level: level))
      ...>     |> Enum.map_join(&to_string/1)
      ...>   end
      iex> {:zlib.gunzip(stored) == data, :zlib.gunzip(small) == data}
      {true, true}
      iex> byte_size(small) < div(byte_size(stored), 2)
      true
  """
  @spec new(String.t(), keyword() | map()) :: t()
  def new(format, options \\ [])

  def new(format, options) when is_map_key(@levels, format) do
    level = level!(format, options)
    {:ok, pid} = start_link([format: format, level: level] ++ @queuing)

    %__MODULE__{
      readable: %Web.ReadableStream{controller_pid: pid},
      writable: %Web.WritableStream{controller_pid: pid}
    }
  end

  def new(format, _options) when is_binary(format) do
    raise TypeError, "Unsupported compression format: #{inspect(format)}"
  end

  def new(_format, _options) do
    raise TypeError, "CompressionStream format must be a string"
  end

  # The option is a member of a dictionary: `nil` is a member that is not
  # there, and a member with a different name has no effect. The proposal
  # does not specify the levels and the errors yet: they are the levels and
  # the errors of Bun, which has the option.
  defp level!(format, options) when is_map(options) do
    first..last//1 = Map.fetch!(@levels, format)

    case Map.get(options, :level) do
      level when level == nil or level in first..last//1 ->
        level

      level ->
        raise RangeError,
              "The level of the format #{inspect(format)} must be an integer from " <>
                "#{first} to #{last}, got: #{inspect(level)}"
    end
  end

  defp level!(format, options) do
    if not Keyword.keyword?(options) do
      raise TypeError, "The options must be a keyword list or a map, got: #{inspect(options)}"
    end

    level!(format, Map.new(options))
  end

  # ---------------------------------------------------------------------------
  # Web.Stream behavior callbacks
  # ---------------------------------------------------------------------------

  @impl Web.Stream
  def start(_pid, opts) do
    state = %{
      format: Keyword.fetch!(opts, :format),
      level: Keyword.fetch!(opts, :level),
      encoder: nil
    }

    {:producer_consumer, state}
  end

  # The callbacks run in the worker process of the stream: the handle opens
  # at the first chunk, thus it belongs to the worker.
  #
  # The step "compress and enqueue a chunk" of the Compression Standard puts
  # all the output of a chunk in the queue of the readable side. The output
  # of a chunk is approximately as large as the chunk, or smaller, and it is
  # in the memory already. Thus the output does not wait for the reader, and
  # the write is complete when the output is in the queue. The next write
  # waits until a read asks for a chunk: see `@queuing`.
  #
  # The Standard permits "one or more non-empty pieces" for the output of a
  # chunk. Here the output is one piece: the encoder gives pieces of
  # approximately 8 KB, and each piece would cost a read. The piece goes to
  # the stream with the result of the callback, with no more messages.
  @impl Web.Stream
  def write(chunk, _ctrl, state) do
    bin = to_binary!(chunk, "CompressionStream")
    {chunks, encoder} = compress(encoder(state), bin)
    output(chunks, %{state | encoder: encoder})
  end

  # The last chunk does not wait for the reader, thus the close of the
  # writable side does not need a reader, as in the Streams Standard.
  @impl Web.Stream
  def flush(_ctrl, state) do
    state |> encoder() |> compress_end() |> output(%{state | encoder: nil})
  end

  defp output(chunks, state) do
    case IO.iodata_to_binary(chunks) do
      "" -> {:ok, state}
      bytes -> {:ok, state, Uint8Array.from(bytes)}
    end
  end

  # A cancel or an abort runs in the worker too: the handle closes at once.
  @impl Web.Stream
  def terminate(_event, %{encoder: encoder}) do
    close(encoder)
    :ok
  rescue
    # The handle of a worker that stopped is closed already.
    ErlangError -> :ok
  end

  # ---------------------------------------------------------------------------
  # The encoders
  # ---------------------------------------------------------------------------

  defp encoder(%{encoder: nil, format: format, level: level}), do: open(format, level)
  defp encoder(%{encoder: encoder}), do: encoder

  defp open("brotli", nil), do: {:brotli, Encoder.new()}
  defp open("brotli", level), do: {:brotli, Encoder.new(level)}

  defp open("zstd", level) do
    # The level 0 of the library of zstd is its default level.
    {:ok, context} = :zstd.context(:compress, %{compressionLevel: level || 0})
    {:zstd, context}
  end

  defp open(format, level) do
    zlib = :zlib.open()
    level = level || :default
    :ok = :zlib.deflateInit(zlib, level, :deflated, window_bits_for(format), 8, :default)
    {:zlib, zlib}
  end

  # A compression of bytes cannot fail. The encoders of brotli and zstd give
  # no output until they have a block, or until the end.
  defp compress({:brotli, encoder}, bin) do
    {out, encoder} = Encoder.push(encoder, bin)
    {non_empty(out), {:brotli, encoder}}
  end

  defp compress({:zlib, zlib} = encoder, bin), do: {:zlib.deflate(zlib, bin), encoder}

  defp compress({:zstd, context} = encoder, bin), do: {zstd(context, bin, []), encoder}

  defp zstd(context, <<part::binary-size(@zstd_slice), rest::binary>>, acc) when rest != <<>>,
    do: zstd(context, rest, zstd_part(context, part, acc))

  defp zstd(context, bin, acc), do: context |> zstd_part(bin, acc) |> :lists.reverse()

  # `:zstd` gives back a rest of the input only when its output buffer is
  # full. The buffer has the size of the largest output of a block, and a part
  # completes one block at most: thus a part has no rest.
  defp zstd_part(context, part, acc) do
    {:continue, out} = :zstd.stream(context, part)
    non_empty(out) ++ acc
  end

  defp compress_end({:brotli, encoder}), do: [Encoder.finish(encoder)]

  defp compress_end({:zlib, zlib} = encoder) do
    chunks = :zlib.deflate(zlib, <<>>, :finish)
    close(encoder)
    chunks
  end

  defp compress_end({:zstd, context} = encoder) do
    {:done, chunks} = :zstd.finish(context, <<>>)
    close(encoder)
    chunks
  end

  defp close({:zlib, zlib}), do: :zlib.close(zlib)
  defp close({:zstd, context}), do: :zstd.close(context)
  defp close(_no_handle), do: :ok

  defp non_empty(<<>>), do: []
  defp non_empty(out), do: [out]

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp window_bits_for("gzip"), do: 31
  defp window_bits_for("deflate"), do: 15
  defp window_bits_for("deflate-raw"), do: -15

  defp to_binary!(chunk, ctx) when is_list(chunk) do
    raise TypeError, "#{ctx} chunk must be a binary, a Uint8Array, or an ArrayBuffer"
  end

  defp to_binary!(chunk, ctx), do: Bytes.to_binary!(chunk, ctx)
end
