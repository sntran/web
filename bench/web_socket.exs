# Measures the round trip of a `Web.WebSocket` message: the client sends a
# message, and the server sends it back. A small text message has 16 bytes,
# and a large binary message has 1 MiB. Each row does 3000 round trips of a
# small message and 40 round trips of a large message, after a warm-up.
#
#     mix run bench/web_socket.exs
#
# The rows of HTTP/1.1 use a WebSocket server of Bandit on this machine,
# with no TLS and with TLS. With Node.js on the machine, three more rows use
# the HTTP/2 server of Node.js in `test/support/nghttp2/server.js`: a
# WebSocket of HTTP/1.1 with TLS, and a tunnel of the extended CONNECT
# (RFC 8441) on a shared HTTP/2 connection, with no TLS (h2c) and with TLS
# (ALPN h2). A row with a client of raw `:gen_tcp` shows the time of the
# server of Bandit with no TLS. No message is compressed. The script uses
# no proxy.

defmodule Bench.WebSocket.Echo do
  # A WebSock handler of Bandit: it sends each message back.
  @behaviour WebSock

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_in({data, [opcode: opcode]}, state), do: {:push, {opcode, data}, state}

  @impl true
  def handle_info(_message, state), do: {:ok, state}
end

defmodule Bench.WebSocket.Plug do
  def init(options), do: options

  def call(conn, _options),
    do:
      Plug.Conn.upgrade_adapter(conn, :websocket, {Bench.WebSocket.Echo, nil, [compress: false]})
end

