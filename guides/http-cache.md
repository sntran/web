# The HTTP cache

`Web.fetch/2` can keep responses in an HTTP cache, as a browser does: the rules
are those of the Fetch Standard and of RFC 9111. A fresh response answers a later
request with no connection, and a stale one goes to the server for a validation.

The cache is off by default. The setting `:http_cache` turns it on:

```elixir
# config/runtime.exs
import Config

config :web, http_cache: :private
```

```elixir
use Web

# The server sends `Cache-Control: max-age=60`.
url = "https://example.com/news"

await(Response.text(await(fetch(url))))
# This response comes from the memory: the server gets no request.
await(Response.text(await(fetch(url))))

for entry <- Performance.get_entries_by_name(url), do: entry.delivery_type
# => ["", "cache"]
```

The code does not change: `Cache-Control`, `Expires`, `ETag`, `Last-Modified`,
`Vary`, and `Age` of the server control the cache.

## Select the kind of the cache

All the processes of the node share the cache. In a server, one node does the
requests of many users: a response for one user must not go to a different user.
Thus you select the kind.

| Value | For | What it stores |
| --- | --- | --- |
| `false` | The default. | Nothing. |
| `:private` | A program for one user, or a service whose requests are all for the service itself. | Also a response with `Cache-Control: private`, and a response with no explicit time (see "The time of a response"). |
| `:shared` | A server that does requests for more than one user. | Only what RFC 9111 permits a shared cache. |

A shared cache stores no response with `Cache-Control: private` or with
`Set-Cookie`. A response to a request with `Authorization` needs `public`,
`must-revalidate`, or `s-maxage`.

A stored response is for a request with the same identity. In a shared cache, the
identity has each header field that your code gives, other than the fields that
tell nothing about the user, such as `Accept` and `User-Agent`. Thus two requests
with a different `X-API-Key` do not share a response. In a private cache, the
identity has `Authorization`, `Cookie`, and `Host`. The cache keeps a digest of
these fields, and not their values.

A user can also be in the URL. A server that sends `Cache-Control: public` for
such a URL permits each cache to keep the response.

## The time of a response

A response is fresh for the time in `s-maxage` (a shared cache only), `max-age`,
or `Expires`. With no such time, a private cache uses 10 % of the time since
`Last-Modified`, with a limit of one day. A shared cache then validates the
response at each request.

A stale response with an `ETag` or a `Last-Modified` goes to the server for a
validation. The request has `If-None-Match` or `If-Modified-Since`. After the
answer 304, the promise gives the stored response with the status 200 and the new
header fields. Each other answer goes to the caller.

With `stale-while-revalidate` (RFC 5861), a stale response answers at once, and
one process in the background validates it. This process stops after 300 seconds
at most.

## The cache mode of a request

The option `:cache` is the cache mode of the Fetch Standard:

| Mode | The effect |
| --- | --- |
| `"default"` | The rules of this guide. |
| `"no-store"` | The request does not read the cache, and does not write to it. |
| `"reload"` | The request goes to the server, and the cache stores the response. |
| `"no-cache"` | The server validates the stored response, also a fresh one. |
| `"force-cache"` | The stored response answers, also a stale one. With no stored response, the request goes to the server. |
| `"only-if-cached"` | As `"force-cache"`, but a request with no stored response rejects with `Web.TypeError` and the cause `:not_cached`. It needs `mode: "same-origin"`. |

```elixir
use Web

await(fetch(url, cache: "no-cache"))
await(fetch(url, cache: "only-if-cached", mode: "same-origin"))
```

A request with a conditional header field of your code, such as `If-None-Match`,
has the mode `"no-store"` in place of `"default"`: your code gets the answer 304.

The mode `"only-if-cached"` never uses the network. Thus a request with this mode
rejects also when the setting `:http_cache` is `false`, when its method is not
`GET` or `HEAD`, and when it has the header field `Range`: the cache has no
response for it.

The directives of a header field `Cache-Control` of the request have their effect
in the mode `"default"`: `no-cache`, `no-store`, `max-age`, `max-stale`,
`min-fresh`, and `only-if-cached`, which gives the status 504 with no stored
response.

## The writes

A request with an unsafe method, such as `POST`, `PUT`, or `DELETE`, always goes
to the server. When its response is not an error, the cache removes the responses
of its URL, and of the URLs in `Location` and `Content-Location` of the same
origin. The cache does this before the promise fulfils: a request after the write
gets the new state.

This is for the requests of the same node. The cache of a different node keeps
its responses until they are stale.

## What the cache does not store

* The response to a request with a method that is not `GET`. A `HEAD` request can
  get the header fields of a stored response.
* A part of a response (the status 206). A request with `Range` goes to the
  server, other than with the mode `"only-if-cached"`.
* A body that your code did not read to its end. The response goes in the cache
  when the last byte comes: before that, a second request goes to the server.
* A body that is larger than an eighth of the quota: 8 MiB by default.

The body goes in the cache after the content decoding. The cache is in memory,
thus a new start of the node starts with an empty cache.

The requests of a `Web.EventSource` and the handshake of a WebSocket do not use
the cache. With the setting `:service_worker`, the handler gets the request
before the cache: see [The service worker](service-worker.md).

This cache is not `Web.Cache`, whose items your code writes and reads: see
[Caches](caches.md).

## Settings

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, http_cache: kind` | `false` | The kind of the cache: `false`, `:private`, or `:shared`. A change has its effect at the next fetch. |
| `config :web, http_cache_quota: bytes` | 67108864 (64 MiB) | The largest size of the stored responses: the header fields and the bodies. When a new response does not fit, the responses that no request used for the longest time go away. `:infinity` gives no limit. |
