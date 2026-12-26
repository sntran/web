defmodule Web.Security.DecodingTest do
  # The reproductions of the audit of the content codings of a response
  # body (FB-1, FB-2, FB-3, FB-4) and of the brotli decoder (FB-9, and the
  # stacked windows of L-12 with FB-3).
  #
  # Each test asserts the safe behavior. A malicious server is a `:gen_tcp`
  # listener of the test.
  #
  # The tests measure the memory and the reductions of the VM, thus they do
  # not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  import Bitwise
  import ExUnit.CaptureLog

  alias Web.Test.ScriptedIterator
  alias Web.TestBrotliBomb, as: Bomb
  alias Web.TestBrotliWriter, as: B

  @mib 1_048_576

  # ---------------------------------------------------------------------------
  # A malicious server
  # ---------------------------------------------------------------------------

  # A server that reads one request and sends `response`. The connection
  # stays open: the message `:close` closes it. Returns the URL and the pid
  # of the server.
  defp serve(response) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    server = spawn_link(fn -> accept(listener, response) end)

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listener)
    end)

    {"http://127.0.0.1:#{port}/", server}
  end

  defp accept(listener, response) do
    {:ok, socket} = :gen_tcp.accept(listener)
    :ok = read_request(socket, "")
    :ok = :gen_tcp.send(socket, response)

    receive do
      :close -> :gen_tcp.close(socket)
    end
  end

  defp read_request(socket, data) do
    if String.contains?(data, "\r\n\r\n") do
      :ok
    else
      {:ok, more} = :gen_tcp.recv(socket, 0)
      read_request(socket, data <> more)
    end
  end

  # A response with a body of known length.
  defp response(headers, body) do
    [
      "HTTP/1.1 200 OK\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "content-length: #{byte_size(body)}\r\n\r\n",
      body
    ]
  end

  # The head of a chunked response, and its first chunk. The body does not
  # end: the server keeps the connection open.
  defp open_response(headers, first_chunk) do
    [
      "HTTP/1.1 200 OK\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "transfer-encoding: chunked\r\n\r\n",
      if(first_chunk == "",
        do: [],
        else: [Integer.to_string(byte_size(first_chunk), 16), "\r\n", first_chunk, "\r\n"]
      )
    ]
  end

  # Fetches the URL and reads the body as text. Returns the outcome of the
  # promise that failed first, or the text.
  defp fetch_text(url) do
    case Web.Promise.wait(fetch(url)) do
      {:fulfilled, response} -> Web.Promise.wait(Response.text(response))
      rejected -> rejected
    end
  end

  # Stops the process of a request, and waits for its end. Thus its
  # decoders release their memory before the next test.
  defp stop_request(promise) do
    ref = Process.monitor(promise.pid)
    Process.exit(promise.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
  end

  # ---------------------------------------------------------------------------
  # Measures
  # ---------------------------------------------------------------------------

  # Fetches the URL and reads the first chunk of the body. Returns the
  # outcome of the read, and the reductions of the process of the request:
  # that process decodes the body. The server does not end the body, thus
  # the process stays after the read.
  defp first_chunk_cost(url) do
    promise = fetch(url)

    case Web.Promise.wait(promise) do
      {:fulfilled, response} ->
        reader = ReadableStream.get_reader(response.body)
        outcome = Web.Promise.wait(ReadableStreamDefaultReader.read(reader))

        count =
          case Process.info(promise.pid, :reductions) do
            {:reductions, count} -> count
            nil -> 0
          end

        stop_request(promise)
        {outcome, count}

      rejected ->
        {rejected, 0}
    end
  end

  # ---------------------------------------------------------------------------
  # Data
  # ---------------------------------------------------------------------------

  # A brotli stream (RFC 7932): a meta-block with the bytes `prefix` and
  # no compression, then `count` meta-blocks of 16 MiB of zeros. A
  # meta-block of zeros has approximately 15 bytes.
  defp brotli(prefix, count) do
    size = 1 <<< 24
    {literal, _literals} = B.simple([0], 256)
    {command, commands} = B.simple([399, 391], 704)
    {distance, distances} = B.simple([16, 0], 64)

    raw =
      if prefix == "",
        do: [],
        else: [B.header(false, byte_size(prefix), true), :align, {:bytes, prefix}]

    zeros =
      for block <- 1..count//1 do
        [
          B.header(block == count, size),
          B.one_of_each(literal, command, distance),
          if(block == 1,
            do: [B.symbol(commands, 399), {size - 1 - 2118, 24}, B.symbol(distances, 16), {0, 1}],
            else: [B.symbol(commands, 391), {size - 2118, 24}, B.symbol(distances, 0)]
          )
        ]
      end

    last = if count == 0, do: B.last_empty(), else: []
    B.bytes([B.window(16), raw, zeros, last])
  end

  # A zstd frame (RFC 8878) with the window `1 <<< window_log` and no
  # content size, and `count` blocks of 128 KiB of one repeated byte. Each
  # block has 4 bytes. The frame does not end.
  defp zstd_frame(window_log, count) do
    descriptor = (window_log - 10) <<< 3
    block_header = 131_072 <<< 3 ||| 1 <<< 1
    blocks = :binary.copy(<<block_header::24-little, ?a>>, count)
    <<0xFD2FB528::32-little, 0x00, descriptor, blocks::binary>>
  end

  # A zstd frame with the window `1 <<< window_log` and one raw block that
  # holds `inner`: a layer of zstd around other data.
  defp zstd_wrap(inner, window_log) do
    descriptor = (window_log - 10) <<< 3
    block_header = byte_size(inner) <<< 3 ||| 1
    <<0xFD2FB528::32-little, 0x00, descriptor, block_header::24-little, inner::binary>>
  end

  # ---------------------------------------------------------------------------
  # FB-1: the number of content codings has no limit
  # ---------------------------------------------------------------------------

  describe "FB-1: the number of content codings" do
    test "a response with 2,000 codings does not make the client keep 2,000 decoders" do
      codings = Enum.join(List.duplicate("zstd", 2_000), ", ")
      {url, server} = serve(open_response([{"content-encoding", codings}], ""))

      before = live_memory()
      promise = fetch(url)
      outcome = Web.Promise.wait(promise)
      grown = live_memory() - before
      send(server, :close)
      stop_request(promise)

      # The client can refuse the response, as curl and undici refuse more
      # than five codings. Else the decoders must not take much memory.
      case outcome do
        {:rejected, %Web.TypeError{}} ->
          :ok

        {:fulfilled, _response} ->
          assert grown < 16 * @mib,
                 "The client keeps #{grown} bytes for the decoders of one response head"
      end
    end

    test "the work for stacked codings grows linearly with the number of codings" do
      cost = fn count ->
        body = Enum.reduce(1..count, "hello", fn _level, data -> :zlib.gzip(data) end)
        codings = Enum.join(List.duplicate("gzip", count), ", ")
        {url, server} = serve(open_response([{"content-encoding", codings}], body))
        {outcome, reductions} = first_chunk_cost(url)
        send(server, :close)
        {outcome, reductions}
      end

      {small_outcome, small} = cost.(500)
      {large_outcome, large} = cost.(1_000)

      case {small_outcome, large_outcome} do
        {{:rejected, %Web.TypeError{}}, {:rejected, %Web.TypeError{}}} ->
          :ok

        _decoded ->
          assert {:fulfilled, %{value: _hello}} = large_outcome

          assert large < 2.5 * small,
                 "500 codings cost #{small} reductions, and 1,000 codings cost #{large}"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # FB-2: the earlier codings decode data that a later coding drops
  # ---------------------------------------------------------------------------

  describe "FB-2: data that a later coding drops" do
    test "the client does not decode 64 MiB that the gzip coding drops after its end" do
      cost = fn count ->
        body = brotli(:zlib.gzip("hello"), count)
        {url, server} = serve(open_response([{"content-encoding", "gzip, br"}], body))
        {outcome, reductions} = first_chunk_cost(url)
        send(server, :close)
        {outcome, reductions, byte_size(body)}
      end

      {base_outcome, base, _base_size} = cost.(0)
      {outcome, attack, size} = cost.(4)

      assert {:fulfilled, %{value: hello}} = base_outcome
      assert to_string(hello) == "hello"

      assert match?({:fulfilled, _chunk}, outcome) or
               match?({:rejected, %Web.TypeError{}}, outcome)

      assert attack < 2 * base + 500_000,
             "A body of #{size} bytes costs #{attack} reductions, and the same text " <>
               "with no dropped data costs #{base}"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-2, after the first chunk: the work with no reader
  # ---------------------------------------------------------------------------

  describe "FB-2 after the first chunk: the work with no reader" do
    # The coding br gives 1 GiB of zeros after the gzip member, and the
    # coding gzip drops them. After the first chunk, no reader waits: the
    # decoder waits for a reader after a limited work, and the process
    # comes to rest. Before, the process decoded all the zeros: 6.9 s of
    # the processor for a body of 981 bytes.
    test "the client does not decode 1 GiB that the gzip coding drops while no reader waits" do
      cost = fn count ->
        body = brotli(:zlib.gzip("hello"), count)
        {url, server} = serve(open_response([{"content-encoding", "gzip, br"}], body))
        promise = fetch(url)
        {:fulfilled, response} = Web.Promise.wait(promise)
        reader = ReadableStream.get_reader(response.body)
        outcome = Web.Promise.wait(ReadableStreamDefaultReader.read(reader))

        ScriptedIterator.settle([promise.pid])
        {:reductions, reductions} = Process.info(promise.pid, :reductions)
        stop_request(promise)
        send(server, :close)
        {outcome, reductions, byte_size(body)}
      end

      {base_outcome, base, _base_size} = cost.(0)
      {outcome, attack, size} = cost.(64)

      for outcome <- [base_outcome, outcome] do
        assert {:fulfilled, %{value: hello}} = outcome
        assert to_string(hello) == "hello"
      end

      assert attack < 2 * base + 500_000,
             "A body of #{size} bytes costs #{attack} reductions, and the same text " <>
               "with no dropped data costs #{base}"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-3: the window of zstd has the limit of zstd, not of RFC 9659
  # ---------------------------------------------------------------------------

  describe "FB-3: the window of zstd" do
    test "a zstd response does not make the client keep a window of 128 MiB" do
      frame = zstd_frame(27, 16)
      {url, server} = serve(open_response([{"content-encoding", "zstd"}], frame))

      before = live_memory()
      promise = fetch(url)
      {:fulfilled, response} = Web.Promise.wait(promise)
      reader = ReadableStream.get_reader(response.body)
      outcome = Web.Promise.wait(ReadableStreamDefaultReader.read(reader))
      grown = live_memory() - before
      send(server, :close)
      stop_request(promise)

      # RFC 9659 gives zstd in HTTP a window of 8 MB at most. A client can
      # refuse a larger window, as the browsers do.
      case outcome do
        {:rejected, %Web.TypeError{}} ->
          :ok

        {:fulfilled, %{value: _chunk}} ->
          assert grown < 32 * @mib,
                 "A frame of #{byte_size(frame)} bytes makes the client keep #{grown} bytes"
      end
    end

    test "8 zstd codings with a body of 133 bytes do not make the client keep 512 MiB" do
      body = Enum.reduce(2..8, zstd_frame(27, 16), fn _layer, inner -> zstd_wrap(inner, 27) end)
      codings = Enum.join(List.duplicate("zstd", 8), ", ")
      {url, server} = serve(open_response([{"content-encoding", codings}], body))

      before = live_memory()
      promise = fetch(url)
      outcome = Web.Promise.wait(promise)
      grown = live_memory() - before
      send(server, :close)
      stop_request(promise)

      case outcome do
        {:rejected, %Web.TypeError{}} ->
          :ok

        {:fulfilled, _response} ->
          assert grown < 64 * @mib,
                 "A body of #{byte_size(body)} bytes makes the client keep #{grown} bytes"
      end
    end
  end

  # The audit finding L-12: each brotli stream has a window of 16 MiB, and
  # each stream but the last gives 24 MiB, thus each decoder but the last
  # fills its window. The last stream gives "hello", and no stream ends: a
  # later coding that ends drops the earlier codings.
  describe "FB-3: the windows of stacked br codings" do
    test "5 br codings with a body of 184 bytes do not make the client keep 4 windows" do
      body = Bomb.stack(List.duplicate(24, 5), "hello", fill: true, end: false)
      codings = Enum.join(List.duplicate("br", 5), ", ")
      {url, server} = serve(open_response([{"content-encoding", codings}], body))

      before = live_memory()
      promise = fetch(url)
      {:fulfilled, response} = Web.Promise.wait(promise)
      reader = ReadableStream.get_reader(response.body)
      outcome = Web.Promise.wait(ReadableStreamDefaultReader.read(reader))

      # A decoder copies its window to a new binary, and gives copies of
      # its output: the old binaries stay until the next garbage collection
      # of the process. The test measures the binaries that the processes
      # keep, thus a garbage collection of each process comes first. The
      # garbage of other processes then does not count.
      grown = live_memory() - before
      send(server, :close)
      stop_request(promise)

      # The setting `:max_brotli_windows` (32 MiB by default) limits the
      # sum of the windows: the decoder keeps 1.25 times that sum at most.
      assert match?({:rejected, %Web.TypeError{}}, outcome) or
               match?({:fulfilled, %{value: _chunk}}, outcome)

      assert grown < 48 * @mib,
             "A body of #{byte_size(body)} bytes makes the client keep #{grown} bytes"
    end
  end

  # The memory of the node after a garbage collection of each process.
  defp live_memory do
    Enum.each(Process.list(), &:erlang.garbage_collect/1)
    :erlang.memory(:total)
  end

  # ---------------------------------------------------------------------------
  # FB-4: a read of all the bytes has no limit after the content decoding
  # ---------------------------------------------------------------------------

  describe "FB-4: the size of a decoded body" do
    # The limit is a setting with no limit by default: the test sets it to
    # the limit of a WebSocket message (64 MiB).
    setup do
      previous = Application.fetch_env(:web, :max_body_size)
      Application.put_env(:web, :max_body_size, 64 * @mib)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:web, :max_body_size, value)
          :error -> Application.delete_env(:web, :max_body_size)
        end
      end)
    end

    test "text/1 of a body of 75 bytes does not give 80 MiB of text" do
      body = brotli("", 5)
      {url, server} = serve(response([{"content-encoding", "br"}], body))

      outcome = fetch_text(url)
      send(server, :close)

      # The library has the limit `web_socket_max_message_size` (64 MiB)
      # for a decompressed WebSocket message. A body has no such limit.
      case outcome do
        {:fulfilled, text} ->
          flunk("A body of #{byte_size(body)} bytes gave #{byte_size(text)} bytes of text")

        {:rejected, reason} ->
          assert %Web.TypeError{} = reason
      end
    end
  end

  # ---------------------------------------------------------------------------
  # FB-9: the brotli decoder raises KeyError
  # ---------------------------------------------------------------------------

  describe "FB-9: the brotli decoder" do
    # A meta-block with one block type for each category, and 2^24 + 7
    # commands. Each command copies a word of the dictionary that the
    # transform "omit the first 4 bytes" makes empty. Thus the meta-block
    # gives no byte, and its block count of commands gets to zero.
    @tag timeout: 60_000
    test "a stream of 2^24 empty commands errors the stream with TypeError" do
      {code, {extra, bits}} = B.distance((34 <<< 10) + 1)
      {literal, _literals} = B.simple([0], 256)
      {command, _commands} = B.simple([130], 704)
      {distance, _distances} = B.simple([code], 64)

      fields = [
        B.window(16),
        B.header(false, 1 <<< 24),
        B.one_of_each(literal, command, distance)
      ]

      # The 3 commands after the 78 bits of the header end at a byte
      # boundary. Then each 7 bytes have 4 commands.
      head = B.bytes([fields, List.duplicate({extra, bits}, 3)])
      input = head <> :binary.copy(B.bytes(List.duplicate({extra, bits}, 4)), 4_194_305)

      stream = DecompressionStream.new("brotli")
      writer = WritableStream.get_writer(stream.writable)
      write = WritableStreamDefaultWriter.write(writer, input)
      reader = ReadableStream.get_reader(stream.readable)

      # The write rejects with the error of the stream: the wait handles
      # that rejection.
      {outcome, _log} =
        with_log(fn ->
          outcome = Web.Promise.wait(ReadableStreamDefaultReader.read(reader))
          _write = Web.Promise.wait(write)
          outcome
        end)

      assert match?({:rejected, %Web.TypeError{}}, outcome),
             "The read gives #{inspect(outcome, limit: 5, printable_limit: 80)}"
    end
  end
end
