defmodule Web.FetchHTTP2IdleTest do
  # The idle stop of the shared HTTP/2 connection of an origin: see
  # `Web.Dispatcher.HTTP.Multiplex` and `tla/SharedConnection.tla`. A
  # connection with no request and no tunnel for the time of the setting
  # `:pool_idle_timeout` leaves the registry, sends GOAWAY with NO_ERROR,
  # closes its socket, and stops. A request whose message comes after the
  # stop goes on a new connection, and the new attempt does not count as a
  # refusal.
  #
  # The server of most tests is the test: see `Web.Test.HTTP2ScriptServer`.
  # Most tests use a long idle time, and end the timer of the connection
  # with its message. The test suspends a process to put the messages in a
  # known sequence: no test waits for a time.
  #
  # The tests change the settings of the application, thus they do not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Tunnel
  alias Web.Test.BanditServer
  alias Web.Test.HTTP2ScriptServer, as: Server

  @moduletag capture_log: true

  @ssl_directory Path.expand("../support/ssl", __DIR__)

  # The test ends the timer itself.
  @long 600_000

  defmodule Plug do
    @moduledoc false
    import Elixir.Plug.Conn

    def init(options), do: options
    def call(conn, _options), do: send_resp(conn, 200, "ok")
  end

  setup do
    use_protocols([:http2])
    set_env(:pool_idle_timeout, @long)
    :ok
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

  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # A server that the test controls, and its origin.
  defp start(settings \\ [], connections \\ 1) do
    {server, port} = Server.start(settings, connections: connections)
    Process.put(:decoder, HPACK.decoder())

    %{
      server: server,
      port: port,
      origin: {:http, "localhost", port},
      base: "http://localhost:#{port}"
    }
  end

  # The HEADERS frame of the next stream, which must be the request of
  # `path`. Returns the identifier of the stream.
  defp stream_of(path) do
    assert_receive {:frame, {:headers, id, block, _end_stream?, true, _priority, _pad}}, 5_000
    {:ok, fields, decoder} = HPACK.decode(block, Process.get(:decoder))
    Process.put(:decoder, decoder)
    assert {":path", path} in fields
    id
  end

  # The bytes of the request body of a stream, to its end.
  defp body_of(id, acc \\ "") do
    assert_receive {:frame, {:data, ^id, data, end_stream?, _pad}}, 5_000
    if end_stream?, do: acc <> data, else: body_of(id, acc <> data)
  end

  # The client closed the connection at its idle time. A new connection
  # has a new table of HPACK.
  defp assert_idle_close do
    assert_receive {:frame, {:goaway, 0, :no_error, ""}}, 5_000
    assert_receive :client_closed, 5_000
    Process.put(:decoder, HPACK.decoder())
  end

  defp respond(context, id), do: Server.head(context.server, id, [{":status", "200"}], true)

  # A request with its response. Returns the process of the connection.
  defp served(context, path) do
    promise = fetch(context.base <> path)
    respond(context, stream_of(path))
    assert %Response{status: 200} = await(promise)
    mux = Multiplex.lookup(context.origin)
    _state = :sys.get_state(mux)
    mux
  end

  defp idle_timer(mux), do: :sys.get_state(mux).idle_timer

  defp settle(context, promises \\ []), do: Server.settle(context.server, context.port, promises)

  # The process of the registry that sees the stop of a registered process.
  defp registry_partition do
    [{_id, pid, :worker, _modules}] = Supervisor.which_children(Web.Dispatcher.HTTP.Registry)
    pid
  end

  # The process of the connection is suspended: its timer message comes
  # first in its mailbox, and then the request of `fetch`. The function
  # waits until the request is in the mailbox. Returns the promise.
  defp race(mux, timer, fun) do
    :ok = :sys.suspend(mux)
    1 = :erlang.trace(mux, true, [:receive])
    send(mux, {:timeout, timer, :idle})
    promise = fun.()
    assert_receive {:trace, ^mux, :receive, {:request, _pid, _ref, _request}}, 5_000
    :erlang.trace(mux, false, [:receive])
    flush_traces(mux)
    promise
  end

  defp flush_traces(mux) do
    receive do
      {:trace, ^mux, :receive, _message} -> flush_traces(mux)
    after
      0 -> :ok
    end
  end

  describe "a shared connection with no stream" do
    test "leaves the registry, sends GOAWAY with NO_ERROR, closes, and stops at its idle time" do
      context = start([], 2)
      mux = served(context, "/first")
      timer = idle_timer(mux)
      assert is_integer(:erlang.read_timer(timer))

      # The registry does not see the stop of a process while its partition
      # is suspended: the process must leave the registry itself.
      partition = registry_partition()
      monitor = Process.monitor(mux)
      :ok = :sys.suspend(partition)

      try do
        send(mux, {:timeout, timer, :idle})
        assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
        assert Multiplex.lookup(context.origin) == nil
      after
        :sys.resume(partition)
      end

      # The last stream identifier is 0: the client permits no push.
      assert_idle_close()

      # The next request starts a new connection.
      next = served(context, "/next")
      refute next == mux
    end

    test "stops when the timer of the setting ends" do
      set_env(:pool_idle_timeout, 50)
      context = start()
      promise = fetch(context.base <> "/first")
      id = stream_of("/first")
      mux = Multiplex.lookup(context.origin)
      monitor = Process.monitor(mux)
      respond(context, id)
      assert %Response{status: 200} = await(promise)
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      assert_idle_close()
    end

    test "with the idle time :infinity, has no timer, and stays" do
      set_env(:pool_idle_timeout, :infinity)
      context = start()
      mux = served(context, "/first")
      assert idle_timer(mux) == nil
      assert Multiplex.lookup(context.origin) == mux

      # A message of a timer that ended before changes nothing.
      send(mux, {:timeout, make_ref(), :idle})
      assert idle_timer(mux) == nil
      assert Process.alive?(mux)
    end
  end

  describe "the idle time" do
    test "does not run while the connection has a stream, a request in its queue, or a tunnel" do
      context = start(max_concurrent_streams: 1, enable_connect_protocol: true)

      # A stream.
      first = fetch(context.base <> "/first")
      first_id = stream_of("/first")
      mux = Multiplex.lookup(context.origin)
      assert idle_timer(mux) == nil

      # A request in the queue: the server allows one stream.
      second = fetch(context.base <> "/second")
      settle(context, [first, second])
      assert :queue.len(:sys.get_state(mux).queue) == 1
      assert idle_timer(mux) == nil

      # The first response ends, and the second request gets its stream.
      respond(context, first_id)
      assert %Response{status: 200} = await(first)
      second_id = stream_of("/second")
      settle(context, [second])
      assert idle_timer(mux) == nil

      # A response body that waits for the server and for the reader.
      Server.head(context.server, second_id, [{":status", "200"}])
      Server.frames(context.server, Server.data(second_id, "part", false))
      response = await(second)
      settle(context, [second])
      assert idle_timer(mux) == nil

      # The end of the last stream starts the time.
      Server.frames(context.server, Server.data(second_id, "", true))
      assert await(Response.text(response)) == "part"
      settle(context, [second])
      timer = idle_timer(mux)
      assert is_integer(:erlang.read_timer(timer))

      # A tunnel of the extended CONNECT.
      tunnel = Tunnel.open(context.origin, "/chat", "websocket", [])
      tag = tunnel.tag
      Server.head(context.server, stream_of("/chat"), [{":status", "200"}])
      assert_receive {^tag, {:response, 200, []}}, 5_000
      assert idle_timer(mux) == nil

      # The message of the timer from before the tunnel changes nothing.
      send(mux, {:timeout, timer, :idle})
      assert idle_timer(mux) == nil
      assert Process.alive?(mux)

      # The end of the tunnel starts the time again.
      Tunnel.cancel(tunnel)
      settle(context)
      assert is_integer(:erlang.read_timer(idle_timer(mux)))
      assert Multiplex.lookup(context.origin) == mux
    end

    test "starts again for a request that comes before the message of the timer" do
      context = start()
      mux = served(context, "/first")
      timer = idle_timer(mux)
      :ok = :sys.suspend(mux)
      1 = :erlang.trace(mux, true, [:receive])
      promise = fetch(context.base <> "/next")
      assert_receive {:trace, ^mux, :receive, {:request, _pid, _ref, _request}}, 5_000
      :erlang.trace(mux, false, [:receive])
      flush_traces(mux)
      send(mux, {:timeout, timer, :idle})
      :ok = :sys.resume(mux)

      respond(context, stream_of("/next"))
      assert %Response{status: 200} = await(promise)
      _state = :sys.get_state(mux)
      assert Multiplex.lookup(context.origin) == mux
      next = idle_timer(mux)
      assert is_integer(:erlang.read_timer(next))
      refute next == timer
    end
  end

  describe "a request whose message comes after the stop" do
    # The server refuses the new attempt two times: the request has its 2
    # new attempts after a refusal, as a request with no idle stop.
    test "goes on a new connection, and the new attempt is not a refusal" do
      set_env(:refused_retry_delay, 0)
      context = start([], 2)
      mux = served(context, "/first")
      monitor = Process.monitor(mux)
      promise = race(mux, idle_timer(mux), fn -> fetch(context.base <> "/late") end)
      :ok = :sys.resume(mux)
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      assert_idle_close()

      for _refusal <- 1..2 do
        id = stream_of("/late")
        Server.frames(context.server, [{:rst_stream, id, :refused_stream}])
      end

      respond(context, stream_of("/late"))
      assert %Response{status: 200} = await(promise)
      assert Server.exchange(promise, :refusals) == 2
      refute Multiplex.lookup(context.origin) == mux
    end

    # The process of the request reads the stream only after the process
    # of the connection took the request: the body goes on the new
    # connection.
    test "with a body from a stream, goes on a new connection with each byte of the body" do
      context = start([], 2)
      mux = served(context, "/first")
      monitor = Process.monitor(mux)
      test = self()
      chunks = Stream.map(["a", "b"], &tap(&1, fn chunk -> send(test, {:read, chunk}) end))

      promise =
        race(mux, idle_timer(mux), fn ->
          fetch(context.base <> "/upload", method: "POST", body: chunks, duplex: "half")
        end)

      refute_received {:read, _chunk}
      :ok = :sys.resume(mux)
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      assert_idle_close()

      id = stream_of("/upload")
      assert body_of(id) == "ab"
      respond(context, id)
      assert %Response{status: 200} = await(promise)
      assert_received {:read, "a"}
      assert_received {:read, "b"}
      refute_received {:read, _chunk}
      assert Server.exchange(promise, :refusals) == 0
    end

    test "goes on a new connection with [:http1, :http2]" do
      use_protocols([:http1, :http2])

      options = [
        plug: Plug,
        scheme: :https,
        port: 0,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
        startup_log: false
      ]

      {:ok, pid} = start_supervised({BanditServer, options})
      {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
      base = "https://localhost:#{port}/"
      origin = {:https, "localhost", port}

      assert await(Response.text(await(fetch(base)))) == "ok"
      mux = Multiplex.lookup(origin)
      monitor = Process.monitor(mux)
      promise = race(mux, idle_timer(mux), fn -> fetch(base) end)
      :ok = :sys.resume(mux)
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000

      response = await(promise)
      assert Server.exchange(promise, :refusals) == 0
      assert await(Response.text(response)) == "ok"
      next = Multiplex.lookup(origin)
      assert is_pid(next) and next != mux
    end
  end

  describe "the setting pool_idle_timeout" do
    # The shared connection of the origin reads the setting when it starts:
    # the request, or the constructor of a socket, checks it first.
    test "a value that is not valid rejects the request, and raises at the constructor of a socket" do
      for value <- [-1, 1.5, "4000", nil] do
        Application.put_env(:web, :pool_idle_timeout, value)
        error = catch_exit(await(fetch("http://localhost:8080/")))
        assert %TypeError{cause: %ArgumentError{message: message}} = error
        text = ~r/pool_idle_timeout of :web must be a non-negative integer or :infinity, got: /
        assert message =~ text
        assert_raise ArgumentError, text, fn -> WebSocket.new("ws://localhost:8080/") end
        assert_raise ArgumentError, text, fn -> WebSocketStream.new("ws://localhost:8080/") end
        signal = AbortSignal.abort()

        assert_raise ArgumentError, text, fn ->
          WebSocketStream.new("ws://localhost:8080/", signal: signal)
        end
      end
    end
  end
end
