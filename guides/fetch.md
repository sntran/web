# Fetch

`Web.fetch/2` is `fetch()` of the Fetch Standard. It returns a promise of a
`Web.Response` at once. The promise fulfils when the head of the response comes,
and the body is a stream.

```elixir
use Web

response = await(fetch("https://hex.pm/api/packages/web"))
{response.status, Headers.get(response.headers, "content-type")}
# => {200, "application/json; charset=utf-8"}

package = await(Response.json(response))
{package["name"], package["meta"]["licenses"]}
# => {"web", ["Apache-2.0"]}
```

The second argument has the options of the Standard:

```elixir
use Web

response =
  await(
    fetch("https://httpbin.org/post",
      method: "POST",
      headers: %{"content-type" => "application/json"},
      body: JSON.encode!(%{name: "Ada"}),
      # The time limit of the full request and of the read of its body.
      signal: AbortSignal.timeout(30_000)
    )
  )

await(Response.json(response))["json"]
# => %{"name" => "Ada"}
```

A status such as 404 or 500 is not a failure: the promise fulfils, and the field
`ok` of the response is `false`.

This guide tells the rules of a request and of its response. The versions of
HTTP, the connections, and the time limits are in [The HTTP
client](http-client.md).

`Web.fetch/2` has no scheme that the Fetch Standard does not have: a URL with a
different scheme, such as `tcp:`, gives a network error, and makes no
connection. For a TCP connection, use `Web.connect/2`.

## Read the body

Read or cancel each response body that comes slowly. A body that no process
starts to read releases its connection after 300 seconds
(`config :web, unread_body_timeout: ms`), and a later read rejects.

A read of all the bytes, for example `Web.Response.text/1`, keeps all the
decoded body in memory. A small compressed body can expand much: for example, 75
bytes of brotli can give 80 MiB. The setting `:max_body_size` limits these
reads.

