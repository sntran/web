defmodule Web.FetchHTTP2RefusalTest do
  # A request that an HTTP/2 server does not process goes again. These
  # tests examine the limit of the new attempts: a server that refuses each
  # attempt must not keep a request in a loop with no end.
  #
  #   * A stream that the server stops with REFUSED_STREAM, a request on a
  #     connection whose server accepted no stream (the error `:refused`),
  #     and a request that a GOAWAY frame takes back after the server
  #     accepted a stream (the error `:unprocessed`), go again 2 times at
  #     most. A server that sends a GOAWAY frame on each new connection
  #     must not keep a request in a loop.
  #   * The first new attempt after a refusal goes at once. The second one
  #     comes after a wait: the setting `:refused_retry_delay` gives its
  #     base time. The tests of the limit use a small base time.
  #
  # The server of a test is a process that reads the frames of the client
  # and sends the frames of a script. The tests start the connection pools
  # again, thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Internal.NetworkError
  alias Web.Test.Signals

  @moduletag capture_log: true

  # A fault in the limit keeps a request in a loop: the test then stops at
  # this time limit.
  @moduletag timeout: 20_000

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

  # Sets the HTTP versions, trusts the certificate authority of the tests,
  # and starts the pools again. The functions for the end of a test run in
  # the opposite sequence: the pools start again after the settings are
  # restored.
  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:http_protocols, protocols)
    restart_pools()
    :ok
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # A server of the test: `:gen_tcp` for a connection with no TLS, and
  # `:ssl` for a connection that selects HTTP/2 with ALPN. It has one
  # connection at a time. For each request, `script` gives the answer from
  # the number of the connection and the identifier of the stream:
  #
  #   * `:answer`: the status 200, and the number of the connection as the
  #     body,
  #   * `:refuse`: a RST_STREAM frame with REFUSED_STREAM,
  #   * `{:goaway, last}`: a GOAWAY frame with the last stream identifier
  #     and NO_ERROR,
  #   * `:close`: the server closes the connection,
  #   * a list of these, or `:nothing`.
  #
  # The server tells the test each stream that it gets: `{:stream,
  # connection, id}`. `settings` are the settings of the server.
  defp server(transport, settings \\ [], script) do
    test = self()
    {:ok, listener} = listen(transport)
    {:ok, port} = port(transport, listener)
    spawn_link(fn -> serve(transport, listener, {settings, script}, test, 1) end)
    if transport == :ssl, do: "https://localhost:#{port}/", else: "http://localhost:#{port}/"
  end

  defp listen(:gen_tcp),
    do: :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

  defp listen(:ssl) do
    :ssl.listen(0,
      mode: :binary,
      active: false,
      reuseaddr: true,
      certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
      keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
      alpn_preferred_protocols: ["h2"],
      ip: {127, 0, 0, 1}
    )
  end

  defp port(:gen_tcp, listener), do: :inet.port(listener)

  defp port(:ssl, listener) do
    with {:ok, {_address, port}} <- :ssl.sockname(listener), do: {:ok, port}
  end

  defp accept(:gen_tcp, listener), do: :gen_tcp.accept(listener)

  defp accept(:ssl, listener) do
    with {:ok, socket} <- :ssl.transport_accept(listener), do: :ssl.handshake(socket)
  end

  # The listener closes at the end of the test: the server then stops.
  defp serve(transport, listener, {settings, script} = server, test, connection) do
    with {:ok, socket} <- accept(transport, listener),
         {:ok, @preface} <- transport.recv(socket, 24) do
      :ok = transport.send(socket, Frame.encode({:settings, settings}))
      frames(transport, socket, &script.(connection, &1), {test, connection}, "")
      serve(transport, listener, server, test, connection + 1)
    end
  end

  # The frames of a connection, until the client closes it.
  defp frames(transport, socket, script, {test, connection} = name, buffer) do
    case Frame.decode(buffer, 16_384) do
      {:ok, {:headers, id, _block, _end_stream?, _end_headers?, _priority, _pad}, rest} ->
        send(test, {:stream, connection, id})
        answers = id |> script.() |> List.wrap()
        # The client can close the connection before the answer.
        _ = transport.send(socket, Enum.map(answers -- [:close], &answer(&1, id, connection)))

        if :close in answers,
          do: transport.close(socket),
          else: frames(transport, socket, script, name, rest)

      {:ok, _frame, rest} ->
        frames(transport, socket, script, name, rest)

      :more ->
        case transport.recv(socket, 0) do
          {:ok, data} -> frames(transport, socket, script, name, buffer <> data)
          {:error, _reason} -> :ok
        end
    end
  end

  defp answer(:nothing, _id, _connection), do: []
  defp answer(:refuse, id, _connection), do: Frame.encode({:rst_stream, id, :refused_stream})
  defp answer({:goaway, last}, _id, _connection), do: Frame.encode({:goaway, last, :no_error, ""})

  defp answer(:answer, id, connection) do
    [
      Frame.encode({:headers, id, @ok, false, true, nil, nil}),
      Frame.encode({:data, id, Integer.to_string(connection), true, nil})
    ]
  end

  # The streams that the server got until now: `{connection, id}`.
  defp streams(acc \\ []) do
    receive do
      {:stream, connection, id} -> streams([{connection, id} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp text(url, options \\ []), do: await(Response.text(await(fetch(url, options))))

  # The message tells the cause: see `Web.NetworkErrorTest`.
  defp cause(url, options \\ []) do
    assert %TypeError{message: message, cause: cause} = catch_exit(await(fetch(url, options)))
    assert message == "fetch failed: " <> NetworkError.text(cause)
    cause
  end

  # The script of a server, and the time of each stream at the server: the
  # server sends `{:at, microseconds}` to the test before its answer.
  defp timed(script) do
    test = self()

    fn connection, id ->
      send(test, {:at, System.monotonic_time(:microsecond)})
      script.(connection, id)
    end
  end

  # The times of the streams that the server got until now.
  defp times(acc \\ []) do
    receive do
      {:at, time} -> times([time | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The test sees each wait of a request before a new attempt: a call trace
  # of `Exchange.wait/2` in each new process, and its return.
  defp trace_waits do
    :erlang.trace_pattern({Exchange, :wait, 2}, [{:_, [], [{:return_trace}]}], [:local])
    :erlang.trace(:new_processes, true, [:call])

    on_exit(fn ->
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern({Exchange, :wait, 2}, false, [:local])
    end)
  end

  # The process of a request is in its wait: the state is complete when
  # `Exchange.wait/2` returns. Returns the timer of the wait. The receive
  # timeout does not apply in the wait.
  defp in_wait(pid) do
    assert_receive {:trace, ^pid, :return_from, {Exchange, :wait, 2}, :ok}, 5_000
    assert %{phase: :wait, request_ref: timer, deadline: :infinity} = exchange(pid)
    timer
  end

  defp exchange(pid) do
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    :proplists.get_value({Exchange, :state}, dictionary)
  end

  # Each trace message that a process sent until now is in the mailbox.
  defp trace_delivered do
    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}, 5_000
  end

  # An abort of the signal in the wait: the request rejects with the reason
  # of the signal. The timer of the wait stops, and the request does not go
  # again.
  defp abort_in_wait(url) do
    controller = AbortController.new()
    promise = fetch(url, signal: controller.signal)
    timer = in_wait(promise.pid)

    AbortController.abort(controller, :stop)
    assert catch_exit(await(promise)) == :stop
    assert :erlang.read_timer(timer) == false
    assert %{phase: :closed} = exchange(promise.pid)
  end

  describe "a request on the shared connection" do
    setup do
      set_env(:refused_retry_delay, 10)
      use_protocols([:http2])
    end

    # RFC 9113, section 8.7: the server did not process a stream that it
    # refused with REFUSED_STREAM.
    test "goes again 2 times when the server refuses its stream" do
      url = server(:gen_tcp, fn _connection, id -> if id <= 3, do: :refuse, else: :answer end)
      assert text(url) == "1"
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]
    end

    test "fails when the server refuses its stream a third time" do
      url = server(:gen_tcp, fn _connection, _id -> :refuse end)
      assert cause(url) == {:http2, {:server_closed_request, :refused_stream}}
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]
    end

    # The last stream identifier 0: the server accepted no stream of the
    # connection.
    test "goes again 2 times when the server accepts no stream of each connection" do
      url =
        server(:gen_tcp, fn connection, _id ->
          if connection <= 2, do: {:goaway, 0}, else: :answer
        end)

      assert text(url) == "3"
      assert streams() == [{1, 1}, {2, 1}, {3, 1}]
    end

    test "fails when the server accepts no stream of a third connection" do
      url = server(:gen_tcp, fn _connection, _id -> {:goaway, 0} end)
      assert cause(url) == {:http2, :refused}
      assert streams() == [{1, 1}, {2, 1}, {3, 1}]
    end

    # The server refuses 2 streams, and then it closes the connection for
    # new streams: it accepted no stream. The third refusal is the limit.
    test "has one limit for the two types of refusal" do
      url =
        server(:gen_tcp, fn _connection, id -> if id <= 3, do: :refuse, else: {:goaway, 0} end)

      assert cause(url) == {:http2, :refused}
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]
    end

    # Each connection processes its first stream, and closes for new
    # streams. The GOAWAY frame takes back the other requests: each one
    # counts, also when the server accepted a stream of the connection.
    # The third request comes back 2 times, and the third connection
    # answers it.
    test "goes again 2 times when each connection processes one stream" do
      url =
        server(:gen_tcp, fn
          _connection, 1 -> [{:goaway, 1}, :answer]
          _connection, _id -> :nothing
        end)

      promises = for _request <- 1..3, do: fetch(url)
      bodies = for promise <- promises, do: await(Response.text(await(promise)))
      assert Enum.sort(bodies) == ~w(1 2 3)

      # Each connection gave one response.
      first = for {connection, 1} <- streams(), do: connection
      assert first == [1, 2, 3]
    end

    # On each connection, the server sends a GOAWAY frame with the last
    # stream identifier 1, and then a GOAWAY frame with the last stream
    # identifier 0 (RFC 9113, section 6.8, permits a smaller identifier).
    # The second frame takes back the stream of the request. The client
    # saw an accepted stream: the error is `:unprocessed`.
    test "fails when a GOAWAY frame takes back its stream a third time" do
      url = server(:gen_tcp, fn _connection, _id -> [{:goaway, 1}, {:goaway, 0}] end)
      assert cause(url) == {:http2, :unprocessed}
      assert streams() == [{1, 1}, {2, 1}, {3, 1}]
    end

    # The server permits one stream at a time, and it closes each
    # connection when it gets a stream: it accepts no stream. The request
    # of that stream can have run: it gets the error of the socket. The
    # requests in the queue did not go to the server: they go again, 2
    # times at most.
    #
    # The server closes a connection only after each request that waits is
    # in the queue of its process: a request that comes after the close
    # goes to the next connection with no refusal. A call trace of
    # `Multiplex.handle_info/2` gives each request that a live process of a
    # shared connection takes.
    test "has the limit for a request in the queue of a connection that fails" do
      test = self()

      url =
        server(:gen_tcp, [max_concurrent_streams: 1], fn connection, _id ->
          send(test, {:waits, connection, self()})

          receive do
            :close -> :close
          end
        end)

      request = [{[{:request, :_, :_, :_}, :_], [], []}]
      :erlang.trace_pattern({Multiplex, :handle_info, 2}, request, [])
      :erlang.trace(:new_processes, true, [:call])

      on_exit(fn ->
        :erlang.trace(:new_processes, false, [:call])
        :erlang.trace_pattern({Multiplex, :handle_info, 2}, false, [])
      end)

      promises = for _request <- 1..4, do: fetch(url)

      # The connection n has 5 - n requests: one stream, and the queue.
      for connection <- 1..3 do
        for _request <- 1..(5 - connection) do
          assert_receive {:trace, _pid, :call,
                          {Multiplex, :handle_info, [{:request, _, _, _}, _]}},
                         5_000
        end

        assert_receive {:waits, ^connection, server}, 5_000
        send(server, :close)
      end

      causes =
        for promise <- promises do
          assert %TypeError{cause: cause} = catch_exit(await(promise))
          cause
        end

      assert Enum.sort(causes) == [:closed, :closed, :closed, {:http2, :refused}]
      assert streams() == [{1, 1}, {2, 1}, {3, 1}]
    end

    test "gets the error :unprocessed only after the server accepted a stream" do
      url = server(:gen_tcp, fn _connection, _id -> :answer end)
      mux = Multiplex.get({:http, "localhost", URI.parse(url).port})
      assert HTTP2.unprocessed(:sys.get_state(mux).conn) == {:http2, :refused}

      assert text(url) == "1"
      assert HTTP2.unprocessed(:sys.get_state(mux).conn) == {:http2, :unprocessed}
    end

    # The socket closes with no message to the connection process: the
    # write of the next request fails, and the server does not get that
    # request.
    test "gets the error of a write that fails from the streams that the server accepted" do
      url =
        server(:gen_tcp, fn
          1, _id -> :refuse
          _connection, _id -> :answer
        end)

      origin = {:http, "localhost", URI.parse(url).port}

      request = fn mux ->
        :erlang.port_close(Conn.get_socket(:sys.get_state(mux).conn))
        ref = make_ref()
        send(mux, {:request, self(), ref, {"GET", "/", [], nil}})
        assert_receive {^ref, :events, [{:error, error}]}, 2_000
        error
      end

      # The server accepted no stream of the first connection. The process
      # of the connection has each frame of the server after the refusals:
      # no message of the socket comes before the request of the test.
      assert cause(url) == {:http2, {:server_closed_request, :refused_stream}}
      assert request.(Multiplex.get(origin)) == {:http2, :refused}

      # A connection that gave a response.
      assert text(url) == "2"
      assert request.(Multiplex.get(origin)) == {:http2, :unprocessed}
    end

    # The server gets the third attempt after the wait. The time is a
    # lower bound only: a busy machine can make it longer.
    test "waits before the second new attempt when the server refuses its stream" do
      set_env(:refused_retry_delay, 100)

      url =
        server(:gen_tcp, timed(fn _connection, id -> if id <= 3, do: :refuse, else: :answer end))

      assert text(url) == "1"
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]
      assert [_first, second, third] = times()
      assert third - second >= 100_000
    end

    test "waits before the second new attempt when the server accepts no stream of a connection" do
      set_env(:refused_retry_delay, 100)

      url =
        server(
          :gen_tcp,
          timed(fn connection, _id -> if connection <= 2, do: {:goaway, 0}, else: :answer end)
        )

      assert text(url) == "3"
      assert streams() == [{1, 1}, {2, 1}, {3, 1}]
      assert [_first, second, third] = times()
      assert third - second >= 100_000
    end

    # The wait is longer than the test: only the abort can end it.
    test "rejects at once at an abort in the wait, and does not go again" do
      set_env(:refused_retry_delay, 3_600_000)
      trace_waits()
      url = server(:gen_tcp, fn _connection, _id -> :refuse end)
      abort_in_wait(url)
      assert streams() == [{1, 1}, {1, 3}]
    end

    test "does not wait with the setting 0" do
      set_env(:refused_retry_delay, 0)
      trace_waits()
      url = server(:gen_tcp, fn _connection, id -> if id <= 3, do: :refuse, else: :answer end)
      assert text(url) == "1"
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]

      trace_delivered()
      refute_received {:trace, _pid, :call, {Exchange, :wait, _arguments}}
    end

    test "does not go again with a body from a stream" do
      url = server(:gen_tcp, fn _connection, _id -> :refuse end)
      body = ReadableStream.from(["a"])
      options = [method: "POST", body: body, duplex: "half"]
      assert cause(url, options) == {:http2, {:server_closed_request, :refused_stream}}
      assert streams() == [{1, 1}]
    end

    # A request that comes back from a connection must find no process of
    # the origin: the connection leaves the registry before it gives the
    # events. If not, the request can go to the queue of that connection,
    # which gives it back a second time.
    test "comes back from a connection after the connection left the registry" do
      url = server(:gen_tcp, fn _connection, _id -> {:goaway, 0} end)
      mux = Multiplex.get({:http, "localhost", URI.parse(url).port})

      # The test sees each call of `Registry.unregister/2` and each message
      # that the connection process sends, in their sequence.
      :erlang.trace_pattern({Registry, :unregister, 2}, true, [])
      on_exit(fn -> :erlang.trace_pattern({Registry, :unregister, 2}, false, []) end)
      :erlang.trace(mux, true, [:send, :call])

      ref = make_ref()
      send(mux, {:request, self(), ref, {"GET", "/", [], nil}})
      assert steps(mux, ref, []) == [:unregister, {:error, {:http2, :refused}}]
    end
  end

  # The steps of a connection process until it gives an error to the
  # request `ref`: the calls of `Registry.unregister/2`, and the error.
  defp steps(mux, ref, steps) do
    receive do
      {:trace, ^mux, :call, {Registry, :unregister, _arguments}} ->
        steps(mux, ref, [:unregister | steps])

      {:trace, ^mux, :send, {^ref, :events, events}, _pid} ->
        case List.keyfind(events, :error, 0) do
          nil -> steps(mux, ref, steps)
          error -> Enum.reverse([error | steps])
        end

      {:trace, ^mux, :send, _message, _pid} ->
        steps(mux, ref, steps)
    after
      5_000 -> flunk("The connection process gave no error to the request.")
    end
  end

  # A new connection of the pool that selects HTTP/2 becomes the shared
  # connection of the origin: the new attempts of a request go on it, as
  # with `[:http2]`.
  describe "a request in the setting [:http1, :http2]" do
    setup do
      set_env(:refused_retry_delay, 10)
      use_protocols([:http1, :http2])
    end

    test "goes again 2 times on the shared connection when the server refuses its stream" do
      url = server(:ssl, fn _connection, id -> if id <= 3, do: :refuse, else: :answer end)
      assert text(url) == "1"
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]
    end

    test "fails when the server refuses its stream a third time" do
      url = server(:ssl, fn _connection, _id -> :refuse end)
      assert cause(url) == {:http2, {:server_closed_request, :refused_stream}}
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]
    end

    test "goes again 2 times when the server accepts no stream of each connection" do
      url =
        server(:ssl, fn connection, _id -> if connection <= 2, do: {:goaway, 0}, else: :answer end)

      assert text(url) == "3"
      assert streams() == [{1, 1}, {2, 1}, {3, 1}]
    end

    test "fails when the server accepts no stream of a third connection" do
      url = server(:ssl, fn _connection, _id -> {:goaway, 0} end)
      assert cause(url) == {:http2, :refused}
      assert streams() == [{1, 1}, {2, 1}, {3, 1}]
    end

    test "waits before the second new attempt when the server refuses its stream" do
      set_env(:refused_retry_delay, 100)

      url = server(:ssl, timed(fn _connection, id -> if id <= 3, do: :refuse, else: :answer end))
      assert text(url) == "1"
      assert streams() == [{1, 1}, {1, 3}, {1, 5}]
      assert [_first, second, third] = times()
      assert third - second >= 100_000
    end

    test "rejects at once at an abort in the wait, and does not go again" do
      set_env(:refused_retry_delay, 3_600_000)
      trace_waits()
      url = server(:ssl, fn _connection, _id -> :refuse end)
      abort_in_wait(url)
      assert streams() == [{1, 1}, {1, 3}]
    end

    # The process of the request is the promise: a pending promise stops
    # when the process that made it stops.
    test "stops the wait when the caller stops" do
      set_env(:refused_retry_delay, 3_600_000)
      trace_waits()
      url = server(:ssl, fn _connection, _id -> :refuse end)
      test = self()

      caller =
        spawn(fn ->
          send(test, {:promise, fetch(url)})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:promise, %Promise{pid: pid}}, 5_000
      timer = in_wait(pid)
      ref = Signals.monitor(pid)
      send(caller, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
      assert :erlang.read_timer(timer) == false
      assert streams() == [{1, 1}, {1, 3}]
    end

    # The first connection processes a request, and closes for new streams
    # at the second request: that attempt counts also. Then 2 connections
    # accept no stream: the second one is the limit.
    test "counts a connection that processed a stream" do
      url =
        server(:ssl, fn
          1, 1 -> :answer
          1, _id -> {:goaway, 1}
          connection, _id when connection <= 3 -> {:goaway, 0}
          _connection, _id -> :answer
        end)

      # The second request uses the first connection: it is the shared
      # connection of the origin, and the pool has no connection.
      origin = {:https, "localhost", URI.parse(url).port}
      assert text(url) == "1"
      assert is_pid(Multiplex.lookup(origin))
      assert %{idle: []} = :sys.get_state(Pool.get(origin))

      assert cause(url) == {:http2, :refused}
      assert streams() == [{1, 1}, {1, 3}, {2, 1}, {3, 1}]
    end
  end

  # The wait in real time is too long for a test: these tests examine the
  # computation of the wait.
  describe "the wait before a new attempt" do
    test "is 0 before the first new attempt, and 1 s and from 0 to 100 ms more before the second" do
      # The setting has no value: the default applies.
      assert Application.get_env(:web, :refused_retry_delay) == nil
      assert Exchange.refusal_wait(1) == 0
      waits = for _sample <- 1..1_000, do: Exchange.refusal_wait(2)
      assert Enum.min(waits) >= 1_000
      assert Enum.max(waits) <= 1_100
      # The random part changes.
      assert length(Enum.uniq(waits)) > 1
    end

    test "has the base time of the setting :refused_retry_delay" do
      set_env(:refused_retry_delay, 0)
      assert Exchange.refusal_wait(2) == 0

      set_env(:refused_retry_delay, 50)
      waits = for _sample <- 1..1_000, do: Exchange.refusal_wait(2)
      assert Enum.min(waits) >= 50
      assert Enum.max(waits) <= 55
      assert Exchange.refusal_wait(1) == 0
    end
  end
end
