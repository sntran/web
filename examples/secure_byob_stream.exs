# A byte stream with a BYOB reader ("bring your own buffer"): the consumer
# gives the buffer, and the source writes its bytes into that buffer.
#
# The script needs no network.
#
# Usage: mix run examples/secure_byob_stream.exs

use Web

defmodule ByobExample do
  @total_bytes 4 * 1_048_576
  @view_bytes 65_536

  def run do
    sent = :counters.new(1, [])

    # A byte stream (`type: "bytes"`). Each pull gets the BYOB request of
    # the read that waits. The request has a view of the buffer that the
    # consumer gave.
    stream =
      ReadableStream.new(%{
        type: "bytes",
        pull: fn controller -> pull(controller, sent) end
      })

    reader = ReadableStream.get_reader(stream, mode: "byob")
    view = Uint8Array.new(ArrayBuffer.new(@view_bytes))
    {reads, bytes} = drain(reader, view, 0, 0)

    IO.puts("reads=#{reads} bytes=#{bytes}")
    ReadableStreamBYOBReader.release_lock(reader)
  end

  # The source writes into the view of the request, and does not make a
  # chunk. At the end, it closes the stream, and responds with 0 bytes:
  # the read that waits gets its buffer back.
  defp pull(controller, sent) do
    case ReadableByteStreamController.byob_request(controller) do
      %ReadableStreamBYOBRequest{} = request ->
        view = ReadableStreamBYOBRequest.view(request)
        size = min(view.byte_length, @total_bytes - :counters.get(sent, 1))

        if size == 0 do
          ReadableByteStreamController.close(controller)
          ReadableStreamBYOBRequest.respond(request, 0)
        else
          :counters.add(sent, 1, size)
          ReadableStreamBYOBRequest.respond(request, :binary.copy(<<?a>>, size))
        end

      # A default read has no BYOB request. This consumer does no default
      # read.
      nil ->
        :ok
    end
  end

  defp drain(reader, view, reads, bytes) do
    case await(ReadableStreamBYOBReader.read(reader, view)) do
      %{done: true} ->
        {reads, bytes}

      %{done: false, value: %Uint8Array{} = value} ->
        # A BYOB read moves the buffer into the stream: the buffer that the
        # consumer gave is now detached. The result has a new view of a
        # buffer of the same length. The next read uses that buffer.
        true = ArrayBuffer.detached?(view.buffer)
        @view_bytes = ArrayBuffer.byte_length(value.buffer)

        if reads < 3, do: IO.puts("read=#{reads + 1} bytes=#{value.byte_length}")
        drain(reader, Uint8Array.new(value.buffer), reads + 1, bytes + value.byte_length)
    end
  end
end

ByobExample.run()
