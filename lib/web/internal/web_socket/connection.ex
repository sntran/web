defmodule Web.Internal.WebSocket.Connection do
  @moduledoc false

  # The transport of a WebSocket: a new TCP or TLS connection with the
  # opening handshake of HTTP/1.1, or a tunnel of the extended CONNECT of
  # RFC 8441 on the shared HTTP/2 connection of the origin. The engine
  # (`Web.Internal.WebSocket`) uses the transport only through this
  # module:
  #
  #   * `start/2` - starts the connection. The engine gets the result as
  #     a message: `{ref, {:open, socket, result}}` or `{ref, {:error,
  #     reason}}` for HTTP/1.1, and `{:open, result}` of `event/2` for a
  #     tunnel. After `{:open, socket, result}`, `opened/2` gives the socket
  #     to the connection.
  #   * `write/3` - sends bytes. `done` tells what occurs when the bytes
  #     left the process: see `complete/4`.
  #   * `read/1` - asks for the next bytes: one message `{:data, bytes}`
  #     of `event/2`.
  #   * `event/2` - the meaning of a message for the engine: `{:open,
  #     result}`, `{:data, bytes}`, `:closed` (the server closed the
  #     connection), `{:error, reason}`, `{:done, tag}`, or `:unknown`.
  #   * `close/1` - closes the connection and stops its process.
  #
  # `write/3`, `read/1`, and `event/2` give the new connection: a tunnel
  # keeps its state in it.
  #
  # ## The choice of the transport
  #
  # The setting `:http_protocols` selects the transport, as for `fetch`:
  #
  #   * `[:http1]` (the default): HTTP/1.1.
  #   * `[:http2]`: a tunnel. `ws:` uses HTTP/2 with no TLS (prior
  #     knowledge), and `wss:` uses TLS with ALPN `h2`. The setting
  #     `:proxy` applies as for `fetch`.
  #   * `[:http1, :http2]`: a tunnel only when the origin has a shared
  #     HTTP/2 connection already (`Web.Dispatcher.HTTP.Multiplex.lookup/1`),
  #     else HTTP/1.1. A `fetch` of the origin makes the shared connection
  #     when the server selects HTTP/2 with ALPN. Chrome does the same: it
  #     uses an open HTTP/2 connection of the origin when the server sent
  #     SETTINGS_ENABLE_CONNECT_PROTOCOL, else a new HTTP/1.1 connection.
  #
  # A server whose first SETTINGS frame did not have
  # SETTINGS_ENABLE_CONNECT_PROTOCOL with the value 1 gives the error
  # `:no_extended_connect`: the handshake then goes on HTTP/1.1, on a new
  # connection. A server that did not process the tunnel (the errors
  # `{:http2, :unprocessed}`, `{:http2, :refused}`, and
  # `{:http2, {:server_closed_request, :refused_stream}}`, or the stop of
  # the process of the connection with the reason `:normal` or `:noproc`)
  # gets one new attempt, with the same choice of the transport. A second
  # refusal fails the connection: the library does not open tunnels with
  # no limit (see `Web.Dispatcher.HTTP.Tunnel`).
  #
  # ## The bad ports
  #
  # The opening handshake is a fetch (the WebSockets Standard, "establish
  # a WebSocket connection"): a URL with a bad port of the Fetch Standard
  # (`Web.Dispatcher.HTTP.bad_port?/1`) fails the connection with the
  # error `:bad_port`, with no connect. The check is for the port of the
  # URL, also through a proxy. The connector gives the error, thus the
  # engine gets it as a message, as each other error of the handshake.
  #
  # ## The credentials of the URL
  #
  # The steps "HTTP-network-or-cache fetch" of the Fetch Standard apply:
  # the first request has no `Authorization`. The request of the
  # WebSockets Standard does not set the flag "use-URL-credentials", thus
  # for a response with the status 401 the Fetch Standard asks the user
  # for a user name and a password. A library has no user to ask: the
  # user and the password of the URL are the answer. For a URL with a user
  # or a password, the 401 thus gives one new request with `Authorization:
  # Basic` and the user and the password of the URL (the "authentication
  # fetch", see `Web.Socket.Proxy.credentials/1`). A second 401 fails the
  # connection. On HTTP/2, the new request goes on a new tunnel, with the
  # same choice of the transport. The new attempt of a tunnel that the
  # server did not process, and the HTTP/1.1 of a server with no extended
  # CONNECT, keep the field. No error and no log has the password.
  #
  # The steps do not examine the scheme: the WebSockets Standard changes
  # `ws` to `http`, and the Fetch Standard sends the credentials of an
  # `http:` URL in the authentication fetch. Thus on `ws:` the field goes
  # as cleartext. The documentation tells the user to put credentials only
  # in a `wss:` URL. Node.js 22 (undici) does no authentication fetch: it
  # does not send the credentials of the URL.
  #
  # On HTTP/1.1, the new request goes on the connection of the 401 when
  # the connection can take it, as in a browser: the 401 is persistent (no
  # `Connection: close`), its body has a `Content-Length` or the chunked
  # coding, and the connector reads all of its body, 64 KiB at most. Else
  # the new request goes on a new connection. The server can close a kept
  # connection before the new request or before its response: a socket
  # error before the first byte of the response then gives the new request
  # on a new connection, one time.
  #
  # ## The tunnel
  #
  # The engine is the owner of the tunnel: it gets the messages of the
  # tunnel, and `event/2` gives their meaning. A final response with the
  # status 200 has only the checks of `Sec-WebSocket-Protocol` and
  # `Sec-WebSocket-Extensions` (RFC 8441, section 5): there is no key and
  # no accept value. Each other status fails the connection.
  #
  # `read/1` gives back to the server the bytes that the engine took since
  # the last read: the credit of the tunnel. Thus a WebSocketStream with a
  # full queue holds one window of the stream at most (4 MiB). The writes
  # go in their sequence: each `:sent` of the tunnel runs the next done
  # step of the queue `sent`. The END_STREAM flag of the client goes only
  # in `close/1`, after the last write: the engine writes nothing after
  # its close frame.
  #
  # ## The process
  #
  # The connect, the TLS handshake, and the wait for the response of
  # HTTP/1.1 are blocking calls of Erlang/OTP. They run in a linked
  # process, the connector, thus the engine always answers, also a
  # `close/3` during the connect. At the end of the handshake, the
  # connector gives the socket to the engine, which reads it.
  #
  # Then the same process is the writer: it sends the frames that the
  # engine encoded. A send to a slow peer waits until the operating system
  # takes the bytes: the writer waits, and the engine continues to read.
  # `Web.Socket` writes in the same way, in the worker of its writable
  # stream. The writer sends the bytes in the sequence of the messages of
  # the engine.
  #
  # A tunnel has no process of its own: the process of the shared
  # connection sends the bytes.
  #
  # ## The time limits
  #
  # The connect, the proxy, and the TLS handshake have the time of the
  # setting `connect_timeout` (see `Web.Socket.Proxy.connect/4`). Each
  # send of the connector and of the writer has the time of the setting
  # `send_timeout`, as a send of `fetch`: a server that does not read
  # fails the connection. The response has one time limit from the send of
  # the request: the shorter of the settings `receive_timeout` and
  # `headers_timeout`. An interim response (1xx) or a part of the head
  # does not start it again: the handshake waits for one final head. The
  # body of a 401 and the request of an authentication fetch have the rest
  # of the same time: a new connect has the time of `connect_timeout`. For
  # a tunnel, the engine has the timer of the response: it starts at the
  # start of the tunnel, and each new attempt and the authentication fetch
  # keep it. The error at the end of the time is `:headers_timeout` or
  # `:timeout`: the reason of the shorter setting. An open connection has
  # no time limit for a read.

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.HTTP1.Response
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Tunnel
  alias Web.Internal.WebSocket.Handshake
  alias Web.Socket.Proxy
  alias Web.Socket.Transport

  @default_receive_timeout 300_000

  # The largest body of a 401 that the connector reads to its end, for the
  # request of the authentication fetch on the same connection: see
  # `drain/4`.
  @max_drain 65_536

  @typedoc "A connection of HTTP/1.1: its connector and writer, and the socket after the open."
  @type http1 :: %{pid: pid(), ref: reference(), socket: Transport.socket() | nil}

  @typedoc """
  A tunnel: the handle, the handle again after the open (`socket`), the
  URL and the subprotocols for a new attempt, the number of attempts,
  `true` for the request of an authentication fetch, the bytes that the
  engine took since the last credit, the done steps of the writes, and
  the timer of the response.
  """
  @type tunnel :: %{
          tunnel: Tunnel.t(),
          socket: Tunnel.t() | nil,
          url: Web.URL.t(),
          protocols: [String.t()],
          attempts: 1 | 2,
          authentication: boolean(),
          taken: non_neg_integer(),
          sent: :queue.queue(done()),
          timer: reference() | nil
        }

  @type t :: http1() | tunnel()

  @typedoc """
  The step after a write: `{:sent, cells, index, bytes}` (the writer
  subtracts the bytes from the `:atomics` cell when the send succeeded),
  `{:reply, from}` (the writer answers the call of a writable stream), or
  `{:notify, tag}` (the engine gets `{:done, tag}` from `event/2`).
  """
  @type done ::
          {:sent, :atomics.atomics_ref(), pos_integer(), non_neg_integer()}
          | {:reply, GenServer.from()}
          | {:notify, term()}

  @typedoc "The meaning of a message for the engine."
  @type event ::
          {:open, Handshake.result()}
          | {:data, binary()}
          | :closed
          | {:error, term()}
          | {:done, term()}
          | :unknown

  # ---------------------------------------------------------------------------
  # The functions of the engine
  # ---------------------------------------------------------------------------

  @doc """
  Starts the connection to the URL with the subprotocols. The process
  that calls the function is the engine: it gets the result.
  """
  @spec start(Web.URL.t(), [String.t()]) :: t()
  def start(url, protocols) do
    case transport(url) do
      {:tunnel, connection} -> open_tunnel(url, protocols, connection, 1, false, timer())
      :http1 -> start_http1(url, protocols, false)
    end
  end

  defp start_http1(url, protocols, authentication) do
    engine = self()
    ref = make_ref()
    pid = spawn_link(fn -> connect(engine, ref, url, protocols, authentication) end)
    %{pid: pid, ref: ref, socket: nil}
  end

  # The choice of the transport: see above. The connector gives the error
  # of a bad port.
  defp transport(url) do
    origin = Handshake.target(url)
    bad_port? = HTTP.bad_port?(url)

    case Web.Application.http_protocols() do
      _protocols when bad_port? -> :http1
      [:http2] -> {:tunnel, origin}
      [:http1, :http2] -> if pid = Multiplex.lookup(origin), do: {:tunnel, pid}, else: :http1
      [:http1] -> :http1
    end
  end

  defp open_tunnel(url, protocols, connection, attempts, authentication, timer) do
    headers = Handshake.tunnel_headers(protocols, credentials(url, authentication))
    tunnel = Tunnel.open(connection, Handshake.path(url), "websocket", headers)

    %{
      tunnel: tunnel,
      socket: nil,
      url: url,
      protocols: protocols,
      attempts: attempts,
      authentication: authentication,
      taken: 0,
      sent: :queue.new(),
      timer: timer
    }
  end

  # The credentials of the URL for the request of an authentication fetch.
  defp credentials(url, true), do: Proxy.credentials(url)
  defp credentials(_url, false), do: nil

  defp timer do
    case limit_time() do
      {:infinity, _reason} -> nil
      {time, reason} -> :erlang.start_timer(time, self(), {__MODULE__, reason})
    end
  end

  # The time limit of the response, and the reason of the failure at its
  # end: the shorter of the two settings. With the same time, the reason
  # is `:headers_timeout`. `:infinity` is larger than each integer in the
  # term order.
  defp limit_time do
    Enum.min([
      {Web.Application.headers_timeout(), :headers_timeout},
      {Application.get_env(:web, :receive_timeout, @default_receive_timeout), :timeout}
    ])
  end

  @doc "The connection after the message `{:open, socket, result}`."
  @spec opened(http1(), Transport.socket()) :: http1()
  def opened(conn, socket), do: %{conn | socket: socket}

  @doc "Sends bytes in the writer, or on the tunnel."
  @spec write(t(), iodata(), done()) :: t()
  def write(%{tunnel: tunnel} = conn, data, done) do
    :ok = Tunnel.write(tunnel, data)
    %{conn | sent: :queue.in(done, conn.sent)}
  end

  def write(conn, data, done) do
    send(conn.pid, {conn.ref, :write, data, done})
    conn
  end

  @doc "Asks for the next bytes of the server."
  @spec read(t()) :: t()
  def read(%{tunnel: tunnel} = conn) do
    :ok = Tunnel.credit(tunnel, conn.taken)
    %{conn | taken: 0}
  end

  def read(conn) do
    _result = Transport.setopts(conn.socket, active: :once)
    conn
  end

  @doc "The meaning of a message for the engine, and the new connection."
  @spec event(t(), term()) :: {event(), t()}
  def event(%{tunnel: %Tunnel{tag: tag}} = conn, {tag, message}), do: tunnel(conn, message)

  def event(%{tunnel: %Tunnel{tag: tag}} = conn, {:DOWN, tag, :process, _pid, reason}),
    do: down(conn, reason)

  def event(%{timer: timer} = conn, {:timeout, timer, {__MODULE__, reason}})
      when timer != nil,
      do: {{:error, reason}, %{conn | timer: nil}}

  def event(%{socket: socket} = conn, {kind, socket, data}) when kind in [:tcp, :ssl],
    do: {{:data, data}, conn}

  def event(%{socket: socket} = conn, {kind, socket}) when kind in [:tcp_closed, :ssl_closed],
    do: {:closed, conn}

  def event(%{socket: socket} = conn, {kind, socket, reason})
      when kind in [:tcp_error, :ssl_error],
      do: {{:error, reason}, conn}

  def event(%{ref: ref} = conn, {ref, {:write_error, reason}}), do: {{:error, reason}, conn}
  def event(%{ref: ref} = conn, {ref, {:done, tag}}), do: {{:done, tag}, conn}

  def event(%{pid: pid} = conn, {:EXIT, pid, reason}) when reason != :normal,
    do: {{:error, reason}, conn}

  def event(conn, _message), do: {:unknown, conn}

  @doc "Closes the connection, and stops the process of the connection."
  @spec close(t()) :: :ok
  def close(%{tunnel: tunnel} = conn) do
    if conn.timer, do: :erlang.cancel_timer(conn.timer)

    # The END_STREAM flag after the last write, as the FIN of TCP. When
    # the server ended its side, it closes the stream. Else the cancel
    # resets the stream: the engine reads no more.
    if conn.socket, do: Tunnel.finish(tunnel)
    Tunnel.cancel(tunnel)
  end

  def close(conn) do
    Process.unlink(conn.pid)
    Process.exit(conn.pid, :kill)
    if conn.socket, do: Transport.close(conn.socket)
    :ok
  end

  # ---------------------------------------------------------------------------
  # The tunnel
  # ---------------------------------------------------------------------------

  # The status 401 for a URL with credentials: the authentication fetch,
  # on a new tunnel with the same timer.
  defp tunnel(%{socket: nil, authentication: false} = conn, {:response, 401, _headers})
       when conn.url.username != "" or conn.url.password != "",
       do: again(conn, conn.attempts, true)

  # The response. The status 200 opens the WebSocket (RFC 8441, section
  # 5); the bytes after it are frames.
  defp tunnel(%{socket: nil} = conn, {:response, status, headers}) do
    if conn.timer, do: :erlang.cancel_timer(conn.timer)
    conn = %{conn | timer: nil}

    with 200 <- status,
         {:ok, result} <- Handshake.validate_extensions(headers, conn.protocols) do
      {{:open, Map.put(result, :rest, "")}, %{conn | socket: conn.tunnel}}
    else
      {:error, reason} -> {{:error, reason}, conn}
      status -> {{:error, {:status, status}}, conn}
    end
  end

  defp tunnel(conn, {:data, data}),
    do: {{:data, data}, %{conn | taken: conn.taken + byte_size(data)}}

  defp tunnel(conn, :sent) do
    {{:value, done}, sent} = :queue.out(conn.sent)
    {complete(done), %{conn | sent: sent}}
  end

  defp tunnel(conn, :end), do: {:closed, conn}

  # A server with no extended CONNECT: HTTP/1.1 on a new connection.
  defp tunnel(%{socket: nil} = conn, {:error, :no_extended_connect}),
    do: {:unknown, http1(conn)}

  defp tunnel(%{socket: nil} = conn, {:error, reason}) do
    if unprocessed?(reason), do: again(conn, {:error, reason}), else: {{:error, reason}, conn}
  end

  defp tunnel(conn, {:error, reason}), do: {{:error, reason}, conn}

  # The process of the connection stopped before it took the tunnel.
  defp down(%{socket: nil} = conn, reason) when reason in [:normal, :noproc],
    do: again(conn, {:error, {:down, reason}})

  defp down(conn, reason), do: {{:error, {:down, reason}}, conn}

  defp unprocessed?({:http2, :unprocessed}), do: true
  defp unprocessed?({:http2, :refused}), do: true
  defp unprocessed?({:http2, {:server_closed_request, :refused_stream}}), do: true
  defp unprocessed?(_reason), do: false

  # One new attempt, with the same choice of the transport and the same
  # timer.
  defp again(%{attempts: 1} = conn, _error), do: again(conn, 2, conn.authentication)
  defp again(conn, error), do: {error, conn}

  defp again(conn, attempts, authentication) do
    case transport(conn.url) do
      {:tunnel, connection} ->
        Tunnel.cancel(conn.tunnel)

        {:unknown,
         open_tunnel(conn.url, conn.protocols, connection, attempts, authentication, conn.timer)}

      :http1 ->
        {:unknown, http1(%{conn | authentication: authentication})}
    end
  end

  # The handshake of HTTP/1.1 has the time limits of its connector.
  defp http1(conn) do
    if conn.timer, do: :erlang.cancel_timer(conn.timer)
    Tunnel.cancel(conn.tunnel)
    start_http1(conn.url, conn.protocols, conn.authentication)
  end

  # ---------------------------------------------------------------------------
  # The connector
  # ---------------------------------------------------------------------------

  defp connect(engine, ref, url, protocols, authentication) do
    case handshake(engine, url, protocols, authentication) do
      {:ok, socket, result} ->
        send(engine, {ref, {:open, socket, result}})
        write_loop(engine, ref, socket, true)

      {:error, reason} ->
        send(engine, {ref, {:error, reason}})
    end
  end

  # A bad port fails with no connect: see above.
  #
  # The job of the handshake: `credentials` are the credentials of the
  # request of an authentication fetch, or `nil`. `limit` is the time limit
  # of the first request and its reason (see `limit/0`), or `nil` before
  # the first request.
  defp handshake(engine, url, protocols, authentication) do
    credentials = credentials(url, authentication)

    job = %{
      engine: engine,
      url: url,
      protocols: protocols,
      credentials: credentials,
      limit: nil
    }

    if HTTP.bad_port?(url), do: {:error, :bad_port}, else: attempt(job)
  end

  # The steps "obtain a WebSocket connection" and "establish a WebSocket
  # connection" on a new connection. A TLS connection offers only HTTP/1.1
  # with ALPN. The proxy of `ws:` is the proxy of `http:`, and the proxy of
  # `wss:` the proxy of `https:`: the connection through a proxy is always
  # a tunnel (RFC 6455, section 4.1).
  defp attempt(job) do
    {scheme, host, port} = Handshake.target(job.url)
    tls = if scheme == :https, do: [tls: true, host: host, alpn: ["http/1.1"]], else: []
    options = [send_timeout: Web.Application.send_timeout()] ++ tls

    with {:ok, socket, _times} <-
           Proxy.connect(Proxy.route(scheme, host, port), host, port, options) do
      exchange(socket, %{job | limit: job.limit || limit()}, :new)
    end
  end

  # One request and its response on the socket. `connection` is `:new`
  # for a new connection, or `:kept` for the connection of a 401. At the
  # end, the engine owns the socket.
  #
  # The server can close a kept connection at each time: a socket error
  # before the first byte of the response (`:unanswered`) then gives the
  # request again on a new connection, one time. The server did not
  # answer the request, and the request of a handshake has no body.
  defp exchange(socket, job, connection) do
    key = Handshake.key()

    with {:ok, request} <- Handshake.request(job.url, job.protocols, key, job.credentials),
         {:ok, result} <- response(socket, request, job.limit, {key, job.protocols}),
         :ok <- Transport.controlling_process(socket, job.engine, :passive) do
      {:ok, socket, result}
    else
      {:unauthorized, parsed, size} ->
        unauthorized(socket, parsed, size, job)

      {:unanswered, _reason} when connection == :kept ->
        Transport.close(socket)
        attempt(job)

      {_error, reason} ->
        close(socket, reason)
    end
  end

  # The status 401 to the first request, for a URL with credentials: the
  # authentication fetch. A second 401 fails the connection.
  defp unauthorized(socket, parsed, size, %{credentials: nil} = job) do
    case Proxy.credentials(job.url) do
      nil -> close(socket, {:status, 401})
      credentials -> authenticate(socket, parsed, size, %{job | credentials: credentials})
    end
  end

  defp unauthorized(socket, _parsed, _size, _job), do: close(socket, {:status, 401})

  # The request of the authentication fetch goes on the connection of the
  # 401 when the connection can take it (see `drain/4`), else on a new
  # connection.
  defp authenticate(socket, parsed, size, job) do
    case drain(socket, parsed, size, job.limit) do
      :kept ->
        exchange(socket, job, :kept)

      :closed ->
        Transport.close(socket)
        attempt(job)

      {:error, reason} ->
        close(socket, reason)
    end
  end

  # The body of the 401, as a browser reads it. The connection can take
  # the next request when the response is persistent (RFC 9112, section
  # 9.3: no `Connection: close`, and a body that does not end at the close
  # of the connection), its body has a length (`Content-Length` or the
  # chunked coding) of `@max_drain` bytes at most, the connector read all
  # the body, and no byte came after it. `parsed` is `{:ok, parser}`, or
  # `{:error, reason}` for a body that is not valid, and `size` is the size
  # of the body that came. A socket error or a body that is not valid gives
  # a new connection. The time limit fails the connection.
  defp drain(_socket, {:error, _reason}, _size, _limit), do: :closed

  defp drain(socket, {:ok, parser}, size, limit) do
    cond do
      not Response.persistent?(parser) ->
        :closed

      Response.done?(parser) ->
        if Response.rest(parser) == "", do: :kept, else: :closed

      size + (Response.remaining(parser) || 0) > @max_drain ->
        :closed

      true ->
        drain_more(socket, parser, size, limit)
    end
  end

  defp drain_more(socket, parser, size, limit) do
    case recv(socket, limit) do
      {:ok, data} ->
        {parsed, events} = parse(parser, data)
        drain(socket, parsed, size + body_size(events), limit)

      {:expired, reason} ->
        {:error, reason}

      {:error, _reason} ->
        :closed
    end
  end

  defp body_size(events) do
    for {:data, _ref, data} <- events, reduce: 0, do: (size -> size + byte_size(data))
  end

  defp close(socket, reason) do
    Transport.close(socket)
    {:error, reason}
  end

  # The time limit of the response from now: see `limit_time/0`.
  defp limit do
    {time, reason} = limit_time()
    {deadline(time), reason}
  end

  # A read in the time that stays. The end of the time is not a socket
  # error: the result is `{:expired, reason}`, with the reason of the
  # limit. A read with the time 0 gives the bytes that the socket has,
  # thus the connector examines the time before each read: a server that
  # sends interim responses with no gap cannot keep the handshake for a
  # long time.
  defp recv(socket, {deadline, reason}) do
    case remaining(deadline) do
      0 -> {:expired, reason}
      time -> socket |> Transport.recv(0, time) |> expired(reason)
    end
  end

  defp expired({:error, :timeout}, reason), do: {:expired, reason}
  defp expired(result, _reason), do: result

  # The first byte of the response tells that the server answered: see
  # `exchange/3`. The end of the time limit is not a socket error. Each
  # error of the send is a socket error: on a kept connection, the request
  # goes again one time on a new connection. A send of TCP does not wait
  # for the peer: the socket takes all the bytes of one send, also when
  # they are more than its buffers, and the option `send_timeout` applies
  # only to a later send.
  defp response(socket, request, limit, check) do
    with :ok <- Transport.send(socket, request),
         {:ok, data} <- recv(socket, limit) do
      read_response(socket, Response.new(make_ref(), "GET"), nil, data, limit, check)
    else
      {:expired, reason} -> {:error, reason}
      {:error, reason} -> {:unanswered, reason}
    end
  end

  # The bytes after the response are frames of the server: the result
  # keeps them. A 401 gives the result of the parse, also for a body that
  # is not valid, and the size of its body that came: see `drain/4`.
  defp read_response(socket, parser, status, data, limit, {key, protocols} = request) do
    {parsed, events} = parse(parser, data)

    case {parsed, Handshake.final(events, status)} do
      {_parsed, {:final, 401, _headers}} ->
        {:unauthorized, parsed, body_size(events)}

      {{:error, reason}, _final} ->
        {:error, reason}

      {{:ok, parser}, {:final, status, headers}} ->
        result(parser, Handshake.validate(status, headers, key, protocols))

      {{:ok, parser}, {:wait, status}} ->
        with {:ok, data} <- recv(socket, limit),
             do: read_response(socket, parser, status, data, limit, request)
    end
  end

  defp result(parser, {:ok, result}), do: {:ok, Map.put(result, :rest, Response.rest(parser))}
  defp result(_parser, error), do: error

  # The result of the parse, and the events: also the events before an
  # error.
  defp parse(parser, data) do
    case Response.parse(parser, data) do
      {:ok, parser, events} -> {{:ok, parser}, events}
      {:error, reason, events} -> {{:error, reason}, events}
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
  defp complete({:sent, cells, index, bytes}, true, _engine, _ref),
    do: subtract(cells, index, bytes)

  defp complete({:sent, _cells, _index, _bytes}, false, _engine, _ref), do: :ok
  defp complete({:reply, from}, _ok?, _engine, _ref), do: GenServer.reply(from, :ok)
  defp complete({:notify, tag}, _ok?, engine, ref), do: send(engine, {ref, {:done, tag}})

  @doc """
  The same steps for a write of a tunnel, in the engine: the tunnel tells
  `:sent` when the bytes left the process of the connection. Also for a
  write of `Web.Internal.WebSocket.Server`, in the process of the server.
  """
  @spec complete(done()) :: :unknown | {:done, atom()}
  def complete({:notify, tag}), do: {:done, tag}

  def complete(done) do
    complete(done, true, self(), nil)
    :unknown
  end

  # The cell is unsigned: a subtraction of more than its value would give a
  # very large number. The subtraction thus stops at 0.
  defp subtract(cells, index, bytes) do
    value = :atomics.get(cells, index)

    case :atomics.compare_exchange(cells, index, value, max(value - bytes, 0)) do
      :ok ->
        :ok

      # A call of `send/2` added bytes between the read and the
      # compare-exchange: a test cannot make it at a known time.
      # coveralls-ignore-start
      _changed ->
        subtract(cells, index, bytes)
        # coveralls-ignore-stop
    end
  end
end
