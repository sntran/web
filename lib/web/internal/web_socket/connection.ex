defmodule Web.Internal.WebSocket.Connection do
  @moduledoc false

  # The transport of a WebSocket: a new TCP or TLS connection, with the
  # opening handshake of HTTP/1.1. The engine (`Web.Internal.WebSocket`)
  # uses the transport only through this module:
  #
  #   * `start/2` - starts the connection. The engine gets one message:
  #     `{ref, {:open, socket, result}}` or `{ref, {:error, reason}}`. Then
  #     `opened/2` gives the socket to the connection.
  #   * `write/3` - sends bytes. `done` tells what occurs when the bytes
  #     left the process: see `complete/4`.
  #   * `read/1` - asks for the next bytes: one message `{:data, bytes}`
  #     of `event/2`.
  #   * `event/2` - the meaning of a message for the engine: `{:data,
  #     bytes}`, `:closed` (the server closed the connection), `{:error,
  #     reason}`, `{:done, tag}`, or `:unknown`.
  #   * `close/1` - closes the connection and stops its process.
  #
  # This boundary has the form of the HTTP/2 stream of RFC 8441
  # (`Web.Dispatcher.HTTP.Tunnel`): bytes in after a request (a credit),
  # bytes out with an acknowledgement, the end of the server side, and an
  # error.
  #
  # ## The process
  #
  # The connect, the TLS handshake, and the wait for the response are
  # blocking calls of Erlang/OTP. They run in a linked process, the
  # connector, thus the engine always answers, also a `close/3` during the
  # connect. At the end of the handshake, the connector gives the socket to
  # the engine, which reads it.
  #
  # Then the same process is the writer: it sends the frames that the
  # engine encoded. A send to a slow peer waits until the operating system
  # takes the bytes: the writer waits, and the engine continues to read.
  # `Web.Socket` writes in the same way, in the worker of its writable
  # stream. The writer sends the bytes in the sequence of the messages of
  # the engine.
  #
  # ## The time limits
  #
  # The connect, the proxy, and the TLS handshake have the time of the
  # setting `connect_timeout` (see `Web.Socket.Proxy.connect/4`). The
  # response has the time of the setting `receive_timeout` from the send
  # of the request. An open connection has no time limit.

  alias Web.Dispatcher.HTTP.HTTP1.Response
  alias Web.Internal.WebSocket.Handshake
  alias Web.Socket.Proxy
  alias Web.Socket.Transport

  @default_receive_timeout 300_000

  @type t :: %{pid: pid(), ref: reference(), socket: Transport.socket() | nil}

  @typedoc """
  The step after a write: `nil`, `{:sent, cells, index, bytes}` (the
  writer subtracts the bytes from the `:atomics` cell when the send
  succeeded), `{:reply, from}` (the writer answers the call of a writable
  stream), or `{:notify, tag}` (the engine gets `{:done, tag}` from
  `event/2`).
  """
  @type done ::
          nil
          | {:sent, :atomics.atomics_ref(), pos_integer(), non_neg_integer()}
          | {:reply, GenServer.from()}
          | {:notify, term()}

  # ---------------------------------------------------------------------------
  # The functions of the engine
  # ---------------------------------------------------------------------------

  @doc """
  Starts the connection to the URL with the subprotocols. The process
  that calls the function is the engine: it gets the result.
  """
  @spec start(Web.URL.t(), [String.t()]) :: t()
  def start(url, protocols) do
    engine = self()
    ref = make_ref()
    pid = spawn_link(fn -> connect(engine, ref, url, protocols) end)
    %{pid: pid, ref: ref, socket: nil}
  end

  @doc "The connection after the message `{:open, socket, result}`."
  @spec opened(t(), Transport.socket()) :: t()
  def opened(conn, socket), do: %{conn | socket: socket}

  @doc "Sends bytes in the writer."
  @spec write(t(), iodata(), done()) :: :ok
  def write(conn, data, done) do
    send(conn.pid, {conn.ref, :write, data, done})
    :ok
  end

  @doc "Asks for the next bytes of the server."
  @spec read(t()) :: :ok
  def read(conn) do
    _result = Transport.setopts(conn.socket, active: :once)
    :ok
  end

  @doc "The meaning of a message for the engine."
  @spec event(t(), term()) ::
          {:data, binary()} | :closed | {:error, term()} | {:done, term()} | :unknown
  def event(%{socket: socket}, {kind, socket, data}) when kind in [:tcp, :ssl],
    do: {:data, data}

  def event(%{socket: socket}, {kind, socket}) when kind in [:tcp_closed, :ssl_closed],
    do: :closed

  def event(%{socket: socket}, {kind, socket, reason}) when kind in [:tcp_error, :ssl_error],
    do: {:error, reason}

  def event(%{ref: ref}, {ref, {:write_error, reason}}), do: {:error, reason}
  def event(%{ref: ref}, {ref, {:done, tag}}), do: {:done, tag}
  def event(%{pid: pid}, {:EXIT, pid, reason}) when reason != :normal, do: {:error, reason}
  def event(_conn, _message), do: :unknown

  @doc "Closes the connection, and stops the process of the connection."
  @spec close(t()) :: :ok
  def close(conn) do
    Process.unlink(conn.pid)
    Process.exit(conn.pid, :kill)
    if conn.socket, do: Transport.close(conn.socket)
    :ok
  end

  # ---------------------------------------------------------------------------
  # The connector
  # ---------------------------------------------------------------------------

  defp connect(engine, ref, url, protocols) do
    case handshake(engine, url, protocols) do
      {:ok, socket, result} ->
        send(engine, {ref, {:open, socket, result}})
        write_loop(engine, ref, socket, true)

      {:error, reason} ->
        send(engine, {ref, {:error, reason}})
    end
  end

  # The steps "obtain a WebSocket connection" and "establish a WebSocket
  # connection". A TLS connection offers only HTTP/1.1 with ALPN. The proxy
  # of `ws:` is the proxy of `http:`, and the proxy of `wss:` the proxy of
  # `https:`: the connection through a proxy is always a tunnel (RFC
  # 6455, section 4.1). At the end, the engine owns the socket.
  defp handshake(engine, url, protocols) do
    {scheme, host, port} = Handshake.target(url)
    key = Handshake.key()
    options = if scheme == :https, do: [tls: true, host: host, alpn: ["http/1.1"]], else: []

    with {:ok, request} <- Handshake.request(url, protocols, key),
         {:ok, socket, _times} <-
           Proxy.connect(Proxy.route(scheme, host, port), host, port, options) do
      with {:ok, result} <- response(socket, request, key, protocols),
           :ok <- Transport.controlling_process(socket, engine, :passive) do
        {:ok, socket, result}
      else
        {:error, reason} ->
          Transport.close(socket)
          {:error, reason}
      end
    end
  end

  defp response(socket, request, key, protocols) do
    deadline = deadline(Application.get_env(:web, :receive_timeout, @default_receive_timeout))

    with :ok <- Transport.send(socket, request),
         do:
           read_response(socket, Response.new(make_ref(), "GET"), nil, deadline, {key, protocols})
  end

  # The bytes after the response are frames of the server: the result
  # keeps them.
  defp read_response(socket, parser, status, deadline, {key, protocols} = request) do
    with {:ok, data} <- Transport.recv(socket, 0, remaining(deadline)),
         {:ok, parser, events} <- parse(parser, data) do
      case Handshake.final(events, status) do
        {:final, status, headers} ->
          result(parser, Handshake.validate(status, headers, key, protocols))

        {:wait, status} ->
          read_response(socket, parser, status, deadline, request)
      end
    end
  end

  defp result(parser, {:ok, result}), do: {:ok, Map.put(result, :rest, Response.rest(parser))}
  defp result(_parser, error), do: error

  defp parse(parser, data) do
    case Response.parse(parser, data) do
      {:ok, parser, events} -> {:ok, parser, events}
      {:error, reason, _events} -> {:error, reason}
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # ---------------------------------------------------------------------------
  # The writer
  # ---------------------------------------------------------------------------

  # After a failed send, the writer sends no more bytes: the engine got
  # the error, and closes the connection.
  defp write_loop(engine, ref, socket, ok?) do
    receive do
      {^ref, :write, data, done} ->
        ok? = ok? and send_bytes(engine, ref, socket, data)
        complete(done, ok?, engine, ref)
        write_loop(engine, ref, socket, ok?)
    end
  end

  defp send_bytes(engine, ref, socket, data) do
    case Transport.send(socket, data) do
      :ok ->
        true

      {:error, reason} ->
        send(engine, {ref, {:write_error, reason}})
        false
    end
  end

  # The bytes of `send/2` stay in `bufferedAmount` when they did not leave
  # the process. A write of a writable stream completes in each case: the
  # engine errors the stream when the connection fails.
  defp complete(nil, _ok?, _engine, _ref), do: :ok

  defp complete({:sent, cells, index, bytes}, true, _engine, _ref),
    do: :atomics.sub(cells, index, bytes)

  defp complete({:sent, _cells, _index, _bytes}, false, _engine, _ref), do: :ok
  defp complete({:reply, from}, _ok?, _engine, _ref), do: GenServer.reply(from, :ok)
  defp complete({:notify, tag}, _ok?, engine, ref), do: send(engine, {ref, {:done, tag}})
end
