defmodule Web.TestWebSocketServer do
  @moduledoc false

  # Two WebSocket servers for the tests of `Web.WebSocket` and
  # `Web.WebSocketStream`:
  #
  #   * `start/1` - a scripted server on `gen_tcp` (or `:ssl`). It does
  #     nothing alone: the test gets each request, and sends each byte of
  #     the response and of the frames. Each frame of the client goes to
  #     the test as a message. Thus a test can send each error of the
  #     protocol.
  #   * `start_bandit/1` - Bandit with `WebSock`: a real server with
  #     `permessage-deflate`. See `Web.TestWebSocketServer.Echo`.
  #
  # The messages of the scripted server to its owner (the process that
  # started it):
  #
  #   * `{:web_socket_request, conn, head}` - a new connection, with the
  #     head of the request (the request line and the header fields). After
  #     `respond/2`, the same message comes for the next request on the
  #     connection;
  #   * `{:client_frame, conn, frame}` - a frame of the client, as a map
  #     with `:fin`, `:rsv`, `:opcode`, `:masked`, `:key`, and `:payload`
  #     (with no mask);
  #   * `{:client_closed, conn}` - the client closed the connection;
  #   * `{:web_socket_alpn, conn, result}` - for TLS, before the request:
  #     the result of `:ssl.negotiated_protocol/1`;
  #   * `{:web_socket_tls_error, conn, reason}` - the TLS handshake failed;
  #   * `{:web_socket_accept, port}` - with the option `accepts: true`, a new
  #     connection, before its request: `port` is the port of the client.
  #     The server accepts the connections in their sequence, thus these
  #     messages come in the sequence of the connects.

  import Bitwise

  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Handshake
  alias Web.Test.BanditServer

  # Bad ports of the Fetch Standard that a test can listen on: the ports
  # from 1024.
  @bad_ports [6000, 6566, 6665, 6666, 6667, 6668, 6669, 6679, 6697, 10_080] ++
               [1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061]

  @doc """
  Starts a scripted server on 127.0.0.1, linked to the caller. The option
  `:tls` gives the `:ssl` options of a TLS server. With `accepts: true`,
  the owner gets `{:web_socket_accept, port}` for each new connection.
  """
  @spec start(keyword()) :: %{pid: pid(), port: :inet.port_number(), url: String.t()}
  def start(options \\ []) do
    owner = self()
    tls = Keyword.get(options, :tls)
    accepts? = Keyword.get(options, :accepts, false)
    listen = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}, backlog: 64]
    {:ok, listener} = :gen_tcp.listen(0, listen)
    {:ok, port} = :inet.port(listener)
    pid = spawn_link(fn -> accept(listener, owner, tls, accepts?) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    scheme = if tls, do: "wss", else: "ws"
    %{pid: pid, port: port, url: "#{scheme}://127.0.0.1:#{port}"}
  end

  defp accept(listener, owner, tls, accepts?) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        if accepts?, do: send(owner, {:web_socket_accept, peer_port(socket)})
        handler = spawn(fn -> serve(owner, tls) end)
        :ok = :gen_tcp.controlling_process(socket, handler)
        send(handler, {:socket, socket})
        accept(listener, owner, tls, accepts?)

      {:error, _closed} ->
        :ok
    end
  end

  # The port of the client, or `nil` when the client closed the
  # connection already.
  defp peer_port(socket) do
    case :inet.peername(socket) do
      {:ok, {_address, port}} -> port
      {:error, _reason} -> nil
    end
  end

  defp serve(owner, tls) do
    socket =
      receive do
        {:socket, socket} -> socket
      end

    conn = %{pid: self()}

    case tls_handshake(socket, tls) do
      {:ok, socket} -> serve(owner, conn, socket, tls)
      {:error, reason} -> send(owner, {:web_socket_tls_error, conn, reason})
    end
  end

  defp tls_handshake(socket, nil), do: {:ok, socket}
  defp tls_handshake(socket, tls), do: :ssl.handshake(socket, tls, 5_000)

  defp serve(owner, conn, socket, tls) do
    if tls, do: send(owner, {:web_socket_alpn, conn, :ssl.negotiated_protocol(socket)})

    case read_head(socket, "") do
      {:ok, head, rest} ->
        send(owner, {:web_socket_request, conn, head})
        owner_ref = Process.monitor(owner)
        setopts(socket, active: :once)

        loop(%{
          socket: socket,
          owner: owner,
          conn: conn,
          buffer: rest,
          owner_ref: owner_ref,
          head?: false
        })

      # The client closed the connection before the end of its request: for
      # example, the test stopped during the connect.
      :closed ->
        send(owner, {:client_closed, conn})
    end
  end

  defp read_head(socket, buffer) do
    with [_partial] <- :binary.split(buffer, "\r\n\r\n"),
         {:ok, data} <- recv(socket) do
      read_head(socket, buffer <> data)
    else
      [head, rest] -> {:ok, head, rest}
      {:error, _closed} -> :closed
    end
  end

  defp loop(state) do
    receive do
      {:send, data} ->
        _result = transport_send(state.socket, data)
        loop(state)

      # A response that is not 101: the next bytes of the client are a new
      # request.
      {:respond, data} ->
        state = %{state | head?: true}
        _result = transport_send(state.socket, data)
        loop(state)

      {:send_last, data} ->
        _result = transport_send(state.socket, data)
        :ok = :gen_tcp.shutdown(state.socket, :write)
        loop(state)

      :close ->
        close(state.socket)

      {:DOWN, ref, :process, _pid, _reason} when ref == state.owner_ref ->
        close(state.socket)

      {kind, _socket, data} when kind in [:tcp, :ssl] ->
        state = client_bytes(%{state | buffer: state.buffer <> data})
        setopts(state.socket, active: :once)
        loop(state)

      {kind, _socket} when kind in [:tcp_closed, :ssl_closed] ->
        send(state.owner, {:client_closed, state.conn})
    end
  end

  # The head of a request after `respond/2`, then the frames.
  defp client_bytes(%{head?: true} = state) do
    case :binary.split(state.buffer, "\r\n\r\n") do
      [head, rest] ->
        send(state.owner, {:web_socket_request, state.conn, head})
        client_bytes(%{state | head?: false, buffer: rest})

      [_partial] ->
        state
    end
  end

  defp client_bytes(state), do: %{state | buffer: client_frames(state, state.buffer)}

  # The frames of the client: each one goes to the owner.
  defp client_frames(state, buffer) do
    case client_frame(buffer) do
      {:ok, frame, rest} ->
        send(state.owner, {:client_frame, state.conn, frame})
        client_frames(state, rest)

      :more ->
        buffer
    end
  end

  defp client_frame(<<first, masked::1, size::7, rest::binary>>) do
    {size, rest} =
      case size do
        126 -> with <<size::16, rest::binary>> <- rest, do: {size, rest}
        127 -> with <<size::64, rest::binary>> <- rest, do: {size, rest}
        size -> {size, rest}
      end

    key_size = masked * 4

    case rest do
      <<key::binary-size(^key_size), payload::binary-size(^size), rest::binary>> ->
        payload = if masked == 1, do: Frame.mask(payload, key), else: payload

        frame = %{
          fin: (first &&& 0x80) != 0,
          rsv: first >>> 4 &&& 7,
          opcode: first &&& 0x0F,
          masked: masked == 1,
          key: key,
          payload: payload
        }

        {:ok, frame, rest}

      _short ->
        :more
    end
  end

  defp client_frame(_buffer), do: :more

  defp recv(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.recv(socket, 0, 5_000)

  defp recv(socket), do: :gen_tcp.recv(socket, 0, 5_000)

  defp setopts(socket, options) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.setopts(socket, options)

  defp setopts(socket, options), do: :inet.setopts(socket, options)

  defp transport_send(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.send(socket, data)

  defp transport_send(socket, data), do: :gen_tcp.send(socket, data)

  defp close(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.close(socket)

  defp close(socket), do: :gen_tcp.close(socket)

  # ---------------------------------------------------------------------------
  # The functions of a test
  # ---------------------------------------------------------------------------

  @doc """
  A listener on 127.0.0.1, on a free port of the bad ports of the Fetch
  Standard, and its port. The listener does not accept: a test sees a
  connect with `:gen_tcp.accept(listener, 0)`.
  """
  @spec bad_port_listener() :: {:gen_tcp.socket(), :inet.port_number()}
  def bad_port_listener do
    Enum.find_value(@bad_ports, fn port ->
      options = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]

      case :gen_tcp.listen(port, options) do
        {:ok, listener} -> {listener, port}
        {:error, _in_use} -> nil
      end
    end)
  end

  @doc "Sends bytes to the client."
  @spec send_bytes(%{pid: pid()}, iodata()) :: :ok
  def send_bytes(%{pid: pid}, data) do
    send(pid, {:send, data})
    :ok
  end

  @doc """
  Sends a response that is not the status 101, for example a 401. The
  next bytes of the client are a new request on the same connection: its
  head comes as `{:web_socket_request, conn, head}`.
  """
  @spec respond(%{pid: pid()}, iodata()) :: :ok
  def respond(%{pid: pid}, data) do
    send(pid, {:respond, data})
    :ok
  end

  @doc """
  Sends the last bytes of the server, and closes its side of the TCP
  connection. The server reads the frames of the client after it.
  """
  @spec send_last(%{pid: pid()}, iodata()) :: :ok
  def send_last(%{pid: pid}, data) do
    send(pid, {:send_last, data})
    :ok
  end

  @doc "Closes the connection."
  @spec close_conn(%{pid: pid()}) :: :ok
  def close_conn(%{pid: pid}) do
    send(pid, :close)
    :ok
  end

  @doc "The value of a header field of the request head, or `nil`."
  @spec header(String.t(), String.t()) :: String.t() | nil
  def header(head, name) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(&field_value(&1, name))
  end

  defp field_value(line, name) do
    case :binary.split(line, ":") do
      [field, value] -> if String.downcase(field) == name, do: String.trim(value)
      _line -> nil
    end
  end

  @doc """
  A response of the handshake for the request head: the status 101, the
  correct `Sec-WebSocket-Accept`, and the extra header fields.
  """
  @spec response(String.t(), [{String.t(), String.t()}]) :: iodata()
  def response(head, extra \\ []) do
    accept = Handshake.accept(header(head, "sec-websocket-key"))

    fields =
      [{"Upgrade", "websocket"}, {"Connection", "Upgrade"}, {"Sec-WebSocket-Accept", accept}] ++
        extra

    [
      "HTTP/1.1 101 Switching Protocols\r\n",
      for({n, v} <- fields, do: [n, ": ", v, "\r\n"]),
      "\r\n"
    ]
  end

  @doc """
  A frame of the server. The options: `:fin` (the default is `true`),
  `:rsv` (the bits RSV1 to RSV3 as an integer from 0 to 7), `:mask` (a
  key: a masked frame, not valid from a server), and `:length` (`:long`
  gives the 64-bit form for each length).
  """
  @spec frame(0..15, binary(), keyword()) :: binary()
  def frame(opcode, payload, options \\ []) do
    fin = if Keyword.get(options, :fin, true), do: 0x80, else: 0
    rsv = Keyword.get(options, :rsv, 0) <<< 4
    key = Keyword.get(options, :mask)
    mask_bit = if key, do: 0x80, else: 0
    payload_bytes = if key, do: Frame.mask(payload, key), else: payload
    size = byte_size(payload)

    length =
      cond do
        Keyword.get(options, :length) == :long -> <<mask_bit ||| 127, size::64>>
        size <= 125 -> <<mask_bit ||| size>>
        size <= 0xFFFF -> <<mask_bit ||| 126, size::16>>
        true -> <<mask_bit ||| 127, size::64>>
      end

    IO.iodata_to_binary([fin ||| rsv ||| opcode, length, key || "", payload_bytes])
  end

  @doc "The payload of a message with `permessage-deflate`, with no last four bytes."
  @spec deflate(binary(), integer()) :: binary()
  def deflate(data, bits \\ 15) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :default, :deflated, -bits, 8, :default)
    output = IO.iodata_to_binary(:zlib.deflate(z, data, :sync))
    :zlib.close(z)
    binary_part(output, 0, byte_size(output) - 4)
  end

  @doc """
  The payload of a compressed message of `parts` × 16 MiB of zero bytes,
  with no last four bytes: approximately 16 KiB for each 16 MiB. The
  history of each part after the first is zero bytes, thus the same
  DEFLATE blocks give each part.
  """
  @spec deflate_zeros(pos_integer()) :: binary()
  def deflate_zeros(parts) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :best_compression, :deflated, -15, 9, :default)
    zeros = :binary.copy(<<0>>, 16 * 1_048_576)
    first = IO.iodata_to_binary(:zlib.deflate(z, zeros, :sync))
    next = IO.iodata_to_binary(:zlib.deflate(z, zeros, :sync))
    :zlib.close(z)
    output = IO.iodata_to_binary([first | List.duplicate(next, parts - 1)])
    binary_part(output, 0, byte_size(output) - 4)
  end

  # ---------------------------------------------------------------------------
  # Bandit
  # ---------------------------------------------------------------------------

  @doc """
  Starts Bandit with `Web.TestWebSocketServer.Echo`, linked to the caller.
  The options: `:compress` (the default is `true`), `:protocol` (the
  subprotocol that the server selects), and `:tls` (the options of a TLS
  server).
  """
  @spec start_bandit(keyword()) :: %{pid: pid(), port: :inet.port_number(), url: String.t()}
  def start_bandit(options \\ []) do
    tls = Keyword.get(options, :tls)

    scheme =
      if tls, do: [scheme: :https, thousand_island_options: [transport_options: tls]], else: []

    {:ok, pid} =
      BanditServer.start_link(
        [
          plug: {Web.TestWebSocketServer.Plug, options},
          ip: {127, 0, 0, 1},
          port: 0,
          startup_log: false,
          websocket_options: [max_inflate_ratio: 1_000, log_protocol_errors: false]
        ] ++ scheme
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    %{pid: pid, port: port, url: "#{if tls, do: "wss", else: "ws"}://127.0.0.1:#{port}"}
  end
end

defmodule Web.TestWebSocketServer.Plug do
  @moduledoc false

  # Upgrades each request to the WebSocket of `Web.TestWebSocketServer.Echo`.

  import Plug.Conn

  def init(options), do: options

  def call(conn, options) do
    conn =
      case Keyword.get(options, :protocol) do
        nil -> conn
        protocol -> put_resp_header(conn, "sec-websocket-protocol", protocol)
      end

    compress = Keyword.get(options, :compress, true)

    upgrade_adapter(
      conn,
      :websocket,
      {Web.TestWebSocketServer.Echo, options, [compress: compress]}
    )
  end
end

defmodule Web.TestWebSocketServer.Echo do
  @moduledoc false

  # A WebSock handler: it sends each message back. The text messages
  # are commands:
  #
  #   * `"close CODE REASON"` - the server closes with the code and the
  #     reason;
  #   * `"close"` - the server closes with no code;
  #   * `"ping"` - the server sends a ping, and then `"pinged"`;
  #   * `"many N"` - the server sends the messages `"1"` to `"N"`.

  @behaviour WebSock

  @impl true
  def init(options), do: {:ok, options}

  @impl true
  def handle_in({"close", [opcode: :text]}, state), do: {:stop, :normal, state}

  def handle_in({"close " <> rest, [opcode: :text]}, state) do
    [code, reason] = String.split(rest, " ", parts: 2)
    {:stop, :normal, {String.to_integer(code), reason}, state}
  end

  def handle_in({"ping", [opcode: :text]}, state),
    do: {:push, [{:ping, "x"}, {:text, "pinged"}], state}

  def handle_in({"many " <> count, [opcode: :text]}, state) do
    messages = for n <- 1..String.to_integer(count), do: {:text, Integer.to_string(n)}
    {:push, messages, state}
  end

  def handle_in({data, [opcode: opcode]}, state), do: {:push, {opcode, data}, state}

  @impl true
  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def terminate(_reason, _state), do: :ok
end
