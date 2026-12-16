defmodule Web.FetchHTTP2GoawayTest do
  # A second GOAWAY frame with a larger last stream identifier (RFC 9113,
  # section 6.8) in a fetch on the shared connection of HTTP/2. A server
  # must not send it. The test process is the server: it reads the frames
  # of the client, and it sends the frames of the test.
  #
  # The tests start the connection pools again, thus they do not run at
  # the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Multiplex

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # The header blocks of a response with the status 200, 204, and 500:
  # an index of the static table of HPACK.
  @ok <<0x88>>
  @no_content <<0x89>>
  @server_error <<0x8E>>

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

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, base: "http://localhost:#{port}", origin: {:http, "localhost", port}}
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # The next connection of the client, after its preface, its SETTINGS
  # frame, and its WINDOW_UPDATE frame.
  defp accept(context) do
    {:ok, socket} = :gen_tcp.accept(context.listener, 5_000)
    assert :gen_tcp.recv(socket, 24, 5_000) == {:ok, @preface}
    assert [{:settings, _settings}, {:window_update, 0, _increment}] = read(socket, 2)
    socket
  end

  # The next frames of the client.
  defp read(socket, count) do
    for _index <- 1..count//1 do
      {:ok, <<length::24, _rest::binary>> = header} = :gen_tcp.recv(socket, 9, 5_000)
      {:ok, payload} = if length == 0, do: {:ok, ""}, else: :gen_tcp.recv(socket, length, 5_000)
      {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
      frame
    end
  end

  defp write(socket, frames), do: :ok = :gen_tcp.send(socket, Enum.map(frames, &Frame.encode/1))

  # The path of the request of a HEADERS frame. Each header block of a
  # connection goes through the decoder of the connection.
  defp path(block, decoder) do
    {:ok, fields, decoder} = HPACK.decode(IO.iodata_to_binary(block), decoder)
    {":path", path} = List.keyfind(fields, ":path", 0)
    {path, decoder}
  end

  # The processes of the requests of a connection.
  defp request_processes(mux),
    do: for({_ref, entry} <- :sys.get_state(mux).entries, do: entry.pid)

  test "a second GOAWAY frame with a larger identifier starts no request again", context do
    # Two requests on one connection: the streams 1 and 3.
    first = fetch(context.base <> "/first")
    old = accept(context)
    assert [{:headers, 1, block, true, true, nil, nil}] = read(old, 1)
    assert {"/first", decoder} = path(block, HPACK.decoder())
    write(old, [{:settings, []}, :settings_ack])
    assert read(old, 1) == [:settings_ack]

    mux = Multiplex.get(context.origin)
    monitor = Process.monitor(mux)
    [first_process] = request_processes(mux)

    second = fetch(context.base <> "/second")
    assert [{:headers, 3, block, true, true, nil, nil}] = read(old, 1)
    assert {"/second", _decoder} = path(block, decoder)
    [second_process] = request_processes(mux) -- [first_process]

    # The server did not process the stream 3. The process of the second
    # request stops until the old connection handled the GOAWAY frame:
    # after that, the old connection is not the connection of new
    # requests. The call of `:sys` comes after the message of the socket.
    true = :erlang.suspend_process(second_process)
    :erlang.trace(mux, true, [:receive])
    write(old, [{:goaway, 1, :no_error, ""}])
    assert_receive {:trace, ^mux, :receive, {:tcp, _socket, _data}}, 5_000
    :erlang.trace(mux, false, [:receive])
    conn = :sys.get_state(mux).conn
    refute HTTP2.open?(conn, :write)
    assert HTTP2.open_request_count(conn) == 1

    # The request goes again, on a new connection.
    true = :erlang.resume_process(second_process)
    new = accept(context)
    assert [{:headers, 1, block, true, true, nil, nil}] = read(new, 1)
    assert {"/second", _decoder} = path(block, HPACK.decoder())

    # The second GOAWAY frame has a larger identifier, and the server
    # answers the stream 3 on the old connection. These frames have no
    # effect: the request of the stream 3 does not come back. The response
    # of the stream 1 comes.
    write(old, [
      {:goaway, 3, :no_error, ""},
      {:headers, 3, @server_error, true, true, nil, nil},
      {:headers, 1, @ok, true, true, nil, nil}
    ])

    assert await(first).status == 200

    # The old connection has no stream, and it takes no new stream: its
    # process stops.
    assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000

    # The response of the second request is the response of the new
    # connection. The client sent that request one time on the new
    # connection: its next frames are the two acknowledgements.
    write(new, [
      {:settings, []},
      :settings_ack,
      {:headers, 1, @no_content, true, true, nil, nil},
      {:ping, false, "12345678"}
    ])

    assert await(second).status == 204
    assert read(new, 2) == [:settings_ack, {:ping, true, "12345678"}]

    # No other connection starts.
    assert :gen_tcp.accept(context.listener, 0) == {:error, :timeout}
    assert Multiplex.get(context.origin) != mux
  end
end