defmodule Bench.WebSocket do
  @ssl Path.expand("../test/support/ssl", __DIR__)
  @small :binary.copy("s", 16)

  def start_bandit(tls?) do
    tls = [
      certfile: Path.join(@ssl, "test_server_cert.pem"),
      keyfile: Path.join(@ssl, "test_server_key.pem")
    ]

    scheme =
      if tls?, do: [scheme: :https, thousand_island_options: [transport_options: tls]], else: []

    {:ok, pid} =
      Bandit.start_link(
        [plug: Bench.WebSocket.Plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false] ++ scheme
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    port
  end

  # The server of Node.js writes "ports <no TLS> <TLS>" when it listens.
  def start_node do
    case System.find_executable("node") do
      nil ->
        nil

      node ->
        server = Path.expand("../test/support/nghttp2/server.js", __DIR__)

        port =
          Port.open({:spawn_executable, node}, [:binary, line: 1024, args: [server, "--connect"]])

        receive do
          {^port, {:data, {:eol, "ports " <> ports}}} ->
            ports |> String.split() |> Enum.map(&String.to_integer/1) |> List.to_tuple()
        after
          30_000 -> raise "the server of Node.js did not start"
        end
    end
  end

  # The setting `:http_protocols` applies to the connections that the
  # dispatcher of HTTP starts: the script starts the dispatcher again.
  def protocols(protocols) do
    Application.put_env(:web, :http_protocols, protocols)
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  def header do
    IO.puts("| Connection | Small: median | Small: p90 | 1 MiB: median | 1 MiB: p90 |")
    IO.puts("| --- | --- | --- | --- | --- |")
  end

  def row(label, url) do
    socket = open(url)
    large = Web.Uint8Array.from(:crypto.strong_rand_bytes(1_048_576))
    _warm_up = round_trips(socket, @small, 300)
    {small_median, small_p90} = stats(round_trips(socket, @small, 3000))
    _warm_up = round_trips(socket, large, 3)
    {large_median, large_p90} = stats(round_trips(socket, large, 40))
    Web.WebSocket.close(socket)

    receive do
      {"close", _event} -> :ok
    after
      10_000 -> raise "no close"
    end

    IO.puts(
      "| #{label} | #{small_median} µs | #{small_p90} µs | " <>
        "#{ms(large_median)} ms | #{ms(large_p90)} ms |"
    )
  end

  defp open(url) do
    me = self()
    socket = Web.WebSocket.new(url)
    Web.WebSocket.binary_type(socket, "arraybuffer")

    for type <- ["open", "message", "close"] do
      Web.WebSocket.add_event_listener(socket, type, fn event -> send(me, {type, event}) end)
    end

    receive do
      {"open", _event} -> socket
      {"close", event} -> raise "no connection to #{url}: #{event.code}"
    after
      10_000 -> raise "no open event"
    end
  end

  defp round_trips(socket, data, count) do
    for _index <- 1..count do
      start = System.monotonic_time(:microsecond)
      :ok = Web.WebSocket.send(socket, data)

      receive do
        {"message", _event} -> System.monotonic_time(:microsecond) - start
        {"close", event} -> raise "the connection closed: #{event.code}"
      after
        30_000 -> raise "no echo"
      end
    end
  end

  defp stats(times) do
    sorted = Enum.sort(times)
    count = length(sorted)
    {Enum.at(sorted, div(count, 2)), Enum.at(sorted, div(count * 9, 10))}
  end

  defp ms(microseconds), do: :erlang.float_to_binary(microseconds / 1000, decimals: 2)

  def ca_file, do: Path.join(@ssl, "test_ca.pem")

  # A client with raw `:gen_tcp` in this process, for the small message
  # only: the opening handshake, and one masked frame for each round trip.
  # It shows the time of the server and of the system.
  def raw_row(label, port) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, nodelay: true])

    key = Base.encode64(:crypto.strong_rand_bytes(16))

    :ok =
      :gen_tcp.send(socket, [
        "GET / HTTP/1.1\r\nhost: 127.0.0.1:#{port}\r\nupgrade: websocket\r\n",
        "connection: Upgrade\r\nsec-websocket-key: #{key}\r\n",
        "sec-websocket-version: 13\r\n\r\n"
      ])

    {:ok, "HTTP/1.1 101" <> _rest} = :gen_tcp.recv(socket, 0, 5_000)
    mask = :crypto.strong_rand_bytes(4)
    frame = [<<1::1, 0::3, 1::4, 1::1, 16::7>>, mask, :crypto.exor(@small, :binary.copy(mask, 4))]

    times =
      for _index <- 1..3300 do
        start = System.monotonic_time(:microsecond)
        :ok = :gen_tcp.send(socket, frame)
        {:ok, <<_header::16, _payload::binary-16>>} = :gen_tcp.recv(socket, 18, 5_000)
        System.monotonic_time(:microsecond) - start
      end

    :gen_tcp.close(socket)
    {median, p90} = times |> Enum.drop(300) |> stats()
    IO.puts("| #{label} | #{median} µs | #{p90} µs | — | — |")
  end
end

Application.put_env(:web, :tls_options, cacertfile: Bench.WebSocket.ca_file())
Application.put_env(:web, :proxy, nil)

plain = Bench.WebSocket.start_bandit(false)
secure = Bench.WebSocket.start_bandit(true)
node = Bench.WebSocket.start_node()

Bench.WebSocket.protocols([:http1])
Bench.WebSocket.header()
Bench.WebSocket.row("HTTP/1.1, Bandit", "ws://127.0.0.1:#{plain}/")
Bench.WebSocket.raw_row("HTTP/1.1, Bandit, raw `:gen_tcp` client", plain)
Bench.WebSocket.row("HTTP/1.1 and TLS, Bandit", "wss://localhost:#{secure}/")

case node do
  nil ->
    IO.puts("\nNode.js is not on this machine: the rows of HTTP/2 do not run.")

  {node_plain, node_secure} ->
    Bench.WebSocket.row("HTTP/1.1 and TLS, Node.js", "wss://localhost:#{node_secure}/ws/echo")
    Bench.WebSocket.protocols([:http2])
    Bench.WebSocket.row("HTTP/2 tunnel (h2c), Node.js", "ws://127.0.0.1:#{node_plain}/ws/echo")

    Bench.WebSocket.row(
      "HTTP/2 tunnel and TLS, Node.js",
      "wss://localhost:#{node_secure}/ws/echo"
    )
end
