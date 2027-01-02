# Benchmarks

The scripts in `bench/` measure the properties that the library promises:
a stream that keeps no data, a mailbox that does not delay an abort, and a
form upload with flat memory. One script compares `Web.fetch/2` with other
HTTP clients.

The numbers below are from one or more runs of each script. A range shows
two or more runs. Run the scripts on your machine to get your numbers.

| Field | Value |
| --- | --- |
| Hardware | Intel Xeon @ 2.30 GHz, 4 cores, 15.7 GB of memory (a virtual machine) |
| Operating system | Linux 6.18 (x86_64) |
| Erlang/OTP | 29.1.2 |
| Elixir | 1.20.5 |

## Speed of a stream

```shell
mix run bench/stream_throughput.exs
```

The script reads 512 MiB in chunks of 64 KiB with `Enum`.

| Source | MiB each second | Chunks each second | Increase of memory |
| --- | --- | --- | --- |
| A readable stream from `ReadableStream.from/1` | 5943–7383 | 95091–118136 | 0.7 MiB |
| The stream through one transform stream | 3084–3329 | 49348–53265 | 0.7 MiB |
| A response body of `fetch`, from a server on the machine | 1307–1641 | 1961–11709 | 20.4–21.4 MiB |

The build before the removal of the time limit of a callback ran in turns
with this build, on the same day: it gave 6228–7635 MiB each second for the
readable stream, and 2871–2934 for the transform stream. The numbers are
higher than in the earlier version of this table (4999–5089 and 2005–2340)
because the machine gave more on that day, not because of the code.

The memory does not increase with the number of bytes. The body of
`fetch` is limited by the server of the script, which sends from one
process. Its increase of memory is the peak of the memory of the VM: it
includes the chunks that the reader took and that the garbage collector
did not free yet, and it changes much from run to run. The code before
the changes of the body gave the same range, 1.5–25 MiB.

A `TransformStream` has two processes, one for each side, as the Streams
Standard gives each side its own state. The two sides share
[[backpressure]] in one `:atomics` cell: a change of the backpressure costs
no message, and a pull sends one message only when the writable side holds
a write. A transform stream with no function `transform` runs no worker:
the writable side sends each chunk to the readable side. An identity
transform thus costs 13 messages for each chunk, where it cost 17. In 5
rounds in turns with the build before these changes, the stream through one
transform stream gave 2104–2319 MiB each second (median 2182), where it
gave 1396–1559 (median 1496). The readable stream had the same range in the
two builds.

The streams follow the pull rules of the Streams Standard:

  * `ReadableStream.from/1` has the high water mark 0, and each pull takes
    one element of the enumerable. The stream process sends the pull to the
    process of the enumerable, and that process answers the stream
    process directly: a pull costs two messages, and no other process.
  * The pulls of one stream run one after the other. A larger high water
    mark thus does not make `from/1` faster: it only lets the source work
    before a read.
  * The internal readers (`Enum` and the body functions) take all the
    chunks of the queue in one message. A source that enqueues many chunks
    for one pull, such as the body of a `fetch` response, thus gives many
    chunks for each message. A pipe reads one chunk each time the
    destination is ready, as the Streams Standard specifies. With 20000
    small chunks, a pipe through a `TransformStream` takes 24–29 µs for each
    chunk (median 26.7), where it took 40–42 µs with a message for each
    change of the backpressure, and 31–34 µs when the two sides were one
    process. With 2000 chunks of 16 KiB through a `TextEncoderStream` and a
    `TextDecoderStream`, the time does not change: the encode and the decode
    are most of it.

Version 0.5.0 runs all the callbacks of a stream in one worker process.
Before, each callback started a task through one supervisor: a readable
stream read 2028 MiB each second, and a transform stream 841 MiB.

The cost of each element, for one process that reads 20000 small elements:

| Pipeline | Before 0.5.0 | 0.5.0 |
| --- | --- | --- |
| `ReadableStream.from` read with `Enum` | 26–32 µs | 7.1–7.8 µs |
| `ReadableStream.new` with a `pull` that enqueues one chunk, read with `Enum` | — | 9–11 µs |
| `from` through one `TransformStream` | 87 µs | 24–29 µs |
| `Web.Promise.new` and `Web.await` | — | 7.8–8.5 µs |
| A message to a process and its answer (for comparison) | 2.3 µs | 2.5 µs |
| Elixir `Stream` in one process (for comparison) | 0.07 µs | 0.07 µs |

