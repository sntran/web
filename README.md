# 🌐 Web: the APIs of the Web Platform for the BEAM
> The APIs of the WHATWG, W3C, WinterTC, and TC39 Standards for Elixir, with
> a process for each object whose state changes.

[![Build Status](https://github.com/sntran/web/workflows/CI/badge.svg)](https://github.com/sntran/web/actions)
[![Coverage Status](https://coveralls.io/repos/sntran/web/badge.svg?branch=main)](https://coveralls.io/r/sntran/web?branch=main)
[![Hex.pm](https://img.shields.io/hexpm/v/web.svg)](https://hex.pm/packages/web)
[![Docs](https://img.shields.io/badge/hexdocs-latest-blue.svg)](https://hexdocs.pm/web)

---

## 🚀 What the library is
`Web` gives Elixir the APIs that browsers, Deno, Node.js, and Cloudflare
Workers share: `fetch`, streams, URLs, events and abort signals, messages,
sockets, WebSockets, the Web Cryptography API, and more. The names and the
behavior come from the Standards, in Elixir forms: `Web.fetch/2`,
`Web.ReadableStream.pipe_through/3`, `Web.AbortController.abort/2`. Code and
knowledge from the Web Platform thus apply to Elixir with few changes.

The library is made for the BEAM:

* **Processes**: a stream, a message port, a socket, and a WebSocket are
  processes, and an abort signal has a process while something waits for its
  abort. Each process of the application can use them at the same time.
* **Streams with backpressure**: the body of a request or of a response is a
  stream. The library keeps a full body in memory only when the code asks
  for it, for example with `Web.Response.text/1`.
* **An own HTTP client**: HTTP/1.1 and HTTP/2 on `gen_tcp` and `ssl`, with a
  pool of connections. The package needs no other package at run time.
* **Tests from the browsers**: the tests run the JavaScript files of
  web-platform-tests in QuickJS against the library: 53433 of 58877 tests
  pass. See [Web Platform Tests](guides/web-platform-tests.md).
* **Specifications of the concurrency**: TLA+ specifications model the
  concurrent parts, and property tests compare the code with them. See
  [Specifications](guides/specifications.md).

---

## 📦 Installation

Add `web` to the dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:web, "~> 0.5.0"}
  ]
end
```

The package needs Elixir 1.19 or later and Erlang/OTP 28 or later. The
tests run on Elixir 1.19 with Erlang/OTP 28, on Elixir 1.20 with Erlang/OTP
29.0, 29.1, and 29.2, and on Elixir 1.21.0-rc.0 with Erlang/OTP 29.2.

The library is the application `:web`: its processes start with that
application. Some APIs, for example `URL`, `SubtleCrypto`, and
`TextDecoder`, also work before that time: see "Before the start of the
application" in `Web`.

For a first look, run the tour in this repository:

```shell
mix run examples/demo.exs
```

The directory [`examples/`](https://github.com/sntran/web/tree/main/examples)
has an index of all the examples.

---

## 🛠 The "Web-First" DSL

The functions have the names of the Web APIs, in Elixir form: the names are
in snake_case, and the object is the first argument. For example,
`params.set("q", query)` is `URLSearchParams.set(params, "q", query)`. A
struct is a value: a function that changes an object returns a new struct. Only a
document of `DOMParser` is live, as in a browser: each of its nodes sees a change.

`use Web` imports `fetch/2`, `await/1`, `using/2`, `structured_clone/2`,
`report_error/2`, `connect/2`, `atob/1`, `btoa/1`, the timers, and the URI
functions, for example `encode_uri_component/1`. It also gives an alias to
the modules of the interfaces, for example `URL` for `Web.URL`.
`Web.SyntaxError` and `Web.Node` have no alias: the aliases would hide the
`SyntaxError` and the `Node` of Elixir.

The alias `File` hides the `File` of Elixir. `use Web, except: [File]`
keeps the module of Elixir, and `use Web, only: [Response, fetch: 1]` gives
only the names of the list.

```elixir
defmodule GitHub do
  use Web

  @spec repositories(String.t()) :: Promise.t()
  def repositories(query \\ "elixir") do
    url = URL.new("https://api.github.com/search/repositories")

    params =
      URL.search_params(url)
      |> URLSearchParams.set("q", query)
      |> URLSearchParams.append("sort", "stars")

    url = URL.search(url, URLSearchParams.to_string(params))

    headers = Headers.new(%{
      "Accept" => "application/vnd.github.v3+json"
    })

    request = Request.new(url,
      method: "GET",
      headers: headers,
      redirect: "follow",
      signal: AbortSignal.timeout(30_000)
    )

    # A promise of the JSON of the response.
    fetch(request) |> Promise.then(&Response.json/1)
  end
end

GitHub.repositories() |> Web.await() |> Map.keys()
# => ["incomplete_results", "items", "total_count"]
```

The macro `using` releases a resource at the end of its block, as the
`using` declaration of ECMAScript. The resource is released also when the
block raises. The forms are `using name <- expression do`,
`using name = expression do`, and `using expression do`.

```elixir
use Web

using channel <- BroadcastChannel.new("audit-log") do
  BroadcastChannel.post_message(channel, %{status: "started"})
end
# => :ok
```

A message port, a broadcast channel, an event source, a `WebSocket`, a
`WebSocketStream`, a socket, a reader, a writer, a `GovernorToken`, and an
Erlang port are disposable: see `Web.Symbol`. A value that is not
disposable raises `Web.TypeError` before the block runs, and `nil` has no
disposal. When the block and the disposal fail, the macro raises
`Web.SuppressedError` with the two errors.

---

## ⚡ Three examples

Three requests, but only two at the same time:

```elixir
use Web

governor = CountingGovernor.new(2)
urls = ["https://example.com", "https://example.net", "https://example.org"]

requests = for url <- urls, do: Governor.with(governor, fn -> fetch(url) end)
await(Promise.all(requests)) |> Enum.map(& &1.status)
# => [200, 200, 200]
```

A stream through a compression, with backpressure:

```elixir
use Web

ReadableStream.from(["Hello, ", "🌍"])
|> ReadableStream.pipe_through(TextEncoderStream.new())
|> ReadableStream.pipe_through(CompressionStream.new("gzip"))
|> ReadableStream.pipe_through(DecompressionStream.new("gzip"))
|> ReadableStream.pipe_through(TextDecoderStream.new())
|> Enum.join()
# => "Hello, 🌍"
```

A handler for HTTP requests. `Web` is a plug, for example in a Phoenix router
(`forward "/hello", Web, Hello`) or on Bandit:

```elixir
defmodule Hello do
  use Web

  @impl Web
  def fetch(request, _event) do
    name = URLSearchParams.get(URL.search_params(URL.new(Request.url(request))), "name")
    Response.json(%{hello: name || "web"})
  end
end

children = [{Bandit, plug: {Web, Hello}, port: 4000}]
```

---

## 📖 Guides

Each guide tells the rules, the settings, and the limits of one topic, with
examples. The [documentation](https://hexdocs.pm/web) of each module has the
details of its functions.

### Fetch and the network

* **[Fetch](guides/fetch.md)**: `fetch`, `Request`, `Response`, `Headers`, and
  the bodies as streams. The limits of a body, the redirects, and the errors.
* **[The HTTP client](guides/http-client.md)**: HTTP/1.1 and HTTP/2, the time
  limits, the pool of connections, and the content codings.
* **[The HTTP cache](guides/http-cache.md)**: `Cache-Control`, the validation of
  a stale response, and the cache modes of `fetch`. It is off by default.
* **[Caches](guides/caches.md)**: `CacheStorage` and `Cache` of the Service
  Workers Standard, which keep responses in memory.
* **[Proxy](guides/proxy.md)**: the HTTP proxy of `fetch`, of the sockets, and
  of the WebSockets.
* **[TCP and TLS sockets](guides/sockets.md)**: `connect/2` of the Sockets API
  of WinterTC (`start_tls/1` upgrades a socket).
* **[WebSockets](guides/websockets.md)**: `WebSocket` and `WebSocketStream`, as
  a client with `permessage-deflate`, and in a handler.
* **[Server-sent events](guides/server-sent-events.md)**: `EventSource`.

### Servers

* **[Handlers](guides/handlers.md)**: a module with `fetch/2` and `connect/2`,
  as the handlers of a WinterTC runtime. `Web` is a `Plug` for HTTP, and a TCP
  and TLS listener for `connect/2`.
* **[Interactive pages](guides/interactive-pages.md)**: a page that shows each
  change at once, with forms, server-sent events or a WebSocket, and
  `<template for>`.
* **[The service worker](guides/service-worker.md)**: a handler between
  `Web.fetch/2` and the network.
* **[Tests with no network](guides/testing.md)**: how a test of your
  application gives the responses of its requests.

### Streams and data

* **[Streams](guides/streams.md)**: `ReadableStream` (also of bytes, with BYOB
  readers), `WritableStream`, `TransformStream`, `TextEncoderStream`,
  `TextDecoderStream`, `CompressionStream`, and `DecompressionStream`.
* **[URLs and URL patterns](guides/urls.md)**: `URL`, `URLSearchParams`,
  `URLPattern`, `encode_uri_component/1`, and the other URI functions.
* **[Files and forms](guides/files-and-forms.md)**: `Blob`, `File`, and
  `FormData`.
* **[HTML and XML](guides/html.md)**: `DOMParser` reads and changes a page or XML,
  with CSS selectors, `XMLSerializer` writes XML, and `HTMLRewriter` changes the
  HTML of a response while it goes through.
* **[Binary data](guides/binary-data.md)**: `ArrayBuffer` with the resizable
  buffers of ECMAScript 2024, and `Uint8Array` with the base64 and hex of
  ECMAScript 2026.
* **[Cryptography](guides/cryptography.md)**: the Web Cryptography API
  (`crypto`, `crypto.subtle`, and `CryptoKey`) on `:crypto` and `:public_key`
  of Erlang/OTP, with some of the Modern Algorithms (Ed448, X448,
  ChaCha20-Poly1305, SHA-3, ML-KEM, and ML-DSA).

### Concurrency and events

* **[Promises and concurrency](guides/promises.md)**: `Promise`,
  `AsyncContext`, and `Governor` of the TC39 proposal "concurrency control".
* **[Iterators](guides/iterators.md)**: the iterator helpers and the async
  iterator helpers of TC39.
* **[Events and abort signals](guides/events.md)**: `EventTarget`, `Event`,
  `CustomEvent`, `AbortController`, and `AbortSignal` (with `timeout/1` and
  `any/1`).
* **[Messages](guides/messages.md)**: `structured_clone/2`, `MessageChannel`
  and `MessagePort` of the HTML Standard, and `BroadcastChannel` to the
  channels of all the connected nodes.
* **[Timers, error reports, and locks](guides/timers-and-locks.md)**:
  `set_timeout/3`, `set_interval/3`, `report_error/2`, the Web Locks API
  (`navigator.locks`), and `navigator.userAgent`.
* **[Console and performance](guides/performance.md)**: `Console` for `Logger`,
  `Performance` with marks and measures, `PerformanceObserver`, and the
  Resource Timing of each fetch.

### Operation and compliance

* **[Settings](guides/settings.md)**: the table of all the settings.
* **[Security](guides/security.md)**: untrusted URLs and data, TLS, and the
  passwords in logs.
* **[Web Platform Tests](guides/web-platform-tests.md)**: the results of the
  tests of the browsers, and the differences of the library.
* **[Specifications](guides/specifications.md)**: the TLA+ specifications of
  the concurrent parts.

## 🧪 Contributing

`CONTRIBUTING.md` gives the rules for a change: the compliance with the Web
Standards, the TLA+ specifications, the property tests, and the gate.
`BENCHMARKS.md` gives the results of the scripts in `bench/`, and
`CHANGELOG.md` gives the changes of each version.

```shell
# The gate of CONTRIBUTING.md
mix format --check-formatted
MIX_ENV=test mix compile --warnings-as-errors
mix credo --strict
mix test --warnings-as-errors
MIX_ENV=test mix coveralls
```

`mix precommit` is a short form for a local check: it formats the code,
and runs `mix credo --strict` and `mix test --cover`.

* * * * *

Built with ❤️ for the Elixir community.
