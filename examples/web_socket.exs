# `Web.WebSocket` with events, and `Web.WebSocketStream` with streams,
# against a WebSocket server on this machine.
#
# The script starts the server with Bandit, thus it needs no network.
#
# Usage: mix run examples/web_socket.exs

use Web

defmodule WebSocketExample.Upcase do
  # A WebSock handler for the server: it sends each text message back in
  # upper case, and each binary message back with no change.
  @behaviour WebSock

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_in({text, opcode: :text}, state), do: {:push, {:text, String.upcase(text)}, state}
  def handle_in({bytes, opcode: :binary}, state), do: {:push, {:binary, bytes}, state}

  @impl true
  def handle_info(_message, state), do: {:ok, state}
end

defmodule WebSocketExample.Server do
  # A plug for Bandit: it upgrades each request to a WebSocket, with the
  # extension `permessage-deflate`.
  def init(options), do: options

  def call(conn, _options) do
    Plug.Conn.upgrade_adapter(conn, :websocket, {WebSocketExample.Upcase, [], compress: true})
  end
end

{:ok, server} =
  Bandit.start_link(plug: WebSocketExample.Server, ip: :loopback, port: 0, startup_log: false)

{:ok, {_address, port}} = ThousandIsland.listener_info(server)
url = "ws://127.0.0.1:#{port}/chat"
parent = self()

# 1. `WebSocket`: the socket fires its events in its own process. Add the
#    listeners just after `new/2`.
socket = WebSocket.new(url)

WebSocket.onopen(socket, fn _event -> WebSocket.send(socket, "hello") end)

WebSocket.onmessage(socket, fn event ->
  send(parent, {:message, event.data})
  WebSocket.close(socket, 1000, "done")
end)

# The close event has the code and the reason of the close frame of the
# server.
WebSocket.onclose(socket, fn event ->
  send(parent, {:close, event.code, event.reason, event.was_clean})
end)

receive do: ({:message, data} -> IO.puts("WebSocket message: #{inspect(data)}"))

receive do
  {:close, code, reason, clean} ->
    IO.puts("WebSocket close: code #{code}, reason #{inspect(reason)}, clean #{clean}")
end

# 2. `WebSocketStream`: the promise `opened` gives a readable stream and a
#    writable stream. A text message is a string, and a binary message is
#    a `Uint8Array`.
stream = WebSocketStream.new(url)
%{readable: readable, writable: writable, extensions: extensions} = await(stream.opened)
IO.puts("WebSocketStream extensions: #{inspect(extensions)}")

# The socket reads the next message from the network only when the
# readable side wants a chunk: a slow reader slows the server.
writer = WritableStream.get_writer(writable)
reader = ReadableStream.get_reader(readable)

for message <- ["one", "two", Uint8Array.from(<<1, 2, 3>>)] do
  await(WritableStreamDefaultWriter.write(writer, message))
  %{value: reply} = await(ReadableStreamDefaultReader.read(reader))
  IO.puts("WebSocketStream reply: #{inspect(reply)}")
end

# The promise `closed` gives the close code and the reason of the close
# frame of the server.
WebSocketStream.close(stream, close_code: 1000, reason: "done")
IO.puts("WebSocketStream closed: #{inspect(await(stream.closed))}")
