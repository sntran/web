# A handler of TCP connections: a module with the callback `connect/2`.
# `Web` starts the listener, with no other package.
#
# The script starts the server on this machine, thus it needs no network.
#
# Usage: mix run examples/tcp_listener.exs

use Web

defmodule TcpExample.Upcase do
  use Web

  alias Web.TransformStreamDefaultController

  # The socket has a readable stream and a writable stream. The handler
  # gives a promise: the connection stays until the socket closes.
  @impl Web
  def connect(socket, _event) do
    upcase =
      TransformStream.new(%{
        transform: fn chunk, controller ->
          text = chunk |> Uint8Array.to_binary() |> String.upcase(:ascii)
          TransformStreamDefaultController.enqueue(controller, text)
        end
      })

    socket.readable
    |> ReadableStream.pipe_through(upcase)
    |> ReadableStream.pipe_to(socket.writable)
  end
end

# A free port of this machine.
{:ok, probe} = :gen_tcp.listen(0, [])
{:ok, port} = :inet.port(probe)
:ok = :gen_tcp.close(probe)

# The listener is a child of a supervisor. The option `:tls` with the
# options of `:ssl` gives a TLS server.
{:ok, _supervisor} =
  Supervisor.start_link(
    [{Web, handler: TcpExample.Upcase, hostname: "127.0.0.1", port: port}],
    strategy: :one_for_one
  )

# The client is `connect/2` of the Sockets API. `using` closes the socket
# at the end of the block.
using socket <- connect("127.0.0.1:#{port}") do
  writer = WritableStream.get_writer(socket.writable)
  reader = ReadableStream.get_reader(socket.readable)

  for text <- ["hello", "stream"] do
    await(WritableStreamDefaultWriter.write(writer, text))
    %{value: reply} = await(ReadableStreamDefaultReader.read(reader))
    IO.puts("sent #{inspect(text)}, got #{inspect(Uint8Array.to_binary(reply))}")
  end
end
