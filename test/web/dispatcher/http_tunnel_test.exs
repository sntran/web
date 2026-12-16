defmodule Web.Dispatcher.HTTP.TunnelTest do
  # The tunnels of the extended CONNECT (RFC 8441) on the shared HTTP/2
  # connection of an origin: `Web.Dispatcher.HTTP.Tunnel`. The test process
  # is the owner of the tunnels. The server is the test also: it has the
  # windows, and it gets each frame of the client. See
  # `Web.Test.HTTP2ScriptServer`, and `tla/Http2Tunnel.tla`.
  #
  # The tests do not wait for a time: see `settle/1`.
  #
  # The tests change the settings of the application, thus they do not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Tunnel
  alias Web.Test.HTTP2ScriptServer, as: Server

  # The window of a stream of the client, and the smallest credit.
  @window 4_194_304
  @step HTTP2.credit_step()

  @connect [enable_connect_protocol: true]

  setup do
    use_protocols([:http2])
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
    set_env(:http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # A server, and the context of a test.
  defp start(settings \\ @connect) do
    {server, port} = Server.start(settings)
    %{server: server, port: port, origin: {:http, "localhost", port}}
  end

  defp open(context, path \\ "/chat", headers \\ []),
    do: Tunnel.open(context.origin, path, "websocket", headers)

  # The HEADERS frame of a stream, and its fields. The frame has no
  # END_STREAM flag.
  defp connect_fields(id) do
    assert_receive {:frame, {:headers, ^id, block, false, true, _priority, _padding}}, 5_000
    decoder = Process.get(:decoder) || HPACK.decoder()
    {:ok, fields, decoder} = HPACK.decode(block, decoder)
    Process.put(:decoder, decoder)
    fields
  end

  # A tunnel on the stream `id` that the server opened with the status 200.
  defp opened(context, id) do
    tunnel = open(context)
    _fields = connect_fields(id)
    Server.head(context.server, id, [{":status", "200"}, {"x-server", "1"}])
    assert_receive {tag, {:response, 200, [{"x-server", "1"}]}} when tag == tunnel.tag, 5_000
    tunnel
  end

  defp mux(context), do: Server.connection(context.port)

  # The process of the connection handled each frame of the server and each
  # message of the test, and the test has each frame and each message that
  # the client sent before.
  defp settle(context), do: Server.settle(context.server, context.port, [])

  # No message of a tunnel came.
  defp refute_message(tunnel) do
    tag = tunnel.tag
    refute_received {^tag, _message}
  end

  # The connection has no tunnel, and no stream.
  defp assert_no_tunnel(context) do
    state = :sys.get_state(mux(context))
    assert state.entries == %{}
    assert state.refs == %{}
    assert state.monitors == %{}
    assert :queue.is_empty(state.queue)
    assert state.conn.streams == %{}
  end

  describe "the start of a tunnel" do
    test "waits for the first SETTINGS frame, and sends the extended CONNECT", context do
      context = Map.merge(context, start(:later))
      tunnel = open(context, "/chat?room=1", [{"sec-websocket-version", "13"}])
      state = :sys.get_state(mux(context))
      assert :queue.to_list(state.queue) == [tunnel.tag]
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}

      Server.frames(context.server, [{:settings, @connect}, :settings_ack])

      assert connect_fields(1) == [
               {":method", "CONNECT"},
               {":protocol", "websocket"},
               {":scheme", "http"},
               {":authority", "localhost:#{context.port}"},
               {":path", "/chat?room=1"},
               {"user-agent", HTTP.user_agent()},
               {"sec-websocket-version", "13"}
             ]

      assert is_reference(tunnel.tag)
      assert tunnel.pid == mux(context)
    end

    test "is an error when the server does not permit the extended CONNECT", context do
      context = Map.merge(context, start([]))
      tunnel = open(context)
      tag = tunnel.tag
      assert_receive {^tag, {:error, :no_extended_connect}}, 5_000
      settle(context)
      refute_message(tunnel)
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
      assert_no_tunnel(context)

      # A tunnel that waits for the setting gets the same error.
      context = Map.merge(context, start(:later))
      tunnel = open(context)
      tag = tunnel.tag
      _state = :sys.get_state(mux(context))
      Server.frames(context.server, [{:settings, []}, :settings_ack])
      assert_receive {^tag, {:error, :no_extended_connect}}, 5_000
    end

    test "is an error with a protocol that is not a token", context do
      context = Map.merge(context, start())
      tunnel = Tunnel.open(context.origin, "/", "web socket", [])
      tag = tunnel.tag
      assert_receive {^tag, {:error, {:http2, {:invalid_protocol, "web socket"}}}}, 5_000
      settle(context)
      assert_no_tunnel(context)
    end

    test "waits for a stream when the server allows no more streams", context do
      context =
        Map.merge(context, start(enable_connect_protocol: true, max_concurrent_streams: 1))

      first = opened(context, 1)
      second = open(context)
      settle(context)
      refute_received {:frame, {:headers, 3, _block, _end_stream?, _end?, _p, _pad}}

      Tunnel.cancel(first)
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      _fields = connect_fields(3)
      Tunnel.cancel(second)
      assert_receive {:frame, {:rst_stream, 3, :cancel}}, 5_000
      assert_no_tunnel(context)
    end

    test "is an error when the connection does not open", context do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)

      # The handshake of TLS fails: the process of the connection then has
      # the message of the tunnel.
      tunnel = Tunnel.open({:https, "localhost", port}, "/", "websocket", [])
      {:ok, socket} = :gen_tcp.accept(listener, 5_000)
      :ok = :gen_tcp.close(socket)

      tag = tunnel.tag
      pid = tunnel.pid
      assert_receive {^tag, {:error, _reason}}, 5_000
      assert_receive {:DOWN, ^tag, :process, ^pid, :normal}, 5_000
      :gen_tcp.close(listener)
      _context = context
    end

    test "is an error when the socket fails at the extended CONNECT", context do
      context = Map.merge(context, start())
      _state = :sys.get_state(mux(context))
      Server.ping(context.server)
      :ok = :gen_tcp.shutdown(:sys.get_state(mux(context)).conn.socket, :write)

      tunnel = open(context)
      tag = tunnel.tag
      assert_receive {^tag, {:error, {:http2, :refused}}}, 5_000
      pid = tunnel.pid
      assert_receive {:DOWN, ^tag, :process, ^pid, :normal}, 5_000
    end
  end

  describe "an open tunnel" do
    test "gives the data of the server, and sends the writes in their sequence", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag

      Server.frames(context.server, [
        {:data, 1, "abc", false, nil},
        {:data, 1, "", false, nil},
        {:data, 1, "def", false, nil}
      ])

      assert_receive {^tag, {:data, "abc"}}, 5_000
      assert_receive {^tag, {:data, "def"}}, 5_000

      assert Tunnel.write(tunnel, ["he", ?l, "lo"]) == :ok
      assert Tunnel.write(tunnel, "") == :ok
      assert Tunnel.write(tunnel, "world") == :ok
      assert_receive {^tag, :sent}, 5_000
      assert_receive {^tag, :sent}, 5_000
      assert_receive {^tag, :sent}, 5_000
      assert_receive {:frame, {:data, 1, "hello", false, nil}}, 5_000
      assert_receive {:frame, {:data, 1, "world", false, nil}}, 5_000

      settle(context)
      refute_message(tunnel)
      refute_received {:frame, {:data, _id, _data, _end_stream?, _padding}}
    end

    test "gives no message for an interim response", context do
      context = Map.merge(context, start())
      tunnel = open(context)
      tag = tunnel.tag
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "103"}, {"link", "</a>"}])
      Server.head(context.server, 1, [{":status", "200"}])
      assert_receive {^tag, {:response, 200, []}}, 5_000
      settle(context)
      refute_message(tunnel)
    end

    test "with a status that is not 2xx ends with no other message", context do
      context = Map.merge(context, start())
      tunnel = open(context)
      tag = tunnel.tag
      _fields = connect_fields(1)
      Server.head(context.server, 1, [{":status", "404"}])
      Server.frames(context.server, [{:data, 1, "not found", true, nil}])
      assert_receive {^tag, {:response, 404, []}}, 5_000
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      settle(context)
      refute_message(tunnel)
      assert_no_tunnel(context)

      # A write and a finish after the end have no effect.
      Tunnel.write(tunnel, "late")
      Tunnel.finish(tunnel)
      settle(context)
      refute_message(tunnel)
      refute_received {:frame, {:data, _id, _data, _end_stream?, _padding}}
    end

    test "waits for the window of the server, and the finish waits for the writes", context do
      context =
        Map.merge(context, start(enable_connect_protocol: true, initial_window_size: 5))

      tunnel = opened(context, 1)
      tag = tunnel.tag
      Tunnel.write(tunnel, "12345678")
      Tunnel.write(tunnel, "ab")
      Tunnel.finish(tunnel)
      assert_receive {:frame, {:data, 1, "12345", false, nil}}, 5_000
      settle(context)
      refute_message(tunnel)

      Server.frames(context.server, [{:window_update, 1, 4}])
      assert_receive {:frame, {:data, 1, "678", false, nil}}, 5_000
      assert_receive {^tag, :sent}, 5_000
      assert_receive {:frame, {:data, 1, "a", false, nil}}, 5_000
      settle(context)
      refute_message(tunnel)
      refute_received {:frame, {:data, 1, _data, true, nil}}

      Server.frames(context.server, [{:window_update, 1, 10}])
      assert_receive {:frame, {:data, 1, "b", false, nil}}, 5_000
      assert_receive {:frame, {:data, 1, "", true, nil}}, 5_000
      assert_receive {^tag, :sent}, 5_000

      # The server ends its side: the stream is closed.
      Server.frames(context.server, [{:data, 1, "bye", true, nil}])
      assert_receive {^tag, {:data, "bye"}}, 5_000
      assert_receive {^tag, :end}, 5_000
      settle(context)
      refute_message(tunnel)
      assert_no_tunnel(context)
    end

    test "continues after the end of the side of the server", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      Server.frames(context.server, [{:data, 1, "", true, nil}])
      assert_receive {^tag, :end}, 5_000

      Tunnel.write(tunnel, "after")
      assert_receive {:frame, {:data, 1, "after", false, nil}}, 5_000
      assert_receive {^tag, :sent}, 5_000

      # A credit has no effect: the server sends no more data.
      Tunnel.credit(tunnel, @step)
      Tunnel.finish(tunnel)
      assert_receive {:frame, {:data, 1, "", true, nil}}, 5_000
      settle(context)
      refute_message(tunnel)
      refute_received {:frame, {:window_update, 1, _increment}}
      assert_no_tunnel(context)

      # A second finish, a cancel, and a credit after the end have no
      # effect.
      Tunnel.finish(tunnel)
      Tunnel.credit(tunnel, @step)
      Tunnel.cancel(tunnel)
      settle(context)
      refute_received {:frame, {:rst_stream, 1, _code}}
      refute_received {:frame, {:window_update, 1, _increment}}
    end

    test "with a write after the finish is an error, and the stream stops", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      Tunnel.finish(tunnel)
      assert_receive {:frame, {:data, 1, "", true, nil}}, 5_000
      Tunnel.write(tunnel, "late")
      assert_receive {^tag, {:error, {:http2, :request_is_not_streaming}}}, 5_000
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      settle(context)
      refute_message(tunnel)
      assert_no_tunnel(context)
    end

    test "with a RST_STREAM frame of the server ends with the error", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      Server.frames(context.server, [{:rst_stream, 1, :no_error}])
      assert_receive {^tag, {:error, {:http2, {:server_closed_request, :no_error}}}}, 5_000
      Tunnel.write(tunnel, "late")
      settle(context)
      refute_message(tunnel)
      assert_no_tunnel(context)
    end

    test "with a write that fails ends with the error", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      :ok = :gen_tcp.shutdown(:sys.get_state(mux(context)).conn.socket, :write)
      Tunnel.write(tunnel, "lost")
      assert_receive {^tag, {:error, _reason}}, 5_000
      pid = tunnel.pid
      assert_receive {:DOWN, ^tag, :process, ^pid, :normal}, 5_000
      refute_message(tunnel)
    end
  end

  describe "the credit of a tunnel" do
    test "goes in steps, and the window of the stream goes back only for it", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      half = div(@step, 2)
      Server.send_body(context.server, Server.windows(), 1, :binary.copy("a", @window), false)
      take(tag, @window)
      settle(context)
      refute_received {:frame, {:window_update, 1, _increment}}
      assert :sys.get_state(mux(context)).conn.streams[1].receive_window == 0

      Tunnel.credit(tunnel, half)
      settle(context)
      refute_received {:frame, {:window_update, 1, _increment}}
      Tunnel.credit(tunnel, half)
      assert_receive {:frame, {:window_update, 1, @step}}, 5_000
      Tunnel.cancel(tunnel)
    end

    test "of an owner that does not read does not stop a request", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      Server.send_body(context.server, Server.windows(), 1, :binary.copy("a", @window), false)

      promise = fetch("http://localhost:#{context.port}/")
      assert_receive {:frame, {:headers, 3, _block, true, true, _priority, _padding}}, 5_000
      Server.head(context.server, 3, [{":status", "200"}])
      Server.frames(context.server, Server.data(3, "the body", true))
      response = await(promise)
      assert await(Response.text(response)) == "the body"
      Tunnel.cancel(tunnel)
    end
  end

  defp take(_tag, 0), do: :ok

  defp take(tag, bytes) do
    assert_receive {^tag, {:data, data}}, 5_000
    take(tag, bytes - byte_size(data))
  end

  describe "the end of a tunnel" do
    test "at a cancel resets the stream, and no message comes after it", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      Server.frames(context.server, [{:data, 1, "abc", false, nil}])
      Server.ping(context.server)
      Tunnel.cancel(tunnel)
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      Server.frames(context.server, [{:data, 1, "def", true, nil}])
      settle(context)
      refute_message(tunnel)
      tag = tunnel.tag
      refute_received {:DOWN, ^tag, :process, _pid, _reason}
      assert_no_tunnel(context)
    end

    test "at a cancel in the queue sends nothing", context do
      context = Map.merge(context, start(:later))
      tunnel = open(context)
      Tunnel.cancel(tunnel)
      Server.frames(context.server, [{:settings, @connect}, :settings_ack])
      settle(context)
      refute_received {:frame, {:headers, _id, _block, _end_stream?, _end?, _p, _pad}}
      assert_no_tunnel(context)
    end

    test "at the stop of the owner resets the stream", context do
      context = Map.merge(context, start())
      test = self()

      owner =
        spawn(fn ->
          tunnel = open(context)
          send(test, {:open, tunnel})
          Process.sleep(:infinity)
        end)

      assert_receive {:open, _tunnel}, 5_000
      _fields = connect_fields(1)
      Process.exit(owner, :kill)
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      settle(context)
      assert_no_tunnel(context)
    end

    test "at the close of the connection is an error, and the process stops", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      pid = tunnel.pid
      Server.stop(context.server)
      assert_receive {^tag, {:error, _reason}}, 5_000
      assert_receive {:DOWN, ^tag, :process, ^pid, :normal}, 5_000
      refute_message(tunnel)
    end

    test "at a value 0 of the setting after the value 1 is an error", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      Server.frames(context.server, [{:settings, [enable_connect_protocol: false]}])
      assert_receive {^tag, {:error, {:http2, {:protocol_error, _text}}}}, 5_000
      assert_receive {:frame, {:goaway, 0, :protocol_error, _debug}}, 5_000
      pid = tunnel.pid
      assert_receive {:DOWN, ^tag, :process, ^pid, :normal}, 5_000
    end
  end

  describe "a GOAWAY frame" do
    test "does not stop a tunnel that the server accepted", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      tag = tunnel.tag
      other = open(context)
      other_tag = other.tag
      _fields = connect_fields(3)

      Server.frames(context.server, [{:goaway, 1, :no_error, ""}])
      assert_receive {^other_tag, {:error, {:http2, :unprocessed}}}, 5_000

      # A new tunnel goes to a new connection.
      assert Registry.lookup(Web.Dispatcher.HTTP.Registry, {Multiplex, context.origin}) == []

      Tunnel.write(tunnel, "still")
      assert_receive {:frame, {:data, 1, "still", false, nil}}, 5_000
      Server.frames(context.server, [{:data, 1, "open", true, nil}])
      assert_receive {^tag, {:data, "open"}}, 5_000
      assert_receive {^tag, :end}, 5_000
      Tunnel.finish(tunnel)
      assert_receive {:frame, {:data, 1, "", true, nil}}, 5_000

      # No stream runs: the process stops.
      pid = tunnel.pid
      assert_receive {:DOWN, ^tag, :process, ^pid, :normal}, 5_000
      Tunnel.cancel(other)
    end

    test "gives the error at once to a tunnel and a request in the queue", context do
      context =
        Map.merge(context, start(enable_connect_protocol: true, max_concurrent_streams: 1))

      tunnel = opened(context, 1)
      queued = open(context)
      queued_tag = queued.tag
      ref = make_ref()
      send(tunnel.pid, {:request, self(), ref, {"GET", "/", [], nil}})
      settle(context)
      assert :queue.len(:sys.get_state(tunnel.pid).queue) == 2

      # The tunnel that runs has no time limit: the queue does not wait for
      # its end.
      Server.frames(context.server, [{:goaway, 1, :no_error, ""}])
      assert_receive {^queued_tag, {:error, {:http2, :unprocessed}}}, 5_000
      assert_receive {^ref, :events, [{:error, {:http2, :unprocessed}}]}, 5_000
      sync(context, tunnel.pid)
      refute_message(tunnel)

      # The tunnel that runs keeps the process.
      assert Process.alive?(tunnel.pid)
      Tunnel.cancel(tunnel)
      assert_receive {:frame, {:rst_stream, 1, :cancel}}, 5_000
      Tunnel.cancel(queued)
    end

    test "gives the error at once to a tunnel that comes after it", context do
      context = Map.merge(context, start())
      tunnel = opened(context, 1)
      pid = tunnel.pid
      Server.frames(context.server, [{:goaway, 1, :no_error, ""}])
      sync(context, pid)

      # The owner had the process before the GOAWAY frame.
      tag = Process.monitor(pid, alias: :demonitor)
      send(pid, {:tunnel, self(), tag, {"websocket", "/", []}})
      assert_receive {^tag, {:error, {:http2, :unprocessed}}}, 5_000
      Tunnel.cancel(%Tunnel{pid: pid, tag: tag})
      Tunnel.cancel(tunnel)
    end
  end

  # The process of the connection handled each frame of the server and each
  # message of the test, also after a GOAWAY frame removed it from the
  # registry.
  defp sync(context, pid) do
    Server.ping(context.server)
    _state = :sys.get_state(pid)
    Server.ping(context.server)
  end
end
