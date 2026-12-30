defmodule Web.WebSocketStream do
  @moduledoc ~S"""
  A client of the WebSocket protocol with streams, as `WebSocketStream` of
  the WebSockets Standard.

  The interface is in the pull request whatwg/websockets#48 of the
  Standard, with `Web.WebSocketError`. The pull request is not merged: the
  interface can change.

      stream = Web.WebSocketStream.new("wss://example.com/chat", protocols: ["chat.v1"])
      %{readable: readable, writable: writable} = Web.await(stream.opened)

      writer = Web.WritableStream.get_writer(writable)
      Web.await(Web.WritableStreamDefaultWriter.write(writer, "hello"))

      for message <- readable do
        IO.inspect(message)
      end

      Web.await(stream.closed)
      #=> %{close_code: 1000, reason: ""}

  `Web.WebSocket` gives the same connection with events. The connection,
  the handshake, the extension `permessage-deflate`, the proxy, the
  settings, and the closing handshake are the same: see `Web.WebSocket`.

  A handler accepts a WebSocket with its request in the place of the URL,
  and gives the object as its response: see "The server side" in
  `Web.WebSocket`. `opened` fulfils after the response.

      def fetch(request, event) do
        stream = Web.WebSocketStream.new(request)

        echo =
          Web.Promise.then(stream.opened, fn %{readable: readable, writable: writable} ->
            Web.ReadableStream.pipe_to(readable, writable)
          end)

        # The end of the connection rejects the promise of the pipe.
        Web.ExtendableEvent.wait_until(event, Web.Promise.catch(echo, fn _end -> nil end))
        stream
      end

  ## The fields

    * `url` - the URL, as `Web.WebSocket.url/1` gives it;
    * `opened` - a `Web.Promise` that fulfils when the connection is
      established, with a map `WebSocketOpenInfo`: `:readable`,
      `:writable`, `:extensions`, and `:protocol`. It rejects with a
      `Web.WebSocketError` when the connection fails, and with the reason
      of the signal when the signal aborts the handshake;
    * `closed` - a `Web.Promise` that fulfils when the connection closed
      cleanly, with a map `WebSocketCloseInfo`: `:close_code` and
      `:reason`, from the close frame of the server. It rejects with a
      `Web.WebSocketError` when the connection did not close cleanly: its
      `close_code` is 1006 when no close frame of the server came.

  The fields `address` and `cells` are private.

  ## The streams

  The readable side is a `Web.ReadableStream` with one chunk for each
  message: a string for a text message, and a `Web.Uint8Array` for a
  binary message. The socket reads the next message from the network only
  when the stream wants a chunk: a stream with no reader keeps one
  message, and the server waits. A cancel of the readable side closes the
  socket.

  The writable side is a `Web.WritableStream` with one message for each
  chunk: a string is a text message, and a `Web.Uint8Array` or a
  `Web.ArrayBuffer` is a binary message. A write is complete when the
  bytes left the process, thus a slow peer makes the writes wait. A close
  of the writable side closes the socket. A write after the start of the
  closing handshake sends nothing.

  A cancel of the readable side and an abort of the writable side with a
  `Web.WebSocketError` send its `close_code` and its `reason` in the close
  frame. A different reason sends a close frame with no payload.

  When the connection closed cleanly, the readable side closes, and the
  writable side gets an `InvalidStateError`. Else the two sides get the
  `Web.WebSocketError` of `closed`. A message that is larger than the
  setting `web_socket_max_message_size` fails the connection: see
  `Web.WebSocket`.

  ## Processes

  A socket has one process, with one more linked process that connects
  and then sends the bytes. The readable side and the writable side have
  their processes, as each stream of the library, and the two promises
  are two processes. A message of the network costs one message of the
  socket, and three messages for the chunk: the pull of the stream, the
  enqueue, and the end of the pull. The process of the socket takes the
  writes, the pulls, and `close/2` only from the streams and the promises
  of the socket, as `Web.WebSocket` does for its requests.

  ## Lifetime

  As `Web.WebSocket`: the socket stays until the connection closed, or
  until its holder stops. The streams and the promises belong to the
  holder.

  The promises `opened` and `closed` have the lifetime of each
  `Web.Promise`: after the first `Web.await/1`, a promise keeps its
  outcome for the linger time (`config :web, linger: ms`), and then
  stops. Keep the awaited value, not the promise, when you need the value
  later.
  """

  alias Web.Internal.WebSocket, as: Engine
  alias Web.Internal.WebSocket.Accept
  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Handshake
  alias Web.Promise

  @enforce_keys [:address, :url, :opened, :closed, :cells]
  defstruct [:address, :url, :opened, :closed, :cells]

  @typedoc "A socket with streams."
  @type t :: %__MODULE__{
          address: pid() | nil,
          url: String.t(),
          opened: Promise.t(),
          closed: Promise.t(),
          cells: :atomics.atomics_ref()
        }

  @doc """
  Makes a socket for the URL, and starts the connection, as the
  constructor `new WebSocketStream(url, options)`.

  The URL is a string or a `Web.URL`, as for `Web.WebSocket.new/2`. The
  process that calls this function is the holder of the socket. It can also be
  the `Web.Request` of a handler: see "The server side" in `Web.WebSocket`.

  ## Options

  The members of `WebSocketStreamOptions`, as a keyword list or a map:

    * `:protocols` - a list of subprotocols. The default is `[]`;
    * `:signal` - a `Web.AbortSignal`. Its abort before the connection is
      established fails the connection, and the two promises reject with
      its reason. Its abort later has no effect: the signal keeps the
      abort algorithm of the stream only until the end of the opening
      handshake.

  Raises `Web.DOMException` with the name `SyntaxError` for a URL or a
  subprotocol that is not valid: see `Web.WebSocket.new/2`. Raises
  `Web.TypeError` for an option that is not valid, and `ArgumentError` for
  a value of the setting `web_socket_max_message_size`,
  `headers_timeout`, or `pool_idle_timeout` that is not valid.

  ## Examples

      iex> stream = Web.WebSocketStream.new("http://localhost:1/chat")
      iex> stream.url
      "ws://localhost:1/chat"
      iex> rejection = Web.await(Web.Promise.catch(stream.opened, & &1))
      iex> match?(%Web.WebSocketError{}, rejection)
      true
  """
  @spec new(String.t() | Web.URL.t() | Web.Request.t(), keyword() | map()) :: t()
  def new(url, options \\ [])

  def new(%Web.Request{} = request, options) do
    {protocols, signal} = options!(options)
    protocols = Handshake.protocols!(protocols)
    handshake = Accept.handshake!(request, protocols)
    url = Handshake.url!(request.url)
    # The promises belong to the process of the handler, as the socket.
    Promise.with_owner(handshake.holder, fn -> new(url, protocols, signal, handshake) end)
  end

  def new(url, options) do
    url = Handshake.url!(url)
    {protocols, signal} = options!(options)
    new(url, Handshake.protocols!(protocols), signal, nil)
  end

  # `handshake` is the handshake of a request of a handler, or `nil`.
  defp new(url, protocols, signal, handshake) do
    if Web.AbortSignal.aborted?(signal) do
      # The same checks as a socket that starts.
      _limit = Engine.max_message_size!()
      _time = Web.Application.headers_timeout()
      _idle = Web.Application.pool_idle_timeout()
      reason = Web.AbortSignal.reason(signal)
      opened = Promise.reject(reason)
      closed = Promise.reject(reason)
      handle(nil, url, opened, closed, Engine.aborted_cells())
    else
      start(url, protocols, signal, handshake)
    end
  end

  defp start(url, protocols, signal, handshake) do
    # The constructor marks the opened promise and the closed promise as
    # handled: their rejection has no report. They have the linger time of
    # each promise: see "Lifetime".
    {opened, resolve_opened, reject_opened} = Promise.__with_resolvers__(handled: true)
    {closed, resolve_closed, reject_closed} = Promise.__with_resolvers__(handled: true)

    promises = %{
      resolve_opened: resolve_opened,
      reject_opened: reject_opened,
      resolve_closed: resolve_closed,
      reject_closed: reject_closed
    }

    {pid, cells} =
      if handshake,
        do: Engine.start_accepted(:stream, url, protocols, handshake, promises),
        else: Engine.start(:stream, url, protocols, self(), promises)

    # The abort steps of the signal. A signal that aborted after the check
    # runs them now. The algorithm belongs to the engine, and leaves the
    # signal at the end of the opening handshake: see
    # `Engine.watch_handshake/3`.
    if signal do
      algorithm = {Engine, :abort_handshake, [pid, cells, promises, signal]}

      case Web.AbortSignal.__add_algorithm__(signal, algorithm, pid, make_ref()) do
        {:ok, handle} ->
          Engine.watch_handshake(pid, cells, handle)

        # A different process aborted the signal between the check and the
        # add: a test cannot make it at a known time.
        # coveralls-ignore-start
        :aborted ->
          Engine.abort_handshake(pid, cells, promises, signal)
          # coveralls-ignore-stop
      end
    end

    handle(pid, url, opened, closed, cells)
  end

  defp handle(pid, url, opened, closed, cells) do
    %__MODULE__{
      address: pid,
      url: Web.URL.href(url),
      opened: opened,
      closed: closed,
      cells: cells
    }
  end

  defp options!(options) when is_list(options) or is_map(options) do
    protocols =
      case get(options, :protocols) do
        nil ->
          []

        protocols when is_list(protocols) ->
          Enum.map(protocols, &protocol!/1)

        protocols ->
          raise Web.TypeError, "The option protocols must be a list, got: #{inspect(protocols)}"
      end

    signal =
      case get(options, :signal) do
        nil ->
          nil

        %Web.AbortSignal{} = signal ->
          signal

        signal ->
          raise Web.TypeError, "The option signal must be an AbortSignal, got: #{inspect(signal)}"
      end

    {protocols, signal}
  end

  defp options!(options) do
    raise Web.TypeError, "The options must be a keyword list or a map, got: #{inspect(options)}"
  end

  defp get(options, key) when is_list(options), do: Keyword.get(options, key)
  defp get(options, key), do: Map.get(options, key)

  defp protocol!(protocol) when is_binary(protocol), do: protocol

  defp protocol!(protocol) do
    raise Web.TypeError, "A subprotocol must be a string, got: #{inspect(protocol)}"
  end

  @doc """
  Closes the socket, as `close(closeInfo)`. Returns `:ok`.

  ## Options

  The members of `WebSocketCloseInfo`, as a keyword list or a map:

    * `:close_code` - an integer from 0 to 65535 (`[EnforceRange] unsigned
      short`), or `nil` for no code;
    * `:reason` - a string. The default is `""`. A reason with no code
      sends the code 1000.

  Before the connection is established, the connection fails, and the
  code and the reason have no effect. When the connection is open, the
  closing handshake starts. Then the promise `closed` settles. In the
  other states, the function has no effect.

  Raises `Web.DOMException` with the name `InvalidAccessError` for a code
  that is not 1000 or from 3000 to 4999, and with the name `SyntaxError`
  for a reason of more than 123 bytes in UTF-8. Raises `Web.TypeError`
  for a code that is not an integer from 0 to 65535.
  """
  @spec close(t(), keyword() | map()) :: :ok
  def close(%__MODULE__{} = stream, close_info \\ []) do
    {code, reason} = Engine.close_info!(close_info)
    Engine.close(stream.address, stream.cells, Frame.close_payload(code, reason))
  end
end

defimpl Inspect, for: Web.WebSocketStream do
  # The URL of the socket can have a password. The output has the fixed text
  # `[REDACTED]` in its place: see `Web.Internal.Secret`. The struct keeps
  # the password.
  def inspect(stream, opts), do: Inspect.Any.inspect(Web.Internal.Secret.term(stream), opts)
end