Many streams at the same time use all the cores. The machine has 4 cores,
thus 16 streams do not read more than 4 streams.

| Streams at the same time | Before 0.5.0 | 0.5.0 |
| --- | --- | --- |
| 1 | 38400 chunks/s | 159597–193136 chunks/s |
| 4 | 52836 chunks/s | 489195–490112 chunks/s |
| 16 | 68457 chunks/s | 221742–226365 chunks/s |

### The cost of one operation

```shell
mix run bench/operation_cost.exs
```

The script measures the cost of one element or one operation, for one
process. The table gives the range of the medians of 5 runs, in turns: the
build before the last changes of the streams, and this build.

| Operation | Before | Now |
| --- | --- | --- |
| `ReadableStream.from` read with `Enum` | 6.3–7.3 µs (median 6.7) | 4.6–6.5 µs (median 5.6) |
| `ReadableStream.new` with a `pull` that enqueues one chunk | 9.8–10.7 µs (median 10.0) | 9.2–10.4 µs (median 10.0) |
| `from` through one `TransformStream` | 18.5–22.3 µs (median 19.0) | 17.2–20.9 µs (median 19.0) |
| A write to a `WritableStream` | 17.4–25.3 µs (median 22.6) | 16.8–25.6 µs (median 19.4) |
| `text/1` of a response with a body in memory | 1.35–1.54 µs (median 1.39) | 1.35–1.88 µs (median 1.43) |
| `Web.Promise.new` and `Web.await` | 7.7–8.4 µs (median 8.0) | 7.4–9.0 µs (median 7.6) |
| A message to a process and its answer | 0.59–0.63 µs (median 0.60) | 0.56–0.78 µs (median 0.59) |

A callback has no time limit now, as in the Streams Standard. Thus a
callback, and a pull that goes to the process of an enumerable, start no
timer: a read of `from/1` costs approximately 1 µs less for each element,
and the read was faster in each of the 5 rounds. The other operations have
the same range in the two builds. The claim of a body with no process
looks in the registry only when its state needs it: with a look at each
claim, `text/1` took 1.75–2.03 µs, where the build before took 1.23–1.66.

These numbers come from a different script than the table above, on a
different day: compare the numbers of one table only.

## A form upload of 1 GiB

```shell
mix run bench/form_data_memory.exs
```

One file of 1 GiB goes through `Web.FormData` in the two directions, in
chunks of 64 KiB.

| Direction | Seconds | Increase of memory |
| --- | --- | --- |
| Parse a `multipart/form-data` body, and read the file as a stream | 0.81 | 1.8 MB |
| Encode a form with a file that has a stream | 0.37 | 0.3 MB |

Before version 0.5.0, a read with `Enum` kept each chunk for 5 seconds:
the parse of this file added 1156 MB.

The file stream of the encode comes from `ReadableStream.from/1`, and the
body of the form is a second such stream. Each chunk is thus two pulls
in series, approximately 22 µs. That is the cost of the pull rules of
the Streams Standard: a stream that takes chunks before a read encoded
the file in 0.07 s.

## An abort with a full mailbox

```shell
mix run bench/clogged_abort_latency.exs
```

The script puts the write requests of a different process into the
mailbox of a writable stream, then aborts the stream. It measures the time
to the call of the function `abort` of the sink.

| Requests in the mailbox | Time (median, three runs) |
| --- | --- |
| 1000 | 56–90 µs |
| 50000 | 918–1116 µs |
| 200000 | 4159–5320 µs |

An abort is a priority message of Erlang/OTP: the stream gets it before the
requests of the other processes. It must not pass the earlier messages of
its own sender, for example a `write` before the abort: the sender thus
sends a usual fence message before the priority message, and the stream
takes the messages of that sender up to the fence first. To find the fence,
the stream examines its mailbox, thus the time increases with the number
of requests, by approximately 20–30 ns for each request. With no fence, the
time stayed at 75–115 µs, but a `write` and then an `abort` of one process
lost the write. Before version 0.5.0, the stream handled each request
first: with 5000 requests the abort took 24.6 ms, and the time increased
with the square of the number of requests.

