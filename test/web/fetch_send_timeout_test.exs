defmodule Web.FetchSendTimeoutTest do
  # The time limit of a send (the setting `:send_timeout`) in a fetch. The
  # test server does not read: the buffers of the sockets become full, and
  # a send of the client cannot complete. The test process is the server.
  #
  # A send of TCP waits only when the bytes of an earlier send did not go:
  # the bytes of one send go to a queue, also when they are more than the
  # buffers. Thus a test sends a large body, and then more bytes.
  #
  # The setting has a small value in these tests: a send fails some
  # milliseconds after the buffers become full. The tests do not wait for
  # a time: they wait for the result of the fetch, and for the end of a
  # process with a monitor. The tests start the connection pools again,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.Poll

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @max_window 2_147_483_647

  # The header block of a response with the status 200: an index of the
  # static table of HPACK.
  @ok <<0x88>>

  # A body that is larger than the buffers of two sockets.
  @body_size 32 * 1024 * 1024

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  # Sets the HTTP versions and a small time limit of a send, and starts
  # the pools again. The functions for the end of a test run in the
  # opposite sequence: the pools start again after the settings are
  # restored.
  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:http_protocols, protocols)
    set_env(:send_timeout, 100)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  defp listen do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port, base: "http://localhost:#{port}"}
  end

  defp accept(context) do
    {:ok, socket} = :gen_tcp.accept(context.listener, 5_000)
    socket
  end

  # A connection that is in the queue of the listener: the client
  # connected again.
  defp connected_again?(context), do: :gen_tcp.accept(context.listener, 0) != {:error, :timeout}

  defp large_body, do: :binary.copy("a", @body_size)

  # ---------------------------------------------------------------------------
  # HTTP/2
  # ---------------------------------------------------------------------------

  # The next connection of the client, after its preface, its SETTINGS
  # frame, and its WINDOW_UPDATE frame.
  defp start(context) do
    socket = accept(context)
    assert :gen_tcp.recv(socket, 24, 5_000) == {:ok, @preface}
    assert [{:settings, _settings}, {:window_update, 0, _increment}] = read(socket, 2)
    socket
  end

  defp read(socket, count) do
    for _index <- 1..count//1 do
      {:ok, <<length::24, _rest::binary>> = header} = :gen_tcp.recv(socket, 9, 5_000)
      {:ok, payload} = if length == 0, do: {:ok, ""}, else: :gen_tcp.recv(socket, length, 5_000)
      {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
      frame
    end
  end

  defp write(socket, frames), do: :ok = :gen_tcp.send(socket, Enum.map(frames, &Frame.encode/1))

  # The server sends PING frames, and does not read the acknowledgements.
  # The result is the error of the send after the client closed the
  # connection.
  defp flood(socket) do
    pings = {:ping, false, "12345678"} |> Frame.encode() |> IO.iodata_to_binary()
    pings = :binary.copy(pings, 1_000)

    Stream.repeatedly(fn -> :gen_tcp.send(socket, pings) end)
    |> Enum.find(&(&1 != :ok))
  end

  describe "the shared HTTP/2 connection" do
    setup do
      use_protocols([:http2])
      context = listen()
      Map.put(context, :origin, {:http, "localhost", context.port})
    end

    test "closes when the server does not read, and the next request uses a new connection",
         context do
      promise = fetch(context.base <> "/first")
      server = start(context)
      assert [{:headers, 1, _block, true, true, nil, nil}] = read(server, 1)
      mux = Multiplex.lookup(context.origin)
      monitor = Process.monitor(mux)

      # The client sends an acknowledgement for each PING frame.
      write(server, [{:settings, []}])
      flood = Task.async(fn -> flood(server) end)

      assert %TypeError{cause: :timeout} = catch_exit(await(promise))
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      assert {:error, _closed} = Task.await(flood, :infinity)
      assert Multiplex.lookup(context.origin) == nil

      # The next request: a new connection.
      promise = fetch(context.base <> "/second")
      server = start(context)
      assert [{:headers, 1, _block, true, true, nil, nil}] = read(server, 1)
      write(server, [{:settings, []}, {:headers, 1, @ok, true, true, nil, nil}])
      assert await(promise).status == 200
      assert Multiplex.lookup(context.origin) not in [nil, mux]
    end

    test "gives the error to a request whose head does not go, and does not send it again",
         context do
      # The first request opens the connection, and the server gives
      # windows that are larger than the body.
      promise = fetch(context.base <> "/first")
      server = start(context)
      assert [{:headers, 1, _block, true, true, nil, nil}] = read(server, 1)

      write(server, [
        {:settings, [initial_window_size: @max_window]},
        {:window_update, 0, @max_window - 65_535},
        {:headers, 1, @ok, true, true, nil, nil}
      ])

      assert await(promise).status == 200
      assert read(server, 1) == [:settings_ack]
      mux = Multiplex.lookup(context.origin)
      monitor = Process.monitor(mux)

      # The body goes in the window, and the server reads only the head of
      # its request. The head of the next request waits for the body.
      post = fetch(context.base <> "/second", method: "POST", body: large_body())
      assert [{:headers, 3, _block, false, true, nil, nil}] = read(server, 1)
      get = fetch(context.base <> "/third")
      assert %TypeError{cause: :timeout} = catch_exit(await(get))
      assert %TypeError{cause: :closed} = catch_exit(await(post))
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      assert Multiplex.lookup(context.origin) == nil
      refute connected_again?(context)
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP/1.1
  # ---------------------------------------------------------------------------

  describe "a connection of HTTP/1.1" do
    setup do
      use_protocols([:http1])
      listen()
    end

    # The head of a request, to its blank line.
    defp read_head(socket, head \\ "") do
      if String.ends_with?(head, "\r\n\r\n") do
        head
      else
        {:ok, byte} = :gen_tcp.recv(socket, 1, 5_000)
        read_head(socket, head <> byte)
      end
    end

    defp respond(socket),
      do: :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")

    test "gives the error to a request whose body does not go", context do
      chunks = Stream.repeatedly(fn -> :binary.copy("a", 65_536) end)
      body = ReadableStream.from(Stream.take(chunks, div(@body_size, 65_536)))
      promise = fetch(context.base <> "/", method: "POST", body: body, duplex: "half")
      server = accept(context)
      assert "POST / HTTP/1.1\r\n" <> _fields = read_head(server)
      assert %TypeError{cause: :timeout} = catch_exit(await(promise))
      refute connected_again?(context)
    end

    test "gives the error to a request after a body that did not go, and does not send it again",
         context do
      # The server answers before it reads the body. The connection goes
      # back to the pool, and its body waits in the queue of the socket.
      # The request process gives the connection back after it settles the
      # promise of the response: the test waits for the connection in the
      # pool. Else the next request can get a new connection.
      promise = fetch(context.base <> "/first", method: "POST", body: large_body())
      server = accept(context)
      assert "POST /first HTTP/1.1\r\n" <> _fields = read_head(server)
      respond(server)
      assert await(promise).status == 200
      pool = Pool.get({:http, "localhost", context.port})
      Poll.eventually(fn -> length(:sys.get_state(pool).idle) == 1 end)

      # The next request uses the connection. Its head waits for the body.
      promise = fetch(context.base <> "/second")
      assert %TypeError{cause: :timeout} = catch_exit(await(promise))
      refute connected_again?(context)
    end
  end
end
