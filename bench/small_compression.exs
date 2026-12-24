# The cost of the compression of a small body and of many files, compared
# with a direct use of `:zlib`:
#
#     mix run bench/small_compression.exs
#
# Each case compresses with gzip and reads all the output. The source has
# its bytes in memory, or it is a stream that a process writes.
use Web

alias Web.ReadableStreamDefaultReader, as: Reader
alias Web.WritableStreamDefaultWriter, as: Writer

defmodule Bench.SmallCompression do
  def zlib(chunks) do
    zlib = :zlib.open()
    :ok = :zlib.deflateInit(zlib, :default, :deflated, 31, 8, :default)
    output = Enum.map(chunks, &:zlib.deflate(zlib, &1))
    size = IO.iodata_length([output | :zlib.deflate(zlib, <<>>, :finish)])
    :zlib.close(zlib)
    size
  end

  def memory(chunks), do: chunks |> ReadableStream.from() |> gzip()

  # A different process writes the chunks to a transform stream.
  def process(chunks) do
    %{readable: readable, writable: writable} = TransformStream.new()

    spawn(fn ->
      writer = WritableStream.get_writer(writable)

      for chunk <- chunks do
        await(Writer.ready(writer))
        Writer.write(writer, chunk)
      end

      await(Writer.close(writer))
    end)

    gzip(readable)
  end

  defp gzip(stream) do
    stream
    |> ReadableStream.pipe_through(CompressionStream.new("gzip"))
    |> ReadableStream.get_reader()
    |> read(0)
  end

  defp read(reader, size) do
    case await(Reader.read(reader)) do
      %{done: true} -> size
      %{value: chunk} -> read(reader, size + chunk.byte_length)
    end
  end

  # The median time of one call, in microseconds.
  def median(count, fun) do
    for _warm_up <- 1..max(div(count, 3), 2), do: fun.()
    times = for _call <- 1..count, do: fun |> :timer.tc() |> elem(0)
    times |> Enum.sort() |> Enum.at(div(count, 2))
  end
end

:rand.seed(:exsss, {1, 2, 3})
words = for _word <- 1..3000, do: Base.encode16(:rand.bytes(3))

file = fn ->
  1..5000 |> Enum.map_join(" ", fn _index -> Enum.random(words) end) |> binary_part(0, 33_000)
end

cases = [
  {"96 bytes", [String.duplicate("hello world ", 8)], 400},
  {"33 KB", [file.()], 150},
  {"100 files of 33 KB", for(_file <- 1..100, do: file.()), 15}
]

for {name, chunks, count} <- cases do
  views = Enum.map(chunks, &Uint8Array.from/1)
  zlib = Bench.SmallCompression.median(count, fn -> Bench.SmallCompression.zlib(chunks) end)
  memory = Bench.SmallCompression.median(count, fn -> Bench.SmallCompression.memory(views) end)
  process = Bench.SmallCompression.median(count, fn -> Bench.SmallCompression.process(views) end)

  IO.puts(
    "#{name}: :zlib #{zlib} us, source in memory #{memory} us, source with a process #{process} us"
  )
end