## Compression

```shell
mix run bench/throughput.exs
```

The script compresses 32 MiB with `Web.CompressionStream` and with `:zlib`
in a transform stream that the script makes.

| Pipeline | Time for 32 MiB |
| --- | --- |
| `Web.CompressionStream` | 92.3 ms |
| `:zlib` in a transform stream | 97.6 ms |

### Small bodies and many files

```shell
mix run bench/small_compression.exs
```

The script compresses with gzip, and reads all the output. A table cell has
the medians of two runs. "In memory" is `ReadableStream.from/1` with a list.
"With a process" is a transform stream that a different process writes.

| Input | `:zlib` | In memory | With a process |
| --- | --- | --- | --- |
| 96 bytes | 0.003–0.010 ms | 0.14–0.17 ms | 0.37–0.43 ms |
| 33 KB | 0.67–0.71 ms | 0.92–0.94 ms | 1.12–1.17 ms |
| 100 files of 33 KB | 71.7–72.6 ms | 75.2–75.4 ms | 88.6–91.4 ms |

A stream costs messages, and not more work of the encoder. A source with a
process sends each chunk through four processes, one chunk at a time: the
high water marks of a compression stream are 1 and 0, as the Streams
Standard specifies.

## Brotli

The decoder of brotli is in Elixir (`Web.Internal.Brotli.Decoder`). The
table gives the output in MB each second, for input in chunks of 16 KiB
and pieces of 64 KiB at most. The old decoder and the new decoder ran in
turns in the same VM, and the values are the medians of 7 rounds of CPU
time. The reference encoder of node made the inputs.

| Input | Before | Now | C decoder of node |
| --- | --- | --- | --- |
| Text, 3.28 MB, quality 5 | 8.7 | 29.9 | approximately 207 |
| Text, quality 11 | 10.4 | 42.4 | approximately 193 |
| Map data, 1.14 MB, quality 11 | 29.6 | 79.8 | approximately 357 |
| Map data, quality 5 | 45.7 | 107.2 | approximately 509 |
| Output of the encoder of the library (text) | 7.2 | 32.8 | approximately 146 |

The decoder keeps the state of a meta-block in the arguments of its loop,
and writes its state map only when the loop stops. Each entry of a prefix
code table gives the value of its symbol in one lookup. A copy of 11 bytes
costs approximately 49 ns on the BEAM, and a literal 18 ns: most of the
cost that stays is the cost of the instructions and the allocations of the
BEAM.

The decoders of the library on the same text, in chunks of 16 KiB (wall
time, median of 5):

| Coding | Output, MB each second | Compressed input, MB each second |
| --- | --- | --- |
| gzip, level 6 | 216 | 60 |
| zstd, level 3 and 19 | 722 and 755 | 203 and 171 |
| br, quality 5 and 11, decoder in Elixir | 28 and 36 | 7.0 and 8.0 |
| br, quality 5 and 11, C decoder (`brotli: :native`) | 222 and 216 | 56 and 48 |

On one core, the decoder in Elixir takes less than a link of 100 Mbit/s
gives. An application that needs more selects `config :web, brotli:
:native` or `:not_requested`: see
[The HTTP client](guides/http-client.md).

## HTML and XML

```shell
mix run bench/dom_parser.exs
```

The script gives the speed of `Web.DOMParser` with documents that it makes.
The table below compares it with other parsers, in a separate Mix project on
the same machine: LazyHTML 0.1.17, Floki 0.38.5 with its default parser, Saxy
1.7.1, and `:xmerl_scan` of Erlang/OTP. The parsers ran in turns, in 3 to 7
rounds, and each parse was in a new process. The cells have the median and the
range of the rounds.

| Document | `Web.DOMParser` | LazyHTML, as a tree | Floki |
| --- | --- | --- | --- |
| A page with 2,000 links, 250 KB | 19 ms (17–21) | 6 ms (5–7) | 21 ms (20–24) |
| The chapter "Parsing" of the HTML Standard, 862 KB | 40 ms (37–43) | 15 ms (12–17) | 174 ms (171–178) |
| The HTML Standard on one page, 15.7 MB | 0.98 s (0.98–1.06) | 0.35 s (0.34–0.39) | 5.8 s (5.5–5.9) |

