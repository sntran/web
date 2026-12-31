defmodule Web.Dispatcher.HTTPConnectionsTest do
  # The connections of `Web.Dispatcher.HTTP`: the pool of an origin, the
  # shared HTTP/2 connection, and the network side of a request. The tests
  # stop processes at a known time and change the settings, thus they do
  # not run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.BanditServer
  alias Web.Test.Poll
  alias Web.Test.Signals

  @moduletag capture_log: true

  @ssl_directory Path.expand("../../support/ssl", __DIR__)

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    def call(conn, options) do
      {:ok, body, conn} = read_body(conn, length: 100_000_000)
      route(conn.request_path, conn, body, Keyword.fetch!(options, :test))
    end

    # The handler waits until the test releases it.
    defp route("/hold", conn, _body, test) do
      send(test, {:held, self()})

      receive do
        :release -> send_resp(conn, 200, "held")
        :close -> conn |> put_resp_header("connection", "close") |> send_resp(200, "closed")
      end
    end

    defp route("/size", conn, body, _test), do: send_resp(conn, 200, "#{byte_size(body)}")

    defp route("/echo-path" <> _rest, conn, _body, _test),
      do: send_resp(conn, 200, conn.request_path)

    defp route("/echo-header", conn, _body, _test),
      do: send_resp(conn, 200, conn |> get_req_header("x-test") |> Enum.join(", "))

    defp route("/big", conn, _body, _test), do: send_resp(conn, 200, :binary.copy("x", 5_000_000))

    defp route("/big-redirect", conn, _body, _test) do
      conn |> put_resp_header("location", "/") |> send_resp(302, :binary.copy("r", 100_000))
    end

    defp route(_path, conn, _body, _test), do: send_resp(conn, 200, "ok")
  end

  defp start_server(options \\ []) do
    options =
      [plug: {Server, test: self()}, scheme: :http, port: 0, startup_log: false]
      |> Keyword.merge(options)

    id = make_ref()
    {:ok, server} = start_supervised({BanditServer, options}, id: id)
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    scheme = Keyword.fetch!(options, :scheme)
    %{server: id, pid: server, port: port, base: "#{scheme}://localhost:#{port}"}
  end

  # The acceptor of a server: `Web.Test.BanditServer` starts one.
  defp acceptor(%{pid: server}) do
    pool = ThousandIsland.Server.acceptor_pool_supervisor_pid(server)

    [acceptor] =
      for {_id, supervisor, :supervisor, _modules} <- Supervisor.which_children(pool),
          {:acceptor, pid, :worker, _modules} <- Supervisor.which_children(supervisor),
          do: pid

    acceptor
  end

  defp start_tls_server(options) do
    start_server(
      [
        scheme: :https,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem")
      ] ++ options
    )
  end

  # The server closes a connection for new streams after one request. A
  # second stream that the client opens before the GOAWAY of the server
  # comes is refused: the test expects it, thus the server does not log
  # it.
  defp refuse_second_stream do
    [http_2_options: [max_requests: 1], http_options: [log_protocol_errors: false]]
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

  defp trust_test_authority(protocols) do
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    use_protocols(protocols)
  end

  defp origin(port, scheme \\ :http), do: {scheme, "localhost", port}
  defp pool(%{port: port}), do: Pool.get(origin(port))
  defp idle(pool), do: :sys.get_state(pool).idle
  defp slots(pool), do: map_size(:sys.get_state(pool).slots)
  defp waiting(pool), do: :queue.len(:sys.get_state(pool).waiting)

  defp held(count) do
    for _index <- 1..count do
      assert_receive {:held, pid}, 5_000
      pid
    end
  end

  defp queue_length(pid), do: elem(Process.info(pid, :message_queue_len), 1)

  # The port of the socket that a process owns.
  defp port_of(pid) do
    Enum.find(:erlang.ports(), &(Port.info(&1, :connected) == {:connected, pid}))
  end

  # The binaries of iodata.
  defp parts(binary) when is_binary(binary), do: [binary]
  defp parts([head | tail]), do: parts(head) ++ parts(tail)
  defp parts([]), do: []

  defp exchange(pid) do
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    :proplists.get_value({Exchange, :state}, dictionary)
  end

  # The 25 connections of the origin are in use.
  defp fill(context) do
    busy = for _index <- 1..25, do: fetch(context.base <> "/hold")
    {busy, held(25)}
  end

  defp finish(busy, handlers) do
    for handler <- handlers, do: send(handler, :release)
    for promise <- busy, do: assert(await(promise).status == 200)
  end

  describe "the pool of an origin" do
    setup do
      start_server()
    end

    test "gives a free connection to a request that waits", context do
      {busy, [first | rest]} = fill(context)
      pool = pool(context)
      assert slots(pool) == 25

      waiting = fetch(context.base <> "/")
      Poll.eventually(fn -> waiting(pool) == 1 end)

      send(first, :release)
      assert await(Response.text(await(waiting))) == "ok"

      finish(tl(busy), rest)
      Poll.eventually(fn -> length(idle(pool)) == 25 and slots(pool) == 0 end)
    end

    test "stops the wait of an aborted request", context do
      {busy, handlers} = fill(context)
      pool = pool(context)
      controller = AbortController.new()

      waiting = fetch(context.base <> "/", signal: controller.signal)
      Poll.eventually(fn -> waiting(pool) == 1 end)
      AbortController.abort(controller, :stop)

      assert catch_exit(await(waiting)) == :stop
      assert waiting(pool) == 0
      finish(busy, handlers)
    end

    test "removes a request whose process stops while it waits", context do
      {busy, handlers} = fill(context)
      pool = pool(context)

      waiting = fetch(context.base <> "/")
      Poll.eventually(fn -> waiting(pool) == 1 end)
      Process.exit(waiting.pid, :kill)

      Poll.eventually(fn -> waiting(pool) == 0 end)
      finish(busy, handlers)
    end

    test "gets back a connection that it gave to a request that aborted", context do
      {busy, [first | rest]} = fill(context)
      pool = pool(context)
      controller = AbortController.new()
      waiting = fetch(context.base <> "/", signal: controller.signal)
      Poll.eventually(fn -> waiting(pool) == 1 end)

      # The abort is in the mailbox before the connection.
      :erlang.suspend_process(waiting.pid)
      AbortController.abort(controller, :stop)
      Poll.eventually(fn -> queue_length(waiting.pid) > 0 end)
      count = queue_length(waiting.pid)
      send(first, :release)
      Poll.eventually(fn -> queue_length(waiting.pid) > count end)
      :erlang.resume_process(waiting.pid)

      assert catch_exit(await(waiting)) == :stop
      Poll.eventually(fn -> length(idle(pool)) == 1 and waiting(pool) == 0 end)
      finish(tl(busy), rest)
    end

    test "gets back a slot that it gave to a request that aborted", context do
      {busy, [first | rest]} = fill(context)
      pool = pool(context)
      controller = AbortController.new()
      waiting = fetch(context.base <> "/", signal: controller.signal)
      Poll.eventually(fn -> waiting(pool) == 1 end)

      :erlang.suspend_process(waiting.pid)
      AbortController.abort(controller, :stop)
      Poll.eventually(fn -> queue_length(waiting.pid) > 0 end)
      count = queue_length(waiting.pid)

      # The connection of the first request closes: the slot goes to the
      # request that waits.
      send(first, :close)
      Poll.eventually(fn -> queue_length(waiting.pid) > count end)
      :erlang.resume_process(waiting.pid)

      assert catch_exit(await(waiting)) == :stop
      Poll.eventually(fn -> slots(pool) == 24 end)
      finish(tl(busy), rest)
    end

    test "does not give an idle connection whose socket closed", context do
      assert await(fetch(context.base <> "/")).status == 200
      pool = pool(context)
      Poll.eventually(fn -> length(idle(pool)) == 1 end)

      [conn] = idle(pool)
      :erlang.port_close(Conn.get_socket(conn))

      assert await(Response.text(await(fetch(context.base <> "/")))) == "ok"
      Poll.eventually(fn -> length(idle(pool)) == 1 and idle(pool) != [conn] end)
    end

    test "does not keep a connection whose socket closed on its way back", context do
      promise = fetch(context.base <> "/hold")
      [handler] = held(1)
      pool = pool(context)
      port = port_of(promise.pid)

      :erlang.suspend_process(pool)
      send(handler, :release)
      Poll.eventually(fn -> Port.info(port, :connected) == {:connected, pool} end)
      :erlang.port_close(port)
      :erlang.resume_process(pool)

      assert await(promise).status == 200
      Poll.eventually(fn -> idle(pool) == [] and slots(pool) == 0 end)
    end

    test "sends the request again on a new connection when the socket of an idle one closed",
         context do
      {busy, [first | rest]} = fill(context)
      pool = pool(context)
      waiting = fetch(context.base <> "/")
      Poll.eventually(fn -> waiting(pool) == 1 end)

      # The pool gives the connection, and its socket closes before the
      # request is on it.
      :erlang.suspend_process(waiting.pid)
      send(first, :release)
      Poll.eventually(fn -> port_of(waiting.pid) != nil end)
      :erlang.port_close(port_of(waiting.pid))
      :erlang.resume_process(waiting.pid)

      send(hd(rest), :release)
      assert await(Response.text(await(waiting))) == "ok"
      finish(tl(tl(busy)), tl(rest))
    end

    # The server did not get the request: no byte of it went on the
    # network. Thus a request with a method that is not idempotent goes
    # again also (RFC 9110, section 9.2.2).
    test "sends a POST request again when the socket of an idle connection closed before it",
         context do
      {busy, [first | rest]} = fill(context)
      pool = pool(context)
      waiting = fetch(context.base <> "/size", method: "POST", body: "data")
      Poll.eventually(fn -> waiting(pool) == 1 end)

      :erlang.suspend_process(waiting.pid)
      send(first, :release)
      Poll.eventually(fn -> port_of(waiting.pid) != nil end)
      :erlang.port_close(port_of(waiting.pid))
      :erlang.resume_process(waiting.pid)

      send(hd(rest), :release)
      assert await(Response.text(await(waiting))) == "4"
      finish(tl(tl(busy)), tl(rest))
    end

    test "gives back a connection that came after the abort of the request that waited",
         context do
      {busy, [first | rest]} = fill(context)
      pool = pool(context)
      controller = AbortController.new()
      waiting = fetch(context.base <> "/", signal: controller.signal)
      Poll.eventually(fn -> waiting(pool) == 1 end)

      # The abort comes first, then the connection that the pool gives to
      # the request: the request gives the connection back.
      :erlang.suspend_process(waiting.pid)
      AbortController.abort(controller, :stop)
      send(first, :release)

      Poll.eventually(fn ->
        {:messages, messages} = Process.info(waiting.pid, :messages)
        Enum.any?(messages, &match?({_slot, {:conn, _conn}}, &1))
      end)

      :erlang.resume_process(waiting.pid)
      assert catch_exit(await(waiting)) == :stop
      Poll.eventually(fn -> length(idle(pool)) == 1 end)
      finish(tl(busy), rest)
    end

    test "stops the connect of an aborted request, and gets back its slot" do
      # The server accepts the connection, and does not answer: the TLS
      # connect waits.
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      spawn_link(fn -> silent_server(listener) end)

      controller = AbortController.new()
      promise = fetch("https://localhost:#{port}/", signal: controller.signal)
      pool = Pool.get(origin(port, :https))
      Poll.eventually(fn -> slots(pool) == 1 end)

      AbortController.abort(controller, :stop)
      assert catch_exit(await(promise)) == :stop
      Poll.eventually(fn -> slots(pool) == 0 end)
    end

    test "removes the idle connections that the server closes", _context do
      context = start_server(thousand_island_options: [read_timeout: 200])
      promises = for _index <- 1..2, do: fetch(context.base <> "/hold")
      for handler <- held(2), do: send(handler, :release)
      for promise <- promises, do: assert(await(promise).status == 200)

      pool = pool(context)
      Poll.eventually(fn -> length(idle(pool)) == 2 end)

      # A message with no use has no effect.
      send(pool, :no_use)
      assert length(idle(pool)) == 2

      Poll.eventually(fn -> idle(pool) == [] end)
    end

    # A request of the origin, and the return of its connection to the
    # pool: the process of the request gives the connection back after the
    # promise settles.
    defp fetch_and_checkin(context) do
      pool = pool(context)
      :erlang.trace(pool, true, [:receive])
      assert await(fetch(context.base <> "/")).status == 200
      assert_receive {:trace, ^pool, :receive, {:checkin, _slot, _conn}}, 2_000
      :erlang.trace(pool, false, [:receive])
      pool
    end

    # The setting `:pool_idle_timeout`: the pool reads it when it starts.
    test "closes an idle connection after the idle time, and stops when nothing uses it",
         context do
      set_env(:pool_idle_timeout, 200)
      pool = fetch_and_checkin(context)
      pool_monitor = Process.monitor(pool)
      [conn] = idle(pool)
      socket_monitor = :erlang.monitor(:port, Conn.get_socket(conn))

      assert_receive {:DOWN, ^socket_monitor, :port, _port, _reason}, 2_000
      assert_receive {:DOWN, ^pool_monitor, :process, ^pool, :normal}, 2_000
      assert Registry.lookup(Web.Dispatcher.HTTP.Registry, {Pool, origin(context.port)}) == []

      # The next request of the origin starts a new pool.
      assert await(fetch(context.base <> "/")).status == 200
      refute pool(context) == pool
    end

    test "with the idle time :infinity, keeps its idle connections and its process", context do
      set_env(:pool_idle_timeout, :infinity)
      pool = fetch_and_checkin(context)
      assert %{stop_timer: nil, idle: [conn]} = :sys.get_state(pool)
      assert Conn.get_private(conn, :web_idle_timer) == nil

      # The next request uses the idle connection.
      assert fetch_and_checkin(context) == pool
      assert %{stop_timer: nil, idle: [next]} = :sys.get_state(pool)
      assert Conn.get_socket(next) == Conn.get_socket(conn)
    end

    # The server sends bytes with no request while the connection is idle,
    # or closes it, and the pool gives the connection to a request before
    # it handles the message of the socket: the bytes are not the response
    # of that request. The pool does not handle its messages while the test
    # suspends it.
    for {name, action} <- [
          {"bytes that the server sent with no request", :send},
          {"a close", :close}
        ] do
      test "does not give a connection with #{name}" do
        set_env(:receive_timeout, 5_000)

        {:ok, listener} =
          :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

        {:ok, port} = :inet.port(listener)
        test = self()

        server =
          spawn_link(fn ->
            {:ok, first} = :gen_tcp.accept(listener)
            {:ok, _request} = :gen_tcp.recv(first, 0)
            :ok = :gen_tcp.send(first, "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nfirst")

            receive do: ({^test, :stale} -> :ok)

            case unquote(action) do
              :send -> :gen_tcp.send(first, "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nstale")
              :close -> :gen_tcp.close(first)
            end

            {:ok, second} = :gen_tcp.accept(listener)
            {:ok, _request} = :gen_tcp.recv(second, 0)
            :ok = :gen_tcp.send(second, "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nfresh")
            receive do: ({^test, :end} -> :ok)
          end)

        url = "http://localhost:#{port}/"
        pool = Pool.get(origin(port))
        :erlang.trace(pool, true, [:receive])
        assert await(Response.text(await(fetch(url)))) == "first"
        assert_receive {:trace, ^pool, :receive, {:checkin, _slot, _conn}}, 2_000
        assert [_conn] = idle(pool)

        :ok = :sys.suspend(pool)
        promise = fetch(url)
        assert_receive {:trace, ^pool, :receive, {:checkout, _pid, _slot}}, 2_000
        send(server, {test, :stale})

        assert_receive {:trace, ^pool, :receive, message}
                       when elem(message, 0) in [:tcp, :tcp_closed],
                       2_000

        :erlang.trace(pool, false, [:receive])
        :ok = :sys.resume(pool)

        assert await(Response.text(await(promise))) == "fresh"
        send(server, {test, :end})
      end
    end

    # A pool stops when its stop timer ends: the message of the timer can
    # come before the request of a fetch. The process of the request gets
    # the stop from its monitor, and asks again: the next pool answers. The
    # pool does not handle its messages while the test suspends it.
    test "gives a connection to a request that came after its stop", context do
      pool = pool(context)
      %{stop_timer: timer} = :sys.get_state(pool)
      monitor = Process.monitor(pool)
      :ok = :sys.suspend(pool)
      :erlang.trace(pool, true, [:receive])
      send(pool, {:timeout, timer, :stop})
      promise = fetch(context.base <> "/")
      assert_receive {:trace, ^pool, :receive, {:checkout, _pid, _slot}}, 2_000
      :erlang.trace(pool, false, [:receive])

      :ok = :sys.resume(pool)
      assert_receive {:DOWN, ^monitor, :process, ^pool, :normal}, 2_000
      assert await(Response.text(await(promise))) == "ok"
      refute pool(context) == pool
    end
  end

  describe "the wait for a connection of the pool" do
    setup do
      start_server()
    end

    test "has the limit of the setting pool_timeout, 300000 ms by default", context do
      set_env(:pool_timeout, 1)
      Application.delete_env(:web, :pool_timeout)
      assert Web.Application.pool_timeout() == 300_000

      for value <- [0, -1, 1.5, "300", :none] do
        Application.put_env(:web, :pool_timeout, value)

        assert %TypeError{cause: %ArgumentError{message: message}} =
                 catch_exit(await(fetch(context.base <> "/")))

        assert message ==
                 "The setting :pool_timeout of :web must be a positive integer or " <>
                   ":infinity, got: #{inspect(value)}"
      end

      # A request that gets a connection at once does not wait.
      Application.put_env(:web, :pool_timeout, :infinity)
      assert await(Response.text(await(fetch(context.base <> "/")))) == "ok"

      # A request on the shared HTTP/2 connection does not use the pool,
      # and the setting is checked also.
      use_protocols([:http2])
      Application.put_env(:web, :pool_timeout, 0)
      assert %TypeError{cause: %ArgumentError{}} = catch_exit(await(fetch(context.base <> "/")))
    end

    test "rejects a request at the limit, and the pool removes it", context do
      set_env(:pool_timeout, 50)
      {busy, handlers} = fill(context)
      pool = pool(context)

      waiting = fetch(context.base <> "/")

      assert %TypeError{cause: :pool_timeout, message: message} = catch_exit(await(waiting))
      assert message == "fetch failed: no connection of the pool of the origin was free in time"
      assert waiting(pool) == 0
      assert slots(pool) == 25
      finish(busy, handlers)
    end

    # The pool gives a slot for a new connection: the wait ends, and the
    # connect has its own limit, the setting `:connect_timeout`. The test
    # suspends the acceptor of the server, thus the TLS handshake waits.
    test "ends when the request gets a slot for a new connection" do
      trust_test_authority([:http1])
      set_env(:pool_timeout, 60_000)
      context = start_tls_server([])
      {busy, [first | rest]} = fill(context)
      pool = Pool.get(origin(context.port, :https))
      waiting = fetch(context.base <> "/")
      Poll.eventually(fn -> waiting(pool) == 1 end)
      assert %{phase: :checkout, deadline: deadline} = exchange(waiting.pid)
      assert is_integer(deadline)

      acceptor = acceptor(context)
      :erlang.suspend_process(acceptor)
      send(first, :close)
      Poll.eventually(fn -> exchange(waiting.pid).phase == :connect end)
      assert exchange(waiting.pid).deadline == :infinity
      :erlang.resume_process(acceptor)

      assert await(Response.text(await(waiting))) == "ok"
      finish(busy, rest)
    end

    # The pool gives a connection to the request after the end of its
    # wait, and before it gets the cancel: the request gives the connection
    # back. The pool does not handle its messages while the test suspends
    # it. The test also suspends the request until the connection is in the
    # mailbox of the pool: thus the cancel comes after the connection. The
    # time limit of the wait is long: the test must suspend the request
    # before the end of the limit, also on a busy machine.
    test "gives back a connection that came after the end of the wait", context do
      set_env(:pool_timeout, 1_000)
      {busy, [first | rest]} = fill(context)
      pool = pool(context)

      # A trace of the messages of the pool tells when each message is in
      # its mailbox.
      :ok = :sys.suspend(pool)
      session = :trace.session_create(:pool_messages, self(), [])

      {waiting, request} =
        try do
          1 = :trace.process(session, pool, true, [:receive])
          waiting = fetch(context.base <> "/")
          request = waiting.pid
          assert_receive {:trace, ^pool, :receive, {:checkout, ^request, _slot}}, 5_000
          :erlang.suspend_process(request)
          send(first, :release)
          assert_receive {:trace, ^pool, :receive, {:checkin, _slot, _conn}}, 5_000
          :erlang.resume_process(request)
          assert_receive {:trace, ^pool, :receive, {:cancel, ^request, _slot}}, 5_000
          {waiting, request}
        after
          :trace.session_destroy(session)
        end

      assert {:messages,
              [{:checkout, ^request, slot}, {:checkin, _slot, _conn}, {:cancel, ^request, slot}]} =
               Process.info(pool, :messages)

      :ok = :sys.resume(pool)

      assert %TypeError{cause: :pool_timeout} = catch_exit(await(waiting))

      Poll.eventually(fn ->
        length(idle(pool)) == 1 and waiting(pool) == 0 and slots(pool) == 24
      end)

      finish(tl(busy), rest)
    end

    # The pool stops with a reason that is not `:normal`, for example at the
    # stop of the application, while a request waits: the request rejects
    # with a `TypeError`, and its process does not fail.
    test "rejects a request when the pool stops with a failure", context do
      {busy, handlers} = fill(context)
      pool = pool(context)
      waiting = fetch(context.base <> "/")
      Poll.eventually(fn -> waiting(pool) == 1 end)

      Process.exit(pool, :shutdown)

      assert %TypeError{cause: {:connection_process_stopped, :shutdown}} =
               catch_exit(await(waiting))

      # The process of the request keeps the outcome for the linger time.
      assert Process.alive?(waiting.pid)
      finish(busy, handlers)
    end
  end

  describe "a request on a connection of the pool" do
    setup do
      start_server()
    end

    test "closes the connection of a redirect with a large body, and follows it", context do
      # With no compression, the body of the redirect is larger than the
      # limit.
      identity = [{"accept-encoding", "identity"}]
      response = await(fetch(context.base <> "/big-redirect", headers: identity))
      assert {response.status, response.redirected} == {200, true}
      assert await(Response.text(response)) == "ok"
    end

    test "decodes a compressed body that expands much only as the reader takes it", context do
      # The server compresses the 5 MB of the body to a few KB.
      response = await(fetch(context.base <> "/big"))
      {:held, process} = response.body.lazy.source
      Poll.eventually(fn -> exchange(process).received? end)

      {:dictionary, dictionary} = Process.info(process, :dictionary)
      assert :proplists.get_value({Exchange, :inflight}, dictionary) < 200_000
      assert byte_size(await(Response.text(response))) == 5_000_000
    end

    test "keeps no small piece of the body as a part of a large message of the socket" do
      # Each chunk has 65 bytes of data after a chunk extension of 4 KiB: a
      # message of the socket has much more extension than data.
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      data = :binary.copy("d", 65)
      chunk = "41;a=" <> :binary.copy("e", 4_096) <> "\r\n" <> data <> "\r\n"
      count = 1_200
      test = self()

      # The last chunk goes when the test tells it: the request stops to
      # read its socket before the end of the body.
      server =
        spawn_link(fn ->
          {:ok, socket} = :gen_tcp.accept(listener)
          {:ok, _request} = :gen_tcp.recv(socket, 0)
          :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n")
          for _index <- 1..count, do: :ok = :gen_tcp.send(socket, chunk)

          receive do
            {^test, :end} -> :ok = :gen_tcp.send(socket, "0\r\n\r\n")
          end

          # The server reads until the client closes the connection.
          {:error, :closed} = :gen_tcp.recv(socket, 0)
        end)

      response = await(fetch("http://localhost:#{port}/"))
      {:held, process} = response.body.lazy.source
      Poll.eventually(fn -> exchange(process).paused? end)

      # The binaries of the process, less the binaries of the line that the
      # parser did not finish: the pieces have 4 times their size at most.
      :erlang.garbage_collect(process)
      {:binary, binaries} = Process.info(process, :binary)
      kept = binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      %{buffer: buffer, tail: tail} = exchange(process).conn.request.parser

      line = Enum.sum(for part <- parts([buffer | tail]), do: :binary.referenced_byte_size(part))

      {:dictionary, dictionary} = Process.info(process, :dictionary)
      inflight = :proplists.get_value({Exchange, :inflight}, dictionary)
      assert inflight >= 65_536
      assert kept - line <= 4 * inflight + 65_536

      send(server, {test, :end})
      assert byte_size(await(Response.text(response))) == count * 65
    end

    test "gives a full compressed body when the socket closes after the end", context do
      # The full body came. The decoder keeps it until the reader takes it.
      response = await(fetch(context.base <> "/big"))
      {:held, process} = response.body.lazy.source
      Poll.eventually(fn -> exchange(process).received? end)

      :erlang.port_close(port_of(process))
      assert byte_size(await(Response.text(response))) == 5_000_000
    end

    test "fails when the socket closes while the body waits for a reader", context do
      response = await(fetch(context.base <> "/big", headers: [{"accept-encoding", "identity"}]))
      {:held, process} = response.body.lazy.source
      Poll.eventually(fn -> exchange(process).paused? end)

      :erlang.port_close(port_of(process))

      # The cause is the reason of the socket.
      assert %TypeError{message: "The response body is not complete.", cause: :einval} =
               catch_exit(await(Response.text(response)))
    end

    test "fails when the socket closes while the request body goes", context do
      test = self()
      gate = make_ref()

      # The source gives the second chunk when the test lets it.
      chunks =
        Stream.map(1..2, fn index ->
          if index == 2 do
            send(test, {:second, gate, self()})

            receive do
              {^gate, :go} -> :ok
            end
          end

          "chunk"
        end)

      promise =
        fetch(context.base <> "/size",
          method: "POST",
          body: ReadableStream.from(chunks),
          duplex: "half"
        )

      assert_receive {:second, ^gate, source}, 2_000
      :erlang.port_close(port_of(promise.pid))
      send(source, {gate, :go})

      assert %TypeError{message: "fetch failed: the connection closed"} =
               catch_exit(await(promise))
    end

    test "sends a header value with bytes over 0x7E with no change", context do
      response = await(fetch(context.base <> "/echo-header", headers: [{"x-test", "é"}]))
      assert await(Response.text(response)) == "é"
    end

    test "sends the path of the URL with no change", context do
      response = await(fetch(context.base <> "/echo-path/a|b"))
      assert await(Response.text(response)) == "/echo-path/a|b"
    end
  end

  describe "a connection that the server closes after it was idle" do
    # The server answers the first request on a connection, and closes the
    # connection when it gets the second. Then it answers the second request
    # on a new connection.
    defp closing_server do
      test = self()

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, first} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(first, 0)
        :ok = :gen_tcp.send(first, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst")
        {:ok, _request} = :gen_tcp.recv(first, 0)
        :gen_tcp.close(first)

        {:ok, second} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(second, 0)
        # The message comes before the response, thus the test has it when
        # it has the response.
        send(test, :answered)
        :ok = :gen_tcp.send(second, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond")
        read_until_closed(second)
      end)

      "http://localhost:#{port}/"
    end

    # The server keeps the connection open until the client closes it.
    defp read_until_closed(socket) do
      case :gen_tcp.recv(socket, 0) do
        {:ok, _data} -> read_until_closed(socket)
        {:error, _reason} -> :ok
      end
    end

    # The first fetch, until its connection is back in the pool: the next
    # request gets that connection. The process of the request can give the
    # connection back after the promise settles: the test then waits for
    # the message of the return.
    defp fetch_first(url) do
      promise = fetch(url)
      pid = promise.pid
      :erlang.trace(pid, true, [:send])
      assert await(Response.text(await(promise))) == "first"
      pool = Pool.get(origin(URI.parse(url).port))

      if idle(pool) == [] do
        assert_receive {:trace, ^pid, :send, {:checkin, _slot, _conn}, ^pool}, 5_000
        assert [_conn] = idle(pool)
      end
    end

    test "gets the request again on a new connection" do
      url = closing_server()
      fetch_first(url)
      assert await(Response.text(await(fetch(url)))) == "second"
      assert_received :answered
    end

    # RFC 9110, section 9.2.2: the server can have done the request that it
    # read before its close. POST is not idempotent: the request does not
    # go again, and the fetch rejects with a network error.
    test "does not send a request with a method that is not idempotent again" do
      url = closing_server()
      fetch_first(url)

      assert %TypeError{cause: :closed} =
               catch_exit(await(fetch(url, method: "POST", body: "data")))
    end

    # The server answers the first request on a connection, and answers
    # the second with bytes that are no response. It answers a request on a
    # new connection.
    defp bad_answer_server do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, first} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(first, 0)
        :ok = :gen_tcp.send(first, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst")
        {:ok, _request} = :gen_tcp.recv(first, 0)
        :ok = :gen_tcp.send(first, "no response\r\n\r\n")

        {:ok, second} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(second, 0)
        :ok = :gen_tcp.send(second, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond")
        read_until_closed(second)
      end)

      "http://localhost:#{port}/"
    end

    # The server got the request: only a socket that closed lets the
    # request go again.
    test "does not send a request again after an error of the protocol" do
      url = bad_answer_server()
      fetch_first(url)

      assert %TypeError{cause: {:http1, :invalid_status_line}} = catch_exit(await(fetch(url)))
    end

    test "does not send a body from a stream again" do
      url = closing_server()
      fetch_first(url)

      # The reason of the error depends on the time of the close: the client
      # can see it when it sends the body (for example `:einval`), or when it
      # reads the response (`:closed`). A request that goes again gets the
      # answer "second" and does not fail.
      body = ReadableStream.from(["one", "two"])
      error = catch_exit(await(fetch(url, method: "POST", body: body, duplex: "half")))
      assert %TypeError{cause: cause} = error
      assert Conn.socket_error?(cause)
    end
  end

  describe "a response whose body ends before the promise settles" do
    # The server answers when the test releases it, with the full response
    # in one write. Then it keeps the connection open.
    defp held_server do
      test = self()

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(socket, 0)
        send(test, {:held, self()})
        receive do: (:release -> :ok)
        :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        read_until_closed(socket)
      end)

      "http://localhost:#{port}/"
    end

    # The messages that the traced process sent, in their sequence, until
    # it gives its connection back to the pool. The waiter can get the
    # response before the process sends the connection: the function waits
    # for that message.
    defp sent_messages(pid) do
      receive do
        {:trace, ^pid, :send, {:checkin, _slot, _conn} = message, _to} -> [message]
        {:trace, ^pid, :send, message, _to} -> [message | sent_messages(pid)]
        {:trace, ^pid, _event, _message} -> sent_messages(pid)
      after
        5_000 -> flunk("the process of the request did not give its connection back")
      end
    end

    # The return of the socket does not delay the response.
    test "settles the promise before it gives its connection back to the pool" do
      promise = fetch(held_server())
      assert_receive {:held, server}

      # The process of the request gets the subscription of the waiter
      # before the response: the promise settles when the body ends.
      pid = promise.pid
      :erlang.trace(pid, true, [:send, :receive])
      waiter = Task.async(fn -> await(promise) end)
      # An await asks for the stack of a rejection also.
      assert_receive {:trace, ^pid, :receive, {:subscribe, _ref, :stack}}
      send(server, :release)
      assert Task.await(waiter).status == 200

      steps =
        for message <- sent_messages(pid),
            step = step(message),
            step != nil,
            do: step

      assert steps == [:settle, :checkin]
    end

    defp step({:checkin, _slot, _conn}), do: :checkin
    defp step({:web_promise, _ref, _outcome, _stack}), do: :settle
    defp step(_message), do: nil
  end

  # The window of HTTP/2 is 65_535 bytes at the start of a connection.
  describe "the HTTP/2 connection of a TLS origin with the two versions" do
    setup do
      trust_test_authority([:http1, :http2])
      start_tls_server([])
    end

    test "sends a body from memory that is larger than the window", context do
      body = :binary.copy("b", 200_000)
      response = await(fetch(context.base <> "/size", method: "POST", body: body))
      assert {response.status_text, await(Response.text(response))} == {"", "200000"}
    end

    # The connection does not go back to the pool: it is the shared
    # connection of the origin, and the next request uses it.
    test "is the shared connection of the origin", context do
      assert await(fetch(context.base <> "/")).status == 200
      mux = Multiplex.lookup(origin(context.port, :https))
      assert %{conn: %HTTP2{}} = :sys.get_state(mux)
      assert idle(Pool.get(origin(context.port, :https))) == []

      assert await(fetch(context.base <> "/")).status == 200
      assert Multiplex.lookup(origin(context.port, :https)) == mux
    end

    test "sends a body from a stream that is larger than the window", context do
      body = ReadableStream.from([:binary.copy("a", 100_000), :binary.copy("b", 100_000)])

      response =
        await(fetch(context.base <> "/size", method: "POST", body: body, duplex: "half"))

      assert await(Response.text(response)) == "200000"
    end
  end

  describe "a connection that the server closes for new streams" do
    test "goes away, and the next request uses a new one" do
      trust_test_authority([:http1, :http2])
      context = start_tls_server(refuse_second_stream())

      for _index <- 1..3 do
        assert await(Response.text(await(fetch(context.base <> "/")))) == "ok"
      end
    end
  end

  describe "the shared HTTP/2 connection" do
    setup do
      use_protocols([:http2])
      start_server()
    end

    defp multiplex(context), do: Multiplex.get(origin(context.port))

    test "cancels the stream of an aborted request", context do
      controller = AbortController.new()
      promise = fetch(context.base <> "/hold", signal: controller.signal)
      [handler] = held(1)
      mux = multiplex(context)
      assert map_size(:sys.get_state(mux).entries) == 1

      AbortController.abort(controller, :stop)
      assert catch_exit(await(promise)) == :stop
      Poll.eventually(fn -> :sys.get_state(mux).entries == %{} end)
      send(handler, :release)

      # A message with no use has no effect.
      send(mux, :no_use)
      assert await(fetch(context.base <> "/")).status == 200
    end

    test "cancels the stream of a request whose process stops", context do
      promise = fetch(context.base <> "/hold")
      [handler] = held(1)
      mux = multiplex(context)

      Process.exit(promise.pid, :kill)
      Poll.eventually(fn -> :sys.get_state(mux).entries == %{} end)
      send(handler, :release)
    end

    test "gives an error to each request when the connection closes", context do
      promise = fetch(context.base <> "/hold")
      [_handler] = held(1)
      mux = multiplex(context)
      ref = Signals.monitor(mux)

      :ok = stop_supervised(context.server)
      assert %TypeError{} = catch_exit(await(promise))
      assert_receive {:DOWN, ^ref, :process, ^mux, :normal}, 2_000
    end

    test "sends a request again on a new connection when its write fails on a closed socket",
         context do
      # A complete response first: the settings of the server come before it
      # on the socket, thus the process of the connection has them, and it
      # gives a new stream to the next request.
      assert await(Response.text(await(fetch(context.base <> "/")))) == "ok"
      held = fetch(context.base <> "/hold")
      [handler] = held(1)
      mux = multiplex(context)
      assert :sys.get_state(mux).ready?
      ref = Process.monitor(mux)

      # The socket closes with no message to the process of the connection:
      # the process still thinks that the connection is open, and the write
      # of the next request fails. The server did not get that request, thus
      # it goes again. The server can have processed the request on the
      # network: it gets the error.
      :erlang.port_close(Conn.get_socket(:sys.get_state(mux).conn))

      assert await(Response.text(await(fetch(context.base <> "/")))) == "ok"
      assert %TypeError{cause: :closed} = catch_exit(await(held))
      assert_receive {:DOWN, ^ref, :process, ^mux, :normal}, 2_000
      send(handler, :release)
    end

    test "gives the error of the process of the connection when it stops", context do
      promise = fetch(context.base <> "/hold")
      [handler] = held(1)

      Process.exit(multiplex(context), :kill)

      assert %TypeError{cause: {:connection_process_stopped, :killed}} =
               catch_exit(await(promise))

      send(handler, :release)
    end

    test "sends a body from memory and from a stream that are larger than the window",
         context do
      body = :binary.copy("m", 200_000)
      response = await(fetch(context.base <> "/size", method: "POST", body: body))
      assert await(Response.text(response)) == "200000"

      stream = ReadableStream.from([:binary.copy("s", 100_000), :binary.copy("t", 100_000)])

      response =
        await(fetch(context.base <> "/size", method: "POST", body: stream, duplex: "half"))

      assert await(Response.text(response)) == "200000"
    end

    test "sends a request that a stopped process of the connection did not take on a new one",
         context do
      # A process with the name of the connection of the origin. It stops
      # with the request in its mailbox.
      test = self()

      fake =
        spawn(fn ->
          key = {Multiplex, origin(context.port)}
          {:ok, _owner} = Registry.register(Web.Dispatcher.HTTP.Registry, key, nil)
          send(test, :registered)

          receive do
            :stop -> :ok
          end
        end)

      # A trace of the messages of the process tells when the request is in
      # its mailbox.
      assert_receive :registered
      session = :trace.session_create(:fake_connection, self(), [])

      promise =
        try do
          1 = :trace.process(session, fake, true, [:receive])
          promise = fetch(context.base <> "/")
          assert_receive {:trace, ^fake, :receive, _request}, 5_000
          promise
        after
          :trace.session_destroy(session)
        end

      send(fake, :stop)

      assert await(Response.text(await(promise))) == "ok"
    end

    test "gives an error to a request whose body cannot go on the connection", context do
      # The frames of the start of the connection come before the request.
      assert await(fetch(context.base <> "/")).status == 200
      mux = multiplex(context)
      test = self()
      gate = make_ref()

      # A second request of the connection, which waits for its response.
      held = fetch(context.base <> "/hold")
      [handler] = held(1)

      # The source gives the second chunk when the test lets it.
      chunks =
        Stream.map(1..2, fn index ->
          if index == 2 do
            send(test, {:second, gate, self()})

            receive do
              {^gate, :go} -> :ok
            end
          end

          "chunk"
        end)

      body = ReadableStream.from(chunks)
      promise = fetch(context.base <> "/size", method: "POST", body: body, duplex: "half")
      assert_receive {:second, ^gate, source}, 2_000

      # When its handler reads the first chunk, the server makes the window
      # of the stream larger. Then the second chunk is the only message of
      # the process of the connection when the socket closes: the process
      # writes it.
      Poll.eventually(fn -> stream_window(mux, promise.pid) > 65_535 end)

      ref = Process.monitor(mux)
      socket = Conn.get_socket(:sys.get_state(mux).conn)
      :erlang.suspend_process(mux)
      send(source, {gate, :go})

      Poll.eventually(fn ->
        match?({:messages, [{:body, _ref, "chunk"}]}, Process.info(mux, :messages))
      end)

      :erlang.port_close(socket)
      :erlang.resume_process(mux)

      # The request gets the error of its write. The other request gets
      # the error of a closed connection.
      assert %TypeError{cause: :closed} = catch_exit(await(promise))
      assert %TypeError{cause: :closed} = catch_exit(await(held))
      assert_receive {:DOWN, ^ref, :process, ^mux, :normal}, 2_000
      send(handler, :release)
    end

    defp stream_window(mux, pid) do
      state = :sys.get_state(mux)
      [entry] = for {_ref, %{pid: ^pid} = entry} <- state.entries, do: entry
      HTTP2.get_window_size(state.conn, {:request, entry.request_ref})
    end

    test "gives its error to a request that it refuses, and stays open for the others" do
      settings = [max_header_list_size: 1_000]
      context = start_server(http_2_options: [default_local_settings: settings])

      # The settings of the server come before the first response.
      assert await(Response.text(await(fetch(context.base <> "/")))) == "ok"
      mux = multiplex(context)
      assert HTTP2.get_server_setting(:sys.get_state(mux).conn, :max_header_list_size) == 1_000

      # The header list is larger than the limit of the server: the
      # connection sends nothing, and the request gets the error.
      value = String.duplicate("a", 2_000)
      promise = fetch(context.base <> "/echo-header", headers: [{"x-test", value}])

      assert %TypeError{cause: {:http2, {:max_header_list_size_exceeded, size, 1_000}}} =
               catch_exit(await(promise))

      assert size > 2_000
      assert :sys.get_state(mux).entries == %{}

      response = await(fetch(context.base <> "/echo-header", headers: [{"x-test", "small"}]))
      assert await(Response.text(response)) == "small"
      assert multiplex(context) == mux
    end

    # A server of the test. It stops the first stream with the error code,
    # and it answers each later stream with the status 200 and the body
    # "again".
    defp refusing_server(code) do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"} = :gen_tcp.recv(socket, 24)
        :ok = :gen_tcp.send(socket, Frame.encode({:settings, []}))
        refuse(socket, code, "")
      end)

      "http://localhost:#{port}/"
    end

    defp refuse(socket, code, buffer) do
      case Frame.decode(buffer, 16_384) do
        {:ok, {:headers, 1, _block, _end_stream?, true, nil, nil}, rest} ->
          :ok = :gen_tcp.send(socket, Frame.encode({:rst_stream, 1, code}))
          refuse(socket, code, rest)

        # The block is the status 200: an index of the static table of
        # HPACK.
        {:ok, {:headers, id, _block, _end_stream?, true, nil, nil}, rest} ->
          head = Frame.encode({:headers, id, <<0x88>>, false, true, nil, nil})
          :ok = :gen_tcp.send(socket, [head, Frame.encode({:data, id, "again", true, nil})])
          refuse(socket, code, rest)

        {:ok, _frame, rest} ->
          refuse(socket, code, rest)

        :more ->
          case :gen_tcp.recv(socket, 0) do
            {:ok, data} -> refuse(socket, code, buffer <> data)
            {:error, _reason} -> :ok
          end
      end
    end

    # RFC 9113, section 8.7: the server did not process a stream that it
    # refused with REFUSED_STREAM.
    test "sends a request again when the server refused its stream" do
      url = refusing_server(:refused_stream)
      assert await(Response.text(await(fetch(url)))) == "again"
    end

    test "gives the error of a stream that the server stopped with a different code" do
      url = refusing_server(:cancel)

      assert %TypeError{cause: {:http2, {:server_closed_request, :cancel}}} =
               catch_exit(await(fetch(url)))
    end

    # Reads the frames of the client until the frame that `fun` accepts,
    # or until the client closes the connection. The result is the bytes
    # after that frame.
    defp read_until(socket, fun, buffer) do
      case Frame.decode(buffer, 16_384) do
        {:ok, frame, rest} ->
          if fun.(frame), do: rest, else: read_until(socket, fun, rest)

        :more ->
          case :gen_tcp.recv(socket, 0) do
            {:ok, data} -> read_until(socket, fun, buffer <> data)
            {:error, _reason} -> ""
          end
      end
    end

    # RFC 9113, section 10.5: a DATA frame with no data uses no window,
    # thus a server can send many of them. Such a frame is not a part of
    # the body: it gives no message to the process of the request, and the
    # receive timeout does not start again.
    test "gives no message to a request for DATA frames with no data" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      test = self()

      # The server sends the empty frames when the test tells it, and then
      # a PING frame: the acknowledgement of the client comes after the
      # client used the empty frames.
      server =
        spawn_link(fn ->
          {:ok, socket} = :gen_tcp.accept(listener)
          {:ok, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"} = :gen_tcp.recv(socket, 24)
          :ok = :gen_tcp.send(socket, Frame.encode({:settings, []}))
          rest = read_until(socket, &match?({:headers, 1, _, _, _, _, _}, &1), "")

          :ok =
            :gen_tcp.send(socket, Frame.encode({:headers, 1, <<0x88>>, false, true, nil, nil}))

          receive do: ({^test, :empty} -> :ok)
          empty = Frame.encode({:data, 1, "", false, nil})
          for _index <- 1..1_000, do: :ok = :gen_tcp.send(socket, empty)
          :ok = :gen_tcp.send(socket, Frame.encode({:ping, false, <<1::64>>}))
          rest = read_until(socket, &match?({:ping, true, <<1::64>>}, &1), rest)
          send(test, {self(), :pong})

          receive do: ({^test, :end} -> :ok)
          :ok = :gen_tcp.send(socket, Frame.encode({:data, 1, "end", true, nil}))
          read_until(socket, fn _frame -> false end, rest)
        end)

      response = await(fetch("http://localhost:#{port}/"))
      {:held, process} = response.body.lazy.source
      %{deadline: deadline} = exchange(process)
      assert is_integer(deadline)

      :erlang.trace(process, true, [:receive])
      send(server, {test, :empty})
      assert_receive {^server, :pong}, 5_000
      :erlang.trace(process, false, [:receive])

      refute_received {:trace, ^process, :receive, {_ref, :events, _events}}
      assert exchange(process).deadline == deadline

      send(server, {test, :end})
      assert await(Response.text(response)) == "end"
    end

    test "stops when the server closes it for new streams, and the request goes on a new one" do
      context = start_server(refuse_second_stream())
      assert await(fetch(context.base <> "/")).status == 200
      mux = multiplex(context)
      ref = Signals.monitor(mux)

      # The server refuses the second stream: the request did not run, and
      # goes on a new connection.
      assert await(Response.text(await(fetch(context.base <> "/")))) == "ok"
      assert_receive {:DOWN, ^ref, :process, ^mux, :normal}, 2_000
    end
  end

  describe "the queue of the shared HTTP/2 connection" do
    setup do
      use_protocols([:http2])
      start_server(http_2_options: [default_local_settings: [max_concurrent_streams: 1]])
    end

    # The settings of the server come after the connect: the first request
    # waits for them.
    setup context do
      assert await(fetch(context.base <> "/")).status == 200
      :ok
    end

    test "starts a request when a stream ends", context do
      first = fetch(context.base <> "/hold")
      [handler] = held(1)
      mux = Multiplex.get(origin(context.port))

      # The empty body ends before its stream starts.
      second =
        fetch(context.base <> "/size",
          method: "POST",
          body: ReadableStream.from([]),
          duplex: "half"
        )

      controller = AbortController.new()
      third = fetch(context.base <> "/", signal: controller.signal)
      Poll.eventually(fn -> :queue.len(:sys.get_state(mux).queue) == 2 end)

      # A request in the queue can stop.
      AbortController.abort(controller, :stop)
      assert catch_exit(await(third)) == :stop
      Poll.eventually(fn -> :queue.len(:sys.get_state(mux).queue) == 1 end)

      release_stream(handler, mux)
      assert await(first).status == 200
      assert await(Response.text(await(second))) == "0"
    end

    test "keeps a chunk of a stream body until its stream starts", context do
      first = fetch(context.base <> "/hold")
      [handler] = held(1)

      second =
        fetch(context.base <> "/size",
          method: "POST",
          body: ReadableStream.from(["one", "two"]),
          duplex: "half"
        )

      mux = Multiplex.get(origin(context.port))

      try do
        Poll.eventually(fn -> match?([%{pending: "one"}], queued(mux)) end)
      rescue
        error -> flunk("#{Exception.message(error)}: #{inspect(:sys.get_state(mux))}")
      end

      release_stream(handler, mux)
      assert await(first).status == 200
      assert await(Response.text(await(second))) == "6"
    end

    defp queued(mux) do
      state = :sys.get_state(mux)
      for ref <- :queue.to_list(state.queue), do: state.entries[ref]
    end

    # The server counts a stream until the process of its handler stops.
    # The client can see the end of the stream before that time. Then a new
    # stream gets a refusal. Thus the test suspends the process of the
    # shared connection until the server removed the stream. The process of
    # the handler is linked to the process of the server connection.
    defp release_stream(handler, mux) do
      {:parent, server} = Process.info(handler, :parent)
      monitor = Process.monitor(handler)
      :erlang.suspend_process(mux)
      send(handler, :release)
      assert_receive {:DOWN, ^monitor, :process, ^handler, _reason}, 2_000

      # The server has the exit message of the handler, and then the
      # message of the test.
      Poll.eventually(fn -> handler not in elem(Process.info(server, :links), 1) end)
      :sys.get_state(server)
      :erlang.resume_process(mux)
    end
  end

  describe "the connect of the shared HTTP/2 connection" do
    setup do
      use_protocols([:http2])
      set_env(:connect_timeout, 300)

      # The server accepts the connection, and does not answer.
      # A TLS connect waits for the answer of the server.
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      server = spawn_link(fn -> silent_server(listener) end)
      %{base: "https://localhost:#{port}", server: server, origin: origin(port, :https)}
    end

    # The listener closes when the test process stops. The accept can see
    # the close before the exit signal of the link comes: then the server
    # ends. An accept that starts while the listener closes gives `:einval`.
    defp silent_server(listener) do
      case :gen_tcp.accept(listener) do
        {:ok, _socket} -> silent_server(listener)
        {:error, reason} when reason in [:closed, :einval] -> :ok
      end
    end

    test "gives its failure to each request that waits", context do
      controller = AbortController.new()
      aborted = fetch(context.base <> "/", signal: controller.signal)
      waiting = fetch(context.base <> "/")

      # The two requests wait in the mailbox while the process connects.
      # Then the cancel of the abort waits there too.
      Poll.eventually(fn ->
        case Registry.lookup(Web.Dispatcher.HTTP.Registry, {Multiplex, context.origin}) do
          [{mux, _value}] -> queue_length(mux) == 2
          [] -> false
        end
      end)

      AbortController.abort(controller, :stop)
      assert catch_exit(await(aborted)) == :stop
      assert %TypeError{} = catch_exit(await(waiting))
    end
  end

  describe "the events of the HTTP client" do
    test "have no reference, and a response that is not of a request has no event" do
      ref = make_ref()
      assert Exchange.event({:error, ref, :reset}) == {ref, {:error, :reset}}
      assert Exchange.event({:pong, ref}) == nil
    end

    test "of the body join when they are small, and a piece with no data goes away" do
      large = :binary.copy("l", 1_024)

      assert Exchange.join_data([{:status, 200}, {:data, "a"}, {:data, ""}, {:data, "b"}, :done]) ==
               [{:status, 200}, {:data, "ab"}, :done]

      assert Exchange.join_data([{:data, "a"}, {:data, large}, {:data, "b"}, {:data, "c"}]) ==
               [{:data, "a"}, {:data, large}, {:data, "bc"}]

      assert Exchange.join_data([{:data, ""}, {:headers, []}, {:data, ""}]) == [{:headers, []}]
      assert Exchange.join_data([]) == []
    end

    # A piece costs a list cell, a tuple, and a binary in the process of
    # the request. A server that sends a body in small pieces must not make
    # the memory of the body much larger than its bytes.
    property "of the body keep their bytes and their sequence, with no two small pieces together" do
      event =
        one_of([
          map(binary(max_length: 1_100), &{:data, &1}),
          map(binary(min_length: 1_000, max_length: 3_000), &{:data, &1}),
          constant({:data, ""}),
          constant({:headers, []}),
          constant(:done)
        ])

      check all(events <- list_of(event, max_length: 50)) do
        joined = Exchange.join_data(events)
        bytes = fn events -> for {:data, data} <- events, into: "", do: data end
        others = fn events -> Enum.reject(events, &match?({:data, _data}, &1)) end

        assert bytes.(joined) == bytes.(events)
        assert others.(joined) == others.(events)
        refute {:data, ""} in joined

        for [{:data, first}, {:data, second}] <- Enum.chunk_every(joined, 2, 1, :discard) do
          assert byte_size(first) >= 1_024 or byte_size(second) >= 1_024
        end
      end
    end
  end
end
