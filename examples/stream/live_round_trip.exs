# A pipeline of transform streams: compress, decompress, and decode.
#
# The script needs no network.
#
# Usage: mix run examples/stream/live_round_trip.exs

use Web

lines = for number <- 1..20, do: "heartbeat #{number}\n"

# Each `pipe_through/3` gives the readable side of the next transform
# stream. A pipe writes a chunk only when the next stream has space for it:
# this is the backpressure. Thus the pipeline does not read all the source
# at once.
compressed =
  lines
  |> ReadableStream.from()
  |> ReadableStream.pipe_through(CompressionStream.new("gzip"))

# A tee gives two branches with the same chunks: one branch counts the
# compressed bytes, and the other branch goes on through the pipeline.
[to_count, to_decode] = ReadableStream.tee(compressed)

# Each chunk of a compression stream is a `Uint8Array`.
count = Task.async(fn -> Enum.reduce(to_count, 0, &(&1.byte_length + &2)) end)

text =
  to_decode
  |> ReadableStream.pipe_through(DecompressionStream.new("gzip"))
  |> ReadableStream.pipe_through(TextDecoderStream.new())
  |> Enum.join()

IO.write(text)
IO.puts("input:      #{IO.iodata_length(lines)} bytes")
IO.puts("compressed: #{Task.await(count)} bytes")
IO.puts("same text:  #{text == Enum.join(lines)}")

# The formats, and the option `:level`: a high level gives a smaller output,
# and takes more time.
for {format, options} <- [
      {"gzip", []},
      {"gzip", [level: 9]},
      {"brotli", [level: 11]},
      {"zstd", []},
      {"zstd", [level: 19]}
    ] do
  bytes =
    lines
    |> ReadableStream.from()
    |> ReadableStream.pipe_through(CompressionStream.new(format, options))
    |> Enum.reduce(0, &(&1.byte_length + &2))

  IO.puts("#{format} #{inspect(options)}: #{bytes} bytes")
end