| Document | `Web.DOMParser` | `Saxy.SimpleForm` | `:xmerl_scan` |
| --- | --- | --- | --- |
| A feed, 483 KB | 25 ms (23–27) | 27 ms (23–28) | 76 ms (73–83) |
| A feed, 11.5 MB | 0.76 s (0.73–0.87) | 0.97 s (0.91–1.01) | 4.1 s (4.0–4.2) |

LazyHTML is a parser in C. Without the step to a tree of Elixir, it takes
approximately half of the time in the table.

For a large document, most of the time of a parser on the BEAM is the garbage
collection: each time the heap grows, the collector copies the tree that is
there. `Web.DOMParser` thus puts each element in its parent when the element
closes, and has no map of all nodes. It also gives the process a large heap for
the time of the parse: one word for each byte of the document. Without this heap,
the HTML Standard took 2.7 s in place of 1.1–1.3 s. A process with the flag
`:max_heap_size` keeps its heap as it is.

The searches in the HTML Standard on one page, which has 343,000 elements. Each
cell is the smallest time of three searches in one run.

| Selector | Results | `query_selector_all/2` | `LazyHTML.query/2` |
| --- | --- | --- | --- |
| `a[href]` | 69,623 | 27 ms | 54 ms |
| `div > p` | 6,639 | 18 ms | 35 ms |
| `.note` | 1,446 | 29 ms | 31 ms |
| `h2 ~ p` | 4,287 | 32 ms | 131 ms |
| `p:nth-child(3)` | 922 | 13 ms | 1,197 ms |
| `#id` | 1 | 22 ms | 29 ms |
| `dl dt dfn[id]` | 801 | 20 ms | 35 ms |

A document is one tuple in the sequence of the tree, so a search reads its items
in a row. What is the same for all siblings, such as the number of the elements
of a type, is computed one time in a search. Thus the time of a selector with
`~`, `:has()` or `:nth-last-of-type()` stays linear with the number of siblings.

The first change moves a document to a process. Each later step is a message to
that process. Each cell is the mean of 2,000 operations of one run on the links of
the document, or the median of 7 searches:

| | A page with 2,000 links, 250 KB | The HTML Standard, 15.7 MB |
| --- | --- | --- |
| `Web.Node.next_sibling/1`, no change before | 0.1 µs | 0.1 µs |
| The first change | 12 ms | 0.33 s |
| `Web.Node.next_sibling/1` | 6 µs | 4 µs |
| `Web.Element.set_attribute/3` | 12 µs | 33 µs |
| `Web.Node.text_content/2` | 10 µs | 15 µs |
| `Web.Element.append/2` of a new element | 25 µs | 21 µs |
| `query_selector_all/2` of `a[href]`, no change before | 0.5 ms | 29 ms |
| The same after one change | 1.7 ms | 72 ms |
| The same after 12,000 changes | 10 ms | 84 ms |

A change keeps the tuple of the parser, and marks the elements above it. A search
follows the links between the nodes only in the marked elements, and reads the rest
of the tuple in a row.

## Garbage collection of a stream process

```shell
mix run bench/gc_isolation.exs
```

The script writes 100 MiB to a writable stream and examines the stream
process: it had 0 garbage collections of its own data, and its heap had
227069 words at most. The chunks are binaries that the VM keeps outside
the heaps of the processes.

## Comparison with other HTTP clients

```shell
mix run bench/http_clients.exs
```

The script starts one Bandit server on the machine, and compares
`Web.fetch/2` with Finch and with Req. Finch and Req use one Finch pool of
25 HTTP/1.1 connections, which the script starts. `Web.fetch/2` has its own
pool of 25 connections for the origin. The server sends no compressed
response. Each pair does the same work: Req with its JSON decode and
`fetch` with `json/1` give a map, and Req with no decode and `fetch` with
`text/1` give a binary. The clients run in turns, in 8 rounds, thus a slow
time of the machine has an effect on each client. Req and Finch are
dependencies only in the environment `:dev`.

