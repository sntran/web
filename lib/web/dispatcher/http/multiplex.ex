defmodule Web.Dispatcher.HTTP.Multiplex do
  @moduledoc false

  # The HTTP/2 connection of one origin, for the setting `[:http2]`, and
  # for a TLS origin with the setting `[:http1, :http2]`. The requests of
  # the origin share the connection: each request is a stream of the
  # connection. This process owns the socket, and sends the events of each
  # response to the process of its request.
  #
  #   * With `[:http2]`, the process connects when it starts. A request
  #     that comes before the connection is open waits in the mailbox.
  #   * With `[:http1, :http2]`, a new connection of the pool that selects
  #     HTTP/2 becomes the shared connection: the process of its request
  #     starts this process with the open connection, see `share/2`. Only
  #     one process of an origin registers: a second connection closes.
  #   * When the server allows no more streams now, a request waits in a
  #     queue until a stream ends.
  #   * A request body goes in the window of HTTP/2: a part that is larger
  #     waits for the server to make the window larger.
  #   * A response body goes in the window of its stream. The window goes
  #     back to the server only for the bytes that a reader took: the
  #     process of the request tells them (the credit). Thus a request with
  #     a slow reader holds one window of data at most, and it does not
  #     stop the other requests: the window of the connection goes back
  #     when the data comes. See `tla/Http2Credit.tla`.
  #   * The process monitors each process of a request. A request whose
  #     process stops is cancelled.
  #   * When the connection fails, each request on it gets the error, and
  #     the process stops. When the server closes the connection for new
  #     streams, the next requests use a new process. Thus a connection
  #     that closes never takes new requests. A request in the queue did not
  #     go to the server: it gets `:unprocessed`, and goes again on a new
  #     connection. When the server accepted no stream of the connection,
  #     the error is `:refused`. For the two errors, the request goes again
  #     2 times at most: see `Web.Dispatcher.HTTP.HTTP2.unprocessed/1`, and
  #     `tla/SharedConnection.tla`.
  #   * A connection that gave the status 421 (Misdirected Request) to a
  #     request takes no new requests: the process leaves the registry
  #     before the request gets the status. Thus the new attempt of the
  #     request goes on a different connection, as the Fetch Standard
  #     specifies. The other requests of the connection continue, and the
  #     connection closes after them. See `misdirected/2` and
  #     `tla/Misdirected.tla`.
  #   * A connection with no request and no tunnel (no stream, and no
  #     request in the queue) for the idle time closes: the setting
  #     `:pool_idle_timeout`, 4000 ms by default, as for a pool (see
  #     `Web.Application.pool_idle_timeout/0`). The process leaves the
  #     registry first, thus the next request of the origin starts a new
  #     connection. Then it sends GOAWAY with NO_ERROR (RFC 9113, section
  #     6.8), closes the socket, and stops. The last stream identifier of
  #     the GOAWAY frame is 0: the client permits no push, thus the server
  #     started no stream. A request that found the process in the registry
  #     before the stop, and sent its message after the stop, gets the stop
  #     from its monitor: it goes on a new connection, and the new attempt
  #     does not count as a refusal. A new request stops the time, and the
  #     end of the last stream starts it again. See
  #     `{:timeout, timer, :idle}`, `tla/SharedConnection.tla`, and
  #     `test/tla/shared_connection_conformance_test.exs`. Thus a program
  #     that fetches from many HTTP/2 origins does not keep a process and a
  #     socket for each origin.
  #
  # The messages of a request: `{:request, pid, ref, {method, path,
  # headers, body}}`, then `{:body, ref, chunk}` and `{:body, ref, :eof}`
  # for a body from a stream, `{:credit, ref, bytes}` for the bytes of the
  # response body that a reader took, and `{:cancel, ref}`. The answers:
  # `{ref, :events, events}`, and `{ref, :sent}` when a chunk of the body is
  # on the network. For a body from a stream, the process also sends
  # `{ref, :sent}` when it takes the request: the process of the request
  # starts to read the stream only then. Thus a request that this process
  # did not take can go on a new connection with its body. See
  # `Web.Dispatcher.HTTP.Exchange`.
  #
  # A tunnel of the extended CONNECT (RFC 8441) is a stream of the
  # connection also: it counts for the limit of the streams of the server,
  # and its data has the flow by credit. Its messages: `{:tunnel, pid, tag,
  # {protocol, path, headers}}`, then `{:write, tag, binary}`, `{:finish,
  # tag}`, `{:credit, tag, bytes}`, and `{:cancel, tag}`. The tag is an
  # alias of the process of the tunnel: the answers go to it. See
  # `Web.Dispatcher.HTTP.Tunnel` and `tla/Http2Tunnel.tla`. A tunnel
  # decides only after the first SETTINGS frame of the server: it waits in
  # the queue until then.
  #
  # The times of Resource Timing: the events of each message of the socket
  # start with `{:received, time}`, the time of the message. The first
  # events of a request also have `{:sent, connection, time}`: the
  # connection timing info, and the time before the request went to the
  # HTTP client.

  use GenServer

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Internal.ResourceTiming
  alias Web.Internal.Secret

  @registry Web.Dispatcher.HTTP.Registry
  @supervisor Web.Dispatcher.HTTP.Connections

  @doc false
  def child_spec(origin) do
    %{id: {__MODULE__, origin}, start: {__MODULE__, :start_link, [origin]}, restart: :temporary}
  end

  @doc false
  # `opened` is `nil`, or a connection that is open and the process that
  # owns its socket: see `share/2`.
  def start_link(origin, opened \\ nil) do
    name = {:via, Registry, {@registry, key(origin)}}
    GenServer.start_link(__MODULE__, {origin, opened}, name: name)
  end

  @doc "The process of the connection of an origin. It starts at the first request."
  @spec get({:http | :https, String.t(), :inet.port_number()}) :: pid()
  def get(origin), do: lookup(origin) || start(origin)

  @doc """
  The process of the connection of an origin, or `nil` when the origin has
  no connection that takes new streams. No connection starts.
  """
  @spec lookup({:http | :https, String.t(), :inet.port_number()}) :: pid() | nil
  def lookup(origin) do
    case Registry.lookup(@registry, key(origin)) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  defp start(origin) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, origin}) do
      {:ok, pid} -> pid
      # Two requests started the process at the same time.
      # coveralls-ignore-next-line
      {:error, {:already_started, pid}} -> pid
    end
  end

  @doc """
  Makes a new connection of the pool the shared connection of its origin,
  and returns the process of the shared connection. The process of a
  request calls it, after the connection selected HTTP/2: the connection
  has the options of `Web.Dispatcher.HTTP.Exchange.connect_options/2`, and
  its socket is in the passive mode.

  The registry has one process for each origin: the start of the process
  is the check. The process of the request gives the socket to the new
  process, and then sends its request, as for `get/1`. The new process
  takes the socket at that request, or when the process of the request
  stops: thus no message of the socket goes to a different process. When
  the origin has a process already, the new connection closes, and the
  result is that process.
  """
  @spec share({:http | :https, String.t(), :inet.port_number()}, HTTP2.t()) :: pid()
  def share(origin, conn) do
    spec = %{child_spec(origin) | start: {__MODULE__, :start_link, [origin, {conn, self()}]}}

    case DynamicSupervisor.start_child(@supervisor, spec) do
      {:ok, pid} ->
        # A socket that closed gives an error: the new process finds the
        # close when it takes the socket.
        _result = HTTP2.controlling_process(conn, pid)
        pid

      {:error, {:already_started, pid}} ->
        HTTP2.close(conn)
        pid
    end
  end

  defp key(origin), do: {__MODULE__, origin}

  @impl true
  def init({origin, opened}) do
    state = %{
      origin: origin,
      conn: nil,
      failed: nil,
      # The idle time (the setting `:pool_idle_timeout`), and the timer of
      # the idle stop while the connection has no request: see
      # `watch_idle/1`.
      idle_timeout: Web.Application.pool_idle_timeout(),
      idle_timer: nil,
      # The settings of the server came: they come in its first frame.
      ready?: false,
      # The process that gives the socket, and its monitor, until this
      # process takes the socket: see `share/2`.
      opener: nil,
      # The requests by the reference of the process of the request, the
      # references of the HTTP client, the monitors, and the queue.
      entries: %{},
      refs: %{},
      monitors: %{},
      queue: :queue.new()
    }

    case opened do
      nil -> {:ok, state, {:continue, :connect}}
      {conn, pid} -> {:ok, %{state | conn: conn, opener: {pid, Process.monitor(pid)}}}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    {scheme, host, port} = state.origin

    options =
      scheme
      |> Exchange.connect_options([:http2])
      |> Keyword.merge(mode: :active)

    case Exchange.open_connection(scheme, host, port, options) do
      {:ok, conn} ->
        noreply(%{state | conn: conn})

      # Each request in the mailbox gets the error, then the process
      # stops. A new request starts a new process.
      {:error, reason} ->
        Registry.unregister(@registry, key(state.origin))
        {:noreply, %{state | failed: reason}, 0}
    end
  end

  # A report of the process, and `:sys.get_status/1`, show no value of a
  # header field with credentials: the requests and the tunnels keep their
  # header fields, and the table of HPACK of the server can have
  # `set-cookie`. See `Web.Internal.Secret`.
  @impl true
  def format_status(status), do: Secret.format_status(status)

  @impl true
  def handle_info(:timeout, %{failed: reason} = state) when reason != nil do
    {:stop, :normal, state}
  end

  def handle_info({:request, pid, ref, _request}, %{failed: reason} = state)
      when reason != nil do
    send(pid, {ref, :events, [{:error, reason}]})
    {:noreply, state, 0}
  end

  def handle_info({:tunnel, _pid, tag, _request}, %{failed: reason} = state)
      when reason != nil do
    send(tag, {tag, {:error, reason}})
    {:noreply, state, 0}
  end

  def handle_info(_message, %{failed: reason} = state) when reason != nil do
    {:noreply, state, 0}
  end

  # The connection had no request and no tunnel for the idle time. The
  # process leaves the registry before it stops: a request after this time
  # starts a new connection. The close sends GOAWAY with NO_ERROR. A
  # request that sent its message before the stop gets the stop from its
  # monitor, and goes on a new connection: see
  # `Web.Dispatcher.HTTP.Exchange`. The message of a timer that ended
  # before a new request finds a different timer, or no timer.
  def handle_info({:timeout, timer, :idle}, %{idle_timer: timer} = state) do
    :ok = Registry.unregister(@registry, key(state.origin))
    {:ok, conn} = HTTP2.close(state.conn)
    {:stop, :normal, %{state | conn: conn, idle_timer: nil}}
  end

  def handle_info({:timeout, _timer, :idle}, state), do: {:noreply, state}

  # The process that gives the socket sends its request after the socket:
  # this process takes the socket first.
  def handle_info({:request, pid, _ref, _request} = message, %{opener: {pid, monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    handle_info(message, take(state))
  end

  # That process stopped before its request. The socket came to this
  # process, or it closed when that process stopped.
  def handle_info({:DOWN, monitor, :process, _down, _reason}, %{opener: {_pid, monitor}} = state) do
    state |> take() |> check() |> noreply()
  end

  def handle_info({:request, pid, ref, {method, path, headers, body}}, state) do
    monitor = Process.monitor(pid)

    entry = %{
      kind: :request,
      pid: pid,
      ref: ref,
      monitor: monitor,
      request: {method, path, headers},
      body: body,
      request_ref: nil,
      pending: "",
      body_end: :sent,
      ack?: false,
      # The final network-request start time, and the first events went to
      # the process of the request.
      request_start: 0.0,
      sent?: false
    }

    state = %{
      state
      | entries: Map.put(state.entries, ref, entry),
        monitors: Map.put(state.monitors, monitor, ref),
        queue: :queue.in(ref, state.queue)
    }

    # The process of the request starts to read a body from a stream only
    # now: see the messages above.
    if body == :stream, do: send(pid, {ref, :sent})

    state |> check() |> noreply()
  end

  def handle_info({:tunnel, pid, tag, request}, state) do
    monitor = Process.monitor(pid)

    entry = %{
      kind: :tunnel,
      pid: pid,
      ref: tag,
      monitor: monitor,
      request: request,
      request_ref: nil,
      # The bytes of the current write that wait for a window, the writes
      # after it, and the acknowledgement of the current write.
      pending: "",
      writes: :queue.new(),
      ack?: false,
      # The end of the side of the owner: `:waiting`, `:ready` after
      # `{:finish, tag}`, and `:sent` after its END_STREAM flag.
      body_end: :waiting,
      # The server ended its side.
      ended?: false
    }

    state = %{
      state
      | entries: Map.put(state.entries, tag, entry),
        monitors: Map.put(state.monitors, monitor, tag),
        queue: :queue.in(tag, state.queue)
    }

    state |> check() |> noreply()
  end

  # The writes of a tunnel wait in their sequence. A write after the end of
  # the side of the owner is an error of the owner: the stream stops.
  def handle_info({:write, tag, data}, state) do
    case Map.fetch(state.entries, tag) do
      {:ok, %{body_end: :waiting, ack?: true} = entry} ->
        put_entry(state, %{entry | writes: :queue.in(data, entry.writes)}) |> noreply()

      {:ok, %{body_end: :waiting} = entry} ->
        entry = %{entry | pending: data, ack?: true}
        state |> put_entry(entry) |> write(entry) |> check() |> noreply()

      {:ok, entry} ->
        fail(entry, Conn.error(:http2, :request_is_not_streaming))
        state |> cancel(tag) |> check() |> noreply()

      # The tunnel ended while the write was on its way.
      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:finish, tag}, state) do
    case Map.fetch(state.entries, tag) do
      {:ok, %{body_end: :waiting} = entry} ->
        entry = %{entry | body_end: :ready}
        state |> put_entry(entry) |> write(entry) |> check() |> noreply()

      # A second end, or a tunnel that ended.
      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:body, ref, chunk}, state) do
    case Map.fetch(state.entries, ref) do
      {:ok, entry} ->
        entry =
          if chunk == :eof,
            do: %{entry | body_end: :ready},
            else: %{entry | pending: chunk, ack?: true}

        state |> put_entry(entry) |> write(entry) |> check() |> noreply()

      # The response ended while the chunk was on its way.
      # coveralls-ignore-next-line
      :error ->
        {:noreply, state}
    end
  end

  # A request that ended has no entry, and its stream is closed: its credit
  # has no effect. A write that failed closed the connection: each request
  # gets the error.
  def handle_info({:credit, ref, bytes}, state) do
    request_ref = get_in(state.entries, [ref, :request_ref])
    conn = state.conn |> HTTP2.credit(request_ref, bytes) |> elem(1)
    %{state | conn: conn} |> check() |> noreply()
  end

  def handle_info({:cancel, ref}, state), do: state |> cancel(ref) |> check() |> noreply()

  # A request that ends removes its monitor, thus each monitor that stops is
  # of a request that runs.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    state |> cancel(Map.fetch!(state.monitors, monitor)) |> check() |> noreply()
  end

  def handle_info(message, state) do
    time = ResourceTiming.now()

    case HTTP2.stream(state.conn, message) do
      :unknown ->
        state

      {:ok, conn, responses} ->
        %{state | conn: conn, ready?: true}
        |> leave()
        |> deliver(responses, time)
        |> write_all()
        |> check()

      # The client does not ask the socket for the next message after an
      # error, for example a GOAWAY with an error code: the process asks
      # for it, thus it sees the close of the server.
      {:error, conn, reason, responses} ->
        state = %{state | conn: conn, ready?: true} |> leave() |> deliver(responses, time)

        with true <- HTTP2.open?(conn, :read),
             {:ok, conn} <- HTTP2.set_mode(conn, :active) do
          check(%{state | conn: conn})
        else
          _closed -> fail_all(state, reason)
        end
    end
    |> noreply()
  end

  defp noreply({:stop, _reason, _state} = stop), do: stop
  defp noreply(state), do: {:noreply, watch_idle(state)}

  # The timer of the idle stop runs while the connection has no request
  # and no tunnel: no stream, and no request in the queue. A request has
  # its entry until its stream ends, also while the stream waits for a
  # reader or for a window. Before this process has the socket, the timer
  # does not run: the request of the process that gives the socket comes.
  # The value `:infinity` gives no timer.
  defp watch_idle(state) do
    case {state.idle_timer, state.opener == nil and state.entries == %{}} do
      {nil, true} ->
        %{state | idle_timer: start_timer(state.idle_timeout)}

      {timer, false} when timer != nil ->
        :erlang.cancel_timer(timer, async: true, info: false)
        %{state | idle_timer: nil}

      _same ->
        state
    end
  end

  defp start_timer(:infinity), do: nil
  defp start_timer(time), do: :erlang.start_timer(time, self(), :idle)

  # The socket came in the passive mode: the process asks for its first
  # message. A socket that closed closes the connection, and `check/1`
  # then gives each request its error.
  defp take(state) do
    conn =
      case HTTP2.set_mode(state.conn, :active) do
        {:ok, conn} -> conn
        {:error, _reason} -> state.conn |> HTTP2.close() |> elem(1)
      end

    %{state | conn: conn, opener: nil}
  end

  # A connection that takes no new stream leaves the registry before its
  # requests get their events. A request that goes again then finds no
  # process of the origin, and starts a new connection: it does not go to
  # the queue of this connection, which would give it back a second time.
  defp leave(state) do
    if not HTTP2.open?(state.conn, :write),
      do: Registry.unregister(@registry, key(state.origin))

    state
  end

  # The requests in the queue start while the server allows more streams.
  # A write that failed closed the connection: its requests get their
  # errors, and the process stops.
  defp start_queued(state) do
    with {{:value, ref}, queue} <- :queue.out(state.queue),
         entry = Map.fetch!(state.entries, ref),
         true <- startable?(state, entry) do
      %{state | queue: queue} |> open_stream(entry) |> start_queued()
    else
      _no ->
        if HTTP2.open?(state.conn, :read),
          do: state,
          else: fail_all(state, :closed)
    end
  end

  # A tunnel waits for the first SETTINGS frame of the server. With no
  # extended CONNECT, it gets its error with no stream.
  defp startable?(state, %{kind: :tunnel}) do
    case HTTP2.extended_connect(state.conn) do
      nil -> false
      false -> HTTP2.open?(state.conn)
      true -> stream_allowed?(state)
    end
  end

  defp startable?(state, _request), do: stream_allowed?(state)

  # Before the settings of the server, the client does not know its limit:
  # the connection has one stream.
  defp stream_allowed?(%{conn: conn, ready?: ready?}) do
    limit = if ready?, do: HTTP2.get_server_setting(conn, :max_concurrent_streams), else: 1
    HTTP2.open?(conn) and HTTP2.open_request_count(conn) < limit
  end

  defp open_stream(state, %{kind: :tunnel} = entry) do
    {protocol, path, headers} = entry.request

    case HTTP2.tunnel(state.conn, protocol, path, headers) do
      {:ok, conn, request_ref} ->
        entry = %{entry | request_ref: request_ref}

        %{state | conn: conn, refs: Map.put(state.refs, request_ref, entry.ref)}
        |> put_entry(entry)
        |> write(entry)

      {:error, conn, reason} ->
        fail(entry, tunnel_error(conn, reason))
        %{state | conn: conn} |> remove(entry)
    end
  end

  defp open_stream(state, entry) do
    {method, path, headers} = entry.request
    {argument, pending, body_end} = Exchange.body_argument(state.conn, entry.body)
    request_start = ResourceTiming.now()

    case HTTP2.request(state.conn, method, path, headers, argument) do
      {:ok, conn, request_ref} ->
        entry = %{
          entry
          | request_ref: request_ref,
            request_start: request_start,
            pending: entry.pending <> pending,
            body_end: merge_end(entry.body_end, body_end)
        }

        %{state | conn: conn, refs: Map.put(state.refs, request_ref, entry.ref)}
        |> put_entry(entry)
        |> write(entry)

      # An error of the socket: the write of the request failed. The server
      # closed the socket, and the close is not in the mailbox yet. The
      # server did not get the request, thus it goes again on a new
      # connection. The connection is closed, and `start_queued/1` gives
      # the other requests their errors. A write that did not complete in
      # the time limit of a send (`:timeout`) is different: a part of the
      # request can be on the network. The request gets that error.
      #
      # An error of the protocol: the connection refused the request, and
      # sent nothing. For example, the header list is larger than the limit
      # of the server. The request gets the error, and the connection stays
      # open for the other requests. `stream_allowed?/1` gives no request
      # to a connection that is closed or full.
      {:error, conn, reason} ->
        error = if Conn.closed?(reason), do: HTTP2.unprocessed(conn), else: reason
        send(entry.pid, {entry.ref, :events, [{:error, error}]})
        %{state | conn: conn} |> remove(entry)
    end
  end

  # The errors of `open_stream/2` for a tunnel. The server did not permit
  # the extended CONNECT: the owner can use HTTP/1.1.
  defp tunnel_error(_conn, {:http2, :no_extended_connect}), do: :no_extended_connect

  defp tunnel_error(conn, reason) do
    if Conn.closed?(reason), do: HTTP2.unprocessed(conn), else: reason
  end

  # A body from a stream can have its end before its stream opens.
  defp merge_end(:ready, :waiting), do: :ready
  defp merge_end(_entry_end, body_end), do: body_end

  defp put_entry(state, entry), do: %{state | entries: Map.put(state.entries, entry.ref, entry)}

  # The bytes of a request body go in the window. The process of the
  # request gets `:sent` when its chunk is on the network.
  defp write(state, %{request_ref: nil}), do: state
  defp write(state, %{kind: :tunnel} = entry), do: write_tunnel(state, entry)

  defp write(state, entry) do
    case Exchange.write_body(state.conn, entry.request_ref, entry.pending, entry.body_end) do
      {:ok, conn, pending, body_end} ->
        entry = %{entry | pending: pending, body_end: body_end}

        entry =
          if pending == "" and entry.ack? do
            send(entry.pid, {entry.ref, :sent})
            %{entry | ack?: false}
          else
            entry
          end

        put_entry(%{state | conn: conn}, entry)

      {:error, conn, reason} ->
        send(entry.pid, {entry.ref, :events, [{:error, reason}]})
        %{state | conn: conn} |> cancel(entry.ref)
    end
  end

  # The writes of a tunnel go in their sequence, in the windows. The owner
  # gets `:sent` for each write when its last byte is on the network. The
  # END_STREAM flag of the owner goes after its last write: while writes
  # wait, the end of the side of the owner waits also.
  defp write_tunnel(state, entry) do
    last? = :queue.is_empty(entry.writes)
    body_end = if last?, do: entry.body_end, else: :waiting

    case Exchange.write_body(state.conn, entry.request_ref, entry.pending, body_end) do
      {:ok, conn, pending, body_end} ->
        state = %{state | conn: conn}

        entry = %{
          entry
          | pending: pending,
            body_end: if(last?, do: body_end, else: entry.body_end)
        }

        if pending == "" and entry.ack? do
          tell(entry, :sent)
          next(state, entry)
        else
          written(state, entry)
        end

      {:error, conn, reason} ->
        fail(entry, reason)
        %{state | conn: conn} |> cancel(entry.ref)
    end
  end

  defp next(state, entry) do
    case :queue.out(entry.writes) do
      {{:value, data}, writes} -> write_tunnel(state, %{entry | pending: data, writes: writes})
      {:empty, _writes} -> written(state, %{entry | ack?: false})
    end
  end

  # The END_STREAM flag of the owner closes a stream whose server ended
  # its side.
  defp written(state, %{body_end: :sent, ended?: true} = entry), do: remove(state, entry)
  defp written(state, entry), do: put_entry(state, entry)

  # A window can be larger after a message of the server.
  defp write_all(state) do
    state.entries
    |> Map.values()
    |> Enum.filter(&(&1.request_ref != nil and (&1.pending != "" or &1.body_end == :ready)))
    |> Enum.reduce(state, &write(&2, Map.fetch!(&2.entries, &1.ref)))
  end

  # The events of each response go to the process of its request, after
  # the time of the message, and the times of the request at its first
  # events.
  defp deliver(state, responses, time) do
    grouped =
      for response <- responses,
          {request_ref, event} <- [Exchange.event(response)],
          reduce: %{} do
        acc -> Map.update(acc, request_ref, [event], &[event | &1])
      end

    # The events of a request that was cancelled go away.
    for {request_ref, events} <- grouped,
        ref = Map.get(state.refs, request_ref),
        ref != nil,
        reduce: state do
      state -> deliver(state, Map.fetch!(state.entries, ref), :lists.reverse(events), time)
    end
  end

  defp deliver(state, %{kind: :tunnel} = entry, events, _time),
    do: tunnel_events(state, entry, events)

  # The small pieces of the body join into one binary before they go, and
  # a DATA frame with no data gives no event: see
  # `Web.Dispatcher.HTTP.Exchange.join_data/1`. Thus a server that sends
  # DATA frames of one byte, or with no data, does not fill the mailbox of
  # the process of the request. Events with no data give no message: such
  # frames use no window (RFC 9113, section 10.5), and they do not start
  # the receive timeout again.
  defp deliver(state, entry, events, time) do
    case Exchange.join_data(events) do
      [] ->
        state

      events ->
        state = misdirected(state, events)
        send(entry.pid, {entry.ref, :events, timed(state, entry, [{:received, time} | events])})

        if Enum.any?(events, &final?/1),
          do: remove(state, entry),
          else: put_entry(state, %{entry | sent?: true})
    end
  end

  # The process leaves the registry before the request gets the status 421:
  # see `leave/1`. The connection has no more use after its requests, thus it
  # does not stay for the idle time.
  defp misdirected(state, events) do
    if {:status, 421} in events do
      Registry.unregister(@registry, key(state.origin))
      %{state | idle_timeout: 0}
    else
      state
    end
  end

  # The events of a tunnel. An interim response gives no message. A final
  # status that is not 2xx ends the tunnel: the stream is closed, and no
  # other message goes. A DATA frame with no data gives no message.
  defp tunnel_events(state, entry, [{:status, status}, {:headers, _headers} | rest])
       when status < 200,
       do: tunnel_events(state, entry, rest)

  defp tunnel_events(state, entry, [{:status, status}, {:headers, headers} | rest]) do
    tell(entry, {:response, status, headers})
    if status < 300, do: tunnel_events(state, entry, rest), else: remove(state, entry)
  end

  defp tunnel_events(state, entry, [{:data, ""} | rest]), do: tunnel_events(state, entry, rest)

  defp tunnel_events(state, entry, [{:data, data} | rest]) do
    tell(entry, {:data, data})
    tunnel_events(state, entry, rest)
  end

  # The server ended its side. The stream is closed when the owner ended
  # its side also.
  defp tunnel_events(state, entry, [:done | rest]) do
    tell(entry, :end)
    entry = %{entry | ended?: true}

    if entry.body_end == :sent,
      do: remove(state, entry),
      else: tunnel_events(state, entry, rest)
  end

  defp tunnel_events(state, entry, [{:error, reason} | _rest]) do
    tell(entry, {:error, reason})
    remove(state, entry)
  end

  defp tunnel_events(state, entry, []), do: put_entry(state, entry)

  # A tunnel gets its messages through the alias of its tag: after a
  # cancel, the alias is not active, and a message to it goes away.
  defp tell(%{ref: tag}, message), do: send(tag, {tag, message})

  defp fail(%{kind: :tunnel} = entry, reason), do: tell(entry, {:error, reason})
  defp fail(entry, reason), do: send(entry.pid, {entry.ref, :events, [{:error, reason}]})

  defp timed(_state, %{sent?: true}, events), do: events

  defp timed(state, entry, events) do
    [{:sent, Exchange.connection_timing(state.conn), entry.request_start} | events]
  end

  defp final?(:done), do: true
  defp final?({:error, _reason}), do: true
  defp final?(_event), do: false

  defp cancel(state, ref) do
    case Map.fetch(state.entries, ref) do
      {:ok, %{request_ref: nil} = entry} ->
        remove(state, entry)

      {:ok, entry} ->
        # The result is `{:ok, conn}`, or `{:error, conn, reason}` for a
        # connection that closed: the next message tells it.
        conn = state.conn |> HTTP2.cancel_request(entry.request_ref) |> elem(1)
        remove(%{state | conn: conn}, entry)

      # The response or the tunnel ended while the cancel was on its way.
      # The owner of a tunnel cancels also after the end of its tunnel.
      :error ->
        state
    end
  end

  defp remove(state, entry) do
    Process.demonitor(entry.monitor, [:flush])

    %{
      state
      | entries: Map.delete(state.entries, entry.ref),
        refs: Map.delete(state.refs, entry.request_ref),
        monitors: Map.delete(state.monitors, entry.monitor),
        queue: :queue.delete(entry.ref, state.queue)
    }
  end

  # After each change: the queue gets the free streams. A connection that
  # does not take new streams stops when no stream of it runs. The requests
  # and the tunnels in its queue get their errors at once, and go again on
  # a new connection: a tunnel has no time limit, thus they do not wait for
  # the end of the streams that run. Before this process has the socket,
  # the requests wait in the queue.
  defp check(%{opener: {_pid, _monitor}} = state), do: state

  defp check(state) do
    cond do
      not HTTP2.open?(state.conn, :read) ->
        fail_all(state, :closed)

      HTTP2.open?(state.conn, :write) ->
        start_queued(state)

      true ->
        Registry.unregister(@registry, key(state.origin))
        state = fail_queued(state)
        if state.entries == %{}, do: {:stop, :normal, state}, else: state
    end
  end

  defp fail_queued(state) do
    unprocessed = HTTP2.unprocessed(state.conn)

    state.queue
    |> :queue.to_list()
    |> Enum.reduce(state, fn ref, state ->
      entry = Map.fetch!(state.entries, ref)
      fail(entry, unprocessed)
      remove(state, entry)
    end)
  end

  # A request in the queue did not go to the server: it gets the error
  # `:unprocessed` or `:refused`, and goes again on a new connection. A
  # tunnel gets the same errors: its owner decides if it opens a new
  # tunnel. The process leaves the registry before the requests get their
  # errors: a request that goes again starts a new connection, and does
  # not find this process.
  defp fail_all(state, reason) do
    Registry.unregister(@registry, key(state.origin))
    unprocessed = HTTP2.unprocessed(state.conn)

    for {_ref, entry} <- state.entries do
      error = if entry.request_ref == nil, do: unprocessed, else: reason
      fail(entry, error)
    end

    {:stop, :normal, state}
  end
end
