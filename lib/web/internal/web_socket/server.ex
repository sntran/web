defmodule Web.Internal.WebSocket.Server do
  @moduledoc false

  # The callbacks of a WebSocket that a handler accepted, in the process C
  # of the connection. The callbacks are the behaviour `WebSock`, which the
  # server Bandit calls after `Plug.Conn.upgrade_adapter/3`. The library
  # does not depend on the package `websock`. For the server Cowboy, see
  # `Web.Internal.WebSocket.Cowboy`. See `Web.Internal.WebSocket.Upgraded` for
  # the messages, `tla/WebSocketServer.tla`, and `tla/WebSocketUpgrade.tla`.
  #
  # ## The backpressure
  #
  # C gives the engine one message for each `:read`. The other messages wait
  # in the queue of C. The server reads the connection only after a callback
  # returned. Thus, when the queue has more than `@soft` bytes, the callback
  # `handle_in/2` waits, and TCP stops the client.
  #
  # A callback can send a message to the client only with its return, and
  # each return lets the server give one more message. Thus a wait does not
  # return for each message of the handler. It holds the messages of the
  # handler, and returns when the engine took a message (then the queue does
  # not grow), when they have more than `@flush` bytes, or after `@grace` ms.
  # A message that the wait holds is sent, for the handler, when the wait
  # has at most `@flush` bytes: a handler that waits for its write before
  # its next read thus does not stop.
  #
  # A handler that reads nothing cannot see that the client went away: the
  # wait returns after a time with no message of the engine. Thus the queue
  # can grow slowly. With more than two times the largest size of a message,
  # the wait returns only for a read of the engine. After the idle time with
  # no read, C closes the connection with the code 1008.
  #
  # ## The pings
  #
  # The server closes a connection that gives no bytes for the idle time.
  # A browser sends no ping of its own. Thus C sends a ping two times in the
  # idle time: a client that is there answers it.
  #
  # ## The memory
  #
  # Most connections of a server wait. A process that waits keeps the garbage
  # of its last messages, but its own state has only approximately 3 KB. A
  # callback cannot make the server hibernate C. Thus C collects its garbage
  # when the client answers a ping: this is seldom, and it is the last work of
  # C before it waits again. A pong that answers no ping does not start a
  # collection: a client can send many of them.

  alias Web.DOMException
  alias Web.Internal.FetchEvent
  alias Web.Internal.WebSocket.Connection
  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Upgraded

  # The bytes of the queue that do not stop the reads of the connection.
  @soft 65_536

  # The bytes of the handler that a wait holds, and the largest time for it.
  @flush 65_536
  @grace 50

  # The memory of a message of the queue, with no bytes.
  @overhead 128

  # The idle time for the setting `:infinity`.
  @idle_timeout 60_000

  @enforce_keys [:engine, :ref, :event, :limit, :idle_timeout]
  defstruct [
    :engine,
    :ref,
    :event,
    :limit,
    :idle_timeout,
    :monitor,
    # The code of the close frame that C sent with no request of the engine.
    # With Cowboy, the code of each close frame of C.
    :code,
    # TRUE from a ping until its pong.
    pinged?: false,
    # TRUE when the engine wants a message.
    wanted?: false,
    queue: :queue.new(),
    size: 0,
    # The messages of the handler that a wait holds, the last one first, and
    # the steps of the messages that are more than `@flush` bytes.
    held: [],
    held_size: 0,
    late: []
  ]

  @type t :: %__MODULE__{}

  @doc """
  The state of the callbacks. `upgrade` is the result of
  `Web.Internal.WebSocket.accept/4`, and `event` the exchange of the
  handler.
  """
  @spec new(map(), FetchEvent.t()) :: t()
  def new(upgrade, event) do
    %__MODULE__{
      engine: upgrade.engine,
      ref: upgrade.ref,
      event: event,
      limit: upgrade.limit,
      idle_timeout: upgrade.idle_timeout
    }
  end

  @doc """
  The options of the connection for the server. The size of a message has
  the limit of the setting `:web_socket_max_message_size`, as for a client.
  0 is no limit. There is no compression: it needs 300 KiB of memory for
  each connection, and it can give a secret of a message to a person in the
  network who sees the sizes.
  """
  @spec options(t()) :: keyword()
  def options(s) do
    limit = if s.limit == :infinity, do: 0, else: s.limit

    [
      timeout: s.idle_timeout,
      compress: false,
      # The server counts the header of a frame also: 14 bytes at most.
      max_frame_size: if(limit == 0, do: 0, else: limit + 14),
      max_fragmented_message_size: limit,
      validate_utf8: true
    ]
  end

  # ---------------------------------------------------------------------------
  # The callbacks
  # ---------------------------------------------------------------------------

  def init(s) do
    monitor = Process.monitor(s.engine)
    %{w: w, exchange: exchange} = s.event
    send(s.engine, {s.ref, {:opened, self(), {w, exchange}}})
    {:ok, ping_later(%{s | monitor: monitor})}
  end

  # The server counts the header in the size of a frame: this check is for
  # the bytes of the message. The connection fails, as for the check of the
  # server.
  def handle_in({bytes, opcode: _kind}, %{limit: limit} = s) when byte_size(bytes) > limit,
    do: {:stop, :normal, 1009, %{s | code: 1009}}

  def handle_in({bytes, opcode: kind}, s) do
    message = {:message, Frame.opcode(kind), bytes}

    %{s | queue: :queue.in(message, s.queue), size: s.size + message_size(message)}
    |> give()
    |> wait()
  end

  # The server answers a ping of the client before this call.
  def handle_control({_bytes, opcode: :pong}, %{pinged?: true} = s) do
    :erlang.garbage_collect()
    {:ok, %{s | pinged?: false}}
  end

  def handle_control(_frame, s), do: {:ok, s}

  def handle_info({ref, message}, %{ref: ref} = s) do
    case message do
      :read ->
        {:ok, give(%{s | wanted?: true})}

      {:send, message, done} ->
        sent_later(s, [done])
        {:push, message, s}

      {:sent, steps} ->
        Enum.each(steps, &Connection.complete/1)
        {:ok, s}

      {:close, detail} ->
        {:stop, :normal, detail, s}

      :ping ->
        {:push, {:ping, ""}, ping_later(%{s | pinged?: true})}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = s),
    do: engine_down(s, reason)

  # A message that is not for the WebSocket, for example the stop of the
  # process of the handler.
  def handle_info(_message, s), do: {:ok, s}

  def terminate(reason, s) do
    {cause, abort} =
      case reason do
        # Bandit does not tell the code.
        :remote -> {{:remote, 1005, ""}, nil}
        {:remote, _code, _reason} -> {reason, nil}
        :normal when s.code == 1009 -> {:failed, {:abort, DOMException.abort_error()}}
        :normal -> {{:local, s.code}, nil}
        :shutdown -> {:lost, {:abort, DOMException.abort_error()}}
        {:error, :closed} -> {:lost, {:abort, DOMException.abort_error()}}
        _error_or_timeout -> {:failed, {:abort, DOMException.abort_error()}}
      end

    send(s.engine, {s.ref, {:end, :queue.to_list(s.queue), cause}})
    FetchEvent.ended(s.event, abort)
  end

  # ---------------------------------------------------------------------------
  # The queue
  # ---------------------------------------------------------------------------

  defp message_size({:message, _opcode, bytes}), do: byte_size(bytes) + @overhead

  # The next message for the engine, when it wants one.
  defp give(%{wanted?: true} = s) do
    case :queue.out(s.queue) do
      {{:value, message}, queue} ->
        send(s.engine, {s.ref, message})
        %{s | wanted?: false, queue: queue, size: s.size - message_size(message)}

      {:empty, _queue} ->
        s
    end
  end

  defp give(s), do: s

  # The wait of `handle_in/2`: see "The backpressure" above.
  defp wait(%{size: size} = s) when size <= @soft, do: {:ok, s}
  defp wait(s), do: wait(s, deadline(s))

  defp wait(%{ref: ref, monitor: monitor} = s, deadline) do
    receive do
      {^ref, :read} ->
        s = give(%{s | wanted?: true})
        if s.held == [], do: wait(s), else: flush(s)

      {^ref, {:send, message, done}} ->
        first? = s.held == []
        s = hold(s, message, done)

        cond do
          s.held_size > @flush and not full?(s) -> flush(s)
          first? -> wait(s, deadline(s))
          true -> wait(s, deadline)
        end

      {^ref, {:sent, steps}} ->
        Enum.each(steps, &Connection.complete/1)
        wait(s, deadline)

      {^ref, {:close, detail}} ->
        {:stop, :normal, detail, Enum.reverse(s.held), s}

      {:DOWN, ^monitor, :process, _pid, reason} ->
        engine_down(s, reason)
    after
      max(deadline - now(), 0) -> expired(s)
    end
  end

  defp expired(s) do
    if full?(s) do
      s = %{s | code: 1008, queue: :queue.new()}
      {:stop, :normal, {1008, "The server did not read the messages."}, s}
    else
      flush(s)
    end
  end

  defp deadline(s) do
    idle = if s.idle_timeout == :infinity, do: @idle_timeout, else: s.idle_timeout

    cond do
      full?(s) -> now() + idle
      s.held != [] -> now() + @grace
      true -> now() + div(idle, 2)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp full?(%{limit: :infinity}), do: false
  defp full?(%{limit: limit, size: size}), do: size > 2 * limit

  defp hold(s, {_kind, bytes} = message, done) do
    s = %{s | held: [message | s.held], held_size: s.held_size + byte_size(bytes)}

    if s.held_size <= @flush do
      Connection.complete(done)
      s
    else
      %{s | late: [done | s.late]}
    end
  end

  # The end of a wait: the messages that it held go to the client.
  defp flush(%{held: []} = s), do: {:ok, s}

  defp flush(s) do
    sent_later(s, Enum.reverse(s.late))
    {:push, Enum.reverse(s.held), %{s | held: [], held_size: 0, late: []}}
  end

  # The server sends the messages after the return of the callback, before
  # it reads its mailbox: this message comes after the bytes left.
  defp sent_later(_s, []), do: :ok
  defp sent_later(s, steps), do: send(self(), {s.ref, {:sent, steps}})

  # The engine stopped before the end of the connection.
  defp engine_down(s, reason), do: {:stop, :normal, Upgraded.stop_code(reason), s}

  defp ping_later(%{idle_timeout: :infinity} = s), do: s

  defp ping_later(s) do
    _timer = :erlang.send_after(max(div(s.idle_timeout, 2), 1), self(), {s.ref, :ping})
    s
  end
end
