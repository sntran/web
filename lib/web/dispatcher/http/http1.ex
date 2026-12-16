defmodule Web.Dispatcher.HTTP.HTTP1 do
  @moduledoc false

  # A connection of HTTP/1.1 (RFC 9112) of the HTTP client, on a socket of
  # `:gen_tcp` or `:ssl` that `Web.Socket.Transport` opened. The
  # functions are the functions that the HTTP client uses: see
  # `Web.Dispatcher.HTTP.Conn`.
  #
  # The connection sends one request at a time: a new request waits for
  # the end of the previous response, as the HTTP client does. The bytes
  # of a request come from `Web.Dispatcher.HTTP.HTTP1.Request`, and the
  # events of a response from `Web.Dispatcher.HTTP.HTTP1.Response`.
  #
  # An error of the socket is the reason of `Web.Socket.Transport`, for
  # example `:closed`. An error of the protocol is `{:http1, reason}`: see
  # `Web.Dispatcher.HTTP.Conn.error/2`.

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.HTTP1.Request
  alias Web.Dispatcher.HTTP.HTTP1.Response
  alias Web.Internal.Ascii
  alias Web.Socket.Proxy
  alias Web.Socket.Transport

  @pattern {__MODULE__, :pattern}

  # The largest buffer of a socket for its reads: see `set_buffer/1`.
  @max_buffer 262_144

  # `request` has the reference and the parser of the response that comes,
  # and `streaming` the reference and the framing of a request body from a
  # stream.
  defstruct [
    :socket,
    :transport,
    :host,
    mode: :active,
    state: :open,
    request: nil,
    streaming: nil,
    proxy: nil,
    private: %{}
  ]

  @type t :: %__MODULE__{}

  @doc """
  A connection on an open socket. `hostname` and `port` give the header
  `Host`. The option `:mode` is `:active` (the default) or `:passive`.
  The option `:proxy` is the proxy at the other end of the socket, for a
  connection with no tunnel: see `request/5`. The socket closes when the
  connection cannot start.
  """
  @spec initiate(:http | :https, term(), String.t(), :inet.port_number(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def initiate(scheme, socket, hostname, port, options) do
    transport = if scheme == :https, do: :ssl, else: :gen_tcp
    mode = Keyword.get(options, :mode, :active)

    with :ok <- set_buffer(socket),
         :ok <- if(mode == :active, do: Transport.setopts(socket, active: :once), else: :ok) do
      conn = %__MODULE__{socket: socket, transport: transport, host: host(scheme, hostname, port)}
      {:ok, %{conn | mode: mode, proxy: Keyword.get(options, :proxy)}}
    else
      {:error, reason} ->
        Transport.close(socket)
        {:error, reason}
    end
  end

  @doc """
  Sets the buffer of the socket for its reads (the option `buffer` of
  `inet`): as large as the receive buffer of the system, thus a read takes
  the data of the system in one call, and 256 KiB at most. The inet driver
  keeps a buffer of this size for each socket, also for an idle connection
  of a pool. The send buffer of the system does not count: on the loopback
  interface it is approximately 4 MB.
  """
  @spec set_buffer(term()) :: :ok | {:error, term()}
  def set_buffer(socket) do
    with {:ok, sizes} <- Transport.getopts(socket, [:recbuf, :buffer]) do
      size = min(max(sizes[:recbuf], sizes[:buffer]), @max_buffer)
      Transport.setopts(socket, buffer: size)
    end
  end

  @doc """
  The host of a URL for the header `Host`, and for the pseudo-header field
  `:authority` of HTTP/2: with the brackets of an IPv6 address and with no
  zone ID, and with the port when it is not the default port of the
  scheme.
  """
  @spec host(:http | :https, String.t(), :inet.port_number()) :: String.t()
  def host(scheme, hostname, port) do
    [address | _zone] = String.split(hostname, "%", parts: 2)

    host =
      case :inet.parse_ipv6strict_address(String.to_charlist(address)) do
        {:ok, _address} -> "[" <> address <> "]"
        {:error, _reason} -> hostname
      end

    if URI.default_port(Atom.to_string(scheme)) == port, do: host, else: "#{host}:#{port}"
  end

  @doc """
  Sends a request. The body is `nil`, iodata, or `:stream`: the pieces of
  a body from a stream go with `stream_request_body/3`. The response
  comes as events of `stream/2`.

  A request to a proxy has the absolute form (RFC 9112, section 3.2.2),
  and the header `Proxy-Authorization` of the proxy when the header list
  does not have it.
  """
  @spec request(t(), String.t(), String.t(), [{String.t(), String.t()}], nil | iodata() | :stream) ::
          {:ok, t(), reference()} | {:error, t(), term()}
  def request(%__MODULE__{state: :closed} = conn, _method, _target, _headers, _body),
    do: {:error, conn, error(:closed)}

  def request(%__MODULE__{request: nil} = conn, method, target, headers, body) do
    {target, headers} = forward(conn.proxy, conn.host, target, headers)

    case Request.encode(method, target, headers, conn.host, HTTP.user_agent(), body) do
      {:ok, bytes, framing} -> send_request(conn, bytes, method, body == :stream, framing)
      {:error, reason} -> {:error, conn, error(reason)}
    end
  end

  defp forward(nil, _host, target, headers), do: {target, headers}

  defp forward(proxy, host, target, headers) do
    value = Proxy.authorization(proxy)

    headers =
      if value == nil or Enum.any?(headers, &authorization?/1),
        do: headers,
        else: headers ++ [{"proxy-authorization", value}]

    {"http://" <> host <> target, headers}
  end

  defp authorization?({name, _value}), do: Ascii.downcase(name) == "proxy-authorization"

  defp send_request(conn, bytes, method, stream?, framing) do
    case Transport.send(conn.socket, bytes) do
      :ok ->
        ref = make_ref()
        streaming = if stream?, do: {ref, framing}
        request = %{ref: ref, parser: Response.new(ref, method)}
        {:ok, %{conn | request: request, streaming: streaming}, ref}

      {:error, reason} ->
        {:error, shut(conn), reason}
    end
  end

  @doc "Sends a piece of the request body from a stream, or its end (`:eof`)."
  @spec stream_request_body(t(), reference(), iodata() | :eof) ::
          {:ok, t()} | {:error, t(), term()}
  def stream_request_body(%__MODULE__{state: :closed} = conn, _ref, _data),
    do: {:error, conn, error(:closed)}

  def stream_request_body(%__MODULE__{streaming: {ref, framing}} = conn, ref, data) do
    case Transport.send(conn.socket, Request.chunk(framing, data)) do
      :ok when data == :eof -> {:ok, %{conn | streaming: nil}}
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, shut(conn), reason}
    end
  end

  @doc """
  Takes a message of the socket. Returns the events of the response, or
  `:unknown` for a different message.
  """
  @spec stream(t(), term()) ::
          {:ok, t(), [Response.event()]}
          | {:error, t(), term(), [Response.event()]}
          | :unknown
  def stream(%__MODULE__{socket: socket} = conn, {tag, socket, data})
      when tag in [:tcp, :ssl] do
    case receive_data(conn, data) do
      {:ok, %{mode: :active, state: :open} = conn, events} ->
        case Transport.setopts(socket, active: :once) do
          :ok -> {:ok, conn, events}
          {:error, reason} -> {:error, shut(conn), reason, events}
        end

      result ->
        result
    end
  end

  def stream(%__MODULE__{socket: socket} = conn, {tag, socket})
      when tag in [:tcp_closed, :ssl_closed] do
    conn = shut(conn)

    with %{parser: parser} <- conn.request,
         {:ok, events} <- Response.close(parser) do
      {:ok, %{conn | request: nil}, events}
    else
      _incomplete -> {:error, %{conn | request: nil}, :closed, []}
    end
  end

  def stream(%__MODULE__{socket: socket} = conn, {tag, socket, reason})
      when tag in [:tcp_error, :ssl_error] do
    {:error, shut(conn), reason, []}
  end

  def stream(%__MODULE__{}, _message), do: :unknown

  # Bytes with no request are an error: a response of HTTP/1.1 comes only
  # after a request.
  defp receive_data(%{request: nil} = conn, data),
    do: {:error, shut(conn), error({:unexpected_data, data}), []}

  defp receive_data(%{request: request} = conn, data) do
    case Response.parse(request.parser, data) do
      {:ok, parser, events} ->
        if Response.done?(parser),
          do: finish(%{conn | request: nil}, parser, events),
          else: {:ok, %{conn | request: %{request | parser: parser}}, events}

      {:error, :closed, events} ->
        {:error, shut(%{conn | request: nil}), :closed, events}

      {:error, reason, events} ->
        {:error, shut(%{conn | request: nil}), error(reason), events}
    end
  end

  # After the response, the connection closes, or it waits for the next
  # request. The server sends no bytes before the next request.
  defp finish(conn, parser, events) do
    cond do
      not Response.persistent?(parser) ->
        {:ok, shut(conn), events}

      Response.rest(parser) != "" ->
        {:error, shut(conn), error({:unexpected_data, Response.rest(parser)}), events}

      true ->
        {:ok, conn, events}
    end
  end

  @doc "Tells if the connection is open."
  @spec open?(t(), :read | :write) :: boolean()
  def open?(%__MODULE__{state: state}, _type \\ :write), do: state == :open

  @doc "Closes the connection."
  @spec close(t()) :: {:ok, t()}
  def close(%__MODULE__{} = conn), do: {:ok, shut(conn)}

  defp shut(%{state: :closed} = conn), do: conn

  defp shut(conn) do
    Transport.close(conn.socket)
    %{conn | state: :closed}
  end

  @doc """
  Gives the socket to another process, with its messages in the mailbox:
  see `Web.Socket.Transport.controlling_process/2`.
  """
  @spec controlling_process(t(), pid()) :: {:ok, t()} | {:error, term()}
  def controlling_process(%__MODULE__{} = conn, pid) do
    with :ok <- Transport.controlling_process(conn.socket, pid), do: {:ok, conn}
  end

  @doc """
  Sets the mode of the socket: `:active` gives the next message of the
  socket, and `:passive` gives no message.
  """
  @spec set_mode(t(), :active | :passive) :: {:ok, t()} | {:error, term()}
  def set_mode(%__MODULE__{} = conn, mode) do
    active = if mode == :active, do: :once, else: false
    with :ok <- Transport.setopts(conn.socket, active: active), do: {:ok, %{conn | mode: mode}}
  end

  @doc "The socket of the connection."
  @spec get_socket(t()) :: term()
  def get_socket(%__MODULE__{socket: socket}), do: socket

  @doc "Puts a value in the private data of the connection."
  @spec put_private(t(), atom(), term()) :: t()
  def put_private(%__MODULE__{} = conn, key, value),
    do: %{conn | private: Map.put(conn.private, key, value)}

  @doc "A value of the private data of the connection."
  @spec get_private(t(), atom(), term()) :: term()
  def get_private(%__MODULE__{} = conn, key, default \\ nil),
    do: Map.get(conn.private, key, default)

  @doc """
  The search pattern of the bytes CR, LF, and NUL, for the end of a line
  and for the bytes that a header value cannot have. A compiled pattern
  is 20 times faster than a list, and its compilation is slow: thus it is
  compiled one time, and the processes share it.
  """
  @spec pattern() :: :binary.cp()
  def pattern do
    case :persistent_term.get(@pattern, nil) do
      nil ->
        pattern = :binary.compile_pattern(["\r", "\n", <<0>>])
        :persistent_term.put(@pattern, pattern)
        pattern

      pattern ->
        pattern
    end
  end

  defp error(reason), do: Conn.error(:http1, reason)
end
