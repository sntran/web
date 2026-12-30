# The HTTP client

The HTTP client of `fetch` is in the library. It has its own connection for
HTTP/1.1 (RFC 9112) and for HTTP/2 (RFC 9113, with the header compression of RFC
7541): the library has no dependency for HTTP. Its sockets come from the TCP and
TLS client of `Web.connect/2`: the library has one client for `connect` and for
`fetch`.

## The default header fields

A request with no header `User-Agent` gets the name and the version of the
package, as RFC 9110 gives for the header: for example `web/0.5.0`. The value
does not tell the versions of Elixir and Erlang/OTP: a request to a server on
the Internet must not give them to an attacker. `navigator.userAgent`
(`Web.Navigator.user_agent/0`) has the same value. The setting
`config :web, user_agent: "MyApp/1.0"` gives another value. The application
reads the setting at its start, and does not start with a value that does not
follow the grammar of RFC 9110.

A request with no header `Accept` gets the value `*/*`, and a `POST` or a `PUT`
with no body gets `Content-Length: 0`, as the Fetch Standard specifies.

A TLS connection that offers HTTP/2 (ALPN `h2`) offers the default cipher suites
of Erlang/OTP, without the suites that RFC 9113 prohibits for HTTP/2.

## The versions of HTTP

`fetch` uses HTTP/1.1. The setting `:http_protocols` selects the HTTP versions.
The connection pools read it when the application starts.

| Setting                                         | Versions                                                                                                                                                                    |
| ----------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `config :web, http_protocols: [:http1]`         | HTTP/1.1 only. This is the default.                                                                                                                                         |
| `config :web, http_protocols: [:http2]`         | HTTP/2 only. The requests of an origin share one connection.                                                                                                                |
| `config :web, http_protocols: [:http1, :http2]` | The server of a TLS connection selects the version (with ALPN). With HTTP/2, the requests of an origin share one connection, as in a browser. An `http:` URL uses HTTP/1.1. |

An HTTP/2 connection of the client permits no server push. It gives the server a
window of 4 MiB for each stream and of 16 MiB for the connection, and it accepts
a header list of 256 KiB at most. It tells the server that it uses no priority
signal of RFC 7540, and a PRIORITY_UPDATE frame of a server is a connection
error. A request body of a known length has the header `content-length`, also
when it is larger than a window of flow control. A server must acknowledge the
SETTINGS frame of the client in the connect time limit: the first message of the
server after the limit with no acknowledgement closes the connection.

## Time limits

`fetch` has no time limit for a full request, as in the Fetch Standard. Use
`AbortSignal.timeout/1` for that limit. Five settings limit the wait for the
network:

| Setting                             | Default   | Time                                                              |
| ----------------------------------- | --------- | ----------------------------------------------------------------- |
| `config :web, connect_timeout: ms`  | 10000 ms  | To open a connection: the look-up, the connects, and TLS.         |
| `config :web, headers_timeout: ms`  | 300000 ms | From the send of the request to the end of the final head.        |
| `config :web, pool_timeout: ms`     | 300000 ms | To wait for a free connection of the pool of the origin.          |
| `config :web, receive_timeout: ms`  | 300000 ms | To wait for the next message: a part of the head or of the body.  |
| `config :web, send_timeout: ms`     | 30000 ms  | To send bytes that the server does not take.                      |

A request that fails for one of these limits rejects with `Web.TypeError`. The
field `cause` is `:headers_timeout` for the limit of the head, `:pool_timeout`
for the wait for a connection of the pool, and `:timeout` for the other limits.
The value `:infinity` removes a limit.

Each message of the network starts the receive timeout again. The limit of the
head is `headersTimeout` of undici: it starts one time, when the request (with
its body) is on the network. An interim response (1xx), a part of the head, and
a new attempt of the request do not start it again. Thus a server cannot keep a
request with no response for a long time.

The limit holds also when the server sends with no gap, for example interim
responses as fast as the client reads them: the client examines the limit before
each read, and keeps nothing for an interim response.

At the limit, the connection closes, or the stream of a shared HTTP/2 connection
gets `RST_STREAM`. Each request of a redirect has its own limit, as in undici.

The body has no such limit: a slow body has only the receive timeout. A send
that fails for its limit closes the connection, and the request does not go
again: a part of it can be on the network. The other requests that started on a
shared HTTP/2 connection also fail. The limit of a send applies also to the
connections of `Web.EventSource`, `Web.WebSocket`, and `Web.WebSocketStream`. A
socket of `Web.connect/2` has no such limit: a peer that reads slowly is normal
for a stream of bytes.

## The pool of connections

Each origin (a scheme, a host, and a port) has a pool of 25 connections. A
request waits for a free connection. Its signal stops the wait, and the setting
`:pool_timeout` limits it: a browser has no such limit, but a server that keeps
the 25 connections must not keep the other requests of the origin for all time.
A pool that stops with a failure, for example at the stop of the application,
rejects the requests that wait with `Web.TypeError`.

The process of the request owns the socket while the response comes, thus no
other process is between the network and the response. With `[:http2]`, one
process of the origin owns the shared connection. With `[:http1, :http2]`, the
first new connection of a TLS origin that selects HTTP/2 becomes the shared
connection, and the next requests of the origin use it.

