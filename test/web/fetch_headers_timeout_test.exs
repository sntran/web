defmodule Web.FetchHeadersTimeoutTest do
  # The setting `headers_timeout` of `Web.fetch/2`: one time limit for the
  # full response head, on a connection of HTTP/1.1, on the shared HTTP/2
  # connection, and through a proxy. See `Web.Dispatcher.HTTP.Exchange`
  # and `tla/HeadersTimeout.tla`.
  #
  # Some tests let the limit end: their servers send the parts of a
  # response with pauses, and stop at the close of the client. The other
  # tests examine the time of the limit in the process of the request
  # after each part, and do not wait for a time.
  #
  # The tests change the settings of the application, thus they do not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.HTTP2ScriptServer, as: Server
  alias Web.TestProxy

  @limit 300

  # A pause of a server: shorter than the limit.
  @gap 50

  @interim "HTTP/1.1 102 Processing\r\n\r\n"
  @ok "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"

  setup do
    # The functions for the end of a test run in the opposite sequence: the
    # pools start again after the settings are restored.
    on_exit(&restart_pools/0)
    set_env(:http_protocols, [:http1])
    set_env(:proxy, nil)
    set_env(:headers_timeout, @limit)
    restart_pools()
    :ok
  end

  defp set_env(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, key, previous)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  defp elapsed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  # The limit of the head in the process of a request: see
  # `Web.Dispatcher.HTTP.Exchange`.
  defp head(promise), do: Server.exchange(promise, :head)

  # Waits until the clock of milliseconds changes, with no wait for a
  # different process. A limit that starts again after this has a new time.
  defp next_millisecond, do: next_millisecond(System.monotonic_time(:millisecond))

  defp next_millisecond(now) do
    if System.monotonic_time(:millisecond) == now, do: next_millisecond(now), else: :ok
  end

  # ---------------------------------------------------------------------------
  # The servers of HTTP/1.1
  # ---------------------------------------------------------------------------

  # A server for one connection: it reads the head of the request, and
  # does `script` with the socket. Then it reads until the client closes
  # the connection, and tells the test.
  defp start_server(script) do
    {listener, port} = listen()
    test = self()

    pid =
      spawn_link(fn ->
        socket = accept(listener)
        script.(socket)
        drain(socket)
        send(test, {:closed, self()})
      end)

    %{pid: pid, port: port, url: "http://localhost:#{port}/"}
  end

  defp listen do
    options = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
    {:ok, listener} = :gen_tcp.listen(0, options)
    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  # Accepts a connection, and reads the head of its request.
  defp accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener, 5_000)
    read_head(socket, "")
    socket
  end

  defp read_head(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      :ok
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
      read_head(socket, buffer <> data)
    end
  end

  defp drain(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _data} -> drain(socket)
      {:error, _closed} -> :ok
    end
  end

  # Sends each part with a pause of `gap` ms after it. The pause is a read
  # of the socket: when the client closes the connection, the server sends
  # no more parts. Returns `:sent` or `:closed`.
  defp pace(socket, parts, gap) do
    Enum.reduce_while(parts, :sent, fn part, :sent ->
      with :ok <- :gen_tcp.send(socket, part),
           {:error, :timeout} <- :gen_tcp.recv(socket, 0, gap) do
        {:cont, :sent}
      else
        _closed -> {:halt, :closed}
      end
    end)
  end

  # The bytes of a text, one at a time.
  defp bytes(text), do: for(<<byte <- text>>, do: <<byte>>)

  # The pool of the origin has no connection: the connection of the
  # request closed, and its slot came back.
  defp assert_no_connection(port) do
    state = :sys.get_state(Pool.get({:http, "localhost", port}))
    assert state.slots == %{}
    assert state.idle == []
  end

  # The process of the request takes the bytes of the server: the bytes
  # come in the messages of the socket. Then the process handled them.
  defp assert_taken(promise, bytes) do
    pid = promise.pid
    assert_receive {:trace, ^pid, :receive, {:tcp, _socket, data}}, 5_000
    assert String.starts_with?(bytes, data)
    rest = binary_part(bytes, byte_size(data), byte_size(bytes) - byte_size(data))
    if rest == "", do: Promise.peek(promise), else: assert_taken(promise, rest)
  end

  # ---------------------------------------------------------------------------
  # The setting
  # ---------------------------------------------------------------------------

  describe "the setting" do
    test "is 300000 ms by default, and a value that is not valid rejects the fetch" do
      Application.delete_env(:web, :headers_timeout)
      assert Web.Application.headers_timeout() == 300_000

      # The check comes before the connect: the port has no server.
      {listener, port} = listen()
      :ok = :gen_tcp.close(listener)

      for value <- [0, -1, 1.5, "300", :none] do
        Application.put_env(:web, :headers_timeout, value)

        assert %TypeError{cause: %ArgumentError{message: message}} =
                 catch_exit(await(fetch("http://localhost:#{port}/")))

        assert message ==
                 "The setting :headers_timeout of :web must be a positive integer or " <>
                   ":infinity, got: #{inspect(value)}"
      end
    end

    test ":infinity gives no limit" do
      set_env(:headers_timeout, :infinity)

      server =
        start_server(fn socket ->
          :sent = pace(socket, List.duplicate(@interim, 8), @gap)
          :ok = :gen_tcp.send(socket, @ok)
        end)

      promise = fetch(server.url)
      assert await(Response.text(await(promise))) == "ok"
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP/1.1
  # ---------------------------------------------------------------------------

  describe "a request of HTTP/1.1" do
    test "fails at the limit while interim responses come, and its connection closes" do
      # The interim responses take 2 s, and the final head comes after
      # them: the limit ends first.
      server =
        start_server(fn socket ->
          with :sent <- pace(socket, List.duplicate(@interim, 40), @gap),
               do: :gen_tcp.send(socket, @ok)
        end)

      {outcome, time} = elapsed(fn -> Promise.wait(fetch(server.url)) end)

      assert {:rejected, %TypeError{message: message, cause: :headers_timeout}} = outcome
      assert message == "fetch failed: the response head did not come in time"
      assert time >= @limit
      assert time < 2_000
      assert_receive {:closed, pid} when pid == server.pid, 5_000
      assert_no_connection(server.port)
    end

    test "fails at the limit while the head comes in small parts" do
      head = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n"

      # The 38 bytes of the head take 1.9 s.
      server =
        start_server(fn socket ->
          with :sent <- pace(socket, bytes(head), @gap), do: :gen_tcp.send(socket, "ok")
        end)

      {outcome, time} = elapsed(fn -> Promise.wait(fetch(server.url)) end)

      assert {:rejected, %TypeError{cause: :headers_timeout}} = outcome
      assert time >= @limit
      assert_receive {:closed, pid} when pid == server.pid, 5_000
      assert_no_connection(server.port)
    end

    test "ends the limit at the final head: a slow body has the receive timeout only" do
      body = "0123456789"

      # The body takes 800 ms after the head.
      server =
        start_server(fn socket ->
          :ok = :gen_tcp.send(socket, [@interim, "HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\n"])
          :sent = pace(socket, bytes(body), 80)
        end)

      promise = fetch(server.url)
      response = await(promise)
      assert head(promise) == :off
      assert await(Response.text(response)) == body
    end

    test "starts one time: interim responses and parts of the head keep its time" do
      set_env(:headers_timeout, 60_000)
      {listener, port} = listen()
      promise = fetch("http://localhost:#{port}/")
      socket = accept(listener)
      :erlang.trace(promise.pid, true, [:receive])

      # The process sent the request: it starts the limit before its next
      # wait.
      Promise.peek(promise)
      assert {:until, time} = head(promise)

      for part <- [
            "HTTP/1.1 103 Early Hints\r\nlink: </a>; rel=preload\r\n\r\n",
            @interim,
            "HTTP/1.1 2",
            "00 OK\r\ncontent-",
            "length: 2\r\n"
          ] do
        next_millisecond()
        :ok = :gen_tcp.send(socket, part)
        assert_taken(promise, part)
        assert head(promise) == {:until, time}
      end

      # The final head ends the limit. The process holds the body.
      :ok = :gen_tcp.send(socket, "\r\n")
      response = await(promise)
      assert head(promise) == :off
      :ok = :gen_tcp.send(socket, "ok")
      assert await(Response.text(response)) == "ok"
    end

    test "a redirect is a new request with a new limit" do
      set_env(:headers_timeout, 60_000)
      {listener, port} = listen()
      promise = fetch("http://localhost:#{port}/a")
      socket = accept(listener)
      Promise.peek(promise)
      assert {:until, first} = head(promise)

      next_millisecond()

      :ok =
        :gen_tcp.send(socket, "HTTP/1.1 302 Found\r\nlocation: /b\r\ncontent-length: 0\r\n\r\n")

      # The second request goes on the same connection.
      read_head(socket, "")
      Promise.peek(promise)
      assert {:until, second} = head(promise)
      assert second > first

      :ok = :gen_tcp.send(socket, @ok)
      response = await(promise)
      assert response.redirected
      assert await(Response.text(response)) == "ok"
    end

    test "through a proxy: the limit closes the connection to the proxy" do
      server =
        start_server(fn socket ->
          with :sent <- pace(socket, List.duplicate(@interim, 40), @gap),
               do: :gen_tcp.send(socket, @ok)
        end)

      proxy = TestProxy.start()
      set_env(:proxy, proxy.url)

      assert {:rejected, %TypeError{cause: :headers_timeout}} =
               Promise.wait(fetch(server.url))

      # The proxy closes the connection to the server when the client
      # closes its connection.
      assert_receive {:closed, pid} when pid == server.pid, 5_000
      assert [head] = TestProxy.heads(proxy)
      assert head =~ "GET #{server.url} HTTP/1.1\r\n"
      assert_no_connection(server.port)
    end
  end

  # ---------------------------------------------------------------------------
  # A property of HTTP/1.1
  # ---------------------------------------------------------------------------

  # The parts of a text, cut at the positions `cuts`.
  defp split(text, cuts) do
    cuts = cuts |> Enum.map(&min(&1, byte_size(text) - 1)) |> Enum.uniq() |> Enum.sort()

    {parts, last} =
      Enum.map_reduce(cuts, 0, fn cut, start -> {binary_part(text, start, cut - start), cut} end)

    parts ++ [binary_part(text, last, byte_size(text) - last)]
  end

  describe "a random response of HTTP/1.1" do
    # Interim responses and the parts of the final head, with a pause after
    # each part. In a late response, each pause is a third of the limit,
    # and the pauses before the end of the head are two times the limit: a
    # limit that starts again at a part does not end. The request fails at
    # the limit, the server sees the close, and the pool has no connection.
    # In a response in time, the pauses before the end of the head are a
    # quarter of the limit, and the pauses of the body are longer than the
    # limit: the response completes.
    property "a head that comes late fails at the limit, and a head in time completes" do
      head = "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\n"
      test = self()

      check all(
              late? <- boolean(),
              interims <- integer(0..6),
              cuts <- list_of(integer(1..(byte_size(head) - 1)), max_length: 6),
              max_runs: 10
            ) do
        parts = List.duplicate(@interim, interims) ++ split(head, cuts)

        {parts, gap} =
          if late? do
            # Six pauses at least before the last part.
            more = max(7 - length(parts), 0)
            {List.duplicate(@interim, more) ++ parts, div(@limit, 3)}
          else
            {parts, div(@limit, 4 * max(length(parts) - 1, 1))}
          end

        server =
          start_server(fn socket ->
            result = with :sent <- pace(socket, parts, gap), do: pace(socket, bytes("abcd"), 120)
            send(test, {:script, self(), result})
          end)

        {outcome, time} = elapsed(fn -> Promise.wait(fetch(server.url)) end)
        pid = server.pid

        if late? do
          assert {:rejected, %TypeError{cause: :headers_timeout}} = outcome
          assert time >= @limit
          assert_receive {:script, ^pid, :closed}, 5_000
          assert_receive {:closed, ^pid}, 5_000
          assert_no_connection(server.port)
        else
          assert {:fulfilled, response} = outcome
          {text, time} = elapsed(fn -> await(Response.text(response)) end)
          assert text == "abcd"
          # The body took longer than the limit.
          assert time >= @limit
          assert_receive {:script, ^pid, :sent}, 5_000
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP/2
  # ---------------------------------------------------------------------------

  describe "a request on the shared HTTP/2 connection" do
    setup do
      set_env(:http_protocols, [:http2])
      set_env(:refused_retry_delay, 0)
      restart_pools()
      {server, port} = Server.start()
      %{server: server, port: port, url: "http://localhost:#{port}/"}
    end

    # A request on the next stream of the connection: the server has its
    # HEADERS frame. The first frames of the client come before the first
    # request.
    defp request(context, id) do
      promise = fetch(context.url)

      if id == 1 do
        assert_receive {:frame, {:window_update, 0, _increment}}, 5_000
        assert_receive {:frame, :settings_ack}, 5_000
      end

      assert_receive {:frame, {:headers, ^id, _block, _end_stream?, true, _priority, _padding}},
                     5_000

      promise
    end

    defp settle(context, promises), do: Server.settle(context.server, context.port, promises)

    # The connection has no request, and no stream.
    defp assert_no_request(context) do
      state = :sys.get_state(Server.connection(context.port))
      assert state.entries == %{}
      assert state.refs == %{}
      assert state.conn.streams == %{}
    end

    # Examines the connection until its header block of the stream 1 has
    # the bytes `part`.
    defp await_block(context, part) do
      case :sys.get_state(Server.connection(context.port)).conn.block do
        {1, false, ^part} -> :ok
        _other -> await_block(context, part)
      end
    end

    # The HEADERS frame of a head, with the encoder of the test. The test
    # sends each head of the connection with this encoder: the dynamic
    # table of the client then has the same entries.
    defp block(fields) do
      encoder = Process.get(:encoder) || HPACK.encoder()
      {block, encoder} = HPACK.encode(fields, encoder)
      Process.put(:encoder, encoder)
      IO.iodata_to_binary(block)
    end

    test "starts one time: interim heads and CONTINUATION frames keep its time", context do
      set_env(:headers_timeout, 60_000)
      promise = request(context, 1)
      settle(context, [promise])
      assert {:until, time} = head(promise)

      next_millisecond()
      early = block([{":status", "103"}, {"link", "</a>; rel=preload"}])
      Server.frames(context.server, [{:headers, 1, early, false, true, nil, nil}])
      settle(context, [promise])
      assert head(promise) == {:until, time}

      # The final head in three frames. No frame of a different kind can
      # come before the end of the block, thus the test examines the block
      # of the connection, and not the answer to a PING frame.
      final = block([{":status", "200"}, {"content-type", "text/plain"}])
      <<first::binary-size(1), second::binary-size(1), rest::binary>> = final

      for {frame, part} <- [
            {{:headers, 1, first, false, false, nil, nil}, first},
            {{:continuation, 1, second, false}, first <> second}
          ] do
        next_millisecond()
        Server.frames(context.server, [frame])
        await_block(context, part)
        Promise.peek(promise)
        assert head(promise) == {:until, time}
      end

      Server.frames(context.server, [{:continuation, 1, rest, true}])
      response = await(promise)
      assert head(promise) == :off
      Server.frames(context.server, Server.data(1, "ok", true))
      assert await(Response.text(response)) == "ok"
    end

    test "a new attempt after a refused stream keeps the time", context do
      set_env(:headers_timeout, 60_000)
      promise = request(context, 1)
      settle(context, [promise])
      assert {:until, time} = head(promise)

      next_millisecond()
      Server.frames(context.server, [{:rst_stream, 1, :refused_stream}])
      assert_receive {:frame, {:headers, 3, _block, true, true, _priority, _padding}}, 5_000
      settle(context, [promise])
      assert head(promise) == {:until, time}

      Server.frames(context.server, [
        {:headers, 3, block([{":status", "204"}]), true, true, nil, nil}
      ])

      assert %Response{status: 204} = await(promise)
    end

    test "fails at the limit while interim heads come, and resets the stream", context do
      promise = request(context, 1)
      interim = block([{":status", "102"}])

      # An interim head every 50 ms, until the client resets the stream.
      # After 40 heads, the final head.
      reset =
        Enum.reduce_while(1..40, :sent, fn _count, :sent ->
          Server.frames(context.server, [{:headers, 1, interim, false, true, nil, nil}])

          receive do
            {:frame, {:rst_stream, 1, :cancel}} -> {:halt, :reset}
          after
            @gap -> {:cont, :sent}
          end
        end)

      if reset == :sent do
        Server.frames(context.server, [
          {:headers, 1, block([{":status", "204"}]), true, true, nil, nil}
        ])
      end

      assert {:rejected, %TypeError{cause: :headers_timeout}} = Promise.wait(promise)
      assert reset == :reset
      settle(context, [])
      assert_no_request(context)
    end
  end
end
