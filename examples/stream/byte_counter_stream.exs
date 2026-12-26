# A response body goes to two streams that count its bytes: a writable
# stream, and a transform stream.
#
# With no argument, the script starts a small HTTP server on this machine,
# thus it needs no network. With a URL, the script fetches that URL.
#
# Usage: mix run examples/stream/byte_counter_stream.exs [url]

use Web

alias Web.TransformStreamDefaultController

defmodule ByteCounter.Server do
  # A plug for Bandit: each request gets five chunks of 1000 bytes.
  import Plug.Conn

  def init(options), do: options

  def call(conn, _options) do
    conn = send_chunked(conn, 200)

    Enum.reduce(1..5, conn, fn _index, conn ->
      {:ok, conn} = chunk(conn, String.duplicate("x", 1000))
      conn
    end)
  end
end

url =
  case System.argv() do
    [url | _rest] ->
      url

    [] ->
      {:ok, server} =
        Bandit.start_link(plug: ByteCounter.Server, ip: :loopback, port: 0, startup_log: false)

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      "http://127.0.0.1:#{port}/"
  end

IO.puts("fetch #{url}")
response = await(fetch(url))

# The body is a stream of `Uint8Array` chunks. A tee gives two branches
# with the same chunks.
[left, right] = ReadableStream.tee(response.body)

# The callbacks of a stream run in a process of the stream. Thus the counts
# are in `:counters`, which each process can change.
sink_count = :counters.new(1, [])
transform_count = :counters.new(1, [])

# 1. A writable stream. Its underlying sink is a map of functions, as in
#    the Streams Standard.
sink =
  WritableStream.new(%{
    write: fn chunk, _controller -> :counters.add(sink_count, 1, chunk.byte_length) end
  })

# 2. A transform stream. It counts each chunk, and gives the chunk to its
#    readable side with no change.
counter =
  TransformStream.new(%{
    transform: fn chunk, controller ->
      :counters.add(transform_count, 1, chunk.byte_length)
      TransformStreamDefaultController.enqueue(controller, chunk)
    end
  })

# `pipe_to/3` returns a promise at once, and the pipe runs in the
# background. Thus the script reads the two branches at the same time.
pipe = ReadableStream.pipe_to(left, sink)

text =
  right
  |> ReadableStream.pipe_through(counter)
  |> ReadableStream.pipe_through(TextDecoderStream.new())
  |> Enum.join()

await(pipe)

IO.puts("text:            #{String.length(text)} characters")
IO.puts("writable stream: #{:counters.get(sink_count, 1)} bytes")
IO.puts("transform:       #{:counters.get(transform_count, 1)} bytes")
