Mix.Task.run("app.start")

defmodule Web.Benchmarks.HTTPConnections do
  @moduledoc false

  # Compares the connection of the HTTP client of the library
  # (`Web.Dispatcher.HTTP.Conn`) with Mint (`Mint.HTTP`), with no other
  # layer: no pool, no `fetch`, and no stream. One process owns the
  # socket, and the same code drives the two clients: the functions of the
  # two connections have the same form.
  #
  #   * The server is Bandit in the same virtual machine: its work is in
  #     each measurement, for the two clients.
  #   * HTTP/1.1 and HTTP/2, each with no TLS and with TLS.
  #   * The two clients tell the server the same windows of flow control: 4
  #     MiB for a stream and 16 MiB for the connection.
  #   * The two clients have the same options of the socket. The library
  #     gives its sockets `nodelay: true`, and Mint does not: the script
  #     gives Mint the option. The last lines show Mint with its default,
  #     for a response body with TLS: the option has a large effect there.
  #   * The clients run in turns: each round runs each client one time.
  #
  # Usage: mix run bench/http_connections.exs

  alias Web.Dispatcher.HTTP.Conn

  defmodule Server do
    @moduledoc false
    @behaviour Plug

    @chunk :binary.copy("x", 65_536)

    @impl true
    def init(options), do: options

    # A response body of 64 MiB, in pieces of 64 KiB.
    @impl true
    def call(%{request_path: "/large"} = conn, _options) do
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(1..1_024, conn, fn _index, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, @chunk)
        conn
      end)
    end

    # The server reads the request body, and answers with its size.
    def call(%{request_path: "/upload"} = conn, _options) do
      {size, conn} = read(conn, 0)
      Plug.Conn.send_resp(conn, 200, Integer.to_string(size))
    end

    def call(conn, _options) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"ok":true,"items":[1,2,3]}))
    end

    defp read(conn, size) do
      case Plug.Conn.read_body(conn, length: 1_048_576, read_length: 1_048_576) do
        {:ok, data, conn} -> {size + byte_size(data), conn}
        {:more, data, conn} -> read(conn, size + byte_size(data))
      end
    end
  end

  @rounds 9
  @small 500
  @batch 100
  @batches 20
  @body 67_108_864
  @piece :binary.copy("x", 65_536)

  # The name of a client, the module of its connection, its module of
  # HTTP/2, and its options of the socket.
  @clients [
    {"Mint", Mint.HTTP, Mint.HTTP2, [nodelay: true]},
    {"Library", Conn, Web.Dispatcher.HTTP.HTTP2, []}
  ]

  @mint_default [{"Mint, nodelay: false", Mint.HTTP, Mint.HTTP2, []}]

  def run do
    directory = Path.expand("test/support/ssl")
    ca = Path.join(directory, "test_ca.pem")

    common = [
      plug: Server,
      ip: {127, 0, 0, 1},
      port: 0,
      startup_log: false,
      http_options: [compress: false]
    ]

    tls = [
      scheme: :https,
      certfile: Path.join(directory, "test_server_cert.pem"),
      keyfile: Path.join(directory, "test_server_key.pem")
    ]

    {:ok, server} = Bandit.start_link(common)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {:ok, tls_server} = Bandit.start_link(common ++ tls)
    {:ok, {_ip, tls_port}} = ThousandIsland.listener_info(tls_server)

    for protocol <- [:http1, :http2],
        {scheme, host, port, transport} <- [
          {:http, "127.0.0.1", port, []},
          {:https, "localhost", tls_port, [cacertfile: ca]}
        ] do
      open = fn module, socket ->
        options = [protocols: [protocol], hostname: host, transport_opts: transport ++ socket]
        {:ok, conn} = module.connect(scheme, host, port, options)
        conn
      end

      IO.puts("== #{label(protocol)}, #{scheme}")
      measure(@clients, "small GET", "µs", &small(&1, &2, open))
      measure(@clients, "response body of 64 MiB", "MiB/s", &download(&1, &2, open))
      measure(@clients, "request body of 64 MiB", "MiB/s", &upload(&1, &2, open, protocol))

      if protocol == :http2 do
        measure(@clients, "#{@batch} requests at a time", "requests/s", &batch(&1, &2, open))
      end

      if scheme == :https do
        measure(@mint_default, "response body of 64 MiB", "MiB/s", &download(&1, &2, open))
      end
    end
  end

  defp label(:http1), do: "HTTP/1.1"
  defp label(:http2), do: "HTTP/2"

  # Runs `work` for each client in each round, and prints one line for
  # each client: the median of the rounds, and the smallest and the
  # largest value. `work` gets a function that opens a connection of the
  # client, and the module of HTTP/2, and returns one value. The first run
  # of each client is not in the result: the code is then loaded.
  defp measure(clients, title, unit, work) do
    run = fn {_name, module, http2, socket} -> work.({module, socket}, http2) end
    Enum.each(clients, run)

    samples =
      for _round <- 1..@rounds,
          {name, _module, _http2, _socket} = client <- clients,
          reduce: %{} do
        acc ->
          value = run.(client)
          Map.update(acc, name, [value], &[value | &1])
      end

    for {name, _module, _http2, _socket} <- clients do
      values = samples[name]
      text = "#{median(values)} #{unit} (#{Enum.min(values)} to #{Enum.max(values)})"
      IO.puts(String.pad_trailing("  #{title}, #{name}", 50) <> text)
    end
  end

  defp median(values), do: values |> Enum.sort() |> Enum.at(div(length(values), 2))

  # One request at a time on one connection: the time of each request.
  defp small({module, socket}, _http2, open) do
    conn = open.(module, socket)

    {times, conn} =
      Enum.map_reduce(1..@small, conn, fn _index, conn ->
        start = System.monotonic_time(:microsecond)
        {:ok, conn, ref} = module.request(conn, "GET", "/small", [], nil)
        {conn, _size} = responses(module, conn, [ref], 0)
        {System.monotonic_time(:microsecond) - start, conn}
      end)

    {:ok, _conn} = module.close(conn)
    median(times)
  end

  defp download({module, socket}, _http2, open) do
    conn = open.(module, socket)
    start = System.monotonic_time(:microsecond)
    {:ok, conn, ref} = module.request(conn, "GET", "/large", [], nil)
    {conn, @body} = responses(module, conn, [ref], 0)
    time = System.monotonic_time(:microsecond) - start
    {:ok, _conn} = module.close(conn)
    rate(time)
  end

  defp upload({module, socket}, http2, open, protocol) do
    conn = open.(module, socket)
    headers = [{"content-length", Integer.to_string(@body)}]
    start = System.monotonic_time(:microsecond)
    {:ok, conn, ref} = module.request(conn, "POST", "/upload", headers, :stream)

    conn =
      Enum.reduce(1..div(@body, byte_size(@piece)), conn, fn _index, conn ->
        send_piece(protocol, module, http2, conn, ref, @piece)
      end)

    {:ok, conn} = module.stream_request_body(conn, ref, :eof)
    {conn, 8} = responses(module, conn, [ref], 0)
    time = System.monotonic_time(:microsecond) - start
    {:ok, _conn} = module.close(conn)
    rate(time)
  end

  defp send_piece(:http1, module, _http2, conn, ref, piece) do
    {:ok, conn} = module.stream_request_body(conn, ref, piece)
    conn
  end

  # HTTP/2: a piece goes when the windows of flow control permit it. With
  # no window, the client waits for a WINDOW_UPDATE frame of the server.
  defp send_piece(:http2, _module, _http2, conn, _ref, ""), do: conn

  defp send_piece(:http2, module, http2, conn, ref, piece) do
    window = min(http2.get_window_size(conn, :connection), window(http2, conn, ref))

    if window == 0 do
      {:ok, conn, _events} = module.stream(conn, next_message())
      send_piece(:http2, module, http2, conn, ref, piece)
    else
      {part, rest} = :erlang.split_binary(piece, min(window, byte_size(piece)))
      {:ok, conn} = module.stream_request_body(conn, ref, part)
      send_piece(:http2, module, http2, conn, ref, rest)
    end
  end

  defp window(http2, conn, ref), do: http2.get_window_size(conn, {:request, ref})

  # Many requests at the same time on one connection of HTTP/2.
  defp batch({module, socket}, _http2, open) do
    conn = open.(module, socket)
    # The settings of the server come first.
    {:ok, conn, ref} = module.request(conn, "GET", "/small", [], nil)
    {conn, _size} = responses(module, conn, [ref], 0)
    start = System.monotonic_time(:microsecond)

    conn =
      Enum.reduce(1..@batches, conn, fn _index, conn ->
        {refs, conn} =
          Enum.map_reduce(1..@batch, conn, fn _index, conn ->
            {:ok, conn, ref} = module.request(conn, "GET", "/small", [], nil)
            {ref, conn}
          end)

        {conn, _size} = responses(module, conn, refs, 0)
        conn
      end)

    time = System.monotonic_time(:microsecond) - start
    {:ok, _conn} = module.close(conn)
    round(@batch * @batches / (time / 1_000_000))
  end

  defp rate(time), do: round(@body / 1_048_576 / (time / 1_000_000))

  # Waits for the end of each request. Returns the connection and the
  # number of the bytes of the bodies.
  defp responses(_module, conn, [], size), do: {conn, size}

  defp responses(module, conn, refs, size) do
    {:ok, conn, events} = module.stream(conn, next_message())

    {refs, size} =
      Enum.reduce(events, {refs, size}, fn
        {:data, _ref, data}, {refs, size} -> {refs, size + byte_size(data)}
        {:done, ref}, {refs, size} -> {List.delete(refs, ref), size}
        _event, acc -> acc
      end)

    responses(module, conn, refs, size)
  end

  defp next_message do
    receive do
      message -> message
    end
  end
end

Web.Benchmarks.HTTPConnections.run()
