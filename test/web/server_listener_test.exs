defmodule Web.ServerListenerTest do
  # The TCP listener of `Web.child_spec/1`. See `tla/ServerListener.tla`.
  #
  # The handler of the tests tells the test process each connection, and
  # then runs the function that the test sends. The test process has a
  # registered name, thus the tests cannot run at the same time as other
  # tests of this module.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  import ExUnit.CaptureLog

  alias Web.Internal.Listener
  alias Web.Internal.Listener.Acceptor
  alias Web.Internal.Listener.Connection
  alias Web.Test.Poll
  alias Web.Test.Processes

  @test_name Web.ServerListenerTest.Test

  # The outcomes of the handler of the property.
  @failures [:rejected, :raise, :throw, :exit]
  @outcomes [:value, :fulfilled, :later_fulfil, :later_reject, :later_stop | @failures]
  @ssl_directory Path.expand("../support/ssl", __DIR__)

  defmodule Handler do
    use Web

    @impl Web
    def connect(socket, event) do
      send(Web.ServerListenerTest.Test, {:connected, self(), socket, event})

      receive do
        {:do, fun} when is_function(fun, 1) -> fun.(socket)
        {:do, fun} -> fun.(socket, event)
      end
    end
  end

  defmodule NoConnect do
    @moduledoc false
  end

  setup do
    Process.register(self(), @test_name)
    :ok
  end

  # Starts a listener on a free port of the loopback address. Returns the
  # listener and its port.
  defp listen(options \\ []) do
    options = Keyword.merge([handler: Handler, port: 0, hostname: "127.0.0.1"], options)
    listener = start_supervised!({Web, options})
    {:ok, {_address, port}} = Listener.sockname(listener)
    {listener, port}
  end

  defp tls_options(alpn) do
    [
      certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
      keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
      alpn_preferred_protocols: alpn
    ]
  end

  defp tls_client(port, alpn) do
    Web.Socket.start_socket(self(), "localhost:#{port}",
      secure_transport: "on",
      alpn: alpn,
      ssl_options: [cacertfile: Path.join(@ssl_directory, "test_ca.pem")]
    )
  end

  # The monitor of the connection process of the next connection, and the
  # arguments of `connect/2`. The handler then runs `fun`. The promises of
  # the socket stop with the connection process: their holder.
  defp connected(fun) do
    assert_receive {:connected, c, socket, event}, 5_000
    monitor = Process.monitor(c)
    send(c, {:do, fun})
    {{c, monitor}, socket, event}
  end

  defp echo(socket), do: ReadableStream.pipe_to(socket.readable, socket.writable)

  defp write(socket, data) do
    writer = WritableStream.get_writer(socket.writable)
    await(WritableStreamDefaultWriter.write(writer, data))
    writer
  end

  # Reads `size` bytes.
  defp read(socket, size) do
    reader = ReadableStream.get_reader(socket.readable)
    data = read_bytes(reader, size, "")
    ReadableStreamDefaultReader.release_lock(reader)
    data
  end

  defp read_bytes(_reader, size, data) when byte_size(data) >= size, do: data

  defp read_bytes(reader, size, data) do
    %{done: false, value: chunk} = await(ReadableStreamDefaultReader.read(reader))
    read_bytes(reader, size, data <> Uint8Array.to_binary(chunk))
  end

  defp read_all(socket), do: Enum.map_join(socket.readable, &Uint8Array.to_binary/1)

  defp assert_down({pid, monitor}) do
    assert_receive {:DOWN, ^monitor, :process, ^pid, reason}, 5_000
    reason
  end

  defp assert_down(pid), do: assert_down({pid, Process.monitor(pid)})

  defp kill(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_down({pid, monitor})
  end

  # A connected pair of TCP sockets of `:gen_tcp`: the client, and the
  # socket of the accept. The test process owns both.
  defp tcp_pair(client_options \\ []) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    {:ok, client} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false] ++ client_options)

    {:ok, accepted} = :gen_tcp.accept(listen, 5_000)
    :ok = :gen_tcp.close(listen)
    {client, accepted}
  end

  describe "a TCP listener" do
    test "calls connect/2 with the socket and an event with its SocketInfo" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      client_info = await(client.opened)
      {c, socket, event} = connected(&echo/1)

      assert %Web.Socket{} = socket
      assert %ExtendableEvent{type: "connect", is_trusted: true, alpn: nil} = event
      assert event.remote_address == client_info.local_address
      assert event.local_address == "127.0.0.1:#{port}"

      write(client, "hello")
      assert read(client, 5) == "hello"

      # The peer closes: the socket of the handler closes, and the
      # connection ends.
      Web.Socket.close(client)
      assert assert_down(c) == :normal
    end

    test "a socket of the listener cannot start TLS" do
      {_listener, port} = listen()
      _client = Web.connect("127.0.0.1:#{port}")
      test = self()

      connected(fn socket ->
        send(test, {:start_tls, catch_error(Web.Socket.start_tls(socket))})
        Web.Socket.close(socket)
      end)

      assert_receive {:start_tls, %TypeError{message: "SocketError: startTls() needs" <> _}}
    end

    test "with allow_half_open, the handler writes after the end of the data of the peer" do
      {_listener, port} = listen(allow_half_open: true)
      client = Web.connect("127.0.0.1:#{port}")

      connected(fn socket ->
        data = read_all(socket)
        writer = write(socket, "got: " <> data)
        WritableStreamDefaultWriter.close(writer)
      end)

      writer = write(client, "abc")
      await(WritableStreamDefaultWriter.close(writer))
      assert read_all(client) == "got: abc"
    end

    test "the connection stays until the socket closes, after the promise of the handler fulfils" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      test = self()

      {c, _socket, _info} =
        connected(fn socket ->
          {promise, resolve, _reject} = Promise.with_resolvers()
          send(test, {:resolve, resolve})
          echo(socket)
          promise
        end)

      assert_receive {:resolve, resolve}
      resolve.(:ok)
      write(client, "after")
      assert read(client, 5) == "after"
      Web.Socket.close(client)
      assert assert_down(c) == :normal
    end

    test "a handler that gives a value that is not a promise: the connection stays" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")

      {c, _socket, _info} =
        connected(fn socket ->
          echo(socket)
          :ok
        end)

      write(client, "value")
      assert read(client, 5) == "value"
      Web.Socket.close(client)
      assert assert_down(c) == :normal
    end

    # The process of the promise `closed` can stop before its outcome comes,
    # for example after the linger time: the connection then ends.
    test "the connection ends when the process of the promise closed stops" do
      {_listener, port} = listen()
      _client = Web.connect("127.0.0.1:#{port}")

      {c, _socket, _info} =
        connected(fn socket ->
          Process.exit(socket.closed.pid, :kill)
          :ok
        end)

      assert assert_down(c) == :normal
    end

    test "a promise of the handler that fulfils at once" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      {c, _socket, _info} = connected(fn _socket -> Promise.resolve(:ok) end)
      Web.Socket.close(client)
      assert assert_down(c) == :normal
    end
  end

  describe "a failure of the handler" do
    @tag :capture_log
    test "closes the socket, and goes to the report" do
      {_listener, port} = listen()

      for fun <- [
            fn _socket -> raise "connect failure" end,
            fn _socket -> Promise.reject(RuntimeError.exception("connect failure")) end,
            fn _socket -> throw(:connect_failure) end,
            fn _socket -> Promise.reject(:connect_failure) end
          ] do
        client = Web.connect("127.0.0.1:#{port}")

        log =
          capture_log(fn ->
            {c, _socket, _info} = connected(fun)
            assert read_all(client) == ""
            assert_down(c)
          end)

        assert log =~ "connect/2 of Web.ServerListenerTest.Handler failed"
        assert log =~ ~r/connect failure|connect_failure/
      end
    end

    @tag :capture_log
    test "a promise that rejects later closes the socket, and goes to the report" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      test = self()

      log =
        capture_log(fn ->
          {c, _socket, _info} =
            connected(fn _socket ->
              {promise, _resolve, reject} = Promise.with_resolvers()
              send(test, {:reject, reject})
              promise
            end)

          assert_receive {:reject, reject}
          reject.(RuntimeError.exception("later failure"))
          assert read_all(client) == ""
          assert_down(c)
        end)

      assert log =~ "later failure"
    end

    @tag :capture_log
    test "a promise whose process stops is a failure" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      test = self()

      log =
        capture_log(fn ->
          {c, _socket, _info} =
            connected(fn _socket ->
              {promise, _resolve, _reject} = Promise.with_resolvers()
              send(test, {:promise, promise})
              promise
            end)

          assert_receive {:promise, promise}
          Process.exit(promise.pid, :kill)
          assert read_all(client) == ""
          assert_down(c)
        end)

      assert log =~ "connect/2 of Web.ServerListenerTest.Handler failed"
    end

    # The promise belongs to the test process, and has a handler: only the
    # listener can report its rejection.
    test "after the close of the socket has no report" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      {promise, _resolve, reject} = Promise.__with_resolvers__(handled: true)

      log =
        capture_log(fn ->
          {c, _socket, _info} = connected(fn _socket -> promise end)
          Web.Socket.close(client)
          assert assert_down(c) == :normal
          reject.(RuntimeError.exception("no report"))
        end)

      refute log =~ "no report"
    end
  end

  describe "wait_until/2 of the event" do
    test "the work continues after the close of the socket" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      {c, socket, _event} = connected(&give_work(&1, &2, [1]))
      assert_receive {:work, 1, {_promise, resolve, _reject}}

      Web.Socket.close(client)
      await(socket.closed)
      resolve.(:result)
      assert_receive {:settled, 1, {:fulfilled, :result}}
      assert assert_down(c) == :normal
    end

    test "the work can extend the event after the close of the socket" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      {c, socket, event} = connected(&give_work(&1, &2, [1, 2]))
      assert_receive {:work, 1, {_promise, resolve_1, _reject}}
      assert_receive {:work, 2, {_promise, resolve_2, _reject}}

      Web.Socket.close(client)
      await(socket.closed)
      resolve_1.(:result)
      assert_receive {:settled, 1, {:fulfilled, :result}}

      # The promise of a different process.
      {promise, resolve_3, _reject} = Promise.with_resolvers()
      assert ExtendableEvent.wait_until(event, promise) == :ok
      resolve_2.(:result)
      assert_receive {:settled, 2, {:fulfilled, :result}}
      assert ExtendableEvent.wait_until(event, :value) == :ok
      resolve_3.(:result)
      assert assert_down(c) == :normal

      error = catch_error(ExtendableEvent.wait_until(event, :late))
      assert %DOMException{name: "InvalidStateError"} = error
    end

    test "the stop of a promise is its end" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      {promise, _resolve, _reject} = Promise.with_resolvers()

      {c, socket, _event} =
        connected(fn _, event -> ExtendableEvent.wait_until(event, promise) end)

      Web.Socket.close(client)
      await(socket.closed)
      kill(promise.pid)
      assert assert_down(c) == :normal
    end

    test "a promise that the event did not get stops with the connection" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      test = self()

      {c, _socket, _event} =
        connected(fn _socket ->
          {promise, _resolve, _reject} = Promise.with_resolvers()
          send(test, {:promise, promise})
          promise
        end)

      assert_receive {:promise, promise}
      Web.Socket.close(client)
      assert assert_down(c) == :normal
      assert_down(promise.pid)
    end

    @tag :capture_log
    test "a failure of the handler closes the socket before the end of the work" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")

      log =
        capture_log(fn ->
          {c, _socket, _event} =
            connected(fn socket, event ->
              give_work(socket, event, [1])
              raise "connect failure"
            end)

          assert_receive {:work, 1, {_promise, resolve, _reject}}
          assert read_all(client) == ""
          resolve.(:result)
          assert_receive {:settled, 1, {:fulfilled, :result}}
          assert assert_down(c) == :normal
        end)

      assert log =~ "connect failure"
    end

    test "the stop of the listener stops the work" do
      {_listener, port} = listen()
      _client = Web.connect("127.0.0.1:#{port}")
      {c, _socket, event} = connected(&give_work(&1, &2, [1]))
      assert_receive {:work, 1, {promise, _resolve, _reject}}

      :ok = stop_supervised({Web, {"127.0.0.1", 0}})
      assert assert_down(c) == :shutdown
      assert_down(promise.pid)
      {keeper, _tag} = event.keeper
      assert_down(keeper)
    end

    test "after a stop of the keeper, the connection ends with the socket" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")
      {c, _socket, event} = connected(&give_work(&1, &2, [1]))
      assert_receive {:work, 1, _resolvers}
      {keeper, _tag} = event.keeper
      kill(keeper)

      error = catch_error(ExtendableEvent.wait_until(event, :value))
      assert %DOMException{name: "InvalidStateError"} = error
      Web.Socket.close(client)
      assert assert_down(c) == :normal
    end

    # Each promise settles before or after the close of the socket. The
    # promises belong to the connection process: an outcome after the close
    # shows that this process stayed. See the properties WorkContinues and
    # ConnectionEnds of `tla/ServerListener.tla`.
    @tag :capture_log
    property "the connection ends after the close of the socket and the end of each work" do
      tracked = Processes.track()
      {listener, port} = listen()
      known = MapSet.new(Processes.list(tracked))
      {:parent, test_supervisor} = Process.info(listener, :parent)

      check all(
              works <-
                list_of(
                  {member_of([:fulfil, :reject, :stop]),
                   member_of([:before_close, :after_close])},
                  max_length: 4
                ),
              failure? <- boolean(),
              max_runs: 60
            ) do
        in_process(fn -> work_case(Enum.with_index(works), failure?, port) end)
      end

      Processes.assert_stopped(%{tracked | known: MapSet.union(tracked.known, known)})
      :ok = stop_supervised({Web, {"127.0.0.1", 0}})
      Processes.assert_stopped(%{tracked | known: MapSet.put(tracked.known, test_supervisor)})
    end
  end

  # Gives a promise to the event for each id, and tells the test process the
  # functions that settle it. The test process gets the outcome.
  defp give_work(_socket, event, ids) do
    for id <- ids do
      {promise, _resolve, _reject} = resolvers = Promise.with_resolvers()

      work =
        Promise.then(
          promise,
          &send(@test_name, {:settled, id, {:fulfilled, &1}}),
          &send(@test_name, {:settled, id, {:rejected, &1}})
        )

      :ok = ExtendableEvent.wait_until(event, work)
      send(@test_name, {:work, id, resolvers})
    end

    :ok
  end

  defp work_case(works, failure?, port) do
    client = Web.connect("127.0.0.1:#{port}")

    {{pid, _monitor} = c, socket, event} =
      connected(fn socket, event ->
        give_work(socket, event, Enum.map(works, &elem(&1, 1)))

        receive do
          :go -> if failure?, do: raise("failure"), else: :ok
        end
      end)

    settle_works(works, :before_close)
    send(pid, :go)

    # A failure closes the socket. The close does not wait for the work.
    if failure?,
      do: assert(read_all(client) == ""),
      else: Web.Socket.close(client)

    if Enum.any?(works, &match?({{_outcome, :after_close}, _id}, &1)) do
      assert await(socket.closed) == nil
      assert ExtendableEvent.wait_until(event, :value) == :ok
    end

    settle_works(works, :after_close)
    assert assert_down(c) == :normal
    error = catch_error(ExtendableEvent.wait_until(event, :late))
    assert %DOMException{name: "InvalidStateError"} = error
  end

  # The next promise settles after the outcome of the one before it.
  defp settle_works(works, time) do
    for {{outcome, ^time}, id} <- works do
      assert_receive {:work, ^id, {promise, resolve, reject}}, 5_000

      case outcome do
        :fulfil -> resolve.(:result)
        :reject -> reject.(:reason)
        :stop -> kill(promise.pid)
      end

      status = if outcome == :fulfil, do: :fulfilled, else: :rejected
      assert_receive {:settled, ^id, {^status, _value}}, 5_000
    end
  end

  describe "the property" do
    # Each outcome of the handler, at each time, on TCP and on TLS. The
    # handler echoes the bytes of the client, and then gives its outcome.
    # Each case runs in its own process: the client and the promises of the
    # case stop with it. A promise of a case has a handler: only the
    # listener can report its rejection. See the properties FailureCloses
    # and NoOrphan of `tla/ServerListener.tla`.
    @tag :capture_log
    property "each connection ends, and only a failure before the close has a report" do
      # The processes of the listeners also have the group leader of the
      # test: the supervisor of `start_supervised!/1` starts after this.
      tracked = Processes.track()
      {tcp, tcp_port} = listen()
      {_tls, tls_port} = listen(tls: tls_options(["echo"]), name: Web.ServerListenerTest.Tls)
      listeners = MapSet.new(Processes.list(tracked))
      {:parent, test_supervisor} = Process.info(tcp, :parent)

      check all(
              outcome <- member_of(@outcomes),
              time <- member_of([:before_close, :after_close]),
              tls? <- boolean(),
              max_runs: 60
            ) do
        port = if tls?, do: tls_port, else: tcp_port

        log =
          in_process(fn -> capture_log(fn -> connection_case(outcome, time, tls?, port) end) end)

        assert log =~ "connect/2 of Web.ServerListenerTest.Handler failed" ==
                 failure_before_close?(outcome, time)
      end

      # Only the processes of the listeners stay.
      Processes.assert_stopped(%{tracked | known: MapSet.union(tracked.known, listeners)})
      # The stop of the listeners stops each of their processes.
      :ok = stop_supervised({Web, {"127.0.0.1", 0}})
      :ok = stop_supervised({Web, Web.ServerListenerTest.Tls})
      Processes.assert_stopped(%{tracked | known: MapSet.put(tracked.known, test_supervisor)})
    end
  end

  # Runs `fun` in a new process that has the name of the test process, and
  # gives its result. An exception of `fun` raises again in the test
  # process.
  defp in_process(fun) do
    test = self()
    Process.unregister(@test_name)

    task =
      Task.async(fn ->
        Process.register(self(), @test_name)

        try do
          {:ok, fun.()}
        rescue
          exception -> {:raise, exception, __STACKTRACE__}
        after
          Process.unregister(@test_name)
        end
      end)

    result = Task.await(task, 30_000)
    Process.register(test, @test_name)

    case result do
      {:ok, value} -> value
      {:raise, exception, stacktrace} -> reraise exception, stacktrace
    end
  end

  defp connection_case(outcome, time, tls?, port) do
    client = if tls?, do: tls_client(port, ["echo"]), else: Web.connect("127.0.0.1:#{port}")
    client_info = await(client.opened)
    {promise, resolve, reject} = Promise.__with_resolvers__(handled: true)

    {{pid, _monitor} = c, _socket, info} =
      connected(fn socket ->
        _piped = echo(socket)

        receive do
          :go -> outcome(outcome, promise)
        end
      end)

    # The handler gets the socket after `opened`: for TLS, after the
    # handshake.
    assert info.remote_address == client_info.local_address
    assert info.alpn == client_info.alpn

    writer = write(client, "ping")
    assert read(client, 4) == "ping"
    send(pid, :go)

    # A connection with no failure stays.
    if outcome not in @failures do
      await(WritableStreamDefaultWriter.write(writer, "pong"))
      assert read(client, 4) == "pong"
    end

    finish(outcome, time, {c, client}, {promise, resolve, reject})
  end

  defp outcome(:value, _promise), do: :ok
  defp outcome(:fulfilled, _promise), do: Promise.resolve(:ok)
  defp outcome(:rejected, _promise), do: Promise.reject(RuntimeError.exception("failure"))
  defp outcome(:raise, _promise), do: raise("failure")
  defp outcome(:throw, _promise), do: throw(:failure)
  defp outcome(:exit, _promise), do: exit(:failure)
  defp outcome(_later, promise), do: promise

  # A failure at once closes the socket. The connection then ends.
  defp finish(outcome, _time, {c, client}, _promise) when outcome in @failures do
    assert read_all(client) == ""
    assert assert_down(c) == :normal
  end

  defp finish(outcome, _time, {c, client}, _promise) when outcome in [:value, :fulfilled] do
    Web.Socket.close(client)
    assert assert_down(c) == :normal
  end

  defp finish(outcome, :before_close, {c, client}, promise) do
    settle(outcome, promise)

    if outcome == :later_fulfil do
      Web.Socket.close(client)
    else
      assert read_all(client) == ""
    end

    assert assert_down(c) == :normal
  end

  defp finish(outcome, :after_close, {c, client}, promise) do
    Web.Socket.close(client)
    assert assert_down(c) == :normal
    settle(outcome, promise)
  end

  defp settle(:later_fulfil, {_promise, resolve, _reject}), do: resolve.(:ok)
  defp settle(:later_reject, {_promise, _resolve, reject}), do: reject.(:failure)
  defp settle(:later_stop, {promise, _resolve, _reject}), do: kill(promise.pid)

  defp failure_before_close?(outcome, _time) when outcome in @failures, do: true

  defp failure_before_close?(outcome, :before_close),
    do: outcome in [:later_reject, :later_stop]

  defp failure_before_close?(_outcome, _time), do: false

  describe "a TLS listener" do
    test "calls connect/2 after the handshake, with the ALPN protocol" do
      {_listener, port} = listen(tls: tls_options(["echo"]))
      client = tls_client(port, ["echo"])
      client_info = await(client.opened)
      {_c, _socket, info} = connected(&echo/1)

      assert client_info.alpn == "echo"
      assert info.alpn == "echo"
      assert info.remote_address == client_info.local_address

      write(client, "secure")
      assert read(client, 6) == "secure"
      Web.Socket.close(client)
    end

    # `:ssl` logs the alert of the listener as a notice.
    @tag :capture_log
    test "gives no call when the handshake fails" do
      {listener, port} = listen(tls: tls_options([]))
      {connections, _socket} = Listener.parts(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(client, "not a TLS handshake\r\n\r\n")

      # The listener sends an alert, and closes the connection. The
      # connection process started before the handshake. It ends when
      # `opened` rejects, after the close.
      assert recv_until_closed(client) == :closed

      for {_id, c, _type, _modules} <- DynamicSupervisor.which_children(connections),
          do: assert(assert_down(c) in [:normal, :noproc])

      refute_received {:connected, _c, _socket, _info}
    end
  end

  defp recv_until_closed(socket) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, _alert} -> recv_until_closed(socket)
      {:error, reason} -> reason
    end
  end

  describe "the stop" do
    test "of the listener closes each connection" do
      {listener, port} = listen()
      clients = for _ <- 1..2, do: Web.Socket.start_socket(self(), "127.0.0.1:#{port}")

      connections =
        for _client <- clients do
          {connection, _socket, _info} = connected(&echo/1)
          connection
        end

      listener_monitor = Process.monitor(listener)
      :ok = stop_supervised({Web, {"127.0.0.1", 0}})

      for connection <- [{listener, listener_monitor} | connections],
          do: assert(assert_down(connection) == :shutdown)

      for client <- clients, do: assert(read_all(client) == "")
    end

    test "of an acceptor: a new acceptor accepts the next connection" do
      {listener, port} = listen(acceptors: 1)

      [acceptor] =
        for {{Acceptor, _index}, pid, :worker, _modules} <- Supervisor.which_children(listener),
            do: pid

      assert kill(acceptor) == :killed

      # The supervisor gives the stopped acceptor until its restart.
      Poll.eventually(fn ->
        match?(
          [{{Acceptor, 1}, pid, :worker, _modules}] when is_pid(pid) and pid != acceptor,
          Enum.filter(Supervisor.which_children(listener), &match?({{Acceptor, _}, _, _, _}, &1))
        )
      end)

      client = Web.connect("127.0.0.1:#{port}")
      connected(&echo/1)
      write(client, "again")
      assert read(client, 5) == "again"
    end

    test "of a connection process closes its socket" do
      {_listener, port} = listen()
      client = Web.connect("127.0.0.1:#{port}")

      {{c, _monitor}, _socket, _info} =
        connected(fn _socket -> elem(Promise.with_resolvers(), 0) end)

      assert kill(c) == :killed
      assert read_all(client) == ""
    end
  end

  describe "the parts" do
    test "a connection process stops when its acceptor stops before the give" do
      acceptor = spawn(fn -> Process.sleep(:infinity) end)
      options = Listener.options!(handler: Handler, port: 0)
      {:ok, c} = Connection.start_link({acceptor, options})
      monitor = Process.monitor(c)
      kill(acceptor)
      assert assert_down({c, monitor}) == :normal
    end

    test "a give to a stopped process closes the transport" do
      {client, accepted} = tcp_pair()
      stopped = spawn(fn -> :ok end)
      assert assert_down(stopped) in [:normal, :noproc]

      assert Acceptor.give(accepted, stopped) == :ok
      assert :gen_tcp.recv(client, 0, 5_000) == {:error, :closed}
    end

    test "an acceptor stops with the error of the accept" do
      {client, accepted} = tcp_pair()
      connections = start_supervised!(DynamicSupervisor)
      options = %{tls: nil}

      assert catch_exit(Acceptor.accept(accepted, connections, options)) == :einval
      :ok = :gen_tcp.close(accepted)
      assert catch_exit(Acceptor.accept(accepted, connections, options)) == {:shutdown, :closed}
      :gen_tcp.close(client)
    end

    test "an accepted socket of a peer that reset the connection has no remote address" do
      {client, accepted} = tcp_pair(linger: {true, 0})
      :ok = :gen_tcp.close(client)
      Poll.eventually(fn -> match?({:error, _reason}, :inet.peername(accepted)) end)

      socket = Web.Socket.__accept__(accepted, %{})
      assert %{remote_address: nil} = await(socket.opened)
      Web.Socket.close(socket)
    end

    test "a give of a transport of a different process fails the connection" do
      {client, accepted} = tcp_pair()

      opened =
        Task.await(
          Task.async(fn -> catch_exit(await(Web.Socket.__accept__(accepted, %{}).opened)) end)
        )

      assert %TypeError{message: "SocketError: connection failed", cause: :not_owner} = opened

      assert :gen_tcp.recv(client, 0, 5_000) == {:error, :closed}
    end
  end

  describe "the options" do
    test "a listener with a name, on each address of a name" do
      start_supervised!(
        {Web, handler: Handler, port: 0, hostname: "localhost", name: __MODULE__.Named}
      )

      assert {:ok, {{127, 0, 0, 1}, port}} = Listener.sockname(__MODULE__.Named)
      _client = Web.connect("127.0.0.1:#{port}")
      connected(&echo/1)
    end

    test "an IPv6 address" do
      case start_supervised({Web, handler: Handler, port: 0, hostname: "::1"}) do
        {:ok, listener} ->
          assert {:ok, {{0, 0, 0, 0, 0, 0, 0, 1}, _port}} = Listener.sockname(listener)

        # A host with no IPv6.
        {:error, reason} ->
          assert inspect(reason) =~ ~r/eafnosupport|eaddrnotavail/
      end
    end

    test "a listener does not start on an address that it cannot use" do
      {_listener, port} = listen()

      assert {:error, reason} =
               start_supervised(
                 {Web, handler: Handler, port: port, hostname: "127.0.0.1", name: :second}
               )

      assert inspect(reason) =~ "eaddrinuse"

      assert {:error, reason} =
               start_supervised({Web, handler: Handler, port: 0, hostname: "bad host!"})

      assert inspect(reason) =~ "einval"
    end

    test "the child spec" do
      assert %{id: {Web, {"0.0.0.0", 9000}}, type: :supervisor} =
               Web.child_spec(handler: Handler, port: 9000)

      assert %{id: {Web, :name}} = Web.child_spec(handler: Handler, port: 9000, name: :name)
    end

    test "an option that is not valid raises ArgumentError" do
      errors = [
        {[port: 1],
         "The option :handler of Web.child_spec/1 must be a module with the callback connect/2, got: nil."},
        {[handler: NoConnect, port: 1],
         "The option :handler of Web.child_spec/1 must be a module with the callback connect/2, " <>
           "got: Web.ServerListenerTest.NoConnect."},
        {[handler: "Handler", port: 1],
         "The option :handler of Web.child_spec/1 must be a module with the callback connect/2, " <>
           "got: \"Handler\"."},
        {[handler: Handler],
         "The option :port of Web.child_spec/1 must be an integer from 0 to 65535, got: nil."},
        {[handler: Handler, port: 65_536],
         "The option :port of Web.child_spec/1 must be an integer from 0 to 65535, got: 65536."},
        {[handler: Handler, port: 1, hostname: ~c"localhost"],
         "The option :hostname of Web.child_spec/1 must be a string, got: ~c\"localhost\"."},
        {[handler: Handler, port: 1, tls: :on],
         "The option :tls of Web.child_spec/1 must be a keyword list of options of :ssl, got: :on."},
        {[handler: Handler, port: 1, tls: [:on]],
         "The option :tls of Web.child_spec/1 must be a keyword list of options of :ssl, got: [:on]."},
        {[handler: Handler, port: 1, acceptors: 0],
         "The option :acceptors of Web.child_spec/1 must be a positive integer, got: 0."},
        {[handler: Handler, port: 1, allow_half_open: "true"],
         "The option :allow_half_open of Web.child_spec/1 must be a boolean, got: \"true\"."},
        {[handler: Handler, port: 1, timeout: 5],
         "Unknown options of Web.child_spec/1: [:timeout]."},
        {[:handler], "The options of Web.child_spec/1 must be a keyword list, got: [:handler]."},
        {%{handler: Handler},
         "The options of Web.child_spec/1 must be a keyword list, got: %{handler: Web.ServerListenerTest.Handler}."}
      ]

      for {options, message} <- errors do
        assert_raise ArgumentError, message, fn -> Web.child_spec(options) end
      end
    end
  end
end
