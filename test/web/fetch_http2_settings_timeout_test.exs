defmodule Web.FetchHTTP2SettingsTimeoutTest do
  # The time limit for the acknowledgement of SETTINGS (RFC 9113, section
  # 6.5.3) in a fetch, on the shared connection, also when the shared
  # connection is a new connection of the pool. The test process is the
  # server: it reads the frames of the client, and it sends frames with no
  # acknowledgement of SETTINGS.
  #
  # The tests do not wait for a time limit. The limit of a connection is in
  # the future, and a test moves it to the time of the clock: see
  # `expire/1`. The tests start the connection pools again, thus they do
  # not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @ssl_directory Path.expand("../support/ssl", __DIR__)

  # The header block of a response with the status 200: an index of the
  # static table of HPACK.
  @ok <<0x88>>

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  # Sets the HTTP versions, trusts the certificate authority of the test
  # server, and starts the pools again. The functions for the end of a
  # test run in the opposite sequence: the pools start again after the
  # settings are restored.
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

  defp now, do: System.monotonic_time(:millisecond)

  # ---------------------------------------------------------------------------
  # The test server
  # ---------------------------------------------------------------------------

  defp listen(:gen_tcp) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{transport: :gen_tcp, listener: listener, port: port, base: "http://localhost:#{port}"}
  end

  # A TLS server that selects HTTP/2.
  defp listen(:ssl) do
    options = [
      :binary,
      active: false,
      reuseaddr: true,
      certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
      keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
      alpn_preferred_protocols: ["h2"],
      ip: {127, 0, 0, 1}
    ]

    {:ok, listener} = :ssl.listen(0, options)
    {:ok, {_address, port}} = :ssl.sockname(listener)
    on_exit(fn -> :ssl.close(listener) end)
    %{transport: :ssl, listener: listener, port: port, base: "https://localhost:#{port}"}
  end

  # The next connection of the client, after its preface, its SETTINGS
  # frame, and its WINDOW_UPDATE frame.
  defp accept(%{transport: :gen_tcp} = context) do
    {:ok, socket} = :gen_tcp.accept(context.listener, 5_000)
    start({:gen_tcp, socket})
  end

  defp accept(%{transport: :ssl} = context) do
    {:ok, socket} = :ssl.transport_accept(context.listener, 5_000)
    {:ok, socket} = :ssl.handshake(socket, 5_000)
    start({:ssl, socket})
  end

  defp start({transport, socket} = server) do
    assert transport.recv(socket, 24, 5_000) == {:ok, @preface}
    assert [{:settings, settings}, {:window_update, 0, _increment}] = read(server, 2)
    assert settings[:no_rfc7540_priorities] == true
    server
  end

  # The next frames of the client.
  defp read({transport, socket}, count) do
    for _index <- 1..count//1 do
      {:ok, <<length::24, _rest::binary>> = header} = transport.recv(socket, 9, 5_000)
      {:ok, payload} = if length == 0, do: {:ok, ""}, else: transport.recv(socket, length, 5_000)
      {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
      frame
    end
  end

  defp write({transport, socket}, frames),
    do: :ok = transport.send(socket, Enum.map(frames, &Frame.encode/1))

  defp closed?({transport, socket}), do: transport.recv(socket, 0, 5_000) == {:error, :closed}

  # The time limit of a connection is at the time of the clock: the next
  # message of the server comes at the limit, or after it.
  defp expire(%HTTP2{settings_deadline: deadline} = conn) when is_integer(deadline),
    do: %{conn | settings_deadline: now()}

  # ---------------------------------------------------------------------------
  # The shared connection
  # ---------------------------------------------------------------------------

  describe "the shared HTTP/2 connection" do
    setup do
      use_protocols([:http2])
      context = listen(:gen_tcp)
      Map.put(context, :origin, {:http, "localhost", context.port})
    end

    # Two requests on the connection. The connection has one stream before
    # the settings of the server.
    defp two_requests(context) do
      promises = [fetch(context.base <> "/first"), fetch(context.base <> "/second")]
      server = accept(context)
      assert [{:headers, 1, _block, true, true, nil, nil}] = read(server, 1)
      write(server, [{:settings, []}])
      assert [:settings_ack, {:headers, 3, _block, true, true, nil, nil}] = read(server, 2)
      {promises, server}
    end

    test "gives the error to each request, and the next request uses a new connection",
         context do
      {promises, server} = two_requests(context)
      mux = Multiplex.get(context.origin)
      monitor = Process.monitor(mux)
      :sys.replace_state(mux, &%{&1 | conn: expire(&1.conn)})

      # A message of the server with no acknowledgement.
      write(server, [{:ping, false, "12345678"}])

      assert [{:ping, true, "12345678"}, {:goaway, 0, :settings_timeout, text}] =
               read(server, 2)

      assert closed?(server)

      for promise <- promises do
        assert %TypeError{cause: {:http2, {:settings_timeout, ^text}}} =
                 catch_exit(await(promise))
      end

      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000

      # The next request: a new connection, whose server acknowledges.
      promise = fetch(context.base <> "/third")
      server = accept(context)
      assert [{:headers, 1, _block, true, true, nil, nil}] = read(server, 1)
      write(server, [{:settings, []}, :settings_ack, {:headers, 1, @ok, true, true, nil, nil}])
      assert await(promise).status == 200

      next = Multiplex.get(context.origin)
      assert next != mux
      assert :sys.get_state(next).conn.settings_deadline == nil
    end

    test "gives no error for an acknowledgement in the message after the limit", context do
      {promises, server} = two_requests(context)
      mux = Multiplex.get(context.origin)
      :sys.replace_state(mux, &%{&1 | conn: expire(&1.conn)})

      frames = for id <- [1, 3], do: {:headers, id, @ok, true, true, nil, nil}
      write(server, [:settings_ack | frames])
      for promise <- promises, do: assert(await(promise).status == 200)
      assert Process.alive?(mux)
      assert :sys.get_state(mux).conn.settings_deadline == nil
    end

    test "has a limit with the length of the setting `connect_timeout`", context do
      set_env(:connect_timeout, 7_000)
      before = now()
      {promises, server} = two_requests(context)
      conn = :sys.get_state(Multiplex.get(context.origin)).conn
      assert conn.settings_deadline in (before + 7_000)..(now() + 7_000)

      # A message before the limit has no error.
      write(server, for(id <- [1, 3], do: {:headers, id, @ok, true, true, nil, nil}))
      for promise <- promises, do: assert(await(promise).status == 200)
    end

    test "has no limit with the setting `connect_timeout` of `:infinity`", context do
      set_env(:connect_timeout, :infinity)
      {promises, server} = two_requests(context)
      mux = Multiplex.get(context.origin)
      assert :sys.get_state(mux).conn.settings_deadline == nil

      write(server, for(id <- [1, 3], do: {:headers, id, @ok, true, true, nil, nil}))
      for promise <- promises, do: assert(await(promise).status == 200)
      assert Process.alive?(mux)
    end
  end

  # ---------------------------------------------------------------------------
  # A connection of the pool
  # ---------------------------------------------------------------------------

  # With the two versions, a new connection of the pool that selects HTTP/2
  # becomes the shared connection of the origin. Its time limit comes from
  # the connect of the pool.
  describe "a connection of the pool that selects HTTP/2" do
    setup do
      use_protocols([:http1, :http2])
      context = listen(:ssl)
      Map.put(context, :origin, {:https, "localhost", context.port})
    end

    # A request and its response on a new connection, whose server does
    # not acknowledge. At the end, the connection is the shared connection
    # of the origin, and its slot went back to the pool.
    defp shared_connection(context) do
      pool = Pool.get(context.origin)
      :erlang.trace(pool, true, [:receive])
      promise = fetch(context.base <> "/first")
      server = accept(context)
      assert [{:headers, 1, _block, true, true, nil, nil}] = read(server, 1)
      write(server, [{:settings, []}, {:headers, 1, @ok, true, true, nil, nil}])
      assert read(server, 1) == [:settings_ack]
      assert await(promise).status == 200
      assert_receive {:trace, ^pool, :receive, {:checkin, _slot, :closed}}, 5_000
      :erlang.trace(pool, false, [:receive])
      assert %{idle: [], slots: slots} = :sys.get_state(pool)
      assert slots == %{}

      mux = Multiplex.lookup(context.origin)
      assert %HTTP2{settings_deadline: deadline} = :sys.get_state(mux).conn
      assert is_integer(deadline)
      {mux, server}
    end

    test "gives the error to its request, and the next request uses a new connection",
         context do
      {mux, server} = shared_connection(context)
      monitor = Process.monitor(mux)
      :sys.replace_state(mux, &%{&1 | conn: expire(&1.conn)})

      # The request goes on the shared connection. The message of the
      # server has no acknowledgement, and no response.
      promise = fetch(context.base <> "/second")
      assert [{:headers, 3, _block, true, true, nil, nil}] = read(server, 1)
      write(server, [{:ping, false, "12345678"}])

      assert [{:ping, true, "12345678"}, {:goaway, 0, :settings_timeout, text}] =
               read(server, 2)

      assert closed?(server)
      assert %TypeError{cause: {:http2, {:settings_timeout, ^text}}} = catch_exit(await(promise))
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000

      # The next request: a new connection, whose server acknowledges.
      promise = fetch(context.base <> "/third")
      server = accept(context)
      assert [{:headers, 1, _block, true, true, nil, nil}] = read(server, 1)
      write(server, [{:settings, []}, :settings_ack, {:headers, 1, @ok, true, true, nil, nil}])
      assert await(promise).status == 200
      assert Multiplex.lookup(context.origin) not in [nil, mux]
    end

    test "closes when a message with no acknowledgement comes while it has no stream", context do
      {mux, server} = shared_connection(context)
      monitor = Process.monitor(mux)
      :sys.replace_state(mux, &%{&1 | conn: expire(&1.conn)})

      write(server, [{:ping, false, "12345678"}])

      assert [{:ping, true, "12345678"}, {:goaway, 0, :settings_timeout, _text}] =
               read(server, 2)

      assert closed?(server)
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      assert Multiplex.lookup(context.origin) == nil
    end

    test "stays after an acknowledgement that comes while it has no stream", context do
      {mux, server} = shared_connection(context)
      write(server, [:settings_ack, {:ping, false, "12345678"}])
      assert read(server, 1) == [{:ping, true, "12345678"}]
      assert %HTTP2{settings_deadline: nil} = :sys.get_state(mux).conn

      # The next request uses the connection.
      promise = fetch(context.base <> "/second")
      assert [{:headers, 3, _block, true, true, nil, nil}] = read(server, 1)
      write(server, [{:headers, 3, @ok, true, true, nil, nil}])
      assert await(promise).status == 200
    end
  end
end