| Test | Finch | Req | `Web.fetch` |
| --- | --- | --- | --- |
| Small JSON response, one request at a time, as a map | — | 112–115 µs | 134–138 µs |
| Small JSON response, one request at a time, as a binary | 91–93 µs | 106–109 µs | 130–132 µs |
| Small JSON response, 50 processes, as a map | — | 22751–24136 req/s | 18672–19820 req/s |
| Small JSON response, 50 processes, as a binary | 25070–27843 req/s | 23568–23800 req/s | 19279–20188 req/s |
| 256 MiB body, read as a stream | — | 1472–1918 MiB/s | 2508–2830 MiB/s, +0–9 MiB |
| 256 MiB body, read into memory | — | 777–778 MiB/s | 916–933 MiB/s |

Each `fetch` in this table adds an entry of Resource Timing (see
[Console and performance](guides/performance.md)). A comparison with the build before these entries
ran the two builds in turns on the same machine, in 3 rounds, and divided
the time of `fetch` by the time of Req in the same run, because the speed
of the machine changed between the runs. With the entries, a small request
one at a time takes 3 % (as a map) to 14 % (as a binary) more time, and 50
processes do 6 % (as a binary) to 9 % (as a map) fewer requests each
second. The read of a body of 256 MiB as a stream shows no change that is
larger than the noise of the machine.

Before version 0.5.0, a small request with `fetch` took 632–678 µs, and 50
processes did 5209–5252 requests each second. That comparison ran in a
separate Mix project on the same machine. With Finch as its HTTP client,
`fetch` took 135–141 µs for the small request as a binary.

The HTTP client of `fetch` is in the library, with its own connections of
HTTP/1.1 and HTTP/2. A request with `fetch` has one process: the process
of the request, which is also the promise. It gets the connection from the
pool of its origin, and owns the socket while the response comes. Thus the
messages of the socket come to it directly. Req has no process: it runs
Finch in the process that calls it. A process that waits for a message
must wake up when the message comes, thus each process between the
network and the caller adds time. For a small response, the body is in the
struct: the response has no process, and `text/1` starts none.

The process of the request is necessary: it answers a reader of a body
that comes slowly, the abort signal, and the time limits, while the
response comes. Finch has a blocking request function, and its pool has no
other public function, thus a process that uses Finch cannot answer while
it waits. A small request with `fetch` takes approximately 20–30 µs more
than Req, on this machine: the process of the request, the promise, and
the objects of the response. The connection is not the cause: see "The
connection of the library and Mint".

The state of the process of a request is a map of 32 keys, which is a flat
map in Erlang/OTP. With one more key, the map is a hash map, and each
change of the state costs more: a small request then took 2 to 5 % more
time, in rounds in turns with the build before. A test makes sure that
the state has 32 keys at most. With 32 keys, the time of `fetch` divided by
the time of Req in the same run was 1.22 (as a map) and 1.24 (as a
binary), where the build before the last changes of HTTP/2 gave 1.20 and
1.25, in 4 rounds in turns.

For a large body, the process of the request reads the socket and gives
the chunks to the stream. It reads one message of the socket at a time,
and it stops to read while it has 64 KiB that no reader took. Thus the
memory of a stream read stays small.

The numbers vary by up to 2 times between runs on this virtual machine.

## Where the time of a small `fetch` goes

