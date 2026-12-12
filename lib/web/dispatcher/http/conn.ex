defmodule Web.Dispatcher.HTTP.Conn do
  @moduledoc false

  # A connection of the HTTP client: `Web.Dispatcher.HTTP.HTTP1` for
  # HTTP/1.1, and `Mint.HTTP2` for HTTP/2. `connect/4` opens the socket
  # with `Web.Socket.Transport`, and selects the protocol; each other
  # function goes to the module of the protocol.
  #
  # The cause of an error of the socket is a `%Mint.TransportError{}` with
  # the reason of `Web.Socket.Transport`.

  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Internal.ResourceTiming
  alias Web.Socket.Transport

  @type t :: HTTP1.t() | Mint.HTTP2.t()

  # The key of the connection timing info in the private data of a
  # connection.
  @timing :web_connection_timing

  @doc """
  Opens a connection to a host: a name or an address. The options:

    * `:hostname` (required): the host of the URL, for the header `Host`
      and for the TLS checks.
    * `:protocols`: `[:http1]`, `[:http2]`, or the two (the default).
    * `:mode`: `:active` (the default) or `:passive`.
    * `:transport_opts`: `:timeout`, the time for the connect, and options
      of the socket: options of `:gen_tcp` for `http`, and options of
      `:ssl` for `https`, which come before the setting `:tls_options`.
      The socket has `nodelay: true`, unless an option or the setting
      gives `nodelay: false`.
    * the options of `Mint.HTTP2`, for example `:client_settings`.

  The protocol is the protocol of Mint 1.x for the same options: with TLS,
  ALPN selects HTTP/2 (`h2`) or HTTP/1.1. With no TLS, `[:http2]` is HTTP/2
  with prior knowledge, and the two protocols are HTTP/1.1.

  The connection has its connection timing info in its private data (the
  steps "obtain a connection" and "create a connection" of the Fetch
  Standard): see `timing/1`.
  """
  @spec connect(:http | :https, :inet.ip_address() | String.t(), :inet.port_number(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def connect(scheme, host, port, options) do
    hostname = Keyword.fetch!(options, :hostname)
    protocols = options |> Keyword.get(:protocols, [:http1, :http2]) |> Enum.sort()

    case Transport.connect(host, port, transport_options(scheme, hostname, protocols, options)) do
      {:ok, socket, times} ->
        with {:ok, conn} <- initiate(scheme, socket, hostname, port, protocols, options),
             do: {:ok, put_private(conn, @timing, timing(scheme, conn, times))}

      {:error, reason} ->
        {:error, %Mint.TransportError{reason: reason}}
    end
  end

  # The socket sends each write at once. A request can be more than one
  # write: the head and then each part of a stream body, or the last
  # message of the TLS handshake and then the request. Without the option,
  # a write waits for the acknowledgement of the write before it (the
  # algorithm of Nagle), and the server can hold that acknowledgement for
  # 40 ms.
  @tcp_options [nodelay: true]

  defp transport_options(scheme, hostname, protocols, options) do
    {timeout, transport} = options |> Keyword.get(:transport_opts, []) |> Keyword.pop(:timeout)
    timeout = if timeout == nil, do: [], else: [timeout: timeout]

    case scheme do
      :http ->
        [tcp_options: tcp_options(transport)] ++ timeout

      :https ->
        tls = [tls: true, host: hostname, alpn: alpn(protocols), tls_options: transport]
        tls ++ [tcp_options: @tcp_options] ++ timeout
    end
  end

  # The options of the caller stay first: `:gen_tcp` needs this for the
  # option `:inet_backend`.
  defp tcp_options(transport) do
    if List.keymember?(transport, :nodelay, 0), do: transport, else: transport ++ @tcp_options
  end

  defp alpn([:http2]), do: ["h2"]
  defp alpn([:http1, :http2]), do: ["http/1.1", "h2"]
  defp alpn([:http1]), do: []

  defp initiate(scheme, socket, hostname, port, protocols, options) do
    case protocol(scheme, socket, protocols) do
      :http1 ->
        HTTP1.initiate(scheme, socket, hostname, port, options)

      :http2 ->
        Mint.HTTP2.initiate(scheme, socket, hostname, port, options)

      {:error, reason} ->
        Transport.close(socket)
        {:error, %Mint.TransportError{reason: reason}}
    end
  end

  defp protocol(_scheme, _socket, [:http1]), do: :http1
  defp protocol(:http, _socket, [:http2]), do: :http2
  defp protocol(:http, _socket, _protocols), do: :http1

  # The server selects one of the protocols of the client (RFC 7301,
  # section 3.2), or none. HTTP/2 needs ALPN with TLS (RFC 9113, section
  # 3.2).
  defp protocol(:https, socket, protocols) do
    case Transport.alpn(socket) do
      "h2" -> :http2
      "http/1.1" -> :http1
      nil when protocols != [:http2] -> :http1
      _other -> {:error, :protocol_not_negotiated}
    end
  end

  defp timing(scheme, conn, times) do
    ResourceTiming.connection(
      times.lookup_start,
      times.lookup_end,
      times.connect_start,
      times.connect_end,
      times.secure_start,
      ResourceTiming.alpn(scheme, protocol(conn))
    )
  end

  @doc "The connection timing info of a connection that `connect/4` opened."
  @spec timing(t()) :: ResourceTiming.connection() | nil
  def timing(conn), do: get_private(conn, @timing)

  @doc "The protocol of the connection."
  @spec protocol(t()) :: :http1 | :http2
  def protocol(%HTTP1{}), do: :http1
  def protocol(%Mint.HTTP2{}), do: :http2

  @doc "Sends a request: see `Mint.HTTP.request/5`."
  @spec request(t(), String.t(), String.t(), list(), nil | iodata() | :stream) ::
          {:ok, t(), reference()} | {:error, t(), term()}
  def request(%HTTP1{} = conn, method, target, headers, body),
    do: HTTP1.request(conn, method, target, headers, body)

  def request(conn, method, target, headers, body),
    do: Mint.HTTP2.request(conn, method, target, headers, body)

  @doc "Sends a piece of a request body: see `Mint.HTTP.stream_request_body/3`."
  @spec stream_request_body(t(), reference(), iodata() | :eof) ::
          {:ok, t()} | {:error, t(), term()}
  def stream_request_body(%HTTP1{} = conn, ref, data),
    do: HTTP1.stream_request_body(conn, ref, data)

  def stream_request_body(conn, ref, data), do: Mint.HTTP2.stream_request_body(conn, ref, data)

  @doc "Takes a message of the socket: see `Mint.HTTP.stream/2`."
  @spec stream(t(), term()) :: {:ok, t(), list()} | {:error, t(), term(), list()} | :unknown
  def stream(%HTTP1{} = conn, message), do: HTTP1.stream(conn, message)
  def stream(conn, message), do: Mint.HTTP2.stream(conn, message)

  @doc "Tells if the connection is open."
  @spec open?(t()) :: boolean()
  def open?(%HTTP1{} = conn), do: HTTP1.open?(conn)
  def open?(conn), do: Mint.HTTP2.open?(conn)

  @doc "Closes the connection."
  @spec close(t()) :: {:ok, t()}
  def close(%HTTP1{} = conn), do: HTTP1.close(conn)
  def close(conn), do: Mint.HTTP2.close(conn)

  @doc "Gives the socket to another process."
  @spec controlling_process(t(), pid()) :: {:ok, t()} | {:error, term()}
  def controlling_process(%HTTP1{} = conn, pid), do: HTTP1.controlling_process(conn, pid)
  def controlling_process(conn, pid), do: Mint.HTTP2.controlling_process(conn, pid)

  @doc "Sets the mode of the socket."
  @spec set_mode(t(), :active | :passive) :: {:ok, t()} | {:error, term()}
  def set_mode(%HTTP1{} = conn, mode), do: HTTP1.set_mode(conn, mode)
  def set_mode(conn, mode), do: Mint.HTTP2.set_mode(conn, mode)

  @doc "The socket of the connection."
  @spec get_socket(t()) :: term()
  def get_socket(%HTTP1{} = conn), do: HTTP1.get_socket(conn)
  def get_socket(conn), do: Mint.HTTP2.get_socket(conn)

  @doc "Puts a value in the private data of the connection."
  @spec put_private(t(), atom(), term()) :: t()
  def put_private(%HTTP1{} = conn, key, value), do: HTTP1.put_private(conn, key, value)
  def put_private(conn, key, value), do: Mint.HTTP2.put_private(conn, key, value)

  @doc "A value of the private data of the connection, or `nil`."
  @spec get_private(t(), atom()) :: term()
  def get_private(%HTTP1{} = conn, key), do: HTTP1.get_private(conn, key)
  def get_private(conn, key), do: Mint.HTTP2.get_private(conn, key)
end
