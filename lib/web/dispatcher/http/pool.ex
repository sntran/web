defmodule Web.Dispatcher.HTTP.Pool do
  @moduledoc false

  # The connections of one origin, for the settings `[:http1]` and
  # `[:http1, :http2]`. An origin is the scheme, the host, and the port.
  # The pool has only connections of HTTP/1.1: with `[:http1, :http2]`, a
  # new connection that selects HTTP/2 becomes the shared connection of
  # the origin, and its slot comes back as `:closed`. See
  # `Web.Dispatcher.HTTP.Multiplex.share/2`.
  #
  # The pool gives each connection to one request at a time. It gives the
  # socket to the process of the request, and that process gives the socket
  # back at the end of the response. Thus the messages of the response go
  # to the process of the request directly.
  #
  #   * A request gets an idle connection: the connection that came back
  #     last, which has the smallest chance to be closed.
  #   * With no idle connection, and less than 25 connections, the request
  #     gets a slot: it opens a new connection itself.
  #   * Else the request waits with no time limit, as in a browser. The
  #     signal of the request stops the wait: see `{:cancel, pid, slot}`.
  #
  # The pool monitors each process that has a connection or a slot, and
  # each process that waits. A process that stops gives back its slot: its
  # socket closes with it.
  #
  # The pool keeps its idle connections in the active mode of the socket:
  # it sees when the server closes one, and removes it.
  #
  # The idle time (the setting `:pool_idle_timeout`, 4000 ms by default,
  # as `keepAliveTimeout` of undici) limits the life of the parts that
  # nothing uses. RFC 9112, section 9.6, permits a client to close an idle
  # connection at each time.
  #
  #   * An idle connection closes after the idle time: see
  #     `{:timeout, timer, :idle}`.
  #   * A pool with no connection in use and no process that waits stops
  #     after the idle time, and closes its idle connections: see
  #     `{:timeout, timer, :stop}`. It leaves the registry first, thus the
  #     next request of the origin starts a new pool. A request that sent
  #     its message to the pool before the stop gets the stop from its
  #     monitor, and asks again: see `Web.Dispatcher.HTTP.Exchange` and
  #     `tla/ConnectionPool.tla`.
  #
  # Thus a server that sends redirects to many origins does not keep a
  # pool and its connections for each origin with no limit of time.

  use GenServer

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Internal.Secret
  alias Web.Socket.Transport

  # The connections of one origin.
  @size 25

  # The idle time in milliseconds of a connection and of a pool.
  @default_idle_timeout 4_000

  # The key of the timer of an idle connection, in the private data of the
  # connection.
  @idle_timer :web_idle_timer

  @registry Web.Dispatcher.HTTP.Registry
  @supervisor Web.Dispatcher.HTTP.Connections

  @doc false
  def child_spec(origin) do
    %{id: {__MODULE__, origin}, start: {__MODULE__, :start_link, [origin]}, restart: :temporary}
  end

  @doc false
  # A test gives a smaller size and an idle time: see
  # `test/tla/connection_pool_conformance_test.exs`. The default idle time
  # is the setting `:pool_idle_timeout`.
  def start_link(origin, size \\ @size, idle_timeout \\ nil) do
    name = {:via, Registry, {@registry, {__MODULE__, origin}}}
    GenServer.start_link(__MODULE__, {origin, size, idle_timeout}, name: name)
  end

  @doc "The idle time in milliseconds of a connection and of a pool, or `:infinity`."
  @spec idle_timeout() :: pos_integer() | :infinity
  def idle_timeout, do: Application.get_env(:web, :pool_idle_timeout, @default_idle_timeout)

  @doc "The pool of an origin. The pool starts at the first request."
  @spec get({:http | :https, String.t(), :inet.port_number()}) :: pid()
  def get(origin) do
    case Registry.lookup(@registry, {__MODULE__, origin}) do
      [{pid, _value}] -> pid
      [] -> start(origin)
    end
  end

  defp start(origin) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, origin}) do
      {:ok, pid} -> pid
      # Two requests started the pool at the same time.
      # coveralls-ignore-next-line
      {:error, {:already_started, pid}} -> pid
    end
  end

  @impl true
  def init({origin, size, idle_timeout}) do
    state = %{
      origin: origin,
      size: size,
      idle: [],
      slots: %{},
      owners: %{},
      waiting: :queue.new(),
      idle_timeout: idle_timeout || idle_timeout(),
      stop_timer: nil
    }

    {:ok, watch_use(state)}
  end

  # A report of the process, and `:sys.get_status/1`, show no value of a
  # header field with credentials: the table of HPACK of an idle HTTP/2
  # connection can have `set-cookie` of the server. A connection to a proxy
  # keeps `Proxy-Authorization` in a function. See `Web.Internal.Secret`.
  @impl true
  def format_status(status), do: Secret.format_status(status)

  @impl true
  def handle_info({:checkout, pid, slot}, state) do
    {:noreply, state |> grant({pid, slot, Process.monitor(pid)}) |> watch_use()}
  end

  # A connection, or `:closed` for a slot whose connection closed. Each
  # slot comes back one time: a process gives it back before it stops.
  def handle_info({:checkin, slot, conn}, state) do
    {monitor, slots} = Map.pop!(state.slots, slot)
    Process.demonitor(monitor, [:flush])
    state = %{state | slots: slots, owners: Map.delete(state.owners, monitor)}
    {:noreply, state |> keep(conn) |> serve() |> watch_use()}
  end

  # The process does not wait more. The answer comes after a connection
  # that the pool gave before, thus the process gives that one back.
  def handle_info({:cancel, pid, slot}, state) do
    {waiting, removed} = remove_waiting(state.waiting, &(elem(&1, 1) == slot))
    for {_pid, _slot, monitor} <- removed, do: Process.demonitor(monitor, [:flush])
    send(pid, {slot, :canceled})
    {:noreply, watch_use(%{state | waiting: waiting})}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.pop(state.owners, monitor) do
      {nil, _owners} ->
        {waiting, _removed} = remove_waiting(state.waiting, &(elem(&1, 2) == monitor))
        {:noreply, watch_use(%{state | waiting: waiting})}

      {slot, owners} ->
        state = %{state | owners: owners, slots: Map.delete(state.slots, slot)}
        {:noreply, state |> serve() |> watch_use()}
    end
  end

  # The idle time of a connection ended. The message of a timer that ended
  # after the connection left the pool finds no connection.
  def handle_info({:timeout, timer, :idle}, state) do
    {closed, idle} = Enum.split_with(state.idle, &(Conn.get_private(&1, @idle_timer) == timer))
    Enum.each(closed, &Conn.close/1)
    {:noreply, %{state | idle: idle}}
  end

  # The pool had no connection in use and no process that waited for its
  # idle time. A message of a timer that ended before a checkout finds a
  # different timer. The pool leaves the registry before it stops: a
  # request after this time starts a new pool.
  def handle_info({:timeout, timer, :stop}, %{stop_timer: timer} = state) do
    Enum.each(state.idle, &Conn.close/1)
    :ok = Registry.unregister(@registry, {__MODULE__, state.origin})
    {:stop, :normal, %{state | idle: [], stop_timer: nil}}
  end

  def handle_info({:timeout, _timer, :stop}, state), do: {:noreply, state}

  # A message of the socket of an idle connection: the server closed it, or
  # sent data with no request.
  def handle_info(message, state) do
    {:noreply, %{state | idle: idle_message(state.idle, message, [])}}
  end

  defp idle_message([], _message, checked), do: :lists.reverse(checked)

  defp idle_message([conn | rest], message, checked) do
    case Conn.stream(conn, message) do
      :unknown ->
        idle_message(rest, message, [conn | checked])

      # An idle connection of HTTP/1.1 has no request: each message of its
      # socket ends it.
      {:error, conn, _reason, _responses} ->
        close_and_join(conn, checked, rest)
    end
  end

  defp close_and_join(conn, checked, rest) do
    Conn.close(conn)
    :lists.reverse(checked, rest)
  end

  # An idle connection, a slot for a new connection, or a wait.
  defp grant(state, {pid, slot, monitor} = waiter) do
    case take_idle(state.idle, pid) do
      {:ok, conn, idle} ->
        send(pid, {slot, {:conn, conn}})
        borrow(%{state | idle: idle}, waiter)

      {:none, idle} ->
        state = %{state | idle: idle}

        if length(idle) + map_size(state.slots) < state.size do
          send(pid, {slot, :connect})
          borrow(state, waiter)
        else
          %{state | waiting: :queue.in({pid, slot, monitor}, state.waiting)}
        end
    end
  end

  defp borrow(state, {_pid, slot, monitor}) do
    %{
      state
      | slots: Map.put(state.slots, slot, monitor),
        owners: Map.put(state.owners, monitor, slot)
    }
  end

  # The socket goes to the process of the request. A connection that closed
  # goes away, and a connection with bytes of the server also: see
  # `stale?/1`.
  defp take_idle([], _pid), do: {:none, []}

  defp take_idle([conn | rest], pid) do
    stop_timer(Conn.get_private(conn, @idle_timer))

    with true <- Conn.open?(conn),
         {:ok, conn} <- Conn.set_mode(conn, :passive),
         false <- stale?(Conn.get_socket(conn)),
         {:ok, conn} <- Conn.controlling_process(conn, pid) do
      {:ok, conn, rest}
    else
      _closed ->
        Conn.close(conn)
        take_idle(rest, pid)
    end
  end

  # An idle connection has no request: the bytes that the server sent while
  # it was idle are not the response of the next request. They can be in a
  # message of the socket that the pool did not handle yet, or in the buffer
  # of the system after the switch to the passive mode. Then the connection
  # cannot be used. A close of the server closes the socket of the active
  # mode, thus `Conn.set_mode/2` fails before this check; a read of a
  # socket that closed also gives an error that is not `:timeout`.
  defp stale?(socket) do
    receive do
      {tag, ^socket, _data} when tag in [:tcp, :ssl, :tcp_error, :ssl_error] -> true
    after
      0 -> Transport.recv(socket, 0, 0) != {:error, :timeout}
    end
  end

  defp keep(state, :closed), do: state

  defp keep(state, conn) do
    case Conn.set_mode(conn, :active) do
      {:ok, conn} ->
        timer = start_timer(state.idle_timeout, :idle)
        %{state | idle: [Conn.put_private(conn, @idle_timer, timer) | state.idle]}

      {:error, _reason} ->
        Conn.close(conn)
        state
    end
  end

  # The processes that wait get the free connections and slots.
  defp serve(state) do
    case :queue.out(state.waiting) do
      {{:value, waiter}, waiting} ->
        if state.idle != [] or length(state.idle) + map_size(state.slots) < state.size,
          do: %{state | waiting: waiting} |> grant(waiter) |> serve(),
          else: state

      {:empty, _waiting} ->
        state
    end
  end

  defp remove_waiting(waiting, fun) do
    {removed, kept} = waiting |> :queue.to_list() |> Enum.split_with(fun)
    {:queue.from_list(kept), removed}
  end

  # The timer of the stop runs while the pool has no connection in use and
  # no process that waits.
  defp watch_use(state) do
    unused? = state.slots == %{} and :queue.is_empty(state.waiting)

    case {state.stop_timer, unused?} do
      {nil, true} ->
        %{state | stop_timer: start_timer(state.idle_timeout, :stop)}

      {timer, false} when timer != nil ->
        stop_timer(timer)
        %{state | stop_timer: nil}

      _same ->
        state
    end
  end

  # The value `:infinity` gives no timer.
  defp start_timer(:infinity, _name), do: nil
  defp start_timer(time, name), do: :erlang.start_timer(time, self(), name)

  defp stop_timer(nil), do: :ok
  defp stop_timer(timer), do: :erlang.cancel_timer(timer, async: true, info: false)
end
