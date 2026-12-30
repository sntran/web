defmodule Web.Dispatcher.HTTP.Exchange do
  @moduledoc false

  # The network side of one request of `Web.Dispatcher.HTTP`. The functions
  # run in the process of the request, and keep their state in its process
  # dictionary.
  #
  # The process owns the socket of its connection while the request runs.
  # Thus each message of the socket comes to it directly, and no other
  # process is on the way of the response:
  #
  #   * With the setting `[:http1]`, and with the two versions, the
  #     connection comes from the pool of its origin, and goes back to the
  #     pool at the end of the response: see `Web.Dispatcher.HTTP.Pool`.
  #   * With the setting `[:http2]`, the requests of an origin share one
  #     connection. Its process sends the events of each response to the
  #     process of the request: see `Web.Dispatcher.HTTP.Multiplex`.
  #   * With the two versions, a request of a TLS origin uses the shared
  #     HTTP/2 connection of the origin when it has one, as a browser does.
  #     Else the request gets a connection from the pool. A new connection
  #     of the pool that selects HTTP/2 (ALPN `h2`) becomes the shared
  #     connection of the origin: see `share/2`.
  #
  # `handle/1` takes each message of the network, and `next/0` gives the
  # events of the response in their sequence:
  #
  #   * `{:head, kind, status, headers, location, protocol}`: the kind is
  #     `:body`, `:null` (no body), `:discard` (a redirect to follow), or
  #     `:redirect_error` (a redirect that the redirect mode refuses).
  #   * `{:data, piece}`: a piece of the body, after the content decoding.
  #   * `:done`, or `{:error, reason}`.
  #
  # The process stops to read its socket while it has 64 KiB of the body
  # that no reader took: `credit/1` gives the bytes that left its buffer.
  # This is the backpressure. A connection of HTTP/2 that the requests share
  # does not stop: the other requests use it also. There, the window of the
  # stream of the request goes back to the server only for the bytes that
  # left the process: see `flow/1`.
  #
  # One message of the process does a limited quantity of work of the
  # content decoder: the pulls of one drain share the budget of one pull,
  # and the budget counts the steps of the brotli decoder also. A drain
  # that spent its budget sends the message `@decode` to the process, and
  # the next pull comes when the process handles that message. Thus the
  # process answers the messages that came first, for example an abort,
  # between two pulls. While the decoder has this work, the process does
  # not read its socket: the decoder keeps one message of the network at
  # most. While no reader waits for the body, the process counts the
  # drains that did work and gave no piece. After `@max_idle` such drains,
  # the decoder waits for a reader: no message `@decode` comes until
  # `read/0`. Thus a body whose decode gives no output, for example data
  # that a later coding drops, does not use the processor while no reader
  # waits. See `tla/DecoderWork.tla`.
  #
  # ## The time limits
  #
  # The process waits for the network in `receive ... after`: see
  # `wait_time/0` and `expire/0`. It examines the time limits before each
  # wait, also with messages in its mailbox: see
  # `Web.Dispatcher.RequestProcess`. It has three time limits:
  #
  #   * The wait for a connection of the pool (the setting
  #     `:pool_timeout`) applies while the 25 connections of the origin are
  #     in use. At its end, the request stops its wait, and fails with the
  #     reason `:pool_timeout`. See `checkout/1`.
  #   * The receive timeout (the setting `:receive_timeout`) is the time of
  #     one wait: each message of the network starts it again.
  #   * The limit of the response head (the setting `:headers_timeout`) is
  #     one time for the full head, as `headersTimeout` of undici. It
  #     starts when the request is on the network, at the same time as the
  #     first receive timeout, and it ends when the final head is complete.
  #     An interim response (1xx), a part of the head, a CONTINUATION frame
  #     of HTTP/2, and a new attempt of the request (see `retry/3`) do not
  #     start it again. Thus a server cannot keep the request with no head
  #     for a long time. The limit holds also when the server sends with no
  #     gap, for example interim responses as fast as the process takes
  #     them. The process keeps nothing for an interim response. At the
  #     end of the limit, the request fails with the reason
  #     `:headers_timeout`: the connection closes, or the stream of a
  #     shared connection gets RST_STREAM. The body has the receive timeout
  #     only: a slow body does not fail.
  #
  # A redirect is a new request: `start/1` starts a new limit for it, as
  # undici does for each request of a redirect chain. The body of the
  # redirect comes between the two heads, and a body has the receive
  # timeout only. The redirects are 20 at most. See
  # `tla/HeadersTimeout.tla`.
  #
  # ## The times of Resource Timing
  #
  # The steps of the Fetch Standard record times for the entry of the fetch
  # (see `Web.Internal.ResourceTiming`), and `timing/0` gives them:
  #
  #   * a new connection has its connection timing info in the private
  #     data of the connection: the look-up of the name, the connect, and
  #     the ALPN protocol. It stays with the connection in the pool. See
  #     `Web.Dispatcher.HTTP.Conn.connect/4`.
  #   * the final network-request start time is the time before the request
  #     goes to the HTTP client.
  #   * the final network-response start time of a response is the time of
  #     the first message of the socket that has bytes of it. On a shared
  #     connection, its process gives the time of each message with the
  #     events (`{:received, time}`), and the connection and the request
  #     times with the first events (`{:sent, connection, time}`).
  #   * the encoded size is the size of the data of the body, and the
  #     decoded size is the size of the pieces after the content decoding.

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Fields
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Internal.Address
  alias Web.Internal.Bytes
  alias Web.Internal.ContentDecoder
  alias Web.Internal.ResourceTiming
  alias Web.Socket.Transport

  @state {__MODULE__, :state}
  @events {__MODULE__, :events}
  # The decoded size of the body: the bytes of the pieces that the process
  # gave.
  @decoded {__MODULE__, :decoded}
  # The other times and sizes of Resource Timing. They are not in the state:
  # the state has 32 keys, and a map of more keys is a hash map, whose
  # changes cost more. `@received` has the time of the current message of
  # the network, and the time of the first message of the current response.
  # `@encoded` is the encoded size, or `nil` before the first data of the
  # body.
  @times {__MODULE__, :times}
  @received {__MODULE__, :received}
  @encoded {__MODULE__, :encoded}
  # The bytes of the body that the process gave and that did not leave its
  # buffer. The content decoder gives its pieces to a function with no
  # other argument, thus the count is not in the state.
  @inflight {__MODULE__, :inflight}
  # The refusals and the GOAWAY frames of the server that the request
  # counted: see `retry/3`. The count is not in the state, which has 32
  # keys.
  @refusals {__MODULE__, :refusals}
  # The new attempts of the request after the failure of a connection that
  # was idle: see `reconnect/1`. The count is not in the state.
  @reconnects {__MODULE__, :reconnects}
  # The bytes of DATA of the response whose window went back to the server,
  # on a shared connection: see `flow/1`.
  @credited {__MODULE__, :credited}
  # The bytes that a body from a stream must still give for the
  # `Content-Length` of the caller, or `nil` for a body with no such field:
  # see `counted?/1`. The count is not in the state, which has 32 keys.
  @unsent {__MODULE__, :unsent}
  # The caller gave `Connection: close`: the connection does not go back to
  # the pool. See `Web.Dispatcher.HTTP.Fields`.
  @close {__MODULE__, :close}
  # `true` while the message `@decode` is in the mailbox of the process:
  # the decoder has work. It is not in the state, which has 32 keys.
  @decoding {__MODULE__, :decoding}
  @decode {__MODULE__, :decode}
  # `true` while a reader waits for the next piece: see `read/0`. A piece
  # sets it to `false`.
  @reader {__MODULE__, :reader}
  # The drains in a row that did work and gave no piece while no reader
  # waited. A piece and `read/0` set it to 0.
  @idle {__MODULE__, :idle}
  # `true` while the decoder has work and waits for a reader: see
  # `yield/2`.
  @waits {__MODULE__, :waits}
  # `true` for the new attempt after the status 421: the request does not
  # use an idle connection of the pool, see `use_idle/2`.
  @new_connection {__MODULE__, :new_connection}
  # The limit of the response head: `{:ready, ms}` before the request is
  # on the network, `{:until, time}` while the process waits for the final
  # head, and `:off` after it, at the end of the request, or for the
  # setting `:infinity`. It is not in the state, which has 32 keys.
  @head {__MODULE__, :head}

  # The bytes of the body that the process keeps while no reader takes
  # them, and the largest body of a redirect that the process reads to its
  # end: a larger one closes its connection.
  @limit 65_536

  # The drains with no piece while no reader waits, before the decoder waits
  # for a reader: 4 budgets of the content decoder (1 MiB of data that a
  # later coding drops).
  @max_idle 4

  # The pieces of the body that are smaller than this size join into one
  # binary: see `join_data/1`.
  @small_piece 1_024

  # The smallest credit that goes to the process of a shared connection.
  @credit_step HTTP2.credit_step()

  @null_body_statuses [101, 103, 204, 205, 304]
  @redirect_statuses [301, 302, 303, 307, 308]
  @default_receive_timeout 300_000

  # The errors of a request that an HTTP/2 server did not process: see
  # `retry/3`, and `Web.Dispatcher.HTTP.HTTP2.unprocessed/1`.
  @unprocessed Conn.error(:http2, :unprocessed)
  @refused Conn.error(:http2, :refused)
  @refused_stream Conn.error(:http2, {:server_closed_request, :refused_stream})

  # The new attempts of a request that a server refuses or does not
  # process, and the default base time in milliseconds of the wait before
  # the second one: see `refusal_wait/1`.
  @max_refusals 2
  @default_refused_retry_delay 1_000

  # The new attempts of a request after the failure of a connection that
  # was idle: see `reconnect/1`.
  @max_reconnects 1

  # The idempotent methods of RFC 9110, section 9.2.2: the safe methods
  # GET, HEAD, and OPTIONS, and PUT and DELETE. TRACE is safe also, but
  # `fetch` refuses it. A method name is case-sensitive: `fetch` changes
  # only the names of the Fetch Standard to uppercase, for example "get",
  # thus "patch" stays a different method.
  @idempotent_methods ~w(GET HEAD OPTIONS PUT DELETE)

  @doc """
  Starts the request on the network. The response comes as events: see
  `next/0`. Returns an error when the request cannot be sent, for example
  for a body that is not valid, or for a header field of the caller that
  `Web.Dispatcher.HTTP.Fields` refuses. Then the request makes no
  connection.

  With `new_connection?`, the request goes on a new connection, as after the
  status 421. A request that shares an HTTP/2 connection goes on a
  connection that is not the one of the status 421: see
  `Web.Dispatcher.HTTP.Multiplex`.

  The HTTP cache gives `headers`: the result of `request_headers/2`, with the
  validators of a stored response.
  """
  @spec start(Web.Request.t(), boolean(), Web.Headers.t() | nil) :: :ok | {:error, term()}
  def start(%Web.Request{} = request, new_connection? \\ false, headers \\ nil) do
    Process.put(@new_connection, new_connection?)
    body = request_body(request)
    headers = headers || request_headers(request, body)

    with {:ok, fields, framing} <- headers |> Web.Headers.to_list() |> Fields.check(body),
         do: start(request, Web.Headers.__fields__(headers, fields), body, framing)
  rescue
    error -> {:error, error}
  end

  defp start(request, headers, body, framing) do
    url = request.url

    state = %{
      origin: {scheme(url), url.hostname, port(url)},
      method: request.method,
      path: url.pathname <> query(url),
      headers: headers,
      body: body,
      redirect: redirect_mode(request),
      protocols: Web.Application.http_protocols(),
      protocol: :http1,
      phase: :start,
      # The response
      status: nil,
      kind: :head,
      decoder: nil,
      discarded: 0,
      started?: false,
      failure: nil,
      # The flow of the body: the socket gives one message at a time, see
      # `listen/1`.
      armed?: false,
      paused?: false,
      # The network gave the end of the response, and the decoder has data.
      received?: false,
      deadline: :infinity,
      timeout: Application.get_env(:web, :receive_timeout, @default_receive_timeout),
      # The connection
      conn: nil,
      request_ref: nil,
      reused?: false,
      pool: nil,
      slot: nil,
      monitor: nil,
      connector: nil,
      multiplex: nil,
      # The request body from a stream
      pump: nil,
      pending: "",
      body_end: :sent,
      ack?: false
    }

    # The settings are checked before the request goes on the network, as
    # the setting `:brotli`: a value that is not valid rejects the fetch.
    # The pool and the shared connection of the origin read the idle time
    # when they start.
    _limit = Web.Application.max_content_codings()
    _windows = Web.Application.max_brotli_windows()
    _idle = Web.Application.pool_idle_timeout()
    _wait = Web.Application.pool_timeout()
    head_limit = Web.Application.headers_timeout()

    Process.put(@events, :queue.new())
    Process.put(@head, if(head_limit == :infinity, do: :off, else: {:ready, head_limit}))
    Process.put(@inflight, 0)
    Process.put(@decoding, false)
    Process.put(@reader, false)
    Process.put(@idle, 0)
    Process.put(@waits, false)
    Process.put(@decoded, 0)
    Process.put(@refusals, 0)
    Process.put(@reconnects, 0)
    Process.put(@unsent, framing.length)
    Process.put(@close, framing.close?)

    # The times and the sizes of Resource Timing: see `timing/0`. The time
    # of the current message of the network, and of the first message of
    # the current response.
    Process.put(@times, %{
      connection: nil,
      request_start: 0.0,
      first_interim_start: 0.0,
      final_response_start: 0.0,
      codings: []
    })

    Process.put(@received, {0.0, nil})
    Process.put(@encoded, nil)

    attempt(state)
  end

  @doc """
  The parts of the fetch timing info and of the response body info that the
  request on the network gave: see `Web.Internal.ResourceTiming`.
  """
  @spec timing() :: ResourceTiming.network()
  def timing do
    times = Process.get(@times)
    encoded = Process.get(@encoded)

    %{
      connection: times.connection,
      request_start: times.request_start,
      first_interim_start: times.first_interim_start,
      final_response_start: times.final_response_start,
      encoded_size: encoded || 0,
      decoded_size: Process.get(@decoded),
      # The content encoding is set when the body has data.
      codings: if(encoded, do: times.codings, else: [])
    }
  end

  @doc "The connection timing info of a connection of the HTTP client."
  @spec connection_timing(Conn.t()) :: ResourceTiming.connection() | nil
  def connection_timing(conn), do: Conn.timing(conn)

  @doc "The next event of the response, or `:none` when no event is ready."
  @spec next() :: {:ok, term()} | :none
  def next do
    case :queue.out(Process.get(@events)) do
      {{:value, event}, queue} ->
        Process.put(@events, queue)
        {:ok, event}

      {:empty, _queue} ->
        :none
    end
  end

  @doc """
  Takes a message of the network. Returns `:unknown` for a different
  message.
  """
  @spec handle(term()) :: :handled | :unknown
  def handle(message), do: handle(message, Process.get(@state))

  @doc """
  The time in milliseconds until the end of the first time limit, or
  `:infinity`: the receive timeout, or the limit of the response head. The
  receive timeout starts again at each message of the network, and it
  does not apply while the process does not read its socket. The limit of
  the head starts one time: see "The time limits".
  """
  @spec wait_time() :: timeout()
  def wait_time do
    %{deadline: deadline} = Process.get(@state)
    min(remaining(deadline), head_time())
  end

  @doc """
  A time limit is over: the request fails. The reason is
  `:headers_timeout` at the end of the limit of the response head,
  `:pool_timeout` at the end of the wait for a connection of the pool, and
  `:timeout` at the end of the receive timeout.
  """
  @spec expire() :: :ok
  def expire do
    state = Process.get(@state)

    reason =
      cond do
        head_time() == 0 -> :headers_timeout
        state.phase == :checkout -> :pool_timeout
        true -> :timeout
      end

    state
    |> stop()
    |> fail(reason)
  end

  @doc """
  Bytes of the body left the buffer of the process. The process reads its
  socket again when it has less than the limit.
  """
  @spec credit(non_neg_integer()) :: :ok
  def credit(bytes) do
    Process.put(@inflight, Process.get(@inflight) - bytes)
    resume()
  end

  @doc """
  A reader waits for the next piece of the body. A decoder that waits for a
  reader continues: see `yield/2`.
  """
  @spec read() :: :ok
  def read do
    Process.put(@reader, true)
    Process.put(@idle, 0)

    if Process.get(@waits) do
      Process.put(@waits, false)
      resume()
    else
      :ok
    end
  end

  # The decoder gives its next pieces first. The socket is read again when
  # the decoder needs more data.
  defp resume do
    case drain(Process.get(@state)) do
      %{phase: :finished} = state ->
        after_batch(state, nil)

      # The time of the receive timeout starts again when the process
      # waits for the network again.
      %{multiplex: pid, paused?: paused?} = state when is_pid(pid) ->
        case flow(state) do
          %{paused?: ^paused?} = state -> put(state)
          state -> state |> watch_time() |> put()
        end

      %{phase: :open, paused?: true} = state ->
        if may_read?(),
          do: state |> listen() |> watch_time() |> put(),
          else: put(state)

      state ->
        put(state)
    end
  end

  @doc """
  The process used the end of the response: the connection goes back to
  the pool. The process calls this after it settled the promise, thus the
  return of the socket does not delay the response.
  """
  @spec finish() :: :ok
  def finish do
    case Process.get(@state) do
      %{phase: :finished} = state -> state |> checkin() |> put()
      _state -> :ok
    end
  end

  @doc """
  Stops the request: an abort, a cancel, or a body that no process reads.
  The connection closes, and no more events come.
  """
  @spec close() :: :ok
  def close do
    Process.put(@events, :queue.new())
    Process.put(@head, :off)
    Process.get(@state) |> stop() |> put()
  end

  @doc false
  # The event of a response of the HTTP client with no request reference,
  # or `nil` for a response that is not of a request.
  @spec event(tuple()) :: {reference(), term()} | nil
  def event({:status, ref, status}), do: {ref, {:status, status}}
  def event({:headers, ref, headers}), do: {ref, {:headers, headers}}
  def event({:data, ref, data}), do: {ref, {:data, data}}
  def event({:done, ref}), do: {ref, :done}
  def event({:error, ref, reason}), do: {ref, {:error, reason}}
  def event(_response), do: nil

  @doc false
  # The options of a new connection, with the connect timeout. The TLS
  # options come from the setting `:tls_options`: see `Web.Socket.TLS`.
  @spec connect_options(:http | :https, [:http1 | :http2]) :: keyword()
  def connect_options(_scheme, protocols) do
    [
      mode: :passive,
      protocols: protocols,
      transport_opts: [timeout: Web.Application.connect_timeout()]
    ] ++ flow_option(protocols)
  end

  # A connection of HTTP/2 is always the shared connection of its origin,
  # also a new connection of the pool: the window of a stream goes back by
  # credit. See `Web.Dispatcher.HTTP.Multiplex`.
  defp flow_option([:http1]), do: []
  defp flow_option(_protocols), do: [flow: :credit]

  @doc false
  # Opens a connection of the HTTP client to the host of a URL: see
  # `Web.Dispatcher.HTTP.Conn.connect/4`. `Web.Socket.Transport` looks up
  # the name, connects to each address in sequence, and does the TLS
  # handshake, in the connect timeout. The option `:hostname` gives the
  # header `Host`, the server name of TLS, and the check of the
  # certificate: the host with no brackets of an IPv6 address.
  @spec open_connection(:http | :https, String.t(), :inet.port_number(), keyword()) ::
          {:ok, Conn.t()} | {:error, term()}
  def open_connection(scheme, host, port, options) do
    Conn.connect(scheme, host, port, Keyword.put(options, :hostname, Address.hostname(host)))
  end

  @doc false
  # The body argument of the request of the HTTP client, the bytes to send
  # after it, and the state of the end of the body. HTTP/2 sends a body
  # only in its window: a body that is larger goes in parts. The argument
  # `{:stream, length}` tells its length to the HTTP client: the request
  # has the header `content-length`, as on HTTP/1.1.
  @spec body_argument(Conn.t(), nil | {:data, iodata()} | :stream | {:stream, term()}) ::
          {nil | iodata() | :stream | {:stream, non_neg_integer()}, binary(),
           :sent | :ready | :waiting}
  def body_argument(_conn, nil), do: {nil, "", :sent}
  def body_argument(_conn, :stream), do: {:stream, "", :waiting}
  def body_argument(_conn, {:stream, _enumerable}), do: {:stream, "", :waiting}

  def body_argument(conn, {:data, data}) do
    case Conn.protocol(conn) do
      :http1 ->
        {data, "", :sent}

      # The window of a new stream is the initial window of the server.
      :http2 ->
        window =
          min(
            HTTP2.get_window_size(conn, :connection),
            HTTP2.get_server_setting(conn, :initial_window_size)
          )

        size = IO.iodata_length(data)

        if size <= window,
          do: {data, "", :sent},
          else: {{:stream, size}, IO.iodata_to_binary(data), :ready}
    end
  end

  @doc false
  # Sends the bytes of the request body that the window of HTTP/2 allows,
  # and the end of the body when it is ready. Returns the bytes that wait.
  @spec write_body(Conn.t(), reference(), binary(), :sent | :ready | :waiting) ::
          {:ok, Conn.t(), binary(), :sent | :ready | :waiting}
          | {:error, Conn.t(), term()}
  def write_body(conn, ref, "", :ready) do
    with {:ok, conn} <- Conn.stream_request_body(conn, ref, :eof),
         do: {:ok, conn, "", :sent}
  end

  def write_body(conn, _ref, "", body_end), do: {:ok, conn, "", body_end}

  def write_body(conn, ref, data, body_end) do
    case window(conn, ref, byte_size(data)) do
      0 ->
        {:ok, conn, data, body_end}

      size ->
        now = binary_part(data, 0, size)
        rest = binary_part(data, size, byte_size(data) - size)

        with {:ok, conn} <- Conn.stream_request_body(conn, ref, now),
             do: write_body(conn, ref, rest, body_end)
    end
  end

  defp window(conn, ref, size) do
    case Conn.protocol(conn) do
      :http1 ->
        size

      :http2 ->
        Enum.min([
          size,
          HTTP2.get_window_size(conn, :connection),
          HTTP2.get_window_size(conn, {:request, ref})
        ])
    end
  end

  # ---------------------------------------------------------------------------
  # A connection from the pool
  # ---------------------------------------------------------------------------

  # The first step of a request, and of each new attempt. With the two
  # versions, the request first looks for the shared HTTP/2 connection of
  # its origin.
  defp attempt(%{protocols: [:http2]} = state), do: start_multiplex(state)

  defp attempt(state) do
    case shared(state) do
      nil -> checkout(state)
      pid -> start_multiplex(state, pid)
    end
  end

  # The shared HTTP/2 connection of a TLS origin with the two versions: one
  # look-up in the registry. An `http:` URL uses HTTP/1.1, with no upgrade
  # to HTTP/2.
  defp shared(%{protocols: [:http1, :http2], origin: {:https, _host, _port}} = state),
    do: Multiplex.lookup(state.origin)

  defp shared(_state), do: nil

  # The process asks the pool for a connection, and waits for it with the
  # other messages: an abort stops the wait. The wait has the time limit of
  # the setting `:pool_timeout` (see `expire/0`): when the 25 connections of
  # the origin are in use, the request does not wait with no limit. The
  # receive timeout does not apply in the wait, and the limit of the
  # response head applies only after a new attempt (see `retry/3`). See
  # `WaitTimeout` in `tla/ConnectionPool.tla`.
  defp checkout(state) do
    pool = Pool.get(state.origin)
    slot = make_ref()
    send(pool, {:checkout, self(), slot})

    put(%{
      state
      | phase: :checkout,
        kind: :head,
        pool: pool,
        slot: slot,
        monitor: Process.monitor(pool),
        deadline: deadline(Web.Application.pool_timeout())
    })
  end

  # The pool gives an idle connection, or a slot for a new connection. The
  # time limit of the wait ends: a connect has its own limit, and the
  # receive timeout starts when the request is on the network. A request
  # that needs a new connection closes the idle one, and connects in its
  # slot: thus the origin never has more connections than its limit.
  defp handle({slot, grant}, %{phase: :checkout, slot: slot} = state) do
    Process.demonitor(state.monitor, [:flush])
    state = %{state | monitor: nil, deadline: :infinity}

    case grant do
      {:conn, conn} -> use_idle(conn, state)
      :connect -> open(state)
    end

    :handled
  end

  defp handle({ref, result}, %{phase: :connect, connector: {pid, ref}} = state) do
    Process.unlink(pid)
    state = %{state | connector: nil}

    case result do
      {:ok, %HTTP2{} = conn} -> share(conn, state)
      {:ok, conn} -> send_request(conn, false, state)
      {:error, reason} -> state |> release(:closed) |> fail(reason)
    end

    :handled
  end

  # The end of the wait before a new attempt: see `wait/2`. The new attempt
  # goes as the first attempt went: see `attempt/1`.
  defp handle({:timeout, timer, :retry}, %{phase: :wait, request_ref: timer} = state) do
    attempt(%{state | request_ref: nil, kind: :head})
    :handled
  end

  # The pool, or the process of the shared connection, stopped. A process
  # of a shared connection that stops normally gives an error to each
  # request that it has: a request that gets no error did not go to that
  # process, and goes on a new connection. For example, the shared
  # connection stopped at its idle time before it took the request, see
  # `Web.Dispatcher.HTTP.Multiplex`. That new attempt is not a refusal of
  # the server: it does not count for `@max_refusals`. A pool stops
  # normally only when it has no connection in use and no process that
  # waits: the request asked before the stop, and asks again, see
  # `Web.Dispatcher.HTTP.Pool`. A pool that stops with a different reason
  # (a failure, or the stop of the application) while the request waits
  # gave the request no connection and no slot: the pool sends a grant
  # before its stop, thus the grant comes before the message of the
  # monitor. The request fails, and has nothing to give back.
  defp handle({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = state) do
    state = %{state | monitor: nil}

    cond do
      state.phase == :checkout and reason in [:normal, :noproc] ->
        checkout(%{state | pool: nil, slot: nil})

      state.phase == :checkout ->
        fail(%{state | pool: nil, slot: nil}, {:connection_process_stopped, reason})

      is_pid(state.multiplex) and reason in [:normal, :noproc] and untaken?(state) ->
        attempt(%{state | multiplex: nil})

      true ->
        %{state | pool: nil, multiplex: nil}
        |> stop()
        |> fail({:connection_process_stopped, reason})
    end

    :handled
  end

  # The pieces of a request body from a stream, and its end. A stream that
  # gives more or fewer bytes than its `Content-Length` makes the request
  # fail: see `length_failure/1`.
  defp handle({ref, :chunk, chunk}, %{pump: {_pid, ref}} = state) do
    if counted?(byte_size(chunk)), do: write_chunk(state, chunk), else: length_failure(state)
    :handled
  end

  defp handle({ref, :eof}, %{pump: {pid, ref}} = state) do
    Process.unlink(pid)
    state = %{state | pump: nil}
    if Process.get(@unsent) in [nil, 0], do: write_end(state), else: length_failure(state)
    :handled
  end

  defp handle({ref, :error, reason}, %{pump: {pid, ref}} = state) do
    Process.unlink(pid)
    %{state | pump: nil} |> stop() |> fail(reason)
    :handled
  end

  # The next pull of the content decoder: see `yield/1`. The decoder
  # continues as after a credit. A message after the end of the body finds
  # no decoder, and does nothing.
  defp handle(@decode, _state) do
    Process.put(@decoding, false)
    resume()
    :handled
  end

  # The events of a response on a shared connection.
  defp handle({ref, :events, events}, %{request_ref: ref, multiplex: pid} = state)
       when is_pid(pid) do
    case events |> compact() |> Enum.reduce(state, &response_event/2) |> drain() do
      %{failure: nil} = state -> state |> flow() |> watch_time() |> put()
      %{failure: reason} = state -> stream_failure(state, reason)
    end

    :handled
  end

  # The process of the shared connection took the request: the stream of
  # the body starts, see `start_multiplex/2`. After that, each `:sent`
  # tells that a piece of the body is on the network: the stream gives
  # the next piece.
  defp handle({ref, :sent}, %{request_ref: ref, multiplex: pid} = state) when is_pid(pid) do
    if state.pump == nil and state.body_end == :waiting,
      do: state |> start_pump() |> put(),
      else: ack_pump(state)

    :handled
  end

  # A message of the socket of the connection. After the end of the
  # response, a message can still change the connection: for example, the
  # server closes it.
  defp handle(message, %{phase: phase, conn: conn} = state)
       when phase in [:open, :finished] and conn != nil do
    time = ResourceTiming.now()

    case Conn.stream(conn, message) do
      :unknown ->
        :unknown

      {:ok, conn, responses} ->
        %{state | conn: conn, armed?: false}
        |> received(time)
        |> responses(responses)
        |> after_batch(nil)

        :handled

      {:error, conn, reason, responses} ->
        %{state | conn: conn, armed?: false}
        |> received(time)
        |> responses(responses)
        |> after_batch(reason)

        :handled
    end
  end

  defp handle(_message, _state), do: :unknown

  defp use_idle(conn, state) do
    if Process.get(@new_connection) do
      Conn.close(conn)
      open(state)
    else
      send_request(conn, true, state)
    end
  end

  # A slot for a new connection. The origin can have a shared connection
  # now, for example after a wait in the queue of the pool: then the slot
  # goes back, and the request goes on the shared connection.
  defp open(state) do
    case shared(state) do
      nil -> connect(state)
      pid -> state |> release(:closed) |> start_multiplex(pid)
    end
  end

  # A new connection: a short process connects, thus the process of the
  # request answers each message while the connection opens. The process
  # gives the socket to the process of the request.
  defp connect(state) do
    owner = self()
    ref = make_ref()
    {scheme, host, port} = state.origin
    options = connect_options(scheme, state.protocols)

    pid =
      spawn_link(fn ->
        result =
          with {:ok, conn} <- open_connection(scheme, host, port, options),
               do: Conn.controlling_process(conn, owner)

        send(owner, {ref, result})
      end)

    put(%{state | phase: :connect, connector: {pid, ref}})
  end

  # A new connection of the pool selected HTTP/2: it becomes the shared
  # connection of the origin, and the request goes on it. When two new
  # connections select HTTP/2 at the same time, only one becomes the
  # shared connection: the other one closes, and its request goes on the
  # shared connection. See `Web.Dispatcher.HTTP.Multiplex.share/2` and
  # `tla/MixedSharing.tla`.
  #
  # The pool does not own the connection, thus the slot goes back. It goes
  # back after the registry has the shared connection: a request that
  # gets the slot then finds the shared connection, see `open/1`.
  defp share(conn, state) do
    pid = Multiplex.share(state.origin, conn)
    state |> release(:closed) |> start_multiplex(pid)
  end

  defp send_request(conn, reused?, state) do
    {argument, pending, body_end} = body_argument(conn, state.body)

    # The final connection timing info, and the final network-request start
    # time.
    state = %{state | conn: conn, reused?: reused?}

    put_times(%{connection: connection_timing(conn), request_start: ResourceTiming.now()})
    {received_at, _byte_at} = Process.get(@received)
    Process.put(@received, {received_at, nil})

    case Conn.request(conn, state.method, state.path, state.headers, argument) do
      {:ok, conn, ref} ->
        %{
          state
          | phase: :open,
            conn: conn,
            request_ref: ref,
            protocol: Conn.protocol(conn),
            pending: pending,
            body_end: body_end
        }
        |> start_pump()
        |> write_pending()
        |> watch_time()
        |> put()

      # The write failed: the socket took no byte of the request. A write
      # that takes a part of the bytes gives `:ok`, and the time limit of a
      # send gives `:timeout`, which is not a close: see `closed?/1`.
      {:error, conn, reason} ->
        network_failure(%{state | conn: conn}, reason, false)
    end
  end

  # The connection failed: it closes. A request on a connection that was
  # idle can go again on a different connection, see `retry/3`. `sent?` is
  # `false` only when no byte of the request went on the network. A
  # connection of the pool is a connection of HTTP/1.1, which does not
  # refuse a request: its new attempt has no wait.
  defp network_failure(state, reason, sent? \\ true) do
    state = state |> close_conn() |> release(:closed) |> kill_pump()

    case retry(state, reason, sent?) do
      nil -> fail(state, reason)
      {0, state} -> checkout(state)
    end
  end

  # The request goes again when nothing of the response came, and the body
  # can be sent again. The result is the wait in milliseconds before the
  # new attempt and the state of the new attempt, or `nil` for no new
  # attempt.
  #
  #   * A connection that was idle can be closed by the server before the
  #     request: the request goes on a different connection, one time at
  #     most (see `reconnect/1`). RFC 9110, section 9.2.2: the server can
  #     have done a request that it read before its close. Thus a request
  #     with a method that is not idempotent goes again only when no byte
  #     of it went on the network (`sent?` is `false`). Else the fetch
  #     rejects with a network error. See `tla/RequestRetry.tla`.
  #   * An HTTP/2 server refuses the request: it stops the stream with
  #     REFUSED_STREAM (RFC 9113, section 8.7), or it accepted no stream
  #     of the connection (`:refused`).
  #   * An HTTP/2 server tells with `:unprocessed` that it did not use the
  #     request, for example when it closes the connection for new streams
  #     with a GOAWAY frame (RFC 9113, section 6.8).
  #
  # A server that refuses or takes back each attempt must not keep the
  # request in a loop with no end: after a refusal or a GOAWAY frame, the
  # request goes again `@max_refusals` times at most, and then it fails
  # with the error of the last attempt. Each new attempt is a new
  # connection, and a server can send its GOAWAY frames on each one. A
  # browser has the same limit: Chromium tries a request again 2 times
  # after REFUSED_STREAM or GOAWAY. A server can refuse for a short time,
  # for example while it opens a new connection: the second new attempt
  # comes after a wait, see `refusal_wait/1`.
  defp retry(state, reason, sent?) do
    cond do
      not repeatable?(state) -> nil
      refused?(reason) -> refused(state)
      state.reused? and closed?(reason) and safe_again?(state, sent?) -> reconnect(state)
      true -> nil
    end
  end

  defp safe_again?(_state, false), do: true
  defp safe_again?(state, true), do: state.method in @idempotent_methods

  # A server can close each idle connection of the pool: the request goes
  # again `@max_reconnects` times at most, for each method, and then it
  # fails with the error of the last attempt. The new attempt can get a
  # different idle connection. The new attempts after a refusal of HTTP/2
  # have their own count: see `refused/1`.
  defp reconnect(state) do
    case Process.get(@reconnects) do
      reconnects when reconnects < @max_reconnects ->
        Process.put(@reconnects, reconnects + 1)
        {0, state}

      _limit ->
        nil
    end
  end

  defp repeatable?(state) do
    not state.started? and not match?({:stream, _enumerable}, state.body)
  end

  # The request did not go to the process of the shared connection. A body
  # from a stream did not start: the stream starts only when that process
  # took the request. Thus each request can go on a new connection.
  defp untaken?(state) do
    repeatable?(state) or
      (not state.started? and state.pump == nil and state.body_end == :waiting)
  end

  defp refused?(reason), do: reason in [@refused, @refused_stream, @unprocessed]

  defp refused(state) do
    case Process.get(@refusals) do
      refusals when refusals < @max_refusals ->
        Process.put(@refusals, refusals + 1)
        {refusal_wait(refusals + 1), state}

      _limit ->
        nil
    end
  end

  @doc false
  # The wait in milliseconds before the new attempt `attempt` (1, 2, ...)
  # of a request that the server refused or did not process. The rule is
  # the rule of the HTTP/2 client of Go (`http2.Transport.RoundTrip`): the
  # first new attempt goes at once. The new attempt n waits 2^(n - 2) times the base
  # time, and a random time from 0 to 10 % of that wait more. Thus the
  # clients that a server refused at the same time do not come back at the
  # same time. No Standard gives the base time: it is the setting
  # `:refused_retry_delay` (1000 ms by default). The value 0 gives no wait.
  @spec refusal_wait(pos_integer()) :: non_neg_integer()
  def refusal_wait(1), do: 0

  def refusal_wait(attempt) do
    base = Application.get_env(:web, :refused_retry_delay, @default_refused_retry_delay)
    wait = base * Integer.pow(2, attempt - 2)
    wait + :rand.uniform(div(wait, 10) + 1) - 1
  end

  # The wait before a new attempt. A timer sends a message, thus the
  # process answers each other message in the wait: an abort or the end of
  # the owner stops the wait (see `stop_phase/1`). The request has no
  # stream in the wait: the field `request_ref` has the timer. The receive
  # timeout does not apply, as before the first attempt: the time starts
  # again when the new attempt is on the network. The limit of the
  # response head applies: a new attempt does not start it again.
  defp wait(state, time) do
    timer = :erlang.start_timer(time, self(), :retry)
    put(%{state | phase: :wait, request_ref: timer, deadline: :infinity})
  end

  # The pool gives only a connection that is open for requests, thus a
  # connection that closed gives an error of the socket. A send that did
  # not complete in its time limit is not a close: the request does not go
  # again.
  defp closed?(reason), do: Conn.closed?(reason)

  # The server stopped the stream of the request.
  defp stream_failure(state, reason) do
    # The connection process ended the stream already.
    Process.demonitor(state.monitor, [:flush])
    state = stop(%{state | failure: nil, multiplex: nil, monitor: nil})

    case retry(state, reason, true) do
      nil -> fail(state, reason)
      {0, state} -> attempt(%{state | kind: :head})
      {time, state} -> wait(state, time)
    end
  end

  # The responses of one message of the socket.
  defp responses(state, responses) do
    ref = state.request_ref

    for(response <- responses, {^ref, event} <- [event(response)], do: event)
    |> compact()
    |> Enum.reduce(state, &response_event/2)
  end

  # The pieces of the body in the events of one message of the network are
  # parts of the binary of the message, with no copy. When they have less
  # than 1/4 of that binary, they become copies. Else a server that sends a
  # small piece in each large message makes the request keep many large
  # messages: the limit of the bytes that no reader took counts only the
  # bytes of the pieces. Thus the pieces keep approximately 4 times their
  # size at most, and the pieces of a usual message, which is mostly body,
  # go with no copy. The small pieces of the message join first: see
  # `join_data/1`.
  defp compact(events) do
    events = join_data(events)

    {size, referenced} =
      Enum.reduce(events, {0, 0}, fn
        {:data, data}, {size, referenced} ->
          {size + byte_size(data), max(referenced, :binary.referenced_byte_size(data))}

        _event, acc ->
          acc
      end)

    if referenced > 4 * size,
      do: Enum.map(events, &copy_data/1),
      else: events
  end

  # A data event with a copy of its piece. Each other event stays.
  defp copy_data(event), do: with({:data, data} <- event, do: {:data, :binary.copy(data)})

  @doc false
  # The adjacent pieces of the body in the events of one message that are
  # smaller than `@small_piece` join into one binary. Each other event
  # stays. A piece costs a list cell, a tuple, and a binary in the process
  # of the request: approximately 50 to 100 bytes. Thus a server that sends
  # a body in pieces of one byte (chunks of HTTP/1.1, or DATA frames of
  # HTTP/2) does not make the memory of the body much larger than its
  # bytes: the limit of the bytes that no reader took counts only the
  # bytes. A large piece goes with no copy. A piece with no data is not a
  # part of the body: it goes away.
  @spec join_data(list()) :: list()
  def join_data(events), do: join_data(events, [], [])

  # `run` has the small pieces that join, the last one first.
  defp join_data([{:data, ""} | rest], run, acc), do: join_data(rest, run, acc)

  defp join_data([{:data, data} | rest], run, acc) when byte_size(data) < @small_piece,
    do: join_data(rest, [data | run], acc)

  defp join_data([event | rest], run, acc), do: join_data(rest, [], [event | join_run(run, acc)])
  defp join_data([], run, acc), do: :lists.reverse(join_run(run, acc))

  defp join_run([], acc), do: acc
  defp join_run([data], acc), do: [{:data, data} | acc]
  defp join_run(run, acc), do: [{:data, IO.iodata_to_binary(:lists.reverse(run))} | acc]

  # After the responses of a message: at the end of the response, the
  # connection waits for `finish/0`, or closes at a failure.
  # A connection goes back to the pool only when the request body is
  # complete, and when the caller did not give `Connection: close`.
  defp after_batch(%{phase: :finished} = state, reason) do
    if reason == nil and Conn.open?(state.conn) and state.body_end == :sent and
         not Process.get(@close),
       do: put(%{state | deadline: :infinity}),
       else: state |> close_conn() |> release(:closed) |> kill_pump() |> done()
  end

  defp after_batch(%{phase: :open} = state, nil), do: state |> drain() |> continue()

  defp after_batch(%{phase: :open} = state, reason), do: network_failure(state, reason)

  # A response event closed the connection already.
  defp after_batch(state, _reason), do: put(state)

  # After the pieces of the decoder: the end of the body, or the next
  # message of the socket.
  defp continue(%{phase: :finished} = state), do: after_batch(state, nil)

  defp continue(%{phase: :open} = state),
    do: state |> write_pending() |> watch_time() |> put()

  # The data cannot be decoded: the connection closed.
  defp continue(state), do: put(state)

  defp done(state), do: put(%{state | phase: :done, deadline: :infinity})

  # The process asks for no message after the end of the response, thus
  # the socket is in its passive mode already: see `next_message/1`.
  defp checkin(state) do
    conn = state.conn

    message =
      case Conn.controlling_process(conn, state.pool) do
        {:ok, conn} ->
          {:checkin, state.slot, conn}

        {:error, _reason} ->
          Conn.close(conn)
          {:checkin, state.slot, :closed}
      end

    send(state.pool, message)
    kill_pump(%{state | conn: nil, slot: nil, phase: :done, deadline: :infinity})
  end

  defp release(%{slot: nil} = state, _conn), do: state

  defp release(state, conn) do
    send(state.pool, {:checkin, state.slot, conn})
    %{state | slot: nil}
  end

  defp close_conn(%{conn: nil} = state), do: state

  defp close_conn(state) do
    Conn.close(state.conn)
    %{state | conn: nil}
  end

  # The process stops to read its socket at the limit of the bytes that no
  # reader took: the backpressure.
  defp next_message(%{received?: true} = state), do: state

  defp next_message(state) do
    if may_read?(), do: listen(state), else: %{state | paused?: true}
  end

  # The process reads its socket below the limit, and while the decoder has
  # no work: thus the decoder keeps one message of the network at most.
  defp may_read? do
    Process.get(@inflight) < @limit and not Process.get(@decoding) and not Process.get(@waits)
  end

  # The socket gives its next message, and then waits. The connection of
  # the HTTP client stays in its passive mode: the client reads each message
  # that the process gives it, and the process asks for one message at a
  # time. Thus the mailbox has one message of the socket at most, also when
  # the process stops and starts to read many times.
  defp listen(%{armed?: true} = state), do: %{state | paused?: false}

  # The flag is set before the socket can send its message, thus the flag
  # tells the truth at each time: see `FlagMatchesSocket` in
  # `tla/SocketFlow.tla`.
  defp listen(state) do
    armed = %{state | armed?: true, paused?: false}
    put(armed)

    case Transport.setopts(Conn.get_socket(state.conn), active: :once) do
      :ok ->
        armed

      # The socket is closed: no message comes. The request fails.
      {:error, reason} ->
        network_failure(state, reason)
        Process.get(@state)
    end
  end

  # ---------------------------------------------------------------------------
  # A shared connection of HTTP/2
  # ---------------------------------------------------------------------------

  defp start_multiplex(state), do: start_multiplex(state, Multiplex.get(state.origin))

  # The stream of a body does not start here: it starts when the process of
  # the connection tells that it took the request (the first `:sent`). That
  # process can stop before it takes the request, for example at its idle
  # time: then the request goes on a new connection with its body, which no
  # read changed.
  defp start_multiplex(state, pid) do
    ref = make_ref()

    body =
      case state.body do
        {:stream, _enumerable} -> :stream
        body -> body
      end

    send(pid, {:request, self(), ref, {state.method, state.path, state.headers, body}})
    Process.put(@credited, 0)

    %{
      state
      | phase: :open,
        multiplex: pid,
        request_ref: ref,
        protocol: :http2,
        monitor: Process.monitor(pid),
        body_end: if(body == :stream, do: :waiting, else: :sent)
    }
    |> watch_time()
    |> put()
  end

  # The flow of a response body on a shared connection. The connection does
  # not stop for one request. Thus the server gets the window of the stream
  # back only for the bytes of DATA that left the process (the credit): a
  # reader took them, the content decoder used them, or the process dropped
  # them. The credit goes to the process of the connection in steps of
  # `@credit_step` or more: a response that is smaller sends no message.
  # The data that the process holds is thus not larger than the window of
  # the stream: see `tla/Http2Credit.tla`.
  #
  # While the process has the limit of bytes that no reader took, it waits
  # for the reader, and not for the network: the receive timeout does not
  # apply, as for a process that does not read its socket.
  defp flow(%{phase: :open, multiplex: pid} = state) when is_pid(pid) do
    inflight = Process.get(@inflight)
    credited = Process.get(@credited)
    credit = released(state, inflight, credited) - credited

    if credit >= @credit_step do
      send(pid, {:credit, state.request_ref, credit})
      Process.put(@credited, credited + credit)
    end

    paused? = not may_read?()
    if state.paused? == paused?, do: state, else: %{state | paused?: paused?}
  end

  defp flow(state), do: state

  # The bytes of DATA that left the process. With no decoder, they are the
  # bytes of the pieces that a reader took. A decoder gives its pieces
  # while the process is below its limit: below the limit, the decoder used
  # each byte that came. At the limit, the decoder can have bytes that it
  # did not use: the result is the credit that went. After the end of the
  # stream, the decoder gives pieces to the limit or to its end: no credit
  # goes for a stream that ended. The data of a response with no body, and
  # of a redirect, does not stay.
  defp released(%{kind: :body, decoder: nil}, inflight, _credited),
    do: Process.get(@decoded) - inflight

  defp released(%{kind: :body}, inflight, credited) when inflight < @limit do
    if Process.get(@decoding) or Process.get(@waits),
      do: credited,
      else: Process.get(@encoded) || 0
  end

  defp released(%{kind: :body}, _inflight, credited), do: credited
  defp released(state, _inflight, _credited), do: state.discarded

  # ---------------------------------------------------------------------------
  # The request body from a stream
  # ---------------------------------------------------------------------------

  # A short process reads the stream, and gives each chunk when the
  # previous chunk is on the network. Thus the process of the request
  # answers each message while the stream gives its chunks.
  defp start_pump(%{phase: :open, body: {:stream, enumerable}} = state) do
    owner = self()
    ref = make_ref()
    pid = spawn_link(fn -> pump(owner, ref, enumerable) end)
    %{state | pump: {pid, ref}}
  end

  defp start_pump(state), do: state

  defp pump(owner, ref, enumerable) do
    Enum.each(enumerable, fn chunk ->
      send(owner, {ref, :chunk, Bytes.to_binary!(chunk, "The request body")})

      receive do
        {^ref, :next} -> :ok
      end
    end)

    send(owner, {ref, :eof})
  catch
    _kind, reason -> send(owner, {ref, :error, reason})
  end

  # The pending bytes go on the network, and the socket gives its next
  # message. A chunk of the stream that is on the network lets the stream
  # give the next one.
  defp write_pending(state) do
    case write_body(state.conn, state.request_ref, state.pending, state.body_end) do
      {:ok, conn, pending, body_end} ->
        state = %{state | conn: conn, pending: pending, body_end: body_end}

        if pending == "" and state.ack?,
          do: next_message(%{ack_pump(state) | ack?: false}),
          else: next_message(state)

      {:error, conn, reason} ->
        network_failure(%{state | conn: conn}, reason)
        Process.get(@state)
    end
  end

  defp ack_pump(%{pump: {pid, ref}} = state) do
    send(pid, {ref, :next})
    state
  end

  # A piece of the body from a stream. On a shared connection, its process
  # sends it, and answers `:sent`.
  defp write_chunk(%{multiplex: pid} = state, chunk) when is_pid(pid),
    do: send(pid, {:body, state.request_ref, chunk})

  defp write_chunk(state, chunk),
    do: %{state | pending: chunk, ack?: true} |> write_pending() |> put()

  # The end of the body from a stream.
  defp write_end(%{multiplex: pid} = state) when is_pid(pid) do
    send(pid, {:body, state.request_ref, :eof})
    %{state | body_end: :sent} |> watch_time() |> put()
  end

  defp write_end(state),
    do: %{state | body_end: :ready} |> write_pending() |> watch_time() |> put()

  # The count of the bytes of a body from a stream with a `Content-Length`
  # of the caller. Returns `false` for a piece that the length does not
  # permit: the piece does not go.
  defp counted?(size) do
    case Process.get(@unsent) do
      nil ->
        true

      unsent when size <= unsent ->
        Process.put(@unsent, unsent - size)
        true

      _unsent ->
        false
    end
  end

  # The body from a stream gave more or fewer bytes than its
  # `Content-Length`. The server would read the bytes of a later request
  # as the rest of the body, or the rest of the body as a later request.
  # Thus the request fails, and its connection closes: it does not go back
  # to the pool. On a shared connection of HTTP/2, the stream of the
  # request gets a RST_STREAM frame (RFC 9113, section 8.1.1). See
  # `tla/RequestFraming.tla`.
  defp length_failure(state), do: state |> stop() |> fail(:content_length_mismatch)

  # The request does not read its body to the end: the stream of the body
  # stops. The response can come before the end of the body, thus the
  # stream stops only when the request stops to send it.
  defp kill_pump(%{pump: {pid, _ref}} = state) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    release_body(state.body)
    %{state | pump: nil}
  end

  defp kill_pump(state), do: state

  # A body of `Web.Request.new/2` is a stream, and the stream has a process
  # after the start of its read.
  defp release_body({:stream, stream}) do
    with %Web.ReadableStream{} <- stream,
         {:ok, pid} <- Web.ReadableStream.__process__(stream),
         do: Web.Stream.terminate_and_wait(pid, :cancel, :request_complete)
  end

  # ---------------------------------------------------------------------------
  # The end of the request
  # ---------------------------------------------------------------------------

  # Closes each part of the request that runs.
  defp stop(state) do
    state
    |> stop_phase()
    |> kill_pump()
    |> Map.merge(%{phase: :closed, deadline: :infinity, kind: :closed})
  end

  defp stop_phase(%{phase: :checkout} = state), do: cancel_checkout(state)

  defp stop_phase(%{phase: :connect, connector: {pid, ref}} = state) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    monitor = Process.monitor(pid)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end

    # The connection can be in the process already, when the connect ended
    # just before the stop.
    receive do
      # coveralls-ignore-next-line
      {^ref, {:ok, conn}} -> Conn.close(conn)
    after
      0 -> :ok
    end

    release(%{state | connector: nil}, :closed)
  end

  # The timer of a wait stops. A message of a timer that ended before the
  # stop finds no wait: the process ignores it.
  defp stop_phase(%{phase: :wait} = state) do
    :erlang.cancel_timer(state.request_ref)
    %{state | request_ref: nil}
  end

  defp stop_phase(%{multiplex: pid} = state) when is_pid(pid) do
    send(pid, {:cancel, state.request_ref})
    Process.demonitor(state.monitor, [:flush])
    %{state | multiplex: nil, monitor: nil}
  end

  defp stop_phase(state), do: state |> close_conn() |> release(:closed)

  # The pool can give a connection before it gets the cancel: the process
  # gives the connection back.
  defp cancel_checkout(state) do
    slot = state.slot
    monitor = state.monitor
    send(state.pool, {:cancel, self(), slot})

    receive do
      {^slot, {:conn, conn}} -> cancel_checkout(%{state | conn: conn} |> checkin())
      {^slot, :connect} -> cancel_checkout(release(state, :closed))
      {^slot, :canceled} -> Process.demonitor(monitor, [:flush])
      # The pool stopped before it got the request, or with the
      # application.
      # coveralls-ignore-next-line
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    end

    %{state | slot: nil, monitor: nil}
  end

  defp fail(state, reason) do
    emit({:error, reason})
    Process.put(@head, :off)
    put(%{state | phase: :failed, deadline: :infinity, kind: :closed})
  end

  # ---------------------------------------------------------------------------
  # The events of the response
  # ---------------------------------------------------------------------------

  # The time of a message of the network. Before the status of a response,
  # the message has the first byte of the response.
  defp response_event({:received, time}, state), do: received(state, time)

  # The connection and the request of a shared connection.
  defp response_event({:sent, connection, request_start}, state) do
    put_times(%{connection: connection, request_start: request_start})
    state
  end

  # The final network-response start time is the time of the first byte of
  # the response, and the first interim network-response start time is the
  # time of the first interim response.
  defp response_event({:status, status}, state) do
    times = Process.get(@times)
    {received_at, byte_at} = Process.get(@received)
    start = byte_at || received_at

    first_interim =
      if status in 100..199 and times.first_interim_start == 0.0,
        do: start,
        else: times.first_interim_start

    put_times(%{final_response_start: start, first_interim_start: first_interim})
    %{state | status: status, started?: true}
  end

  # An informational response (a status from 100 to 199, but not 101) comes
  # before the response. The Fetch Standard ignores it. The next message
  # has the first byte of the next response.
  defp response_event({:headers, _headers}, %{kind: :head, status: status} = state)
       when status in 100..199 and status != 101 do
    {received_at, _byte_at} = Process.get(@received)
    Process.put(@received, {received_at, nil})
    %{state | status: nil}
  end

  # The final head is complete: the limit of the head ends. The body has
  # the receive timeout only.
  defp response_event({:headers, headers}, %{kind: :head} = state) do
    Process.put(@head, :off)

    location = location(headers)
    kind = kind(state, location)

    # A response with more content codings than the setting
    # `:max_content_codings` is a network error: the request gets no head.
    case if(kind == :body, do: ContentDecoder.new(headers)) do
      {:error, reason} -> state |> stop() |> failed(reason)
      decoder -> head(kind, decoder, headers, location, state)
    end
  end

  # The decoder keeps the data: `drain/1` takes its output. The steps of
  # "HTTP-network fetch" for the transmitted bytes: the content encoding of
  # the response body info (see `timing/0`), and its encoded size.
  defp response_event({:data, data}, %{kind: :body} = state) do
    Process.put(@encoded, (Process.get(@encoded) || 0) + byte_size(data))

    case state.decoder do
      nil ->
        emit_piece(data)
        state

      decoder ->
        %{state | decoder: ContentDecoder.push(decoder, data)}
    end
  end

  # The body of a redirect goes away. A large body closes the connection,
  # and the redirect continues.
  defp response_event({:data, data}, %{kind: :discard} = state) do
    discarded = state.discarded + byte_size(data)

    if discarded > @limit do
      emit(:done)
      stop(state)
    else
      %{state | discarded: discarded}
    end
  end

  # The data of a response with no body goes away. Its count is for the
  # credit of a shared connection: see `flow/1`.
  defp response_event({:data, data}, %{kind: :null} = state) do
    %{state | discarded: state.discarded + byte_size(data)}
  end

  # The end of a body that the decoder has: `drain/1` gives the end after
  # the last piece.
  defp response_event(:done, %{kind: :body, decoder: decoder} = state) when decoder != nil do
    %{state | decoder: ContentDecoder.finish(decoder), received?: true}
  end

  defp response_event(:done, %{kind: kind} = state) when kind != :closed, do: finished(state)

  # The server stopped the stream of the request on the shared connection:
  # `stream_failure/2` sends the request again, or gives the error. A
  # connection of the pool is a connection of HTTP/1.1: it has no such
  # event.
  defp response_event({:error, reason}, %{kind: kind} = state) when kind != :closed do
    %{state | failure: reason, kind: :closed}
  end

  # Trailers, data of a response with no body, and each event after a stop.
  defp response_event(_event, state), do: state

  # The head of a response goes to the request. The decoder of a body
  # starts with it.
  defp head(kind, decoder, headers, location, state) do
    emit({:head, kind, state.status, headers, location, state.protocol})

    case kind do
      :body ->
        put_times(%{codings: ResourceTiming.values(headers, "content-encoding")})
        %{state | kind: :body, decoder: decoder}

      :redirect_error ->
        stop(state)

      kind ->
        %{state | kind: kind}
    end
  end

  defp finished(%{multiplex: pid} = state) when is_pid(pid) do
    emit(:done)
    Process.demonitor(state.monitor, [:flush])

    kill_pump(%{
      state
      | phase: :done,
        multiplex: nil,
        monitor: nil,
        kind: :closed,
        deadline: :infinity
    })
  end

  defp finished(state) do
    emit(:done)
    %{state | phase: :finished, kind: :closed}
  end

  defp failed(state, reason) do
    emit({:error, reason})
    %{state | phase: :failed, kind: :closed}
  end

  # A piece of the body counts in the bytes that the process has, and in
  # the decoded size.
  # A piece answers the reader that waits.
  defp emit_piece(piece) do
    emit({:data, piece})
    Process.put(@inflight, Process.get(@inflight) + byte_size(piece))
    Process.put(@decoded, Process.get(@decoded) + byte_size(piece))
    Process.put(@reader, false)
    Process.put(@idle, 0)
  end

  defp received(state, time) do
    {_received_at, byte_at} = Process.get(@received)
    first? = byte_at == nil and state.kind == :head and state.status == nil
    Process.put(@received, {time, if(first?, do: time, else: byte_at)})
    state
  end

  defp put_times(changes), do: Process.put(@times, Map.merge(Process.get(@times), changes))

  # The decoder gives its pieces while the process has less than the limit
  # of bytes that no reader took. Thus a small compressed chunk that expands
  # much does not fill the memory. The pulls of one drain share the budget
  # of one pull: a pull that gives a small piece gives the units that it
  # did not use to the next pull. When the budget is spent, the next pull
  # goes to a message: see `yield/2`. Thus one message of the process does
  # the work of one budget at most, also when each pull gives one byte.
  #
  # A decoder that waits for a reader does no work: the data of a shared
  # connection goes to its input, up to the window of the stream.
  defp drain(%{kind: :body, decoder: decoder} = state) when decoder != nil do
    if Process.get(@waits), do: state, else: drain(state, ContentDecoder.budget(), false)
  end

  defp drain(state), do: state

  # `piece?` is `true` after a piece of this drain.
  defp drain(state, budget, piece?) do
    cond do
      Process.get(@inflight) >= @limit ->
        state

      budget <= 0 ->
        yield(state, piece?)

      true ->
        case ContentDecoder.pull(state.decoder, budget) do
          {:piece, piece, decoder, left} ->
            emit_piece(piece)
            drain(%{state | decoder: decoder}, left, true)

          {:more, decoder} ->
            %{state | decoder: decoder}

          {:done, decoder} ->
            finished(%{state | decoder: decoder})

          {:yield, decoder} ->
            yield(%{state | decoder: decoder}, piece?)
        end
    end
  rescue
    error in ContentDecoder.Error -> state |> stop() |> failed(error)
  end

  # The decoder has more work. The message `@decode` goes to the end of the
  # mailbox: the process handles the messages before it first. The mailbox
  # has one such message at most. The flag is set before the send.
  #
  # A drain with no piece while no reader waits counts in `@idle`. After
  # `@max_idle` such drains, the decoder waits for a reader with its work,
  # and no message comes: `read/0` continues the work. The process does
  # not read its socket while the decoder waits.
  defp yield(state, piece?) do
    idle = Process.get(@idle)
    idle = if piece? or Process.get(@reader), do: idle, else: idle + 1
    Process.put(@idle, idle)

    cond do
      idle >= @max_idle ->
        Process.put(@waits, true)

      Process.get(@decoding) ->
        :ok

      true ->
        Process.put(@decoding, true)
        send(self(), @decode)
    end

    state
  end

  defp emit(event), do: Process.put(@events, :queue.in(event, Process.get(@events)))

  @doc """
  The kind of a response with the status `status` and the header list `headers`,
  and its location, as in the event of the head.
  """
  @spec response_kind(Web.Request.t(), non_neg_integer(), [{String.t(), String.t()}]) ::
          {:body | :null | :discard | :redirect_error, String.t() | :failure | nil}
  def response_kind(request, status, headers) do
    location = location(headers)
    response = %{status: status, method: request.method, redirect: redirect_mode(request)}
    {kind(response, location), location}
  end

  # "Extract header list values": the field `Location` has one value only. Two
  # fields or more give failure, and the redirect is a network error, as the
  # Fetch Standard specifies.
  defp location(headers) do
    case for({"location", value} <- headers, do: value) do
      [] -> nil
      [value] -> value
      _values -> :failure
    end
  end

  # "HTTP fetch" of the Fetch Standard: in the redirect mode "error", a
  # redirect status is a network error, also with no `Location`. Only
  # "HTTP-redirect fetch" (the mode "follow") gives the response when it has
  # no `Location`.
  defp kind(%{status: status, redirect: "error"}, _location)
       when status in @redirect_statuses,
       do: :redirect_error

  defp kind(%{status: status, redirect: "follow"}, location)
       when status in @redirect_statuses and location != nil,
       do: :discard

  defp kind(%{status: status, method: method}, _location)
       when method == "HEAD" or status in @null_body_statuses,
       do: :null

  defp kind(_state, _location), do: :body

  # ---------------------------------------------------------------------------
  # The time limits
  # ---------------------------------------------------------------------------

  # The receive timeout starts when the request is on the network, and
  # again at each message. It does not apply while the process does not
  # read its socket, nor after the end of the response. The limit of the
  # response head starts at the first of these times: see
  # `start_head_limit/1`.
  defp watch_time(state) do
    start_head_limit(state)
    receive_time(state)
  end

  defp receive_time(%{phase: :open, body_end: :sent, paused?: false, received?: false} = state)
       when state.timeout != :infinity do
    %{state | deadline: now() + state.timeout}
  end

  defp receive_time(%{phase: :open} = state), do: %{state | deadline: :infinity}
  defp receive_time(state), do: state

  # The request and its body are on the network: the limit of the head
  # starts, one time for the request. A head that came before the end of
  # the body ended the limit already.
  defp start_head_limit(%{phase: :open, body_end: :sent}) do
    with {:ready, time} <- Process.get(@head),
         do: Process.put(@head, {:until, now() + time})
  end

  defp start_head_limit(_state), do: :ok

  # The time until the end of the limit of the head, or `:infinity`.
  defp head_time do
    case Process.get(@head) do
      {:until, time} -> remaining(time)
      _ready_or_off -> :infinity
    end
  end

  defp remaining(:infinity), do: :infinity
  defp remaining(time), do: max(time - now(), 0)

  defp deadline(:infinity), do: :infinity
  defp deadline(time), do: now() + time

  defp now, do: System.monotonic_time(:millisecond)

  defp put(state) do
    Process.put(@state, state)
    :ok
  end

  # ---------------------------------------------------------------------------
  # The parts of the request
  # ---------------------------------------------------------------------------

  defp scheme(%Web.URL{protocol: "https:"}), do: :https
  defp scheme(%Web.URL{protocol: "http:"}), do: :http

  defp port(%Web.URL{port: "", protocol: "https:"}), do: 443
  defp port(%Web.URL{port: ""}), do: 80
  defp port(%Web.URL{port: port}), do: String.to_integer(port)

  # The query of the request target, with its "?". An empty query keeps the
  # "?": the URL "http://a/?" asks for "/?". The query includes the changes
  # of the URLSearchParams of the URL.
  defp query(url) do
    case Web.URL.__query__(url) do
      nil -> ""
      query -> "?" <> query
    end
  end

  defp redirect_mode(request), do: request.options[:redirect] || request.redirect || "follow"

  defp request_body(%Web.Request{body: nil}), do: nil

  # The data of the body is in memory. Send it as one block, thus the
  # request has a content length.
  defp request_body(%Web.Request{body: %Web.ReadableStream{} = body, body_source: source})
       when not is_nil(source) do
    {:data, Enum.map_join(body, &request_chunk/1)}
  end

  defp request_body(%Web.Request{body: %Web.ReadableStream{} = body}), do: {:stream, body}

  defp request_body(%Web.Request{body: body}) when is_binary(body) or is_list(body),
    do: {:data, body}

  defp request_body(%Web.Request{body: body}) do
    if Enumerable.impl_for(body) do
      {:stream, body}
    else
      raise Web.TypeError, "The request body is not valid: #{inspect(body)}"
    end
  end

  # A chunk of a request body is a chunk of bytes, as the Fetch Standard
  # specifies.
  defp request_chunk(chunk), do: Bytes.to_binary!(chunk, "The request body")

  # The headers that the steps "fetch" and "HTTP-network-or-cache fetch" of
  # the Fetch Standard add to the request, in their sequence.
  #
  # First the header `Accept` of the steps "fetch": "If request's header list
  # does not contain `Accept`, then: Let value be `*/*`". The Standard has a
  # different value for some destinations, but the destination of each
  # `Web.Request` is the empty string.
  #
  # Then the length of a request with no body: "If httpRequest's body is null
  # and httpRequest's method is `POST` or `PUT`, then set
  # contentLengthHeaderValue to `0`". Some servers refuse such a request with
  # no length (411). The encoders of the two protocols add the length of a
  # body.
  #
  # Then the referrer: "If httpRequest's referrer is a URL", append
  # (`Referer`, referrerValue). In the Standard, the caller cannot give a
  # `Referer`. Here a `Referer` of the caller stays, and no second one goes:
  # RFC 9110 (section 10.1.3) permits one value.
  #
  # Then the default `User-Agent` value: "If httpRequest's header list
  # does not contain `User-Agent`, then user agents should append
  # (`User-Agent`, default `User-Agent` value)". The step is here for
  # HTTP/1.1 and HTTP/2: thus the two protocols send the same value.
  #
  # Then the headers of the cache mode. These steps come before the step
  # "If httpCache is null, then set httpRequest's cache mode to no-store":
  # thus they use the cache mode of the request, also with no HTTP cache. See
  # `Web.Dispatcher.HTTP.Cache` for the cache.
  #
  # Then the request with no header `accept-encoding`: it gets the codings
  # that the body decoder knows. A request with the header `range` gets
  # `identity`, as the Fetch Standard specifies: the range is a range of the
  # bytes that the server has.
  #
  # The priority of the request is not a step of "HTTP-network-or-cache
  # fetch": see `priority_header/2`.
  @doc false
  @spec request_headers(Web.Request.t(), term()) :: Web.Headers.t()
  def request_headers(request, body) do
    headers =
      request.headers
      |> Web.Headers.__put_new__("Accept", "*/*")
      |> length_header(request.method, body)
      |> referrer_header(request.referrer)
      |> Web.Headers.__put_new__("User-Agent", HTTP.user_agent())
      |> cache_headers(request.cache)
      |> priority_header(request.options[:priority])

    cond do
      Web.Headers.__has_lower__(headers, "accept-encoding") ->
        headers

      Web.Headers.__has_lower__(headers, "range") ->
        Web.Headers.__put_new__(headers, "Accept-Encoding", "identity")

      true ->
        Web.Headers.__put_new__(headers, "Accept-Encoding", ContentDecoder.accept_encoding())
    end
  end

  defp length_header(headers, method, nil) when method in ["POST", "PUT"],
    do: Web.Headers.__put_new__(headers, "Content-Length", "0")

  defp length_header(headers, _method, _body), do: headers

  # The referrer is `""` for no referrer: see `Web.Internal.Referrer`.
  defp referrer_header(headers, ""), do: headers
  defp referrer_header(headers, url), do: Web.Headers.__put_new__(headers, "Referer", url)

  @conditional_headers ~w(if-modified-since if-none-match if-unmodified-since if-match if-range)

  # "If httpRequest's cache mode is "default" and httpRequest's header list
  # contains `If-Modified-Since`, `If-None-Match`, `If-Unmodified-Since`,
  # `If-Match`, or `If-Range`, then set httpRequest's cache mode to
  # "no-store"."
  defp cache_headers(headers, "default") do
    if Enum.any?(@conditional_headers, &Web.Headers.__has_lower__(headers, &1)),
      do: cache_headers(headers, "no-store"),
      else: headers
  end

  # "If httpRequest's cache mode is "no-cache", ..., and httpRequest's
  # header list does not contain `Cache-Control`, then append
  # (`Cache-Control`, `max-age=0`)." The flag "prevent no-cache
  # cache-control header modification" is not set for a request of `fetch`.
  defp cache_headers(headers, "no-cache"),
    do: Web.Headers.__put_new__(headers, "Cache-Control", "max-age=0")

  # "If httpRequest's cache mode is "no-store" or "reload"": append
  # (`Pragma`, `no-cache`) and (`Cache-Control`, `no-cache`), each one only
  # if the header list does not contain it.
  defp cache_headers(headers, cache) when cache in ["no-store", "reload"] do
    headers
    |> Web.Headers.__put_new__("Pragma", "no-cache")
    |> Web.Headers.__put_new__("Cache-Control", "no-cache")
  end

  defp cache_headers(headers, _cache), do: headers

  # The Fetch Standard says that a user agent uses the priority of a
  # request "in an implementation-defined manner", and it names RFC 9218.
  # The priority goes as the header field `priority` of that RFC, with the
  # parameter urgency (section 4.1): 1 for "high" and 5 for "low". The
  # default urgency is 3, thus "auto" sends no field. The field is an
  # end-to-end field (section 5): it goes on HTTP/1.1 and on HTTP/2. A
  # header `priority` of the request stays: the caller knows more.
  defp priority_header(headers, "high"),
    do: Web.Headers.__put_new__(headers, "Priority", "u=1")

  defp priority_header(headers, "low"),
    do: Web.Headers.__put_new__(headers, "Priority", "u=5")

  defp priority_header(headers, _auto), do: headers
end
