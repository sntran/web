defmodule Web.Dispatcher.HTTP.HTTP2CreditTest do
  # The flow control by credit of the response bodies on the shared HTTP/2
  # connection of an origin: `Web.fetch/2` with the setting
  # `http_protocols: [:http2]`. The server is the test: it has the windows,
  # and it gets each frame of the client. See
  # `Web.Test.HTTP2ScriptServer`, and `tla/Http2Credit.tla`.
  #
  # The tests do not wait for a time: see `settle/3` of the server.
  #
  # The tests change the settings of the application, thus they do not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  import Bitwise

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Test.HTTP2ScriptServer, as: Server
  alias Web.TestBrotliWriter, as: B

  # The numbers of the client: the window of a stream, the window of the
  # connection, and the smallest credit.
  @window 4_194_304
  @connection_window 16_777_216
  @step HTTP2.credit_step()

  @ok [{":status", "200"}]

  setup do
    use_protocols([:http2])
    {server, port} = Server.start()
    %{server: server, port: port, url: "http://localhost:#{port}/"}
  end

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  # Sets the HTTP versions, and starts the pools again. The functions for
  # the end of a test run in the opposite sequence: the pools start again
  # after the setting is restored.
  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # A request on the next stream of the connection: the server has its
  # HEADERS frame. The first frames of the client come before the first
  # request: its settings, and the window of the connection.
  defp request(context, id, options \\ []) do
    promise = fetch(context.url, options)

    if id == 1 do
      assert_receive {:frame, {:window_update, 0, increment}}, 5_000
      assert increment == @connection_window - 65_535
      assert_receive {:frame, :settings_ack}, 5_000
    end

    assert_receive {:frame, {:headers, ^id, _block, _end_stream?, true, _priority, _padding}},
                   5_000

    promise
  end

  defp mux(context), do: Server.connection(context.port)
  defp settle(context, promises), do: Server.settle(context.server, context.port, promises)
  defp held(promise), do: Server.held(promise)

  # The state of the network side of a request.
  defp state(promise), do: Server.exchange(promise, :state)

  # The window that the client has for the DATA of the server on a stream.
  defp stream_window(context, id),
    do: :sys.get_state(mux(context)).conn.streams[id].receive_window

  # The connection has no request, and no stream.
  defp assert_no_request(context) do
    state = :sys.get_state(mux(context))
    assert state.entries == %{}
    assert state.refs == %{}
    assert state.monitors == %{}
    assert state.conn.streams == %{}
    assert state.conn.refs == %{}
  end

  # Random text: a frame that is lost, or that comes two times, changes it.
  # A compression makes it smaller by a quarter.
  defp random(size) do
    (div(size * 3, 4) + 3)
    |> :crypto.strong_rand_bytes()
    |> Base.encode64()
    |> binary_part(0, size)
  end

  # A WINDOW_UPDATE frame of a stream is a credit: a step or more.
  defp record(stream, increment) do
    assert stream == 0 or increment >= @step
    send(self(), {:update, stream, increment})
  end

  # Reads chunks of the stream until the reader has `size` bytes.
  defp read(_reader, 0), do: ""

  defp read(reader, size) when size > 0 do
    assert %{value: chunk, done: false} = await(ReadableStreamDefaultReader.read(reader))
    chunk = Uint8Array.to_binary(chunk)
    chunk <> read(reader, size - byte_size(chunk))
  end

  # The test gets each credit message that comes to the process of the
  # connection, as a trace message.
  defp trace_credits(context) do
    on_exit(fn -> :erlang.trace_pattern(:receive, true, []) end)
    :erlang.trace_pattern(:receive, [{[:_, :_, {:credit, :_, :_}], [], []}], [])
    :erlang.trace(mux(context), true, [:receive])
    :ok
  end

  # The bytes of each credit message that came to the process of the
  # connection, from the last call.
  defp credits(context) do
    mux = mux(context)
    ref = :erlang.trace_delivered(mux)
    assert_receive {:trace_delivered, ^mux, ^ref}, 5_000
    take_credits(mux)
  end

  defp take_credits(mux) do
    receive do
      {:trace, ^mux, :receive, {:credit, _ref, bytes}} -> [bytes | take_credits(mux)]
    after
      0 -> []
    end
  end

  describe "the state of a request" do
    # A map of 32 keys at most is a flat map. A larger map is a hash map:
    # each change of the state costs more, and a small fetch was 2 to 5 %
    # slower with a state of 33 keys.
    test "is a flat map: it has 32 keys at most", context do
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      _response = await(promise)
      assert map_size(state(promise)) <= 32
    end
  end

  describe "a response body with a reader that does not read" do
    test "is one window of the stream at most, and the reader then gets each byte", context do
      body = random(@window + 1_500_000)
      <<first::binary-size(@window), rest::binary>> = body
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      windows = Server.send_body(context.server, Server.windows(), 1, first, false)
      assert windows[1] == 0
      response = await(promise)
      settle(context, [promise])

      # The request holds the window of the stream, and the server gets no
      # part of a window back.
      assert held(promise) == @window
      assert stream_window(context, 1) == 0
      refute_received {:frame, {:window_update, _stream, _increment}}

      # The reader takes the bytes: the server gets the window back in one
      # frame, and it sends the other bytes.
      text = Response.text(response)
      windows = Server.window_update(windows, &record/2)
      assert_received {:update, 1, @window}
      Server.send_body(context.server, windows, 1, rest, true, &record/2)
      assert await(text) == body

      settle(context, [])
      refute_received {:frame, {:window_update, _stream, _increment}}
      assert_no_request(context)
    end

    test "does not stop a request that completes on the same connection", context do
      slow_body = random(@window + 100_000)
      <<first::binary-size(@window), rest::binary>> = slow_body
      slow = request(context, 1)
      Server.head(context.server, 1, @ok)
      windows = Server.send_body(context.server, Server.windows(), 1, first, false)
      slow_response = await(slow)

      # The second body is larger than the window of the connection that
      # stays: the server must get that window back while the first request
      # holds its data.
      body = random(14_000_000)
      promise = request(context, 3)
      Server.head(context.server, 3, @ok)
      text = Response.text(await(promise))
      windows = Server.send_body(context.server, windows, 3, body, true, &record/2)
      assert await(text) == body

      # The window of the connection came back when the data came: after
      # 8 MiB, which is the two streams together.
      assert_received {:update, 0, 8_388_608}
      refute_received {:update, 1, _increment}
      settle(context, [slow])
      assert held(slow) == @window
      assert stream_window(context, 1) == 0

      slow_text = Response.text(slow_response)
      Server.send_body(context.server, windows, 1, rest, true, &record/2)
      assert_received {:update, 1, @window}
      assert await(slow_text) == slow_body
      settle(context, [])
      assert_no_request(context)
    end

    test "is one window for a stream reader also, and the reader gets each byte", context do
      body = random(3 * @window + 12_345)
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)

      # The reader starts after the server used the full window.
      <<first::binary-size(@window), rest::binary>> = body
      windows = Server.send_body(context.server, Server.windows(), 1, first, false)
      response = await(promise)
      settle(context, [promise])
      assert held(promise) == @window

      reader =
        Task.async(fn ->
          response.body
          |> Enum.map(&Uint8Array.to_binary/1)
          |> IO.iodata_to_binary()
        end)

      Server.send_body(context.server, windows, 1, rest, true, &record/2)
      assert Task.await(reader, 20_000) == body
      settle(context, [])
      assert_no_request(context)
    end
  end

  describe "a server that sends more than a window" do
    test "gets a stream error, and the connection stays open for the other requests", context do
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      Server.send_body(context.server, Server.windows(), 1, random(@window), false)
      response = await(promise)
      settle(context, [promise])
      mux = mux(context)

      # One byte above the window of the stream.
      Server.frames(context.server, [{:data, 1, "x", false, nil}])
      assert_receive {:frame, {:rst_stream, 1, :flow_control_error}}, 5_000

      assert %TypeError{
               message: "The response body is not complete.",
               cause: {:http2, {:flow_control_error, text}}
             } = catch_exit(await(Response.text(response)))

      assert text == "the server sent more DATA than the window of the stream"
      settle(context, [])
      assert_no_request(context)

      # The next request uses the same connection.
      next = request(context, 3)
      Server.head(context.server, 3, @ok)
      Server.frames(context.server, Server.data(3, "the next body", true))
      assert await(Response.text(await(next))) == "the next body"
      assert mux(context) == mux
    end

    # A server cannot make the window of the connection empty: the client
    # gives it back when the data comes. The test makes the window small in
    # the process of the connection.
    test "gets a connection error when the window is the window of the connection", context do
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      settle(context, [promise])
      mux = mux(context)
      monitor = Process.monitor(mux)
      :sys.replace_state(mux, &put_in(&1.conn.receive_window, 10))

      Server.frames(context.server, [{:data, 1, "eleven byte", false, nil}])
      assert_receive {:frame, {:goaway, 0, :flow_control_error, text}}, 5_000
      assert text == "the server sent more DATA than the window of the connection"
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      assert_receive :client_closed, 5_000

      assert %TypeError{cause: {:http2, {:flow_control_error, ^text}}} =
               catch_exit(await(Response.text(await(promise))))
    end
  end

  describe "the receive timeout of a request on the shared connection" do
    test "does not apply while the server waits for the reader", context do
      set_env(:receive_timeout, 1_000)
      body = random(@window + 50_000)
      <<first::binary-size(@window), rest::binary>> = body
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      windows = Server.send_body(context.server, Server.windows(), 1, first, false)
      response = await(promise)
      settle(context, [promise])
      assert %{paused?: true, deadline: :infinity} = state(promise)

      # A second request gets no answer: the time limit stops it. The first
      # request waited for its reader for the same time, and it continues.
      silent = request(context, 3)

      assert {:rejected, %TypeError{cause: :timeout}} = Web.Promise.wait(silent)
      assert_receive {:frame, {:rst_stream, 3, :cancel}}, 5_000
      assert %{paused?: true, deadline: :infinity} = state(promise)

      # The first read takes each byte of the request: the request waits
      # for the network again, and the time limit applies again.
      reader = ReadableStream.get_reader(response.body)
      assert %{value: chunk, done: false} = await(ReadableStreamDefaultReader.read(reader))
      settle(context, [promise])
      assert held(promise) == 0
      assert %{paused?: false, deadline: deadline} = state(promise)
      assert is_integer(deadline)

      windows = Server.window_update(windows, &record/2)
      Server.send_body(context.server, windows, 1, rest, true, &record/2)
      chunk = Uint8Array.to_binary(chunk)
      assert chunk <> read(reader, byte_size(body) - byte_size(chunk)) == body
      assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))
    end

    test "applies when the server sends nothing after the reader took the bytes", context do
      set_env(:receive_timeout, 150)
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      Server.frames(context.server, Server.data(1, random(1_000_000), false))
      response = await(promise)
      settle(context, [promise])
      assert %{paused?: true, deadline: :infinity} = state(promise)

      assert %TypeError{message: "The response body is not complete.", cause: :timeout} =
               catch_exit(await(Response.text(response)))

      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      settle(context, [])
      assert_no_request(context)
    end
  end

  describe "the credit messages of a request" do
    test "do not go for a response that is smaller than the step", context do
      body = random(@step - 1)
      <<first::binary-size(@step - 100), last::binary>> = body
      promise = request(context, 1)
      trace_credits(context)
      Server.head(context.server, 1, @ok)
      Server.frames(context.server, Server.data(1, first, false))
      response = await(promise)
      settle(context, [promise])

      # The reader takes each byte that the request has.
      reader = ReadableStream.get_reader(response.body)
      assert read(reader, byte_size(first)) == first
      settle(context, [promise])
      assert held(promise) == 0
      assert credits(context) == []

      Server.frames(context.server, Server.data(1, last, true))
      assert read(reader, byte_size(last)) == last
      assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))
      settle(context, [])
      assert credits(context) == []
      refute_received {:frame, {:window_update, _stream, _increment}}
    end

    test "go one time when the reader took a step of bytes", context do
      body = random(@step + 1_000)
      <<first::binary-size(@step), last::binary>> = body
      promise = request(context, 1)
      trace_credits(context)
      Server.head(context.server, 1, @ok)
      Server.frames(context.server, Server.data(1, first, false))
      response = await(promise)
      settle(context, [promise])
      assert stream_window(context, 1) == @window - @step

      reader = ReadableStream.get_reader(response.body)
      assert read(reader, @step) == first
      settle(context, [promise])
      assert credits(context) == [@step]
      assert_received {:frame, {:window_update, 1, @step}}
      assert stream_window(context, 1) == @window

      Server.frames(context.server, Server.data(1, last, true))
      assert read(reader, byte_size(last)) == last
      assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))
      settle(context, [])
      assert credits(context) == []
      refute_received {:frame, {:window_update, _stream, _increment}}
    end

    test "go for the data that the decoder of a compressed body used", context do
      body = random(8_000_000)
      encoded = :zlib.gzip(body)
      assert byte_size(encoded) > @window + 1_000_000
      <<first::binary-size(@window), rest::binary>> = encoded
      promise = request(context, 1)
      Server.head(context.server, 1, @ok ++ [{"content-encoding", "gzip"}])
      windows = Server.send_body(context.server, Server.windows(), 1, first, false)
      response = await(promise)
      settle(context, [promise])

      # The request holds a small part of the decoded body, and the decoder
      # has the other data: the server gets no part of the window back.
      assert held(promise) in 65_536..262_144
      assert stream_window(context, 1) == 0
      refute_received {:frame, {:window_update, _stream, _increment}}

      # The reader takes the bytes, and the decoder uses its data.
      text = Response.text(response)
      windows = Server.window_update(windows, &record/2)
      assert_received {:update, 1, @window}
      Server.send_body(context.server, windows, 1, rest, true, &record/2)
      assert await(text) == body
    end

    # The coding br gives 1 GiB of zeros after a gzip member, and the coding
    # gzip drops them: the decode takes some seconds. Then a meta-block
    # with no compression has 3 MiB of data.
    test "do not go while the decoder has work", context do
      size = 1 <<< 24
      {literal, _literals} = B.simple([0], 256)
      {command, commands} = B.simple([399, 391], 704)
      {distance, distances} = B.simple([16, 0], 64)
      prefix = :zlib.gzip("hello")
      raw = 3 * 1_048_576

      zeros =
        for block <- 1..64 do
          [
            B.header(false, size),
            B.one_of_each(literal, command, distance),
            if(block == 1,
              do: [
                B.symbol(commands, 399),
                {size - 1 - 2118, 24},
                B.symbol(distances, 16),
                {0, 1}
              ],
              else: [B.symbol(commands, 391), {size - 2118, 24}, B.symbol(distances, 0)]
            )
          ]
        end

      work =
        B.bytes([
          B.window(16),
          [B.header(false, byte_size(prefix), true), :align, {:bytes, prefix}],
          zeros,
          [B.header(false, raw, true), :align]
        ])

      promise = request(context, 1)
      Server.head(context.server, 1, @ok ++ [{"content-encoding", "gzip, br"}])
      Server.frames(context.server, Server.data(1, work, false))
      response = await(promise)

      # The data is more than a step, and the decoder did not use it: the
      # server gets no part of the window back.
      Server.frames(context.server, Server.data(1, random(raw), false))
      settle(context, [promise])
      assert %{decoder: [_gzip, _br]} = state(promise)
      refute_received {:frame, {:window_update, _stream, _increment}}

      assert await(ReadableStream.cancel(response.body)) == :ok
    end

    test "do not go after the end of a compressed body", context do
      body = random(4_000_000)
      encoded = :zlib.gzip(body)
      assert byte_size(encoded) in @step..@window
      promise = request(context, 1)
      trace_credits(context)
      Server.head(context.server, 1, @ok ++ [{"content-encoding", "gzip"}])
      Server.frames(context.server, Server.data(1, encoded, true))
      response = await(promise)

      # The end of the stream came, and the decoder has data of more than
      # a step.
      settle(context, [promise])
      assert %{received?: true} = state(promise)
      assert_no_request(context)

      assert await(Response.text(response)) == body
      settle(context, [])
      assert credits(context) == []
    end

    test "go for the data of a response with no body, which the client drops", context do
      promise = request(context, 1)
      Server.head(context.server, 1, [{":status", "205"}])

      # The data is larger than the window: the server needs the credit.
      # The promise settles at the end of the stream.
      data = random(@window + @step + 10)
      Server.send_body(context.server, Server.windows(), 1, data, true, &record/2)
      assert_received {:update, 1, _increment}
      response = await(promise)
      assert response.status == 205
      assert response.body == nil
      settle(context, [])
      assert_no_request(context)
    end
  end

  describe "a request that ends" do
    test "leaves no state when its signal aborts, and its data counts for the connection",
         context do
      controller = AbortController.new()
      promise = request(context, 1, signal: controller.signal)
      Server.head(context.server, 1, @ok)
      Server.send_body(context.server, Server.windows(), 1, random(@window), false)
      response = await(promise)
      settle(context, [promise])
      assert held(promise) == @window

      AbortController.abort(controller, :stop)
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      assert catch_exit(await(Response.text(response))) == :stop
      settle(context, [])
      assert_no_request(context)

      # A server that did not read the RST_STREAM frame sends a second
      # window on the stream: the client drops the data, and it gives the
      # window of the connection back.
      Server.frames(context.server, Server.data(1, random(@window), false))
      assert_receive {:frame, {:window_update, 0, 8_388_608}}, 5_000
      settle(context, [])
      refute_received {:frame, {:window_update, _stream, _increment}}
      refute_received {:frame, {:rst_stream, _stream, _code}}
      assert_no_request(context)
    end

    test "leaves no state when its process stops", context do
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      Server.send_body(context.server, Server.windows(), 1, random(@window), false)
      _response = await(promise)
      settle(context, [promise])

      Process.exit(promise.pid, :kill)
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      assert_no_request(context)
    end

    test "has no effect with a credit that comes after its end", context do
      # A request with a reader that does not read: the window of its
      # stream is empty.
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      Server.send_body(context.server, Server.windows(), 1, random(@window), false)
      settle(context, [promise])

      # The credit of a request that the connection does not have.
      mux = mux(context)
      send(mux, {:credit, make_ref(), @step})
      settle(context, [promise])
      refute_received {:frame, {:window_update, _stream, _increment}}
      assert stream_window(context, 1) == 0
      assert mux(context) == mux
    end

    test "gets the error when its credit cannot go on the socket", context do
      promise = request(context, 1)
      Server.head(context.server, 1, @ok)
      Server.send_body(context.server, Server.windows(), 1, random(@window), false)
      response = await(promise)
      settle(context, [promise])
      mux = mux(context)
      monitor = Process.monitor(mux)

      # The socket closes with no message to the process of the connection:
      # the write of the WINDOW_UPDATE frame fails.
      :erlang.port_close(Conn.get_socket(:sys.get_state(mux).conn))

      assert %TypeError{message: "The response body is not complete.", cause: :closed} =
               catch_exit(await(Response.text(response)))

      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
    end
  end
end
