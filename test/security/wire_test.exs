defmodule Web.Security.WireTest do
  # The response side of the HTTP client and the connection pools against a
  # malicious server: the parsers of HTTP/1.1 and HTTP/2, the shared
  # connection of HTTP/2, the process of a request, and the pools of the
  # origins. In each test, the test process starts a server on a local
  # socket. Each test asserts the safe behavior: a cost that has a limit,
  # and an error in place of a loop with no end.
  #
  # The tests start the connection pools again, and measure the memory of
  # processes and of the VM. Thus no test of this module runs at the same
  # time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Multiplex

  @moduletag timeout: 60_000
  @moduletag capture_log: true

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @ssl_directory Path.expand("../support/ssl", __DIR__)

  # The header block of a response with the status 200: an index of the
  # static table of HPACK.
  @ok <<0x88>>

  # A raw HTTP/1.1 server for the first `count` origins. Each origin has a
  # different address of 127.0.0.0/8, thus a different host for the
  # client. The server has a listener on each of these addresses, and all
  # the listeners have the same port. `respond` gets the port and the
  # request target, and gives the bytes of the response. Each connection
  # stays open until the client closes it. The links stop the server and
  # its connections at the end of the test.
  defmodule Origins do
    @moduledoc false

    # The address of origin number `index`: an address of 127.0.0.0/8.
    def address(index), do: {127, 0, div(index, 250), rem(index, 250) + 2}

    def start(count, respond, options \\ []) do
      socket_options =
        Keyword.get(options, :raw, []) ++ [:binary, active: false, reuseaddr: true, backlog: 1024]

      {port, listeners} = listen(Enum.map(0..(count - 1), &address/1), socket_options)

      for listener <- listeners do
        {:ok, pid} = Task.start_link(fn -> accept(listener, port, respond) end)
        :ok = :gen_tcp.controlling_process(listener, pid)
      end

      port
    end

    # The system gives a free port for the first address. The listeners of
    # the other addresses use that port. When a different socket has that
    # port on one of these addresses, the server closes its listeners and
    # starts again with a new port.
    defp listen([first | others] = addresses, options) do
      {:ok, listener} = :gen_tcp.listen(0, [ip: first] ++ options)
      {:ok, port} = :inet.port(listener)

      case listen_each(others, port, options, [listener]) do
        {:ok, listeners} -> {port, listeners}
        :eaddrinuse -> listen(addresses, options)
      end
    end

    defp listen_each([], _port, _options, listeners), do: {:ok, listeners}

    defp listen_each([address | others], port, options, listeners) do
      case :gen_tcp.listen(port, [ip: address] ++ options) do
        {:ok, listener} ->
          listen_each(others, port, options, [listener | listeners])

        {:error, :eaddrinuse} ->
          Enum.each(listeners, &:gen_tcp.close/1)
          :eaddrinuse
      end
    end

    defp accept(listen, port, respond) do
      case :gen_tcp.accept(listen) do
        {:ok, socket} ->
          {:ok, pid} =
            Task.start_link(fn ->
              receive do
                :socket -> serve(socket, port, respond, "")
              end
            end)

          :ok = :gen_tcp.controlling_process(socket, pid)
          send(pid, :socket)
          accept(listen, port, respond)

        {:error, _reason} ->
          :ok
      end
    end

    defp serve(socket, port, respond, buffer) do
      case :binary.split(buffer, "\r\n\r\n") do
        [head, rest] ->
          [request_line | _fields] = String.split(head, "\r\n")
          [_method, target, _version] = String.split(request_line, " ")
          _result = :gen_tcp.send(socket, respond.(port, target))
          serve(socket, port, respond, rest)

        [_part] ->
          case :gen_tcp.recv(socket, 0) do
            {:ok, data} -> serve(socket, port, respond, buffer <> data)
            {:error, _reason} -> :gen_tcp.close(socket)
          end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp listen(transport \\ :gen_tcp)

  defp listen(:gen_tcp) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    {listener, port}
  end

  defp listen(:ssl) do
    {:ok, listener} =
      :ssl.listen(0,
        mode: :binary,
        active: false,
        reuseaddr: true,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
        alpn_preferred_protocols: ["h2"],
        ip: {127, 0, 0, 1}
      )

    {:ok, {_address, port}} = :ssl.sockname(listener)
    on_exit(fn -> :ssl.close(listener) end)
    {listener, port}
  end

  # A server process. The test stops it at its end.
  defp serve(fun) do
    pid = spawn_link(fun)

    on_exit(fn ->
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end)

    pid
  end

  # The functions of the socket of a server: `:gen_tcp` has a port, and
  # `:ssl` has a record.
  defp recv(socket, size, timeout) when is_port(socket), do: :gen_tcp.recv(socket, size, timeout)
  defp recv(socket, size, timeout), do: :ssl.recv(socket, size, timeout)
  defp send_data(socket, data) when is_port(socket), do: :gen_tcp.send(socket, data)
  defp send_data(socket, data), do: :ssl.send(socket, data)

  # Reads the bytes of the client until it closes the connection.
  defp drain(socket) do
    case recv(socket, 0, :infinity) do
      {:ok, _data} -> drain(socket)
      error -> error
    end
  end

  # Reads the head of an HTTP/1.1 request.
  defp read_head(socket, acc \\ "") do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, data} = recv(socket, 0, 5_000)
      read_head(socket, acc <> data)
    end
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

  # Sets the HTTP versions, trusts the certificate authority of the tests,
  # and starts the pools again. The functions for the end of a test run in
  # the opposite sequence: the pools start again after the settings are
  # restored.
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

  defp fresh_pools do
    restart_pools()
    on_exit(&restart_pools/0)
  end

  # The next connection of HTTP/2, after the preface of the client, its
  # SETTINGS frame, and its WINDOW_UPDATE frame.
  defp accept_h2(listener) when is_port(listener) do
    {:ok, socket} = :gen_tcp.accept(listener, 5_000)
    start_h2(socket)
  end

  defp accept_h2(listener) do
    {:ok, socket} = :ssl.transport_accept(listener, 5_000)
    {:ok, socket} = :ssl.handshake(socket, 5_000)
    start_h2(socket)
  end

  defp start_h2(socket) do
    {:ok, @preface} = recv(socket, 24, 5_000)
    {:settings, _settings} = read_frame(socket)
    {:window_update, 0, _increment} = read_frame(socket)
    socket
  end

  defp read_frame(socket) do
    {:ok, <<length::24, _rest::binary>> = header} = recv(socket, 9, 5_000)
    {:ok, payload} = if length == 0, do: {:ok, ""}, else: recv(socket, length, 5_000)
    {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
    frame
  end

  # Reads frames until the frame that `fun` accepts.
  defp read_until(socket, fun) do
    frame = read_frame(socket)
    if fun.(frame), do: frame, else: read_until(socket, fun)
  end

  defp write_frames(socket, frames),
    do: :ok = send_data(socket, Enum.map(frames, &Frame.encode/1))

  # The host of origin number `index`: the text of its address.
  defp host(index), do: index |> Origins.address() |> :inet.ntoa() |> to_string()

  # The server gives a small maximum segment size (TCP_MAXSEG) to the
  # client. Then the send buffer of a client socket on the loopback
  # interface is as small as on the Internet, and a test with many
  # connections needs little memory.
  @small_segments [raw: [{:raw, 6, 2, <<536::native-32>>}]]

  defp pools do
    for {_id, pid, _type, [Web.Dispatcher.HTTP.Pool]} <-
          DynamicSupervisor.which_children(Web.Dispatcher.HTTP.Connections),
        do: pid
  end

  # The idle connections of the pools. A pool that stopped has none: the
  # supervisor can list a pool for a short time after its stop.
  defp idle_connections(pools) do
    Enum.flat_map(pools, fn pool ->
      try do
        :sys.get_state(pool).idle
      catch
        :exit, _reason -> []
      end
    end)
  end

  defp fetch_text(url),
    do: url |> Web.fetch() |> Web.await() |> Web.Response.text() |> Web.await()

  # The reductions of a new process that starts with a large heap. The
  # process does few garbage collections, thus the count shows the copies
  # of a list (`++`), which `Web.Test.Cost.reductions/1` does not show well.
  defp reductions_with_heap(fun) do
    parent = self()
    tag = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          {:reductions, before} = Process.info(self(), :reductions)
          _result = fun.()
          {:reductions, later} = Process.info(self(), :reductions)
          send(parent, {tag, later - before})
        end,
        [:monitor, min_heap_size: 1_000_000]
      )

    receive do
      {^tag, count} ->
        Process.demonitor(monitor, [:flush])
        count

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  # ---------------------------------------------------------------------------
  # HW-1 and BR-3: the header section
  # ---------------------------------------------------------------------------

  describe "HTTP/1.1 header section" do
    # The server sends a head with `count` field lines of one name: 6
    # bytes for each line, thus the head is in the limit of 256 KiB of the
    # parser. The result is the reductions of the process of the request.
    defp head_reductions(count) do
      {listener, port} = listen()
      lines = :binary.copy("a: b\r\n", count)

      serve(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        read_head(socket)
        :ok = :gen_tcp.send(socket, ["HTTP/1.1 200 OK\r\n", lines, "content-length: 0\r\n\r\n"])
        drain(socket)
      end)

      promise = fetch("http://localhost:#{port}/")
      assert await(promise).status == 200
      # The process keeps the outcome for the linger time: it is alive.
      {:reductions, reductions} = Process.info(promise.pid, :reductions)
      reductions
    end

    # Before, `Web.Headers.__network__/1` appended each value to the end of
    # the list of its name: the cost was quadratic in the number of fields
    # of a name. 32,000 fields (192 KB) cost 15 million reductions (1.9 s).
    test "many field lines of one name cost linear time" do
      small = head_reductions(4_000)
      large = head_reductions(32_000)

      # Eight times the fields must cost approximately eight times the
      # reductions.
      assert large < 12 * small,
             "4,000 fields: #{small} reductions; 32,000 fields: #{large} reductions"
    end
  end

  describe "Headers" do
    # Before, `Web.Headers.new/1` added a value to the end of the list of
    # its name with `++`: the cost of N fields of one name was quadratic.
    test "BR-3: the headers with many fields of one name cost linear time" do
      small = for _index <- 1..10_000, do: {"set-cookie", "a"}
      large = for _index <- 1..20_000, do: {"set-cookie", "a"}

      small_cost = reductions_with_heap(fn -> Web.Headers.new(small) end)
      large_cost = reductions_with_heap(fn -> Web.Headers.new(large) end)

      assert large_cost < 2.5 * small_cost,
             "10,000 fields cost #{small_cost} reductions, 20,000 fields cost #{large_cost}"
    end
  end

  # ---------------------------------------------------------------------------
  # HW-4: the chunked body of HTTP/1.1
  # ---------------------------------------------------------------------------

  describe "HTTP/1.1 chunked body" do
    # The server sends a chunked body of `count` chunks of one byte. No
    # process reads the body. The result is the memory of the process of
    # the request at the end of the body. A call trace of
    # `Exchange.finish/0` tells the end.
    defp chunked_memory(count) do
      {listener, port} = listen()
      chunks = :binary.copy("1\r\nx\r\n", count)

      server =
        serve(fn ->
          {:ok, socket} = :gen_tcp.accept(listener, 5_000)
          read_head(socket)
          head = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"
          :ok = :gen_tcp.send(socket, [head, chunks])
          # The last chunk comes after the promise settled: the process of
          # the request then holds the pieces of the body.
          receive do: (:last_chunk -> :ok = :gen_tcp.send(socket, "0\r\n\r\n"))
          drain(socket)
        end)

      finish = {Web.Dispatcher.HTTP.Exchange, :finish, 0}
      :erlang.trace_pattern(finish, true, [:local])
      on_exit(fn -> :erlang.trace_pattern(finish, false, [:local]) end)
      promise = fetch("http://localhost:#{port}/")
      pid = promise.pid
      :erlang.trace(pid, true, [:call])
      assert await(promise).status == 200
      send(server, :last_chunk)
      assert_receive {:trace, ^pid, :call, {Web.Dispatcher.HTTP.Exchange, :finish, []}}, 5_000
      :erlang.trace(pid, false, [:call])
      :erlang.garbage_collect(pid)
      {:memory, memory} = Process.info(pid, :memory)
      memory
    end

    # Before, the backpressure counted the bytes of the pieces, not the
    # pieces: a piece of one byte cost approximately 100 bytes of memory.
    # 65,000 chunks (390 KB on the network, under the limit of 64 KiB) cost
    # 6.7 MB.
    test "chunks of one byte do not make a held body much larger than its bytes" do
      small = chunked_memory(1_000)
      large = chunked_memory(65_000)

      # The process can keep the 64,000 bytes more, but not 100 times
      # their size.
      assert large < small + 4 * 64_000,
             "1,000 chunks: #{small} bytes; 65,000 chunks: #{large} bytes"
    end
  end

  # ---------------------------------------------------------------------------
  # HW-2: GOAWAY
  # ---------------------------------------------------------------------------

  describe "HTTP/2 GOAWAY" do
    # On each connection, the server sends its SETTINGS frame, a GOAWAY
    # frame with the last stream identifier 1, and a GOAWAY frame with the
    # last stream identifier 0. The first frame makes the client think
    # that the server accepted a stream. The second frame takes back the
    # stream of the request: RFC 9113, section 6.8, permits a smaller
    # identifier. Before, the request then went again with no limit and no
    # wait. The connection `limit` answers the request with the status 200.
    # The server tells the test the number of each connection.
    defp take_back_each_stream(listener, test, limit, connection \\ 1) do
      socket = accept_h2(listener)
      read_until(socket, &match?({:headers, 1, _, _, true, _, _}, &1))
      send(test, {:connection, connection})

      if connection < limit do
        write_frames(socket, [
          {:settings, []},
          {:goaway, 1, :no_error, ""},
          {:goaway, 0, :no_error, ""}
        ])

        drain(socket)
        take_back_each_stream(listener, test, limit, connection + 1)
      else
        write_frames(socket, [{:settings, []}, {:headers, 1, @ok, true, true, nil, nil}])
        drain(socket)
      end
    end

    defp count_connections(count) do
      receive do
        {:connection, _number} -> count_connections(count + 1)
      after
        0 -> count
      end
    end

    # The result of the request, and the number of connections.
    defp goaway_loop(transport, url) do
      {listener, port} = listen(transport)
      test = self()
      serve(fn -> take_back_each_stream(listener, test, 50) end)

      result =
        try do
          {:ok, await(fetch(url <> "#{port}/")).status}
        catch
          :exit, reason -> {:error, reason}
        end

      {result, count_connections(0)}
    end

    # Before: 50 connections in 28 ms, and 2,000 connections in 1.1 s. The
    # request never ended while the server continued.
    test "with prior knowledge, a server that takes back each stream does not keep the request in a loop" do
      use_protocols([:http2])
      {result, connections} = goaway_loop(:gen_tcp, "http://localhost:")

      assert connections <= 7 and match?({:error, _reason}, result),
             "#{connections} connections, result #{inspect(result)}"
    end

    # The same loop with TLS and ALPN: each new attempt is a new TLS
    # handshake.
    test "with TLS and ALPN, a server that takes back each stream does not keep the request in a loop" do
      use_protocols([:http1, :http2])
      {result, connections} = goaway_loop(:ssl, "https://localhost:")

      assert connections <= 7 and match?({:error, _reason}, result),
             "#{connections} connections, result #{inspect(result)}"
    end
  end

  # ---------------------------------------------------------------------------
  # HW-3 and HW-4: DATA frames
  # ---------------------------------------------------------------------------

  describe "HTTP/2 DATA frames" do
    setup do
      use_protocols([:http2])
      :ok
    end

    # The server answers the request with the status 200 and no END_STREAM.
    # The result is the socket of the server and the promise of the
    # request. No process reads the body.
    defp open_body(listener, port) do
      test = self()

      serve(fn ->
        socket = accept_h2(listener)
        read_until(socket, &match?({:headers, 1, _, _, _, _, _}, &1))
        write_frames(socket, [{:settings, []}, {:headers, 1, @ok, false, true, nil, nil}])
        :ok = :gen_tcp.controlling_process(socket, test)
        send(test, {:socket, socket})
        receive do: (:never -> :ok)
      end)

      promise = fetch("http://localhost:#{port}/")
      assert await(promise).status == 200
      assert_receive {:socket, socket}, 5_000
      {socket, promise}
    end

    # Sends `count` DATA frames with `data` on the stream 1, in blocks of
    # 10,000 frames, and then a PING frame. The ACK of the PING tells that
    # the process of the connection read each frame and sent its events.
    # The result is the memory of the process of the request: the pieces
    # that it holds, and the messages in its mailbox.
    defp data_memory(socket, promise, count, data) do
      frame = IO.iodata_to_binary(Frame.encode({:data, 1, data, false, nil}))

      for _block <- 1..div(count, 10_000)//1,
          do: :ok = :gen_tcp.send(socket, :binary.copy(frame, 10_000))

      write_frames(socket, [{:ping, false, "probe..."}])
      read_until(socket, &(&1 == {:ping, true, "probe..."}))
      :erlang.garbage_collect(promise.pid)
      {:memory, memory} = Process.info(promise.pid, :memory)
      memory
    end

    # Before, an empty DATA frame without END_STREAM gave an empty piece of
    # the body, and the backpressure counted bytes: the empty pieces had no
    # limit. 200,000 frames (1.8 MB) cost 14 MB. RFC 9113, section 10.5,
    # tells an endpoint to limit such frames.
    test "empty DATA frames do not fill the memory of a held body" do
      {listener, port} = listen()
      {socket, promise} = open_body(listener, port)
      before = data_memory(socket, promise, 0, "")
      first = data_memory(socket, promise, 100_000, "")
      second = data_memory(socket, promise, 100_000, "")

      # The body has no byte.
      assert second < before + 1_000_000,
             "before: #{before} bytes; 100,000 frames: #{first} bytes; " <>
               "200,000 frames: #{second} bytes"
    end

    # The window of a stream (4 MiB) limits the bytes of a held body.
    # Before, a piece of one byte cost approximately 50 bytes of memory:
    # 4,190,000 frames (the window) cost 228 MB.
    test "DATA frames of one byte do not make a held body much larger than its bytes" do
      {listener, port} = listen()
      {socket, promise} = open_body(listener, port)
      before = data_memory(socket, promise, 0, "")
      first = data_memory(socket, promise, 100_000, "x")
      second = data_memory(socket, promise, 100_000, "x")

      # The body has 200,000 bytes. The process can keep them, but not 50
      # times their size.
      assert second < before + 4 * 200_000,
             "before: #{before} bytes; 100,000 bytes: #{first} bytes; " <>
               "200,000 bytes: #{second} bytes"
    end
  end

  # ---------------------------------------------------------------------------
  # BR-1: the pools of the origins
  # ---------------------------------------------------------------------------

  describe "the pools of the origins" do
    # A server sends 20 redirects. Each one goes to a new origin: a new host
    # of 127.0.0.0/8. The server keeps each connection open.
    defp hop(port, target) do
      ["", "hop", count, index] = String.split(target, "/")
      {count, index} = {String.to_integer(count), String.to_integer(index)}

      if count < 20 do
        next = "http://#{host(index + 1)}:#{port}/hop/#{count + 1}/#{index + 1}"
        "HTTP/1.1 302 Found\r\nlocation: #{next}\r\ncontent-length: 0\r\n\r\n"
      else
        "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"
      end
    end

    # Before, a server that the application fetches made one pool process,
    # one Registry key, and one idle connection for each origin of its
    # redirects, and nothing removed them. Now an idle connection closes
    # after the time of the setting `:pool_idle_timeout`, and then its
    # pool stops. The test uses a short time, and waits for the stops.
    test "BR-1: the pools keep a limited count of idle connections for all the origins" do
      set_env(:pool_idle_timeout, 50)
      fresh_pools()
      # 8 chains of redirects, each with 21 origins.
      port = Origins.start(8 * 21, &hop/2, @small_segments)
      binary_before = :erlang.memory(:binary)

      assert fetch_text("http://#{host(0)}:#{port}/hop/0/0") == "ok"
      after_one_fetch = length(pools())

      for chain <- 1..7 do
        start = chain * 21
        assert fetch_text("http://#{host(start)}:#{port}/hop/0/#{start}") == "ok"
      end

      for pool <- pools() do
        monitor = Process.monitor(pool)
        assert_receive {:DOWN, ^monitor, :process, ^pool, _reason}, 5_000
      end

      pools = pools()
      idle = idle_connections(pools)
      binary_growth = :erlang.memory(:binary) - binary_before

      assert length(idle) <= 100 and length(pools) <= 100,
             "8 fetches of a server with 20 redirects each left #{length(pools)} pools and " <>
               "#{length(idle)} idle connections (#{after_one_fetch} pools after one fetch). " <>
               "The binary memory grew by #{binary_growth} bytes. Nothing closes them."
    end

    # Before, a pool process stayed after its last connection closed: one
    # process and one Registry key for each origin, for the life of the
    # node. The test monitors the pool of each origin after its fetch: with
    # a short idle time, a pool can stop before the next fetch ends.
    test "BR-1: a pool with no connection and no request stops" do
      set_env(:pool_idle_timeout, 50)
      fresh_pools()

      port =
        Origins.start(20, fn _port, _target ->
          "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 2\r\n\r\nok"
        end)

      monitors =
        for index <- 0..19 do
          assert fetch_text("http://#{host(index)}:#{port}/") == "ok"
          origin = {Web.Dispatcher.HTTP.Pool, {:http, host(index), port}}

          # A pool that stopped already has no key.
          case Registry.lookup(Web.Dispatcher.HTTP.Registry, origin) do
            [{pool, _value}] -> {pool, Process.monitor(pool)}
            [] -> nil
          end
        end
        |> Enum.reject(&is_nil/1)

      for {pool, monitor} <- monitors do
        assert_receive {:DOWN, ^monitor, :process, ^pool, _reason},
                       1_000,
                       "#{length(monitors)} pools with no connection stay alive"
      end
    end

    # A server of HTTP/2 with prior knowledge: it answers the first request
    # of its connection, and keeps the connection open. It tells the test
    # the last GOAWAY frame of the client before the close.
    defp keep_open(listener, test) do
      socket = accept_h2(listener)
      read_until(socket, &match?({:headers, 1, _, _, true, _, _}, &1))
      write_frames(socket, [{:settings, []}, {:headers, 1, @ok, true, true, nil, nil}])
      send(test, {:closed, last_goaway(socket, nil)})
    end

    defp last_goaway(socket, goaway) do
      with {:ok, <<length::24, _rest::binary>> = header} <- recv(socket, 9, :infinity),
           {:ok, payload} <- if(length == 0, do: {:ok, ""}, else: recv(socket, length, 5_000)) do
        case Frame.decode(header <> payload, 16_777_215) do
          {:ok, {:goaway, _last, _code, _debug} = frame, ""} -> last_goaway(socket, frame)
          {:ok, _frame, ""} -> last_goaway(socket, goaway)
        end
      else
        {:error, :closed} -> goaway
      end
    end

    # Before, the shared HTTP/2 connection of an origin stayed while the
    # server kept it open: one process, one Registry key, and one socket
    # for each origin, for the life of the node. Now a connection with no
    # stream closes after the time of the setting `:pool_idle_timeout`: it
    # sends GOAWAY with NO_ERROR, and its process stops. The test monitors
    # the process of each origin after its fetch: with a short idle time,
    # a process can stop before the next fetch ends.
    test "BR-1: a shared HTTP/2 connection with no stream stops" do
      use_protocols([:http2])
      set_env(:pool_idle_timeout, 50)
      test = self()

      monitors =
        for _origin <- 1..20 do
          {listener, port} = listen()
          serve(fn -> keep_open(listener, test) end)
          assert await(fetch("http://localhost:#{port}/")).status == 200

          case Multiplex.lookup({:http, "localhost", port}) do
            nil -> nil
            pid -> {pid, Process.monitor(pid)}
          end
        end
        |> Enum.reject(&is_nil/1)

      for {pid, monitor} <- monitors do
        assert_receive {:DOWN, ^monitor, :process, ^pid, :normal},
                       1_000,
                       "#{length(monitors)} shared connections with no stream stay alive"
      end

      for _origin <- 1..20, do: assert_receive({:closed, {:goaway, 0, :no_error, ""}}, 1_000)
    end
  end

  # ---------------------------------------------------------------------------
  # BR-2: the buffer of a connection
  # ---------------------------------------------------------------------------

  describe "the buffer of a connection" do
    # Before, `Web.Dispatcher.HTTP.HTTP1.initiate/5` set the buffer of the
    # socket to the largest of `sndbuf`, `recbuf`, and `buffer`. On the
    # loopback interface the kernel gives a send buffer of approximately
    # 4 MB, and the inet driver kept a buffer of that size for each socket.
    test "BR-2: an idle HTTP/1.1 connection keeps a small buffer" do
      fresh_pools()

      port =
        Origins.start(8, fn _port, _target -> "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok" end)

      binary_before = :erlang.memory(:binary)

      for index <- 0..7, do: assert(fetch_text("http://#{host(index)}:#{port}/") == "ok")

      per_connection = div(:erlang.memory(:binary) - binary_before, 8)
      [conn | _idle] = idle_connections(pools())
      {:ok, options} = :inet.getopts(conn.socket, [:buffer, :recbuf, :sndbuf])

      assert options[:buffer] <= max(options[:recbuf], 65_536) and per_connection < 524_288,
             "The socket has #{inspect(options)}. Each idle connection adds " <>
               "#{per_connection} bytes of binary memory."
    end
  end
end
