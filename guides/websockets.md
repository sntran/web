# WebSockets

`Web.WebSocket` and `Web.WebSocketStream` are clients of the WebSocket protocol
(RFC 6455), as the WHATWG WebSockets Standard specifies them. `Web.WebSocket`
gives events. `Web.WebSocketStream` gives a `ReadableStream` and a
`WritableStream` with backpressure. The examples need a WebSocket server at the
URL. With a list of protocols, the server must select one of them, else the
connection fails.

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

## The life of a socket

A socket stays until its connection closed, or until its holder (the process
that made it) stops. When the holder stops, an open socket starts the closing
handshake, and then stops. Close a socket when the work is complete, or use
`Web.using/2`.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, web_socket_max_message_size: bytes` | 67108864 (64 MiB) | The largest message from the server, after the reassembly of its fragments and after the decompression (a text counts its UTF-8 bytes). A larger message fails the connection with the status code 1009, and the socket does not keep its bytes. `:infinity` gives no limit. The messages that the client sends have no limit. |

## The connection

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
