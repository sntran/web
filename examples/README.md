# Examples

Each example is a script that runs in this project:

```shell
mix run examples/demo.exs
```

Start with `demo.exs`. Each script tells what it shows in its first
comment, and each step has a comment.

Most examples need no network. An example that needs an HTTP server or a
WebSocket server starts it on `127.0.0.1`, on a free port, with Bandit and
Plug. Bandit and Plug are dependencies of the `dev` and `test`
environments of this project, not of the package. In the tables, "Nothing"
means no network and no server outside the script.

## Fetch and streams

| Example | What it shows | Needs |
| --- | --- | --- |
| `demo.exs` | A short tour: `fetch`, a body as a stream, `tee` and `pipe_through`, an abort signal, and a governor. | Nothing |
| `service_worker.exs` | The setting `:service_worker`: a handler between `fetch` and the network. It keeps the responses in a `Cache`, and gives them when the server is gone. | Nothing |
| `fetch_pool.exs` | `CountingGovernor` limits the requests that run at the same time. Many processes share a governor that has a name in a supervision tree. | Nothing |
| `stream/byte_counter_stream.exs` | A response body goes through `tee` to a writable stream and to a transform stream. Each one counts the bytes. | Nothing. With a URL as the argument, the network. |
| `stream/live_round_trip.exs` | A pipeline of transform streams: compress, decompress, and decode. It compares the formats `gzip`, `brotli`, and `zstd`, and their levels. | Nothing |
| `stream/hardened_pipeline.exs` | An abort signal stops a pipeline whose source has no end, and cancels the source. | Nothing |
| `secure_byob_stream.exs` | A byte stream with a BYOB reader: the consumer gives the buffer, and each read fills it. | Nothing |
| `streaming_upload_proxy.exs` | A proxy reads a multipart upload of 1 GiB with `Web.FormData`, and sends the file to a server as a stream. The memory stays flat. | Nothing |

## Servers

| Example | What it shows | Needs |
| --- | --- | --- |
| `handler.exs` | A handler of HTTP requests: `use Web` with `fetch/2`, routes with `URLPattern`, a stream body, a limit for the body of a request, `ExtendableEvent.wait_until/2`, and the next plug. | Nothing |
| `interactive_page.exs` | A page that shows each change at once: forms, commands, links, a WebSocket or server-sent events, and `<template for>`. The files are in `interactive_page/`, and the guide [Interactive pages](../guides/interactive-pages.md) explains them. | A browser |
| `tcp_listener.exs` | A handler of TCP connections: `connect/2`, with the listener of `Web` in a supervision tree. | Nothing |

The other examples that need an HTTP server also have a handler for it.

## Network clients

| Example | What it shows | Needs |
| --- | --- | --- |
| `web_socket.exs` | `WebSocket` with events, and `WebSocketStream` with a readable stream and a writable stream. | Nothing |
| `event_source.exs` | `EventSource`: message events, an event type, and the new connection with `Last-Event-ID` after the server closes the stream. | Nothing |
| `smtp_client.exs` | `Web.connect/2`: an SMTP login on a TCP socket that starts TLS, with a line stream from `line_transform_stream.ex`. | An SMTP server with `STARTTLS` and `AUTH LOGIN`, and the variables `SMTP_HOST`, `SMTP_USERNAME`, and `SMTP_PASSWORD`. See the first comment of the script. |

## Messages and context

| Example | What it shows | Needs |
| --- | --- | --- |
| `async_context.exs` | `Web.AsyncContext`: the value of a variable and the logger metadata go into the callbacks of promises and streams, and into `Snapshot.wrap/1`. | Nothing |
| `secure_worker.exs` | `Web.MessageChannel`: a worker gets a port with a transfer, and its secrets stay behind that port. | Nothing |
| `cluster_auth_sync.exs` | `Web.BroadcastChannel` between two nodes, with a structured clone of the message. The listener runs in the empty `AsyncContext`: the message has the request ID. | Erlang distribution: `epmd` (the script starts it when it is on the `PATH`), and a host name that the short names of Erlang can use. |

## Other APIs of the platform

| Example | What it shows | Needs |
| --- | --- | --- |
| `url_routing.exs` | `URLPattern` routes requests. `URL` and `URLSearchParams` read and change a URL. | Nothing |
| `web_crypto.exs` | The Web Cryptography API: random UUIDs, a digest, AES-GCM, Ed25519 signatures with a JSON Web Key, and an X25519 key agreement. | Nothing |
| `web_locks.exs` | The Web Locks API: an exclusive lock, shared locks, `if_available`, and a signal that stops the wait. | Nothing |
| `performance_timing.exs` | Marks, measures, and the Resource Timing entries of `fetch`, with a `PerformanceObserver`. | Nothing |

`line_transform_stream.ex` is a module, not a script: a transform stream
that gives one chunk for each line. `smtp_client.exs` loads it with
`Code.require_file/2`.
