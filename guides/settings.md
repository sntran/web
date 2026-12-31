# Settings

A setting is a key of the application `:web`. No setting is necessary: each one
has a default.

```elixir
# config/runtime.exs
import Config

config :web,
  max_body_size: 10_485_760,
  user_agent: "MyApp/1.0"
```

The library reads `:http_protocols` and `:user_agent` when the application
`:web` starts. It reads each other setting when it uses the setting.

## Requests

| Setting | Default | What it sets | Guide |
| --- | --- | --- | --- |
| `:brotli` | `:elixir` | The decoder of brotli: `:elixir`, `:native`, or `:not_requested`. | [The HTTP client](http-client.md) |
| `:http_cache` | `false` | The HTTP cache of `Web.fetch/2`: `false`, `:private`, or `:shared`. | [The HTTP cache](http-cache.md) |
| `:http_cache_quota` | 67108864 (64 MiB) | The largest size of the HTTP cache. | [The HTTP cache](http-cache.md) |
| `:http_protocols` | `[:http1]` | The versions of HTTP: `:http1`, `:http2`, or the two. | [The HTTP client](http-client.md) |
| `:max_body_size` | `:infinity` | The largest body that a read of all the bytes takes. | [Fetch](fetch.md) |
| `:max_brotli_windows` | 33554432 (32 MiB) | The largest sum of the windows of the `br` codings of a response. | [Fetch](fetch.md) |
| `:max_content_codings` | 5 | The largest number of content codings of a response. | [Fetch](fetch.md) |
| `:proxy` | `:system` | The HTTP proxy of each connection. | [Proxy](proxy.md) |
| `:service_worker` | `nil` | The handler between `Web.fetch/2` and the network. | [The service worker](service-worker.md) |
| `:tls_options` | `[]` | The options of `:ssl` for each TLS connection. | [TCP and TLS sockets](sockets.md) |
| `:user_agent` | The name and the version of the package | The header `User-Agent`, and `navigator.userAgent`. | [The HTTP client](http-client.md) |

## Times of a connection

| Setting | Default | What it limits | Guide |
| --- | --- | --- | --- |
| `:connect_timeout` | 10000 ms | The open of a connection. | [The HTTP client](http-client.md) |
| `:headers_timeout` | 300000 ms | The wait for the head of a response. | [The HTTP client](http-client.md) |
| `:pool_idle_timeout` | 4000 ms | The time that an idle connection stays open. | [The HTTP client](http-client.md) |
| `:pool_timeout` | 300000 ms | The wait for a free connection of the pool. | [The HTTP client](http-client.md) |
| `:receive_timeout` | 300000 ms | The wait for the next message of the network. | [The HTTP client](http-client.md) |
| `:refused_retry_delay` | 1000 ms | The wait before the third attempt of a request that an HTTP/2 server refused. | [The HTTP client](http-client.md) |
| `:send_timeout` | 30000 ms | The send of bytes that the server does not take. | [The HTTP client](http-client.md) |
| `:unread_body_timeout` | 300000 ms | The time that a body with no reader keeps its connection. | [Fetch](fetch.md) |

## WebSockets, events, and messages

| Setting | Default | What it sets | Guide |
| --- | --- | --- | --- |
| `:broadcast_governor` | `nil` | The governor that limits the rate of `Web.BroadcastChannel.post_message/2`. | [Messages](messages.md) |
| `:event_source_max_backoff` | 60000 ms | The longest wait before a new connection. | [Server-sent events](server-sent-events.md) |
| `:event_source_max_event_size` | 67108864 (64 MiB) | The largest event. | [Server-sent events](server-sent-events.md) |
| `:event_source_min_reconnection_time` | 500 ms | The shortest wait before a new connection. | [Server-sent events](server-sent-events.md) |
| `:web_socket_idle_timeout` | 60000 ms | The time with no bytes from the client that closes a WebSocket of a handler. Also an option of the plug. | [WebSockets](websockets.md) |
| `:web_socket_max_message_size` | 67108864 (64 MiB) | The largest message of a WebSocket. Also an option of the plug. | [WebSockets](websockets.md) |
| `:web_socket_origins` | `[]` | The other origins whose pages can open a WebSocket of a handler. Also an option of the plug. | [WebSockets](websockets.md) |

## Data, promises, and handlers

| Setting | Default | What it sets | Guide |
| --- | --- | --- | --- |
| `:cache_quota` | 67108864 (64 MiB) | The largest size of all the caches of the node. | [Caches](caches.md) |
| `:form_data_max_header_size` | 262144 (256 KiB) | The largest header section of one part of a form. | [Files and forms](files-and-forms.md) |
| `:linger` | 5000 ms | The time that a promise keeps its outcome after the first `await`. | [Promises and concurrency](promises.md) |
| `:max_array_buffer_length` | 4294967296 (4 GiB) | The largest length that a length argument can allocate. | [Binary data](binary-data.md) |
| `:read_body_options` | `[length: 65_536, read_length: 65_536]` | The options of each read of the body of a request to a handler. | [Handlers](handlers.md) |
| `:unawaited_promise_timeout` | `:infinity` | The time that a settled promise keeps an outcome that no code took. | [Promises and concurrency](promises.md) |
| `:url_pattern_match_limit` | 1000000 | The largest count of steps of a match of a URL pattern. | [URLs and URL patterns](urls.md) |