The connection of the library is faster than Mint (see "The connection of
the library and Mint"), but `fetch` is slower than Finch. To find the
cause, a script that is not in the repository measured each layer for the
small response of a Bandit server on the machine, one request at a time,
in turns, in 3 runs. The times are medians:

| Layer | Time |
| --- | --- |
| A Mint connection, in the process of the caller, with no pool | 62–63 µs |
| A connection of the library, in the process of the caller, with no pool | 57–59 µs |
| `Finch.request/3` | 81–85 µs |
| `Finch.request/3` in a `Task` | 95–98 µs |
| `fetch`, `await`, and `text/1` | 118–130 µs |

- Approximately 14 µs is the process of the request and its promise: a
  `Task` around Finch shows the same cost.
- Approximately 20–30 µs is work that Finch does not do: two transfers of
  the socket (from the pool to the process of the request, and back), the
  objects of the Fetch Standard (the request, the headers, and the
  response), the signal, the receive timer, and the entry of Resource
  Timing.
- The remaining time is the wake-up of a process on a different scheduler.
  With one scheduler (`elixir --erl "+S 1"`), `fetch` takes 28–31 µs more
  than Finch. With the 4 schedulers of the machine, it takes 33–49 µs
  more.

Two changes for this time were measured, and they are not in the library:

1. The process of a request stays for some time after its promise
   settles, and it hibernates in that time. A plain `receive`, without the
   hibernation, is not faster:

   | Form | One request at a time | 50 processes | Memory of each waiting process |
   | --- | --- | --- | --- |
   | Hibernate (the library) | 124–129 µs | 17680–18089 req/s | 2984–3444 B |
   | Plain `receive` | 120–124 µs | 16324–17018 req/s | 34363–34645 B |
   | Garbage collection, then `receive` | 125–130 µs | 17010–17767 req/s | 8387–8398 B |

   The forms ran in turns in one VM, in 8 rounds, in 3 runs. The
   differences are in the noise of the machine, and a waiting process
   without the hibernation has 10 times the memory.

2. The process of a request keeps its state in the process dictionary.
   A trace of 100 small fetches gave 32 writes of 12 keys for each fetch.
   These writes and 64 reads cost 2.71–2.84 µs in a new process (3 runs of
   50000), which is approximately 2 % of a fetch and less than the noise.

## The connection of the library and Mint

```shell
mix run bench/http_connections.exs
```

Finch and Req use Mint for their connections. Before version 0.5.0 was
complete, `fetch` used Mint also. This script compares the connection of
the library (`Web.Dispatcher.HTTP.Conn`, an internal module) with
`Mint.HTTP` 1.11, with no other layer: no pool, no `fetch`, and no stream.
One process owns the socket, and the same code drives the two clients:
their functions have the same form. The server is Bandit in the same
virtual machine, thus its work is in each number. The two clients tell the
server the same windows of flow control for HTTP/2 (4 MiB for a stream, 16
MiB for the connection). The library gives its sockets `nodelay: true`,
and Mint does not: the script gives Mint that option, and two rows show
Mint with its default. The clients run in turns, in 9 rounds. Each cell
has the smallest and the largest median of five runs of the script. Mint
is a dependency only in the environments `:dev` and `:test`.

| Test | Mint | Library | Library to Mint |
| --- | --- | --- | --- |
| HTTP/1.1, small GET | 63–70 µs | 59–75 µs | 0.93–1.07 |
| HTTP/1.1, response body of 64 MiB | 1234–1770 MiB/s | 1660–2277 MiB/s | 1.12–1.41 |
| HTTP/1.1, request body of 64 MiB | 1486–2064 MiB/s | 1429–2137 MiB/s | 0.96–1.15 |
| HTTP/1.1 with TLS, small GET | 42–59 µs | 38–51 µs | 1.10–1.18 |
| HTTP/1.1 with TLS, response body of 64 MiB | 829–1133 MiB/s | 907–1239 MiB/s | 1.02–1.09 |
| HTTP/1.1 with TLS, response body, Mint with its default | 526–644 MiB/s | — | 1.67–2.11 |
| HTTP/1.1 with TLS, request body of 64 MiB | 545–735 MiB/s | 563–733 MiB/s | 0.96–1.04 |
| HTTP/2, small GET | 89–99 µs | 82–106 µs | 0.93–1.11 |
| HTTP/2, response body of 64 MiB | 1117–1634 MiB/s | 1452–2003 MiB/s | 1.12–1.31 |
| HTTP/2, request body of 64 MiB | 524–711 MiB/s | 511–698 MiB/s | 0.94–1.04 |
| HTTP/2, 100 requests at a time on one connection | 18656–27169 req/s | 20262–27871 req/s | 1.02–1.09 |
| HTTP/2 with TLS, small GET | 62–76 µs | 56–58 µs | 1.11–1.33 |
| HTTP/2 with TLS, response body of 64 MiB | 924–1321 MiB/s | 984–1429 MiB/s | 1.02–1.08 |
| HTTP/2 with TLS, response body, Mint with its default | 536–617 MiB/s | — | 1.72–2.47 |
| HTTP/2 with TLS, request body of 64 MiB | 416–493 MiB/s | 425–492 MiB/s | 0.93–1.04 |
| HTTP/2 with TLS, 100 requests at a time on one connection | 14259–17143 req/s | 15060–17422 req/s | 1.02–1.08 |

The last column is the speed of the library divided by the speed of Mint
in the same run: a number above 1 shows that the library is faster. The
machine has other work between the runs, thus the numbers of two runs are
not as near as the numbers of one run.

A small request is 6 to 33 % faster with the connection of the library in
18 of the 20 pairs (4 rows, 5 runs). In the 2 other pairs it is 7 % slower:
the median of the library in those 2 runs (75 µs and 106 µs) is far from
its medians in the other runs (59–66 µs and 82–86 µs). A response body
with no TLS is 12 to 41 % faster, on HTTP/1.1 and on HTTP/2. A response
body with TLS is 2 to 9 % faster than Mint with `nodelay: true`, and 1.7 to
2.5 times faster than Mint with its default: that option is the cause of
the difference. The concurrent requests are 2 to 9 % faster. The request
bodies are equal in the noise of the machine. In no row is the library
slower in each of the five runs.

A message of the socket usually ends in a frame of HTTP/2. The connection
of the library makes that one frame from its two parts, and the other
frames stay parts of the binary of the message: the message is not
copied. Before this rule, the response body of HTTP/2 with no TLS was 3 to
18 % slower than with Mint.

## A shared HTTP/2 connection with a slow reader

With `config :web, http_protocols: [:http2]`, the requests of an origin
share one connection, and the window of a stream goes back to the server
only for the bytes that a reader took. The build before this rule and the
build with it ran in turns, with `fetch` and a Bandit server on the same
machine. Each cell has the median, and the range of the rounds.

| Test | Before | With the rule |
| --- | --- | --- |
| A body of 64 MiB with a reader that does not read: the bytes that the request holds | 67,108,864 | 4,194,304 |
| A body of 64 MiB, read as a stream, 6 rounds | 1231 MiB/s (1145–1440) | 1230 MiB/s (1175–1287) |
| The same with TLS | 1060 MiB/s (1022–1076) | 1008 MiB/s (881–1156) |
| A small request, one at a time, 4 rounds | 150 µs (144–151) | 155 µs (149–162) |
| The same with TLS | 129 µs (126–132) | 132 µs (123–136) |
| 50 processes, 4 rounds | 17605 req/s (17217–18262) | 18113 req/s (17035–19055) |
| The same with TLS | 11568 req/s (11179–11865) | 11514 req/s (10985–11988) |

The request sends one message to the process of the connection for each 2
MiB that the reader took, and no message for a smaller response. The
speeds are equal in the noise of the machine. In an earlier measurement
with all processors busy, the stream read of the large body was
approximately 10 % slower with no TLS, and 4 % slower with TLS.

## The shared HTTP/2 connection of `[:http1, :http2]`

With `config :web, http_protocols: [:http1, :http2]`, the first new
connection of a TLS origin that selects HTTP/2 becomes the shared
connection of the origin. The build before this rule and the build with it
ran in turns, with 20 parallel `fetch` calls to a Bandit server with TLS on
the same machine, 12 rounds. Each cell has the range of the medians of the
rounds, and the median of the medians.

| Test | Before | With the rule |
| --- | --- | --- |
| Server connections after the bursts | 21–23 | 1 |
| 20 parallel requests on open connections | 2224–3518 µs (2752) | 2523–2808 µs (2652) |
| 20 parallel requests with no open connection | 27481–49076 µs (39177) | 27035–45071 µs (39366) |
| A small `fetch` of HTTP/1.1 with TLS, one at a time | 98–213 µs (127) | 118–165 µs (136) |
| One look-up of the shared connection | 318–394 ns | 258–342 ns |

The times are equal in the noise of the machine. The server gets 1
connection in place of 21–23. The only new step for a request of HTTP/1.1
is one look-up in the registry: approximately 0.3 µs, 0.2 % of a small
`fetch`. A burst of requests to an origin with no connection still opens
one connection for each request, up to 25: one becomes the shared
connection, and the others close. Chrome holds the requests while the
first connection opens.

## A `Web.connect/2` socket

`mix run bench/socket.exs` compares a read and a write of 64 MiB on a socket with raw
`:gen_tcp` in the process that reads, in turns, 5 times each. The numbers
are the medians of two runs. Other work used the machine at the same time,
thus compare the numbers of one column with the raw read.

| Test | Before | After | Raw `:gen_tcp` |
| --- | --- | --- | --- |
| Read of 64 MiB | 157–172 MiB/s | 1162–1719 MiB/s | 1618–2281 MiB/s |
| Write of 64 MiB | 737–883 MiB/s | 888–1009 MiB/s | — |
| Processes for each socket | 7 | 6 | — |

Before, the socket process enqueued each chunk, and then called the stream
to get its desired size. The pull of the stream ran in a worker, and sent
a message to the socket process. Now the stream sends its pull to the
socket process directly, and the socket asks its connection for one
message for each pull, with a buffer of 64 KiB. The three promises
`opened`, `closed`, and `upgraded` stay processes: each `Web.Promise` is a
process.

## A `Web.WebSocket` echo

`mix run bench/web_socket.exs` measures the round trip of a message: the
client sends a message, and the server sends it back. A small text message
has 16 bytes, and a binary message has 1 MiB. Each row does 3000 round
trips of the small message and 40 round trips of the large message. The
servers are on the same machine: Bandit, and the HTTP/2 server of Node.js
22 of the tests. No message is compressed. The numbers are the ranges of
three runs.

| Connection | Small: median | Small: p90 | 1 MiB: median | 1 MiB: p90 |
| --- | --- | --- | --- | --- |
| HTTP/1.1, Bandit | 51–57 µs | 57–63 µs | 3.38–3.40 ms | 3.72–3.95 ms |
| HTTP/1.1, Bandit, raw `:gen_tcp` client | 39–45 µs | 51–59 µs | — | — |
| HTTP/1.1 and TLS, Bandit | 28–29 µs | 32–46 µs | 5.39–5.85 ms | 6.51–7.79 ms |
| HTTP/1.1 and TLS, Node.js | 61–65 µs | 72–77 µs | 4.35–4.52 ms | 5.64–6.28 ms |
| HTTP/2 tunnel (h2c), Node.js | 61–67 µs | 74–82 µs | 4.04–5.03 ms | 4.86–6.20 ms |
| HTTP/2 tunnel and TLS, Node.js | 70–72 µs | 82–84 µs | 5.12–6.05 ms | 6.50–7.24 ms |

The client of raw `:gen_tcp` sends one frame and reads the echo in the
same process, with no library. It shows that most of the time of the first
row is the time of the server: the library adds approximately 10 µs. The
server of Bandit with no TLS is slower than with TLS for a small message.

On the same server of Node.js, a tunnel of HTTP/2 with TLS adds
approximately 10 µs to a small message, and 15–35 % to a message of 1 MiB.
The time goes to the flow control of the server. Node.js gives each stream
and the connection a window of 65,535 bytes: the client sends 64 KiB, and
then waits for a WINDOW_UPDATE frame for each 32–48 KiB, 19–30 waits for
1 MiB. In a probe with a window of 4 MiB in the server, the tunnel with TLS
took 5.67–6.87 ms for 1 MiB (7.06–7.94 ms with the default window), and
HTTP/1.1 with TLS took 4.99–6.68 ms. The data of the server comes faster
in the tunnel: 0.38–0.55 ms for 1 MiB, against 0.98–1.21 ms on HTTP/1.1
with TLS. Five changes of the client did not give a gain that the noise
of the machine does not hide: one message for all DATA frames of a message
of the socket, a larger SETTINGS_MAX_FRAME_SIZE (Node.js sends frames of
16,384 bytes all the same), a smaller socket buffer, a later read of the
socket, and a mask and write in parts of 64 KiB. Each row includes the
mask of each frame of the client, as RFC 6455 specifies: 0.8–0.9 ms for
1 MiB.
