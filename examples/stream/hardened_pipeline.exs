# An abort signal stops a pipeline whose source has no end.
#
# The script needs no network.
#
# Usage: mix run examples/stream/hardened_pipeline.exs

use Web

parent = self()
lines = :counters.new(1, [])

# 1. A source with no end: each pull gives one more log line. The function
#    `cancel` runs when a consumer or a pipe stops the source.
source =
  ReadableStream.new(%{
    pull: fn controller ->
      :counters.add(lines, 1, 1)
      ReadableStreamDefaultController.enqueue(controller, "#{DateTime.utc_now()} healthy\n")
    end,
    cancel: fn reason -> send(parent, {:source_cancelled, reason}) end
  })

# 2. The pipe from the source to the compression stream has a signal.
controller = AbortController.new()

consumer =
  Task.async(fn ->
    try do
      source
      |> ReadableStream.pipe_through(CompressionStream.new("gzip"), signal: controller.signal)
      |> Enum.reduce(0, fn chunk, bytes -> bytes + chunk.byte_length end)
    rescue
      # The stream gives the reason of the abort to its reader.
      error in DOMException -> {:stopped, error.name}
    end
  end)

# 3. The abort cancels the source and aborts the compression stream, with
#    the reason of the signal. With no reason, the reason is a
#    `DOMException` with the name "AbortError".
Process.sleep(300)
AbortController.abort(controller)

IO.puts("consumer: #{inspect(Task.await(consumer))}")

receive do
  {:source_cancelled, reason} ->
    IO.puts("source cancelled: #{reason.name}, after #{:counters.get(lines, 1)} lines")
after
  1_000 -> IO.puts("the source was not cancelled")
end