A stream read has no limit, because it has backpressure. A read of all the bytes
has no backpressure: when the process of the read stops, for example because the
caller of `text/1` stops, the process of the request stops the body and closes
the connection. It does not read the rest of the body.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, max_body_size: bytes` | `:infinity` (no limit) | The largest body, after the content decoding, that a read of all the bytes takes: `array_buffer/1`, `blob/1`, `bytes/1`, `form_data/1`, `json/1`, and `text/1`. For `multipart/form-data`, the limit applies to all the bytes that the parser of the form takes, also the entries that it keeps in memory for a later call. A larger body rejects the read with `Web.TypeError`, and the read cancels the body: the connection closes, and the decoder stops. With no setting, the parser of a live form can keep in memory up to the size of the body for entries that a caller did not ask for yet, for example the entries before the last entry when the caller asks for the last entry first. |
| `config :web, max_content_codings: count` | 5 | The largest number of content codings in the headers `Content-Encoding` of a response, also codings that the library does not know. A response with more codings is a network error: `fetch` rejects with `Web.TypeError`, and the field `cause` is `:too_many_content_codings`. curl has the same limit. |
| `config :web, max_brotli_windows: bytes` | 33554432 (32 MiB) | The largest sum of the windows of the `br` codings of a response. The first byte of each brotli stream gives the size of its window: 16 MiB at most. Thus the default accepts two `br` codings with the largest window. A larger sum is a network error: a read of the body rejects with `Web.TypeError`. The brotli decoder in Elixir keeps 1.25 times each window at most, thus approximately 40 MiB for the codings of a response by default. `:infinity` gives no limit. A `DecompressionStream` has no such limit: its stages are the choice of the caller. |

## Backpressure

The process of a request stops to read its connection while it has 64 KiB of the
body that no reader took: the backpressure.

The adjacent pieces of the body that are smaller than 1 KiB join into one
binary, and a DATA frame of HTTP/2 with no data gives no piece: a server that
sends a body in pieces of one byte does not make the memory much larger than the
bytes.

The content decoder also gives its output only as the reader takes it. Thus a
read of the body stream, for example with `get_reader/1` or `Enum`, keeps a
small compressed body that expands much in a small quantity of memory.

Each stage of the decoder makes output only when the next stage or the reader
takes it, and one pull of the decoder does a limited quantity of work. The work
counts the steps of the brotli decoder also: a header of a meta-block can need
much work for few bytes. Thus a body whose decode gives much data that a later
coding drops, or that needs much work for little output, does not stop the
process: an abort or a cancel stops the decode at once.

While no reader waits for the body, the decoder does the work of four pulls with
no output at most, and then waits for the next read. When a later coding of `br`
ends, the earlier codings stop: they do not decode the data that it drops.

A connection of HTTP/2 that the requests share does not stop for one request.
There, the window of a stream goes back to the server only for the bytes that a
reader took: a request holds one window (4 MiB) of a body at most, and a slow
reader does not stop the other requests. The receive timeout does not apply
while the server waits for the reader.

## The header fields of a request

A server runtime has no guard for the forbidden request-header names of the
Fetch Standard. But a header field that changes the framing of a request can
make the server read a part of the body as a second request (request smuggling).
Thus `fetch` applies the rules of undici, the `fetch` of Node.js, to these
fields of the caller.

A request with `Transfer-Encoding`, `Keep-Alive`, `Upgrade`, or `Expect`, with a
`Connection` that is not `close` or `keep-alive`, or with a `Content-Length`
that is not the length of its body rejects with `Web.TypeError`, and makes no
connection. A request with no body can have only `Content-Length: 0`.

A body from a stream with a `Content-Length` goes with no chunked coding: when
the stream gives more or fewer bytes, the request fails, and its connection
closes. With `Connection: close`, the connection closes at the end of the
response.

A request can have one `Host`, with a host and an optional port (RFC 9112 and
RFC 9110): two fields, or a value such as `a.com/x`, reject with
`Web.TypeError`. A `Host` of the caller stays for the origin of the URL, and a
redirect to a different origin removes it. A redirect to a URL with a user name
or a password is a network error.

On HTTP/1.1, the names of the header fields go in the case of the caller, and
the names that the library adds in the case of the Standard. HTTP/2 has names in
lower case only. The option `:referrer` gives the header `Referer`, with the
default policy `"strict-origin-when-cross-origin"`: a request to a different
origin gets only the origin of that URL. The option `:referrer_policy` and the
header `Referrer-Policy` of a redirect change the policy. See "The referrer" in
the documentation of `Web.fetch/2`.

The option `:priority` of `fetch` and of `Request.new/2` (`"high"`, `"low"`, or
`"auto"`) is the header field `priority` of RFC 9218 on an `http:` or `https:`
URL. `"high"` sends `priority: u=1`, `"low"` sends `priority: u=5`, and `"auto"`
sends no field. A header `priority` of the request stays as it is. A request
that is made from a request keeps the priority, and a redirect keeps it.

## Redirects

`fetch` follows a redirect 20 times at most, as the Fetch Standard specifies. A
redirect to a different origin removes `Authorization`, `Cookie`, `Host`, and
`Proxy-Authorization`. It keeps the other header fields of the caller (for
example a key in `X-API-Key`) and the body of a 307 or a 308, also to an `http:`
URL, as the Standard and undici do.

A body from a stream cannot go a second time: a redirect that is not 303 is then
a network error, also a 301 or a 302 for `POST`. A response with two `Location`
fields is a network error, as the Standard specifies.

With `redirect: "manual"`, the promise fulfils with the redirect response as it
comes from the network: its status, `Location`, `Set-Cookie`, and body. The
Standard gives an opaque-redirect response with no such data, but undici gives
the response as it comes, as the library does.

After the status 421 (Misdirected Request), `fetch` sends the request again one
time, on a new connection, as the Fetch Standard specifies. A body from a stream
cannot go again: the caller then gets the 421.

## The HTTP cache

Each request goes to the server by default. With the setting `:http_cache`,
`fetch` keeps the responses that `Cache-Control` permits, and the option `:cache`
is the cache mode of a request. See [The HTTP cache](http-cache.md).

## Integrity

The option `:integrity` is the integrity metadata of the Fetch Standard (W3C
Subresource Integrity). The fetch reads the full body, and the promise fulfils
only when the body matches a digest of the strongest algorithm of the metadata:
`sha256`, `sha384`, or `sha512`. Else the fetch gives a network error. Metadata
with no known algorithm gives no check.

## The signal of a request

Each request has its own signal, as the Fetch Standard specifies:
`Request.new/2` and `Request.clone/1` make a new `AbortSignal` that depends on
the signal of the option `:signal`, or on the signal of the input request. An
abort of that signal aborts the signal of the request. The signal of a request
has no process until an operation needs one, such as a listener: `Request.new/2`
and `fetch` start no process for it, and a read such as `AbortSignal.aborted?/1`
reads the signal that it depends on.

## Errors

A request that fails on the network rejects with `Web.TypeError`, and the field
`cause` has the failure:

| Failure | The field `cause` |
| ------- | ----------------- |
| An error of the socket | The reason of Erlang/OTP: for example `:econnrefused`, `:nxdomain`, `:timeout`, `:closed`, or `{:tls_alert, {alert, text}}` for an alert of TLS. |
| An error of HTTP/1.1 | `{:http1, reason}`: for example `{:http1, :invalid_status_line}`. |
| An error of HTTP/2 | `{:http2, reason}`: for example `{:http2, {:server_closed_request, :cancel}}` for a RST_STREAM frame of the server, `{:http2, {:server_closed_connection, code, text}}` for a GOAWAY frame with an error code, `{:http2, {:flow_control_error, text}}` for a server that sends more data than a window, `{:http2, :refused}` for the third connection of a request that ended before the server accepted a stream, or `{:http2, {:settings_timeout, text}}` when the server did not acknowledge the SETTINGS frame of the client in the connect time limit. |
| A failure of the handler of the setting `:service_worker` | `{:service_worker, reason}`, with the exception, or the reason of the stop. For a `Web.TypeError` of the handler, `fetch` rejects with that error. See [The service worker](service-worker.md). |
| A failure of the proxy, or a response with the status 407 | `{:proxy, reason}`: for example `{:proxy, :econnrefused}` or `{:proxy, {:status, 407}}`. See [Proxy](proxy.md). |
| No stored response for a request with `cache: "only-if-cached"` | `:not_cached`, also when the cache is off. See [The HTTP cache](http-cache.md). |

## The status text

The field `status_text` of a response follows the HTTP version of its
connection. An HTTP/2 response has no reason phrase, thus its status text is
`""`, as the Fetch Standard specifies. For HTTP/1.1, the text is the usual
reason phrase of the status (for example `"OK"` for 200), because the HTTP
client does not give the phrase that the server sent.
