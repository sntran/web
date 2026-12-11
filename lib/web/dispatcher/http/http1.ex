defmodule Web.Dispatcher.HTTP.HTTP1 do
  @moduledoc false

  # A connection of HTTP/1.1 (RFC 9112) of the HTTP client, on a socket of
  # `:gen_tcp` or `:ssl` that `Web.Dispatcher.HTTP.Transport` opened. The
  # functions are the functions of `Mint.HTTP` that the HTTP client uses,
  # with the same results and the same errors: see
  # `Web.Dispatcher.HTTP.Conn`.
  #
  # The connection sends one request at a time: a new request waits for
  # the end of the previous response, as the HTTP client does. The bytes
  # of a request come from `Web.Dispatcher.HTTP.HTTP1.Request`, and the
  # events of a response from `Web.Dispatcher.HTTP.HTTP1.Response`.
  #
  # The errors are `%Mint.TransportError{}` for the socket, and
  # `%Mint.HTTPError{}` with this module for the protocol: the reasons are
  # the reasons of `Mint.HTTP1` where the cause is the same.

  alias Web.Dispatcher.HTTP.HTTP1.Request
  alias Web.Dispatcher.HTTP.HTTP1.Response

  # The value of the header `User-Agent` of a request that does not have
  # it: the value that Mint sends, thus a server sees no change.
  _ = Application.load(:mint)
  @user_agent "mint/#{Application.spec(:mint, :vsn)}"

  @pattern {__MODULE__, :pattern}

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
    private: %{}
  ]

  @type t :: %__MODULE__{}

  @doc """
  A connection on an open socket. `hostname` and `port` give the header
  `Host`. The option `:mode` is `:active` (the default) or `:passive`.
  The socket closes when the connection cannot start.
  """
  @spec initiate(:http | :https, term(), String.t(), :inet.port_number(), keyword()) ::
          {:ok, t()} | {:error, Mint.TransportError.t()}
  def initiate(scheme, socket, hostname, port, options) do
    transport = if scheme == :https, do: :ssl, else: :gen_tcp
    mode = Keyword.get(options, :mode, :active)

    # The buffer of the socket is as large as its buffers of the system, as
    # in Mint: a read then takes the data of the system in one call.
    with {:ok, sizes} <- getopts(transport, socket, [:sndbuf, :recbuf, :buffer]),
         :ok <- setopts(transport, socket, buffer: sizes |> Keyword.values() |> Enum.max()),
         :ok <- if(mode == :active, do: setopts(transport, socket, active: :once), else: :ok) do
      conn = %__MODULE__{socket: socket, transport: transport, host: host(scheme, hostname, port)}
      {:ok, %{conn | mode: mode}}
    else
      {:error, reason} ->
        transport.close(socket)
        {:error, %Mint.TransportError{reason: reason}}
    end
  end

  # The host of the URL, with the brackets of an IPv6 address and with no
  # zone ID, and the port when it is not the default port of the scheme.
  defp host(scheme, hostname, port) do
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
  """
  @spec request(t(), String.t(), String.t(), [{String.t(), String.t()}], nil | iodata() | :stream) ::
          {:ok, t(), reference()} | {:error, t(), Exception.t()}
  def request(%__MODULE__{state: :closed} = conn, _method, _target, _headers, _body),
    do: {:error, conn, error(:closed)}

  def request(%__MODULE__{request: nil} = conn, method, target, headers, body) do
    case Request.encode(method, target, headers, conn.host, @user_agent, body) do
      {:ok, bytes, framing} -> send_request(conn, bytes, method, body == :stream, framing)
      {:error, reason} -> {:error, conn, error(reason)}
    end
  end

  defp send_request(conn, bytes, method, stream?, framing) do
    case conn.transport.send(conn.socket, bytes) do
      :ok ->
        ref = make_ref()
        streaming = if stream?, do: {ref, framing}
        request = %{ref: ref, parser: Response.new(ref, method)}
        {:ok, %{conn | request: request, streaming: streaming}, ref}

      {:error, reason} ->
        {:error, shut(conn), transport_error(reason)}
    end
  end

  @doc "Sends a piece of the request body from a stream, or its end (`:eof`)."
  @spec stream_request_body(t(), reference(), iodata() | :eof) ::
          {:ok, t()} | {:error, t(), Exception.t()}
  def stream_request_body(%__MODULE__{state: :closed} = conn, _ref, _data),
    do: {:error, conn, error(:closed)}

  def stream_request_body(%__MODULE__{streaming: {ref, framing}} = conn, ref, data) do
    case conn.transport.send(conn.socket, Request.chunk(framing, data)) do
      :ok when data == :eof -> {:ok, %{conn | streaming: nil}}
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, shut(conn), transport_error(reason)}
    end
  end

  @doc """
  Takes a message of the socket. Returns the events of the response, or
  `:unknown` for a different message.
  """
  @spec stream(t(), term()) ::
          {:ok, t(), [Response.event()]}
          | {:error, t(), Exception.t(), [Response.event()]}
          | :unknown
  def stream(%__MODULE__{socket: socket} = conn, {tag, socket, data})
      when tag in [:tcp, :ssl] do
    case receive_data(conn, data) do
      {:ok, %{mode: :active, state: :open} = conn, events} ->
        case setopts(conn.transport, socket, active: :once) do
          :ok -> {:ok, conn, events}
          {:error, reason} -> {:error, shut(conn), transport_error(reason), events}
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
      _incomplete -> {:error, %{conn | request: nil}, transport_error(:closed), []}
    end
  end

  def stream(%__MODULE__{socket: socket} = conn, {tag, socket, reason})
      when tag in [:tcp_error, :ssl_error] do
    {:error, shut(conn), transport_error(reason), []}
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
        {:error, shut(%{conn | request: nil}), transport_error(:closed), events}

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
    conn.transport.close(conn.socket)
    %{conn | state: :closed}
  end

  @doc """
  Gives the socket to another process. A TLS socket gives its messages in
  the mailbox to the process also, as in Mint: `:ssl` does not move them.
  """
  @spec controlling_process(t(), pid()) :: {:ok, t()} | {:error, Mint.TransportError.t()}
  def controlling_process(%__MODULE__{transport: :gen_tcp} = conn, pid) do
    case :gen_tcp.controlling_process(conn.socket, pid) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, transport_error(reason)}
    end
  end

  def controlling_process(%__MODULE__{socket: socket} = conn, pid) do
    with {:ok, [active: active]} <- :ssl.getopts(socket, [:active]),
         :ok <- :ssl.setopts(socket, active: false),
         :ok <- forward(socket, pid),
         :ok <- :ssl.controlling_process(socket, pid),
         :ok <- if(active == :once, do: :ssl.setopts(socket, active: :once), else: :ok) do
      {:ok, conn}
    else
      {:error, reason} -> {:error, transport_error(reason)}
    end
  end

  defp forward(socket, pid) do
    receive do
      {:ssl, ^socket, _data} = message ->
        send(pid, message)
        forward(socket, pid)

      {:ssl_error, ^socket, reason} ->
        {:error, reason}

      {:ssl_closed, ^socket} ->
        {:error, :closed}
    after
      0 -> :ok
    end
  end

  @doc """
  Sets the mode of the socket: `:active` gives the next message of the
  socket, and `:passive` gives no message.
  """
  @spec set_mode(t(), :active | :passive) :: {:ok, t()} | {:error, Mint.TransportError.t()}
  def set_mode(%__MODULE__{} = conn, mode) do
    active = if mode == :active, do: :once, else: false

    case setopts(conn.transport, conn.socket, active: active) do
      :ok -> {:ok, %{conn | mode: mode}}
      {:error, reason} -> {:error, transport_error(reason)}
    end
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

  @doc "The message of an error of the protocol, for `Mint.HTTPError.message/1`."
  @spec format_error(term()) :: String.t()
  def format_error(:closed), do: "the connection is closed"
  def format_error({:unexpected_data, data}), do: "received unexpected data: " <> inspect(data)
  def format_error(:invalid_status_line), do: "invalid status line"
  def format_error(:invalid_header), do: "invalid header"
  def format_error(:invalid_trailer_header), do: "invalid trailer header"
  def format_error(:invalid_chunk_size), do: "invalid chunk size"
  def format_error(:missing_crlf_after_chunk), do: "missing CRLF after chunk"

  def format_error({:response_line_too_long, max}),
    do: "the response line is larger than #{max} bytes"

  def format_error({:max_header_list_size_exceeded, max}),
    do: "the response header or trailer section is larger than #{max} bytes"

  def format_error(:transfer_encoding_and_content_length),
    do: "the response has both a Transfer-Encoding header and a Content-Length header"

  def format_error({:invalid_content_length_header, value}),
    do: "invalid Content-Length header: #{inspect(value)}"

  def format_error(:empty_token_list),
    do: "header should contain a list of values, but it doesn't"

  def format_error({:invalid_token_list, value}),
    do: "header contains invalid tokens: #{inspect(value)}"

  def format_error({:invalid_request_method, method}),
    do: "invalid request method: #{inspect(method)}"

  def format_error({:invalid_request_target, target}),
    do: "invalid request target: #{inspect(target)}"

  def format_error({:invalid_header_name, name}), do: "invalid header name: #{inspect(name)}"

  def format_error({:invalid_header_value, name, value}),
    do:
      "invalid value for header (NUL, CR, and LF are not allowed) #{inspect(name)}: #{inspect(value)}"

  defp error(reason), do: %Mint.HTTPError{module: __MODULE__, reason: reason}
  defp transport_error(reason), do: %Mint.TransportError{reason: reason}

  defp getopts(:gen_tcp, socket, options), do: :inet.getopts(socket, options)
  defp getopts(:ssl, socket, options), do: :ssl.getopts(socket, options)

  defp setopts(:gen_tcp, socket, options), do: :inet.setopts(socket, options)
  defp setopts(:ssl, socket, options), do: :ssl.setopts(socket, options)
end
