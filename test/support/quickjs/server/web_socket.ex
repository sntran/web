defmodule Web.Test.QuickJS.Server.WebSocket do
  @moduledoc false

  # The WebSocket ports of the server of WPT (`ports[ws][0]` and
  # `ports[wss][0]`): the server `pywebsocket3` that `wptserve` starts
  # (`WebSocketDaemon` in `tools/serve/serve.py`, and
  # `tools/third_party/pywebsocket3/`). The handlers of
  # `websockets/handlers/*_wsh.py` are in `Web.Test.QuickJS.WebSocketHandlers`.
  #
  # One process serves one connection, as one thread of `pywebsocket3`. The
  # process reads the socket only when the server or a handler asks for
  # bytes or for a message. Thus a handler that does not read makes
  # backpressure on the client, as in Python. The steps:
  #
  #   1. The `wss` port does the TLS handshake with the certificate of
  #      `Web.Test.QuickJS.Server.Certificate`. The TLS processes of the
  #      server write no log: the client gives the error.
  #   2. The process reads the head of the request, as
  #      `BaseHTTPRequestHandler` and `request_handler.py` read it: a
  #      request line with no valid version is HTTP/0.9, and a target with
  #      the scheme `ws` or `wss` gives its path. A path with no handler
  #      gets the error 404 of `SimpleHTTPRequestHandler`.
  #   3. The opening handshake of RFC 6455, as `Handshaker` of
  #      `handshake/base.py` and `handshake/hybi.py` does it: the checks of
  #      the request, the subprotocol, the extensions, then
  #      `web_socket_do_extra_handshake` of the handler, then the response
  #      101. A failure is the error 400, or 403 for an error of the
  #      handler. A handler can write bytes before the response, or stop the
  #      connection (`AbortedByUserException`).
  #   4. `web_socket_transfer_data` of the handler, as `transfer_data` of
  #      `dispatch.py` calls it. After the handler, the server starts the
  #      close handshake (code 1000) if no close frame went out. An error of
  #      the frames of the client starts the close handshake with the code
  #      of `dispatch.py`. Each other error of the handler stops the
  #      connection with no close frame.
  #   5. The end: the server closes its side of the connection, then reads
  #      until the client closes.
  #
  # The frames are those of `stream.py`: each frame of the client must have
  # a mask, a control frame has 125 bytes at most, and a frame with a
  # reserved bit that no extension uses is an error.
  #
  # The differences from `pywebsocket3`:
  #
  #   * a control frame between the fragments of a message is correct, as
  #     RFC 6455 (section 5.4) specifies. `stream.py` refuses it;
  #   * `pywebsocket3` closes the socket at once at the end: bytes that it
  #     did not read then send a reset, and the reset can drop the last
  #     frames that the client did not read;
  #   * the tree of WPT is not on these ports: a path with no handler gets
  #     the error 404 (GET and HEAD) or 501. `SimpleHTTPRequestHandler`
  #     sends the files of WPT;
  #   * a head of more than 64 KiB closes the connection with no response
  #     (Python sends the status 414 or 431), and the head must end with
  #     CR LF CR LF (Python also accepts LF LF);
  #   * after a compressed message of the client that ends with a final
  #     block (BFINAL), the decompressor gives no more bytes. Python starts
  #     a new decompressor. Browsers do not send a final block.
  #
  # The extension `permessage-deflate` (RFC 7692) is the processor of
  # `extensions.py`: the server accepts the first offer that has only the
  # parameters `server_max_window_bits`, `server_no_context_takeover`, and
  # `client_max_window_bits` with no value, and compresses each message
  # that it sends. The window of the compressor has 9 bits at least, as in
  # `util.py`.
  #
  # The fields of the struct are the attributes of the request of
  # `pywebsocket3` that the handlers use, with the same names. The values
  # of the headers and of the request line are bytes of ISO-8859-1, as
  # Python decodes them, here in UTF-8.
  #
  # A connection is a request in progress (`Server.idle?/1`) from the head
  # of its request to the end of the opening handshake, and while a handler
  # sleeps (`sleep/2`). It is not a request in progress while it waits for
  # the client. The hold of the server (`Server.hold/1`) holds the opening
  # handshake.

  alias Web.Test.QuickJS.Server
  alias Web.Test.QuickJS.Server.Certificate
  alias Web.Test.QuickJS.WebSocketHandlers, as: Handlers

  defmodule Error do
    @moduledoc false

    # The exceptions of `pywebsocket3`, with the request at the time of the
    # error. The kinds:
    #
    #   * `:aborted` - `AbortedByUserException`: the connection stops;
    #   * `:handshake` - `HandshakeException`, with the HTTP status;
    #   * `:version` - `VersionException`;
    #   * `:terminated` - `ConnectionTerminatedException`;
    #   * `:bad_operation` - `BadOperationException`;
    #   * `:invalid_frame` - `InvalidFrameException`;
    #   * `:unsupported_frame` - `UnsupportedFrameException`;
    #   * `:invalid_utf8` - `InvalidUTF8Exception`.
    defexception [:kind, :message, :request, status: nil]
  end

  defstruct [
    :server,
    :transport,
    :socket,
    :method,
    :unparsed_uri,
    :protocol,
    :ws_resource,
    :ws_version,
    :ws_origin,
    :ws_protocol,
    :ws_requested_protocols,
    :ws_requested_extensions,
    :ws_extensions,
    :ws_close_code,
    :ws_close_reason,
    :deflate,
    headers: [],
    ws_extension_processors: [],
    extra_headers: [],
    buffer: "",
    fragments: nil,
    compressed: false,
    client_terminated: false,
    server_terminated: false
  ]

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @key_pattern ~r/\A[+\/0-9A-Za-z]{21}[AQgw]==\z/
  @separators ~c"()<>@,;:\\\"/[]?={} \t"
  @deflate "permessage-deflate"
  @deflate_parameters [
    "server_max_window_bits",
    "server_no_context_takeover",
    "client_max_window_bits"
  ]

  # The largest head of a request: the request line and the headers.
  @max_head 65_536
  @tls_timeout 10_000

  @doc """
  Serves one connection of the port `kind` (`:ws` or `:wss`) until its end.
  The calling process owns the socket.
  """
  def serve(kind, socket, server) do
    case transport(kind, socket) do
      {:ok, transport, socket} ->
        request = %__MODULE__{server: server, transport: transport, socket: socket}

        try do
          handle(request)
        rescue
          error in Error -> close_deflate(error.request)
          _error -> :ok
        catch
          _kind, _reason -> :ok
        end

        finish(request)

      :error ->
        :ok
    end
  end

  # The socket stays open for writes after the client closes its side, as
  # a socket of Python.
  defp transport(:ws, socket) do
    :ok = :inet.setopts(socket, exit_on_close: false)
    {:ok, :gen_tcp, socket}
  end

  defp transport(:wss, socket) do
    case :ssl.handshake(socket, [log_level: :none] ++ Certificate.listen_options(), @tls_timeout) do
      {:ok, tls} ->
        {:ok, :ssl, tls}

      {:error, _reason} ->
        :gen_tcp.close(socket)
        :error
    end
  end

  # The server closes its side first, then reads until the client closes.
  defp finish(%__MODULE__{transport: transport, socket: socket}) do
    _ = transport.shutdown(socket, :write)
    drain(transport, socket)
  end

  defp drain(transport, socket) do
    case transport.recv(socket, 0) do
      {:ok, _bytes} -> drain(transport, socket)
      {:error, _reason} -> transport.close(socket)
    end
  end

  defp handle(request) do
    case read_head(request) do
      {:ok, head, request} ->
        result =
          busy(request.server, fn ->
            Server.await_release(request.server)
            opening(head, request)
          end)

        case result do
          {:open, request} -> request |> transfer() |> close_deflate()
          {:done, request} -> close_deflate(request)
        end

      :closed ->
        :ok
    end
  end

  # The work of `fun` is a request in progress of the server.
  defp busy(server, fun) do
    :atomics.add(server.busy, 1, 1)

    try do
      fun.()
    after
      :atomics.sub(server.busy, 1, 1)
    end
  end

  # ---------------------------------------------------------------------------
  # The functions of the handlers
  # ---------------------------------------------------------------------------

  @doc """
  The first value of the header `name`, as `request.headers_in.get(name)`,
  or `nil`. The name is not case-sensitive.
  """
  def header(%__MODULE__{headers: headers}, name) do
    name = String.downcase(name)

    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  @doc """
  Waits `ms` milliseconds, as `time.sleep` of a handler. The connection is
  a request in progress of the server while it waits.
  """
  def sleep(%__MODULE__{} = request, ms) do
    busy(request.server, fn -> Process.sleep(ms) end)
    request
  end

  @doc "Stops the connection with no close frame, as `AbortedByUserException`."
  def abort(%__MODULE__{} = request, message), do: error!(:aborted, message, request)

  @doc "Writes bytes with no frame, as `request.connection.write`."
  def write(%__MODULE__{transport: transport, socket: socket} = request, bytes) do
    case transport.send(socket, bytes) do
      :ok -> request
      {:error, reason} -> raise ArgumentError, "Failed to send: #{inspect(reason)}"
    end
  end

  @doc """
  Reads `length` bytes with no frame, as `request.connection.read`: fewer
  bytes when the client closes the connection first. Returns
  `{bytes, request}`.
  """
  def read(%__MODULE__{} = request, length) do
    case request.buffer do
      <<bytes::binary-size(^length), rest::binary>> ->
        {bytes, %{request | buffer: rest}}

      buffer ->
        case request.transport.recv(request.socket, 0) do
          {:ok, more} -> read(%{request | buffer: buffer <> more}, length)
          {:error, _reason} -> {buffer, %{request | buffer: ""}}
        end
    end
  end

  @doc """
  Receives a message, as `receive_message` of `stream.py`: `{:text, text}`,
  `{:binary, bytes}`, or `nil` for a close frame. The server answers a
  ping, and the close frame of the client (see `passive_closing_handshake`
  of the handler). Returns `{message, request}`.
  """
  def receive_message(%__MODULE__{client_terminated: true} = request),
    do:
      error!(
        :bad_operation,
        "Requested receive_message after receiving a closing handshake",
        request
      )

  def receive_message(%__MODULE__{} = request) do
    {frame, request} = receive_frame(request)

    if control?(frame.opcode) and byte_size(frame.payload) > 125,
      do:
        error!(
          :invalid_frame,
          "Payload data size of control frames must be 125 bytes or less",
          request
        )

    {frame, request} = filter_frame(frame, request)

    if frame.rsv1 + frame.rsv2 + frame.rsv3 > 0,
      do: error!(:unsupported_frame, "Unsupported flag is set", request)

    case message_from_frame(frame, request) do
      {:fragment, request} -> receive_message(request)
      {:message, opcode, payload, request} -> process_message(opcode, payload, request)
    end
  end

  @doc """
  Sends a message, as `send_message` of `stream.py`: `{:text, text}` with
  `binary` false, or `{:binary, bytes}` with `binary` true. Each other value
  is an error of the handler, as in Python.
  """
  def send_message(%__MODULE__{server_terminated: true} = request, _message, _binary),
    do:
      error!(
        :bad_operation,
        "Requested send_message after sending out a closing handshake",
        request
      )

  def send_message(%__MODULE__{} = request, {:text, _text}, true),
    do:
      error!(:bad_operation, "Message for binary frame must not be instance of Unicode", request)

  def send_message(%__MODULE__{} = request, message, binary) do
    payload =
      case {message, binary} do
        {{:text, text}, false} -> text
        {{:binary, bytes}, true} -> bytes
        _other -> raise ArgumentError, "The message #{inspect(message)} has no encode"
      end

    opcode = if binary, do: 2, else: 1

    case request.deflate do
      nil ->
        write(request, frame(opcode, payload, 0))

      deflate ->
        {payload, deflate} = compress(deflate, payload)
        write(%{request | deflate: deflate}, frame(opcode, payload, 1))
    end
  end

  @doc "Sends a ping, as `send_ping` of `stream.py`."
  def send_ping(%__MODULE__{} = request, body) do
    if byte_size(body) > 125,
      do:
        error!(
          :bad_operation,
          "Payload data size of control frames must be 125 bytes or less",
          request
        )

    write(request, frame(0x9, body, 0))
  end

  @doc """
  Starts the close handshake, as `close_connection` of `stream.py`: sends a
  close frame with `code` (no body for `nil`) and `reason`, then waits for
  the close frame of the client, except for the codes 1001 and 1002. A
  message before the close frame of the client is an error.
  """
  def close_connection(request, code \\ 1000, reason \\ "")

  def close_connection(%__MODULE__{server_terminated: true} = request, _code, _reason),
    do: request

  def close_connection(%__MODULE__{} = request, code, reason) do
    reason =
      cond do
        code != nil ->
          reason

        reason in [nil, ""] ->
          ""

        true ->
          error!(:bad_operation, "close reason must not be specified if code is None", request)
      end

    request = send_closing_handshake(request, code, reason)

    if code in [1001, 1002] do
      request
    else
      case receive_message(request) do
        {nil, request} ->
          request

        {_message, request} ->
          error!(:terminated, "Didn't receive valid ack for closing handshake", request)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The head of the request
  # ---------------------------------------------------------------------------

  defp read_head(request) do
    case :binary.match(request.buffer, "\r\n\r\n") do
      {at, 4} ->
        <<head::binary-size(^at), _end::binary-4, rest::binary>> = request.buffer
        {:ok, head, %{request | buffer: rest}}

      :nomatch when byte_size(request.buffer) > @max_head ->
        :closed

      :nomatch ->
        case request.transport.recv(request.socket, 0) do
          {:ok, bytes} -> read_head(%{request | buffer: request.buffer <> bytes})
          {:error, _reason} -> :closed
        end
    end
  end

  # The request line and the headers, as `BaseHTTPRequestHandler` reads
  # them. The values are ISO-8859-1.
  defp parse_head(head) do
    [line | lines] = head |> latin1() |> String.split("\r\n")

    with {:ok, method, target, version} <- request_line(line) do
      {:ok, method, target, version, parse_headers(lines)}
    end
  end

  # `parse_request` of `BaseHTTPRequestHandler`. The version of a request
  # line with no valid version is HTTP/0.9: the response to it has no head.
  defp request_line(line) do
    words = String.split(line)

    with {:ok, version} <- line_version(words) do
      case words do
        ["GET", target] -> {:ok, "GET", target, version}
        [method, _target] -> {:error, 400, "Bad HTTP/0.9 request type (#{repr(method)})", version}
        [method, target, _version] -> {:ok, method, target, version}
        _other -> {:error, 400, "Bad request syntax (#{repr(line)})", version}
      end
    end
  end

  defp line_version([]), do: :empty

  defp line_version(words) when length(words) < 3, do: {:ok, "HTTP/0.9"}

  defp line_version(words) do
    version = List.last(words)

    case Regex.run(~r/\AHTTP\/((\d+)\.(\d+))\z/, version) do
      [_version, number, major, minor] when byte_size(major) <= 10 and byte_size(minor) <= 10 ->
        if String.to_integer(major) >= 2,
          do: {:error, 505, "Invalid HTTP version (#{number})", "HTTP/0.9"},
          else: {:ok, version}

      _other ->
        {:error, 400, "Bad request version (#{repr(version)})", "HTTP/0.9"}
    end
  end

  # `parse_headers` of `http.client`, with the parser of `email`: the
  # headers end at the first line that is not a header. A line that starts
  # with a space or a tab continues the value of the header before it. A
  # line with no name, or that starts with "From ", is not a header, but
  # the headers continue after it.
  defp parse_headers(lines, headers \\ [])

  defp parse_headers([], headers), do: Enum.reverse(headers)

  defp parse_headers([line | lines], headers) do
    cond do
      not Regex.match?(~r/\A(From |[\x21-\x39\x3B-\x7E]*:|[\t ])/, line) ->
        parse_headers([], headers)

      String.starts_with?(line, [" ", "\t"]) ->
        case headers do
          [{name, value} | rest] -> parse_headers(lines, [{name, value <> "\r\n" <> line} | rest])
          [] -> parse_headers(lines, headers)
        end

      String.starts_with?(line, ["From ", ":"]) ->
        parse_headers(lines, headers)

      true ->
        [name, value] = String.split(line, ":", parts: 2)
        parse_headers(lines, [{name, String.replace(value, ~r/\A[ \t]+/, "")} | headers])
    end
  end

  # `repr` of a `str` of Python.
  defp repr(text) do
    quote =
      if String.contains?(text, "'") and not String.contains?(text, "\""), do: "\"", else: "'"

    quote <> (text |> String.to_charlist() |> Enum.map_join(&repr_char(&1, quote))) <> quote
  end

  defp repr_char(?\\, _quote), do: "\\\\"
  defp repr_char(?\t, _quote), do: "\\t"
  defp repr_char(?\n, _quote), do: "\\n"
  defp repr_char(?\r, _quote), do: "\\r"
  defp repr_char(?', "'"), do: "\\'"

  defp repr_char(char, _quote) when char < 0x20 or char in 0x7F..0xA0 or char == 0xAD,
    do: "\\x" <> String.downcase(Base.encode16(<<char>>))

  defp repr_char(char, _quote), do: <<char::utf8>>

  defp latin1(bytes), do: :unicode.characters_to_binary(bytes, :latin1, :utf8)

  # ---------------------------------------------------------------------------
  # The opening handshake
  # ---------------------------------------------------------------------------

  defp opening(head, request) do
    case parse_head(head) do
      {:ok, method, target, version, headers} ->
        request = %{
          request
          | method: method,
            unparsed_uri: target,
            protocol: version,
            headers: headers
        }

        dispatch(request)

      {:error, status, message, version} ->
        {:done, send_error(%{request | protocol: version}, status, message)}

      :empty ->
        {:done, request}
    end
  end

  # `parse_request` of `request_handler.py`, and `get_handler_suite` of
  # `dispatch.py`: the path with no fragment and no query names the
  # handler. A fragment is an error for a path that has a handler.
  defp dispatch(request) do
    case parse_uri(request.unparsed_uri) do
      nil -> {:done, fallback(request)}
      resource -> dispatch(%{request | unparsed_uri: resource}, resource_path(resource))
    end
  end

  defp dispatch(request, {path, fragment}) do
    cond do
      not Handlers.handler?(path) -> {:done, fallback(request)}
      fragment not in [nil, ""] -> {:done, send_error(request, 400)}
      true -> handshake(request)
    end
  end

  @doc false
  # `parse_uri` of `http_header_util.py`: the resource of a URI with the
  # scheme `ws` or `wss` (its path, query, and fragment), or `nil` when the
  # URI has no host name or a port that is not valid. Each other target is
  # a resource as it is.
  def parse_uri(target) do
    pattern =
      ~r/\A(?i:wss?):(?:\/\/(?<netloc>[^\/?#]*))?(?<path>[^?#]*)(?:\?(?<query>[^#]*))?(?:#(?<fragment>.*))?\z/s

    case Regex.named_captures(pattern, target) do
      nil ->
        target

      uri ->
        host = uri["netloc"] |> String.split("@") |> List.last()

        with [name | port] when name != "" <- String.split(host, ":", parts: 2),
             true <- port in [[], [""]] or valid_port?(hd(port)) do
          Enum.join([
            if(uri["path"] == "", do: "/", else: uri["path"]),
            if(uri["query"] == "", do: "", else: "?" <> uri["query"]),
            if(uri["fragment"] == "", do: "", else: "#" <> uri["fragment"])
          ])
        else
          _not_valid -> nil
        end
    end
  end

  defp valid_port?(port) do
    case Integer.parse(port) do
      {number, ""} -> String.match?(port, ~r/\A[0-9]+\z/) and number <= 65_535
      _other -> false
    end
  end

  @doc false
  # The path of the handler of a resource, and its fragment or `nil`.
  def resource_path(resource) do
    {resource, fragment} =
      case String.split(resource, "#", parts: 2) do
        [resource, fragment] -> {resource, fragment}
        [resource] -> {resource, nil}
      end

    {resource |> String.split("?", parts: 2) |> hd(), fragment}
  end

  # A path with no handler goes to `SimpleHTTPRequestHandler`, which has
  # `do_GET` and `do_HEAD`. The tree of WPT is not on this port: each path
  # is not found.
  defp fallback(%__MODULE__{method: method} = request) when method in ["GET", "HEAD"],
    do: send_error(request, 404, "File not found")

  defp fallback(request),
    do: send_error(request, 501, "Unsupported method (#{repr(request.method)})")

  defp handshake(request) do
    {:open, do_handshake(request)}
  rescue
    error in Error ->
      case error do
        %Error{kind: :aborted} -> {:done, error.request}
        %Error{kind: :version} -> {:done, send_version_error(error.request)}
        %Error{kind: :handshake} -> {:done, send_error(error.request, error.status || 400)}
      end
  end

  # `do_handshake` of `HandshakerBase`.
  defp do_handshake(request) do
    request = %{request | ws_close_code: nil, ws_close_reason: nil}
    validate_request(request)
    request = %{request | ws_resource: request.unparsed_uri, ws_version: check_version(request)}

    request = %{
      request
      | ws_origin: header(request, "Origin"),
        ws_protocol: nil,
        ws_requested_protocols: requested_protocols(request),
        ws_requested_extensions: requested_extensions(request)
    }

    accept = accept(request)

    request = %{
      request
      | ws_extension_processors: Enum.filter(request.ws_requested_extensions || [], &deflate?/1),
        extra_headers: []
    }

    request = request |> extra_handshake() |> process_extensions()
    check_protocol(request)
    send_handshake(request, accept)
  end

  # `_validate_request` of `hybi.py`.
  defp validate_request(request) do
    if request.method != "GET",
      do: handshake_error!("Method is not GET: #{repr(request.method)}", request)

    if request.protocol != "HTTP/1.1",
      do: handshake_error!("Version is not HTTP/1.1: #{repr(request.protocol)}", request)

    if String.downcase(mandatory(request, "Upgrade")) != "websocket",
      do: handshake_error!("Expected 'websocket' for header Upgrade", request)

    tokens = token_list!(mandatory(request, "Connection"), request)

    if not Enum.any?(tokens, &(String.downcase(&1) == "upgrade")),
      do: handshake_error!("Connection header doesn't contain \"Upgrade\"", request)

    mandatory(request, "Host")
  end

  defp mandatory(request, name),
    do: header(request, name) || handshake_error!("Header #{name} is not defined", request)

  # `_check_version`: only the version 13. Each other version is the error
  # 400 with the header `Sec-WebSocket-Version: 13`.
  defp check_version(request) do
    case mandatory(request, "Sec-WebSocket-Version") do
      "13" ->
        13

      version ->
        if String.contains?(version, ","),
          do: handshake_error!("Multiple versions (#{repr(version)}) are not allowed", request),
          else: error!(:version, "Unsupported version #{repr(version)}", request)
    end
  end

  defp requested_protocols(request) do
    case header(request, "Sec-WebSocket-Protocol") do
      nil -> nil
      value -> token_list!(value, request)
    end
  end

  defp requested_extensions(request) do
    case header(request, "Sec-WebSocket-Extensions") do
      value when value in [nil, ""] ->
        nil

      value ->
        case parse_extensions(value) do
          {:ok, extensions} ->
            extensions

          :error ->
            handshake_error!("Failed to parse sec-websocket-extensions header", request)
        end
    end
  end

  # `_get_key` and `compute_accept` of `hybi.py`.
  defp accept(request) do
    key = mandatory(request, "Sec-WebSocket-Key")

    if String.contains?(key, ","),
      do: handshake_error!("Request has multiple Sec-WebSocket-Key header lines", request)

    valid? =
      Regex.match?(@key_pattern, key) and
        match?({:ok, <<_decoded::binary-16>>}, Base.decode64(key))

    if not valid?,
      do: handshake_error!("Illegal value for header Sec-WebSocket-Key: #{repr(key)}", request)

    compute_accept(key)
  end

  @doc false
  # `compute_accept` of `hybi.py`: the value of `Sec-WebSocket-Accept` for a
  # key.
  def compute_accept(key), do: Base.encode64(:crypto.hash(:sha, key <> @guid))

  defp deflate?({name, _parameters}), do: name == @deflate

  # `do_extra_handshake` of `dispatch.py`: an error of the handler, but
  # `AbortedByUserException`, is the error 403.
  defp extra_handshake(request) do
    {path, _fragment} = resource_path(request.ws_resource)
    Handlers.do_extra_handshake(path, request)
  rescue
    error in Error ->
      if error.kind == :aborted,
        do: reraise(error, __STACKTRACE__),
        else: handshake_error!(Exception.message(error), error.request || request, 403)

    error ->
      handshake_error!(Exception.message(error), request, 403)
  end

  # `_process_extensions` of `base.py`: the first offer that the processor
  # accepts. The following offers are not active.
  defp process_extensions(request) do
    accepted =
      Enum.find_value(request.ws_extension_processors, fn {_name, parameters} ->
        deflate_response(parameters)
      end)

    case accepted do
      nil ->
        %{request | ws_extensions: nil}

      {response, window_bits, no_context_takeover} ->
        inflater = :zlib.open()
        :ok = :zlib.inflateInit(inflater, -15)

        deflate = %{
          deflater: nil,
          inflater: inflater,
          window_bits: max(window_bits || 15, 9),
          no_context_takeover: no_context_takeover
        }

        %{request | ws_extensions: [response], deflate: deflate}
    end
  end

  # `_get_extension_response_internal` of
  # `PerMessageDeflateExtensionProcessor`: `nil` declines the offer.
  defp deflate_response(parameters) do
    names = Enum.map(parameters, &elem(&1, 0))

    with true <- Enum.all?(names, &(&1 in @deflate_parameters)),
         {:ok, window_bits} <- window_bits(parameters),
         {:ok, no_context_takeover} <- flag(parameters, "server_no_context_takeover"),
         {:ok, _client_window_bits} <- flag(parameters, "client_max_window_bits") do
      response =
        [@deflate] ++
          if(window_bits, do: ["server_max_window_bits=#{window_bits}"], else: []) ++
          if(no_context_takeover, do: ["server_no_context_takeover"], else: [])

      {Enum.join(response, "; "), window_bits, no_context_takeover}
    else
      _declined -> nil
    end
  end

  # `_parse_window_bits`: a number from 8 to 15, with no sign and no
  # leading zero.
  defp window_bits(parameters) do
    case List.keyfind(parameters, "server_max_window_bits", 0) do
      nil ->
        {:ok, nil}

      {_name, value} when value in ~w(8 9 10 11 12 13 14 15) ->
        {:ok, String.to_integer(value)}

      _not_valid ->
        :error
    end
  end

  # A parameter with no value: `{:ok, present?}`, or `:error` for a value.
  defp flag(parameters, name) do
    case List.keyfind(parameters, name, 0) do
      nil -> {:ok, false}
      {_name, nil} -> {:ok, true}
      {_name, _value} -> :error
    end
  end

  # The subprotocol checks after `do_extra_handshake`: a handler chooses one
  # protocol (a token) when the client asks for protocols, and no protocol
  # when the client asks for none.
  defp check_protocol(%__MODULE__{ws_requested_protocols: nil, ws_protocol: nil}), do: :ok

  defp check_protocol(%__MODULE__{ws_requested_protocols: nil} = request),
    do:
      handshake_error!(
        "ws_protocol must be None when the client didn't request any subprotocol",
        request
      )

  defp check_protocol(%__MODULE__{ws_protocol: nil} = request),
    do:
      handshake_error!(
        "do_extra_handshake must choose one subprotocol from ws_requested_protocols",
        request
      )

  defp check_protocol(%__MODULE__{ws_protocol: protocol} = request) do
    case consume_token(protocol) do
      {token, ""} when token != "" -> :ok
      _other -> handshake_error!("Invalid subprotocol name: #{repr(protocol)}", request)
    end
  end

  # `_create_handshake_response` of `hybi.py`.
  defp send_handshake(request, accept) do
    lines =
      [
        "HTTP/1.1 101 Switching Protocols\r\n",
        "Upgrade: websocket\r\n",
        "Connection: Upgrade\r\n",
        "Sec-WebSocket-Accept: #{accept}\r\n"
      ] ++
        if(request.ws_protocol != nil,
          do: ["Sec-WebSocket-Protocol: #{request.ws_protocol}\r\n"],
          else: []
        ) ++
        if(request.ws_extensions in [nil, []],
          do: [],
          else: ["Sec-WebSocket-Extensions: #{Enum.join(request.ws_extensions, ", ")}\r\n"]
        ) ++
        for({name, value} <- request.extra_headers, do: "#{name}: #{value}\r\n") ++ ["\r\n"]

    write(request, lines)
  end

  defp handshake_error!(message, request, status \\ nil),
    do: raise(Error, kind: :handshake, message: message, request: request, status: status)

  defp error!(kind, message, request),
    do: raise(Error, kind: kind, message: message, request: request)

  # The error response of `BaseHTTPRequestHandler.send_error` of Python,
  # with the version of `SimpleHTTPRequestHandler`, HTTP/1.0. The server
  # then closes the connection.
  @explanations %{
    400 => {"Bad Request", "Bad request syntax or unsupported method"},
    403 => {"Forbidden", "Request forbidden -- authorization will not help"},
    404 => {"Not Found", "Nothing matches the given URI"},
    501 => {"Not Implemented", "Server does not support this operation"},
    505 => {"HTTP Version Not Supported", "Cannot fulfill request"}
  }

  defp send_error(request, code, message \\ nil) do
    {short, explanation} = Map.fetch!(@explanations, code)
    message = message || short

    body = """
    <!DOCTYPE HTML>
    <html lang="en">
        <head>
            <meta charset="utf-8">
            <title>Error response</title>
        </head>
        <body>
            <h1>Error response</h1>
            <p>Error code: #{code}</p>
            <p>Message: #{html_escape(message)}.</p>
            <p>Error code explanation: #{code} - #{explanation}.</p>
        </body>
    </html>
    """

    head =
      status_line(code, message) ++
        [
          "Connection: close\r\n",
          "Content-Type: text/html;charset=utf-8\r\n",
          "Content-Length: #{byte_size(body)}\r\n\r\n"
        ]

    head = if request.protocol == "HTTP/0.9", do: [], else: head
    send_quietly(request, if(request.method == "HEAD", do: head, else: [head, body]))
  end

  # The answer to a `VersionException`: the status 400 and the version of
  # the server, with no body.
  defp send_version_error(request) do
    send_quietly(
      request,
      status_line(400, "Bad Request") ++ ["Sec-WebSocket-Version: 13\r\n\r\n"]
    )
  end

  defp status_line(code, message) do
    date = Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S GMT")

    [
      "HTTP/1.0 #{code} #{message}\r\n",
      "Server: SimpleHTTP/0.6 Python/3\r\n",
      "Date: #{date}\r\n"
    ]
  end

  # `html.escape(text, quote=False)` of Python.
  defp html_escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  # A write to a client that closed the connection is not an error here.
  defp send_quietly(request, bytes) do
    _ = request.transport.send(request.socket, bytes)
    request
  end

  # ---------------------------------------------------------------------------
  # The header values: `parse_token_list` of `base.py`, and
  # `parse_extensions` of `common.py`, with the parser of
  # `http_header_util.py`.
  # ---------------------------------------------------------------------------

  defp token_list!(value, request) do
    case token_list(value, []) do
      {:ok, [_first | _rest] = tokens} -> tokens
      _error -> handshake_error!("Failed to parse the token list #{repr(value)}", request)
    end
  end

  defp token_list(value, tokens) do
    {token, rest} = consume_token(value)
    tokens = if token == "", do: tokens, else: [token | tokens]

    case consume_lwses(rest) do
      "" -> {:ok, Enum.reverse(tokens)}
      "," <> rest -> token_list(consume_lwses(rest), tokens)
      _other -> :error
    end
  end

  @doc false
  # The extensions of a header `Sec-WebSocket-Extensions`: a list of
  # `{name, [{parameter, value or nil}]}`, or `:error`.
  def parse_extensions(value), do: extensions(value, [])

  defp extensions(value, list) do
    with {:ok, extension, rest} <- extension(value) do
      list = if extension, do: [extension | list], else: list

      case consume_lwses(rest) do
        "" when list != [] -> {:ok, Enum.reverse(list)}
        "," <> rest -> extensions(consume_lwses(rest), list)
        _other -> :error
      end
    end
  end

  defp extension(value) do
    case consume_token(value) do
      {"", rest} -> {:ok, nil, rest}
      {name, rest} -> extension_parameters(rest, name, [])
    end
  end

  defp extension_parameters(value, name, parameters) do
    case consume_lwses(value) do
      ";" <> rest ->
        with {:ok, parameter, rest} <- extension_parameter(consume_lwses(rest)) do
          extension_parameters(rest, name, [parameter | parameters])
        end

      rest ->
        {:ok, {name, Enum.reverse(parameters)}, rest}
    end
  end

  defp extension_parameter(value) do
    case consume_token(value) do
      {"", _rest} ->
        :error

      {name, rest} ->
        parameter_value(name, rest)
    end
  end

  defp parameter_value(name, rest) do
    case consume_lwses(rest) do
      "=" <> value ->
        with {:ok, parameter_value, rest} <- token_or_quoted(consume_lwses(value)),
             do: {:ok, {name, parameter_value}, rest}

      _no_value ->
        {:ok, {name, nil}, rest}
    end
  end

  defp token_or_quoted("\"" <> rest), do: quoted(rest, "")

  defp token_or_quoted(value) do
    case consume_token(value) do
      {"", _rest} -> :error
      {token, rest} -> {:ok, token, rest}
    end
  end

  defp quoted("\"" <> rest, acc), do: {:ok, acc, rest}

  defp quoted("\\" <> <<char::utf8, rest::binary>>, acc) when char <= 127,
    do: quoted(rest, <<acc::binary, char>>)

  defp quoted(<<char::utf8, rest::binary>> = value, acc) do
    case consume_lws(value) do
      {:ok, rest} -> quoted(rest, acc <> " ")
      :none when char <= 31 or char == 127 or char == ?\\ -> :error
      :none -> quoted(rest, <<acc::binary, char::utf8>>)
    end
  end

  defp quoted("", _acc), do: :error

  @doc false
  # `consume_token`: the characters of a token at the start of `value`, and
  # the rest.
  def consume_token(value), do: consume_token(value, "")

  defp consume_token(<<char::utf8, rest::binary>>, acc)
       when char > 31 and char < 127 and char not in @separators,
       do: consume_token(rest, <<acc::binary, char>>)

  defp consume_token(rest, acc), do: {acc, rest}

  # LWS = [CRLF] 1*( SP | HT )
  defp consume_lws(value) do
    rest = String.replace_prefix(value, "\r\n", "")

    case String.replace(rest, ~r/\A[ \t]+/, "") do
      ^rest -> :none
      rest -> {:ok, rest}
    end
  end

  defp consume_lwses(value) do
    case consume_lws(value) do
      {:ok, rest} -> consume_lwses(rest)
      :none -> value
    end
  end

  # ---------------------------------------------------------------------------
  # The transfer of the data
  # ---------------------------------------------------------------------------

  # `transfer_data` of `dispatch.py`.
  defp transfer(request) do
    {path, _fragment} = resource_path(request.ws_resource)
    request = Handlers.transfer_data(path, request)
    if request.server_terminated, do: request, else: close_connection(request)
  rescue
    error in Error ->
      case error do
        %Error{kind: :bad_operation} -> close_connection(error.request, 1011)
        %Error{kind: :invalid_frame} -> close_connection(error.request, 1002)
        %Error{kind: :unsupported_frame} -> close_connection(error.request, 1003)
        %Error{kind: :invalid_utf8} -> close_connection(error.request, 1007)
        %Error{kind: :terminated} -> error.request
        %Error{kind: :aborted} -> reraise(error, __STACKTRACE__)
      end
  end

  defp close_deflate(%__MODULE__{deflate: nil} = request), do: request

  defp close_deflate(%__MODULE__{deflate: deflate} = request) do
    for z <- [deflate.inflater, deflate.deflater], z != nil, do: :zlib.close(z)
    %{request | deflate: nil}
  end

  # `parse_frame` of `stream.py`: each frame of the client has a mask.
  defp receive_frame(request) do
    {<<fin::1, rsv1::1, rsv2::1, rsv3::1, opcode::4, mask::1, length::7>>, request} =
      take(request, 2)

    if mask != 1,
      do:
        error!(
          :invalid_frame,
          "Mask bit on the received frame did'nt match masking configuration for received frames",
          request
        )

    {length, request} =
      case length do
        127 ->
          {<<length::64>>, request} = take(request, 8)

          if length > 0x7FFFFFFFFFFFFFFF,
            do: error!(:invalid_frame, "Extended payload length >= 2^63", request)

          {length, request}

        126 ->
          {<<length::16>>, request} = take(request, 2)
          {length, request}

        length ->
          {length, request}
      end

    {key, request} = take(request, 4)
    {payload, request} = take(request, length)

    frame = %{
      fin: fin,
      rsv1: rsv1,
      rsv2: rsv2,
      rsv3: rsv3,
      opcode: opcode,
      payload: unmask(payload, key)
    }

    {frame, request}
  end

  defp unmask("", _key), do: ""

  defp unmask(payload, key) do
    size = byte_size(payload)
    keys = :binary.copy(key, div(size, 4) + 1)
    :crypto.exor(payload, binary_part(keys, 0, size))
  end

  # `take`: `length` bytes from the buffer, and from the socket when the
  # buffer has fewer bytes.
  defp take(request, length) do
    case request.buffer do
      <<bytes::binary-size(^length), rest::binary>> ->
        {bytes, %{request | buffer: rest}}

      buffer ->
        case request.transport.recv(request.socket, 0) do
          {:ok, more} ->
            take(%{request | buffer: buffer <> more}, length)

          {:error, reason} ->
            error!(:terminated, "Receiving #{length} byte failed: #{inspect(reason)}", request)
        end
    end
  end

  defp control?(opcode), do: opcode >= 8

  # The frame filter of `permessage-deflate`: the bit RSV1 of a data frame
  # tells that its message is compressed.
  defp filter_frame(%{rsv1: 1} = frame, %__MODULE__{deflate: deflate} = request)
       when deflate != nil do
    if control?(frame.opcode),
      do: {frame, request},
      else: {%{frame | rsv1: 0}, %{request | compressed: true}}
  end

  defp filter_frame(frame, request), do: {frame, request}

  # `_get_message_from_frame` of `stream.py`, with the control frames of
  # RFC 6455 between the fragments of a message.
  defp message_from_frame(%{opcode: opcode} = frame, request) when opcode >= 8 do
    if frame.fin == 1,
      do: {:message, opcode, frame.payload, request},
      else: error!(:invalid_frame, "Control frames must not be fragmented", request)
  end

  defp message_from_frame(%{opcode: 0} = frame, %__MODULE__{fragments: nil} = request) do
    message =
      if frame.fin == 1,
        do: "Received a termination frame but fragmentation not started",
        else: "Received an intermediate frame but fragmentation not started"

    error!(:invalid_frame, message, request)
  end

  defp message_from_frame(%{opcode: 0} = frame, request) do
    {opcode, parts} = request.fragments
    parts = [parts | frame.payload]

    if frame.fin == 1,
      do: {:message, opcode, IO.iodata_to_binary(parts), %{request | fragments: nil}},
      else: {:fragment, %{request | fragments: {opcode, parts}}}
  end

  defp message_from_frame(frame, %__MODULE__{fragments: nil} = request) do
    if frame.fin == 1,
      do: {:message, frame.opcode, frame.payload, request},
      else: {:fragment, %{request | fragments: {frame.opcode, frame.payload}}}
  end

  defp message_from_frame(frame, request) do
    message =
      if frame.fin == 1,
        do: "Received an unfragmented frame without terminating existing fragmentation",
        else: "New fragmentation started without terminating existing fragmentation"

    error!(:invalid_frame, message, request)
  end

  defp process_message(opcode, payload, request) when opcode in [1, 2] do
    {payload, request} = decompress(payload, request)

    cond do
      opcode == 2 -> {{:binary, payload}, request}
      String.valid?(payload) -> {{:text, payload}, request}
      true -> error!(:invalid_utf8, "The text message is not valid UTF-8", request)
    end
  end

  defp process_message(0x8, payload, request), do: {nil, process_close_message(payload, request)}

  defp process_message(0x9, payload, request) do
    request |> write(frame(0xA, payload, 0)) |> receive_message()
  end

  defp process_message(0xA, _payload, request), do: receive_message(request)

  defp process_message(opcode, _payload, request),
    do: error!(:unsupported_frame, "Opcode #{opcode} is not supported", request)

  # `_process_close_message` of `stream.py`: the server answers the close
  # frame of the client with the code and the reason of
  # `web_socket_passive_closing_handshake` of the handler. The reason of the
  # client replaces each byte that is not UTF-8.
  defp process_close_message(payload, request) do
    request = %{request | client_terminated: true}

    request =
      case payload do
        "" ->
          %{request | ws_close_code: 1005}

        <<_byte>> ->
          error!(
            :invalid_frame,
            "If a close frame has status code, the length of status code must be 2 octet",
            request
          )

        <<code::16, reason::binary>> ->
          %{request | ws_close_code: code, ws_close_reason: String.replace_invalid(reason)}
      end

    if request.server_terminated do
      request
    else
      {path, _fragment} = resource_path(request.ws_resource)
      {code, reason, request} = Handlers.passive_closing_handshake(path, request)
      reason = if code == nil or reason == nil, do: "", else: reason
      send_closing_handshake(request, code, reason)
    end
  end

  # `_send_closing_handshake` and `create_closing_handshake_body` of
  # `stream.py`.
  defp send_closing_handshake(request, code, reason) do
    body =
      cond do
        code == nil ->
          ""

        code > 4999 or code < 1000 ->
          error!(:bad_operation, "Status code is out of range", request)

        code in [1005, 1006, 1015] ->
          error!(:bad_operation, "Status code is reserved pseudo code", request)

        true ->
          <<code::16, reason::binary>>
      end

    if byte_size(body) > 125,
      do:
        error!(
          :bad_operation,
          "Payload data size of control frames must be 125 bytes or less",
          request
        )

    write(%{request | server_terminated: true}, frame(0x8, body, 0))
  end

  # A frame of the server: no mask, and the length in the fewest bytes.
  defp frame(opcode, payload, rsv1) do
    length = byte_size(payload)

    header =
      cond do
        length <= 125 -> <<length>>
        length < 65_536 -> <<126, length::16>>
        true -> <<127, length::64>>
      end

    [<<1::1, rsv1::1, 0::2, opcode::4>>, header, payload]
  end

  # ---------------------------------------------------------------------------
  # permessage-deflate: `_RFC1979Deflater` and `_RFC1979Inflater` of
  # `util.py`.
  # ---------------------------------------------------------------------------

  # The compressor ends each message with a sync flush, and drops the last
  # 4 bytes (`00 00 FF FF`). With `server_no_context_takeover`, each
  # message has a new compressor.
  defp compress(deflate, payload) do
    deflater =
      deflate.deflater ||
        tap(:zlib.open(), fn z ->
          :ok = :zlib.deflateInit(z, :default, :deflated, -deflate.window_bits, 8, :default)
        end)

    compressed = IO.iodata_to_binary(:zlib.deflate(deflater, payload, :sync))

    deflater =
      if deflate.no_context_takeover do
        :zlib.close(deflater)
        nil
      else
        deflater
      end

    {binary_part(compressed, 0, max(byte_size(compressed) - 4, 0)),
     %{deflate | deflater: deflater}}
  end

  # The decompressor of a connection keeps its window from message to
  # message. A compressed message gets the 4 bytes `00 00 FF FF` back.
  defp decompress(payload, %__MODULE__{compressed: true} = request) do
    bytes = :zlib.inflate(request.deflate.inflater, payload <> <<0, 0, 0xFF, 0xFF>>)
    {IO.iodata_to_binary(bytes), %{request | compressed: false}}
  end

  defp decompress(payload, request), do: {payload, request}
end
