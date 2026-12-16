defmodule Web.Dispatcher.HTTP.Conn do
  @moduledoc false

  # A connection of the HTTP client: `Web.Dispatcher.HTTP.HTTP1` for
  # HTTP/1.1, and `Web.Dispatcher.HTTP.HTTP2` for HTTP/2. `connect/4` opens
  # the socket with `Web.Socket.Transport`, directly or through the proxy
  # of the setting `:proxy` (see `Web.Socket.Proxy`), and selects the
  # protocol; each other function goes to the module of the protocol.
  #
  # Through a proxy, an `https` connection and an `http` connection of
  # HTTP/2 use a tunnel of `CONNECT`. An `http` connection of HTTP/1.1
  # connects to the proxy, and its requests have the absolute form: see
  # `Web.Dispatcher.HTTP.HTTP1.request/5`.
  #
  # The cause of an error of the socket is the reason of
  # `Web.Socket.Transport`, for example `:closed` or `:timeout`. The cause
  # of an error of the protocol has the form of `error/2`.

  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Internal.ResourceTiming
  alias Web.Socket.Proxy
  alias Web.Socket.Transport

  @type t :: HTTP1.t() | HTTP2.t()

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

  With TLS, ALPN selects HTTP/2 (`h2`) or HTTP/1.1. With no TLS, `[:http2]`
  is HTTP/2 with prior knowledge, and the two protocols are HTTP/1.1.

  The connection has its connection timing info in its private data (the
  steps "obtain a connection" and "create a connection" of the Fetch
  Standard): see `timing/1`.
  """
  @spec connect(:http | :https, :inet.ip_address() | String.t(), :inet.port_number(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def connect(scheme, host, port, options) do
    hostname = Keyword.fetch!(options, :hostname)
    protocols = options |> Keyword.get(:protocols, [:http1, :http2]) |> Enum.sort()
    route = Proxy.route(scheme, host, port)
    forward = forward(scheme, protocols, route)

    transport =
      [forward: forward != nil] ++ transport_options(scheme, hostname, protocols, options)

    with {:ok, socket, times} <- Proxy.connect(route, host, port, transport),
         {:ok, conn} <-
           initiate(scheme, socket, hostname, port, protocols, [proxy: forward] ++ options) do
      {:ok, put_private(conn, @timing, timing(scheme, conn, times))}
    end
  end

  # The proxy of an `http` connection of HTTP/1.1 gets the requests: the
  # connection has no tunnel.
  defp forward(:http, protocols, %{} = proxy) when protocols != [:http2], do: proxy
  defp forward(_scheme, _protocols, _route), do: nil

  # Each send has the time limit of the setting `:send_timeout`, unless
  # `:transport_opts` has the option `send_timeout`: see
  # `Web.Socket.Transport`. Through a proxy, the socket to the proxy has
  # the limit.
  defp transport_options(scheme, hostname, protocols, options) do
    {timeout, transport} = options |> Keyword.get(:transport_opts, []) |> Keyword.pop(:timeout)
    timeout = if timeout == nil, do: [], else: [timeout: timeout]
    timeout = [send_timeout: Web.Application.send_timeout()] ++ timeout

    case scheme do
      :http ->
        [tcp_options: transport] ++ timeout

      :https ->
        [tls: true, host: hostname, alpn: alpn(protocols), tls_options: transport] ++ timeout
    end
  end

  defp alpn([:http2]), do: ["h2"]
  defp alpn([:http1, :http2]), do: ["http/1.1", "h2"]
  defp alpn([:http1]), do: []

  defp initiate(scheme, socket, hostname, port, protocols, options) do
    case protocol(scheme, socket, protocols) do
      :http1 ->
        HTTP1.initiate(scheme, socket, hostname, port, options)

      :http2 ->
        HTTP2.initiate(scheme, socket, hostname, port, options)

      {:error, reason} ->
        Transport.close(socket)
        {:error, reason}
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

  @doc """
  The cause of an error of the protocol: the protocol, and the reason of
  its module. An error of the socket has no such form: its cause is the
  reason of `Web.Socket.Transport`.
  """
  @spec error(:http1 | :http2, term()) :: {:http1 | :http2, term()}
  def error(protocol, reason) when protocol in [:http1, :http2], do: {protocol, reason}

  @doc """
  Tells if a cause is an error of the socket: it does not have the form of
  `error/2`.
  """
  @spec socket_error?(term()) :: boolean()
  def socket_error?({protocol, _reason}) when protocol in [:http1, :http2], do: false
  def socket_error?(_reason), do: true

  @doc """
  Tells if the cause of a failed write is a close of the connection: an
  error of the socket that is not the time limit of a send. The time
  limit (`:timeout`) tells that the server does not read: a part of the
  request can be on the network.
  """
  @spec closed?(term()) :: boolean()
  def closed?(:timeout), do: false
  def closed?(reason), do: socket_error?(reason)

  @doc "The connection timing info of a connection that `connect/4` opened."
  @spec timing(t()) :: ResourceTiming.connection() | nil
  def timing(conn), do: get_private(conn, @timing)

  @doc "The protocol of the connection."
  @spec protocol(t()) :: :http1 | :http2
  def protocol(%HTTP1{}), do: :http1
  def protocol(%HTTP2{}), do: :http2

  @doc """
  Sends a request. The body is `nil`, iodata, or `:stream`: the pieces of
  a body from a stream go with `stream_request_body/3`. A connection of
  HTTP/2 also takes `{:stream, length}`, a body of a known length that
  goes in pieces: see `Web.Dispatcher.HTTP.HTTP2.request/5`.
  """
  @spec request(
          t(),
          String.t(),
          String.t(),
          list(),
          nil | iodata() | :stream | {:stream, non_neg_integer()}
        ) :: {:ok, t(), reference()} | {:error, t(), term()}
  def request(%HTTP1{} = conn, method, target, headers, body),
    do: HTTP1.request(conn, method, target, headers, body)

  def request(%HTTP2{} = conn, method, target, headers, body),
    do: HTTP2.request(conn, method, target, headers, body)

  @doc "Sends a piece of a request body from a stream, or its end (`:eof`)."
  @spec stream_request_body(t(), reference(), iodata() | :eof) ::
          {:ok, t()} | {:error, t(), term()}
  def stream_request_body(%HTTP1{} = conn, ref, data),
    do: HTTP1.stream_request_body(conn, ref, data)

  def stream_request_body(%HTTP2{} = conn, ref, data),
    do: HTTP2.stream_request_body(conn, ref, data)

  @doc """
  Takes a message of the socket. Returns the events of the responses, or
  `:unknown` for a different message.
  """
  @spec stream(t(), term()) :: {:ok, t(), list()} | {:error, t(), term(), list()} | :unknown
  def stream(%HTTP1{} = conn, message), do: HTTP1.stream(conn, message)
  def stream(%HTTP2{} = conn, message), do: HTTP2.stream(conn, message)

  @doc "Tells if the connection is open."
  @spec open?(t()) :: boolean()
  def open?(%HTTP1{} = conn), do: HTTP1.open?(conn)
  def open?(%HTTP2{} = conn), do: HTTP2.open?(conn)

  @doc "Closes the connection."
  @spec close(t()) :: {:ok, t()}
  def close(%HTTP1{} = conn), do: HTTP1.close(conn)
  def close(%HTTP2{} = conn), do: HTTP2.close(conn)

  @doc "Gives the socket to another process."
  @spec controlling_process(t(), pid()) :: {:ok, t()} | {:error, term()}
  def controlling_process(%HTTP1{} = conn, pid), do: HTTP1.controlling_process(conn, pid)
  def controlling_process(%HTTP2{} = conn, pid), do: HTTP2.controlling_process(conn, pid)

  @doc "Sets the mode of the socket."
  @spec set_mode(t(), :active | :passive) :: {:ok, t()} | {:error, term()}
  def set_mode(%HTTP1{} = conn, mode), do: HTTP1.set_mode(conn, mode)
  def set_mode(%HTTP2{} = conn, mode), do: HTTP2.set_mode(conn, mode)

  @doc "The socket of the connection."
  @spec get_socket(t()) :: term()
  def get_socket(%HTTP1{} = conn), do: HTTP1.get_socket(conn)
  def get_socket(%HTTP2{} = conn), do: HTTP2.get_socket(conn)

  @doc "Puts a value in the private data of the connection."
  @spec put_private(t(), atom(), term()) :: t()
  def put_private(%HTTP1{} = conn, key, value), do: HTTP1.put_private(conn, key, value)
  def put_private(%HTTP2{} = conn, key, value), do: HTTP2.put_private(conn, key, value)

  @doc "A value of the private data of the connection, or `nil`."
  @spec get_private(t(), atom()) :: term()
  def get_private(%HTTP1{} = conn, key), do: HTTP1.get_private(conn, key)
  def get_private(%HTTP2{} = conn, key), do: HTTP2.get_private(conn, key)
end
