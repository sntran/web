defmodule Web.TunnelNghttp2Test do
  # The interoperation of the tunnels of the extended CONNECT (RFC 8441),
  # `Web.Dispatcher.HTTP.Tunnel`, with nghttp2: the server is the module
  # `http2` of Node.js with the setting `enableConnectProtocol`, see the
  # routes `tunnels` of `test/support/nghttp2/server.js`. The tests have
  # the tag `:nghttp2`: the test helper excludes them on a machine that has
  # no Node.js 14 or later.
  #
  # The tests change the settings and start the connection pools again,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  @moduletag :nghttp2

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Tunnel

  @server Path.expand("../support/nghttp2/server.js", __DIR__)
  @ssl_directory Path.expand("../support/ssl", __DIR__)

  @mebibyte 1_048_576

  # The window that the client gives the server for each stream.
  @window 4 * @mebibyte

  # The data of the route `/tunnel/bytes`: the byte at the position `i` is
  # `rem(i, 251)`.
  @cycle for byte <- 0..250, into: <<>>, do: <<byte>>

  setup_all do
    {connect, connect_close} = start_server(["--connect"])
    {plain, plain_close} = start_server([])

    on_exit(fn ->
      connect_close.()
      plain_close.()
    end)

    %{
      plain: {:http, "127.0.0.1", connect.plain},
      secure: {:https, "localhost", connect.secure},
      base: "http://127.0.0.1:#{connect.plain}",
      no_connect: {:http, "127.0.0.1", plain.plain}
    }
  end

  # Starts a server of Node.js. Returns its ports, and the function that
  # stops it: the standard input of the server closes, and the function
  # waits for the close of its connections.
  defp start_server(arguments) do
    node = System.find_executable("node") || raise "The program `node` is not on this machine."

    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        {:line, 1_024},
        args: [@server | arguments]
      ])

    receive do
      {^port, {:data, {:eol, "ports " <> ports}}} ->
        [plain, secure] = ports |> String.split() |> Enum.map(&String.to_integer/1)
        {%{plain: plain, secure: secure}, fn -> stop_server(port, plain) end}

      {^port, {:exit_status, status}} ->
        raise "The server of Node.js stopped with the status #{status}."
    after
      30_000 -> raise "The server of Node.js did not write its ports."
    end
  end

  # A connection that the stop of the server resets also tells that the
  # server stopped.
  defp stop_server(port, plain) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    case :gen_tcp.connect({127, 0, 0, 1}, plain, [:binary, active: true]) do
      {:ok, socket} -> assert_receive {:tcp_closed, ^socket}, 10_000
      {:error, reason} when reason in [:econnrefused, :econnreset] -> :ok
    end
  end

  setup context do
    use_protocols([:http2])
    expect_no_server_error(context.base)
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

  # Sets the HTTP versions, trusts the certificate authority of the server,
  # and starts the pools again: each test has new connections.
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

  # The server has no error of the protocol in its log after a test: see
  # `Web.FetchNghttp2Test`.
  defp expect_no_server_error(base) do
    on_exit(fn -> assert json(base <> "/log") == [] end)
  end

  defp json(url), do: url |> fetch() |> await() |> Response.json() |> await()

  defp open(origin, path, headers \\ []), do: Tunnel.open(origin, path, "websocket", headers)

  # The response of the server: a 2xx status opens the tunnel.
  defp response(%Tunnel{tag: tag}) do
    assert_receive {^tag, {:response, status, headers}}, 10_000
    {status, headers}
  end

  # The data of the server to the end of its side. The owner gives the
  # credit of each part.
  defp data_to_end(%Tunnel{tag: tag} = tunnel, acc \\ []) do
    receive do
      {^tag, {:data, data}} ->
        Tunnel.credit(tunnel, byte_size(data))
        data_to_end(tunnel, [acc | data])

      {^tag, :end} ->
        IO.iodata_to_binary(acc)

      {^tag, other} ->
        flunk("unexpected message of the tunnel: #{inspect(other)}")
    after
      10_000 -> flunk("the server did not end its side")
    end
  end

  # `size` bytes of data of the server, with no credit.
  defp data(%Tunnel{tag: tag} = tunnel, size, acc \\ []) do
    if size <= 0 do
      IO.iodata_to_binary(acc)
    else
      assert_receive {^tag, {:data, data}}, 10_000
      data(tunnel, size - byte_size(data), [acc | data])
    end
  end

  defp sent(%Tunnel{tag: tag}) do
    assert_receive {^tag, :sent}, 10_000
  end

  defp hex(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp cycle(size) do
    :binary.copy(@cycle, div(size, 251) + 1) |> binary_part(0, size)
  end

  describe "a tunnel" do
    test "sends the pseudo-header fields of RFC 8441, and the fields of the owner", context do
      tunnel = open(context.plain, "/tunnel/fields?room=1", [{"sec-websocket-version", "13"}])
      assert {200, _headers} = response(tunnel)
      fields = tunnel |> data_to_end() |> JSON.decode!()
      {:http, host, port} = context.plain
      authority = "#{host}:#{port}"

      assert %{
               ":method" => "CONNECT",
               ":protocol" => "websocket",
               ":scheme" => "http",
               ":authority" => ^authority,
               ":path" => "/tunnel/fields?room=1",
               "sec-websocket-version" => "13"
             } = fields

      refute Map.has_key?(fields, "connection")
      refute Map.has_key?(fields, "upgrade")
      Tunnel.finish(tunnel)
      Tunnel.cancel(tunnel)
    end

    for {name, key} <- [{"with no TLS", :plain}, {"with TLS", :secure}] do
      test "#{name} gives the response, and the server sends back each write", context do
        headers = [{"sec-websocket-protocol", "chat, superchat"}]
        tunnel = open(context[unquote(key)], "/tunnel/echo", headers)
        assert {200, headers} = response(tunnel)
        assert {"sec-websocket-protocol", "chat"} in headers

        Tunnel.write(tunnel, "hello, ")
        Tunnel.write(tunnel, ["wor", ?l, "d"])
        Tunnel.write(tunnel, "")
        for _write <- 1..3, do: sent(tunnel)
        assert data(tunnel, 12) == "hello, world"

        # The end of the side of the client ends the side of the server.
        Tunnel.finish(tunnel)
        assert data_to_end(tunnel) == ""
        Tunnel.cancel(tunnel)
      end
    end

    test "sends writes larger than the windows of the server, in their sequence", context do
      tunnel = open(context.plain, "/tunnel/digest")
      assert {200, _headers} = response(tunnel)
      bytes = :crypto.strong_rand_bytes(10 * @mebibyte)
      parts = for <<part::binary-size(@mebibyte) <- bytes>>, do: part
      Enum.each(parts, &Tunnel.write(tunnel, &1))
      Tunnel.finish(tunnel)
      for _part <- parts, do: sent(tunnel)

      assert tunnel |> data_to_end() |> JSON.decode!() ==
               %{"size" => byte_size(bytes), "sha256" => hex(bytes)}

      Tunnel.cancel(tunnel)
    end

    test "holds one window of the data of the server until the credit of the owner", context do
      size = 3 * @window
      tunnel = open(context.plain, "/tunnel/bytes?size=#{size}")
      assert {200, _headers} = response(tunnel)
      first = data(tunnel, @window)
      assert byte_size(first) == @window

      # The window of the stream is empty: the server waits for the
      # credit, and a request on the same connection completes.
      assert :sys.get_state(tunnel.pid).conn.streams[1].receive_window == 0
      response = "#{context.base}/bytes?size=100000" |> fetch() |> await()
      bytes = response |> Response.bytes() |> await() |> Uint8Array.to_binary()
      assert bytes == cycle(100_000)
      assert :sys.get_state(tunnel.pid).conn.streams[1].receive_window == 0

      Tunnel.credit(tunnel, @window)
      assert first <> data_to_end(tunnel) == cycle(size)
      Tunnel.finish(tunnel)
      Tunnel.cancel(tunnel)
    end

    test "continues after the end of the side of the server", context do
      name = "half-#{System.unique_integer([:positive])}"
      tunnel = open(context.plain, "/tunnel/half?name=#{name}")
      assert {200, _headers} = response(tunnel)
      assert data_to_end(tunnel) == ""

      Tunnel.write(tunnel, "after ")
      Tunnel.write(tunnel, "the end")
      Tunnel.finish(tunnel)
      sent(tunnel)
      sent(tunnel)

      assert json("#{context.base}/tunnel/closed?name=#{name}") ==
               %{"size" => 13, "sha256" => hex("after the end")}

      # The two sides ended: the connection has no stream and no tunnel.
      state = :sys.get_state(tunnel.pid)
      assert state.conn.streams == %{}
      assert state.entries == %{}
      Tunnel.cancel(tunnel)
    end

    test "with a status that is not 2xx ends with no other message", context do
      tunnel = open(context.plain, "/tunnel/refuse?status=403")
      assert {403, _headers} = response(tunnel)

      # A second tunnel on the same connection: the messages of the first
      # tunnel came before its messages.
      other = open(context.plain, "/tunnel/fields")
      assert {200, _headers} = response(other)
      assert is_binary(data_to_end(other))
      tag = tunnel.tag
      refute_received {^tag, _message}
      # The stream of the refusal is closed, and the client does not read
      # its body. The stream 3 waits for the end of the side of the owner.
      state = :sys.get_state(tunnel.pid)
      assert Map.keys(state.entries) == [other.tag]
      assert Map.keys(state.conn.streams) == [3]
      Tunnel.cancel(other)
      Tunnel.cancel(tunnel)
    end
  end

  describe "the end of a tunnel" do
    test "at a cancel resets the stream with the code CANCEL", context do
      name = "cancel-#{System.unique_integer([:positive])}"
      tunnel = open(context.plain, "/tunnel/open?name=#{name}")
      assert {200, _headers} = response(tunnel)
      Tunnel.cancel(tunnel)
      assert json("#{context.base}/tunnel/closed?name=#{name}") == %{"code" => 8, "open" => true}
      tag = tunnel.tag
      refute_received {^tag, _message}
    end

    test "at the stop of the owner resets the stream with the code CANCEL", context do
      name = "stop-#{System.unique_integer([:positive])}"
      test = self()

      owner =
        spawn(fn ->
          tunnel = open(context.plain, "/tunnel/open?name=#{name}")
          send(test, {:response, response(tunnel)})
          Process.sleep(:infinity)
        end)

      assert_receive {:response, {200, _headers}}, 10_000
      Process.exit(owner, :kill)
      assert json("#{context.base}/tunnel/closed?name=#{name}") == %{"code" => 8, "open" => true}
    end

    test "at a RST_STREAM frame of the server is an error", context do
      tunnel = open(context.plain, "/tunnel/reset?code=2")
      assert {200, _headers} = response(tunnel)
      assert data(tunnel, 5) == "reset"
      tag = tunnel.tag
      error = {:http2, {:server_closed_request, :internal_error}}
      assert_receive {^tag, {:error, ^error}}, 10_000
      Tunnel.cancel(tunnel)
    end

    test "at a RST_STREAM frame with NO_ERROR after the end of the server is an error",
         context do
      tunnel = open(context.plain, "/tunnel/fields?read=no")
      assert {200, _headers} = response(tunnel)
      assert tunnel |> data_to_end() |> JSON.decode!() |> Map.has_key?(":protocol")
      tag = tunnel.tag
      error = {:http2, {:server_closed_request, :no_error}}
      assert_receive {^tag, {:error, ^error}}, 10_000
      Tunnel.cancel(tunnel)
    end

    test "at a GOAWAY frame of the server continues for a tunnel that the server read",
         context do
      tunnel = open(context.plain, "/tunnel/goaway")
      assert {200, _headers} = response(tunnel)
      Tunnel.write(tunnel, "still open")
      sent(tunnel)
      assert data(tunnel, 10) == "still open"
      Tunnel.finish(tunnel)
      assert data_to_end(tunnel) == ""

      # No stream runs: the process of the connection stops, and a new
      # tunnel goes to a new connection.
      tag = tunnel.tag
      pid = tunnel.pid
      assert_receive {:DOWN, ^tag, :process, ^pid, :normal}, 10_000
      other = open(context.plain, "/tunnel/fields")
      refute other.pid == pid
      assert {200, _headers} = response(other)
      Tunnel.cancel(other)
    end
  end

  test "is an error when the server does not permit the extended CONNECT", context do
    tunnel = open(context.no_connect, "/tunnel/echo")
    tag = tunnel.tag
    assert_receive {^tag, {:error, :no_extended_connect}}, 10_000
    assert HTTP2.extended_connect(:sys.get_state(tunnel.pid).conn) == false
    Tunnel.cancel(tunnel)
  end
end
