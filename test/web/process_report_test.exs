defmodule Web.ProcessReportTest do
  # The secrets of a URL and of the header fields do not show in the
  # reports of the processes of the library: the status of
  # `:sys.get_status/1`, and the log of a crash. The processes are the
  # engine of a WebSocket and of a WebSocketStream, the engine of an
  # EventSource, the shared HTTP/2 connection of an origin, and the pool of
  # an origin. The message of the error for a URL that is not valid has no
  # password also. See `Web.Internal.Secret`.
  #
  # The tests change the setting `:http_protocols` and start the connection
  # pools again, thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  import ExUnit.CaptureLog

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.HTTP2ScriptServer
  alias Web.Test.Poll
  alias Web.Test.Signals
  alias Web.TestWebSocketServer, as: Server

  @password "s3cret-pw"
  @hidden "[REDACTED]"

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

  # The status of the process, and the log of its crash: the process stops
  # with a reason that has the secret also. The status and the log show the
  # fixed text in the place of each secret.
  #
  # `:sys.terminate/2` answers before the process stops: the log is complete
  # at the stop of the process.
  defp assert_no_secret(pid, secrets, reason) do
    status = inspect(:sys.get_status(pid), limit: :infinity, printable_limit: :infinity)
    ref = Signals.monitor(pid)

    log =
      capture_log(fn ->
        :ok = :sys.terminate(pid, {:test_stop, reason})
        assert_receive {:DOWN, ^ref, :process, ^pid, {:test_stop, _reason}}
      end)

    assert status =~ @hidden
    assert log =~ "terminating"
    assert log =~ @hidden

    for secret <- secrets do
      refute status =~ secret
      refute log =~ secret
    end
  end

  defp url(server, path \\ "/"), do: "ws://user:#{@password}@127.0.0.1:#{server.port}#{path}"

  describe "the engine of a WebSocket" do
    test "an open WebSocket shows no password of its URL" do
      server = Server.start()
      test = self()
      socket = WebSocket.new(url(server))
      WebSocket.add_event_listener(socket, "open", fn _event -> send(test, :open) end)
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive :open
      assert WebSocket.url(socket) == url(server)

      assert_no_secret(socket.address, [@password], Web.URL.new(url(server)))
    end

    test "a WebSocketStream during the handshake shows no password of its URL" do
      server = Server.start()
      stream = WebSocketStream.new(url(server, "/stream"))
      assert_receive {:web_socket_request, _conn, _head}

      assert_no_secret(stream.address, [@password], stream)
    end
  end

  describe "the engine of an EventSource" do
    test "shows no password of its URL" do
      # The `Request` constructor of the library refuses a URL with
      # credentials: the connection fails, and the process waits for
      # `close/1`. The process connects after `new/2` returns.
      source = EventSource.new("http://user:#{@password}@127.0.0.1:1/events")
      Poll.eventually(fn -> EventSource.ready_state(source) == EventSource.closed() end)
      assert source.url =~ @password

      assert_no_secret(source.address, [@password], source)
    end
  end

  describe "the shared HTTP/2 connection" do
    setup do
      use_protocols([:http2])
      {server, port} = HTTP2ScriptServer.start()
      %{server: server, port: port}
    end

    test "shows no value of the header fields with credentials", %{server: server, port: port} do
      headers = [{"authorization", "Bearer token-#{@password}"}, {"cookie", "id=c-#{@password}"}]
      promise = fetch("http://localhost:#{port}/", headers: headers)
      assert_receive {:frame, {:headers, 1, _block, true, true, _priority, _padding}}, 5_000

      # The status 200, and a set-cookie field with incremental indexing
      # (RFC 7541, section 6.2.1): the decoder of the client keeps the field
      # in its table.
      value = "sid=s-#{@password}"
      block = <<0x88, 0x40, 10, "set-cookie", byte_size(value), value::binary>>
      :ok = HTTP2ScriptServer.frames(server, [{:headers, 1, block, false, true, nil, nil}])
      response = await(promise)
      assert Headers.get(response.headers, "set-cookie") == value
      :ok = HTTP2ScriptServer.ping(server)

      connection = HTTP2ScriptServer.connection(port)

      assert_no_secret(
        connection,
        ["token-#{@password}", "c-#{@password}", "s-#{@password}"],
        {"authorization", "Bearer token-#{@password}"}
      )
    end
  end

  describe "the pool of an origin" do
    test "shows no set-cookie field of the table of HPACK of an idle connection" do
      value = "sid=s-#{@password}"
      block = <<0x40, 10, "set-cookie", byte_size(value), value::binary>>
      {:ok, _fields, decoder} = HPACK.decode(block, HPACK.decoder())
      conn = %HTTP2{decoder: decoder}

      pool = Pool.get({:http, "pool.invalid", System.unique_integer([:positive])})
      _state = :sys.replace_state(pool, fn state -> %{state | idle: [conn]} end)

      assert_no_secret(pool, ["s-#{@password}"], {"set-cookie", value})
    end
  end

  describe "the message of an error for a URL that is not valid" do
    test "has no password" do
      text = "ws://user:#{@password}@example.com:99999/"

      errors = [
        catch_error(WebSocket.new(text)),
        catch_error(WebSocket.new("ftp://user:#{@password}@example.com/")),
        catch_error(WebSocket.new("ws://user:#{@password}@example.com/#fragment")),
        catch_error(WebSocketStream.new(text)),
        catch_error(EventSource.new("http://user:#{@password}@example.com:99999/")),
        catch_error(Request.new("http://user:#{@password}@example.com:99999/")),
        catch_error(Response.redirect("http://user:#{@password}@example.com:99999/"))
      ]

      for error <- errors do
        message = Exception.message(error)
        assert message =~ "user:#{@hidden}@example.com"
        refute message =~ @password
      end
    end
  end
end
