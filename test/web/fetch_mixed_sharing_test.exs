defmodule Web.FetchMixedSharingTest do
  # The shared HTTP/2 connection in the setting `[:http1, :http2]`. A
  # request of a TLS origin uses the shared connection of the origin when
  # one is open. A new connection of the pool that selects HTTP/2 becomes
  # the shared connection, and its slot goes back to the pool. See
  # `Web.Dispatcher.HTTP.Exchange`, `Web.Dispatcher.HTTP.Multiplex.share/2`,
  # and `tla/MixedSharing.tla`.
  #
  # The server is Bandit with TLS. Each response tells the port of the
  # client, which names the connection, and the HTTP version. The tests
  # change the settings and start the pools again, thus they do not run at
  # the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Socket.Transport
  alias Web.Test.BanditServer
  alias Web.Test.Signals

  @ssl_directory Path.expand("../support/ssl", __DIR__)

  # The supervisor of the pools and of the shared connections.
  @connections Web.Dispatcher.HTTP.Connections

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # The port of the client and the HTTP version.
    def call(conn, _options) do
      %{port: port} = get_peer_data(conn)
      send_resp(conn, 200, "#{port} #{get_http_protocol(conn)}")
    end
  end

  setup do
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:http_protocols, [:http1, :http2])
    restart_pools()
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

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # A TLS server. `http_2_options` go to Bandit: for example `enabled:
  # false` for a server of HTTP/1.1 only.
  defp start_server(http_2_options \\ []) do
    options = [
      plug: Server,
      scheme: :https,
      port: 0,
      certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
      keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
      http_2_options: http_2_options,
      startup_log: false
    ]

    {:ok, server} = start_supervised({BanditServer, options}, id: make_ref())
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    %{
      server: server,
      base: "https://localhost:#{port}/",
      origin: {:https, "localhost", port}
    }
  end

  # The port of the client and the HTTP version of a response.
  defp served(promise) do
    [port, version] = promise |> await() |> Response.text() |> await() |> String.split()
    {String.to_integer(port), version}
  end

  defp parallel(context, count) do
    promises = for _index <- 1..count, do: fetch(context.base)
    Enum.map(promises, &served/1)
  end

  # The connections that the server has open.
  defp server_connections(context) do
    {:ok, pids} = ThousandIsland.connection_pids(context.server)
    length(pids)
  end

  # The processes of the shared connections of the origins.
  defp shared_processes do
    for {_id, pid, _type, [Multiplex]} <- DynamicSupervisor.which_children(@connections),
        do: pid
  end

  defp pool_state(context), do: :sys.get_state(Pool.get(context.origin))

  # Each slot came back to the pool: the request process gives its slot
  # back before it settles the promise of `fetch`, but the pool can get
  # the message after the test gets the response.
  defp assert_slots_back(context) do
    eventually(fn -> pool_state(context).slots == %{} end)
    assert :queue.is_empty(pool_state(context).waiting)
  end

  defp eventually(fun, attempts \\ 400) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("the condition did not become true")
      true -> Process.sleep(5) && eventually(fun, attempts - 1)
    end
  end

  defp queue_length(pid), do: elem(Process.info(pid, :message_queue_len), 1)

  # The test gets each call of a function in the processes that start
  # after this call: the processes of the requests and the connectors.
  defp trace_calls(function) do
    :erlang.trace_pattern(function, true, [:local])
    :erlang.trace(:new_processes, true, [:call])

    on_exit(fn ->
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern(function, false, [:local])
    end)
  end

  # The calls of a function that the test got until now.
  defp calls({module, name, arity} = function, count \\ 0) do
    receive do
      {:trace, _pid, :call, {^module, ^name, arguments}} when length(arguments) == arity ->
        calls(function, count + 1)
    after
      0 -> count
    end
  end

  @open {Exchange, :open_connection, 4}

  describe "a server of HTTP/2" do
    test "gets one connection: the parallel requests after the first one share it" do
      context = start_server()
      {port, "HTTP/2"} = served(fetch(context.base))
      mux = Multiplex.lookup(context.origin)
      assert is_pid(mux)
      # The window of a stream goes back by credit, as on a connection of
      # the setting `[:http2]`.
      assert :sys.get_state(mux).conn.flow == :credit

      assert parallel(context, 20) == List.duplicate({port, "HTTP/2"}, 20)
      assert Multiplex.lookup(context.origin) == mux
      assert shared_processes() == [mux]
      assert server_connections(context) == 1
      assert pool_state(context).idle == []
      assert_slots_back(context)
    end

    # The start of the process of the shared connection is the check of
    # the registry. The test holds the supervisor of that start, thus each
    # request opens its connection before one of them registers.
    test "gets one shared connection after new connections at the same time" do
      context = start_server()
      trace_calls(@open)
      _pool = Pool.get(context.origin)
      supervisor = Process.whereis(@connections)
      true = :erlang.suspend_process(supervisor)

      promises =
        try do
          promises = for _index <- 1..3, do: fetch(context.base)
          eventually(fn -> queue_length(supervisor) == 3 end)
          promises
        after
          true = :erlang.resume_process(supervisor)
        end

      # Each request has its response, on the one shared connection.
      [{port, "HTTP/2"} | _rest] = responses = Enum.map(promises, &served/1)
      assert responses == List.duplicate({port, "HTTP/2"}, 3)
      assert [mux] = shared_processes()
      assert Multiplex.lookup(context.origin) == mux

      # Each request opened a connection. The two other connections closed.
      assert calls(@open) == 3
      eventually(fn -> server_connections(context) == 1 end)
      assert pool_state(context).idle == []
      assert_slots_back(context)
    end

    # Bandit logs an error for a stream above its limit of requests: the
    # client sent it before the GOAWAY frame came, and it goes again.
    @tag capture_log: true
    test "gets a new shared connection after the old one closes for new streams" do
      get = {Multiplex, :get, 1}
      trace_calls(get)
      context = start_server(max_requests: 2)
      responses = for _index <- 1..4, do: served(fetch(context.base))

      assert [{first, "HTTP/2"}, {first, "HTTP/2"}, {second, "HTTP/2"}, {second, "HTTP/2"}] =
               responses

      assert second != first
      assert [_mux] = shared_processes()
      assert_slots_back(context)
      # The third request went again after the GOAWAY frame. It got its new
      # connection from the pool: no request started a connection of the
      # setting `[:http2]`.
      assert calls(get) == 0
    end
  end

  test "a server of HTTP/1.1 only gets the connections of the pool" do
    context = start_server(enabled: false)
    responses = parallel(context, 5)
    assert Enum.all?(responses, &match?({_port, "HTTP/1.1"}, &1))
    assert Multiplex.lookup(context.origin) == nil
    assert shared_processes() == []

    ports = responses |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    eventually(fn -> length(pool_state(context).idle) == length(ports) end)
    assert_slots_back(context)

    # The next request uses an idle connection of the pool.
    {port, "HTTP/1.1"} = served(fetch(context.base))
    assert port in ports
  end

  # A request of a TLS origin looks for the shared connection, also on a
  # server of HTTP/1.1. A request of an `http:` URL does not.
  test "an http: URL uses HTTP/1.1, and looks for no shared connection" do
    lookup = {Multiplex, :lookup, 1}
    trace_calls(lookup)
    context = start_server(enabled: false)
    assert {_port, "HTTP/1.1"} = served(fetch(context.base))
    assert calls(lookup) > 0

    {:ok, server} =
      start_supervised({BanditServer, plug: Server, scheme: :http, port: 0, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    assert {_port, "HTTP/1.1"} = served(fetch("http://localhost:#{port}/"))
    assert calls(lookup) == 0
    assert shared_processes() == []
  end

  # The slot of a new connection goes back after the registry has the
  # shared connection. A request that waits in the queue of the pool and
  # then gets the slot finds the shared connection: it gives the slot back,
  # and opens no connection. The test holds the start of the shared
  # connection.
  test "a request that waits for a slot goes on the shared connection" do
    context = start_server()
    trace_calls(@open)
    pool = Pool.get(context.origin)

    # The pool has one free slot: the test holds the other 24.
    :sys.replace_state(pool, fn state ->
      slots = Map.new(1..24, &{&1, make_ref()})
      %{state | slots: slots}
    end)

    supervisor = Process.whereis(@connections)
    true = :erlang.suspend_process(supervisor)

    {first, second} =
      try do
        first = fetch(context.base)
        eventually(fn -> queue_length(supervisor) == 1 end)
        # The first request keeps its slot until its connection registers.
        assert map_size(pool_state(context).slots) == 25
        second = fetch(context.base)
        eventually(fn -> :queue.len(pool_state(context).waiting) == 1 end)
        {first, second}
      after
        true = :erlang.resume_process(supervisor)
      end

    {port, "HTTP/2"} = served(first)
    assert served(second) == {port, "HTTP/2"}
    assert calls(@open) == 1
    :sys.replace_state(pool, &%{&1 | slots: Map.drop(&1.slots, Enum.to_list(1..24))})
    assert_slots_back(context)
  end

  # The shared connection stops before it takes the request: the request
  # goes again, and gets its connection from the pool, not from the start
  # of a connection of the setting `[:http2]`. The test registers a process
  # for the origin that stops at the first request.
  test "a request goes again through the pool when the shared connection stops before the request" do
    context = start_server()
    get = {Multiplex, :get, 1}
    trace_calls(get)
    test = self()

    stopper =
      spawn(fn ->
        key = {Multiplex, context.origin}
        {:ok, _owner} = Registry.register(Web.Dispatcher.HTTP.Registry, key, nil)
        send(test, :registered)

        receive do
          {:request, _pid, _ref, _request} -> :ok
        end
      end)

    assert_receive :registered, 5_000
    monitor = Signals.monitor(stopper)
    assert {_port, "HTTP/2"} = served(fetch(context.base))
    assert_receive {:DOWN, ^monitor, :process, ^stopper, :normal}, 5_000
    assert Multiplex.lookup(context.origin) not in [nil, stopper]
    assert calls(get) == 0
    assert_slots_back(context)
  end

  describe "the hand-over of the socket" do
    # A connection of the pool that selected HTTP/2, in a process that
    # gives it with `Multiplex.share/2`. `change` gets the connection
    # before the hand-over. Then the process waits for the message `:go`,
    # and runs `then` with the process of the shared connection.
    defp hand_over(context, change, then) do
      test = self()
      {scheme, host, port} = context.origin

      giver =
        spawn(fn ->
          options = Exchange.connect_options(scheme, [:http1, :http2])
          {:ok, %HTTP2{} = conn} = Exchange.open_connection(scheme, host, port, options)
          conn = change.(conn)
          mux = Multiplex.share(context.origin, conn)
          send(test, {:shared, mux, conn})

          receive do
            :go -> then.(mux)
          end
        end)

      assert_receive {:shared, mux, conn}, 5_000
      {giver, mux, conn}
    end

    test "the process of the shared connection takes the socket when the giver stops" do
      context = start_server()
      {giver, mux, conn} = hand_over(context, & &1, fn _mux -> :ok end)
      {:ok, {_address, port}} = Transport.sockname(HTTP2.get_socket(conn))
      send(giver, :go)
      eventually(fn -> :sys.get_state(mux).opener == nil end)

      assert served(fetch(context.base)) == {port, "HTTP/2"}
      assert Multiplex.lookup(context.origin) == mux
    end

    test "a socket that closed before the hand-over gives the error :refused, and the process stops" do
      context = start_server()
      test = self()

      close = fn conn ->
        :ok = Transport.close(HTTP2.get_socket(conn))
        conn
      end

      # The giver sends its request, as the process of a request does.
      request = fn mux ->
        ref = make_ref()
        send(mux, {:request, self(), ref, {"GET", "/", [], nil}})
        assert_receive {^ref, :events, events}, 5_000
        send(test, {:events, events})
      end

      {giver, mux, _conn} = hand_over(context, close, request)
      monitor = Signals.monitor(mux)
      send(giver, :go)
      assert_receive {:events, [{:error, {:http2, :refused}}]}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000

      # The next request makes a new shared connection.
      assert {_port, "HTTP/2"} = served(fetch(context.base))
      assert Multiplex.lookup(context.origin) not in [nil, mux]
    end

    test "a socket that closed before the hand-over stops the process when the giver stops" do
      context = start_server()

      close = fn conn ->
        :ok = Transport.close(HTTP2.get_socket(conn))
        conn
      end

      {giver, mux, _conn} = hand_over(context, close, fn _mux -> :ok end)
      monitor = Signals.monitor(mux)
      send(giver, :go)
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      # The registry takes the entry away after the stop.
      eventually(fn -> Multiplex.lookup(context.origin) == nil end)
    end

    # The test gives the socket, and sends its request after a request of
    # a different process: the stream of that request waits for the socket.
    test "a request waits until the process of the shared connection has the socket" do
      context = start_server()
      {scheme, host, port} = context.origin
      options = Exchange.connect_options(scheme, [:http1, :http2])
      {:ok, %HTTP2{} = conn} = Exchange.open_connection(scheme, host, port, options)
      mux = Multiplex.share(context.origin, conn)

      other = fetch(context.base)
      eventually(fn -> :queue.len(:sys.get_state(mux).queue) == 1 end)
      assert HTTP2.open_request_count(:sys.get_state(mux).conn) == 0

      ref = make_ref()
      send(mux, {:request, self(), ref, {"GET", "/", [], nil}})
      assert {200, _body} = events(ref, nil, "")
      {:ok, {_address, client}} = Transport.sockname(HTTP2.get_socket(conn))
      assert served(other) == {client, "HTTP/2"}
    end

    # The events of a request of the test until its end: the status and the
    # body.
    defp events(ref, status, body) do
      assert_receive {^ref, :events, events}, 5_000

      Enum.reduce_while(events, {status, body}, fn
        {:status, status}, {_status, body} -> {:cont, {status, body}}
        {:data, data}, {status, body} -> {:cont, {status, body <> data}}
        :done, result -> {:halt, {:done, result}}
        _event, result -> {:cont, result}
      end)
      |> case do
        {:done, result} -> result
        {status, body} -> events(ref, status, body)
      end
    end
  end
end
