# Security

This guide tells what the library does not do for you, and where a limit is your
choice.

## URLs from an untrusted source

`fetch` and `Web.connect/2` have no guard against server-side request forgery
(SSRF). They connect to a loopback address, to a private address, to a
link-local address such as `169.254.169.254`, and to each port (`fetch` refuses
only the bad ports of the Fetch Standard, and `Web.connect/2` refuses no port,
as the Sockets API of WinterTC).

They look up a name when they connect, also for each redirect: a check of the
addresses of a name before the call does not stop DNS rebinding.

An application that uses a URL or an address from an untrusted source must do
its own check, for example with a proxy that refuses the private addresses, and
with `redirect: "manual"` for each redirect. The proxy is not such a check with
`proxy: :system`: see [Proxy](proxy.md).

## Limits for untrusted data

Most limits have a safe default. These have none, or a large one:

| Data | Limit | Guide |
| --- | --- | --- |
| The body of a response that a function such as `Response.text/1` reads | `config :web, max_body_size: bytes`. The default is no limit. | [Fetch](fetch.md) |
| The body of a request to a handler | The option `:max_body_size` of the plug. The default is no limit. | [Handlers](handlers.md) |
| The time of a full request | The option `:signal` with `AbortSignal.timeout/1`. | [Fetch](fetch.md) |
| A URL pattern of a person that you do not trust | `config :web, url_pattern_match_limit: steps` | [URLs and URL patterns](urls.md) |
| The iterations of PBKDF2, and the length of its result | A check in your code. | [Cryptography](cryptography.md) |
| The messages of a port or of a broadcast channel that wait | No limit: transfer a `ReadableStream` for backpressure. | [Messages](messages.md) |
| A message of a WebSocket of a handler | `config :web, web_socket_max_message_size: bytes`. The default is 64 MiB. The plug has an option with the same name, for one handler. | [WebSockets](websockets.md) |

A broadcast channel trusts each connected node: see [Messages](messages.md).

## WebSockets of a handler

A browser sends the cookies of your site with a WebSocket of a page of each
site. The library refuses a page of a different origin: see the setting
`:web_socket_origins` in [WebSockets](websockets.md). The check compares the
field `Origin` with the field `Host` of the request. A server that a browser can
reach with a name that is not yours (DNS rebinding) must also check the host.

## The HTTP cache

The setting `:http_cache` is `false` by default, because all the processes of the
node share the cache. Use `:shared` in a server that does requests for more than
one user: with `:private`, a response for one user can go to a different user. A
shared cache selects a response with the header fields of the request, thus put
the credentials of a user in a header field, and not in a value that only the
server knows, such as the address of the client. See [The HTTP
cache](http-cache.md).

## TLS

`fetch`, `Web.connect/2`, a WebSocket, and an event source verify the
certificate of the server and its host name. See the setting `:tls_options` in
[TCP and TLS sockets](sockets.md).

## Passwords in logs and reports

No cause and no log line has the password of the proxy.

The crash report and `:sys.get_status/1` of a process of the library (the engine
of a WebSocket or of an event source, a shared HTTP/2 connection, a connection
pool) show `"[REDACTED]"` in the place of the password of a URL and of the value
of `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`, and of the
usual fields of an API key: `X-API-Key`, `API-Key`, and `X-Auth-Token`.

The `inspect` output of a `Web.URL`, `Web.WebSocket`, `Web.WebSocketStream`, and
`Web.EventSource` also shows `"[REDACTED]"` in the place of the password:
`Web.URL.href/1` and `url/1` keep it, as the Standards specify.

The `inspect` output of a `Web.Request` (its `referrer`), a `Web.Response` (its
`url`), and a `Web.Headers` (each URL in `Location`, `Content-Location`, and
`Referer`, for example the `Location` of `Web.Response.redirect/2`) also shows
`"[REDACTED]"` in the place of the password, and their fields and getters keep
it.

The `inspect` output of a `Web.Request` and a `Web.Response`, and a report of a
process that keeps one, show `"[REDACTED]"` in the place of the bytes and of the
source of the body: a body can have a password or a key.

The message of an error shows no value of these fields and no password of a URL.
For an input of a wrong type, such as a charlist, a `URI`, or a map, the message
gives the type of the input.
