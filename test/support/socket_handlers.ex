defmodule Web.Test.SocketHandlers do
  @moduledoc false

  # Handlers that accept a WebSocket, for the tests of the server side, and the
  # steps of a client on a TCP socket. The process that calls `accept/1` is the
  # test: it gets the messages.

  use Web

  alias Web.Test.WebSock

  @doc "Sends each event of the socket to `test`, as `{:event, type, event}`."
  def listen(socket, test) do
    for type <- ["open", "message", "error", "close"] do
      WebSocket.add_event_listener(socket, type, &send(test, {:event, type, &1}))
    end

    socket
  end

  @doc """
  A handler that accepts a socket with the listeners of `listen/2`. It sends
  `{:handler, pid, socket, request}`: its own process, and the socket.
  """
  def accept(protocols \\ []) do
    test = self()

    fn request, _event ->
      socket = request |> WebSocket.new(protocols) |> listen(test)
      send(test, {:handler, self(), socket, request})
      socket
    end
  end

  @doc "A handler that accepts a stream, and sends the message of `accept/1`."
  def accept_stream(options \\ []) do
    test = self()

    fn request, _event ->
      stream = WebSocketStream.new(request, options)
      send(test, {:handler, self(), stream, request})
      stream
    end
  end

  @doc "The bytes of an opening handshake. `nil` is no field."
  def handshake(port, fields \\ []) do
    fields = Map.merge(WebSock.headers(), Map.new(fields))
    lines = for {name, value} <- fields, value != nil, do: [name, ": ", value, "\r\n"]
    ["GET /chat HTTP/1.1\r\nhost: localhost:#{port}\r\n", lines, "\r\n"]
  end

  @doc "Connects a TCP socket to a server on this computer."
  def tcp(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    socket
  end

  @doc "The head of the next response, and its body or the bytes after it."
  def response(socket, bytes \\ "") do
    with [head, rest] <- String.split(bytes, "\r\n\r\n", parts: 2),
         true <- byte_size(rest) >= content_length(head) do
      {head, rest}
    else
      _more ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        response(socket, bytes <> data)
    end
  end

  defp content_length(head) do
    case Regex.run(~r/content-length: (\d+)/, head) do
      [_all, digits] -> String.to_integer(digits)
      nil -> 0
    end
  end
end
