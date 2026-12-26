defmodule Web.FetchContentEncodingTest do
  # `fetch` decodes the content codings of a response body, as the Fetch
  # Standard specifies. The server is Bandit. A test measures the memory of
  # the VM, thus the tests do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  import Bitwise

  alias Web.Internal.Brotli.Encoder, as: Brotli
  alias Web.Internal.ContentDecoder
  alias Web.Test.BanditServer
  alias Web.Test.ScriptedIterator
  alias Web.TestBrotliBomb, as: Bomb
  alias Web.TestBrotliWriter, as: B

  @table __MODULE__

  defmodule Server do
    @moduledoc false
    use Plug.Builder

    plug(:respond)

    # Gives the headers of the request.
    def respond(%{request_path: "/headers"} = conn, _options) do
      send_resp(conn, 200, JSON.encode!(Map.new(conn.req_headers)))
    end

    # Gives a response that the test stored in the table: its status, its
    # headers, and its chunks. A chunk can be `{:sleep, ms}`.
    def respond(%{request_path: "/body/" <> id} = conn, _options) do
      [{_id, response}] = :ets.lookup(Web.FetchContentEncodingTest, id)
      conn = Enum.reduce(response.headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)

      case response.chunks do
        {:full, body} ->
          send_resp(conn, response.status, body)

        chunks ->
          conn = send_chunked(conn, response.status)

          Enum.reduce(chunks, conn, fn
            # The pause is a part of the scenario: a slow server.
            {:sleep, ms}, conn ->
              Process.sleep(ms)
              conn

            chunk, conn ->
              {:ok, conn} = chunk(conn, chunk)
              conn
          end)
      end
    end
  end

  setup_all do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])

    {:ok, server} =
      BanditServer.start_link(plug: Server, scheme: :http, port: 0, startup_log: false)

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{base: "http://localhost:#{port}"}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp encode("gzip", data), do: :zlib.gzip(data)
  defp encode("x-gzip", data), do: :zlib.gzip(data)
  defp encode("deflate", data), do: :zlib.compress(data)
  defp encode("raw deflate", data), do: :zlib.zip(data)
  defp encode("br", data), do: brotli(data)
  defp encode("zstd", data), do: Web.TestZstd.compress(data)
  defp encode("deflate, gzip", data), do: data |> :zlib.compress() |> :zlib.gzip()
  defp encode("gzip, br", data), do: data |> :zlib.gzip() |> brotli()

  defp brotli(data) do
    {first, encoder} = Brotli.push(Brotli.new(), data)
    first <> Brotli.finish(encoder)
  end

  # A brotli stream of `count` meta-blocks of 16 MiB of zeros. The first
  # command inserts a zero and copies at the distance 1, and the others copy
  # at the last distance.
  defp brotli_zeros(count) do
    size = 1 <<< 24
    {literal, _literals} = B.simple([0], 256)
    {command, commands} = B.simple([399, 391], 704)
    {distance, distances} = B.simple([16, 0], 64)

    blocks =
      for block <- 1..count do
        first? = block == 1

        [
          B.header(block == count, size),
          B.one_of_each(literal, command, distance),
          if(first?,
            do: [B.symbol(commands, 399), {size - 1 - 2118, 24}, B.symbol(distances, 16), {0, 1}],
            else: [B.symbol(commands, 391), {size - 2118, 24}, B.symbol(distances, 0)]
          )
        ]
      end

    B.bytes([B.window(16), blocks])
  end

  # A brotli stream: a meta-block with `prefix` and no compression, then
  # `count` meta-blocks of 16 MiB of zeros. With the codings `gzip, br`
  # and a gzip member as the prefix, the coding gzip drops the zeros.
  defp brotli_after(prefix, count) do
    size = 1 <<< 24
    {literal, _literals} = B.simple([0], 256)
    {command, commands} = B.simple([399, 391], 704)
    {distance, distances} = B.simple([16, 0], 64)

    zeros =
      for block <- 1..count do
        [
          B.header(block == count, size),
          B.one_of_each(literal, command, distance),
          if(block == 1,
            do: [B.symbol(commands, 399), {size - 1 - 2118, 24}, B.symbol(distances, 16), {0, 1}],
            else: [B.symbol(commands, 391), {size - 2118, 24}, B.symbol(distances, 0)]
          )
        ]
      end

    B.bytes([
      B.window(16),
      [B.header(false, byte_size(prefix), true), :align, {:bytes, prefix}],
      zeros
    ])
  end

  # A server of one request: it sends the response, and then tells the
  # test when the client closes the connection.
  # A body with the codings `br, br`. The second stream gives "first",
  # skips a metadata block of 16 MiB, and gives "second". The first stream
  # gives the 16 MiB of the skip from a meta-block of zeros of a few bytes.
  defp skip_body do
    size = 1 <<< 24

    head =
      B.bytes([
        [B.window(16), B.header(false, 5, true), :align, {:bytes, "first"}],
        [{0, 1}, {3, 2}, {0, 1}, {3, 2}, {size - 1, 24}, :align]
      ])

    tail = B.bytes([B.header(false, 6, true), :align, {:bytes, "second"}, B.last_empty()])
    {literal, _literals} = B.simple([0], 256)
    {command, commands} = B.simple([399], 704)
    {distance, distances} = B.simple([16], 64)

    B.bytes([
      [B.window(16), B.header(false, byte_size(head), true), :align, {:bytes, head}],
      [B.header(false, size), B.one_of_each(literal, command, distance)],
      [B.symbol(commands, 399), {size - 1 - 2118, 24}, B.symbol(distances, 16), {0, 1}],
      [B.header(false, byte_size(tail), true), :align, {:bytes, tail}, B.last_empty()]
    ])
  end

  defp serve_once(headers, body) do
    test = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    head = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)

    response = [
      "HTTP/1.1 200 OK\r\n",
      head,
      "content-length: #{byte_size(body)}\r\n\r\n",
      body
    ]

    server =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(socket, 0)
        :ok = :gen_tcp.send(socket, response)
        send(test, {:server, :gen_tcp.recv(socket, 0, 10_000)})
      end)

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listener)
    end)

    "http://127.0.0.1:#{port}/"
  end

  defp set_env(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:web, key, value)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  defp header("raw deflate"), do: "deflate"
  defp header(coding), do: coding

  # Stores a response, and returns its URL.
  defp serve(base, response) do
    id = Integer.to_string(System.unique_integer([:positive]))
    response = Map.merge(%{status: 200, headers: []}, response)
    :ets.insert(@table, {id, response})
    base <> "/body/" <> id
  end

  defp encoded_url(base, coding, data, chunks \\ nil) do
    encoded = encode(coding, data)

    serve(base, %{
      headers: [{"content-encoding", header(coding)}],
      chunks: chunks || {:full, encoded}
    })
  end

  defp text(url, init \\ []), do: await(Response.text(await(fetch(url, init))))

  defp split(binary, sizes) do
    {chunks, rest} =
      Enum.reduce(sizes, {[], binary}, fn size, {chunks, rest} ->
        size = min(size, byte_size(rest))
        <<chunk::binary-size(^size), rest::binary>> = rest
        {[chunk | chunks], rest}
      end)

    Enum.reverse([rest | chunks])
  end

  # ---------------------------------------------------------------------------
  # Decoding
  # ---------------------------------------------------------------------------

  describe "a response with a content coding" do
    test "has the decoded body, and its headers with no change", %{base: base} do
      data = :crypto.strong_rand_bytes(10_000) <> :binary.copy("text ", 10_000)

      for coding <- [
            "gzip",
            "x-gzip",
            "deflate",
            "raw deflate",
            "br",
            "zstd",
            "deflate, gzip",
            "gzip, br"
          ] do
        encoded = encode(coding, data)
        response = await(fetch(encoded_url(base, coding, data)))

        assert Headers.get(response.headers, "content-encoding") == header(coding)
        assert Headers.get(response.headers, "content-length") == "#{byte_size(encoded)}"
        assert await(Response.array_buffer(response)) |> ArrayBuffer.data() == data, coding
      end
    end

    test "with a coding that the library does not know has the body with no change", %{
      base: base
    } do
      url =
        serve(base, %{headers: [{"content-encoding", "compress"}], chunks: {:full, "raw bytes"}})

      assert text(url) == "raw bytes"
    end

    test "arrives in chunks that end at each place", %{base: base} do
      data = "a body in small chunks " <> :binary.copy("z", 500)
      encoded = encode("gzip", data)

      for position <- [1, 2, 9, 10, div(byte_size(encoded), 2), byte_size(encoded) - 1] do
        <<first::binary-size(^position), second::binary>> = encoded
        url = encoded_url(base, "gzip", data, [first, {:sleep, 5}, second])
        assert text(url) == data
      end
    end

    test "that is not valid gives a TypeError to the reader", %{base: base} do
      url = serve(base, %{headers: [{"content-encoding", "gzip"}], chunks: {:full, "not gzip"}})

      assert %TypeError{message: "The response body cannot be decoded.", cause: cause} =
               catch_exit(text(url))

      assert %ContentDecoder.Error{message: "The gzip data is not valid."} = cause
    end

    test "that is cut gives a TypeError to the reader", %{base: base} do
      encoded = encode("zstd", :crypto.strong_rand_bytes(4_000))
      cut = binary_part(encoded, 0, byte_size(encoded) - 4)
      url = serve(base, %{headers: [{"content-encoding", "zstd"}], chunks: {:full, cut}})

      assert %TypeError{message: "The response body cannot be decoded.", cause: cause} =
               catch_exit(text(url))

      assert cause.message == "The zstd data is not complete."
    end

    test "with the coding br that is not valid or is cut gives a TypeError", %{base: base} do
      url = serve(base, %{headers: [{"content-encoding", "br"}], chunks: {:full, <<0x11>>}})
      assert %TypeError{cause: cause} = catch_exit(text(url))
      assert cause.message == "The br data is not valid."

      encoded = encode("br", :crypto.strong_rand_bytes(4_000))
      cut = binary_part(encoded, 0, byte_size(encoded) - 4)
      url = serve(base, %{headers: [{"content-encoding", "br"}], chunks: {:full, cut}})
      assert %TypeError{cause: cause} = catch_exit(text(url))
      assert cause.message == "The br data is not complete."
    end

    test "with no body is not decoded", %{base: base} do
      url = encoded_url(base, "gzip", "data")
      assert %Response{status: 200, body: nil} = await(fetch(url, method: "HEAD"))

      url = serve(base, %{status: 204, headers: [{"content-encoding", "gzip"}], chunks: []})
      assert %Response{status: 204, body: nil} = await(fetch(url))
    end

    test "of a large body is read with flat memory", %{base: base} do
      # 256 MiB of zeros are 260 KB with gzip.
      encoded = encode("gzip", :binary.copy(<<0>>, 256 * 1_048_576))

      url =
        serve(base, %{
          headers: [{"content-encoding", "gzip"}],
          chunks: split(encoded, List.duplicate(16_384, 16))
        })

      :erlang.garbage_collect()
      start = :erlang.memory(:binary)

      {bytes, peak} =
        Enum.reduce(await(fetch(url)).body, {0, 0}, fn chunk, {bytes, peak} ->
          {bytes + chunk.byte_length, max(peak, :erlang.memory(:binary))}
        end)

      assert bytes == 256 * 1_048_576
      assert peak - start < 64 * 1_048_576
    end

    test "of a large body with the coding br is read with flat memory", %{base: base} do
      # 256 MiB of zeros in 16 meta-blocks of 16 MiB: each meta-block has one
      # copy at the distance 1.
      url =
        serve(base, %{
          headers: [{"content-encoding", "br"}],
          chunks: {:full, brotli_zeros(16)}
        })

      :erlang.garbage_collect()
      start = :erlang.memory(:binary)

      {bytes, peak} =
        Enum.reduce(await(fetch(url)).body, {0, 0}, fn chunk, {bytes, peak} ->
          {bytes + chunk.byte_length, max(peak, :erlang.memory(:binary))}
        end)

      assert bytes == 256 * 1_048_576
      assert peak - start < 64 * 1_048_576
    end
  end

  # ---------------------------------------------------------------------------
  # The limits of the decoder
  # ---------------------------------------------------------------------------

  describe "the setting max_content_codings" do
    test "is 5 by default: a response with 6 codings is a network error", %{base: base} do
      data = "five codings"
      five = Enum.reduce(1..5, data, fn _level, data -> :zlib.gzip(data) end)
      codings = fn count -> Enum.join(List.duplicate("gzip", count), ", ") end

      url = serve(base, %{headers: [{"content-encoding", codings.(5)}], chunks: {:full, five}})
      assert text(url) == data

      url =
        serve(base, %{
          headers: [{"content-encoding", codings.(6)}],
          chunks: {:full, :zlib.gzip(five)}
        })

      assert %TypeError{message: message, cause: :too_many_content_codings} =
               catch_exit(await(fetch(url)))

      assert message ==
               "fetch failed: the response has more content codings than the setting " <>
                 "max_content_codings"

      # A response with no body has no decoder.
      assert %Response{status: 200, body: nil} = await(fetch(url, method: "HEAD"))
    end

    test "changes the limit, and a value that is not valid rejects the request", %{base: base} do
      set_env(:max_content_codings, 6)
      six = Enum.reduce(1..6, "six", fn _level, data -> :zlib.gzip(data) end)
      header = Enum.join(List.duplicate("gzip", 6), ", ")
      url = serve(base, %{headers: [{"content-encoding", header}], chunks: {:full, six}})
      assert text(url) == "six"

      for value <- [0, :infinity, "5"] do
        Application.put_env(:web, :max_content_codings, value)
        error = catch_exit(await(fetch(base <> "/headers")))
        assert %TypeError{cause: %ArgumentError{message: message}} = error
        assert message =~ "The setting :max_content_codings of :web must be a positive integer"
      end
    end
  end

  # The first byte of each brotli stream gives the size of its window: 16
  # MiB at most (WBITS 24).
  describe "the setting max_brotli_windows" do
    test "is 32 MiB by default: two br codings with the largest window, not three",
         %{base: base} do
      assert Web.Application.max_brotli_windows() == 33_554_432
      two = Bomb.stack([24, 24], "two")
      url = serve(base, %{headers: [{"content-encoding", "br, br"}], chunks: {:full, two}})
      assert text(url) == "two"

      three = Bomb.stack([24, 24, 10], "three")
      url = serve(base, %{headers: [{"content-encoding", "br, br, br"}], chunks: {:full, three}})
      error = catch_exit(text(url))

      assert %TypeError{
               message: "The response body cannot be decoded.",
               cause: %ContentDecoder.Error{reason: {:max_brotli_windows, 33_554_432}} = cause
             } = error

      assert cause.message ==
               "The windows of the br codings are larger than the setting " <>
                 "max_brotli_windows (33554432 bytes)."
    end

    test "changes the limit, and a value that is not valid rejects the request", %{base: base} do
      five = Bomb.stack(List.duplicate(24, 5), "five")
      header = Enum.join(List.duplicate("br", 5), ", ")
      url = serve(base, %{headers: [{"content-encoding", header}], chunks: {:full, five}})
      set_env(:max_brotli_windows, :infinity)
      assert text(url) == "five"

      Application.put_env(:web, :max_brotli_windows, 1_008)

      small =
        serve(base, %{
          headers: [{"content-encoding", "br"}],
          chunks: {:full, Bomb.stack([10], "a")}
        })

      assert text(small) == "a"
      assert %TypeError{cause: %ContentDecoder.Error{}} = catch_exit(text(url))

      for value <- [0, -1, 1.5, "1"] do
        Application.put_env(:web, :max_brotli_windows, value)
        error = catch_exit(await(fetch(small)))
        assert %TypeError{cause: %ArgumentError{message: message}} = error

        assert message =~
                 "The setting :max_brotli_windows of :web must be a positive integer or :infinity"
      end
    end
  end

  describe "a zstd response" do
    test "with a window larger than 8 MiB gives a TypeError to the reader", %{base: base} do
      # RFC 9659: the window of zstd in HTTP is 8 MB at most. The frame has
      # a window of 16 MiB, and one raw block.
      frame = <<0xFD2FB528::32-little, 0x00, 14 <<< 3, 5 <<< 3 ||| 1::24-little, "hello">>
      url = serve(base, %{headers: [{"content-encoding", "zstd"}], chunks: {:full, frame}})

      assert %TypeError{cause: %ContentDecoder.Error{message: "The zstd data is not valid."}} =
               catch_exit(text(url))
    end
  end

  # The body has the codings `gzip, br`: the coding br gives 1 GiB of zeros
  # after a gzip member, and the coding gzip drops them. The decode takes
  # some seconds, and gives no output after the member.
  describe "a body whose decode takes long" do
    test "an abort stops the decode at once", %{base: base} do
      url =
        serve(base, %{
          headers: [{"content-encoding", "gzip, br"}],
          chunks: {:full, brotli_after(:zlib.gzip("hello"), 64)}
        })

      controller = AbortController.new()
      promise = fetch(url, signal: controller.signal)
      response = await(promise)
      reader = ReadableStream.get_reader(response.body)
      assert %{value: hello} = await(ReadableStreamDefaultReader.read(reader))
      assert to_string(hello) == "hello"

      ref = Process.monitor(promise.pid)
      AbortController.abort(controller)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000

      assert {:rejected, %DOMException{name: "AbortError"}} =
               Promise.wait(ReadableStreamDefaultReader.read(reader))
    end

    # Each meta-block of `Web.TestBrotliBomb` gives one byte, but needs
    # approximately 50,000 steps of the decoder. Before the budget of
    # steps, the first pull did the work of all the meta-blocks of the
    # body: the promise of the fetch and the abort waited for its end. A
    # body of 265 KB took 48 s.
    test "an abort stops the decode of brotli meta-blocks with large headers", %{base: base} do
      body = Bomb.stream(Bomb.count_for(1_000_000))
      url = serve(base, %{headers: [{"content-encoding", "br"}], chunks: {:full, body}})
      controller = AbortController.new()

      start = System.monotonic_time(:millisecond)
      promise = fetch(url, signal: controller.signal)
      response = await(promise)
      reader = ReadableStream.get_reader(response.body)
      assert %{value: chunk} = await(ReadableStreamDefaultReader.read(reader))
      read = System.monotonic_time(:millisecond)
      assert chunk |> to_string() |> String.trim_leading("A") == ""

      ref = Process.monitor(promise.pid)
      AbortController.abort(controller)
      aborted = System.monotonic_time(:millisecond)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
      stopped = System.monotonic_time(:millisecond)

      assert {:rejected, %DOMException{name: "AbortError"}} =
               Promise.wait(ReadableStreamDefaultReader.read(reader))

      # The decode of all the body takes more than 10 s.
      assert read - start < 2_000
      assert stopped - aborted < 2_000
    end

    # The skip of `skip_body/0` gives no output: with no reader, the decoder
    # waits for a reader after 4 budgets of work (1 MiB of the skip). The
    # next read continues the work.
    test "with no reader, the decoder waits for a read after a limited work", %{base: base} do
      body = skip_body()
      url = serve(base, %{headers: [{"content-encoding", "br, br"}], chunks: {:full, body}})
      promise = fetch(url)
      response = await(promise)
      reader = ReadableStream.get_reader(response.body)
      assert %{value: first} = await(ReadableStreamDefaultReader.read(reader))
      assert to_string(first) == "first"

      # No reader waits: the process comes to rest, and its decoder waits.
      ScriptedIterator.settle([promise.pid])
      {:dictionary, dictionary} = Process.info(promise.pid, :dictionary)
      assert {{Web.Dispatcher.HTTP.Exchange, :waits}, true} in dictionary

      assert %{value: second} = await(ReadableStreamDefaultReader.read(reader))
      assert to_string(second) == "second"
      assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))
    end

    # A read of all the bytes waits for each piece: the decoder does not
    # wait.
    test "text/1 gets the text after the work with no output", %{base: base} do
      url =
        serve(base, %{headers: [{"content-encoding", "br, br"}], chunks: {:full, skip_body()}})

      assert text(url) == "firstsecond"
    end

    test "the promise of the fetch fulfils while the decoder works", %{base: base} do
      url =
        serve(base, %{
          headers: [{"content-encoding", "gzip, br"}],
          chunks: {:full, brotli_after(:zlib.gzip(""), 64)}
        })

      promise = fetch(url)
      ref = Promise.__subscribe__(promise)
      assert_receive {:web_promise, ^ref, {:fulfilled, response}}, 2_000

      down = Process.monitor(promise.pid)
      assert await(ReadableStream.cancel(response.body)) == :ok
      assert_receive {:DOWN, ^down, :process, _pid, _reason}, 2_000
    end

    test "the time limit of a body that no process reads ends while the decoder works" do
      set_env(:unread_body_timeout, 100)
      url = serve_once([{"content-encoding", "gzip, br"}], brotli_after(:zlib.gzip(""), 64))

      response = await(fetch(url))
      assert_receive {:server, {:error, :closed}}, 2_000
      assert %TypeError{} = catch_exit(await(Response.text(response)))
    end

    test "on a shared HTTP/2 connection gives the body", %{base: base} do
      use_http2()

      url =
        serve(base, %{
          headers: [{"content-encoding", "gzip, br"}],
          chunks: {:full, brotli_after(:zlib.gzip("hello"), 4)}
        })

      response = await(fetch(url))
      assert Headers.get(response.headers, "content-encoding") == "gzip, br"
      assert await(Response.text(response)) == "hello"
    end
  end

  # Sets the protocols to HTTP/2, and starts the pools again.
  defp use_http2 do
    restart = fn ->
      :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
      {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
    end

    # The functions for the end of a test run in the opposite sequence: the
    # pools start again after the setting is restored.
    on_exit(restart)
    set_env(:http_protocols, [:http2])
    restart.()
  end

  # ---------------------------------------------------------------------------
  # The setting `:max_body_size`
  # ---------------------------------------------------------------------------

  @reads [
    {:text, &Response.text/1},
    {:json, &Response.json/1},
    {:array_buffer, &Response.array_buffer/1},
    {:bytes, &Response.bytes/1},
    {:blob, &Response.blob/1},
    {:form_data, &Response.form_data/1}
  ]

  describe "the setting max_body_size" do
    test "is :infinity by default: a read of all the bytes has no limit", %{base: base} do
      assert Web.Application.max_body_size() == :infinity
      size = 65 * 1_048_576
      url = encoded_url(base, "gzip", :binary.copy("0", size))

      assert await(Response.array_buffer(await(fetch(url)))).byte_length == size
    end

    test "a read of all the bytes of a larger body rejects", %{base: base} do
      set_env(:max_body_size, 1_048_576)
      data = :binary.copy("0", 1_048_577)

      for {name, read} <- @reads, coding <- ["gzip", "br"] do
        url =
          serve(base, %{
            headers: [
              {"content-encoding", coding},
              {"content-type", "application/x-www-form-urlencoded"}
            ],
            chunks: split(encode(coding, data), List.duplicate(512, 8))
          })

        assert %TypeError{message: message, cause: {:max_body_size, 1_048_576}} =
                 catch_exit(await(read.(await(fetch(url))))),
               "#{name} #{coding}"

        assert message == "The body is larger than the setting max_body_size (1048576 bytes)."
      end
    end

    test "a read of a larger body closes the connection, and the decoder stops" do
      set_env(:max_body_size, 1_048_576)
      # 1 GiB of zeros: the decode stops at the limit.
      url = serve_once([{"content-encoding", "br"}], brotli_after("0", 64))

      assert %TypeError{cause: {:max_body_size, 1_048_576}} =
               catch_exit(await(Response.text(await(fetch(url)))))

      assert_receive {:server, {:error, :closed}}, 2_000
    end

    test "a body of the size of the limit is read", %{base: base} do
      set_env(:max_body_size, 1_048_576)
      # A JSON string of 1 MiB.
      data = ~s("#{:binary.copy("0", 1_048_574)}")

      for {name, read} <- @reads, name != :form_data do
        url = encoded_url(base, "br", data)
        assert {:fulfilled, _value} = Promise.wait(read.(await(fetch(url)))), "#{name}"
      end

      # A small body is in the response before the read.
      set_env(:max_body_size, 4)
      assert text(encoded_url(base, "gzip", "four")) == "four"
      assert %TypeError{} = catch_exit(text(encoded_url(base, "gzip", "five!")))
    end

    test "a multipart body counts all the bytes that the parser takes", %{base: base} do
      field = :binary.copy("x", 1_048_576)
      body = ~s(--b\r\ncontent-disposition: form-data; name="a"\r\n\r\n#{field}\r\n--b--\r\n)

      url =
        serve(base, %{
          headers: [
            {"content-encoding", "gzip"},
            {"content-type", "multipart/form-data; boundary=b"}
          ],
          chunks: {:full, :zlib.gzip(body)}
        })

      set_env(:max_body_size, 2 * 1_048_576)
      form = await(Response.form_data(await(fetch(url))))
      assert FormData.get(form, "a") == field

      set_env(:max_body_size, 1_048_576)

      assert %TypeError{cause: {:max_body_size, 1_048_576}} =
               catch_exit(await(Response.form_data(await(fetch(url)))))
    end

    test "a stream read has no limit", %{base: base} do
      set_env(:max_body_size, 1_048_576)
      size = 4 * 1_048_576
      url = encoded_url(base, "gzip", :binary.copy("0", size))

      bytes = Enum.reduce(await(fetch(url)).body, 0, &(&1.byte_length + &2))
      assert bytes == size
    end

    test "limits the body of Response.new/2, and cancels its stream" do
      set_env(:max_body_size, 10)
      test = self()

      stream =
        ReadableStream.new(%{
          pull: fn controller ->
            ReadableStreamDefaultController.enqueue(controller, "123456")
          end,
          cancel: fn reason -> send(test, {:cancel, reason}) end
        })

      assert %TypeError{cause: {:max_body_size, 10}} =
               catch_exit(await(Response.text(Response.new(stream))))

      assert_receive {:cancel, %TypeError{cause: {:max_body_size, 10}}}, 2_000

      assert %TypeError{} = catch_exit(await(Response.text(Response.new("eleven byte"))))
      assert await(Response.text(Response.new("ten bytes!"))) == "ten bytes!"

      # The body of a struct can be bytes, or nothing.
      form = Response.new(nil, headers: [{"content-type", "multipart/form-data; boundary=b"}])

      assert %TypeError{cause: {:max_body_size, 10}} =
               catch_exit(await(Response.form_data(%{form | body: "eleven byte"})))

      refute match?(
               {:rejected, %TypeError{cause: {:max_body_size, _limit}}},
               Promise.wait(Response.form_data(form))
             )

      # A chunk that is not bytes does not count: the parser refuses it.
      form = %{form | body: ReadableStream.from([123])}

      assert {:rejected, %TypeError{cause: cause}} = Promise.wait(Response.form_data(form))
      assert cause != {:max_body_size, 10}
    end

    test "a value that is not valid raises ArgumentError" do
      for value <- [0, -1, "10", nil] do
        set_env(:max_body_size, value)

        assert_raise ArgumentError, ~r/The setting :max_body_size of :web must be/, fn ->
          Response.text(Response.new("body"))
        end
      end
    end
  end

  property "a read of all the bytes gives the body to the limit, and rejects a larger body", %{
    base: base
  } do
    check all(
            size <- integer(0..300_000),
            limit <- integer(1..300_000),
            coding <- member_of(["gzip", "br", "zstd"]),
            sizes <- list_of(integer(1..4_096), max_length: 4),
            max_runs: 25
          ) do
      set_env(:max_body_size, limit)
      data = :binary.copy("z", size)
      url = encoded_url(base, coding, data, split(encode(coding, data), sizes))

      case Promise.wait(Response.text(await(fetch(url)))) do
        {:fulfilled, text} -> assert size <= limit and text == data
        {:rejected, %TypeError{cause: {:max_body_size, ^limit}}} -> assert size > limit
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The request header
  # ---------------------------------------------------------------------------

  describe "the header accept-encoding of the request" do
    defp request_header(base, init) do
      await(Response.json(await(fetch(base <> "/headers", init))))["accept-encoding"]
    end

    test "has the codings that the library decodes", %{base: base} do
      assert request_header(base, []) == "gzip, deflate, br, zstd"
    end

    test "keeps the value of the caller", %{base: base} do
      assert request_header(base, headers: %{"accept-encoding" => "identity"}) == "identity"
    end

    test "is identity for a request of a range", %{base: base} do
      assert request_header(base, headers: %{"range" => "bytes=0-10"}) == "identity"
    end

    test "has no br with the setting brotli: :not_requested", %{base: base} do
      with_brotli(:not_requested, fn ->
        assert request_header(base, []) == "gzip, deflate, zstd"
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # The setting `:brotli`
  # ---------------------------------------------------------------------------

  defp with_brotli(setting, fun) do
    previous = Application.fetch_env(:web, :brotli)
    Application.put_env(:web, :brotli, setting)

    try do
      fun.()
    after
      case previous do
        {:ok, value} -> Application.put_env(:web, :brotli, value)
        :error -> Application.delete_env(:web, :brotli)
      end
    end
  end

  describe "the setting brotli" do
    test ":native decodes br with the decoder of the Hex package brotli", %{base: base} do
      Web.TestFakeBrotliNif.install()
      on_exit(&Web.TestFakeBrotliNif.remove/0)
      data = :binary.copy("native ", 30_000)

      with_brotli(:native, fn ->
        assert text(encoded_url(base, "br", data, split(encode("br", data), [7, 100]))) == data
        assert Web.TestFakeBrotliNif.created() == 1
      end)
    end

    test ":not_requested decodes a br body in Elixir all the same", %{base: base} do
      with_brotli(:not_requested, fn ->
        assert text(encoded_url(base, "br", "data")) == "data"
      end)
    end

    test "a value that is not known rejects the request", %{base: base} do
      with_brotli(:fast, fn ->
        error = catch_exit(await(fetch(base <> "/headers")))
        assert %TypeError{cause: %ArgumentError{message: message}} = error
        assert message =~ "The setting :brotli of :web must be"
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  property "a compressed body in chunks of each size gives the input", %{base: base} do
    check all(
            data <- binary(max_length: 50_000),
            coding <- member_of(["gzip", "deflate", "raw deflate", "br", "zstd", "deflate, gzip"]),
            sizes <- list_of(integer(1..8_192), max_length: 12),
            max_runs: 50
          ) do
      chunks = encode(coding, data) |> split(sizes) |> Enum.reject(&(&1 == ""))
      url = encoded_url(base, coding, data, chunks)

      assert await(Response.array_buffer(await(fetch(url)))) |> ArrayBuffer.data() == data
    end
  end
end
