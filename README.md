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
  web-platform-tests in QuickJS against the library: 53302 of 58757 tests
  pass. See [Testing & Compliance](#-testing--compliance).
* **Specifications of the concurrency**: TLA+ specifications model the
  concurrent parts, and property tests compare the code with them.

### The APIs
* **Fetch**: `fetch`, `Request`, `Response`, `Headers`, and the bodies as
  streams. `CacheStorage` and `Cache` of the Service Workers Standard keep
  responses in memory.
* **Streams**: `ReadableStream` (also of bytes, with BYOB readers),
  `WritableStream`, `TransformStream`, `TextEncoderStream`,
  `TextDecoderStream`, `CompressionStream`, and `DecompressionStream`.
* **URLs and data**: `URL`, `URLSearchParams`, `URLPattern`,
  `encode_uri_component/1` and the other URI functions, `TextEncoder`,
  `TextDecoder`, `Blob`, `File`, `FormData`, and `structured_clone/2` with
  transferable `ArrayBuffer`s, ports, and streams.
* **Binary data**: `ArrayBuffer` with the resizable buffers of ECMAScript
  2024, and `Uint8Array` with the base64 and hex of ECMAScript 2026.
* **Events and abort signals**: `EventTarget`, `Event`, `CustomEvent`,
  `AbortController`, and `AbortSignal` (with `timeout/1` and `any/1`).
* **Messages**: `MessageChannel` and `MessagePort` of the HTML Standard, and
  `BroadcastChannel` to the channels of all the connected nodes.
* **Network**: `WebSocket` and `WebSocketStream` with `permessage-deflate`,
  `EventSource` for server-sent events, and `connect/2` of the Sockets API
  of WinterTC, for TCP and TLS sockets (`start_tls/1` upgrades a socket).
* **Handlers**: a module with `fetch/2` and `connect/2`, as the handlers of
  a WinterTC runtime. `Web` is a `Plug` for HTTP (in Phoenix or on Bandit),
  and a TCP and TLS listener for `connect/2`.
* **Cryptography**: the Web Cryptography API (`crypto`, `crypto.subtle`,
  and `CryptoKey`) on `:crypto` and `:public_key` of Erlang/OTP, with some
  of the Modern Algorithms (Ed448, X448, ChaCha20-Poly1305, SHA-3, ML-KEM,
  and ML-DSA).
* **Concurrency of TC39**: `Promise`, `AsyncContext`, the iterator helpers
  and the async iterator helpers, `Symbol.dispose` with a `using` macro,
  and `Governor` of the proposal "concurrency control".
* **Timers, errors, and locks**: `set_timeout/3`, `set_interval/3`,
  `report_error/2`, the Web Locks API (`navigator.locks`), and
  `navigator.userAgent`.
* **Times**: `Console` for `Logger`, `Performance` with marks and measures,
  `PerformanceObserver`, and the Resource Timing of each fetch.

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

The directory [`examples/`](examples/README.md) has an index of all the
examples.

---

## 🛠 The "Web-First" DSL

The functions have the names of the Web APIs, in Elixir form: the names are
in snake_case, and the object is the first argument. For example,
`params.set("q", query)` is `URLSearchParams.set(params, "q", query)`. A
struct is a value: a function that changes an object returns a new struct.

`use Web` imports `fetch/2`, `await/1`, `using/2`, `structured_clone/2`,
`report_error/2`, `connect/2`, `atob/1`, `btoa/1`, the timers, and the URI
functions, for example `encode_uri_component/1`. It also gives an alias to
the modules of the interfaces, for example `URL` for `Web.URL`.
`Web.SyntaxError` has no alias: the alias would hide the `SyntaxError` of
Elixir.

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

📖 API Usage & Examples
-----------------------

### ⚡ Concurrency & Async Logic

`Web.fetch/2` has no option for the number of requests that run at the
same time, as in the Fetch Standard. To limit the work, use a governor of
the TC39 proposal "concurrency control": `Web.Governor` and
`Web.CountingGovernor`.

```elixir
use Web

# Two requests at the same time, at most.
governor = CountingGovernor.new(2)
urls = ["https://example.com", "https://example.net", "https://example.org"]

requests =
  for url <- urls do
    Governor.with(governor, fn ->
      fetch(url)
    end)
  end

responses = await(Promise.all(requests))
Enum.map(responses, & &1.status)
# => [200, 200, 200]
```

The calls of one process get their tokens in the sequence of the calls.
`Governor.wrap/2` gives a function that holds a token for each call, and
`Governor.wrap_iterator/2` gives a `Web.AsyncIterator` that holds a token
for each step of an iterator, as `wrapIterator(it)`: see
[Async Iterator Helpers](#-async-iterator-helpers).
`AbortableGovernor.acquire_abortable/1` gives the promise of a token and a
function `abort`: an abort before the token comes rejects the promise with
an `AbortError`.

A token belongs to the process that acquired it. When that process stops,
also with a failure, the governor takes the token back. Thus the capacity
cannot decrease. An acquisition, a release, an abort, and the stop of a
waiter cost constant time, also with a long queue. The governor ignores a
message that it does not know.

A governor from `CountingGovernor.new/1` is a value. It has a process only
while a token is in use or an acquisition waits. Thus a process that lives
for a long time, such as a `GenServer` or a LiveView, can make as many
governors as it needs. For a governor that all the processes of an
application use, put it in a supervision tree:

```elixir
children = [
  {Web.CountingGovernor, capacity: 4, name: MyApp.FetchLimit}
]

governor = Web.CountingGovernor.get(MyApp.FetchLimit)
```

An async function returns a `Web.Promise`. The executor of a promise runs
in a different process, with the `Web.AsyncContext` of the caller: the
values of the variables, and the `Logger` metadata.

```elixir
use Web

response = await fetch("https://api.github.com/zen")
text = await Response.text(response)

# Wait for two promises. The result is the list [:ok, text].
pair = await Promise.all([
  Promise.resolve(:ok),
  Promise.resolve(text)
])
```

A promise behaves as it does on the Web. Any process can `await` it, and can
`await` it more than one time. `Promise.then/3`, `Promise.catch/2`, and
`Promise.finally/2` return a new promise immediately. `Promise.then/3` takes
the callbacks `on_fulfilled` and `on_rejected`, and `nil` is `undefined`.
`Promise.try/2` calls a function now and gives a promise of its result.
`Promise.all/1`, `Promise.all_settled/1`, `Promise.any/1`, and
`Promise.race/1` accept pending promises.

The `await` of a promise that rejects exits with the reason. For a function
that raises, the reason is the exception that `rescue` gives, also for an error
of Erlang: `KeyError`, not `{:badkey, key}`. With two callbacks, the outcome is
a value:

```elixir
await(Promise.then(fetch(url), &{:ok, &1}, &{:error, &1}))
# => {:ok, %Response{}}, or {:error, %Web.TypeError{}}
```

The BEAM has one rule that the Web does not have: a pending promise has an
owner, which is the process that made it. The promise stops when its owner
stops. After a promise settles, it keeps its outcome until the first
`await` or chained promise, and then for a linger time (5000 ms by default,
`config :web, linger: ms`). Keep the awaited value, not the promise, when
you need the value later. The promise of a read of a stream reader keeps its
result only until the first `await` or chained promise: a loop of reads
keeps no chunk that it took.

A settled promise that no process awaits has no time limit, as on the Web:
it stays until its owner stops. In a long process, fire-and-forget code
such as `Web.fetch(url) |> Promise.then(&log/1)` thus keeps one process for
each call. The setting limits that time:

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, unawaited_promise_timeout: ms` | `:infinity` (no limit) | The time that a settled promise keeps an outcome that no `await` or chained promise took. After that time, the promise stops: a rejection that no code handled has its report, and a later `await` exits with `Web.TypeError`. Use a time that is longer than the longest wait between a settlement and its first `await`. |

`Promise.with_resolvers/0` gives a promise, and the functions `resolve` and
`reject` that settle it from any process.

```elixir
use Web

{promise, resolve, _reject} = Promise.with_resolvers()

Task.start(fn ->
  resolve.(%{status: :ready})
end)

await(promise)
# => %{status: :ready}
```

A variable of `Web.AsyncContext` has a value while a function runs. The
callbacks of the promises and the streams that the function starts get the
same value, also in a different process.

```elixir
use Web

request_id = AsyncContext.Variable.new(name: "request_id")

AsyncContext.Variable.run(request_id, "req-42", fn ->
  # The executor runs in a different process, and gets the value.
  Promise.new(fn resolve, _reject ->
    resolve.(AsyncContext.Variable.get(request_id))
  end)
  |> await()
end)
# => "req-42"
```

`AsyncContext.Snapshot.wrap/1` takes the context now, and gives a function
that runs in that context at a later time, also in a different process.

### 🔁 Async Iterator Helpers

`Web.AsyncIterator` has the helpers of the TC39 proposal "async iterator
helpers": `from/1`, and the methods `map`, `filter`, `take`, `drop`,
`flat_map`, `reduce`, `to_array`, `for_each`, `some`, `every`, and `find`.
The methods take each async iterator of the library: a `Web.AsyncIterator`,
the iterator of `ReadableStream.values/2`, and the iterator of
`Governor.wrap_iterator/2`. `from/1` also takes an enumerable.

```elixir
use Web

urls = ["https://example.com", "https://example.net", "https://example.org"]

# Two fetches at the same time. The list has the sequence of the URLs.
urls
|> AsyncIterator.from()
|> AsyncIterator.map(fn url -> Promise.then(fetch(url), & &1.status) end)
|> AsyncIterator.to_array(2)
|> await()
# => [200, 200, 200]

# A stream is a source, and an async iterator is an enumerable.
ReadableStream.from(["a", "b", "c"])
|> ReadableStream.values()
|> AsyncIterator.filter(&(&1 != "b"))
|> Enum.to_list()
# => ["a", "c"]
```

A method that gives an iterator is lazy: it reads its source only at the
first `next/1`. A method that gives a value returns a promise. A callback
gets the value and its counter. An error of a callback rejects, and closes
the source with `return/1`.

Concurrent calls of `next/1` on a helper run at the same time, and get
their results in their sequence. `flat_map` reads its inner iterator one
time for each call, at the same time, up to a window of max(1, the values
that the inner iterator gave), and reads its source again only after the
end of the inner iterator, as the champion of the proposal specifies. The
concurrency argument of the TC39 proposal "concurrency control" (a
governor, or an integer for a `CountingGovernor` of that capacity) lets
`to_array`, `for_each`, `some`, `every`, `find`, and `reduce` read many
values at the same time, with the same result. `limit/2` gives an iterator
that reads its source only with a token of a governor. `return/1` comes
after the calls of `next/1` before it.

`buffered(iterator, limit, prepopulate \\ false)` reads ahead for you: a
loop that takes one value at a time then gets the concurrency of the
helpers before it. `limit` is a governor or an integer. The iterator starts
its reads at the first `next/1` (or at once with `prepopulate`), and keeps
`limit` reads ahead. A promise of `next/1` that is not settled counts
towards the buffer, thus the loop below runs the mapper for 5 values at the
same time, not 6.

```elixir
use Web

1..100
|> AsyncIterator.from()
|> AsyncIterator.map(fn id -> fetch("https://example.com/items/#{id}") end)
|> AsyncIterator.buffered(5)
|> Enum.each(fn response -> IO.puts(response.status) end)

# Two calls of next at the same time read the inner list at the same time.
iterator = AsyncIterator.flat_map(AsyncIterator.from([1, 2]), &[&1, &1 * 10])
[first, second] = [AsyncIterator.next(iterator), AsyncIterator.next(iterator)]
{await(first), await(second)}
# => {%{value: 1, done: false}, %{value: 10, done: false}}
```

### 🔂 Iterator Helpers

`Web.Iterator` has the iterator helpers of ECMAScript 2025: `from/1`,
`next/1`, `return/1`, and the methods `map`, `filter`, `take`, `drop`,
`flat_map`, `reduce`, `to_array`, `for_each`, `some`, `every`, and `find`.
`to_async/1` gives a `Web.AsyncIterator`, as `toAsync()` of the proposal
"async iterator helpers". An iterator keeps its state in a process that
belongs to the process that made it: each `next/1` gives the next value.

```elixir
use Web

iterator = Iterator.from(["a", "b", "c", "d"])
Iterator.next(iterator)
# => %{value: "a", done: false}

iterator
|> Iterator.map(fn letter, index -> {index, letter} end)
|> Iterator.filter(fn {index, _letter} -> index > 1 end)
|> Iterator.to_array()
# => [{2, "d"}] (the first next/1 took "a")

Stream.iterate(1, &(&1 + 1))
|> Iterator.from()
|> Iterator.drop(2)
|> Iterator.take(3)
|> Enum.to_list()
# => [3, 4, 5]

[[1, 2], [3]] |> Iterator.from() |> Iterator.flat_map(& &1) |> Iterator.reduce(&+/2)
# => 6

Iterator.from(1..5) |> Iterator.reduce(fn acc, value -> acc + value end, 100)
# => 115

Iterator.from(1..5) |> Iterator.for_each(&IO.puts/1)
# => :ok (after it prints 1 to 5)

numbers = fn -> Iterator.from(1..5) end
{Iterator.some(numbers.(), &(&1 > 4)), Iterator.every(numbers.(), &(&1 > 4)),
 Iterator.find(numbers.(), &(&1 > 2))}
# => {true, false, 3}

# return/1 closes the iterator: an enumerable runs its code for the end.
counter = Stream.resource(fn -> 1 end, &{[&1], &1 + 1}, fn _n -> IO.puts("closed") end)
counter = Iterator.from(counter)
Iterator.next(counter)
# => %{value: 1, done: false}
Iterator.return(counter)
# => %{value: nil, done: true} (after it prints "closed")

# toAsync(): the async helpers take a sync iterator.
Iterator.from([1, 2]) |> Iterator.to_async() |> AsyncIterator.to_array() |> await()
# => [1, 2]
```

An error of a callback raises in the caller of `next/1`, after the helper
closes its source. As in ECMAScript 2025, a callback that is not a function
or a limit that is not valid closes the iterator, and then raises. A
`Web.Iterator` is an `Enumerable`: a halt of the enumeration closes the
iterator.

### 🛑 Abort Signals and Events

`AbortController` and `AbortSignal` of the DOM Standard stop a fetch, a
pipe, a lock request, the opening handshake of a `WebSocketStream`, and a
listener. `AbortSignal.timeout/1` aborts with a `TimeoutError`, and
`AbortSignal.any/1` aborts when one of its signals aborts. A signal is an
`EventTarget`: the listeners of its event `abort` run in the process that
aborts it, before `AbortController.abort/2` returns. `AbortSignal.aborted?/1`,
`AbortSignal.reason/1`, and `AbortSignal.throw_if_aborted/1` read a state and
wait for no process. The signal of `AbortSignal.any/1` has the reason of the
first abort.

A controller and a signal are values. A signal has a process only while
something waits for its abort, for example a request or a listener. Thus a
process that lives for a long time, such as a `GenServer` or a LiveView, can
make a controller, an `AbortSignal.timeout/1`, or an `AbortSignal.any/1` for
each request: after the request, nothing stays for the signal. A reason that
you give to `AbortController.abort/2` stays for the linger time (5000 ms by
default). Then `AbortSignal.reason/1` gives an `AbortError`.

```elixir
use Web

controller = AbortController.new()
signal = AbortSignal.any([controller.signal, AbortSignal.timeout(5_000)])

promise = fetch("https://example.com", signal: signal)
AbortController.abort(controller)

promise |> Promise.catch(fn error -> error.name end) |> await()
# => "AbortError"
```

`EventTarget.new/0` makes a target for your own events. `dispatch_event/2`
runs the listeners in the calling process, with the options `:capture`,
`:passive`, `:once`, and `:signal` of the DOM Standard:

```elixir
use Web

target =
  EventTarget.new()
  |> EventTarget.add_event_listener("ping", &IO.puts(&1.detail), once: true)

EventTarget.dispatch_event(target, CustomEvent.new("ping", detail: "pong"))
# => {target, true} (after it prints "pong")
```

The abort of the `:signal` of a listener removes the listener. The signal
keeps the abort algorithm only while the listener is on its target: a
remove of the listener, or the stop of the target, removes the algorithm.
Thus a signal that lives for a long time can be the signal of many
listeners. The target reads the signal when it adds the listener, with no
message to the signal: a signal that aborted takes no listener, also when
it aborts while a process adds the listener.

### ⏳ A Process That Lives for a Long Time

A `GenServer` or a LiveView does many pieces of work in one process. An
object that stays until the stop of its owner then adds up:

* `AbortController`, `AbortSignal`, and `CountingGovernor.new/1` give values.
  They have a process only while something waits for them, and they leave
  nothing after the work.
* A promise that no code awaits, a target of `EventTarget.new/0`, and a
  stream that is not read to its end have a process until their owner stops.
  Await each promise, and read or cancel each stream.
* A message port, a broadcast channel, a `WebSocket`, and an `EventSource`
  stay until you close them, or until their owner stops.

When you cannot do this, do the work in a `Task`: the task is then the owner,
and all its objects go away when it stops.

```elixir
use Web

Task.start(fn ->
  target = EventTarget.new()
  response = await fetch("https://example.com", signal: AbortSignal.timeout(5_000))
  # Use the target and the response here.
  {target, response.status}
end)
```

### 🌊 Zero-Buffer Streaming

A stream is a process with a queue. The high water mark of the queue is
the limit: when the queue is full, the stream does not pull from its
source. This is the backpressure of the Streams Standard.

A stream has an owner: the process that made it. A stream stops after it
is ended and all its chunks are read. A reader that holds the lock keeps
it until that reader gets the end: `done`, or the error. Thus a slow
reader, such as a server that writes the last chunk to a slow client,
does not lose the end. A stream also stops when its owner stops and no
process has locked it. A halt, such as `Enum.take/2`, cancels the stream.

A stream of bytes in memory has no process until a stream read: the body of
`Web.Response.new/1` for a binary, and the body of a small `fetch`
response. The body functions, such as `Web.Response.text/1`, take its
bytes with no process. `get_reader/1`, `pipe_to/3`, and `Enum` start the
stream process at that time. `pipe_through/3` of such a body, or of
`ReadableStream.from/1` with a list, starts no process: the process of the
transform takes the chunks. Thus the compression of a small body is fast:
see `BENCHMARKS.md`.

Read or cancel each response body that comes slowly. A body that no
process starts to read releases its connection after 300 seconds
(`config :web, unread_body_timeout: ms`), and a later read rejects.

The process of a request stops to read its connection while it has
64 KiB of the body that no reader took: the backpressure. The adjacent
pieces of the body that are smaller than 1 KiB join into one binary, and a
DATA frame of HTTP/2 with no data gives no piece: a server that sends a
body in pieces of one byte does not make the memory much larger than the
bytes. The content decoder also gives its output only as the reader takes
it. Thus a read of the body stream, for example with `get_reader/1` or
`Enum`, keeps a small compressed body that expands much in a small
quantity of memory. Each
stage of the decoder makes output only when the next stage or the reader
takes it, and one pull of the decoder does a limited quantity of work.
The work counts the steps of the brotli decoder also: a header of a
meta-block can need much work for few bytes. Thus a body whose decode
gives much data that a later coding drops, or that needs much work for
little output, does not stop the process: an abort or a cancel stops the
decode at once. While no reader waits for the body, the decoder does the
work of four pulls with no output at most, and then waits for the next
read. When a later coding of `br` ends, the earlier codings stop: they do
not decode the data that it drops.

A read of all the bytes, for example `Web.Response.text/1`, keeps all the
decoded body in memory. A small compressed body can expand much: for
example, 75 bytes of brotli can give 80 MiB. The setting `:max_body_size`
limits these reads. A stream read has no limit, because it has
backpressure. A read of all the bytes has no backpressure: when the
process of the read stops, for example because the caller of `text/1`
stops, the process of the request stops the body and closes the
connection. It does not read the rest of the body.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, max_body_size: bytes` | `:infinity` (no limit) | The largest body, after the content decoding, that a read of all the bytes takes: `array_buffer/1`, `blob/1`, `bytes/1`, `form_data/1`, `json/1`, and `text/1`. For `multipart/form-data`, the limit applies to all the bytes that the parser of the form takes, also the entries that it keeps in memory for a later call. A larger body rejects the read with `Web.TypeError`, and the read cancels the body: the connection closes, and the decoder stops. With no setting, the parser of a live form can keep in memory up to the size of the body for entries that a caller did not ask for yet, for example the entries before the last entry when the caller asks for the last entry first. |
| `config :web, max_content_codings: count` | 5 | The largest number of content codings in the headers `Content-Encoding` of a response, also codings that the library does not know. A response with more codings is a network error: `fetch` rejects with `Web.TypeError`, and the field `cause` is `:too_many_content_codings`. curl has the same limit. |
| `config :web, max_brotli_windows: bytes` | 33554432 (32 MiB) | The largest sum of the windows of the `br` codings of a response. The first byte of each brotli stream gives the size of its window: 16 MiB at most. Thus the default accepts two `br` codings with the largest window. A larger sum is a network error: a read of the body rejects with `Web.TypeError`. The brotli decoder in Elixir keeps 1.25 times each window at most, thus approximately 40 MiB for the codings of a response by default. `:infinity` gives no limit. A `DecompressionStream` has no such limit: its stages are the choice of the caller. |

A connection of HTTP/2 that the requests share does not stop for one
request. There, the window of a stream goes back to the server only for
the bytes that a reader took: a request holds one window (4 MiB) of a body
at most, and a slow reader does not stop the other requests. The receive
timeout does not apply while the server waits for the reader.

A server runtime has no guard for the forbidden request-header names of
the Fetch Standard. But a header field that changes the framing of a
request can make the server read a part of the body as a second request
(request smuggling). Thus `fetch` applies the rules of undici, the `fetch`
of Node.js, to these fields of the caller. A request with
`Transfer-Encoding`, `Keep-Alive`, `Upgrade`, or `Expect`, with a
`Connection` that is not `close` or `keep-alive`, or with a
`Content-Length` that is not the length of its body rejects with
`Web.TypeError`, and makes no connection. A request with no body can have
only `Content-Length: 0`. A body from a stream with a `Content-Length` goes
with no chunked coding: when the stream gives more or fewer bytes, the
request fails, and its connection closes. With `Connection: close`, the
connection closes at the end of the response. A request can have one
`Host`, with a host and an optional port (RFC 9112 and RFC 9110): two
fields, or a value such as `a.com/x`, reject with `Web.TypeError`. A
`Host` of the caller stays for the origin of the URL, and a redirect to a
different origin removes it. A redirect to a URL with a user name or a
password is a network error.

On HTTP/1.1, the names of the header fields go in the case of the caller,
and the names that the library adds in the case of the Standard. HTTP/2 has
names in lower case only. The option `:referrer` gives the header `Referer`,
with the default policy `"strict-origin-when-cross-origin"`: a request to a
different origin gets only the origin of that URL. The option
`:referrer_policy` and the header `Referrer-Policy` of a redirect change the
policy. See "The referrer" in the documentation of `Web.fetch/2`.

After the status 421 (Misdirected Request), `fetch` sends the request again
one time, on a new connection, as the Fetch Standard specifies. A body from
a stream cannot go again: the caller then gets the 421.

`fetch` follows a redirect 20 times at most, as the Fetch Standard
specifies. A redirect to a different origin removes `Authorization`,
`Cookie`, `Host`, and `Proxy-Authorization`. It keeps the other header
fields of the caller (for example a key in `X-API-Key`) and the body of a
307 or a 308, also to an `http:` URL, as the Standard and undici do. A
body from a stream cannot go a second time: a redirect that is not 303 is
then a network error, also a 301 or a 302 for `POST`. A response with two
`Location` fields is a network error, as the Standard specifies. With
`redirect: "manual"`, the promise fulfils with the redirect response as it
comes from the network: its status, `Location`, `Set-Cookie`, and body.
The Standard gives an opaque-redirect response with no such data, but
undici gives the response as it comes, as the library does.

`fetch` and `Web.connect/2` have no guard against server-side request
forgery (SSRF). They connect to a loopback address, to a private address,
to a link-local address such as `169.254.169.254`, and to each port (`fetch`
refuses only the bad ports of the Fetch Standard, and `Web.connect/2`
refuses no port, as the Sockets API of WinterTC). They look up a name when
they connect, also for each redirect: a check of the addresses of a name
before the call does not stop DNS rebinding. An application that uses a
URL or an address from an untrusted source must do its own check, for
example with a proxy that refuses the private addresses, and with
`redirect: "manual"` for each redirect. The proxy is not such a check
with `proxy: :system`: see [Proxy](#proxy).

The option `:integrity` is the integrity metadata of the Fetch Standard
(W3C Subresource Integrity). The fetch reads the full body, and the promise
fulfils only when the body matches a digest of the strongest algorithm of
the metadata: `sha256`, `sha384`, or `sha512`. Else the fetch gives a
network error. Metadata with no known algorithm gives no check.

`fetch` has no time limit for a full request, as in the Fetch Standard. Use
`AbortSignal.timeout/1` for that limit. Five settings limit the wait for
the network:

| Setting                             | Default   | Time                                                              |
| ----------------------------------- | --------- | ----------------------------------------------------------------- |
| `config :web, connect_timeout: ms`  | 10000 ms  | To open a connection: the look-up, the connects, and TLS.         |
| `config :web, headers_timeout: ms`  | 300000 ms | From the send of the request to the end of the final head.        |
| `config :web, pool_timeout: ms`     | 300000 ms | To wait for a free connection of the pool of the origin.          |
| `config :web, receive_timeout: ms`  | 300000 ms | To wait for the next message: a part of the head or of the body.  |
| `config :web, send_timeout: ms`     | 30000 ms  | To send bytes that the server does not take.                      |

A request that fails for one of these limits rejects with `Web.TypeError`.
The field `cause` is `:headers_timeout` for the limit of the head,
`:pool_timeout` for the wait for a connection of the pool, and `:timeout`
for the other limits. The value `:infinity` removes a limit.
Each message of the network starts the receive timeout again. The limit
of the head is `headersTimeout` of undici: it starts one time, when the
request (with its body) is on the network. An interim response (1xx), a
part of the head, and a new attempt of the request do not start it again.
Thus a server cannot keep a request with no response for a long time. The
limit holds also when the server sends with no gap, for example interim
responses as fast as the client reads them: the client examines the limit
before each read, and keeps nothing for an interim response. At the limit,
the connection closes, or the stream of a shared HTTP/2 connection gets
`RST_STREAM`. Each request of a redirect has its own limit, as in undici.
The body has no such limit: a slow body has only the receive timeout. A send that fails for its limit closes the connection,
and the request does not go again: a part of it can be on the network. The
other requests that started on a shared HTTP/2 connection also fail. The
limit of a send applies also to the connections of `Web.EventSource`,
`Web.WebSocket`, and `Web.WebSocketStream`. A socket of `Web.connect/2`
has no such limit: a peer that reads slowly is normal for a stream of
bytes.

`fetch` uses HTTP/1.1. The setting `:http_protocols` selects the HTTP
versions. The connection pools read it when the application starts.

| Setting                                         | Versions                                                                                                                                                                    |
| ----------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `config :web, http_protocols: [:http1]`         | HTTP/1.1 only. This is the default.                                                                                                                                         |
| `config :web, http_protocols: [:http2]`         | HTTP/2 only. The requests of an origin share one connection.                                                                                                                |
| `config :web, http_protocols: [:http1, :http2]` | The server of a TLS connection selects the version (with ALPN). With HTTP/2, the requests of an origin share one connection, as in a browser. An `http:` URL uses HTTP/1.1. |

The HTTP client of `fetch` is in the library. It has its own connection for
HTTP/1.1 (RFC 9112) and for HTTP/2 (RFC 9113, with the header compression of
RFC 7541): the library has no dependency for HTTP. Its sockets come from the
TCP and TLS client of `Web.connect/2`: the library has one client for
`connect` and for `fetch`. A request with no header `User-Agent` gets the
name and the version of the package, as RFC 9110 gives for the header: for
example `web/0.5.0`. The value does not tell the versions of Elixir and
Erlang/OTP: a request to a server on the Internet must not give them to an
attacker. `navigator.userAgent` (`Web.Navigator.user_agent/0`) has the same
value. The setting `config :web, user_agent: "MyApp/1.0"` gives another
value. The application reads the setting at its start, and does not start
with a value that does not follow the grammar of RFC 9110. A request with no
header `Accept` gets the value `*/*`, and a `POST` or a `PUT` with no body
gets `Content-Length: 0`, as the Fetch Standard specifies. A TLS connection
that offers HTTP/2 (ALPN `h2`) offers the default cipher suites of
Erlang/OTP, without the suites that RFC 9113 prohibits for HTTP/2.

Each origin (a scheme, a host, and a port) has a pool of 25 connections. A
request waits for a free connection. Its signal stops the wait, and the
setting `:pool_timeout` limits it: a browser has no such limit, but a
server that keeps the 25 connections must not keep the other requests of
the origin for all time. A pool that stops with a failure, for example at
the stop of the application, rejects the requests that wait with
`Web.TypeError`. The process of the request owns the socket
while the response comes, thus no other process is between the network
and the response. With `[:http2]`, one process of the origin owns the
shared connection. With `[:http1, :http2]`, the first new connection of a
TLS origin that selects HTTP/2 becomes the shared connection, and the next
requests of the origin use it. A request on an idle connection that the
server closed goes again one time at most, on a different connection. RFC
9110 (section 9.2.2) tells that the server can have done a request that it
read before its close. Thus a request with a method that is not idempotent
(not GET, HEAD, OPTIONS, PUT, or DELETE), for example POST, goes again only
when no byte of it went on the network: the socket of the connection was
closed before the write. Else the fetch rejects with `Web.TypeError`. A
request that an HTTP/2 server did not process goes again on a new
connection, with each method (see below). A request with a body from a
stream does not go again, except when the shared connection stopped before
it took the request: the body starts only when the shared connection took
the request.

An idle connection of a pool closes after the idle time, as RFC 9112
(section 9.6) permits. A pool with no connection in use and no request that
waits stops after the idle time, and closes its idle connections. Thus a
server that sends redirects to many origins does not keep a pool and its
connections for each origin. The next request of the origin starts a new
pool. The default idle time is the `keepAliveTimeout` of undici, the HTTP
client of Node.js.

A shared HTTP/2 connection with no stream (no request, no tunnel of a
WebSocket, no response body that waits for its reader, and no request in
its queue) closes after the same idle time. Its process leaves the
registry of the origin first, thus the next request starts a new
connection. Then it sends GOAWAY with NO_ERROR (RFC 9113, section 6.8),
closes its socket, and stops. A request that found the connection in the
registry before the stop, and whose message came after the stop, goes on a
new connection: this new attempt does not count for the limit of the new
attempts after a refusal. A new stream stops the idle time, and the end of
the last stream starts it again.

| Setting                              | Default | Time                                                                                                                                                                                                                                                                                                                                                  |
| ------------------------------------ | ------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `config :web, pool_idle_timeout: ms` | 4000 ms | Before an idle connection of a pool closes, before a pool with no connection in use stops, and before a shared HTTP/2 connection with no stream closes. `:infinity` gives no limit. For a value that is not a non-negative integer or `:infinity`, `fetch` rejects with a `Web.TypeError`, and the constructor of a WebSocket raises `ArgumentError`. |

An HTTP/2 server that refuses a request (a RST_STREAM frame with
REFUSED_STREAM, or a connection that ends before the server accepted one of
its streams), or that does not process it (a GOAWAY frame whose last stream
identifier is below the stream of the request), gets the request 3 times at
most: then the fetch rejects with `Web.TypeError` and the error of the last
attempt. Chromium has the same limit. The second attempt goes at once. The
third attempt waits, as in the HTTP/2 client of Go: a server that refuses
for a short time, for example while it opens a new connection, can then
accept the request. The signal of the request stops the wait, and the
receive timeout does not apply in the wait.

| Setting                                | Default | Time                                                                                                                                              |
| -------------------------------------- | ------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| `config :web, refused_retry_delay: ms` | 1000 ms | Before the third attempt of a request that an HTTP/2 server refused or did not process, with a random time of up to 10 % more. `0` gives no wait. |

The option `:priority` of `fetch` and of `Request.new/2` (`"high"`,
`"low"`, or `"auto"`) is the header field `priority` of RFC 9218 on an
`http:` or `https:` URL. `"high"` sends `priority: u=1`, `"low"` sends
`priority: u=5`, and `"auto"` sends no field. A header `priority` of the
request stays as it is. A request that is made from a request keeps the
priority, and a redirect keeps it.

A request that fails on the network rejects with `Web.TypeError`, and the
field `cause` has the failure:

| Failure | The field `cause` |
| ------- | ----------------- |
| An error of the socket | The reason of Erlang/OTP: for example `:econnrefused`, `:nxdomain`, `:timeout`, `:closed`, or `{:tls_alert, {alert, text}}` for an alert of TLS. |
| An error of HTTP/1.1 | `{:http1, reason}`: for example `{:http1, :invalid_status_line}`. |
| An error of HTTP/2 | `{:http2, reason}`: for example `{:http2, {:server_closed_request, :cancel}}` for a RST_STREAM frame of the server, `{:http2, {:server_closed_connection, code, text}}` for a GOAWAY frame with an error code, `{:http2, {:flow_control_error, text}}` for a server that sends more data than a window, `{:http2, :refused}` for the third connection of a request that ended before the server accepted a stream, or `{:http2, {:settings_timeout, text}}` when the server did not acknowledge the SETTINGS frame of the client in the connect time limit. |
| A failure of the handler of the setting `:service_worker` | `{:service_worker, reason}`, with the exception, or the reason of the stop. For a `Web.TypeError` of the handler, `fetch` rejects with that error. See [The service worker](#the-service-worker). |
| A failure of the proxy, or a response with the status 407 | `{:proxy, reason}`: for example `{:proxy, :econnrefused}` or `{:proxy, {:status, 407}}`. See [Proxy](#proxy). |

An HTTP/2 connection of the client permits no server push. It gives the
server a window of 4 MiB for each stream and of 16 MiB for the connection,
and it accepts a header list of 256 KiB at most. It tells the server that
it uses no priority signal of RFC 7540, and a PRIORITY_UPDATE frame of a
server is a connection error. A request body of a known length has the
header `content-length`, also when it is larger than a window of flow
control. A server must acknowledge the SETTINGS frame of the client in the
connect time limit: the first message of the server after the limit with
no acknowledgement closes the connection.

Each request has its own signal, as the Fetch Standard specifies:
`Request.new/2` and `Request.clone/1` make a new `AbortSignal` that depends
on the signal of the option `:signal`, or on the signal of the input
request. An abort of that signal aborts the signal of the request. The
signal of a request has no process until an operation needs one, such as
a listener: `Request.new/2` and `fetch` start no process for it, and a
read such as `AbortSignal.aborted?/1` reads the signal that it depends on.

The field `status_text` of a response follows the HTTP version of its
connection. An HTTP/2 response has no reason phrase, thus its status text
is `""`, as the Fetch Standard specifies. For HTTP/1.1, the text is the
usual reason phrase of the status (for example `"OK"` for 200), because
the HTTP client does not give the phrase that the server sent.

`fetch` decodes the body of a response with the header `Content-Encoding`,
as the Fetch Standard specifies: `gzip`, `x-gzip`, `deflate`, `br`, and
`zstd`. The body is decoded chunk by chunk, and the headers of the response
do not change. A request with no header `accept-encoding` sends the codings
that the library can decode. A body with a coding that the library does
not know is not changed. The window of `zstd` is 8 MiB at most, as RFC 9659
specifies for HTTP: a frame with a larger window is not valid, and a read
of the body rejects with `Web.TypeError`. The window of `br` is 16 MiB at
most (RFC 7932), and the first byte of each brotli stream gives its size.
The setting `:max_brotli_windows` limits the sum of the windows of the `br`
codings of a response: see the table of settings in "Zero-Buffer
Streaming".

The default decoder of brotli is in Elixir. It is approximately 5 to 7
times slower than the C decoder of brotli: on one core it gives 30 to 45 MB
of text each second, thus it takes approximately 8 MB (60 Mbit) of
compressed data each second. The decoders of gzip and zstd come from
Erlang/OTP: they take 60 MB and 170 to 200 MB of compressed text each
second. The setting `:brotli` selects the decoder of `br`, and of the
format `"brotli"` of `DecompressionStream`:

| Setting | Effect |
| ------- | ------ |
| `config :web, brotli: :elixir` | The decoder in Elixir. A request accepts `br`. This is the default. |
| `config :web, brotli: :native` | The C decoder of the Hex package `brotli`. Add `{:brotli, "~> 0.3"}` to the dependencies of the application: the library does not depend on it. A request accepts `br`. |
| `config :web, brotli: :not_requested` | A request does not accept `br`: the header is `gzip, deflate, zstd`. A server that sends `br` all the same gets the decoder in Elixir. |

One call of the C decoder gives the output of its window at most (16 MiB),
and the library gives this output in pieces of 64 KiB. The pull that
makes the call counts all its output in its work: thus the process
answers its other messages after a call with much output. A setting that is
not valid, and `:native` when the application does not have the package
`brotli`, raise `ArgumentError`: `fetch` then rejects with a
`Web.TypeError`, and the field `cause` has the error.

A stream comes from an enumerable or from a source with the callbacks of
the Streams Standard. `tee/1` gives two branches, and `pipe_through/3`
sends a stream through a transform stream:

```elixir
use Web
alias Web.TransformStreamDefaultController

source = ReadableStream.from(["chunk1", "chunk2"])

# Two branches: each branch gets each chunk of the source.
[branch_a, branch_b] = ReadableStream.tee(source)

upper =
  ReadableStream.pipe_through(
    branch_a,
    TransformStream.new(%{
      transform: fn chunk, controller ->
        TransformStreamDefaultController.enqueue(controller, String.upcase(chunk))
      end
    })
  )

{Enum.to_list(upper), Enum.to_list(branch_b)}
# => {["CHUNK1", "CHUNK2"], ["chunk1", "chunk2"]}
```

`CompressionStream` and `DecompressionStream` have the formats `"gzip"`,
`"deflate"`, `"deflate-raw"`, and `"brotli"` of the Compression Standard. The
readable side of a compression stream has the high water mark 0, as the
Standard specifies: a write waits until a reader asks for a chunk. Thus read
and write at the same time, for example with a pipe, and do not await a write
before the read.

The library also has two proposals for the Compression Standard, which can
change before they are in the Standard:

- The format `"zstd"` (issue 54), with the module `:zstd` of Erlang/OTP. A
  `DecompressionStream` takes a window of 128 MiB at most, as the program
  `zstd`. The limit of `fetch` is the limit of HTTP: 8 MiB (RFC 9659).
- The option `:level` of `CompressionStream.new/2` (issue 22):
  `CompressionStream.new("zstd", level: 19)`. The levels are 0 to 9 for
  `"gzip"`, `"deflate"`, and `"deflate-raw"`, 1 to 22 for `"zstd"`, and 0 to
  11 for `"brotli"`. A level that the format does not have raises
  `Web.RangeError`. The levels 20 to 22 of `"zstd"` have a window of 32 to
  128 MiB: do not use them for a body with `Content-Encoding: zstd`.

A high level of `"zstd"` holds a scheduler of the BEAM for each block of 128
KiB: approximately 1 ms at the level 3, 8 ms at the level 9, 50 ms at the
level 15, and 400 ms at the level 22. Use the levels above 9 only for data
that you compress one time and send many times.

`TextDecoder` and `TextDecoderStream` decode each encoding that the
Encoding Standard gives to `TextDecoder`: UTF-8, UTF-16LE and UTF-16BE, the
single-byte encodings (for example windows-1252, with the label `latin1`),
GBK, gb18030, Big5, EUC-JP, ISO-2022-JP, Shift_JIS, EUC-KR, and
x-user-defined. A character that two chunks divide is joined. A
`TextDecoder` is data: it has a small process only while a call with
`stream: true` keeps its state, until a call with no `stream` option.

```elixir
use Web

source = ReadableStream.from(["Hello, ", "🌍"])

encoded =
  source
  |> ReadableStream.pipe_through(TextEncoderStream.new())
  |> ReadableStream.pipe_through(CompressionStream.new("gzip"))
  |> ReadableStream.pipe_through(DecompressionStream.new("gzip"))
  |> ReadableStream.pipe_through(TextDecoderStream.new())

await(Response.text(Response.new(encoded)))
# => "Hello, 🌍"
```

#### Chunks of bytes

Each stream of bytes gives its chunks as `Uint8Array` values, as the Web
standards specify. This applies to the body of a request or a response, to
`Blob.stream/1`, to the readable side of a socket, of a compression stream,
and of `TextEncoderStream`, and to a default read of a byte stream.

```elixir
use Web

# All the bytes: use the functions of the body.
text = await(Response.text(await(fetch("https://example.com"))))

# Chunk by chunk: each chunk is a `Uint8Array`. A body can be read one time
# only, thus this example makes a second fetch.
response = await(fetch("https://example.com"))

for chunk <- response.body do
  IO.write(to_string(chunk))
end
```

Each consumer of bytes accepts a binary, a `Uint8Array`, or an
`ArrayBuffer`: the body of a request, a write to a socket, and a chunk for
a compression stream or for `TextDecoderStream`.

A byte stream (`type: "bytes"`) also has the BYOB reads ("bring your own
buffer") of the Streams Standard. The caller gives a `Uint8Array` view to
`ReadableStreamBYOBReader.read/3`, and a read gives not more bytes than
the view can hold. The source writes into the view through the
`ReadableStreamBYOBRequest` of `ReadableByteStreamController.byob_request/1`.
`ReadableStreamBYOBRequest.respond/2` takes the number of bytes that the
source wrote, or a binary to copy into the view.

As in the Streams Standard, a BYOB read moves the buffer into the stream:
the buffer that you gave becomes detached, and the result has a new view in
a buffer of the same length. Use `value.buffer` for the next read.

```elixir
use Web

stream =
  ReadableStream.new(%{
    type: "bytes",
    pull: fn controller ->
      case ReadableByteStreamController.byob_request(controller) do
        %ReadableStreamBYOBRequest{} = request ->
          ReadableStreamBYOBRequest.respond(request, "hello")

        nil ->
          :ok
      end
    end
  })

reader = ReadableStream.get_reader(stream, mode: "byob")
view = Uint8Array.new(5)

%{value: value, done: false} = await(ReadableStreamBYOBReader.read(reader, view))
to_string(value)
# => "hello"

# The first buffer is detached. Use the buffer of the result again.
ArrayBuffer.detached?(view.buffer)
# => true
view = Uint8Array.new(value.buffer)
```

For a full buffer-reuse example, run:

```shell
mix run examples/secure_byob_stream.exs
```

A stream also has the async iterator of the Streams Standard, and a queuing
strategy can have its own `size` function. The function runs in the
process that enqueues the chunk:

```elixir
use Web

iterator = ReadableStream.values(ReadableStream.from(["a", "b"]))
await(ReadableStreamAsyncIterator.next(iterator))
# => %{value: "a", done: false}

# The limit is 10 bytes, and each chunk counts its bytes.
ReadableStream.new(
  %{
    start: fn controller ->
      ReadableStreamDefaultController.enqueue(controller, "abc")
      ReadableStreamDefaultController.desired_size(controller) |> IO.inspect()
    end
  },
  high_water_mark: 10,
  size: &byte_size/1
)
# Prints 7.
```

### 🗄 Caches

`Web.CacheStorage` and `Web.Cache` are `caches` and `Cache` of the Service
Workers Standard: named lists of requests and their responses that your code
fills and reads.

```elixir
use Web

cache = await(CacheStorage.open("pages v1"))
await(Cache.put(cache, "https://example.com/", Response.new("hello")))

response = await(Cache.match(cache, "https://example.com/"))
await(Response.text(response))
# => "hello"

# `add/2` does the fetch itself, and refuses a response that is not `ok`.
await(Cache.add(cache, "https://www.iana.org/"))
await(CacheStorage.delete("pages v1"))
# => true
```

A cache is not an HTTP cache: the items do not expire, `Cache-Control` has no
effect, and `Web.fetch/2` does not use a cache. The header `Vary` of a
response has its effect. A new version of the application opens a cache with a
new name, and deletes the old one.

All the processes of the node share the caches, which are in memory. A match of
a URL reads a table and sends no message: many processes can read at the same
time. Each write is atomic. A response for one user, for example a response
with `Cache-Control: private`, must not go in a cache that the requests of
other users read.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, cache_quota: bytes` | 67108864 (64 MiB) | The largest size of all the caches of the node: the requests, the headers, and the bodies. A larger `put/3`, `add/2`, or `add_all/2` rejects with `Web.QuotaExceededError`, and changes nothing. The read of a body stops when it is larger. The size of an item is its size in the external term format: many items with small bodies need approximately two times that memory. `:infinity` gives no limit. |

### 🔌 Capability Sockets

`Web.connect/2` opens a TCP or TLS socket, as `connect()` of the Sockets
API of WinterTC. The socket has a `ReadableStream` and a `WritableStream`,
with the same backpressure as the other streams of the library. Only a
process that has the struct of the socket can use it: the socket refuses a
request without the token of the struct.

```elixir
use Web

socket = Web.connect("example.com:443", secure_transport: "on")
await(socket.opened)

writer = WritableStream.get_writer(socket.writable)
reader = ReadableStream.get_reader(socket.readable)

request = "GET / HTTP/1.1\r\nhost: example.com\r\n\r\n"
await(WritableStreamDefaultWriter.write(writer, request))
chunk = await(ReadableStreamDefaultReader.read(reader))

# Each chunk of bytes is a `Uint8Array`. `to_string/1` gives its bytes.
binary_part(to_string(chunk.value), 0, 15)
# => "HTTP/1.1 200 OK"

Socket.close(socket)
```

An IPv6 address has brackets, as in a URL: `Web.connect("[::1]:8080")`, or
`Web.connect(%{hostname: "::1", port: 8080})`. The host parser of the URL
Standard parses the host of each form of the address, and the socket
connects to the host that it gives (`"Example.COM"` is `"example.com"`). A
host that the parser refuses, for example a host with a space, CR, LF,
`/`, or `@`, raises a `SocketError`. As the Sockets API of WinterTC, the
socket has no limit of ports or addresses: it connects to a loopback
address, to a private address, and to each port. An application that
connects to an address from an untrusted source must do its own check.
For a name, the socket
connects to each IPv4 address in sequence, and then to each IPv6 address,
as `fetch` does. The socket sends each write at once (the option `nodelay`
of TCP). The socket reads its connection only when the readable side wants
data: it asks for one message of the connection for each pull of the
stream. Thus the readable side keeps the bytes of its high water mark at
most (64 KiB), and one message more.

The socket closes as the Sockets API specifies. `Socket.close/2` cancels
the readable side and aborts the writable side with its reason, and the
promise `closed` fulfils with `nil`. A close of the connection by the peer
closes the socket too, unless the option `allow_half_open: true` keeps the
writable side open. A cancel of the readable side does not close the
socket, and a close of the writable side sends only the end of the data
(a TCP half close). When the connection fails, `opened` and `closed` reject
with a `SocketError`: a `Web.TypeError` with the reason of Erlang/OTP in
its field `cause`. The options `:sni` and `:alpn` give the name and the
protocols of the TLS handshake, and `opened` gives the protocol that the
server selected.

A TLS socket verifies the certificate of the server and its host name,
with the trust store of the operating system. When the system has none, for
example in a small container, add the package `castore` to your
application, or name a file in the setting `:tls_options`: with no
certificates, each TLS connection fails. `fetch` does the same: the two
functions have one TLS client, with the default versions and cipher suites of Erlang/OTP
(TLS 1.3 and TLS 1.2). A wildcard name of a certificate is for one label
(`*.example.com` is for `a.example.com`, and not for `a.b.example.com`),
with two or more labels after the wildcard (`*.com` is for no name). A host
that is an IP address must be in an entry `iPAddress` of the certificate,
and the handshake has no server name for it.

The setting `:tls_options` gives TLS options to the two functions: a
keyword list of options of the Erlang application `:ssl`. Each new
connection reads the setting. For example, this setting names a file of
private certificate authorities:

```elixir
config :web, tls_options: [cacertfile: "/etc/ssl/private-ca.pem"]
```

The option `verify: :verify_none` of the setting stops the verification.
Use it only for a test. The option `server_name_indication: :disable` stops
only the server name of the handshake: the library still checks the host
name in the certificate.

The option `:verify_fun` must be `{fun, state}`, with a function of arity
3 or 4. The library refuses the function of arity 1 of old releases of
`:ssl`: the check of the host name cannot cover it. A refused option is the
error of the connection: for example, the promise of `Web.fetch/2` rejects
with a `Web.TypeError` that has an `ArgumentError` as its cause. When the
options have two values for a key, the last value applies, as in `:ssl`.

`Socket.start_tls/1` starts TLS on a socket of
`Web.connect(address, secure_transport: "starttls")`, as `startTls()`. It
returns the new TLS socket at once, and its promise `opened` fulfils after
the handshake. The first socket closes, and `Socket.upgraded?/1` gives
`true` for it. The example below logs in to an SMTP server with
`STARTTLS`. It needs a server and an account:

```shell
SMTP_HOST=smtp.example.com SMTP_USERNAME=user SMTP_PASSWORD=secret \
  mix run examples/smtp_client.exs
```

#### Proxy

`fetch` and `Web.connect/2` can send their connections through an HTTP
proxy. The setting `:proxy` selects the proxy. Each new connection reads
the setting. A connection that is open keeps its path.

| Setting | Proxy |
| --- | --- |
| `config :web, proxy: :system` | The proxy of the environment variables. This is the default. |
| `config :web, proxy: nil` | No proxy. |
| `config :web, proxy: "http://user:password@proxy.example:3128"` | This proxy for each connection. |
| `config :web, proxy: [https: "proxy.example:3128", no_proxy: "internal.example"]` | A proxy for each kind of connection: `:http`, `:https`, and `:tcp` (`Web.connect/2`). `:no_proxy` gives the hosts that do not use a proxy. |

With `:system`, the library reads these variables:

| Connection | Variables, in sequence |
| --- | --- |
| `http:` | `http_proxy`, `all_proxy`, `ALL_PROXY` |
| `https:` | `https_proxy`, `HTTPS_PROXY`, `all_proxy`, `ALL_PROXY` |
| `Web.connect/2` | `all_proxy`, `ALL_PROXY` |
| Hosts with no proxy | `no_proxy`, `NO_PROXY` |

The library does not read `HTTP_PROXY` in upper case, because a CGI server
puts the request header `Proxy` in it ("httpoxy"). A variable with an empty
value is not set. With `:system`, a connection to `localhost`, to a name
that ends in `.localhost`, to 127.0.0.0/8, or to `::1` never uses a proxy.
A name with a dot at its end is the same host as the name with no dot:
`localhost.` also never uses a proxy. Thus with `:system`, the proxy is not
a guard against server-side request forgery (SSRF): a URL such as
`http://127.0.0.1:6379/` or `http://app.localhost/` goes direct, as in
Chrome and Go. A proxy URL or a keyword list in the setting sends each
connection through the proxy, also to a loopback host, except the hosts of
`no_proxy`.

A proxy URL with no scheme has the scheme `http:`. A URL with no port has
the port 80. The library has only the HTTP proxy. A proxy with a different
scheme, for example `socks5:` or `https:`, makes each connection that needs
it fail: the connection does not go direct. A user and a password in the
URL give the header `Proxy-Authorization` (Basic). Percent-encode the
special characters.

`no_proxy` is a list of entries with commas between them. In the setting,
it can also be a list of texts. The case of a letter has no effect.

| Entry | Hosts |
| --- | --- |
| `*` | Each host. |
| `example.com` | `example.com` and each subdomain. |
| `.example.com` or `*.example.com` | The subdomains only. |
| `10.1.2.3`, `::1`, `[::1]` | This address. |
| `10.0.0.0/8`, `fd00::/8` | Each address in the block. |
| `example.com:8080`, `[::1]:443` | The entry, for this port only. |

A name in the list does not match the addresses of the name: the library
does not look up a name for the check. One dot at the end of a name, in the
list or in the URL, has no effect, as in curl: the entry `example.com.`
matches `example.com`, and the entry `example.com` matches
`www.example.com.`. The entry `.` alone matches no host.

How a connection goes through the proxy:

- `https:`, `Web.connect/2`, and `http:` with
  `http_protocols: [:http2]`: the library sends `CONNECT host:port` to the
  proxy, and a 2xx answer opens a tunnel. The TLS handshake with the host,
  with ALPN, is in the tunnel. The requests of an origin with HTTP/2 share
  one tunnel. `Socket.start_tls/1` and `secure_transport: "on"` work in the
  tunnel.
- `http:` with HTTP/1.1: the library connects to the proxy, and sends each
  request in the absolute form (`GET http://host:port/path HTTP/1.1`) with
  the header `Proxy-Authorization`. A request that has its own header
  `Proxy-Authorization` keeps it. An answer of the proxy, for example 403
  or 502, is the response.

A response with the status 407 is a network error with the cause
`{:proxy, {:status, 407}}`, from a proxy or from a server. The Fetch
Standard specifies this for a fetch that cannot ask a user for the
credentials of the proxy. The connection of the response closes.

The setting `:connect_timeout` is one time limit for the connect to the
proxy, the answer to `CONNECT`, and the TLS handshake. The answer to
`CONNECT` also has the limit of a response head, `:headers_timeout`, from
the send of `CONNECT`: an interim answer (1xx) does not start it again,
also when the proxy sends with no gap. In Resource Timing, the connect
times include the proxy, and `secure_connection_start` is the start of the
TLS handshake in the tunnel.
The look-up times are for the name of the proxy: the proxy looks up the
name of the host.

A failure before the tunnel is open rejects with `Web.TypeError` ("fetch
failed: the proxy ...", or "SocketError: connection failed: the proxy ..."
for `Web.connect/2`). The field `cause` is `{:proxy, reason}`:

| Cause | Problem |
| --- | --- |
| `{:proxy, :econnrefused}`, `{:proxy, :timeout}`, `{:proxy, :headers_timeout}`, other socket reasons | The library cannot connect to the proxy, or the proxy does not answer in time. |
| `{:proxy, {:status, code}}` | The proxy answered `CONNECT` with the status `code`, which is not 2xx. A response with the status 407 also gives `{:proxy, {:status, 407}}`. |
| `{:proxy, {:http_error, line}}` | The answer is not HTTP. |
| `{:proxy, {:unsupported_scheme, "socks5"}}`, `{:proxy, :invalid_url}`, `{:proxy, :invalid_setting}` | The setting is not correct. |

No cause and no log line has the password of the proxy. The crash report
and `:sys.get_status/1` of a process of the library (the engine of a
WebSocket or of an event source, a shared HTTP/2 connection, a connection
pool) show `"[REDACTED]"` in the place of the password of a URL and of the
value of `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`,
and of the usual fields of an API key: `X-API-Key`, `API-Key`, and
`X-Auth-Token`. The `inspect` output of a `Web.URL`, `Web.WebSocket`,
`Web.WebSocketStream`, and `Web.EventSource` also shows `"[REDACTED]"` in
the place of the password: `Web.URL.href/1` and `url/1` keep it, as the
Standards specify. The `inspect` output of a `Web.Request` (its
`referrer`), a `Web.Response` (its `url`), and a `Web.Headers` (each URL
in `Location`, `Content-Location`, and `Referer`, for example the
`Location` of `Web.Response.redirect/2`) also shows `"[REDACTED]"` in the
place of the password, and their fields and getters keep it. The
`inspect` output of a `Web.Request` and a `Web.Response`, and a report of
a process that keeps one, show `"[REDACTED]"` in the place of the bytes
and of the source of the body: a body can have a password or a key. The
message of an error shows no value of these fields
and no password of a URL. For an input of a wrong type, such as a charlist,
a `URI`, or a map, the message gives the type of the input.

Through a proxy, the `remote_address` of `opened` is the address of the
call to `Web.connect/2`. The proxy connects to the host, so the socket does
not know the address of the host. The `local_address` is the local address
of the connection to the proxy.

### 🖥 Handlers

A handler is a module with the behaviour `Web`, as the default export of a
module of a WinterTC runtime. `fetch/2` gets each HTTP request, and gives a
`Response`. `connect/2` gets each TCP connection, as a `Socket`. The second
argument is a `Web.ExtendableEvent` with the `SocketInfo` of the connection.

```elixir
defmodule MyApp do
  use Web

  @hello URLPattern.new(%{pathname: "/hello/:name"})

  @impl Web
  def fetch(request, %{remote_address: address}) do
    case URLPattern.exec(@hello, Request.url(request)) do
      nil -> Response.new("Not Found", status: 404)
      match -> Response.json(%{hello: match.pathname.groups["name"], from: address})
    end
  end

  @impl Web
  def connect(socket, _event) do
    ReadableStream.pipe_to(socket.readable, socket.writable)
  end
end

children = [
  # HTTP: `Web` is a plug. The package `plug` is an optional dependency.
  {Bandit, plug: {Web, MyApp}, port: 4000},
  # TCP: a listener on `:gen_tcp`, with no dependency. `tls: [...]` gives TLS.
  {Web, handler: MyApp, port: 9000}
]
```

In a Phoenix router, `forward "/api", Web, MyApp` sends the requests of a
path to the handler. Put it in a scope with no alias, or add `alias: false`:
in `scope "/", MyAppWeb`, the name `Web` is `MyAppWeb.Web`.

```elixir
scope "/" do
  forward "/api", Web, MyApp
  # A limit for the body of a request: a larger one gets the status 413.
  forward "/notes", Web, handler: MyApp.Notes, max_body_size: 1_000_000
end
```

The URL of the request keeps the path of the `forward`: the pattern for
`/api/hello/Ann` is `/api/hello/:name`.

With no limit, `Request.json/1` and the other functions that read all the
bytes keep a body of each size in memory. Give `:max_body_size` to the plug
for a handler that uses them.

The endpoint of a new Phoenix application has `Plug.Parsers`, which reads the
bodies of forms and of JSON before the router. A read of such a body in the
handler rejects with an error that names `Plug.Parsers`. Put `plug Web, MyApp`
before `Plug.Parsers`, or take `:json` out of its parsers.

The groups of a `URLPattern` stay percent-encoded, and the parameters of a
route of Phoenix are decoded: see "The parts of the path" in `Web` for an
example that decodes a group.

A handler can also be a function: in a controller of
Phoenix, `Web.call(conn, fn request, event -> ... end)` sends a `Response`.
The request has the full URL, the headers with the
guard "immutable", and a body that reads the conn when the handler reads
it. Its signal aborts when the response is not complete: the client went
away, or the handler failed. A stream body of the response goes in chunks,
with backpressure. A failure of the handler is a failure of the plug: the
server sends the status 500, or the response of `Plug.ErrorHandler`. After
the head, a failure gives a response with no end. See `Web` for the
details.

A `Response` can have each status from 200 to 599, but Plug knows only the
registered ones. For a different one, such as 522 of Cloudflare, HTTP/1.1
needs its text in the configuration of Plug. Without it, the client gets the
status 500, and the log tells the setting. Plug reads it when it compiles:
`mix deps.compile plug --force` compiles it again.

```elixir
config :plug, :statuses, %{522 => "Connection Timed Out"}
```

The promises of a handler stop after the response. For work that must
continue, also when the client is gone, give its promise to `wait_until/2`,
as `event.waitUntil(promise)` of a Service Worker and `ctx.waitUntil(promise)`
of Cloudflare Workers. The response does not wait for it:

```elixir
def fetch(request, event) do
  visit = Web.fetch("https://log.example/", method: "POST", body: Request.url(request))
  ExtendableEvent.wait_until(event, visit)
  Response.new("Hello")
end
```

A handler that gives `nil` sends the request to the next plug, as a Service
Worker that does not call `respondWith()`. Thus a handler and a page of
Phoenix can have the same path: put `plug Web, MyApp` before the router.
Read the body only for a request that the handler takes: a `nil` after a
read of bytes is a failure. A handler is not a guard for the next plug: put
a check of the access in the pipeline of the router.

| Setting | Default | Use |
|---|---|---|
| `config :web, read_body_options: [...]` | `[length: 65_536, read_length: 65_536]` | The options of `Plug.Conn.read_body/2` for each read of the body of a request. |

For `connect/2`, each connection runs in its own process. The handler gets
the socket after the TLS handshake. The connection stays until the socket
closes. A failure of the handler goes to the report of an exception, and
closes the connection. The work of `wait_until/2` continues after the close
of the socket. The stop of the listener closes each connection, and stops
this work.

There is no WebSocket upgrade in a handler yet: each runtime has its own
API for it (`WebSocketPair` of Cloudflare, `Deno.upgradeWebSocket`). Phoenix
or `WebSock` serve WebSockets.

#### The service worker

In a browser, a Service Worker gets the event `fetch` for each request of a
page before the network, and for the request of the page itself. The setting
`:service_worker` gives this place to one handler of the application:

| Setting | Default | Use |
|---|---|---|
| `config :web, service_worker: MyApp` | `nil` (no handler) | The handler of the event `fetch`: a module with `fetch/2`, or a function with the same two arguments. |

The handler gets these requests:

- each request of `Web.fetch/2` on the node, before the network;
- each request from outside that comes to the plug `Web` with no handler in
  its options: `plug Web` in an endpoint of Phoenix, `forward "/api", Web` in
  its router, or `{Bandit, plug: Web, port: 4000}`.

`event.client_id` tells the two apart, as `clientId` of a `FetchEvent`. It is
the process that made the request, and `nil` for a request from outside:

```elixir
defmodule MyApp do
  use Web

  @item URLPattern.new(%{pathname: "/items/:id"})

  # A request from outside: the routes of the application.
  @impl Web
  def fetch(request, %{client_id: nil}) do
    case URLPattern.exec(@item, Request.url(request)) do
      nil -> nil
      match -> Response.json(%{id: match.pathname.groups["id"]})
    end
  end

  # A request of the application, before the network.
  def fetch(request, _event) do
    case URL.new(Request.url(request)) do
      %{hostname: "old.example"} -> Response.redirect("https://new.example/", 308)
      _other_host -> nil
    end
  end
end
```

Read `client_id` before the host. A client selects the header `Host`, thus a
request from outside can have the URL of a different server, for example of an
API that you call. For two handlers, name the handler of the requests from
outside in the options of the plug: `plug Web, MyApp`.

- `nil` sends a request of the application to the network, and a request from
  outside to the next plug. A request from outside never goes to the network
  without a call of the handler: the server is not an open proxy.
- A `Response` of the handler is the response of the fetch. The rules for a
  redirect, for the integrity metadata, and for an abort are the same as for
  a response of the network.
- A failure of the handler rejects the fetch with `Web.TypeError`. The field
  `cause` is `{:service_worker, reason}`.
- A `Web.fetch/2` of this handler goes to the network. Thus the handler can
  make the request itself, and change the response.

The handler also gets the requests of `Cache.add/2` and of an `EventSource`. A
`WebSocket`, `Web.connect/2`, and a `data:` or `blob:` URL do not go through it.
A relative `Location` of a response that the handler made is a network error,
because that response has no URL: use `Response.redirect/2` with a complete URL.
The entry of [Resource Timing](#resource-timing) has the start time of the
handler in the field `worker_start`.

#### Tests with no network

In a test, the setting can name a handler that gives the responses. No function
of the application needs an argument for the HTTP client. `client_id` is the
process of the test, also for a request in a `Task`, a promise, or a stream of
the test. Thus each test has its own responses, and the tests can run at the
same time:

```elixir
# config/test.exs
config :web, service_worker: MyApp.Network
```

```elixir
defmodule MyApp.Network do
  use Web

  # In test/test_helper.exs.
  def start, do: :ets.new(__MODULE__, [:named_table, :public])

  # In a test: the handler for the requests to a host.
  def stub(host, handler), do: :ets.insert(__MODULE__, {{self(), host}, handler})

  # A request with no handler rejects, and does not go to the network.
  @impl Web
  def fetch(request, event) do
    host = URL.hostname(URL.new(Request.url(request)))

    case :ets.lookup(__MODULE__, {event.client_id, host}) do
      [{_key, handler}] -> handler.(request, event)
      [] -> raise "No handler for the host #{host}."
    end
  end
end

defmodule MyApp.WeatherTest do
  use ExUnit.Case, async: true
  use Web

  test "gives the weather of a city" do
    MyApp.Network.stub("weather.example", fn request, _event ->
      assert Request.url(request) == "https://weather.example/today?city=Oslo"
      Response.json(%{"rain" => true})
    end)

    assert MyApp.Weather.today("Oslo") == {:ok, %{"rain" => true}}
  end
end
```

[Mox](https://hex.pm/packages/mox) can make this handler, because `Web` is a
behaviour: `Mox.defmock(MyApp.Network, for: Web)`, and
`Mox.expect(MyApp.Network, :fetch, fn request, _event -> ... end)` in a test.

A process that does not belong to the test, for example a `GenServer` of the
application, is a different client: put its pid in the table, or use
`Mox.allow/3`. A handler that raises `Web.TypeError` is a network that fails.

To test the routes, name the handler: `Web.call(conn, MyApp)` with a conn of
`Plug.Test`, or a call of `MyApp.fetch/2`. The requests that the handler then
makes go to the setting.

### 📡 WebSockets

`Web.WebSocket` and `Web.WebSocketStream` are clients of the WebSocket
protocol (RFC 6455), as the WHATWG WebSockets Standard specifies them.
`Web.WebSocket` gives events. `Web.WebSocketStream` gives a
`ReadableStream` and a `WritableStream` with backpressure. The examples
need a WebSocket server at the URL. With a list of protocols, the server
must select one of them, else the connection fails.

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

The socket fires its events in its process, one event at a time. It reads
the next bytes of the network only after the listeners of the earlier
message returned. `send/2` does not wait: a different process sends the
bytes, and `WebSocket.buffered_amount/1` gives the bytes that did not leave
the process yet. A binary message is a `Web.Blob`, or a `Web.ArrayBuffer`
after `WebSocket.binary_type(socket, "arraybuffer")`.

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

The readable side gives one chunk for each message: a string for a text
message, and a `Web.Uint8Array` for a binary message. The socket reads the
next message of the network only when the readable side wants a chunk, thus
a slow reader slows the server. A write is complete when the bytes left the
process. A cancel of the readable side or an abort of the writable side
with a `Web.WebSocketError` sends its close code and its reason. The option
`:signal` (a `Web.AbortSignal`) aborts the opening handshake. When the
connection does not close cleanly, `closed` rejects with a
`Web.WebSocketError`.

The two interfaces offer the extension `permessage-deflate` (RFC 7692),
and make the compression context (approximately 256 KiB of zlib) with the
first message that they send. A ping gets a pong; while a pong waits for a
server that does not read, the pings that come get one pong for the last
ping (RFC 6455, section 5.5.3). A message in fragments costs approximately
the memory of its bytes, also when the fragments are empty or small. A
`wss:` connection uses the TLS client of `fetch`, with the setting
`:tls_options`, and offers HTTP/1.1 with ALPN, or `h2` for a tunnel (see
below). The setting `:proxy` sends the connection through a `CONNECT`
tunnel: a `ws:` URL uses the proxy of `http:`, and a `wss:` URL the proxy
of `https:`. The setting `:connect_timeout` limits the connect. The
shorter of the settings `:receive_timeout` and `:headers_timeout` is one
limit for the response of the opening handshake, from the send of the
request: an interim response (1xx) does not start it again, also when the
server sends with no gap.

The opening handshake is a fetch. A URL with a bad port of the Fetch
Standard fails the connection with no connect, as for `fetch`. The user and
the password of a URL (`wss://user:password@host/`) go in the header
`Authorization: Basic` only after the server answers with the status 401,
as the "authentication fetch" of the Fetch Standard specifies. On
HTTP/1.1, that request goes on the connection of the 401 when the 401 is
persistent and its body (a `Content-Length` or the chunked coding, of
64 KiB at most) came completely, as in a browser. Else it goes on a new
connection.

A `ws:` URL has no TLS. The WebSockets Standard changes `ws:` to `http:`
for the fetch, and the steps of the Fetch Standard for the credentials do
not examine the scheme: on `ws:`, the user and the password thus go over
the network as cleartext (Base64 is not an encryption), as for a fetch of
an `http:` URL. Put credentials only in a `wss:` URL. Node.js 22 (undici)
does not do the authentication fetch: it never sends the credentials of
the URL, and a 401 fails the connection.

With the setting `:http_protocols`, a WebSocket can use HTTP/2 (RFC 8441):

| Setting | Transport of a WebSocket |
| --- | --- |
| `[:http1]` (the default) | A new HTTP/1.1 connection for each socket. |
| `[:http2]` | A tunnel of the extended `CONNECT` on the shared HTTP/2 connection of the origin, with the requests of `fetch`. A `ws:` URL uses HTTP/2 with no TLS, and a `wss:` URL uses TLS with ALPN `h2`. |
| `[:http1, :http2]` | A tunnel when the origin has a shared HTTP/2 connection: a `fetch` of an `https:` URL of the origin makes it when the server selects HTTP/2. Else HTTP/1.1. |

A server that does not permit the extended `CONNECT` gets the opening
handshake of HTTP/1.1 on a new connection. A tunnel that the server did not
process gets one new attempt. `:receive_timeout` and `:headers_timeout`
limit the response for all the attempts. The flow control of HTTP/2 is the
backpressure: a `Web.WebSocketStream` that is not read holds one window of
the stream (4 MiB) at most.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, web_socket_max_message_size: bytes` | 67108864 (64 MiB) | The largest message from the server, after the reassembly of its fragments and after the decompression (a text counts its UTF-8 bytes). A larger message fails the connection with the status code 1009, and the socket does not keep its bytes. `:infinity` gives no limit. The messages that the client sends have no limit. |

A socket stays until its connection closed, or until its holder (the
process that made it) stops. When the holder stops, an open socket starts
the closing handshake, and then stops. Close a socket when the work is
complete, or use `Web.using/2`.

### 🌍 Data & Metadata

`structured_clone/2` is the structured clone of the HTML Standard. All
data can be cloned: numbers, atoms, binaries, lists, tuples, maps, and
structs that have only data. A value with an identity, such as an
`ArrayBuffer` or a `Blob`, gets a new identity. The option `:transfer` moves
a buffer, a message port, or a stream, and detaches or locks the source.

```elixir
use Web

buffer = ArrayBuffer.new("hello")

clone =
  structured_clone(%{payload: buffer, tags: [:a, :b]}, transfer: [buffer])

to_string(clone.payload)
# => "hello"

ArrayBuffer.detached?(buffer)
# => true
```

A `ReadableStream`, a `WritableStream`, or a `TransformStream` in the
transfer list moves: the clone has a new stream, and the stream of the list
is locked. The new stream gives a structured clone of each chunk, and
belongs to the process that gets it. A stream that is not in the transfer
list cannot be cloned.

```elixir
use Web

stream = ReadableStream.from(["a", "b"])
%{body: moved} = structured_clone(%{body: stream}, transfer: [stream])

ReadableStream.locked?(stream)
# => true

Enum.to_list(moved)
# => ["a", "b"]
```

A value that refers to something that runs cannot be cloned: a pid, a
port, a reference, a function, or a promise. A struct of an interface that
the Standards do not make serializable cannot be cloned, as in a browser:
for example a `Web.Headers`, a `Web.URL`, or a `Web.URLSearchParams`. The
function then raises `Web.DOMException` with the name `DataCloneError`, and
changes nothing.

`Web.MessageChannel.new/0` makes a channel with two connected ports, in its
fields `port1` and `port2`. A message that one port sends arrives at the
other port as an event `message`. A port can move to the listener that
gets a message: put it in the transfer list.

```elixir
use Web

%{port1: port1, port2: port2} = MessageChannel.new()
test = self()

MessagePort.onmessage(port2, fn event ->
  # Answer on the port that got the message.
  MessagePort.post_message(event.target, String.upcase(event.data))
end)

MessagePort.onmessage(port1, fn event -> send(test, event.data) end)
MessagePort.post_message(port1, "hello")

# A closed port loses the messages that come later: wait for the answer.
receive do: (answer -> answer)
# => "HELLO"

MessagePort.close(port1)
```

The rules are those of a browser:

* A port keeps its messages until it starts. `onmessage/2` starts the port.
  After `add_event_listener/4`, call `MessagePort.start/1`.
* The queue of a port has no limit, and `post_message/3` does not wait,
  as in the HTML Standard: a fast sender, or a port that does not start,
  fills the memory. For backpressure, transfer a `ReadableStream` in a
  message (the receiver reads each chunk when it needs it), or send the
  next message after an answer of the receiver.
* A port gets no event when the other port closes. The other port
  delivers the messages that came before the close, and a later message
  to the closed port is lost. The ports close when the process that holds
  them stops.
* A function on a closed port has no effect and gives no error.
* A port fires its events in a process of that port, one at a time. A
  listener can call each function of its port, and a listener that raises
  does not stop the port.
* The listener steps are those of the DOM Standard, as for each event
  target of the library: `dispatch_event/2` runs the listeners in the
  calling process, before it returns, and the options `:capture`,
  `:passive`, `:once`, and `:signal` have their effect.
* A listener runs in the empty `AsyncContext`, as the AsyncContext
  proposal specifies for the events of `MessagePort` and of
  `BroadcastChannel`: the values of the variables of the sender, and the
  abort signal of its request, do not go with the message. The `Logger`
  metadata of a listener is the metadata of the process that made the
  channel, at the time that it made it. After a transfer, it is the
  metadata of the port that got the message, or of the process that
  transferred the port with `Web.structured_clone/2`. Put in the message the
  values that the receiver needs.

A port and a channel stay until `close/1`, or until the process that made
them stops. Close them, or use `using`.

`Web.BroadcastChannel` sends a message to each other open channel with the
same name, in this VM and on each connected node. The event has the node of
the sender in `origin` (`"node://name@host"`). The listeners run in the
empty `AsyncContext`, with the `Logger` metadata of the process that made
the channel, as for a port: put in the message the values that the
receiver needs, for example a request ID.

```elixir
use Web

sender = BroadcastChannel.new("auth-sync")

receiver =
  BroadcastChannel.new("auth-sync")
  |> BroadcastChannel.onmessage(fn event ->
    IO.inspect({event.origin, event.data.token, event.data.request_id})
  end)

BroadcastChannel.post_message(sender, %{token: "token-A", request_id: "req-42"})
# Prints {"node://nonode@nohost", "token-A", "req-42"}.

# The block closes `receiver` at its end.
using receiver do
  BroadcastChannel.close(sender)
end
```

Each channel sends to the other channels with no process between them.
Thus a slow listener delays only its channel, and the channels of a node
continue when a different node stops. The messages of one channel arrive
in their sequence. The setting `config :web, broadcast_governor: governor`
limits the rate of `post_message/2`: the sender waits for a token of the
governor.

A channel trusts each connected node. Erlang distribution gives each node
full access to the other nodes, and a channel does not check a message
from a node: a process of a connected node can send each message, with
each `origin`, and the queue of a channel has no limit. Connect only the
nodes that you trust.

For a full cross-node example, run:

```shell
mix run examples/cluster_auth_sync.exs
```

For an example that gives a port to a worker, and keeps the secrets of the
worker behind that port, run:

```shell
mix run examples/secure_worker.exs
```

`Web.EventSource` reads server-sent events, as `EventSource` of the HTML
Standard. It fetches its URL with `Web.fetch/2`, fires an event for each
event of the stream, and connects again after the reconnection time (3000
ms, or the field `retry`), with the header `Last-Event-ID`.

```elixir
use Web

source = EventSource.new("https://example.com/updates")

EventSource.onmessage(source, fn event ->
  IO.puts("#{event.last_event_id}: #{event.data} from #{event.origin}")
end)

EventSource.add_event_listener(source, "price", fn event ->
  IO.puts("price: #{event.data}")
end)

using source do
  # The work. The block closes the event source at its end.
  Process.sleep(1_000)
end
```

Each event source is one process. It reads the body with no stream
process: the process of the request sends each piece of the body in one
message. The event source fires the events in the sequence of the
Standard. Add the listeners just after `new/2`. A slow listener slows the
stream, and the server waits for it. An event source stays until
`close/1`, or until the process that made it stops. `receive_timeout` is
the limit of each read of the stream: a server that sends no event for a
longer time must send a comment line (`:`). `headers_timeout` is the limit
of the response head of each connection. The setting `:proxy` applies
to the fetch of an event source.

The wait before a new connection is never shorter than a minimum, thus a
server that sends `retry: 0` and ends the body at once does not get a new
request with no wait. After a network error before the response, each
next failed attempt in a row doubles the wait, as the exponential backoff
that the HTML Standard permits. The Standard has no limit for the size of
an event: a setting gives one.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, event_source_min_reconnection_time: ms` | 500 ms | The shortest wait before a new connection. A smaller reconnection time (the field `retry`) gives this wait. `0` gives no minimum. |
| `config :web, event_source_max_backoff: ms` | 60000 ms | The longest wait of the backoff. The first failed attempt waits the reconnection time, and each next one in a row doubles it, but a wait is never shorter than the reconnection time. A response that opens the connection starts the count again. `0` gives no backoff. |
| `config :web, event_source_max_event_size: bytes` | 67108864 (64 MiB) | The largest line of the stream and the largest data of one event, in bytes, as the default of the largest message of a WebSocket. A larger one fails the connection (the ready state becomes `closed/0` and the event `error` fires), and the event source keeps none of its bytes. `:infinity` gives no limit: a server can then send a line that fills the memory. |

`Web.Console` has the functions of `console` for the `Logger` of Elixir:
the levels, the format of the Console Standard, tables, groups, timers,
and counters. `Web.Performance` has `now/0`, marks, and measures of the
User Timing Standard.

```elixir
use Web

Console.group("import")
Console.time("rows")
Performance.mark("start")

Console.log(["%s has %d rows", "users.csv", 1200])
Console.table([%{name: "Ada", score: 10}, %{name: "Linus", score: 8}])

Console.time_end("rows")
# Logs "rows: 3.214 ms" at the level :info.
Performance.measure("import", "start").duration
# => 3.305 (the time changes from run to run)
Console.group_end()
```

The groups, the timers, and the counters are the state of the process that
calls the functions. Each process is also a global object of the Standards:
it has its own timeline of marks and measures.

A `PerformanceObserver` gets the marks and the measures of its global object
when they are made, as the Performance Timeline Standard specifies. The
observer belongs to the global object of the process that calls `new/1`.
The callback runs later, in a process of the observer, and gets the entries
that came before it ran:

```elixir
use Web

observer =
  PerformanceObserver.new(fn list, _observer, _options ->
    for entry <- PerformanceObserverEntryList.get_entries(list) do
      Console.log(["%s took %f ms", entry.name, entry.duration])
    end

    # The callback runs with the global object of the observer: this mark
    # is an entry of the process that made the observer.
    Performance.mark("reported")
  end)

PerformanceObserver.observe(observer, entry_types: ["measure"])

Performance.mark("start")
Process.sleep(3)
Performance.measure("import", "start")

# Give time to the task of the observer.
Process.sleep(100)
# The process of the observer logs "import took 3.305 ms".

# Takes the entries that no callback got. No callback gets them after this.
PerformanceObserver.take_records(observer)
# => [] (the callback got the measure)
PerformanceObserver.disconnect(observer)
```

In the callback, `Performance.mark/2`, `measure/3`, the functions
`get_entries*` and `clear_*`, and `now/0` act on the global object of the
observer: its timeline, and its time origin, which is the same for each
process. The observers of that global object get the entries that the
callback makes. With `type: "mark", buffered: true`, the observer also
gets the marks that its global object made before the call. A call of
`observe/2` from a different process registers the observer in the global
object of the observer, not of the calling process. The observer stops when
its global object stops.

A process keeps its entries in its process dictionary. The callback runs in
a different process, thus the first observer also puts the timeline in an
ETS table of a server of the global object. Each process of the global
object writes its entries to the table itself, and the process of the
global object keeps reading its own copy: a counter tells it when the
callback changed the table. Thus `mark/2`, `measure/3`, `get_entries*`, and
`clear_*` wait for no message, and a read sees each earlier write of the
same process. A new entry also goes to the server, which gives it to the
observers. The registry of the entry types gives "mark" and "measure" no
buffer limit: no mark or measure is dropped. The "resource" entries have a
limit: see [Resource Timing](#resource-timing).

#### Resource Timing

Each `fetch/2` of an `http:` or `https:` URL adds a
`Web.PerformanceResourceTiming` entry to the timeline of the global object
of the process that calls `fetch/2`, as the Resource Timing Standard
specifies. The entry comes at the end of the body, or at the network error,
and the entries of a process go away with the process. A fetch of a
different scheme (`data:` and `blob:`) adds no entry.

```elixir
use Web

# The server sends JSON and the header `Server-Timing: db;dur=12`.
url = "https://httpbin.org/response-headers?Server-Timing=db;dur=12"
_json = await(Response.json(await(fetch(url))))

[entry] = Performance.get_entries_by_type("resource")
{entry.next_hop_protocol, entry.response_status, entry.content_type}
# => {"http/1.1", 200, "application/json"}
entry.response_end - entry.request_start
# => 41.25 (the time changes from run to run)
for metric <- entry.server_timing, do: {metric.name, metric.duration}
# => [{"db", 12.0}]
```

The times come from the HTTP client, at the steps of the Fetch Standard: the
look-up of the addresses, the connect, the send of the request, the first
byte of the first interim response and of the final response, and the end
of the body. A connection that an earlier request opened gives the times of
the start of the fetch. HTTP/1.1 and HTTP/2 give the same fields.

The buffer of "resource" entries keeps 250 entries.
`Performance.set_resource_timing_buffer_size/1` changes the limit, and
`clear_resource_timings/0` removes the entries. When the buffer is full, the
event `resourcetimingbufferfull` fires at the `Performance` object, in the
callback process of the global object. A listener can make space. Else the
entries that came after the event go away: an observer of "resource" gets
the count in `dropped_entries_count`, and gets each entry all the same.

```elixir
Performance.add_event_listener("resourcetimingbufferfull", fn _event ->
  Performance.clear_resource_timings()
end)
```

A server library has no source for some values. The entry then has the value
that the Standard gives for a fetch with no such step:

| Value | In the entry | The cause |
| --- | --- | --- |
| `worker_start` | 0 | The response came from the network. For a response of the handler of the setting `:service_worker`, it is the start time of the handler. |
| `worker_router_evaluation_start`, `worker_cache_lookup_start` | 0 | The setting `:service_worker` has no static routes. |
| `worker_matched_router_source`, `worker_final_router_source` | `""` | The setting `:service_worker` has no static routes. |
| `delivery_type` | `""` | No HTTP cache. |
| `render_blocking_status` | `"non-blocking"` | No document. |
| `initiator_type` | `"fetch"`, or `"other"` for an `EventSource` | No document. |
| `secure_connection_start` | `connect_start` with TLS | `:ssl.connect/4` does the TCP connect and the TLS handshake in one call. |
| `domain_lookup_start`, `domain_lookup_end` | `connect_start` for an IP address, or when the connect does the look-up | The connect does the look-up for the transport options `:ip`, `:ifaddr`, `:tcp_module`, and `:inet_backend`, and for a different TCP module or backend of `:kernel`. |
| `next_hop_protocol` of HTTP/2 with no TLS | `"h2c"` | No ALPN: the identifier of HTTP/2 over TCP. |
| The timing allow check | passes | No origin: each response is a "basic" response. |

The `transfer_size` is `encoded_body_size` plus 300, as the Standard
specifies for a response that did not come from a cache.

A fetch starts no process for its entry. The resource timing buffer of a
global object is an ETS table that the global object owns: the process of
the request writes the entry to it at the end of the body, with no message
that it waits for, and the table goes away with the global object. The
global object starts a server only for an observer, a listener, or the
handler `onresourcetimingbufferfull`. The observers get an entry when that
server gets it.

`Web.URL` parses a URL as the URL Standard specifies, with IDNA for the
host. `Web.URLSearchParams` keeps the sequence of its pairs.
`Web.URLPattern` matches URLs, as the URL Pattern Standard specifies.
`encode_uri_component/1`, `decode_uri_component/1`, `encode_uri/1`, and
`decode_uri/1` are the URI functions of ECMAScript.

```elixir
use Web

"/files/" <> encode_uri_component("a/b c.txt")
# => "/files/a%2Fb%20c.txt"
decode_uri_component("caf%C3%A9")
# => "café"
```

A setter of `Web.URL` converts its value as Web IDL converts a value to a
`USVString`: the bytes that are not UTF-8 become U+FFFD. `URL.new/2` and
`URLPattern.new/2` raise `Web.TypeError` for a string that is not valid
UTF-8, and a match of `Web.URLPattern` with such a string gives no match.

The message of an error of a pattern tells the component, the group, the
character, and the reason. The regular expressions of a pattern have the
syntax of ECMAScript with the flag `v`, where a `/` in a class needs a
`\`:

```elixir
URLPattern.new(%{pathname: "/books/:id([^/]+)"})
# ** (Web.TypeError) The regular expression "[^/]+" of the group "id" in the
#    pathname pattern "/books/:id([^/]+)" is not valid at character 3: a "/"
#    in a class needs a "\" before it.

URLPattern.new(%{pathname: "/books/:id([^\\/]+)"})
```

```elixir
use Web
alias Web.URLPattern

url = URL.new("https://user:pass@example.com:8080/p/a/t/h?query=string#hash")
{URL.port(url), URL.pathname(url), URL.search(url)}
# => {"8080", "/p/a/t/h", "?query=string"}

URL.hostname(URL.new("https://münchen.example/"))
# => "xn--mnchen-3ya.example"

pattern = URLPattern.new(%{pathname: "/users/:id"})

URLPattern.exec(pattern, "https://example.com/users/42").pathname.groups
# => %{"id" => "42"}
```

A match of `Web.URLPattern` costs time that is linear in the length of the
input: the regular expressions match with a Pike VM, not with
backtracking. A regular expression with a backreference, a lookaround, a
string in a class (`[\q{ab}]`), or a quantifier with a large count needs
backtracking: its match has a limit of steps, and raises `Web.RangeError`
at the limit. A match never gives a wrong result.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, url_pattern_match_limit: steps` | 1000000 | The largest count of steps of a match of `Web.URLPattern`: steps of backtracking (approximately 20 ms), or, for a pattern that needs no backtracking, the states of the pattern at each character. A match that needs more steps raises `Web.RangeError`. Use a smaller limit when the patterns come from persons that you do not trust. |

`Web.Blob`, `Web.File`, and `Web.FormData` are the containers of the File
API and of the XMLHttpRequest Standard. `URL.create_object_url/1` gives a
`blob:` URL that `fetch` can read. For a file of a live form, the function
reads the stream of the file one time, under the setting `max_body_size`:
each fetch of the URL then gives the same bytes.

```elixir
use Web

# The type of a blob comes from the header `content-type`.
html = Response.new("<!doctype html><html>...", headers: [{"content-type", "text/html"}])

await(Response.blob(html)).type
# => "text/html"

# The methods of a blob return promises, as the File API specifies.
blob = Blob.new(["line 1\r\nline 2"], type: "text/plain", endings: "native")
await(Blob.text(blob))
# => "line 1\nline 2" (on each host but Windows)

# A multipart body gives a live form: `Enum` reads its entries from the
# body one at a time, and skips the bytes of a file that it passes.
response = Response.new(FormData.append(FormData.new(), "name", "Ada"))
form = await(Response.form_data(response))
Enum.to_list(form)
# => [["name", "Ada"]]

# A form as the body of a request: `multipart/form-data`.
form =
  FormData.new()
  |> FormData.append("title", "Report")
  |> FormData.append("file", File.new(["bytes"], "report.txt", type: "text/plain"))

await(fetch("https://example.com/upload", method: "POST", body: form))
```

A `FormData` body is encoded as the HTML Standard specifies, and the header
`content-type` gets the boundary. The bytes of a file are read from its
stream chunk by chunk. A form with all its data in memory has a content
length, and it can be sent again after a redirect.

The parse of a multipart body starts a file stream, and its process, only
when a caller gets the file before the end of its part: a file part that no
caller gets keeps its bytes in memory, and an enumeration stops the stream
of a file when it goes past it. The parser keeps in memory each entry that
it read and that no caller asked for yet. The setting `:max_body_size`
limits these bytes: with no setting, they can be all the body.

The time of `FormData.append/4`, `URLSearchParams.append/3`, and
`Headers.append/3` does not grow with the number of entries: a loop of n
calls, and `Enum.into/2` of n entries, cost time that is linear in n.
`URLSearchParams.new/1` and `Headers.new/1` also take many pairs in linear
time. `Enum.into/2` appends each pair, thus a name can get more than one
value:

```elixir
use Web

headers = Enum.into(%{"X-Id" => 7}, Headers.new([{"accept", "text/html"}]))
Enum.to_list(headers)
# => [{"accept", "text/html"}, {"x-id", "7"}]
```

The value of a field is the UTF-8 decode of its bytes, as the Fetch Standard
specifies: the bytes that are not UTF-8 become U+FFFD, and a `charset` of
the part has no effect.
The entries do not change with the chunks of the body.

The essence of the MIME type of the header `content-type` selects the
parser, as the Fetch Standard specifies: a type such as
`multipart/form-dataX` is not a form. The boundary is the first parameter
`boundary` of the MIME type. A header value is bytes: a byte above 0x7F
is valid in a parameter, as RFC 9110 permits.

A body that is not valid rejects `form_data/1` with `Web.TypeError`. These
limits also reject it: a boundary of more than 70 bytes, or with a space
at its end (RFC 2046), and a header section of a part that is too large.
A part header that is not UTF-8 also rejects it.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, form_data_max_header_size: bytes` | 262144 (256 KiB) | The largest header section of one part of a `multipart/form-data` body, without the empty line at its end: the limit of the header section of an HTTP/1.1 response. A larger section rejects `form_data/1` with `Web.TypeError`, and the parser does not keep its bytes. `:infinity` gives no limit. |

`Uint8Array` has the base64 and the hex of ECMAScript 2026, and an
`ArrayBuffer` can be resizable, as in ECMAScript 2024. A view of a resizable
buffer with no length tracks the length of the buffer. All the copies of a
buffer on the node see its last resize. `btoa/1` and `atob/1` of the HTML
Standard encode and decode base64 for a string of Latin-1 characters.
`Uint8Array.new/3` takes a buffer, a length, a view, or an enumerable of
numbers, as the constructor of ECMAScript.

```elixir
use Web

bytes = Uint8Array.new([72, 105])
to_string(bytes)
# => "Hi"

bytes = Uint8Array.from_base64("SGVsbG8=")
Uint8Array.to_hex(bytes)
# => "48656c6c6f"
Uint8Array.to_base64(bytes, alphabet: "base64url", omit_padding: true)
# => "SGVsbG8"

buffer = ArrayBuffer.new(4, max_byte_length: 16)
view = Uint8Array.new(buffer)
ArrayBuffer.resize(buffer, 8)
Uint8Array.length(view)
# => 8
```

A length argument makes zero bytes, and the VM allocates them at once:
`ArrayBuffer.new/1` and `new/2` with a length, `resize/2`, and
`transfer/2` and `transfer_to_fixed_length/2` with a new length. A failed
allocation stops the node, thus the library has a largest length. A larger
length raises `Web.RangeError`, as ECMAScript specifies for an allocation
that is not possible, and the buffer does not change. A buffer from a
binary, and the maximum length of a resizable buffer, have no such limit.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, max_array_buffer_length: bytes` | 4294967296 (4 GiB) | The largest length that a length argument of `Web.ArrayBuffer` can allocate. An integer from 0 to 2^53 - 1: 2^53 - 1 gives no limit but the limit of ToIndex. |

### ⏱ Timers, Error Reports, and Locks

`set_timeout/3` and `set_interval/3` are the timers of the HTML Standard, as
thin wrappers of the timers of Erlang, and the handle is an opaque term. The
callback runs in a new short process, with the `AsyncContext` and the group
leader of the caller. Two callbacks of one interval never run at the same
time. A timeout of less than 4 ms at a timer nesting level of more than 5 is
4 ms, as the Standard specifies. With no event loop, one process for each
caller keeps the Erlang timers of the caller, and stops when the caller
stops: the timers of a process that stops go away, and do not fire.

```elixir
use Web

test = self()
handle = set_interval(fn -> send(test, :tick) end, 10)
receive do: (:tick -> clear_interval(handle))

set_timeout(fn name -> send(test, {:hello, name}) end, 0, ["web"])
receive do: (message -> message)
# => {:hello, "web"}
```

A process is a global object of the library, not an `EventTarget`. Thus, as
the WinterTC Minimum Common API permits, the events `error` and
`unhandledrejection` go to `Logger`, at the level `:error`, with the
`Web.ErrorEvent` or the `Web.PromiseRejectionEvent` in the metadata
`:event`. The library has no `onerror` and no other `on*` global property.
`report_error/2` reports an exception. An exception of Elixir has no stack,
thus `report_error(error, __STACKTRACE__)` in a `rescue` tells the place of the
error, and `report_error(error)` tells the place of the call. The Standard
does not have the second argument. A listener, a timer callback, or an observer
callback that raises is reported in the same way. A rejected promise that no
code handled is reported when its owner stops. Until then, code can await it. A
promise of `Promise.reject/1` is data, and has no report.

The library has no `queue_microtask/1`, although the WinterTC Minimum Common
API lists `queueMicrotask()`. In JavaScript, a microtask runs after the
current script, and before the event loop does other work. A BEAM process
has no such point: its code runs until it waits in a `receive`. A function
that starts a new process would have the name of the Standard, but not its
sequence: the callback could run before the next line of the caller. Use the
tools of OTP:

- `{:continue, term}` and `handle_continue/2` of a `GenServer` run a step
  after the current callback, before the next message. This is the nearest
  equivalent of a microtask.
- `send(self(), message)` keeps a step until the next `receive` of the
  process.
- `Task.start/1` runs a step at the same time as the caller.

The Web Locks API coordinates the processes of the node: all of them share
one lock manager. The callback runs in a new process, and the lock is held
until the result of the callback settles. The lock of a process that stops
is released. An add of a request to the queue of a name costs constant
time, also for a long queue. A grant, a release, an abort by a signal, and
the stop of a client cost constant time for each request that they change,
also with many shared locks or many other requests: they do not read the
other locks. The lock manager does not wait for the signal of a request,
and it ignores a message that it does not expect. When it stops, the new
lock manager grants no lock until each callback of the old lock manager
released its lock or stopped.

```elixir
use Web

await(LockManager.request("report", fn lock -> {lock.name, lock.mode} end))
# => {"report", "exclusive"}

await(LockManager.request("report", [mode: "shared"], fn lock -> lock.mode end))
# => "shared"

Navigator.user_agent()
# => "web/0.5.0"
```

### 🔐 Web Cryptography

`Web.Crypto` is the global `crypto` of the Web Cryptography API:
`get_random_values/1` and `random_uuid/1` use the random generator of
OpenSSL. `random_uuid(version: 7)` gives a UUID of version 7, whose first bits
are the time: the values of a node sort by the sequence of their calls, also
in one millisecond, for example as the keys of a table. Version 7 is a proposal for the API (issue 561). The functions of
`Web.SubtleCrypto` are the operations of `crypto.subtle`. Each operation runs
in the calling process, with `:crypto` and `:public_key` of Erlang/OTP, and
returns a settled `Web.Promise`: the promise has no process. A `Web.CryptoKey`
is a value. Its key material does not go to `inspect`, to a log, or to the
message of an exception. The attributes `extractable` and `usages` are checks
of the API, not a security boundary: each process of the node that has the key
can read its material (see `Web.CryptoKey`). Use a new random IV for each
encryption with a key, as the example does.

```elixir
use Web

algorithm = %{name: "AES-GCM", length: 256}
key = await(SubtleCrypto.generate_key(algorithm, false, ["encrypt", "decrypt"]))
iv = Crypto.get_random_values(Uint8Array.new(12))
ciphertext = await(SubtleCrypto.encrypt(%{name: "AES-GCM", iv: iv}, key, "hello"))
to_string(await(SubtleCrypto.decrypt(%{name: "AES-GCM", iv: iv}, key, ciphertext)))
# => "hello"

pair = await(SubtleCrypto.generate_key("Ed25519", true, ["sign", "verify"]))
signature = await(SubtleCrypto.sign("Ed25519", pair.private_key, "message"))
await(SubtleCrypto.verify("Ed25519", pair.public_key, signature, "message"))
# => true

pair.private_key
# => #Web.CryptoKey<type: "private", extractable: true, algorithm: %{name: "Ed25519"}, usages: ["sign"]>

await(SubtleCrypto.get_public_key(pair.private_key, ["verify"])).type
# => "public"

SubtleCrypto.supports("generateKey", %{name: "AES-GCM", length: 256})
# => true
SubtleCrypto.supports("generateKey", %{name: "AES-GCM", length: 100})
# => false
```

`SubtleCrypto.supports/3` returns a boolean, not a promise: it tells if the
library can do an operation with an algorithm and its parameters.
`SubtleCrypto.get_public_key/2` gives the public key of a private key.

The library has the limits of the browsers for an RSA key: a modulus of
512 to 16384 bits and a public exponent of at most 64 bits. The import of a
key outside these limits is a `DataError`, and its generation is an
`OperationError`. Thus the work of one operation has a limit, and a key
that is easy to factor is refused. PBKDF2 takes at most
2147483647 (2^31 - 1) iterations, the limit of `:crypto`: a larger count is
an `OperationError`. The largest count takes some minutes on a dirty CPU
scheduler, and an exit signal does not stop it. The length of the result
(at most 2^32 - 8 bits, approximately 512 MiB) multiplies that work. An
HMAC key of `generate_key/3` can also have approximately 512 MiB. An
application that takes the count or a length from data that it does not
trust must set its own limit: see "The work of PBKDF2" and "The length of
an HMAC key" in `Web.SubtleCrypto`. An error of `:crypto` for an
input that OpenSSL refuses rejects the promise with an `OperationError`
with a fixed message: the arguments of the call (a key, a password, or the
data) do not go to a stacktrace or to a log.

ML-KEM (`encapsulate_key/5`, `encapsulate_bits/2`, `decapsulate_key/6`, and
`decapsulate_bits/3`) and ML-DSA (`sign/3` and `verify/4`) are available
where `:crypto` has them: with OpenSSL 3.5 or later. The application reads
`:crypto.supports/1` when it starts. On an older OpenSSL, their names give a
`NotSupportedError`, and `supports/3` gives `false`.

Crypto 5.11 (Erlang/OTP 29.2) makes an ML-DSA key pair from its seed, and
takes the context string of ML-DSA. The application probes for these two
functions when it starts (less than 1 ms). Where `:crypto` has them, the
export of a generated ML-DSA private key works, a private key from a seed
has its public key, and a signature with a `context` works. With an
earlier version of `:crypto`, these operations give an `OperationError` or
a `NotSupportedError`, and `supports/3` gives `false` for a context that is
not empty.

The documentation of `Web.SubtleCrypto` has the table of the algorithms,
their operations, and their key formats. The library has no algorithm that
`:crypto` does not give: see [Web Platform Tests in
QuickJS](#web-platform-tests-in-quickjs).

* * * * *

🧪 Testing & Compliance
-----------------------

The tests use the files of **web-platform-tests (WPT)**: the JavaScript
files run in QuickJS (see below), and some files have a port to ExUnit,
with the JSON data of WPT. Property tests, and conformance tests against
the TLA+ specifications, examine the processes. The line coverage is
100 %.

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

### Web Platform Tests in QuickJS

The tests also run the JavaScript files of WPT with no change, in the
JavaScript engine QuickJS, against the library. QuickJS runs `testharness.js`
and the test file. A layer makes a JavaScript class for each interface from
the WebIDL files of WPT, and each method calls the Elixir function of the
library through a port. The layer converts the values as WebIDL specifies,
and has no other logic: the library does the work. See
`test/support/quickjs/bridge.ex`.

The library can call a JavaScript function, for example the `pull` of a
source, and a promise of the library is a promise in JavaScript. JavaScript
does the steps of a Standard at once: `read()` calls `pull` before it
returns. The library does them in other processes. Thus the runner answers a
call only when all the processes of the run are at rest, and sends the
settled promises in a fixed sequence. The result of each test is the same in
each run.

QuickJS is a tool of the tests only. The tests download a pinned release of
its Cosmopolitan build, one file for Linux, macOS, Windows, and the BSD
systems, and examine its SHA-256 hash.

The runner has a server of WPT, as `wptserve`, in the test support. A file
of the suites of Fetch, `Cache`, the File API, Resource Timing, and the
Performance Timeline that calls `fetch`, or loads a `.sub.` script, starts a
server for its run, and the server stops at the end of the run. The `fetch`
of that file goes to `Web.fetch/2`, which sends each request over HTTP to
the server. The other files start no server: their `fetch` reads a file of
WPT next to the test. A file of the suite of `EventSource` that makes an
`EventSource` also starts a server. The server holds the request of a new
`EventSource` until the JavaScript task that made it ends. A file of the
suite of WebSockets uses the WebSocket ports of the server. The server holds
the opening handshake of a new `WebSocket` or `WebSocketStream` until the
JavaScript task that made it ends. The runner is also the event loop of the
global object of the run: a `WebSocket` or an `EventSource` gives each of
its events to the runner as a task, and `fetch` gives its response or its
network error as a task. The runner gives each task to JavaScript after the
script and its microtasks, as a browser does. Thus a listener that the
script adds after the constructor gets the events of a fetch that fails at
once, and an abort after the call of `fetch` rejects its promise.

A file with `META: variant` lines runs one time for each variant that the
server can run, with the variant as the query of the page: `?default` on the
port `ws`, and `?wss` on the port `wss`, with the authority of the test
certificate in the setting `:tls_options`. The variants `?wpt_flags=h2` and
`?wpt_flags=websocket-h3` do not run: the server has no HTTP/2 port and no
HTTP/3 port. The host names of WPT (`web-platform.test` and
`not-web-platform.test`, with the subdomains `www`, `www1`, `www2`, and two
IDN subdomains) resolve to 127.0.0.1: the test support adds them to the host
table of `inet_db`, and puts the lookup in that table first. It also adds
them to the variable `no_proxy` of the VM: a proxy in the environment
variables of the machine gets no request of a run. A file with `META: pac`
runs with a proxy. QuickJS runs the proxy auto-config (PAC) file of the test
for each host name of WPT, and the hosts that get "DIRECT" are the
`no_proxy` list. For the time of the run, the setting `:proxy` sends the
`http:` and `ws:` URLs of each other host to the first HTTP port of the
server. The server is a proxy, as `wptserve` is: it serves a request in the
absolute form, and it answers `CONNECT` with the status 200 and then reads
the next requests of the connection.

The server has two HTTP ports, two WebSocket ports (`ws`, and `wss` with TLS
and a certificate that the runner makes), and an HTTPS port that closes each
connection: it has no HTTPS and no HTTP/2. It gives the files of WPT with
their `.headers` files, does the substitutions of a `.sub.` file and the
pipes of the query (`sub`, `status`, `header`, `slice`, `trickle`, and
`gzip`), gives an `.asis` file as the whole response, and has the Python
handlers that the tests use, written again in Elixir, with the stash of
`wptserve`. The watchdog of the runner times out a test only when the server
also has no request in progress.

For a file that loads `idlharness.js`, the global object of the runner is a
dedicated worker. For a `.window.js` file, the global object is a window:
`window` and `self` are the global object, and `postMessage()` of the
window fires the event `message` at the window in a later task. The global
object of each run is an `EventTarget`: `reportError()`, and a listener
that throws, fire the event `error` at it. A file with `.https.` in its
path runs in a secure context. In the files of `html/webappapis/timers/`,
`setTimeout()` and `setInterval()` are the timers of the library, and each
callback is a task of the event loop of the run.

| Suite | WPT tests | Pass | The runner lacks a feature | The library differs | The Standard changed the test | Not in the scope of the library |
| --- | --- | --- | --- | --- | --- | --- |
| `Headers` | 287 | 153 | 0 | 0 | 0 | 134 |
| `TextEncoder`, `TextDecoder`, and their streams | 12101 | 11888 | 13 | 0 | 2 | 198 |
| `URL` and `URLSearchParams` | 4869 | 4869 | 0 | 0 | 0 | 0 |
| `URLPattern` | 373 | 373 | 0 | 0 | 0 | 0 |
| The streams, the readers, the writers, and the strategies | 1226 | 1188 | 20 | 1 | 0 | 17 |
| `CompressionStream` and `DecompressionStream` | 318 | 310 | 0 | 0 | 0 | 8 |
| `Request`, `Response`, the body, and `data:` URLs | 930 | 838 | 6 | 6 | 3 | 77 |
| `fetch` and its redirects | 755 | 437 | 2 | 0 | 8 | 308 |
| `CacheStorage` and `Cache` | 151 | 142 | 4 | 0 | 0 | 5 |
| `Blob`, `File`, and `FormData` | 647 | 508 | 0 | 0 | 0 | 139 |
| `AbortController`, `AbortSignal`, `Event`, and `EventTarget` | 76 | 76 | 0 | 0 | 0 | 0 |
| `performance`, its marks and measures, and `PerformanceObserver` | 218 | 208 | 10 | 0 | 0 | 0 |
| The "resource" entries of Resource Timing | 89 | 86 | 0 | 0 | 0 | 3 |
| `EventSource` | 84 | 69 | 2 | 0 | 0 | 13 |
| `WebSocket` | 306 | 286 | 1 | 0 | 4 | 15 |
| `CloseEvent` | 14 | 14 | 0 | 0 | 0 | 0 |
| `WebSocketStream` | 97 | 85 | 9 | 1 | 2 | 0 |
| `WebSocketError` | 10 | 10 | 0 | 0 | 0 | 0 |
| `structuredClone()`, `MessageChannel`, `MessagePort`, `MessageEvent`, and `BroadcastChannel` | 555 | 487 | 31 | 0 | 0 | 37 |
| `setTimeout()`, `setInterval()`, and `reportError()` | 18 | 16 | 1 | 0 | 0 | 1 |
| `navigator.userAgent` | 12 | 6 | 0 | 0 | 0 | 6 |
| `navigator.locks`: `LockManager` and `Lock` | 134 | 112 | 7 | 0 | 0 | 15 |
| `crypto`, `Crypto`, `SubtleCrypto`, and `CryptoKey` | 35487 | 31141 | 14 | 4329 | 0 | 3 |

53302 of 58757 tests pass. The tests that are not in the scope of the
library use `XMLHttpRequest` or `FileReader`, a typed array other than
`Uint8Array` or a `DataView`, the guard of the forbidden headers of a
browser, an HTTP cache, the `FileList` of HTML, the shared memory of
JavaScript, the conversion of JavaScript of a value to a string, the origin
of a document and the header `Origin`, the URL of a document in the header
`Referer`, the opaque response of a manual redirect, the CORS check, media
elements, Local Network Access (`targetAddressSpace`), the mixed content
check of a secure context, a cookie store, a canvas or an image of HTML,
`Notification`, IndexedDB, user activation, the members of `navigator` for a
browser, other windows, the back/forward cache, storage buckets, or a string
of code as the handler of a timer. The library will not have them:
`Web.fetch/2` and the functions of `Web.Blob` replace `XMLHttpRequest` and
`FileReader`, and a server runtime, such as Node.js and Deno, sends each
header that the caller gives. A library has no document, thus a blob URL has
an opaque origin: `blob:null/<UUID>`. A view of the library is a
`Web.Uint8Array`: the view of a byte stream, of a chunk of a body, and of
`Web.Crypto.get_random_values/1` (33 tests).

A structure of the library is a value, and an object of JavaScript is a
reference. Thus the runner keeps one object for a struct that is a field of
its parent, such as `request.headers` or `url.searchParams`: a change of it
changes the field of the parent, as in JavaScript. A relative URL of a test
is relative to the page of the test: the runner gives the URL of the page,
as a browser gives the base URL of a document.

A test that the runner cannot run needs a feature that the runner does not
have yet: a `Worker`, a `WorkerNavigator`, or the interface
`WorkerGlobalScope`, the elements and the frames of a document, or the
event `load` and `window.stop()` (1 test). A string of Elixir is UTF-8,
thus a lone surrogate of JavaScript cannot come to the library. The runner
answers a call when the library is at rest. Thus the library can do a step
before the call returns, where JavaScript does it in a later microtask
(4 stream tests), or in a later task (2 tests of a transferred stream), and
the task of a `PerformanceObserver` runs before the call that made the
entry returns, where a browser runs it after the script (4 tests).

The layer calls an event listener or an event handler with the current
target as `this`, and each other callback with no `this` value, and makes a
new array at each read of a `FrozenArray`. The detail `nil` of an entry is
`undefined` in JavaScript, where the Standard gives `null`. A value that a
Standard serializes goes to the library as its parts, and the library makes
the clone: a transfer detaches the JavaScript buffer. The layer reads a
message, and runs its getters, before the library checks the transfer list
(2 tests). The event `message` of a port or a channel is a task: the runner
gives it to JavaScript after the script and its microtasks, before a later
timer. The library fires the event of a `BroadcastChannel` before the call
returns, thus a close after the post comes too late (1 test). A
`DOMException` of the library has no stack of JavaScript (2 tests). The
executors of a run act for one global object, as the code of one page. An
object or a symbol of JavaScript is a reference in the library, thus its
clone is the same value (5 tests). Each call of the runner takes some
milliseconds: the result of a test that allows 20 ms between two calls, of
a test of `EventSource` that allows 250 ms more than the reconnection time,
and of a test of timers of 0, 1, and 2 ms (1 test) can change from run to
run.

The differences of the library are:

* A body accepts a binary of Elixir as a chunk of bytes. The Standard
  accepts only a `Uint8Array` (5 tests).
* `json/1` of a body gives a JSON object as a map, and a map has no
  sequence of its keys. Thus the keys of the object do not stay in the
  sequence of the text (1 test).
* `TextEncoderStream` converts a chunk with `String.Chars`, not with the
  rules of JavaScript: `nil` becomes `""`, not `"undefined"`.
* `ByteLengthQueuingStrategy` gives the byte length of a binary of
  Elixir, and the runner gives a JavaScript string as a binary:
  `size("potato")` is 6, where the Standard gives `undefined`. A JavaScript
  object is not a map, thus the strategy does not read its property
  `byteLength` (1 test).
* With TLS, the `ssl` application of Erlang/OTP ends the connection when the
  peer closes it. Thus `allow_half_open: true` of `Web.connect/2` keeps the
  writable side open only for a TCP socket, not for a TLS socket.
* A write of a `WebSocketStream` is complete when the socket takes the
  bytes, and a socket of the VM takes a message of 8 MiB at once. Thus a
  write to a server that reads nothing does not wait (1 test).
* The library has no algorithm of the Modern Algorithms in the Web
  Cryptography API that `:crypto` of Erlang/OTP does not give: AES-OCB,
  KMAC, Argon2, cSHAKE, TurboSHAKE, and KangarooTwelve (2382 tests).
* `:crypto` has ML-KEM and ML-DSA only with OpenSSL 3.5 or later. The
  counts of the table for the Web Cryptography API are the counts of
  Erlang/OTP 29.2 with OpenSSL 3.5.10, and of
  [BEAM.com](https://github.com/sntran/BEAM.com), which uses Erlang/OTP
  29.2 with OpenSSL 4.0.4 by default. With an older OpenSSL, the files of
  ML-KEM and ML-DSA do not run. `:crypto` cannot make an ML-KEM key from a
  seed, and does not give the seed of an ML-KEM key that it generates. Thus
  the library cannot import a private key of ML-KEM, or export an ML-KEM
  private key that it generated, and it has no hybrid KEM (1947 tests).
  Crypto 5.9 and 5.10 (Erlang/OTP 29.0 and 29.1) also cannot make an
  ML-DSA key from a seed, and have no context string for ML-DSA. There, the
  library cannot export an ML-DSA private key that it generated, or sign
  with a context: 31075 tests pass (66 fewer).

`Web.fetch/2` has no scheme that the Fetch Standard does not have: a URL
with a different scheme, such as `tcp:`, gives a network error, and makes
no connection. For a TCP connection, use `Web.connect/2`.

The pinned commit of WPT has two tests of the body of an empty `FormData`
that disagree with a third test of WPT, with RFC 7578, and with each browser:
the library gives the close delimiter, as browsers do.

One test of `fetch/api/abort/general.any.js` expects the abort reason from
a second read of an aborted body. The first read disturbs the body, thus
"consume body" of the Fetch Standard rejects the second read with
`TypeError`.

Some tests of `fetch` do not agree with the Standards. Six tests have a
response with no empty line after its headers, which is not complete (RFC
9112, section 8). One test expects the header `Accept-Language`, which the
Fetch Standard adds only for a test tool of a browser. One test expects no
type for a blob URL of a blob with the type `"invalid"`, but the Standard
gives each type of a blob.

The pinned commit of WPT has two tests of `TextDecoder` that the current
Encoding Standard changed: after a fatal error, `decode()` starts a new
decoder. The library follows the current Standard.

Four tests of `WebSocket` give an option bag to the constructor, which the
WebSockets Standard does not have. Two tests of `WebSocketStream` expect
that `close()` of the writable side waits for the closing handshake: in
whatwg/websockets#48, it does not wait.

`test/wpt/quickjs/expectations/` lists each test that does not pass, with
the group of its cause. A new failure fails the test, and a listed test that
passes also fails it: remove it from the list. To write the lists again
after a change of the library, run:

```shell
WPT_UPDATE=1 mix test test/wpt/quickjs
```

### Specifications

The directory `tla/` has TLA+ specifications of the parts where an error is
easy to make and hard to find with an example test:

| Specification        | Subject                                                    |
| -------------------- | ---------------------------------------------------------- |
| `Promise.tla`        | One promise: it settles one time, it stops, and a rejection that no code handled is reported one time, when it stops. |
| `StreamLifetime.tla` | When a stream process stops, and when it must stay.        |
| `CacheStore.tla`     | The table of the caches: a match with no message sees all of a write or nothing, and a write that fails changes nothing. |
| `CacheLifetime.tla`  | A cache with no name: it keeps its items for the full linger time after the last write, and then they go away. The quota counts each item, and a write fails only when the caches with a name have no space. |
| `StreamWorker.tla`   | The process of the callbacks of a stream: it stops after the last callback, a cancel of a closed stream with chunks finds the state of its source, and a callback that causes the error of its stream continues to its end. |
| `ReleasedLock.tla`   | The promises of a reader or a writer after the release of its lock: each request gives the same promise while that promise is alive, and the stream keeps no entry for it after its stop. |
| `TransformStream.tla` | The backpressure of the two sides, and one finish of the transformer. |
| `PipeAbort.tla`      | The sink `abort` of a pipe starts before the cancel of the source. |
| `AbortPromise.tla`   | The aborts of a writable stream: the aborts while one is pending give its promise, and the stream stops each promise that it does not use. |
| `EnqueueSize.tla`    | A read of a stream while its size function runs: the read waits until the size function ends, and the reads then go in their sequence. |
| `PublicAbort.tla`    | The listeners of an abort run in the caller, in the sequence of the Standard. |
| `PipeTo.tla`         | The loop of a pipe: the flow control, the propagation, the shutdown, and the locks. |
| `MemoryPipe.tla`     | A pipe with a source in memory, which the process of the destination does itself: one reader of the source, the flow control, the close after the last chunk, and the end of the two locks. |
| `PriorityMessages.tla` | A priority message goes before the messages of other senders, never before the messages of its sender. |
| `TransformLifetime.tla` | A lock of one side of a transform stream keeps the two sides: a side ends only after a handshake with the other side. |
| `LazyStream.tla`     | The copies of a body in memory share one state: the bytes go out one time, and a copy that stops does not take them. A look at the state changes nothing. |
| `ByteTee.tla`        | The tee of a byte stream: each read of a branch ends, and no buffer is lost. |
| `AbortSteps.tla`     | The steps "signal abort": the dependent signals, the algorithms, then the events. |
| `AbortTimeouts.tla`  | The timeouts of one process abort one at a time, in their sequence. |
| `EventTarget.tla`    | The listener steps of each event target, a dispatch, the owners of a listener, and the lifetime of a target of `EventTarget.new()`. |
| `FormDataParser.tla` | The live parser of a multipart form: each call gets an answer and does not wait for the reader of a file, each file keeps its bytes, a file part ends, and a file stream starts only for a caller of the file and stops when the iteration goes past it. |
| `TextDecoderState.tla` | The state process of a `Web.TextDecoder`: a decoder has a process only while its state is not the initial state. |
| `AbortSignal.tla`    | The signal of an `AbortController`: its state is a flag, it has a process only while something waits for its abort, and each process that waits gets the abort, also when the store of the aborts or the process that aborts stops. |
| `AbortOrder.tla`     | The order of the aborts: a signal of `AbortSignal.any/1` gives the reason of the source that aborted first, also when it reads its sources while they abort. |
| `LazySignal.tla`     | The process of a signal of a request: no process until a listener needs one, one process for all the copies, and the listener of each copy runs at the abort. |
| `LazyAny.tla`        | The process of a signal of `AbortSignal.any/1` with two sources: the sources have a process only while it needs them, it takes the reason of the source that aborted first, and two aborts at the same time end. |
| `ListenerSignal.tla` | The abort algorithm of a listener with a signal: it stays only while the listener is on a live target, the abort removes the listener (also when the process that adds it stops in the add, for a signal on the node of the target), the process of a target never waits for a signal, and only the token of the algorithm removes the listener. |
| `ResponseBody.tla`   | The body that a request holds: all its chunks, or an error, and no read of the body after the stop of the process of a read of all the bytes. |
| `ConnectionPool.tla` | The connections of an origin, and the slots of a counting governor: the limit, the queue, the stops, the idle time, a request that comes after the stop of its pool, the time limit of a wait, and a pool that stops with a failure. |
| `Acquisition.tla`    | An acquisition of a counting governor, from its call to its promise: the tokens go to the calls of one process in the sequence of the calls, each promise settles when the governor stops, and no waiter stays after its owner. |
| `GovernorLife.tla`   | The process of a governor of `CountingGovernor.new/1`: one process for all the copies, only while a token is in use or an acquisition waits, no acquisition is lost at its stop, and one limit for all the callers. |
| `RequestRetry.tla`  | The new attempts of a request after the failure of an idle connection: a request with a method that is not idempotent goes to the server one time at most, one new attempt at most, and a failure only when a new attempt is not safe or is over the limit. |
| `Misdirected.tla`   | The new attempt of a request after the status 421: one time at most, on a new connection of the pool or on a newer shared HTTP/2 connection, not for a body from a stream, and a connection that gave the status to a request closes after its last request. |
| `RequestFraming.tla` | A request body from a stream with a `Content-Length` of the caller: no byte after the length, a request that fails closes its connection, a connection in the pool is at the end of a request, `Connection: close` is not used again, and each request ends. |
| `HeadersTimeout.tla` | The time limit of the head of a response, with the receive timeout: the request examines the limits before each wait, also with messages in its mailbox. |
| `SocketFlow.tla`     | A request reads its socket one message at a time, at the limit. |
| `DecoderWork.tla`    | The work of the content decoder of a request: one quantity of work for each message, also for the pulls of one message that each give output, one message `decode` at most in the mailbox, no read of the socket while the decoder has work, and an abort that waits for two messages at most. The work counts the steps of the decoder, not only the bytes of the input. While no reader waits, the work with no output has a limit, and the decode ends or waits for a read. |
| `SocketClose.tla`    | The close of a socket, the half close, and `startTls()`, as the Sockets API specifies. |
| `SharedConnection.tla` | HTTP/2 streams: one run of each request, the limit, GOAWAY, the limit of the new attempts after a refusal or a GOAWAY frame, the wait before the third attempt, which an abort stops, and the idle stop: it leaves the registry first, it does not occur while a stream is open, and a request that comes after it goes again with no count. |
| `Http2Flow.tla`      | The flow control of an HTTP/2 connection: no DATA frame of the client above a window, no window above 2^31-1, and each byte that the client took back to the server as window. |
| `Http2Credit.tla`    | The flow control by credit of a shared HTTP/2 connection: one window of data at most for a request, the windows of the two ends agree, no time limit while the server waits for the reader, and each reader gets its body. |
| `MixedSharing.tla`   | The shared HTTP/2 connection of the setting `[:http1, :http2]`: one shared connection for each origin, each request gets one answer, each slot goes back to the pool, a connection that loses the race does not stay open, and the registry has no connection after its idle stop. |
| `Http2Tunnel.tla`    | The tunnels of the extended `CONNECT` on the shared HTTP/2 connection: the setting, the windows in the two directions, the half closes, the cancel, the stop of the owner, GOAWAY, and the connection errors. |
| `WebSocketTunnel.tla` | The transport of a WebSocket handshake: the choice of HTTP/1.1 or a tunnel by the setting, the change to HTTP/1.1 when the server does not permit the extended `CONNECT`, one new attempt for a tunnel that the server did not process, and one time limit for all the attempts. |
| `WebSocketAuth.tla`  | The authentication fetch of a WebSocket handshake on HTTP/1.1: the request with `Authorization` goes on the connection of the 401 only when the 401 is persistent and its body is complete and small, and goes on a new connection one time when the server closes the kept connection before it answers. |
| `ServerExchange.tla` | One request of the plug `Web`, or of `Web.fetch/2` with the setting `:service_worker`: the response, the reads of the body, the abort of the signal, the next plug or the network, and the work of `wait_until/2` after the response. |
| `ServerListener.tla` | One connection of the listener of `connect/2`: the owner of the transport, the call of the handler, a failure, the work of `wait_until/2` after the close, and the stop of the listener. |
| `Http2Settings.tla`  | The SETTINGS rules of an HTTP/2 connection: the time limit for the acknowledgement with no timer, the first value of SETTINGS_NO_RFC7540_PRIORITIES, and PRIORITY_UPDATE as an error. |
| `MessagePort.tla`    | The port message queue, the start, the transfer, the close, and the answers of other processes to the server of a port. |
| `EventLoop.tla`      | The events of a `WebSocket` and an `EventSource` as tasks of the event loop of a host: one task at a time, in their sequence, each listener gets each event, and no event after the stop of the holder or of the event loop. |
| `Timers.tla`         | The timers of `set_timeout/3` and `set_interval/3`: no callback after a clear or after the stop of the caller, one callback of an interval at a time, the repeats of an interval, and the host of the timers of a caller, which cancels the timer of a clear and stops with the caller. |
| `StreamTransfer.tla` | The transfer of a stream: the chunks in their sequence, the close, the cancel, the abort, and the error on the two sides, a chunk that cannot be cloned, and the stop of each process. |
| `WebLocks.tla`       | The lock manager of the Web Locks API: one holder of an exclusive lock, no shared holder with an exclusive holder, the grant order, `steal`, `if_available`, the abort by a signal, the stops of a client and of a callback, an add to the queue in constant time, the count of the shared locks, the requests of each client, the messages of other processes, the subscription to a signal with no wait, and a stop of the lock manager. |
| `BroadcastChannel.tla` | The channels of one name, with a channel that is slow.   |
| `EventSource.tla`    | The processing model of an event source: one fetch at a time, the ready state, the last event ID in each request, no event or fetch after the close, no new connection after a failure, the backoff of the wait after failed attempts, the fail for an event that is too large, and the stop. |
| `WebSocket.tla`      | The life of a `WebSocket` and of a `WebSocketStream`: the ready state, one close frame from each side, no frame after the close frame, the closing timers, `bufferedAmount`, the events, the backpressure of the readable side, one pong in the writer with a pong for the last ping, the stop of the holder, and a send of a process with no handle. |
| `Disposal.tla`       | The blocks of `using`: each resource is released one time. |
| `Console.tla`        | The groups, the timers, and the counters of the console.   |
| `UUIDTime.tla`       | The time of the UUIDs of version 7: each call gets a time that is larger than all the times before it, in all the processes of the node. |
| `Performance.tla`    | The marks and the measures of a process.                   |
| `PerformanceObserver.tla` | The timeline of a global object and its observer: the entries of the callback in the same timeline, a read that sees each earlier write of its process, the copy of the global object, an entry that comes to the observer from a buffered `observe` or from its queue step but not from the two, one task at a time, `take_records`, `disconnect`, and the stop of the global object. |
| `ResourceTiming.tla` | The "resource" entries of a global object: the buffer and the secondary buffer, no entry in the buffer while an entry waits in the secondary buffer, one event `resourcetimingbufferfull` at a time while its listeners make space, the dropped entries count, and an observer that gets each entry. |
| `ResourceTimingBuffer.tla` | The ETS table of the resource timing buffer: a place that two processes of requests cannot both take, the generation of a row and a clear, an entry that is in the buffer before the read of the body ends, the entries that the server queues for the observers one time each, and the rows that go away with the global object. |
| `AsyncIteratorHelper.tla` | A helper such as `map` of an async iterator: the results of concurrent calls of `next` in their sequence, the end and the errors, the close of the source, and the permits of `limit`. |
| `AsyncIteratorConsumer.tla` | A method that consumes an async iterator, such as `find`, with a concurrency argument: the first result, the reads in their sequence, and one close before the promise settles. |
| `AsyncFlatMap.tla`   | Concurrent calls of `next` on `flat_map`: the reads of the inner iterator at the same time up to its window, the reads that give the end, the results of a sequential run, and the read of the source only after the end of the inner iterator. |
| `AsyncBuffered.tla`  | `buffered`: the reads ahead, the promises of the calls in the buffer, the reads for the calls with no read, and each permit back. |
| `SyncIterator.tla`   | The calls of a `Web.Iterator`: one step at a time, and a call of an iterator that runs in its own chain fails and does not wait for itself. |

`mix test` examines each specification with the checker of
[`accord`](https://github.com/sntran/accord), which is written in Elixir and
needs no Java. The tests in `test/tla/` also do random operations on the
real code and on the specification together, and compare the two states
after each step. Where the real system has steps that a test cannot
control, such as the frames of an HTTP/2 server, a property test checks the
properties of the specification on the real code.

Each specification has a constant `Bug`. Each of its values removes one
rule of the design, and a test makes sure that the checker finds it.

```shell
# Examine the specifications and run the conformance tests
mix test test/tla
```

### Contributing

`CONTRIBUTING.md` gives the rules for a change: the compliance with the Web
Standards, the TLA+ specifications, the property tests, and the gate.
`BENCHMARKS.md` gives the results of the scripts in `bench/`, and
`CHANGELOG.md` gives the changes of each version.

* * * * *

Built with ❤️ for the Elixir community.
