# A proxy gets a multipart upload of 1 GiB, takes the file from the form,
# and sends the file to an upstream server. The file is a stream from the
# start to the end, thus the memory stays flat.
#
# The script starts the upstream server on this machine, thus it needs no
# network.
#
# Usage: mix run examples/streaming_upload_proxy.exs

use Web

alias Web.TransformStreamDefaultController

defmodule UploadProxy.Upstream do
  # A plug for Bandit: it reads the body of the request in parts of 1 MiB,
  # and answers with the number of bytes.
  import Plug.Conn

  def init(options), do: options

  def call(conn, _options) do
    {conn, bytes} = count(conn, 0)
    send_resp(conn, 200, Integer.to_string(bytes))
  end

  defp count(conn, bytes) do
    case read_body(conn, length: 1_048_576) do
      {:more, data, conn} -> count(conn, bytes + byte_size(data))
      {:ok, data, conn} -> {conn, bytes + byte_size(data)}
    end
  end
end

defmodule UploadProxy do
  @boundary "upload-boundary"
  @chunk_bytes 1_048_576
  @chunk_count 1024

  # The body of the upload that the proxy gets: a stream that makes the
  # multipart body chunk by chunk. A pull of the stream gives the next
  # chunk, thus the 1 GiB is never in memory.
  def upload_body do
    parts =
      Stream.concat([
        [
          "--#{@boundary}\r\n",
          ~s(Content-Disposition: form-data; name="destination"\r\n\r\n),
          "archive\r\n",
          "--#{@boundary}\r\n",
          ~s(Content-Disposition: form-data; name="payload"; filename="payload.bin"\r\n),
          "Content-Type: application/octet-stream\r\n\r\n"
        ],
        Stream.map(1..@chunk_count, fn _index -> :binary.copy("a", @chunk_bytes) end),
        ["\r\n--#{@boundary}--\r\n"]
      ])

    ReadableStream.from(parts)
  end

  def content_type, do: "multipart/form-data; boundary=#{@boundary}"

  # A transform stream that gives each chunk with no change, and prints the
  # memory of the VM after each 256 MiB.
  def progress do
    bytes = :counters.new(1, [])

    TransformStream.new(%{
      transform: fn chunk, controller ->
        before = :counters.get(bytes, 1)
        :counters.add(bytes, 1, chunk.byte_length)
        now = :counters.get(bytes, 1)

        if div(now, 268_435_456) > div(before, 268_435_456) do
          IO.puts("sent #{div(now, 1_048_576)} MiB, memory #{memory()}")
        end

        TransformStreamDefaultController.enqueue(controller, chunk)
      end
    })
  end

  def memory, do: "#{div(:erlang.memory(:total), 1_048_576)} MiB"
end

{:ok, server} =
  Bandit.start_link(plug: UploadProxy.Upstream, ip: :loopback, port: 0, startup_log: false)

{:ok, {_address, port}} = ThousandIsland.listener_info(server)
IO.puts("start: memory #{UploadProxy.memory()}")

# 1. The proxy gets the upload as a request with a stream body. A request
#    with a stream body needs `duplex: "half"`, as the Fetch Standard
#    specifies.
upload =
  Request.new("http://proxy.example/upload",
    method: "POST",
    headers: %{"content-type" => UploadProxy.content_type()},
    body: UploadProxy.upload_body(),
    duplex: "half"
  )

# 2. The form reads the body as the code asks for its entries. A field
#    that is text is a string. A field with a file name is a `Web.File`:
#    its bytes stay in the body until a process reads its stream.
form = await(Request.form_data(upload))
destination = FormData.get(form, "destination")
IO.puts("destination: #{destination}")

%File{} = file = FormData.get(form, "payload")
IO.puts("file: #{file.name}, type #{file.type}")

# 3. The proxy sends the stream of the file as the body of a new request.
#    The destination comes from the client: the proxy encodes it as one
#    path segment, as `encodeURIComponent`, and refuses "." and "..".
#    Without this, a value such as "../admin?x=1" changes the path and the
#    query of the request to the upstream server.
segment = URI.encode(destination, &URI.char_unreserved?/1)

if segment in ["", ".", ".."] do
  raise ArgumentError, "the destination #{inspect(destination)} is not one path segment"
end

response =
  await(
    fetch("http://127.0.0.1:#{port}/#{segment}",
      method: "POST",
      headers: %{"content-type" => file.type},
      body: file |> File.stream() |> ReadableStream.pipe_through(UploadProxy.progress()),
      duplex: "half"
    )
  )

IO.puts("upstream got #{await(Response.text(response))} bytes")
IO.puts("end: memory #{UploadProxy.memory()}")
