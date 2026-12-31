defmodule Web.Internal.WebSocket.Upgraded do
  @moduledoc false

  # The connection of a WebSocket that a handler accepted, for the engine
  # (`Web.Internal.WebSocket`). It has the functions `write/3`, `read/1`,
  # `event/2`, and `close/1` of `Web.Internal.WebSocket.Connection`. The
  # HTTP server has the connection, and does the frames, the pongs, and the
  # reply to a close frame. Its process C runs the callbacks of
  # `Web.Internal.WebSocket.Server`. Thus C and the engine send messages of
  # the WebSocket, not frames. See `tla/WebSocketServer.tla`, and
  # `tla/WebSocketUpgrade.tla` for the start.
  #
  # ## The messages
  #
  # `ref` is the reference of the connection. To C:
  #
  #   * `{ref, :read}`: the engine wants the next message;
  #   * `{ref, {:send, {opcode, bytes}, done}}`: a message for the client. C
  #     does the step `done` when the bytes left: see
  #     `Web.Internal.WebSocket.Connection.complete/1`;
  #   * `{ref, {:close, {code, reason}}}`: the start of the closing handshake.
  #
  # To the engine:
  #
  #   * `{ref, {:upgrade, pid}}`, from the process of the plug: the server does
  #     the upgrade, and `pid` is C;
  #   * `{ref, {:opened, pid, keeper}}`: the server sent the response 101. `pid`
  #     is C, and `keeper` has the exchange of the handler;
  #   * `{ref, :failed}`: the server cannot do the upgrade;
  #   * `{ref, {:message, opcode, bytes}}`: a message, for one `:read`;
  #   * `{ref, {:end, messages, cause}}`: C gives no more messages. `messages`
  #     are the messages that no `:read` took. `cause` is
  #     `{:remote, code, reason}` (the client sent its close frame),
  #     `{:local, code}` (the server sent its close frame), `:lost` (no close
  #     frame), or `:failed` (an error of the protocol, or no bytes for a long
  #     time). After `{:local, code}`, `{:remote, code, reason}` can come.
  #
  # The engine monitors C: the connection is closed when C stopped. C
  # monitors the engine.
  #
  # ## The process of the plug
  #
  # With Bandit, C also runs the plug. With Cowboy, the process of the plug is
  # a different one, which stops after the return of the plug. Thus the engine
  # first monitors the process of the plug, and then C. Cowboy can refuse the
  # upgrade after the return of the plug: then no process tells it, and C
  # continues with the next request. The time `closing_timeout/1` is thus the
  # largest time for the upgrade.
  #
  # ## What Bandit does not tell
  #
  # The callbacks do not get the status code and the reason of the close
  # frame of the client. The code is thus 1005 ("no status code"). When the
  # server started the closing handshake, the client sends the same code
  # back (RFC 6455, section 5.5.1): the code is the code of the server. C
  # then stops with the reason `{:shutdown, :local_closed}` after the close
  # frame of the client.

  alias Web.Internal.FetchEvent
  alias Web.Internal.WebSocket.Accept
  alias Web.Internal.WebSocket.Frame

  # `socket` is C, or `nil` before the handler gave the WebSocket as its
  # response. `timer` is the timer of the upgrade. `code` is the code of the
  # close frame of the server.
  @enforce_keys [:exchange, :protocol, :idle_timeout, :ref]
  defstruct [
    :exchange,
    :protocol,
    :idle_timeout,
    :ref,
    :socket,
    :monitor,
    :timer,
    :code,
    open?: false
  ]

  @type t :: %__MODULE__{}

  # The largest time for the close frame of the client.
  @closing_timeout 30_000

  @doc "The connection before the response of the handler."
  @spec new(Accept.handshake(), timeout()) :: t()
  def new(%{exchange: exchange, protocol: protocol}, idle_timeout) do
    %__MODULE__{
      exchange: exchange,
      protocol: protocol,
      idle_timeout: idle_timeout,
      ref: make_ref()
    }
  end

  @doc """
  The handler gave the WebSocket as its response: `pid` is the process of the
  plug, and later C.
  """
  @spec attach(t(), pid()) :: t()
  def attach(conn, pid) do
    :ok = close(conn)
    %{conn | socket: pid, monitor: Process.monitor(pid)}
  end

  @doc """
  The time for the upgrade, and the time for the close frame of the client. C
  has the idle time as its limit: the time of the engine is shorter, thus a
  stop of C before it is the close frame of the client.
  """
  @spec closing_timeout(t()) :: pos_integer()
  def closing_timeout(%{idle_timeout: :infinity}), do: @closing_timeout

  def closing_timeout(%{idle_timeout: time}),
    do: time |> div(2) |> max(1) |> min(@closing_timeout)

  @doc "Sends a message to the client."
  @spec write(t(), {1 | 2, binary()}, term()) :: t()
  def write(conn, {opcode, bytes}, done) do
    kind = if opcode == Frame.opcode(:text), do: :text, else: :binary
    send(conn.socket, {conn.ref, {:send, {kind, bytes}, done}})
    conn
  end

  @doc """
  Starts the closing handshake with the payload of a close frame. The
  server cannot send a close frame with no status code: it sends 1000.
  """
  @spec shut(t(), binary()) :: t()
  def shut(conn, payload) do
    {code, _reason} = detail = detail(payload)
    send(conn.socket, {conn.ref, {:close, detail}})
    %{conn | code: code}
  end

  defp detail(""), do: {1000, ""}
  defp detail(<<code::16, reason::binary>>), do: {code, reason}

  @doc """
  The status code for the client when the process of the handler, or the engine,
  stopped before the end of the connection (RFC 6455, section 7.4.1). 1001 is
  "going away", for a stop such as the end of the node. 1011 is an error of the
  server: a page can then connect again.
  """
  @spec stop_code(term()) :: 1001 | 1011
  def stop_code(reason) when reason in [:normal, :noproc, :shutdown], do: 1001
  def stop_code({:shutdown, _reason}), do: 1001
  def stop_code(_reason), do: 1011

  @doc "Asks for the next message."
  @spec read(t()) :: t()
  def read(conn) do
    send(conn.socket, {conn.ref, :read})
    conn
  end

  @doc "The meaning of a message for the engine."
  @spec event(t(), term()) :: {term(), t()}
  def event(%{ref: ref} = conn, {ref, message}) do
    case message do
      {:upgrade, pid} when not conn.open? ->
        conn = attach(conn, pid)
        timer = :erlang.send_after(closing_timeout(conn), self(), {ref, :failed})
        {:unknown, %{conn | timer: timer}}

      {:opened, pid, keeper} ->
        :ok = FetchEvent.opened(keeper, pid)
        conn = attach(conn, pid)
        {{:open, %{protocol: conn.protocol, extensions: nil, rest: ""}}, %{conn | open?: true}}

      :failed when not conn.open? ->
        {{:error, :upgrade}, conn}

      # The connection opened first.
      late when late == :failed or elem(late, 0) == :upgrade ->
        {:unknown, conn}

      {:end, _messages, {:local, code}} ->
        {message, %{conn | code: conn.code || code}}

      _message_or_end ->
        {message, conn}
    end
  end

  def event(%{monitor: monitor} = conn, {:DOWN, monitor, :process, _pid, reason}) do
    case {reason, conn} do
      {{:shutdown, :local_closed}, %{open?: true, code: nil}} -> {:closed, conn}
      {{:shutdown, :local_closed}, %{open?: true, code: code}} -> {{:closed, code}, conn}
      _lost -> {{:error, {:down, reason}}, conn}
    end
  end

  def event(conn, _message), do: {:unknown, conn}

  @doc "The engine does not need C any more."
  @spec close(t()) :: :ok
  def close(%{monitor: monitor, timer: timer}) do
    if timer, do: :erlang.cancel_timer(timer)
    if monitor, do: Process.demonitor(monitor, [:flush])
    :ok
  end
end
