defmodule Web.Dispatcher.HTTP.Conn do
  @moduledoc false

  # A connection of the HTTP client: `Web.Dispatcher.HTTP.HTTP1` for
  # HTTP/1.1, and `Mint.HTTP2` for HTTP/2. `connect/4` opens the socket and
  # selects the protocol; each other function goes to the module of the
  # protocol.

  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Dispatcher.HTTP.Transport

  @type t :: HTTP1.t() | Mint.HTTP2.t()

  @doc """
  Opens a connection. The options:

    * `:hostname` (required): the host of the URL, for the header `Host`
      and for the TLS checks.
    * `:protocols`: `[:http1]`, `[:http2]`, or the two (the default).
    * `:mode`: `:active` (the default) or `:passive`.
    * `:transport_opts`: the options of the socket and of TLS, see
      `Web.Dispatcher.HTTP.Transport.connect/5`.
    * the options of `Mint.HTTP2`, for example `:client_settings`.

  The protocol is the protocol of Mint 1.x for the same options: with TLS,
  ALPN selects HTTP/2 (`h2`) or HTTP/1.1. With no TLS, `[:http2]` is HTTP/2
  with prior knowledge, and the two protocols are HTTP/1.1.
  """
  @spec connect(:http | :https, :inet.ip_address() | String.t(), :inet.port_number(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def connect(scheme, address, port, options) do
    hostname = Keyword.fetch!(options, :hostname)
    protocols = options |> Keyword.get(:protocols, [:http1, :http2]) |> Enum.sort()
    transport = Keyword.get(options, :transport_opts, [])

    transport =
      case alpn(scheme, protocols) do
        nil -> transport
        alpn -> Keyword.put(transport, :alpn_advertised_protocols, alpn)
      end

    with {:ok, socket} <- Transport.connect(scheme, address, hostname, port, transport) do
      case protocol(scheme, socket, protocols) do
        :http1 ->
          HTTP1.initiate(scheme, socket, hostname, port, options)

        :http2 ->
          Mint.HTTP2.initiate(scheme, socket, hostname, port, options)

        {:error, reason} ->
          :ssl.close(socket)
          {:error, %Mint.TransportError{reason: reason}}
      end
    end
  end

  defp alpn(:https, [:http2]), do: ["h2"]
  defp alpn(:https, [:http1, :http2]), do: ["http/1.1", "h2"]
  defp alpn(_scheme, _protocols), do: nil

  defp protocol(_scheme, _socket, [:http1]), do: :http1
  defp protocol(:http, _socket, [:http2]), do: :http2
  defp protocol(:http, _socket, _protocols), do: :http1

  # The server selects one of the protocols of the client (RFC 7301,
  # section 3.2), or none. HTTP/2 needs ALPN with TLS (RFC 9113, section
  # 3.2).
  defp protocol(:https, socket, protocols) do
    case :ssl.negotiated_protocol(socket) do
      {:ok, "h2"} -> :http2
      {:ok, "http/1.1"} -> :http1
      {:error, :protocol_not_negotiated} when protocols != [:http2] -> :http1
      {:error, reason} -> {:error, reason}
    end
  end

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