## A second attempt

A request on an idle connection that the server closed goes again one time at
most, on a different connection. RFC 9110 (section 9.2.2) tells that the server
can have done a request that it read before its close. Thus a request with a
method that is not idempotent (not GET, HEAD, OPTIONS, PUT, or DELETE), for
example POST, goes again only when no byte of it went on the network: the socket
of the connection was closed before the write. Else the fetch rejects with
`Web.TypeError`.

A request that an HTTP/2 server did not process goes again on a new connection,
with each method (see below).

A request with a body from a stream does not go again, except when the shared
connection stopped before it took the request: the body starts only when the
shared connection took the request.

## Idle connections

An idle connection of a pool closes after the idle time, as RFC 9112 (section
9.6) permits. A pool with no connection in use and no request that waits stops
after the idle time, and closes its idle connections. Thus a server that sends
redirects to many origins does not keep a pool and its connections for each
origin. The next request of the origin starts a new pool. The default idle time
is the `keepAliveTimeout` of undici, the HTTP client of Node.js.

A shared HTTP/2 connection with no stream (no request, no tunnel of a WebSocket,
no response body that waits for its reader, and no request in its queue) closes
after the same idle time. Its process leaves the registry of the origin first,
thus the next request starts a new connection. Then it sends GOAWAY with
NO_ERROR (RFC 9113, section 6.8), closes its socket, and stops. A request that
found the connection in the registry before the stop, and whose message came
after the stop, goes on a new connection: this new attempt does not count for
the limit of the new attempts after a refusal. A new stream stops the idle time,
and the end of the last stream starts it again.

| Setting                              | Default | Time                                                                                                                                                                                                                                                                                                                                                  |
| ------------------------------------ | ------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `config :web, pool_idle_timeout: ms` | 4000 ms | Before an idle connection of a pool closes, before a pool with no connection in use stops, and before a shared HTTP/2 connection with no stream closes. `:infinity` gives no limit. For a value that is not a non-negative integer or `:infinity`, `fetch` rejects with a `Web.TypeError`, and the constructor of a WebSocket raises `ArgumentError`. |

## Requests that a server refuses

An HTTP/2 server that refuses a request (a RST_STREAM frame with REFUSED_STREAM,
or a connection that ends before the server accepted one of its streams), or
that does not process it (a GOAWAY frame whose last stream identifier is below
the stream of the request), gets the request 3 times at most: then the fetch
rejects with `Web.TypeError` and the error of the last attempt. Chromium has the
same limit. The second attempt goes at once. The third attempt waits, as in the
HTTP/2 client of Go: a server that refuses for a short time, for example while
it opens a new connection, can then accept the request. The signal of the
request stops the wait, and the receive timeout does not apply in the wait.

| Setting                                | Default | Time                                                                                                                                              |
| -------------------------------------- | ------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| `config :web, refused_retry_delay: ms` | 1000 ms | Before the third attempt of a request that an HTTP/2 server refused or did not process, with a random time of up to 10 % more. `0` gives no wait. |

## Content codings

`fetch` decodes the body of a response with the header `Content-Encoding`, as
the Fetch Standard specifies: `gzip`, `x-gzip`, `deflate`, `br`, and `zstd`. The
body is decoded chunk by chunk, and the headers of the response do not change. A
request with no header `accept-encoding` sends the codings that the library can
decode. A body with a coding that the library does not know is not changed.

The window of `zstd` is 8 MiB at most, as RFC 9659 specifies for HTTP: a frame
with a larger window is not valid, and a read of the body rejects with
`Web.TypeError`. The window of `br` is 16 MiB at most (RFC 7932), and the first
byte of each brotli stream gives its size. The setting `:max_brotli_windows`
limits the sum of the windows of the `br` codings of a response: see "Read the
body" in [Fetch](fetch.md).

## The decoder of brotli

The default decoder of brotli is in Elixir. It is approximately 5 to 7 times
slower than the C decoder of brotli: on one core it gives 30 to 45 MB of text
each second, thus it takes approximately 8 MB (60 Mbit) of compressed data each
second. The decoders of gzip and zstd come from Erlang/OTP: they take 60 MB and
170 to 200 MB of compressed text each second. The setting `:brotli` selects the
decoder of `br`, and of the format `"brotli"` of `DecompressionStream`:

| Setting | Effect |
| ------- | ------ |
| `config :web, brotli: :elixir` | The decoder in Elixir. A request accepts `br`. This is the default. |
| `config :web, brotli: :native` | The C decoder of the Hex package `brotli`. Add `{:brotli, "~> 0.3"}` to the dependencies of the application: the library does not depend on it. A request accepts `br`. |
| `config :web, brotli: :not_requested` | A request does not accept `br`: the header is `gzip, deflate, zstd`. A server that sends `br` all the same gets the decoder in Elixir. |

One call of the C decoder gives the output of its window at most (16 MiB), and
the library gives this output in pieces of 64 KiB. The pull that makes the call
counts all its output in its work: thus the process answers its other messages
after a call with much output. A setting that is not valid, and `:native` when
the application does not have the package `brotli`, raise `ArgumentError`:
`fetch` then rejects with a `Web.TypeError`, and the field `cause` has the
error.
