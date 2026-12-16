defmodule Web.TLA.SharedConnectionPropertyTest do
  # Checks the properties of `tla/SharedConnection.tla` on the real shared
  # HTTP/2 connection of `Web.Dispatcher.HTTP.Multiplex`.
  #
  # A server allows a random number of streams on a connection, and closes
  # each connection for new streams (GOAWAY) after a random number of
  # requests. A random number of requests go at the same time. The server
  # counts how many times it runs each request, and its streams at the same
  # time. The test counts the attempts of each request: the streams that the
  # client opens for it. The test changes the HTTP versions, thus it does
  # not run at the same time as other tests.
  #
  # Bandit counts a stream until the process of the stream ends, after the
  # last frame of its response. The client opens its next stream when the
  # response ends: a closed stream does not count (RFC 9113, section
  # 5.1.2). Thus Bandit can refuse that stream with REFUSED_STREAM. The
  # request goes again (section 8.7). A request that a GOAWAY frame gives
  # back goes again also. After `@max_refusals` new attempts that the
  # server refused or gave back, the request fails: see `retry/2` in
  # `Web.Dispatcher.HTTP.Exchange`, and ErrorOnlyAfterFailure in the model.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Test.BanditServer

  @moduletag capture_log: true

  # The new attempts of a request that the server refuses or gives back.
  @max_refusals 2

  # The errors of a request at the limit of its new attempts.
  @limit_errors [
    {:http2, {:server_closed_request, :refused_stream}},
    {:http2, :unprocessed},
    {:http2, :refused}
  ]

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # Each request has its number in the path. The server counts its runs,
    # and the streams that it runs at the same time on each connection: the
    # port of the client names the connection.
    def call(conn, options) do
      table = Keyword.fetch!(options, :table)
      %{port: client} = get_peer_data(conn)
      running = :ets.update_counter(table, {:running, client}, 1, {{:running, client}, 0})
      raise_largest(table, {:largest, client}, running)

      {:ok, body, conn} = read_body(conn)
      "/" <> id = conn.request_path
      :ets.update_counter(table, {:runs, id}, 1, {{:runs, id}, 0})
      # The body of the request gives the time of the work: a random pause.
      Process.sleep(String.to_integer(body))
      :ets.update_counter(table, {:running, client}, -1)
      send_resp(conn, 200, id)
    end

    defp raise_largest(table, key, running) do
      :ets.insert_new(table, {key, 0})
      [{^key, largest}] = :ets.lookup(table, key)
      pattern = [{{key, largest}, [], [{{{key}, running}}]}]

      if running > largest and :ets.select_replace(table, pattern) == 0,
        do: raise_largest(table, key, running)
    end
  end

  setup do
    previous = Application.get_env(:web, :http_protocols)
    Application.put_env(:web, :http_protocols, [:http2])
    restart_pools()

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :http_protocols),
        else: Application.put_env(:web, :http_protocols, previous)

      restart_pools()
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # With one stream at a time, a stream does not run when the server closes
  # its connection: each request has its response, or the error of the
  # limit of its new attempts.
  property "with one stream at a time, each request ends with its response or at the limit of its new attempts" do
    check all(
            requests_each <- member_of([0, 1, 2, 3]),
            pauses <- list_of(integer(0..5), min_length: 1, max_length: 10),
            max_runs: 25
          ) do
      {outcomes, server} = run_requests(1, requests_each, pauses)

      for {outcome, id} <- outcomes do
        # EachRequestEnds, and ErrorOnlyAfterFailure.
        case outcome do
          {:fulfilled, response} ->
            assert Web.await(Web.Response.text(response)) == "#{id}"
            # AtMostOnce: the server ran the request one time.
            assert runs(server, id) == 1

          {:rejected, error} ->
            assert_refused(server, id, error)
        end
      end

      assert_streams_bounded(server, 1)
      stop(server)
    end
  end

  # With more streams, the server can close a connection while it runs
  # streams on it: a request that can have run gives an error, and does
  # not go again.
  property "the server runs each request one time at most, and a request fails only when its connection closed or at the limit of its new attempts" do
    check all(
            streams <- integer(1..3),
            requests_each <- member_of([0, 1, 2, 3]),
            pauses <- list_of(integer(0..5), min_length: 1, max_length: 10),
            max_runs: 25
          ) do
      {outcomes, server} = run_requests(streams, requests_each, pauses)

      for {outcome, id} <- outcomes do
        case outcome do
          {:fulfilled, response} ->
            assert Web.await(Web.Response.text(response)) == "#{id}"
            assert runs(server, id) == 1

          # ErrorOnlyAfterFailure: a request that the server did not
          # process went again, thus the only errors are a closed connection
          # and the limit of the new attempts.
          {:rejected, %Web.TypeError{cause: :closed}} ->
            assert runs(server, id) <= 1

          {:rejected, error} ->
            assert_refused(server, id, error)
        end
      end

      assert_streams_bounded(server, streams)
      stop(server)
    end
  end

  # A server with its limits, the first request, and then the requests with
  # the pauses at the same time. Each request ends: the test waits for each
  # outcome.
  defp run_requests(streams, requests_each, pauses) do
    table = :ets.new(:runs, [:public, :set])

    http_2_options = [
      max_requests: requests_each,
      default_local_settings: [max_concurrent_streams: streams]
    ]

    {:ok, pid} =
      BanditServer.start_link(
        plug: {Server, table: table},
        scheme: :http,
        port: 0,
        startup_log: false,
        http_2_options: http_2_options
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    session = trace_attempts()

    try do
      # The first request makes the connection, and the settings of the
      # server come.
      assert Web.await(Web.fetch("http://localhost:#{port}/0", method: "POST", body: "0")).ok

      outcomes =
        pauses
        |> Enum.with_index(1)
        |> Enum.map(fn {pause, id} ->
          {Web.fetch("http://localhost:#{port}/#{id}", method: "POST", body: "#{pause}"), id}
        end)
        |> Enum.map(fn {promise, id} -> {Web.Promise.wait(promise), id} end)

      {attempts, tries} = attempts(session)
      {outcomes, %{pid: pid, table: table, attempts: attempts, tries: tries}}
    after
      :trace.session_destroy(session)
    end
  end

  # Each process that starts from now gets a trace message for each stream
  # that it opens: a call of `HTTP2.request/5`. The process of a shared
  # connection opens the streams of its requests. It also gets a trace
  # message for each request that it takes, also for a request that waits
  # in its queue and gets no stream.
  defp trace_attempts do
    Code.ensure_loaded!(HTTP2)
    Code.ensure_loaded!(Multiplex)
    session = :trace.session_create(:attempts, self(), [])
    :trace.process(session, :new_processes, true, [:call])
    1 = :trace.function(session, {HTTP2, :request, 5}, true, [:local])
    request = [{[{:request, :_, :_, :_}, :_], [], []}]
    1 = :trace.function(session, {Multiplex, :handle_info, 2}, request, [:local])
    session
  end

  # The number of the streams of each request, and of the requests that the
  # processes of the connections took, by the path of the request.
  defp attempts(session) do
    ref = :trace.delivered(session, :all)

    receive do
      {:trace_delivered, :all, ^ref} -> count_attempts(%{}, %{})
    end
  end

  defp count_attempts(attempts, tries) do
    receive do
      {:trace, _pid, :call, {HTTP2, :request, [_conn, _method, path, _headers, _body]}} ->
        count_attempts(Map.update(attempts, path, 1, &(&1 + 1)), tries)

      {:trace, _pid, :call, {Multiplex, :handle_info, [{:request, _, _, request}, _state]}} ->
        path = elem(request, 1)
        count_attempts(attempts, Map.update(tries, path, 1, &(&1 + 1)))
    after
      0 -> {attempts, tries}
    end
  end

  # The server refused the streams of the request, or a GOAWAY frame gave
  # the request back: the server did not run the request. The request went
  # again `@max_refusals` times, then it failed with the error of the last
  # attempt. A request that waited in the queue of a connection has no
  # stream: it has fewer streams than attempts.
  defp assert_refused(server, id, error) do
    assert %Web.TypeError{cause: cause} = error
    assert cause in @limit_errors
    assert runs(server, id) == 0
    assert Map.get(server.tries, "/#{id}", 0) > @max_refusals

    if cause == {:http2, {:server_closed_request, :refused_stream}},
      do: assert(Map.get(server.attempts, "/#{id}", 0) > 0)
  end

  defp runs(server, id) do
    case :ets.lookup(server.table, {:runs, "#{id}"}) do
      [{_key, runs}] -> runs
      [] -> 0
    end
  end

  # StreamsBounded: no connection had more streams than the server allows.
  defp assert_streams_bounded(server, streams) do
    largest = :ets.select(server.table, [{{{:largest, :_}, :"$1"}, [], [:"$1"]}])
    assert Enum.max(largest) <= streams
  end

  defp stop(server) do
    Supervisor.stop(server.pid)
    :ets.delete(server.table)
  end
end
