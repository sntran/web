# WebSockets

`Web.WebSocket` and `Web.WebSocketStream` are clients of the WebSocket protocol
(RFC 6455), as the WHATWG WebSockets Standard specifies them. `Web.WebSocket`
gives events. `Web.WebSocketStream` gives a `ReadableStream` and a
`WritableStream` with backpressure. With the request of a handler in the place
of the URL, they are the server side of the connection: see
[The server side](#the-server-side).

The examples need a WebSocket server at the URL. With a list of protocols, the
server must select one of them, else the connection fails.

## Events

```elixir
use Web

socket = WebSocket.new("wss://example.com/chat", ["chat.v1"])

WebSocket.onopen(socket, fn _event -> WebSocket.send(socket, "hello") end)

WebSocket.onmessage(socket, fn event ->
  IO.inspect(event.data)
  WebSocket.close(socket, 1000, "done")
end)

WebSocket.onclose(socket, fn event ->
  IO.puts("closed: #{event.code} (clean: #{event.was_clean})")
end)
```

The socket fires its events in its process, one event at a time. It reads the
next bytes of the network only after the listeners of the earlier message
returned. `send/2` does not wait: a different process sends the bytes, and
`WebSocket.buffered_amount/1` gives the bytes that did not leave the process
yet. A binary message is a `Web.Blob`, or a `Web.ArrayBuffer` after
`WebSocket.binary_type(socket, "arraybuffer")`.

## Streams

`Web.WebSocketStream` and `Web.WebSocketError` are in the pull request
whatwg/websockets#48 of the Standard. The pull request is not merged: the
interface can change.

```elixir
use Web

stream = WebSocketStream.new("wss://example.com/chat")
%{readable: readable, writable: writable} = await(stream.opened)

writer = WritableStream.get_writer(writable)
await(WritableStreamDefaultWriter.write(writer, "hello"))

reader = ReadableStream.get_reader(readable)
%{value: message} = await(ReadableStreamDefaultReader.read(reader))

WebSocketStream.close(stream, close_code: 1000, reason: "done")
# The close code and the reason of the close frame of the server:
%{close_code: _code, reason: _reason} = await(stream.closed)
```

The readable side gives one chunk for each message: a string for a text message,
and a `Web.Uint8Array` for a binary message. The socket reads the next message
of the network only when the readable side wants a chunk, thus a slow reader
slows the server. A write is complete when the bytes left the process. A cancel
of the readable side or an abort of the writable side with a
`Web.WebSocketError` sends its close code and its reason. The option `:signal`
(a `Web.AbortSignal`) aborts the opening handshake. When the connection does not
close cleanly, `closed` rejects with a `Web.WebSocketError`.

## The server side

The Standards have no interface for the server side of a WebSocket: each runtime
has its own, such as `WebSocketPair` of Cloudflare and `Deno.upgradeWebSocket`.
In this library, the constructor takes the `Request` of a handler, and the
socket is the response of the handler. The interface of the socket does not
change.

```elixir
defmodule MyApp do
  use Web

  @impl Web
  def fetch(request, event) do
    case URL.pathname(URL.new(Request.url(request))) do
      "/chat" -> chat(request)
      "/upper" -> upper(request, event)
      _path -> Response.new("Not Found", status: 404)
    end
  end

  # Each message goes to the other users of the room: a channel does not send to
  # itself. The socket must be open for a send, thus it joins the room then.
  defp chat(request) do
    socket = WebSocket.new(request, ["chat.v1"])
    room = BroadcastChannel.new("chat")
    WebSocket.onmessage(socket, fn event -> BroadcastChannel.post_message(room, event.data) end)

    WebSocket.onopen(socket, fn _event ->
      BroadcastChannel.onmessage(room, fn event -> WebSocket.send(socket, event.data) end)
    end)

    socket
  end

  # An answer with streams: a slow client slows the reads. The end of the
  # connection rejects the promise of the pipe.
  defp upper(request, event) do
    stream = WebSocketStream.new(request)

    work =
      Promise.then(stream.opened, fn %{readable: readable, writable: writable} ->
        upper =
          TransformStream.new(%{
            transform: fn text, controller ->
              TransformStreamDefaultController.enqueue(controller, String.upcase(text))
            end
          })

        readable |> ReadableStream.pipe_through(upper) |> ReadableStream.pipe_to(writable)
      end)

    ExtendableEvent.wait_until(event, Promise.catch(work, fn _end -> nil end))
    stream
  end
end

children = [{Bandit, plug: {Web, MyApp}, port: 4000}]
```

The server must be Bandit or Cowboy, with HTTP/1.1. For a different server, the
plug raises an error. With Cowboy, add `plug_cowboy` to your dependencies, and
start the server with this line:

```elixir
children = [{Plug.Cowboy, scheme: :http, plug: {Web, MyApp}, options: [port: 4000]}]
```

### The opening handshake

The connection opens after the handler gave the socket: a listener that the
handler adds gets each event. A `send/2` before the event `open` throws a
`Web.DOMException` with the name `"InvalidStateError"`, as the Standard
specifies: start the code that sends in the listener of `open`. A handler that
gives a different response closes the socket.

The socket has the first subprotocol of the client that is in the list of the
handler. With no such subprotocol, the response has none, and a browser fails the
connection.

The constructor throws for a request that cannot open a socket. When the handler
does not catch the error, the client gets this response:

| The request | The error | The response |
| --- | --- | --- |
| It does not ask for a WebSocket, or it asks for a different version. | `Web.TypeError` | 426, with `Upgrade: websocket` |
| Its key, its list of subprotocols, or its list of extensions is not valid. | `Web.TypeError` | 400 |
| It comes from a page of a different origin. | `Web.DOMException` with the name `"SecurityError"` | 403 |

### The origin of the page

A browser opens a WebSocket for a page of each site, and sends the cookies of
your site with it. Thus a different site could use the session of your user. The
constructor refuses a request whose field `Origin` does not have the host and
the port of the request. A request with no `Origin` passes: a client that is not
a browser sends none. Such a client can also send each value: the check is not a
check of the user.

Give the origins of your other sites in the setting `:web_socket_origins`:

```elixir
config :web, web_socket_origins: ["https://app.example.com"]
```

Such a list can also be an option of the plug, for the sockets of one handler: see
[The settings of a handler](#the-settings-of-a-handler).

`:all` permits each origin. Use it only for a socket that does not use cookies.
Behind a proxy that changes the field `Host`, give the public origin of your
site in the setting. A page with `https:` can open a socket when the server gets
`http:`: a proxy can end the TLS connection.

### The messages and the limits

The server reads the connection only while at most 64 KiB of messages wait for
the handler: a slow handler slows the client. The server sends a ping two times
in the idle time, and closes a connection that gives no bytes in the idle time.
It also closes a connection, with the code 1008, when the messages that wait are
more than two times the largest message, and the handler reads nothing in the
idle time.

A message that is larger than the setting `:web_socket_max_message_size` fails
the connection: the client gets the code 1009, and the socket fires `error` and
then `close` with the code 1006. The default is 64 MiB: set a smaller limit for
clients that you do not trust. The connection has no compression.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, web_socket_origins: origins` | `[]` | The origins, other than the origin of the server, whose pages can open a WebSocket: a list such as `["https://example.com"]`, or `:all`. |
| `config :web, web_socket_idle_timeout: ms` | 60000 ms | The time with no bytes from the client after which the server closes the connection. `:infinity` gives no limit and no pings. |

### The settings of a handler

The three settings of the sockets are also options of the plug, with the same
names and the same values. An option is for the sockets of its handler, and has
precedence over the setting. A handler can have more than one path, each with its
own options:

```elixir
scope "/" do
  forward "/chess", Web, handler: MyApp, web_socket_idle_timeout: 300_000
  forward "/race", Web,
    handler: MyApp,
    web_socket_idle_timeout: 5_000,
    web_socket_max_message_size: 4_096,
    web_socket_origins: ["https://app.example.com"]
end
```

When the sockets of one path need different values, a plug of your application can
select the options for each request:

```elixir
defmodule MyApp.Games do
  @behaviour Plug

  def init(options), do: options

  def call(conn, _options) do
    Web.call(conn, handler: MyApp, web_socket_idle_timeout: idle_timeout(conn.path_info))
  end

  defp idle_timeout(["games", "chess" | _rest]), do: 300_000
  defp idle_timeout(_path), do: 30_000
end
```

The WebSockets Standard has no such options: the constructor in the handler does
not take them.

### The close

When the client closes the socket, the event `close` has `was_clean` with the
value `true`. With Cowboy, it also has the status code and the reason of the
client. Bandit does not tell them: the code is 1005 (no status code).

After `WebSocket.close(socket, code)`, the server waits for the close frame of
the client, and the event has the code of that frame: a client sends your code
back. `was_clean` is `true` then, and the client got all your messages. With no
answer, the code is 1006, and `was_clean` is `false`.
`WebSocket.close(socket)` with no code sends 1000.

The process of the handler stays until the connection closed, and it is the
holder of the socket. The signal of the request aborts when the connection
closes with no close frame. With streams, the messages that came before the
close stay in the readable side: give the promise of your loop to
`ExtendableEvent.wait_until/2`, then the process of the handler waits for it.

The status code tells the client why the server closed the connection:

| Code | The reason |
| --- | --- |
| 1000 | Your code called `close` with no code, or the server stopped. |
| 1001 | The process of the handler stopped with the reason `:shutdown` or `{:shutdown, reason}`, for example with its supervisor. |
| 1008 | The handler reads nothing, and too many messages wait. |
| 1009 | A message of the client is larger than the limit. |
| 1011 | A fault: the process of the handler, or the process of the socket, stopped with a different reason. |

The process of the handler stops when a process with a link to it, such as a
`Task`, has a fault. A page can open a new socket after the code 1011. An error
that a listener raises does not close the socket: the library reports it, as the
DOM Standard specifies.

### The cost of a connection

A connection has four processes: the process of the server for the connection,
the process of the socket, and two processes for the event `fetch` of the
handler. They need approximately 18 KB of memory while the connection waits, and
approximately 50 KB while many messages come. The process of the socket gives the
memory of its last messages back after one second with no message, and the
process of the server when the client answers the next ping: with
`web_socket_idle_timeout: :infinity`, there is no ping.

A listener runs in the process of the socket, and not in the process of the
server. Thus a message of the client goes through one process more than with a
`WebSock` module of Plug: in our measurements, this adds 20 to 100 µs to an
answer. For this cost, a listener that works for a long time does not stop the
pings.

## The life of a socket

A socket stays until its connection closed, or until its holder (the process
that made it) stops. When the holder stops, an open socket starts the closing
handshake, and then stops. On the client side, its close frame has no status code,
as the Standard specifies. Close a socket when the work is complete, or use
`Web.using/2`.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, web_socket_max_message_size: bytes` | 67108864 (64 MiB) | The largest message from the server, or from the client of a handler, after the reassembly of its fragments and after the decompression (a text counts its UTF-8 bytes). A larger message fails the connection with the status code 1009, and the socket does not keep its bytes. `:infinity` gives no limit. The messages that the client sends have no limit. |

## The connection

This section and the next one are for the client side.

The two interfaces offer the extension `permessage-deflate` (RFC 7692), and make
the compression context (approximately 256 KiB of zlib) with the first message
that they send. A ping gets a pong; while a pong waits for a server that does
not read, the pings that come get one pong for the last ping (RFC 6455, section
5.5.3).

A message in fragments costs approximately the memory of its bytes, also when
the fragments are empty or small.

A `wss:` connection uses the TLS client of `fetch`, with the setting
`:tls_options`, and offers HTTP/1.1 with ALPN, or `h2` for a tunnel (see below).
The setting `:proxy` sends the connection through a `CONNECT` tunnel: a `ws:`
URL uses the proxy of `http:`, and a `wss:` URL the proxy of `https:`.

The setting `:connect_timeout` limits the connect. The shorter of the settings
`:receive_timeout` and `:headers_timeout` is one limit for the response of the
opening handshake, from the send of the request: an interim response (1xx) does
not start it again, also when the server sends with no gap.

The opening handshake is a fetch. A URL with a bad port of the Fetch Standard
fails the connection with no connect, as for `fetch`. The user and the password
of a URL (`wss://user:password@host/`) go in the header `Authorization: Basic`
only after the server answers with the status 401, as the "authentication fetch"
of the Fetch Standard specifies.

On HTTP/1.1, that request goes on the connection of the 401 when the 401 is
persistent and its body (a `Content-Length` or the chunked coding, of 64 KiB at
most) came completely, as in a browser. Else it goes on a new connection.

A `ws:` URL has no TLS. The WebSockets Standard changes `ws:` to `http:` for the
fetch, and the steps of the Fetch Standard for the credentials do not examine
the scheme: on `ws:`, the user and the password thus go over the network as
cleartext (Base64 is not an encryption), as for a fetch of an `http:` URL. Put
credentials only in a `wss:` URL. Node.js 22 (undici) does not do the
authentication fetch: it never sends the credentials of the URL, and a 401 fails
the connection.

## HTTP/2

With the setting `:http_protocols`, a WebSocket can use HTTP/2 (RFC 8441):

| Setting | Transport of a WebSocket |
| --- | --- |
| `[:http1]` (the default) | A new HTTP/1.1 connection for each socket. |
| `[:http2]` | A tunnel of the extended `CONNECT` on the shared HTTP/2 connection of the origin, with the requests of `fetch`. A `ws:` URL uses HTTP/2 with no TLS, and a `wss:` URL uses TLS with ALPN `h2`. |
| `[:http1, :http2]` | A tunnel when the origin has a shared HTTP/2 connection: a `fetch` of an `https:` URL of the origin makes it when the server selects HTTP/2. Else HTTP/1.1. |

A server that does not permit the extended `CONNECT` gets the opening handshake
of HTTP/1.1 on a new connection. A tunnel that the server did not process gets
one new attempt. `:receive_timeout` and `:headers_timeout` limit the response
for all the attempts. The flow control of HTTP/2 is the backpressure: a
`Web.WebSocketStream` that is not read holds one window of the stream (4 MiB) at
most.
