defmodule Web.TLA.MixedSharingPropertyTest do
  # Checks the properties of `tla/MixedSharing.tla` on the real code: the
  # shared HTTP/2 connection of a TLS origin in the setting
  # `[:http1, :http2]`, see `Web.Dispatcher.HTTP.Exchange` and
  # `Web.Dispatcher.HTTP.Multiplex.share/2`.
  #
  # A run has a server of HTTP/2 or of HTTP/1.1 only, and groups of
  # requests that go at the same time. A server of HTTP/2 can close each
  # connection after a number of requests. Before a group, when the origin
  # has no shared connection, the run can hold the supervisor of the
  # shared connections: then each request of the group opens its own
  # connection before one of them registers (the race of the
  # specification). After the run:
  #
  #   * OneShared: the origin has one process of a shared connection at
  #     most.
  #   * EachRequestAnswered: each request has its answer. Bandit closes a
  #     connection at once after its limit of requests: then a request that
  #     the server can have processed gets the error of the close. A
  #     request that the server did not process (a GOAWAY frame) goes again
  #     2 times at most, as in Chromium: with a limit of 2 requests for each
  #     connection and 5 requests at the same time, a request can get the
  #     GOAWAY frame of 3 connections, and then the error `:unprocessed`.
  #   * SlotsBack: each slot came back to the pool.
  #   * NoOrphan: the server has one connection for each connection of the
  #     client that has an owner: the shared connection, or an idle
  #     connection of the pool. A connection that lost the race closed.
  #
  # The test changes the HTTP versions, thus it does not run at the same
  # time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.BanditServer

  # Bandit logs an error for a stream above its limit of requests.
  @moduletag capture_log: true

  @ssl_directory Path.expand("../support/ssl", __DIR__)
  @connections Web.Dispatcher.HTTP.Connections

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # The port of the client, which names the connection.
    def call(conn, _options) do
      %{port: port} = get_peer_data(conn)
      send_resp(conn, 200, "#{port}")
    end
  end

  setup do
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:http_protocols, [:http1, :http2])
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

  property "the origin has one shared connection, each request has its answer, and each slot and connection has an owner" do
    check all(
            http2? <- boolean(),
            max_requests <- member_of([0, 0, 2, 3]),
            groups <- list_of({integer(1..6), boolean()}, min_length: 1, max_length: 3),
            max_runs: 25
          ) do
      restart_pools()
      server = start_server(http2?, max_requests)
      _pool = Pool.get(server.origin)

      for {count, race?} <- groups do
        for outcome <- run_group(server, count, race? and http2?) do
          case outcome do
            {:fulfilled, response} ->
              assert response.status == 200

            # A connection that Bandit closed at its limit of requests.
            {:rejected, %Web.TypeError{cause: :closed}} when max_requests > 0 ->
              :ok

            # The third GOAWAY frame for a request: see EachRequestAnswered.
            {:rejected, %Web.TypeError{cause: {:http2, :unprocessed}}} when max_requests > 0 ->
              :ok
          end
        end
      end

      # OneShared.
      assert length(shared_processes()) <= 1

      # SlotsBack.
      eventually(fn -> :sys.get_state(Pool.get(server.origin)).slots == %{} end)
      assert :queue.is_empty(:sys.get_state(Pool.get(server.origin)).waiting)

      # NoOrphan.
      eventually(fn -> server_connections(server) == owned_connections(server) end)

      if not http2?, do: assert(shared_processes() == [])
      Supervisor.stop(server.pid)
    end
  end

  defp start_server(http2?, max_requests) do
    {:ok, pid} =
      BanditServer.start_link(
        plug: Server,
        scheme: :https,
        port: 0,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
        http_2_options: [enabled: http2?, max_requests: max_requests],
        startup_log: false
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    %{pid: pid, base: "https://localhost:#{port}/", origin: {:https, "localhost", port}}
  end

  # The requests of a group go at the same time. With `race?`, and with no
  # shared connection, the supervisor waits until each request opened its
  # connection and asks for the start of its shared connection.
  defp run_group(server, count, race?) do
    supervisor = Process.whereis(@connections)
    race? = race? and Multiplex.lookup(server.origin) == nil
    if race?, do: true = :erlang.suspend_process(supervisor)

    promises =
      try do
        promises = for _index <- 1..count, do: Web.fetch(server.base)
        if race?, do: eventually(fn -> start_calls(supervisor) == count end)
        promises
      after
        if race?, do: true = :erlang.resume_process(supervisor)
      end

    Enum.map(promises, &Web.Promise.wait/1)
  end

  defp shared_processes do
    for {_id, pid, _type, [Multiplex]} <- DynamicSupervisor.which_children(@connections),
        do: pid
  end

  defp server_connections(server) do
    {:ok, pids} = ThousandIsland.connection_pids(server.pid)
    length(pids)
  end

  # The connections of the client: the shared connection, and the idle
  # connections of the pool.
  defp owned_connections(server) do
    length(shared_processes()) + length(:sys.get_state(Pool.get(server.origin)).idle)
  end

  # The calls of the requests in the queue of the supervisor, which does
  # not run. The queue can also have the exit signal of a shared connection:
  # the connection leaves the registry before its stop. Thus the test does
  # not use the length of the queue.
  defp start_calls(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.count(messages, &match?({:"$gen_call", _from, {:start_child, _child}}, &1))
  end

  defp eventually(fun, attempts \\ 400) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("the condition did not become true")
      true -> Process.sleep(5) && eventually(fun, attempts - 1)
    end
  end
end
