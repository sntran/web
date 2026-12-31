defmodule Web.WebSocket do
  @moduledoc ~S"""
  A client of the WebSocket protocol (RFC 6455), as `WebSocket` of the
  WebSockets Standard. In a handler, it is also the server side of a
  connection: see "The server side".

      socket = Web.WebSocket.new("wss://example.com/chat", ["chat.v1"])

      Web.WebSocket.onopen(socket, fn _event ->
        Web.WebSocket.send(socket, "hello")
      end)

      Web.WebSocket.onmessage(socket, fn event ->
        IO.puts("#{event.origin}: #{inspect(event.data)}")
      end)

      Web.WebSocket.onclose(socket, fn event ->
        IO.puts("closed: #{event.code} #{event.reason} (clean: #{event.was_clean})")
      end)

      # Later:
      Web.WebSocket.close(socket, 1000, "done")

  `Web.WebSocketStream` gives the same connection with streams.

  ## The connection

  `new/2` starts the connection at once. With the default setting
  `http_protocols: [:http1]`, each socket has a new TCP or TLS connection:
  a socket does not use the connection pool of `Web.fetch/2`. With HTTP/2,
  a socket can be a tunnel of the extended `CONNECT` (RFC 8441) on the
  shared HTTP/2 connection of its origin: see the settings below. On
  HTTP/1.1, the opening handshake is a request, as `fetch` sends it,
  with the header fields of the Standard (`Upgrade`, `Connection`,
  `Sec-WebSocket-Key`, `Sec-WebSocket-Version`,
  `Sec-WebSocket-Protocol`, and `Sec-WebSocket-Extensions`). The library
  has no document and no cookie store: the request has no `Origin` and no
  `Cookie`. A TLS connection offers only HTTP/1.1 with ALPN.

  The connection fails when the response is not the status 101 (a
  redirect too), or when a check of RFC 6455 fails: `Upgrade`,
  `Connection`, `Sec-WebSocket-Accept`, the extensions, and the
  subprotocol. With subprotocols, the server must select one of them.

  The opening handshake is a fetch. Thus a URL with a bad port of the
  Fetch Standard fails the connection with no connect, as for
  `Web.fetch/2`: `new/2` does not raise. For a URL with a user or a
  password, the first request has no `Authorization`. A response with the
  status 401 then gives one new request with `Authorization: Basic` and
  the user and the password of the URL (the "authentication fetch" of the
  Fetch Standard), on a new connection or on a new tunnel of HTTP/2. A
  second 401 fails the connection. On `ws:`, the connection has no TLS:
  the user and the password go over the network as cleartext, as for a
  fetch of an `http:` URL. The Standards permit it: put credentials only
  in a `wss:` URL.

  The socket offers the extension `permessage-deflate` (RFC 7692), as the
  browsers do, and accepts each parameter of the RFC in the response.
  `extensions/1` then gives the extension and its parameters. The socket
  makes its compression context (approximately 256 KiB of zlib) when it
  sends its first message.

  The socket answers each ping of the server with a pong. While the pong
  waits for a server that does not read, the socket sends one pong for
  the last ping that came, as RFC 6455 permits (section 5.5.3).

  ## Events

    * `open` - a `Web.Event`, when the connection is established;
    * `message` - a `Web.MessageEvent` for each message. `data` is a
      string for a text message. For a binary message, it is a `Web.Blob`
      or a `Web.ArrayBuffer`, as `binary_type/1` gives when the event
      fires. `origin` is the origin of the URL;
    * `error` - a `Web.Event`, when the connection failed, before `close`;
    * `close` - a `Web.CloseEvent`, when the connection closed:
      `was_clean`, `code`, and `reason`. A connection that closed with no
      close frame of the server has the code 1006.

  The ready state and the events come in the sequence of the Standard: one
  `open`, the messages while the ready state is `open/0`, and one `close`.
  A connection that fails gives no `open`, and gives `error` before
  `close`. The events of the socket have `is_trusted: true`.

  ## Listeners

  The socket fires its events in its process, one event at a time. The
  same process reads the connection, and it reads the next bytes only
  after the listeners of the earlier messages returned. Thus a slow
  listener slows the server. A function of this module that a different
  process calls during a slow listener, such as `add_event_listener/4`,
  waits for that listener too. Only the attributes, `send/2`, and
  `close/3` do not wait. A listener can call each function of this
  module, also on its socket. A value that a listener throws goes to the
  log, and the socket continues.

  `new/2` starts the connection at once: add the listeners just after it.
  An event that fires before a listener is added does not go to that
  listener. In a browser, the events come in later tasks, after the script
  that made the socket.

  ## Sends

  `send/2` does not wait for the network. A different process sends the
  bytes, thus a slow peer does not stop the reads. `buffered_amount/1`
  gives the bytes of the messages that did not leave the process yet.

  `send/2` and `close/3` need the socket: the process of the socket
  ignores such a request from a process that has only its pid, for
  example from the children of a supervisor. Thus such a process cannot
  send a frame, close the connection, or change `buffered_amount/1`.

  ## The close

  `close/3` starts the closing handshake: the socket sends a close frame,
  and waits for the close frame of the server, then for the server to
  close the TCP connection. The socket waits 60 seconds at most for the
  close frame, and 2 seconds at most for the TCP close. A close during
  the connect fails the connection.

  ## The server side

  A handler of the plug `Web` accepts a WebSocket with its request in the
  place of the URL, and gives the socket as its response:

      def fetch(request, _event) do
        socket = Web.WebSocket.new(request, ["chat.v1"])

        Web.WebSocket.onmessage(socket, fn event ->
          Web.WebSocket.send(socket, event.data)
        end)

        socket
      end

  The Standard has no server side: the socket has the same functions and
  events. The differences are:

    * The connection opens after the handler gave the socket. A handler that
      gives a different response closes the socket.
    * The HTTP server must be Bandit or Cowboy (with `Plug.Cowboy`), with
      HTTP/1.1.
    * `protocol/1` is the first subprotocol of the client that is in
      `protocols`, or an empty string. There are no extensions.
    * `url/1` is the URL of the request, with `ws:` or `wss:`.
    * The holder of the socket is the process of the handler, which stays
      until the connection closed. When it stops before, the client gets the
      code 1011, or the code 1001 for a stop with the reason `:shutdown`.
    * Bandit does not tell the status code and the reason of the close frame
      of the client: the event `close` has the code 1005. After `close/3`, it
      has the code of `close/3`. Cowboy tells them. `close/1` sends the code
      1000.
    * The settings of a client have no effect, other than
      `web_socket_max_message_size`. The three settings with the prefix
      `web_socket_` are also options of the plug `Web`, for the sockets of
      one handler: an option has precedence over its setting.

  `new/2` checks the opening handshake, and the origin of the page:

    * `Web.TypeError` for a request that does not ask for a WebSocket, that is
      not valid, or that did not come from a server;
    * `Web.DOMException` with the name `SecurityError` for a page of a
      different origin. The setting `web_socket_origins`, or the option of the
      plug with this name, permits an origin.

  A handler that does not catch the error gives the status 426, 400, or 403.
  The guide [WebSockets](websockets.md) has the details.

  ## Lifetime

  The VM cannot tell when a socket has no more references. A socket stays
  until its connection closed and its event `close` fired, or until its
  holder stops. The holder is the process that made the socket. When the
  holder stops, the socket fires no more events: a connection that is not
  established closes, and an open connection starts the closing handshake
  with no status code, as the section "Garbage collection" of the Standard
  says. A socket of a handler sends a status code: see "The socket of a
  handler". After the close, the process of the socket stops: a listener that
  is added then never runs, and the attributes keep their last values.
  Close a socket when the work is complete, or use `Web.using/2`.

  ## Settings

    * `config :web, connect_timeout: ms` - the time to connect: the look-up
      of the name, the connect, the proxy, and the TLS handshake;
    * `config :web, receive_timeout: ms` and
      `config :web, headers_timeout: ms` - the shorter of the two is the
      time for the response of the opening handshake, from the send of the
      request, also with the request of an authentication fetch. An
      interim response (1xx) does not start the time again, also when the
      server sends with no gap. An open connection has no time limit;
    * `config :web, tls_options: [...]` - the options of `:ssl` for a
      `wss:` connection: see `Web.Socket`;
    * `config :web, proxy: ...` - the HTTP proxy, as for `Web.fetch/2`. A
      `ws:` connection uses the proxy of `http:`, and a `wss:` connection
      the proxy of `https:`. A connection through a proxy is always a
      tunnel (the method `CONNECT`);
    * `config :web, http_protocols: [...]` - the HTTP versions, as for
      `Web.fetch/2`. `[:http1]` (the default) uses HTTP/1.1. `[:http2]`
      opens a tunnel of the extended `CONNECT` on the shared HTTP/2
      connection of the origin: a `ws:` URL uses HTTP/2 with no TLS, and a
      `wss:` URL uses TLS with ALPN `h2`. `[:http1, :http2]` opens a tunnel
      only when the origin has a shared HTTP/2 connection already: a
      `Web.fetch/2` of a `https:` URL of the origin makes it when the
      server selects HTTP/2. A server with no extended `CONNECT` gets the
      opening handshake of HTTP/1.1;
    * `config :web, web_socket_max_message_size: bytes` - the largest size
      of a message from the server: a positive integer, or `:infinity`.
      The default is 67108864 (64 MiB). The size is the size of the bytes
      after the reassembly of the fragments and after the decompression
      (for a text, its UTF-8 bytes). A larger message fails the connection
      with the status code 1009 ("Message Too Big"): the events `error`
      and `close` (with the code 1006). The socket does not keep the bytes
      of such a message: it refuses a frame at its header, and it stops
      the decompression at the limit. The socket reads the setting when it
      starts. The messages that the client sends have no limit. For a
      socket of a handler, it is the limit of the messages of the client;
    * `config :web, web_socket_origins: [...]` - for the sockets of the
      handlers: the origins, other than the origin of the server, whose
      pages can open a socket, or `:all`. The default is `[]`;
    * `config :web, web_socket_idle_timeout: ms` - for the sockets of the
      handlers: the time with no bytes from the client that closes the
      connection, or `:infinity`. The default is 60000. The server sends a
      ping two times in this time.
  """

  import Kernel, except: [send: 2]

  use Web.EventTarget

  alias Web.Internal.Bytes
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.WebSocket, as: Engine
  alias Web.Internal.WebSocket.Accept
  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Handshake

  @enforce_keys [:address, :url, :protocols, :cells]
  defstruct [:address, :url, :protocols, :cells]

  @typedoc "A callback for an event of the socket."
  @type callback ::
          (Web.Event.t() | Web.MessageEvent.t() | Web.CloseEvent.t() -> any()) | (-> any())

  @typedoc """
  A handle to one socket. The fields are private: use `url/1`,
  `ready_state/1`, `protocol/1`, and the other attributes.
  """
  @type t :: %__MODULE__{
          address: pid(),
          url: String.t(),
          protocols: [String.t()],
          cells: :atomics.atomics_ref()
        }

  @doc """
  Makes a socket for the URL, and starts the connection, as the
  constructor `new WebSocket(url, protocols)`.

  The URL is a string or a `Web.URL`. The library has no document, thus no
  base URL: the URL must be absolute. `http:` becomes `ws:`, and `https:`
  becomes `wss:`. `protocols` is a subprotocol, or a list of subprotocols.
  The process that calls this function is the holder of the socket.

  With the `Web.Request` of a handler in the place of the URL, the socket is
  the server side of the connection: see "The server side".

  Raises `Web.DOMException` with the name `SyntaxError` for a URL that is
  not valid, for a scheme that is not `ws:` or `wss:`, for a URL with a
  fragment, and for a subprotocol that is not a token or that occurs two
  times. Raises `Web.TypeError` for subprotocols that are not strings.
  Raises `ArgumentError` for a value of the setting
  `web_socket_max_message_size`, `headers_timeout`, or `pool_idle_timeout`
  that is not valid.

  ## Examples

      iex> socket = Web.WebSocket.new("http://localhost:1/chat")
      iex> Web.WebSocket.url(socket)
      "ws://localhost:1/chat"
      iex> Web.WebSocket.close(socket)
      :ok

      iex> Web.WebSocket.new("/chat")
      ** (Web.DOMException) The URL is not valid: "/chat"
  """
  @spec new(String.t() | Web.URL.t() | Web.Request.t(), String.t() | [String.t()]) :: t()
  def new(url, protocols \\ [])

  def new(%Web.Request{} = request, protocols) do
    protocols = Handshake.protocols!(protocols!(protocols))
    handshake = Accept.handshake!(request, protocols)
    url = Handshake.url!(request.url)
    {pid, cells} = Engine.start_accepted(:socket, url, protocols, handshake)
    Engine.handle(pid, url, protocols, cells)
  end

  def new(url, protocols) do
    url = Handshake.url!(url)
    protocols = Handshake.protocols!(protocols!(protocols))
    {pid, cells} = Engine.start(:socket, url, protocols, self())
    Engine.handle(pid, url, protocols, cells)
  end

  defp protocols!(protocol) when is_binary(protocol), do: [protocol]

  defp protocols!(protocols) when is_list(protocols) do
    if Enum.all?(protocols, &is_binary/1),
      do: protocols,
      else: protocols!(nil)
  end

  defp protocols!(protocols) do
    raise Web.TypeError,
          "The subprotocols must be a string or a list of strings, got: #{inspect(protocols)}"
  end

  @doc """
  Returns the URL of the socket, as the attribute `url`: the serialization
  of the URL record.
  """
  @spec url(t()) :: String.t()
  def url(%__MODULE__{url: url}), do: url

  @doc """
  Returns the state of the connection, as the attribute `readyState`:
  `connecting/0`, `open/0`, `closing/0`, or `closed/0`. The function sends
  no message.
  """
  @spec ready_state(t()) :: 0..3
  def ready_state(%__MODULE__{cells: cells}), do: Engine.ready_state(cells)

  @doc """
  Returns the bytes of the messages of `send/2` that did not leave the
  process, as the attribute `bufferedAmount`. A message that the socket
  did not send, because the closing handshake started, stays in the
  count. The function sends no message.
  """
  @spec buffered_amount(t()) :: non_neg_integer()
  def buffered_amount(%__MODULE__{cells: cells}), do: Engine.buffered_amount(cells)

  @doc """
  Returns the extensions that the server selected, as the attribute
  `extensions`: `""`, or `permessage-deflate` with the parameters of the
  response. The function sends no message.
  """
  @spec extensions(t()) :: String.t()
  def extensions(%__MODULE__{cells: cells}), do: Engine.extensions(cells)

  @doc """
  Returns the subprotocol that the server selected, as the attribute
  `protocol`: `""` with no subprotocol. The function sends no message.
  """
  @spec protocol(t()) :: String.t()
  def protocol(%__MODULE__{cells: cells, protocols: protocols}),
    do: Engine.protocol(cells, protocols)

  @doc """
  Returns the type of the data of a binary message, as the attribute
  `binaryType`: `"blob"` (the default) or `"arraybuffer"`.
  """
  @spec binary_type(t()) :: String.t()
  def binary_type(%__MODULE__{cells: cells}), do: Engine.binary_type(cells)

  @doc """
  Sets the type of the data of a binary message: `"blob"` or
  `"arraybuffer"`. A different value has no effect, as for an enumeration
  attribute of Web IDL. Returns the socket.
  """
  @spec binary_type(t(), String.t()) :: t()
  def binary_type(%__MODULE__{cells: cells} = socket, type) do
    if type in ["blob", "arraybuffer"], do: Engine.put_binary_type(cells, type)
    socket
  end

  @doc "The ready state `CONNECTING`: the connection is not established."
  @spec connecting() :: 0
  def connecting, do: 0

  @doc "The ready state `OPEN`: the connection is established, and the messages go."
  @spec open() :: 1
  def open, do: 1

  @doc "The ready state `CLOSING`: the closing handshake started."
  @spec closing() :: 2
  def closing, do: 2

  @doc "The ready state `CLOSED`: the connection closed, or did not open."
  @spec closed() :: 3
  def closed, do: 3

  @doc "Returns the callback of the event `open`, or `nil`."
  @spec onopen(t()) :: callback() | nil
  def onopen(%__MODULE__{} = socket), do: get_handler(socket, "open")

  @doc "Sets the callback of the event `open`. `nil` removes it. Returns the socket."
  @spec onopen(t(), callback() | nil) :: t()
  def onopen(%__MODULE__{} = socket, callback), do: set_handler(socket, "open", callback)

  @doc "Returns the callback of the event `message`, or `nil`."
  @spec onmessage(t()) :: callback() | nil
  def onmessage(%__MODULE__{} = socket), do: get_handler(socket, "message")

  @doc "Sets the callback of the event `message`. `nil` removes it. Returns the socket."
  @spec onmessage(t(), callback() | nil) :: t()
  def onmessage(%__MODULE__{} = socket, callback), do: set_handler(socket, "message", callback)

  @doc "Returns the callback of the event `error`, or `nil`."
  @spec onerror(t()) :: callback() | nil
  def onerror(%__MODULE__{} = socket), do: get_handler(socket, "error")

  @doc "Sets the callback of the event `error`. `nil` removes it. Returns the socket."
  @spec onerror(t(), callback() | nil) :: t()
  def onerror(%__MODULE__{} = socket, callback), do: set_handler(socket, "error", callback)

  @doc "Returns the callback of the event `close`, or `nil`."
  @spec onclose(t()) :: callback() | nil
  def onclose(%__MODULE__{} = socket), do: get_handler(socket, "close")

  @doc "Sets the callback of the event `close`. `nil` removes it. Returns the socket."
  @spec onclose(t(), callback() | nil) :: t()
  def onclose(%__MODULE__{} = socket, callback), do: set_handler(socket, "close", callback)

  defp get_handler(socket, type), do: Store.request(socket.address, {:get_handler, type}, nil)

  defp set_handler(socket, type, callback)
       when is_nil(callback) or is_function(callback, 0) or is_function(callback, 1) do
    _ok = Store.request(socket.address, {:set_handler, type, callback}, :ok)
    socket
  end

  defp set_handler(_socket, _type, callback) do
    raise Web.TypeError,
          "The callback must be a function with 0 or 1 arguments, or nil, got: " <>
            inspect(callback)
  end

  @doc """
  Sends a message, as `send(data)`. Returns `:ok`.

  A string is a text message. A string is a `USVString`: bytes that are
  not UTF-8 become U+FFFD. A `Web.Uint8Array`, a `Web.ArrayBuffer`, a
  `Web.Blob`, or a `Web.File` is a binary message. The bytes of the
  message go to `buffered_amount/1` until they left the process.

  The function does not wait for the network. When the closing handshake
  started, or the connection closed, the message does not go, and its
  bytes stay in `buffered_amount/1`, as the Standard says.

  Raises `Web.DOMException` with the name `InvalidStateError` in the state
  `connecting/0`, and `Web.TypeError` for data of a different type.
  """
  @spec send(t(), String.t() | Web.Uint8Array.t() | Web.ArrayBuffer.t() | Web.Blob.t()) :: :ok
  def send(%__MODULE__{} = socket, data) do
    {opcode, bytes} = message!(data)

    case Engine.send_message(socket.address, socket.cells, opcode, bytes) do
      :ok ->
        :ok

      :connecting ->
        raise Web.DOMException,
          name: "InvalidStateError",
          message: "send() cannot send a message in the state CONNECTING."
    end
  end

  defp message!(data) when is_binary(data),
    do: {Frame.opcode(:text), Bytes.usv_string(data)}

  # WebIDL refuses a resizable buffer, and a view of one: the argument has
  # no [AllowResizable].
  defp message!(%Web.Uint8Array{buffer: %Web.ArrayBuffer{id: {_flag, _max}}}),
    do: resizable!()

  defp message!(%Web.ArrayBuffer{id: {_flag, _max}}), do: resizable!()

  defp message!(%Web.Uint8Array{} = data),
    do: {Frame.opcode(:binary), Web.Uint8Array.to_binary(data)}

  defp message!(%Web.ArrayBuffer{} = data),
    do: {Frame.opcode(:binary), Web.ArrayBuffer.data(data)}

  defp message!(%Web.Blob{} = data), do: {Frame.opcode(:binary), Web.Blob.to_binary(data)}
  defp message!(%Web.File{} = data), do: {Frame.opcode(:binary), Web.Blob.to_binary(data)}

  defp message!(data) do
    raise Web.TypeError,
          "The data must be a string, a Uint8Array, an ArrayBuffer, or a Blob, got: " <>
            inspect(data)
  end

  defp resizable! do
    raise Web.TypeError, "The data cannot be a resizable ArrayBuffer, or a view of one."
  end

  @doc """
  Closes the socket, as `close(code, reason)`. Returns `:ok`.

  `code` is `nil` (no code) or a number: a number becomes an integer from
  0 to 65535, as for `[Clamp] unsigned short`. `reason` is `nil` or a
  string. A reason with no code sends the code 1000. With no code and no
  reason, the close frame has no payload.

  In the state `connecting/0`, the connection fails: the events `error`
  and `close` (with the code 1006) fire. In the state `open/0`, the
  closing handshake starts: the ready state becomes `closing/0`, and the
  event `close` fires when the connection closed. The messages of
  `send/2` before the close go before the close frame. In the other
  states, the function has no effect.

  The function does not wait for the process of the socket. Raises
  `Web.DOMException` with the name `InvalidAccessError` for a code that is
  not 1000 or from 3000 to 4999, and with the name `SyntaxError` for a
  reason of more than 123 bytes in UTF-8.
  """
  @spec close(t(), number() | nil, String.t() | nil) :: :ok
  def close(%__MODULE__{} = socket, code \\ nil, reason \\ nil) do
    {code, reason} = Engine.close_arguments!(code, reason)
    Engine.close(socket.address, socket.cells, Frame.close_payload(code, reason))
  end

  defimpl Web.EventTarget.Protocol do
    def add_event_listener(socket, type, callback, options) do
      :ok = Web.EventTarget.__add__(socket.address, type, callback, options)
      socket
    end

    def remove_event_listener(socket, type, callback, capture) do
      :ok = Web.EventTarget.__remove__(socket.address, type, callback, capture)
      socket
    end

    def dispatch_event(socket, event) do
      {socket, Web.EventTarget.__dispatch__(socket, socket.address, event)}
    end
  end
end

defimpl Inspect, for: Web.WebSocket do
  # The URL of the socket can have a password. The output has the fixed text
  # `[REDACTED]` in its place: see `Web.Internal.Secret`. `url/1` keeps the
  # password.
  def inspect(socket, opts), do: Inspect.Any.inspect(Web.Internal.Secret.term(socket), opts)
end
