defmodule Web.Test.QuickJS.Server.WebSocketClient do
  @moduledoc false

  # A small WebSocket client for the tests of the WebSocket ports of the
  # server of WPT (`Web.Test.QuickJS.Server.WebSocket`). It is not the
  # client of the library: the tests of the server control each byte. The
  # client reads its socket only when a test asks for bytes.
  #
  # Each frame of the client has a mask. A message with the bit RSV1 is
  # compressed with the extension `permessage-deflate`: `inflate/2` and
  # `deflate/2` keep one window for the connection.

  alias Web.Test.QuickJS.Server.Certificate

  defstruct [:transport, :socket, buffer: "", inflater: nil, deflater: nil]

  @timeout 15_000

  @doc """
  Connects to the port `kind` (`:ws` or `:wss`) of the server. For `:wss`,
  the client checks the certificate for `host`.
  """
  def connect(server, kind \\ :ws, host \\ "web-platform.test") do
    [port | _rest] = server.ports[Atom.to_string(kind)]
    options = [:binary, active: false]

    case kind do
      :ws ->
        {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, options)
        %__MODULE__{transport: :gen_tcp, socket: socket}

      :wss ->
        {:ok, socket} = :ssl.connect({127, 0, 0, 1}, port, options ++ tls(host), @timeout)
        %__MODULE__{transport: :ssl, socket: socket}
    end
  end

  @doc "The options of `:ssl` that check the certificate of the server for `host`."
  def tls(host) do
    [
      verify: :verify_peer,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ] ++ Certificate.tls_options()
  end

  @doc "A random value of `Sec-WebSocket-Key`."
  def key, do: Base.encode64(:crypto.strong_rand_bytes(16))

  @doc """
  The headers of an opening handshake for the port of the client, with the
  headers of `extra` after them. A header of `extra` with the value `nil`
  is not in the request.
  """
  def headers(server, extra \\ [], kind \\ :ws) do
    [port | _rest] = server.ports[Atom.to_string(kind)]

    defaults = [
      {"Host", "web-platform.test:#{port}"},
      {"Upgrade", "websocket"},
      {"Connection", "Upgrade"},
      {"Sec-WebSocket-Key", key()},
      {"Sec-WebSocket-Version", "13"}
    ]

    names = for {name, _value} <- extra, do: String.downcase(name)

    kept = Enum.reject(defaults, fn {name, _value} -> String.downcase(name) in names end)
    for {name, value} <- kept ++ extra, value != nil, do: {name, value}
  end

  @doc """
  Sends a request: the request line `line` (for example
  `"GET /echo HTTP/1.1"`) and the headers.
  """
  def request(client, line, headers) do
    send_raw(client, [
      line,
      "\r\n",
      Enum.map(headers, fn {n, v} -> [n, ": ", v, "\r\n"] end),
      "\r\n"
    ])
  end

  @doc """
  Connects, sends the opening handshake for `path` with the headers of
  `extra`, and reads the head of the response. Returns
  `{response, client}`: see `read_head/1`.
  """
  def open(server, path, extra \\ [], kind \\ :ws) do
    client = connect(server, kind)
    headers = headers(server, extra, kind)
    client = request(client, "GET #{path} HTTP/1.1", headers)
    {response, client} = read_head(client)

    key =
      Enum.find_value(headers, fn {name, value} ->
        if String.downcase(name) == "sec-websocket-key", do: value
      end)

    {Map.put(response, :key, key), client}
  end

  @doc "Writes bytes with no frame."
  def send_raw(%__MODULE__{transport: transport, socket: socket} = client, bytes) do
    :ok = transport.send(socket, bytes)
    client
  end

  @doc """
  Reads the head of a response: `%{status_line: line, status: code,
  headers: [{name, value}]}`, with the names in lower case.
  """
  def read_head(client) do
    {head, client} = read_until(client, "\r\n\r\n")
    [status_line | lines] = String.split(head, "\r\n")

    status =
      case String.split(status_line, " ", parts: 3) do
        [_version, code | _message] -> String.to_integer(code)
      end

    headers =
      for line <- lines do
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end

    {%{status_line: status_line, status: status, headers: headers}, client}
  end

  @doc "The value of the header `name` (in lower case) of a response, or `nil`."
  def header(%{headers: headers}, name) do
    case List.keyfind(headers, name, 0) do
      {_name, value} -> value
      nil -> nil
    end
  end

  defp read_until(client, delimiter) do
    case :binary.match(client.buffer, delimiter) do
      {at, size} ->
        <<head::binary-size(^at), _delimiter::binary-size(^size), rest::binary>> = client.buffer
        {head, %{client | buffer: rest}}

      :nomatch ->
        {:ok, bytes} = client.transport.recv(client.socket, 0, @timeout)
        read_until(%{client | buffer: client.buffer <> bytes}, delimiter)
    end
  end

  @doc """
  Reads `length` bytes: `{bytes, client}`. With fewer bytes before the end
  of the connection, `{:closed, bytes}`.
  """
  def read(client, length) do
    case client.buffer do
      <<bytes::binary-size(^length), rest::binary>> ->
        {bytes, %{client | buffer: rest}}

      buffer ->
        case client.transport.recv(client.socket, 0, @timeout) do
          {:ok, bytes} -> read(%{client | buffer: buffer <> bytes}, length)
          {:error, reason} when reason in [:closed, :econnreset] -> {:closed, buffer}
        end
    end
  end

  @doc "Reads until the server closes the connection: all the bytes."
  def read_all(client) do
    case client.transport.recv(client.socket, 0, @timeout) do
      {:ok, bytes} -> read_all(%{client | buffer: client.buffer <> bytes})
      {:error, reason} when reason in [:closed, :econnreset] -> client.buffer
    end
  end

  @doc """
  Sends a frame with a mask. The options: `:fin` (1), `:rsv1` (0), `:rsv`
  (the three bits RSV1, RSV2, and RSV3 as one number, 0), `:mask` (true),
  and `:length` (the form of the length: `:short`, `:medium` with 16
  bits, or `:long` with 64 bits; the default is the shortest form).
  """
  def send_frame(client, opcode, payload, options \\ []) do
    fin = Keyword.get(options, :fin, 1)
    rsv = Keyword.get(options, :rsv, Keyword.get(options, :rsv1, 0) * 4)
    mask? = Keyword.get(options, :mask, true)
    length = byte_size(payload)

    form =
      Keyword.get_lazy(options, :length, fn ->
        cond do
          length <= 125 -> :short
          length < 65_536 -> :medium
          true -> :long
        end
      end)

    mask_bit = if mask?, do: 1, else: 0

    length_bytes =
      case form do
        :short -> <<mask_bit::1, length::7>>
        :medium -> <<mask_bit::1, 126::7, length::16>>
        :long -> <<mask_bit::1, 127::7, length::64>>
      end

    body =
      if mask? do
        key = :crypto.strong_rand_bytes(4)
        [key, mask(payload, key)]
      else
        payload
      end

    send_raw(client, [<<fin::1, rsv::3, opcode::4>>, length_bytes, body])
  end

  @doc "Sends a text message in one frame."
  def send_text(client, text), do: send_frame(client, 0x1, text)

  @doc "Sends a binary message in one frame."
  def send_binary(client, bytes), do: send_frame(client, 0x2, bytes)

  @doc "Sends a close frame: with no body for the code `nil`."
  def send_close(client, code \\ nil, reason \\ "")
  def send_close(client, nil, _reason), do: send_frame(client, 0x8, "")
  def send_close(client, code, reason), do: send_frame(client, 0x8, <<code::16, reason::binary>>)

  @doc """
  Sends a message compressed with `permessage-deflate`: the bit RSV1 is
  set, and the payload has no `00 00 FF FF` at its end.
  """
  def send_compressed(client, opcode, payload) do
    deflater =
      client.deflater ||
        tap(:zlib.open(), &:zlib.deflateInit(&1, :default, :deflated, -15, 8, :default))

    compressed = IO.iodata_to_binary(:zlib.deflate(deflater, payload, :sync))
    compressed = binary_part(compressed, 0, byte_size(compressed) - 4)
    client = %{client | deflater: deflater}
    send_frame(client, opcode, compressed, rsv1: 1)
  end

  @doc """
  Reads a frame: `{%{fin:, rsv:, opcode:, payload:}, client}`, or
  `{:closed, bytes}` when the connection ends first. A frame of the server
  has no mask.
  """
  def read_frame(client) do
    with {<<fin::1, rsv::3, opcode::4, 0::1, length::7>>, client} <- read(client, 2),
         {length, client} <- read_length(client, length),
         {payload, client} when is_binary(payload) <- read(client, length) do
      {%{fin: fin, rsv: rsv, opcode: opcode, payload: payload}, client}
    else
      {:closed, bytes} -> {:closed, bytes}
    end
  end

  defp read_length(client, 126) do
    case read(client, 2) do
      {<<length::16>>, client} -> {length, client}
      closed -> closed
    end
  end

  defp read_length(client, 127) do
    case read(client, 8) do
      {<<length::64>>, client} -> {length, client}
      closed -> closed
    end
  end

  defp read_length(client, length), do: {length, client}

  @doc """
  Reads a message: `{{:text, text}, client}`, `{{:binary, bytes}, client}`,
  `{{:close, payload}, client}`, `{{:ping, payload}, client}`, or
  `{{:pong, payload}, client}`. The fragments of a message become one
  message, and a compressed message is inflated.
  """
  def read_message(client) do
    {frame, client} = read_frame(client)
    read_message(frame, client)
  end

  defp read_message(%{opcode: opcode} = frame, client) when opcode >= 8 do
    kind = %{8 => :close, 9 => :ping, 10 => :pong}[opcode]
    {{kind, frame.payload}, client}
  end

  defp read_message(%{opcode: opcode} = frame, client) do
    {payload, client} = rest_of_message(frame, client, [frame.payload])

    {payload, client} =
      if frame.rsv == 4, do: inflate(client, payload), else: {payload, client}

    kind = if opcode == 1, do: :text, else: :binary
    {{kind, payload}, client}
  end

  defp rest_of_message(%{fin: 1}, client, parts),
    do: {parts |> Enum.reverse() |> IO.iodata_to_binary(), client}

  defp rest_of_message(_frame, client, parts) do
    {%{opcode: 0} = frame, client} = read_frame(client)
    rest_of_message(frame, client, [frame.payload | parts])
  end

  @doc """
  Inflates the payload of a compressed message, with the window of the
  connection.
  """
  def inflate(client, payload) do
    inflater = client.inflater || tap(:zlib.open(), &:zlib.inflateInit(&1, -15))
    bytes = :zlib.inflate(inflater, payload <> <<0, 0, 0xFF, 0xFF>>)
    {IO.iodata_to_binary(bytes), %{client | inflater: inflater}}
  end

  @doc "Closes the socket of the client."
  def close(%__MODULE__{transport: transport, socket: socket}), do: transport.close(socket)

  @doc """
  Waits until `fun` gives true, for 10 seconds at most: a state of an other
  process. The calling process lets the other processes run between two
  calls.
  """
  def wait_until(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 10_000

    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "The condition did not become true in 10 seconds"

      true ->
        :erlang.yield()
        wait_until(fun, deadline)
    end
  end

  @doc "The mask of RFC 6455 (section 5.3) with a key of 4 bytes."
  def mask(payload, key) do
    size = byte_size(payload)
    keys = :binary.copy(key, div(size, 4) + 1)
    :crypto.exor(payload, binary_part(keys, 0, size))
  end
end
