# Streams

The streams of the library are `ReadableStream`, `WritableStream`, and
`TransformStream` of the Streams Standard. A stream comes from an enumerable or
from a source with the callbacks of the Streams Standard. `tee/1` gives two
branches, and `pipe_through/3` sends a stream through a transform stream:

```elixir
use Web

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

## Backpressure and the life of a stream

A stream is a process with a queue. The high water mark of the queue is the
limit: when the queue is full, the stream does not pull from its source. This is
the backpressure of the Streams Standard.

A stream has an owner: the process that made it. A stream stops after it is
ended and all its chunks are read. A reader that holds the lock keeps it until
that reader gets the end: `done`, or the error. Thus a slow reader, such as a
server that writes the last chunk to a slow client, does not lose the end. A
stream also stops when its owner stops and no process has locked it. A halt,
such as `Enum.take/2`, cancels the stream.

A stream of bytes in memory has no process until a stream read: the body of
`Web.Response.new/1` for a binary, and the body of a small `fetch` response. The
body functions, such as `Web.Response.text/1`, take its bytes with no process.
`get_reader/1`, `pipe_to/3`, and `Enum` start the stream process at that time.
`pipe_through/3` of such a body, or of `ReadableStream.from/1` with a list,
starts no process: the process of the transform takes the chunks. Thus the
compression of a small body is fast: see `BENCHMARKS.md`.

## Chunks of bytes

Each stream of bytes gives its chunks as `Uint8Array` values, as the Web
standards specify. This applies to the body of a request or a response, to
`Blob.stream/1`, to the readable side of a socket, of a compression stream, and
of `TextEncoderStream`, and to a default read of a byte stream.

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

Each consumer of bytes accepts a binary, a `Uint8Array`, or an `ArrayBuffer`:
the body of a request, a write to a socket, and a chunk for a compression stream
or for `TextDecoderStream`.

## Read into your own buffer

A byte stream (`type: "bytes"`) also has the BYOB reads ("bring your own
buffer") of the Streams Standard. The caller gives a `Uint8Array` view to
`ReadableStreamBYOBReader.read/3`, and a read gives not more bytes than the view
can hold. The source writes into the view through the
`ReadableStreamBYOBRequest` of `ReadableByteStreamController.byob_request/1`.
`ReadableStreamBYOBRequest.respond/2` takes the number of bytes that the source
wrote, or a binary to copy into the view.

As in the Streams Standard, a BYOB read moves the buffer into the stream: the
buffer that you gave becomes detached, and the result has a new view in a buffer
of the same length. Use `value.buffer` for the next read.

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

## Async iteration and the size of a chunk

A stream also has the async iterator of the Streams Standard, and a queuing
strategy can have its own `size` function. The function runs in the process that
enqueues the chunk:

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

## Text encodings

`TextDecoder` and `TextDecoderStream` decode each encoding that the Encoding
Standard gives to `TextDecoder`: UTF-8, UTF-16LE and UTF-16BE, the single-byte
encodings (for example windows-1252, with the label `latin1`), GBK, gb18030,
Big5, EUC-JP, ISO-2022-JP, Shift_JIS, EUC-KR, and x-user-defined. A character
that two chunks divide is joined. A `TextDecoder` is data: it has a small
process only while a call with `stream: true` keeps its state, until a call with
no `stream` option.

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

## Compression

`CompressionStream` and `DecompressionStream` have the formats `"gzip"`,
`"deflate"`, `"deflate-raw"`, and `"brotli"` of the Compression Standard. The
readable side of a compression stream has the high water mark 0, as the Standard
specifies: a write waits until a reader asks for a chunk. Thus read and write at
the same time, for example with a pipe, and do not await a write before the
read.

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
KiB: approximately 1 ms at the level 3, 8 ms at the level 9, 50 ms at the level
15, and 400 ms at the level 22. Use the levels above 9 only for data that you
compress one time and send many times.
