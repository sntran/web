defmodule Web.Internal.WebSocket do
  @moduledoc false

  # The process of one `Web.WebSocket` or one `Web.WebSocketStream`: the
  # WebSockets Standard (with its pull request whatwg/websockets#48), RFC
  # 6455, and RFC 7692. The specification is `tla/WebSocket.tla`.
  #
  # The process (the engine) owns the connection: it reads and decodes the
  # frames, encodes the frames that the client sends, keeps the compression
  # contexts, and runs the listeners of a `Web.WebSocket`. For a
  # `Web.WebSocketStream`, it gives the messages to the readable stream.
  # It is also the store of the listeners of a `Web.WebSocket`: see
  # `Web.Internal.EventTarget.Store.start_local/0`.
  #
  # The transport is behind `Web.Internal.WebSocket.Connection`: one linked
  # process connects, and then sends the bytes that the engine encodes.
  # Thus a slow peer does not stop the reads. With the setting
  # `:http_protocols`, the transport can be a tunnel of RFC 8441 on the
  # shared HTTP/2 connection: then the engine is the owner of the tunnel,
  # and the process of the connection sends the bytes. The functions of
  # `Connection` give the new connection, and the engine keeps it.
  #
  # ## The cells
  #
  # The handle has an `:atomics` array of three cells. Each process reads
  # them with no message:
  #
  #   1. the state: the ready state (bits 0 and 1), the flag "handshake
  #      aborted" of a `WebSocketStream` (bit 2), the extensions (bits 3 to
  #      13, see `Web.Internal.WebSocket.Deflate.encode/1`), and the index
  #      of the subprotocol in the list of the constructor (from bit 14, 0
  #      for no subprotocol);
  #   2. `bufferedAmount`;
  #   3. the binary type (0 for "blob", 1 for "arraybuffer").
  #
  # The engine changes the state from CONNECTING to OPEN with one
  # compare-exchange, with the extensions and the subprotocol. A process
  # that calls `close/3` changes CONNECTING or OPEN to CLOSING with a
  # compare-exchange, and then sends a message. Thus a close during the
  # connect stops the open: the compare-exchange of the engine fails, and
  # the engine fails the connection. Only the engine writes CLOSED.
  #
  # ## The reads
  #
  # The engine asks the socket for one message at a time (`active:
  # :once`). It decodes the frames of the bytes, one frame at a time:
  #
  #   * a `Web.WebSocket` runs the listeners of each message before the
  #     next frame. The engine asks for the next bytes after the listeners
  #     of the bytes before returned;
  #   * a `Web.WebSocketStream` decodes a frame only when the readable
  #     stream pulls, or when the ready state is not OPEN (a message is
  #     then discarded). The readable stream pulls only when its queue has
  #     space: the backpressure of the pull request.
  #
  # A message of the network costs one message of the socket for each read
  # (with `setopts/2` before it). For a `Web.WebSocketStream`, a chunk
  # costs three more messages: the pull, the enqueue, and the end of the
  # pull (see `Web.Stream`).
  #
  # ## The size of a message
  #
  # The setting `web_socket_max_message_size` is the largest size of a
  # message from the server: the bytes after the reassembly of the
  # fragments and after the decompression. A larger message fails the
  # connection with the status code 1009. The engine never keeps the bytes
  # of such a message: the decoder refuses a frame at its header, when the
  # length of the frame and the size of the message before it are larger
  # than the limit, and the decompression stops at the limit. The messages
  # of the client have no limit.
  #
  # The memory of a message is near its size. The decoder keeps the bytes
  # of a frame that is not complete in one binary (see
  # `Web.Internal.WebSocket.Frame`), and the data of a message in
  # fragments is one binary: each fragment appends a copy of its bytes.
  # Thus a fragment does not keep the read of the socket that had it, and
  # an empty fragment adds nothing.
  #
  # ## The writes
  #
  # `send/2` adds the bytes to `bufferedAmount` and sends one message to
  # the engine. The engine encodes the frame and sends one message to the
  # writer, which subtracts the bytes when the operating system took them.
  # A write of the writable stream of a `Web.WebSocketStream` is a call to
  # the engine: the writer answers it when the bytes left.
  #
  # The frames that the server causes have a limit in the writer: one pong
  # (see `pong/2`) and one close frame. A server that sends pings and does
  # not read the pongs thus cannot fill the mailbox of the writer.
  #
  # ## The closing handshake
  #
  # The fields `sent_close` and `received_close` tell which close frames
  # went. The engine sends no frame after its close frame. After the two
  # close frames, the server closes the TCP connection (RFC 6455, section
  # 7.1.1): the engine waits `@linger` ms for it, then closes the
  # connection. A server can close its side of the connection directly after
  # its close frame: a read that finds this end closes the socket. Thus,
  # after the close frame of the server, the engine reads only when the
  # writer sent the close frame of the client (the field `close_written`).
  # The engine waits `@closing_timeout` ms for the close frame
  # of the server, as Chromium does. When it fails the connection, it
  # sends a close frame with the status code, and closes the connection
  # when the writer sent it, or after `@linger` ms.
  #
  # After the event `close` (or the end of the promise `closed`), the
  # engine stops.
  #
  # ## The requests
  #
  # The messages of `send/2`, of `close/3`, of the abort of the signal, of
  # the handle of the abort algorithm of the signal, and of the writes of a
  # `Web.WebSocketStream` have the cells of the handle.
  # A process that has only the pid of the engine (for example from the
  # children of `Web.HandleSupervisor`) does not have them. The engine
  # ignores a request with different cells, a send with an opcode that is
  # not text or binary, a pull of a stream that is not its readable stream,
  # the message 2 of an event loop when it has no event loop, and a call
  # that it does not know. The writer subtracts from `bufferedAmount` at
  # most the value of the cell: the cell never goes below 0.
  #
  # ## The holder
  #
  # The holder is the process that made the socket. When it stops, the
  # engine fires no event and settles no promise. A connection that is not
  # established closes at once. An open connection starts the closing
  # handshake with no status code, as the section "Garbage collection"
  # says, and the engine stops at the end of the handshake. A socket that a
  # handler accepted gives a status code: see
  # `Web.Internal.WebSocket.Upgraded.stop_code/1`.
  #
  # ## The tasks
  #
  # The Standard queues a task for each event of a `Web.WebSocket`: "When
  # the WebSocket connection is established" (the ready state OPEN, the
  # extensions, the subprotocol, and the event `open`), "When a WebSocket
  # message has been received" (the event `message`, only in the ready
  # state OPEN), and "When the WebSocket connection is closed" (the ready
  # state CLOSED, the event `error` after a failure, and the event
  # `close`). The steps of each task are in `run_task/2`. With no event
  # loop, the engine runs each task at once. With the event loop of a
  # global object, the task waits until the event loop runs it: see
  # `Web.Internal.EventLoop`. The engine decodes the next frame only when
  # no task waits. Thus one task of a message waits at most, and the engine
  # reads the next bytes after the listeners of the message before
  # returned, as with no event loop.
  #
  # The ready state changes in the task, as the Standard says. Thus the
  # ready state is CONNECTING until the task `open` runs, and a close in
  # that time fails the connection. A ready state that is not OPEN when the
  # task of a message runs gives no event. After the stop of the holder,
  # the tasks run at once, with no event.

  use GenServer, restart: :temporary

  import Bitwise

  alias Web.Internal.Bytes
  alias Web.Internal.EventLoop
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.MessageTarget
  alias Web.Internal.Secret
  alias Web.Internal.WebSocket.Accept
  alias Web.Internal.WebSocket.Connection
  alias Web.Internal.WebSocket.Deflate
  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Upgraded
  alias Web.Promise
  alias Web.ReadableStream
  alias Web.WritableStream

  @connecting 0
  @open 1
  @closing 2
  @closed 3

  @state 1
  @buffered 2
  @binary_type 3

  @ready_bits 3
  @aborted 4
  @extensions_shift 3
  @extensions_bits 0x7FF
  @protocol_shift 14

  # The time for the close frame of the server, after the close frame of
  # the client (Chromium has the same time).
  @closing_timeout 60_000

  # The time for the TCP close of the server, after the two close frames,
  # and for the send of the close frame of a failure.
  @linger 2_000

  # The time with no message after which the engine hibernates.
  @hibernate_after 1_000

  @text Frame.opcode(:text)
  @binary Frame.opcode(:binary)

  # ---------------------------------------------------------------------------
  # Functions for the processes that have a handle
  # ---------------------------------------------------------------------------

  @doc """
  Starts the engine of a socket. `mode` is `:socket` (a `Web.WebSocket`)
  or `:stream` (a `Web.WebSocketStream`, with the resolve and reject
  functions of its two promises in `promises`). A `Web.WebSocket` gives
  its events to the event loop of the global object of the calling
  process, when it has one: see `Web.Internal.EventLoop`.
  """
  @spec start(:socket | :stream, Web.URL.t(), [String.t()], pid(), map() | nil) ::
          {pid(), :atomics.atomics_ref()}
  def start(mode, url, protocols, holder, promises \\ nil) do
    limit = max_message_size!()
    # The connection reads the setting `headers_timeout` later, and the
    # shared HTTP/2 connection of the origin reads the idle time when it
    # starts: a value that is not valid raises here, in the process of the
    # caller, as for a fetch.
    _time = Web.Application.headers_timeout()
    _idle = Web.Application.pool_idle_timeout()
    start_engine(mode, url, protocols, holder, promises, limit, nil)
  end

  @doc """
  Starts the engine of a socket that a handler accepts: `handshake` is the
  result of `Web.Internal.WebSocket.Accept.handshake!/2`. The connection
  opens after `accept/4`. The holder is the process of the handler. The
  other arguments are those of `start/5`.
  """
  @spec start_accepted(
          :socket | :stream,
          Web.URL.t(),
          [String.t()],
          Accept.handshake(),
          map() | nil
        ) :: {pid(), :atomics.atomics_ref()}
  def start_accepted(mode, url, protocols, handshake, promises \\ nil) do
    limit = Web.Application.web_socket(:web_socket_max_message_size, handshake.options)
    idle = Web.Application.web_socket(:web_socket_idle_timeout, handshake.options)
    conn = Upgraded.new(handshake, idle)
    start_engine(mode, url, protocols, handshake.holder, promises, limit, conn)
  end

  defp start_engine(mode, url, protocols, holder, promises, limit, conn) do
    cells = cells()
    loop = if mode == :socket, do: EventLoop.host()
    argument = {mode, url, protocols, cells, holder, promises, limit, loop, conn}
    pid = MessageTarget.start_server(__MODULE__, argument)
    {pid, cells}
  end

  @doc """
  The handler gave the socket as its response to the request of `exchange`.
  `pid` is the process of the connection of the server. Returns the values
  for `Web.Internal.WebSocket.Server.new/2` and for the response, or `:error`
  when the socket is not for this request, or when it is closed.
  """
  @spec accept(pid() | nil, :atomics.atomics_ref(), reference(), pid()) :: {:ok, map()} | :error
  def accept(nil, _cells, _exchange, _pid), do: :error

  def accept(engine, cells, exchange, pid) do
    GenServer.call(engine, {:accept, cells, exchange, pid}, :infinity)
  catch
    # The socket is closed: the engine stopped.
    :exit, _reason -> :error
  end

  @doc """
  The setting `web_socket_max_message_size`: a positive integer, or
  `:infinity`. Raises `ArgumentError` for a different value.
  """
  @spec max_message_size!() :: pos_integer() | :infinity
  def max_message_size!, do: Web.Application.web_socket(:web_socket_max_message_size, [])

  @doc "The cells of a new socket."
  @spec cells() :: :atomics.atomics_ref()
  def cells, do: :atomics.new(3, signed: false)

  @doc """
  The cells of a `Web.WebSocketStream` whose signal aborted before the
  constructor: the state CLOSING, with the handshake aborted.
  """
  @spec aborted_cells() :: :atomics.atomics_ref()
  def aborted_cells do
    cells = cells()
    :atomics.put(cells, @state, @closing ||| @aborted)
    cells
  end

  @doc "The handle of a `Web.WebSocket`."
  @spec handle(pid(), Web.URL.t(), [String.t()], :atomics.atomics_ref()) :: Web.WebSocket.t()
  def handle(pid, url, protocols, cells) do
    %Web.WebSocket{address: pid, url: Web.URL.href(url), protocols: protocols, cells: cells}
  end

  @doc "The ready state."
  @spec ready_state(:atomics.atomics_ref()) :: 0..3
  def ready_state(cells), do: :atomics.get(cells, @state) &&& @ready_bits

  @doc "The bytes of `send/2` that did not leave the process."
  @spec buffered_amount(:atomics.atomics_ref()) :: non_neg_integer()
  def buffered_amount(cells), do: :atomics.get(cells, @buffered)

  @doc "The extensions in use."
  @spec extensions(:atomics.atomics_ref()) :: String.t()
  def extensions(cells) do
    Deflate.extensions(:atomics.get(cells, @state) >>> @extensions_shift &&& @extensions_bits)
  end

  @doc "The subprotocol in use."
  @spec protocol(:atomics.atomics_ref(), [String.t()]) :: String.t()
  def protocol(cells, protocols) do
    case :atomics.get(cells, @state) >>> @protocol_shift do
      0 -> ""
      index -> Enum.at(protocols, index - 1)
    end
  end

  @doc ~s(The binary type: `"blob"` or `"arraybuffer"`.)
  @spec binary_type(:atomics.atomics_ref()) :: String.t()
  def binary_type(cells) do
    if :atomics.get(cells, @binary_type) == 0, do: "blob", else: "arraybuffer"
  end

  @doc "Sets the binary type."
  @spec put_binary_type(:atomics.atomics_ref(), String.t()) :: :ok
  def put_binary_type(cells, "blob"), do: :atomics.put(cells, @binary_type, 0)
  def put_binary_type(cells, "arraybuffer"), do: :atomics.put(cells, @binary_type, 1)

  @doc """
  The steps "close the WebSocket" after the checks of the code and the
  reason: `payload` is the payload of the close frame.
  """
  @spec close(pid() | nil, :atomics.atomics_ref(), binary()) :: :ok
  def close(pid, cells, payload) do
    word = :atomics.get(cells, @state)

    message =
      case word &&& @ready_bits do
        @connecting -> {:fail, cells}
        @open -> {:close, cells, payload}
        _closing_or_closed -> nil
      end

    cond do
      message == nil ->
        :ok

      :atomics.compare_exchange(cells, @state, word, set_ready(word, @closing)) == :ok ->
        GenServer.cast(pid, message)

      # The engine or a different call changed the state between the read
      # and the compare-exchange: a test cannot make it at a known time.
      # coveralls-ignore-start
      true ->
        close(pid, cells, payload)
        # coveralls-ignore-stop
    end
  end

  @doc """
  The steps "validate close code and reason". A reason that is not empty
  with no code gets the code 1000. Returns the code and the reason.
  """
  @spec validate_close!(nil | 0..65_535, String.t()) :: {nil | 0..65_535, String.t()}
  def validate_close!(code, reason) do
    if code != nil and code != 1000 and code not in 3000..4999 do
      raise Web.DOMException,
        name: "InvalidAccessError",
        message: "The close code must be 1000, or from 3000 to 4999: #{code}"
    end

    if byte_size(reason) > 123 do
      raise Web.DOMException,
        name: "SyntaxError",
        message: "The close reason must have 123 bytes or less in UTF-8."
    end

    if code == nil and reason != "", do: {1000, reason}, else: {code, reason}
  end

  @doc """
  The members of a `WebSocketCloseInfo` (a keyword list or a map), after
  the steps "validate close code and reason". `closeCode` has
  `[EnforceRange]`.
  """
  @spec close_info!(keyword() | map()) :: {nil | 0..65_535, String.t()}
  def close_info!(init) do
    code = init |> member(:close_code) |> enforce_range!()
    validate_close!(code, init |> member(:reason) |> reason!())
  end

  defp member(init, key) when is_list(init), do: Keyword.get(init, key)
  defp member(init, key) when is_map(init), do: Map.get(init, key)

  defp member(init, _key) do
    raise Web.TypeError, "The options must be a keyword list or a map, got: #{inspect(init)}"
  end

  # Web IDL: an `[EnforceRange] unsigned short`.
  defp enforce_range!(nil), do: nil
  defp enforce_range!(code) when is_float(code), do: enforce_range!(trunc(code))
  defp enforce_range!(code) when is_integer(code) and code in 0..65_535, do: code

  defp enforce_range!(code) do
    raise Web.TypeError,
          "The close code must be an integer from 0 to 65535, got: #{inspect(code)}"
  end

  @doc """
  The arguments of `close(code, reason)` of a `WebSocket`: `code` is a
  `[Clamp] unsigned short`, and `reason` a `USVString`. `nil` is a missing
  argument.
  """
  @spec close_arguments!(term(), term()) :: {nil | 0..65_535, String.t()}
  def close_arguments!(code, reason), do: validate_close!(clamp!(code), reason!(reason))

  defp clamp!(nil), do: nil
  defp clamp!(code) when is_integer(code), do: code |> max(0) |> min(65_535)
  defp clamp!(code) when is_float(code), do: code |> max(0.0) |> min(65_535.0) |> round_even()

  defp clamp!(code) do
    raise Web.TypeError, "The close code must be a number, got: #{inspect(code)}"
  end

  # Web IDL rounds a value halfway between two integers to the even one.
  defp round_even(value) do
    floor = trunc(value)

    case value - floor do
      half when half > 0.5 -> floor + 1
      half when half < 0.5 -> floor
      _half -> floor + rem(floor, 2)
    end
  end

  defp reason!(nil), do: ""
  defp reason!(reason) when is_binary(reason), do: Bytes.usv_string(reason)

  defp reason!(reason) do
    raise Web.TypeError, "The close reason must be a string, got: #{inspect(reason)}"
  end

  @doc """
  The steps of `send(data)`. Returns `:connecting` in the state
  CONNECTING: the caller throws the error.
  """
  @spec send_message(pid(), :atomics.atomics_ref(), 1 | 2, binary()) :: :ok | :connecting
  def send_message(pid, cells, opcode, bytes) do
    case ready_state(cells) do
      @connecting ->
        :connecting

      ready ->
        :atomics.add(cells, @buffered, byte_size(bytes))
        if ready == @open, do: GenServer.cast(pid, {:send, cells, opcode, bytes})
        :ok
    end
  end

  @doc """
  The abort steps of the signal of a `Web.WebSocketStream`: when the
  connection is not established, the ready state becomes CLOSING, the
  promises reject with the reason of the signal, and the engine fails the
  connection. The function runs in the process that aborts the signal.
  """
  @spec abort_handshake(pid(), :atomics.atomics_ref(), map(), Web.AbortSignal.t()) :: :ok
  def abort_handshake(pid, cells, promises, signal) do
    word = :atomics.get(cells, @state)
    aborted = set_ready(word, @closing) ||| @aborted

    if (word &&& @ready_bits) == @connecting and
         :atomics.compare_exchange(cells, @state, word, aborted) == :ok do
      reason = Web.AbortSignal.reason(signal)
      promises.reject_opened.(reason)
      promises.reject_closed.(reason)
      GenServer.cast(pid, {:fail, cells})
    end

    :ok
  end

  defp set_ready(word, ready), do: (word &&& bnot(@ready_bits)) ||| ready

  @doc """
  Gives the engine of a `Web.WebSocketStream` the handle of the abort
  algorithm of its signal (see `Web.AbortSignal.__add_algorithm__/4`). The
  algorithm belongs to the engine: after the opening handshake, the abort
  has no effect. The engine removes the algorithm when the connection is
  established, or at once when the connection is established already.
  When the handshake fails, the engine stops, and the signal removes the
  algorithm of the engine that stopped. The engine does not wait for the
  process of the signal.
  """
  @spec watch_handshake(pid(), :atomics.atomics_ref(), Web.AbortSignal.algorithm_handle()) :: :ok
  def watch_handshake(pid, cells, handle),
    do: GenServer.cast(pid, {:watch_handshake, cells, handle})

  # ---------------------------------------------------------------------------
  # The sink of a WebSocketStream
  # ---------------------------------------------------------------------------

  @doc """
  The steps "write chunk to a WebSocketStream": a string is a text
  message, and a `Web.Uint8Array` or a `Web.ArrayBuffer` is a binary
  message. The write is complete when the bytes left the process, or at
  once when the closing handshake started.
  """
  @spec write(pid(), :atomics.atomics_ref(), term()) :: :ok | Promise.t()
  def write(pid, cells, chunk) do
    case chunk do
      text when is_binary(text) -> write(pid, cells, @text, Bytes.usv_string(text))
      # The conversion of WebIDL refuses a resizable buffer, and a view of
      # one.
      %Web.Uint8Array{buffer: %Web.ArrayBuffer{id: {_flag, _max}}} -> resizable()
      %Web.ArrayBuffer{id: {_flag, _max}} -> resizable()
      %Web.Uint8Array{} -> write(pid, cells, @binary, Web.Uint8Array.to_binary(chunk))
      %Web.ArrayBuffer{} -> write(pid, cells, @binary, Web.ArrayBuffer.data(chunk))
      _other -> Promise.reject(Web.TypeError.exception("The chunk must be a string or bytes."))
    end
  end

  defp resizable,
    do: Promise.reject(Web.TypeError.exception("The chunk cannot be a resizable ArrayBuffer."))

  defp write(pid, cells, opcode, bytes) do
    GenServer.call(pid, {:write, cells, opcode, bytes}, :infinity)
  catch
    # The engine stopped: the connection closed, and the writable stream
    # gets the error of the close.
    :exit, _reason -> :ok
  end

  @doc """
  The steps "close using reason": a `Web.WebSocketError` gives the code
  and the reason of the close frame. A code or a reason that the close
  cannot send (a code of the server, such as 1006) gives no code.
  """
  @spec close_using_reason(pid(), :atomics.atomics_ref(), term()) :: :ok
  def close_using_reason(pid, cells, %Web.WebSocketError{close_code: code, reason: reason})
      when code == 1000 or code in 3000..4999 do
    close(pid, cells, Frame.close_payload(code, reason))
  end

  def close_using_reason(pid, cells, _reason), do: close(pid, cells, "")

  # ---------------------------------------------------------------------------
  # The server
  # ---------------------------------------------------------------------------

  # A socket can be open for a long time with no message: then the engine
  # gives its garbage back.
  def start_link(argument),
    do: GenServer.start_link(__MODULE__, argument, hibernate_after: @hibernate_after)

  @impl true
  def init({mode, url, protocols, cells, holder, promises, limit, loop, conn}) do
    Process.flag(:trap_exit, true)
    Process.flag(:message_queue_data, :off_heap)
    if mode == :socket, do: :ok = Store.start_local()

    state = %{
      mode: mode,
      handle: handle(self(), url, protocols, cells),
      url: url,
      origin: Web.URL.origin(url),
      protocols: protocols,
      cells: cells,
      promises: promises,
      holder: holder,
      holder_monitor: Process.monitor(holder),
      holder?: true,
      conn: conn,
      phase: :connecting,
      sent_close: false,
      close_written: false,
      received_close: nil,
      failed: false,
      decoder: Frame.new(),
      message: nil,
      # The pong in the writer: `nil`, `:sent`, or `{:next, payload}`.
      pong: nil,
      max_message_size: limit,
      deflate: nil,
      active: false,
      timer: nil,
      stream: nil,
      # The handle of the abort algorithm of the signal of a
      # WebSocketStream, until the end of the opening handshake.
      signal: nil,
      stop: false,
      # The event loop of the global object of the holder, or `nil`.
      loop: EventLoop.start(loop)
    }

    if conn, do: {:ok, state}, else: {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    {:noreply, %{state | conn: Connection.start(state.url, state.protocols)}}
  end

  # The listeners are in this process: a different process asks for them
  # with a call.
  @impl true
  def handle_call({:listeners, request}, {client, _tag}, state) do
    {:reply, Store.local(request, client, nil), state}
  end

  # A write of the writable stream of a WebSocketStream.
  def handle_call({:write, cells, opcode, bytes}, from, %{cells: cells} = state)
      when opcode in [@text, @binary] and is_binary(bytes) do
    if writable?(state) do
      {frame, state} = encode(state, opcode, bytes)
      conn = transport(state.conn).write(state.conn, frame, {:reply, from})
      {:noreply, %{state | conn: conn}}
    else
      {:reply, :ok, state}
    end
  end

  # The handler gave the socket as its response: see `accept/4`.
  def handle_call(
        {:accept, cells, exchange, pid},
        _from,
        %{cells: cells, conn: %Upgraded{exchange: exchange, socket: nil} = conn} = state
      ) do
    conn = Upgraded.attach(conn, pid)

    upgrade = %{
      engine: self(),
      ref: conn.ref,
      protocol: conn.protocol,
      limit: state.max_message_size,
      idle_timeout: conn.idle_timeout
    }

    {:reply, {:ok, upgrade}, %{state | conn: conn}}
  end

  def handle_call({:accept, _cells, _exchange, _pid}, _from, state),
    do: {:reply, :error, state}

  # A call that the engine does not know: see "The requests" above.
  def handle_call(_request, _from, state), do: {:noreply, state}

  # A close during the connect, or an abort of the signal: the steps
  # "fail the WebSocket connection". The process that sent the message
  # changed the ready state from CONNECTING. With an event loop, the
  # connection can be established already, with its task `open` waiting:
  # that task then gives no event.
  @impl true
  def handle_cast({:fail, cells}, %{cells: cells, phase: phase} = state)
      when phase in [:connecting, :open] do
    finish(closed(state, false, 1006, "", true))
  end

  # The steps "start the WebSocket closing handshake".
  def handle_cast(
        {:close, cells, payload},
        %{cells: cells, phase: :open, sent_close: false} = state
      )
      when is_binary(payload) do
    finish(state |> start_closing(payload) |> process())
  end

  # A message of `send/2`. The bytes stay in `bufferedAmount` when the
  # closing handshake started.
  def handle_cast({:send, cells, opcode, bytes}, %{cells: cells} = state)
      when opcode in [@text, @binary] and is_binary(bytes) do
    if writable?(state) do
      done = {:sent, state.cells, @buffered, byte_size(bytes)}
      {frame, state} = encode(state, opcode, bytes)
      conn = transport(state.conn).write(state.conn, frame, done)
      {:noreply, %{state | conn: conn}}
    else
      {:noreply, state}
    end
  end

  # The handle of the abort algorithm of the signal: see
  # `watch_handshake/3`.
  def handle_cast(
        {:watch_handshake, cells, {pid, token} = handle},
        %{cells: cells, signal: nil} = state
      )
      when is_pid(pid) and is_reference(token) do
    if state.phase == :connecting,
      do: {:noreply, %{state | signal: handle}},
      else: {:noreply, release_signal(%{state | signal: handle})}
  end

  def handle_cast(_message, state), do: {:noreply, state}

  # The result of the handshake.
  @impl true
  def handle_info(
        {ref, {:open, socket, result}},
        %{conn: %{ref: ref}, phase: :connecting} = state
      ) do
    finish(established(%{state | conn: Connection.opened(state.conn, socket)}, result))
  end

  def handle_info({ref, {:error, _reason}}, %{conn: %{ref: ref}, phase: :connecting} = state) do
    finish(closed(state, false, 1006, "", true))
  end

  # A pull of the readable stream of a WebSocketStream.
  def handle_info({:web_stream_pull, ref, stream}, %{stream: %{readable: stream}} = state) do
    finish(process(%{state | stream: %{state.stream | pull: {ref, stream}}}))
  end

  def handle_info({:timeout, timer, kind}, %{timer: {timer, kind}} = state) do
    state = %{state | timer: nil}

    case {kind, state.received_close} do
      {:linger, {code, reason}} -> finish(closed(state, true, code, reason, false))
      _closing_or_flush -> finish(closed(state, false, 1006, "", state.failed))
    end
  end

  # The event loop runs the next task: see `Web.Internal.EventLoop`. After
  # the task, the engine decodes the next frame. With no event loop, the
  # message does not come from an event loop.
  def handle_info({:web_run_task, _ref}, %{loop: nil} = state), do: {:noreply, state}

  def handle_info({:web_run_task, ref}, state) do
    {task, loop} = EventLoop.take(state.loop, ref)
    state = %{state | loop: loop}
    state = if task, do: state |> run_task(task) |> resume(), else: state
    finish(%{state | loop: EventLoop.done(state.loop)})
  end

  # The holder stopped: see "The holder" above.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{holder_monitor: ref} = state) do
    holder_down(state, reason)
  end

  # The event loop stopped: no task can run. The engine acts as for the
  # stop of the holder.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{loop: %{monitor: ref}} = state) do
    holder_down(state, reason)
  end

  def handle_info(message, %{conn: conn} = state) when conn != nil do
    {event, conn} = transport(conn).event(conn, message)
    connection_event(event, %{state | conn: conn})
  end

  # A message of the connection after the close, while the task of the
  # close waits for the event loop.
  def handle_info(_message, state), do: {:noreply, state}

  # The events of `Web.Internal.WebSocket.Connection`, and of
  # `Web.Internal.WebSocket.Upgraded`.
  defp connection_event({:open, result}, state), do: finish(established(state, result))

  defp connection_event({:data, bytes}, state),
    do: finish(data(%{state | active: false}, bytes))

  defp connection_event({:message, opcode, data}, state) do
    message = %{opcode: opcode, data: data}
    finish(%{state | active: false} |> deliver(message) |> process())
  end

  defp connection_event({:end, messages, cause}, state),
    do: finish(ended(state, messages, cause))

  defp connection_event({:closed, code}, state),
    do: finish(closed(state, true, code, "", false))

  defp connection_event(:closed, state), do: finish(lost(state))

  defp connection_event({:error, _reason}, %{phase: :connecting} = state),
    do: finish(closed(state, false, 1006, "", true))

  defp connection_event({:error, _reason}, state), do: finish(lost(state))

  defp connection_event({:done, :flush}, state),
    do: finish(closed(state, false, 1006, "", true))

  defp connection_event({:done, :pong}, state), do: finish(pong_sent(state))

  defp connection_event({:done, :close}, state),
    do: finish(process(%{state | close_written: true}))

  defp connection_event(:unknown, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.conn, do: transport(state.conn).close(state.conn)
    Deflate.close(state.deflate)
  end

  # A report of the process, and `:sys.get_status/1`, show no password of
  # the URL and no `Authorization`: see `Web.Internal.Secret`.
  @impl true
  def format_status(status), do: Secret.format_status(status)

  defp finish(%{stop: true} = state), do: {:stop, :normal, state}
  defp finish(state), do: {:noreply, state}

  # The engine fires no event after the stop of the holder: the tasks that
  # wait run at once, with no event. A task of the close stops the engine.
  defp holder_down(state, reason) do
    {tasks, loop} = EventLoop.drop(state.loop)
    state = Enum.reduce(tasks, %{state | holder?: false, loop: loop}, &run_task(&2, &1))

    cond do
      state.stop ->
        {:stop, :normal, state}

      state.phase == :connecting ->
        update_ready(state.cells, @closed)
        {:stop, :normal, state}

      state.sent_close ->
        {:noreply, state}

      true ->
        finish(state |> start_closing(stop_payload(state.conn, reason)) |> process())
    end
  end

  # The payload of the close frame after the stop of the holder.
  defp stop_payload(%Upgraded{}, reason), do: <<Upgraded.stop_code(reason)::16>>
  defp stop_payload(_conn, _reason), do: ""

  # ---------------------------------------------------------------------------
  # The tasks
  # ---------------------------------------------------------------------------

  # The steps "queue a task": see "The tasks" above. With no event loop,
  # and after the stop of the holder, the task runs at once.
  defp queue_task(%{loop: nil} = state, task), do: run_task(state, task)
  defp queue_task(%{holder?: false} = state, task), do: run_task(state, task)
  defp queue_task(state, task), do: %{state | loop: EventLoop.queue(state.loop, task)}

  # "When the WebSocket connection is established": the ready state, the
  # extensions, and the subprotocol change in one step, then the event. A
  # close or an abort during the connect changed the ready state first:
  # then the connection fails, unless it failed already.
  defp run_task(state, {:open, word, result}) do
    case :atomics.compare_exchange(state.cells, @state, @connecting, word) do
      :ok -> announce(state, result)
      _closing when state.phase == :open -> closed(state, false, 1006, "", true)
      _closing -> state
    end
  end

  # "When a WebSocket message has been received": no event when the ready
  # state is not OPEN. The type of the data of a binary message is the
  # binary type at the time of the task.
  defp run_task(state, {:message, opcode, data}) do
    if ready_state(state.cells) == @open do
      data =
        cond do
          opcode == @text -> data
          binary_type(state.cells) == "blob" -> Web.Blob.new([Web.ArrayBuffer.new(data)])
          true -> Web.ArrayBuffer.new(data)
        end

      fire(
        state,
        Web.MessageEvent.__create__("message",
          data: data,
          origin: state.origin,
          target: state.handle
        )
      )
    else
      state
    end
  end

  # "When the WebSocket connection is closed": the ready state is CLOSED,
  # then the events or the promises. The engine stops after the task.
  defp run_task(state, {:closed, clean?, code, reason, error?}) do
    update_ready(state.cells, @closed)
    state = %{state | stop: true}

    cond do
      not state.holder? -> state
      state.mode == :socket -> close_events(state, clean?, code, reason, error?)
      true -> close_stream(state, clean?, code, reason)
    end
  end

  # After a task, the engine decodes the frames that wait.
  defp resume(%{phase: :open} = state), do: process(state)
  defp resume(state), do: state

  # ---------------------------------------------------------------------------
  # Feedback from the protocol
  # ---------------------------------------------------------------------------

  # The connection is established: the engine queues the task of the
  # Standard (see `run_task/2`), and decodes the bytes after the response.
  defp established(state, result) do
    index = if result.protocol == "", do: 0, else: index(state.protocols, result.protocol)

    word =
      @open ||| Deflate.encode(result.extensions) <<< @extensions_shift |||
        index <<< @protocol_shift

    deflate = if result.extensions, do: Deflate.new(result.extensions)

    %{state | phase: :open, deflate: deflate, decoder: Frame.feed(state.decoder, result.rest)}
    |> release_signal()
    |> queue_task({:open, word, result})
    |> process()
  end

  # The connection is established: the abort algorithm of the signal
  # leaves the signal.
  defp release_signal(%{signal: nil} = state), do: state

  defp release_signal(%{signal: handle} = state) do
    :ok = Web.AbortSignal.__remove_algorithm__(handle)
    %{state | signal: nil}
  end

  defp index(protocols, protocol), do: Enum.find_index(protocols, &(&1 == protocol)) + 1

  defp announce(%{mode: :socket} = state, _result) do
    fire(state, Web.Event.__create__("open", target: state.handle))
  end

  # The steps of the pull request: the two streams, and the promise
  # `opened`. The streams belong to the holder, as the promises.
  defp announce(%{mode: :stream} = state, result) do
    engine = self()
    cells = state.cells

    {readable, writable} =
      Promise.with_owner(state.holder, fn ->
        readable =
          ReadableStream.__new__(
            %{cancel: fn reason -> close_using_reason(engine, cells, reason) end},
            [high_water_mark: 1],
            direct_pull: {:process, engine}
          )

        writable =
          WritableStream.new(%{
            write: fn chunk, _controller -> write(engine, cells, chunk) end,
            close: fn _controller -> close(engine, cells, "") end,
            abort: fn reason -> close_using_reason(engine, cells, reason) end
          })

        {readable, writable}
      end)

    state.promises.resolve_opened.(%{
      readable: readable,
      writable: writable,
      extensions: Deflate.extensions(Deflate.encode(result.extensions)),
      protocol: result.protocol
    })

    stream = %{readable: readable.controller_pid, writable: writable.controller_pid, pull: nil}
    %{state | stream: stream}
  end

  # The connection is closed: the engine queues the task of the Standard
  # (see `run_task/2`).
  defp closed(state, clean?, code, reason, error?) do
    if state.conn, do: transport(state.conn).close(state.conn)
    cancel_timer(state.timer)
    state = %{state | conn: nil, timer: nil, phase: :closed}
    queue_task(state, {:closed, clean?, code, reason, error?})
  end

  defp close_events(state, clean?, code, reason, error?) do
    if error?, do: fire(state, Web.Event.__create__("error", target: state.handle))

    fire(
      state,
      Web.CloseEvent.__create__("close",
        was_clean: clean?,
        code: code,
        reason: reason,
        target: state.handle
      )
    )
  end

  # The steps of the pull request for a WebSocketStream. The abort of the
  # handshake settled the promises already.
  defp close_stream(state, clean?, code, reason) do
    cond do
      (:atomics.get(state.cells, @state) &&& @aborted) != 0 ->
        state

      state.stream == nil ->
        state.promises.reject_opened.(
          Web.WebSocketError.__new__("The WebSocket connection failed.")
        )

        close_stream_promise(state, clean?, code, reason)

      true ->
        close_stream_promise(complete_pull(state), clean?, code, reason)
    end
  end

  defp close_stream_promise(state, true, code, reason) do
    if state.stream do
      ReadableStream.close(state.stream.readable)

      WritableStream.error(
        state.stream.writable,
        Web.DOMException.exception(
          name: "InvalidStateError",
          message: "A closed WebSocketStream cannot be written to."
        )
      )
    end

    state.promises.resolve_closed.(%{close_code: code, reason: reason})
    state
  end

  defp close_stream_promise(state, false, code, reason) do
    error =
      Web.WebSocketError.__new__("The WebSocket connection closed.",
        close_code: code,
        reason: reason
      )

    if state.stream do
      ReadableStream.error(state.stream.readable, error)
      WritableStream.error(state.stream.writable, error)
    end

    state.promises.reject_closed.(error)
    state
  end

  # Only the engine writes CLOSED, and it writes no state after it.
  defp update_ready(cells, ready) do
    word = :atomics.get(cells, @state)

    case :atomics.compare_exchange(cells, @state, word, set_ready(word, ready)) do
      :ok ->
        :ok

      # `close/3` or the abort of the signal changed the state between the
      # read and the compare-exchange: a test cannot make it at a known
      # time.
      # coveralls-ignore-start
      _changed ->
        update_ready(cells, ready)
        # coveralls-ignore-stop
    end
  end

  # "When the WebSocket closing handshake is started": the ready state
  # becomes CLOSING, unless `close/3` changed it first. After the open,
  # `close/3` is the only other writer, and it writes only CLOSING: thus a
  # compare-exchange that fails found CLOSING.
  defp closing(state) do
    word = :atomics.get(state.cells, @state)

    if (word &&& @ready_bits) == @open,
      do: :atomics.compare_exchange(state.cells, @state, word, set_ready(word, @closing))

    state
  end

  # The steps "fire an event" at the socket: the listeners run in this
  # process. After the stop of the holder, no event fires.
  defp fire(%{holder?: false} = state, _event), do: state

  defp fire(state, event) do
    _not_canceled = Dispatch.dispatch(state.handle, event, self(), trusted: true)
    state
  end

  # ---------------------------------------------------------------------------
  # The reads
  # ---------------------------------------------------------------------------

  # After the close frame of the server, or after a failure, the bytes go:
  # the engine reads only to see the close of the connection.
  defp data(%{received_close: nil, failed: false} = state, bytes) do
    process(%{state | decoder: Frame.feed(state.decoder, bytes)})
  end

  defp data(state, _bytes), do: read(state)

  defp process(%{received_close: nil, failed: false} = state), do: next_frame(state)
  defp process(state), do: read(state)

  # The HTTP server does the frames of a socket that a handler accepted: the
  # engine asks for a message, not for bytes.
  defp next_frame(%{conn: %Upgraded{}} = state),
    do: if(wants_frame?(state), do: read(state), else: state)

  defp next_frame(state) do
    if wants_frame?(state) do
      case Frame.next(state.decoder, state.max_message_size, message_size(state.message)) do
        {:ok, frame, decoder} -> %{state | decoder: decoder} |> frame(frame) |> process()
        {:more, decoder} -> read(%{state | decoder: decoder})
        {:error, code} -> fail(state, code)
      end
    else
      state
    end
  end

  defp message_size(nil), do: 0
  defp message_size(message), do: message.size

  # A `Web.WebSocket` decodes a frame when no task waits. The backpressure
  # of a WebSocketStream: a frame only for a pull, or when the messages are
  # discarded.
  defp wants_frame?(%{mode: :socket, loop: loop}), do: EventLoop.empty?(loop)

  defp wants_frame?(%{stream: stream, cells: cells}),
    do: stream.pull != nil or ready_state(cells) != @open

  # The client did not send its close frame yet: see "The closing handshake".
  defp read(%{received_close: {_code, _reason}, close_written: false} = state), do: state

  defp read(%{active: false, conn: %{socket: socket} = conn} = state) when socket != nil do
    %{state | conn: transport(conn).read(conn), active: true}
  end

  defp read(state), do: state

  # The frames of RFC 6455, section 5. A control frame has no RSV1.
  defp frame(state, {_fin, true, opcode, _payload}) when opcode >= 8, do: fail(state, 1002)
  defp frame(state, {_fin, _rsv1, 0x8, payload}), do: close_frame(state, payload)
  defp frame(state, {_fin, _rsv1, 0x9, payload}), do: pong(state, payload)
  defp frame(state, {_fin, _rsv1, 0xA, _payload}), do: state

  defp frame(%{message: nil} = state, {fin, rsv1, opcode, payload}) when opcode in [1, 2] do
    message = %{opcode: opcode, compressed: rsv1, data: "", size: 0, tail: ""}

    if rsv1 and state.deflate == nil,
      do: fail(state, 1002),
      else: fragment(state, message, fin, payload)
  end

  defp frame(%{message: message} = state, {fin, false, 0x0, payload}) when message != nil,
    do: fragment(state, message, fin, payload)

  # A data frame in a message, a continuation with no message, and RSV1
  # on a continuation.
  defp frame(state, _frame), do: fail(state, 1002)

  # An automatic pong, until the client sent its close frame. The writer
  # has one pong at most, as RFC 6455 permits (section 5.5.3): a ping that
  # comes while the writer has a pong waits, and a later ping takes its
  # place. When the writer sent the pong, the engine gives it the pong of
  # the ping that waits. Thus a server that sends pings and does not read
  # cannot fill the writer. The payload that waits is a copy: it does not
  # keep the bytes of the read.
  defp pong(%{sent_close: true} = state, _payload), do: state
  defp pong(%{pong: nil} = state, payload), do: write_pong(state, payload)
  defp pong(state, payload), do: %{state | pong: {:next, :binary.copy(payload)}}

  defp write_pong(state, payload) do
    frame = Frame.encode(Frame.opcode(:pong), payload)
    %{state | conn: Connection.write(state.conn, frame, {:notify, :pong}), pong: :sent}
  end

  # The writer sent the pong. After the close frame of the client, the
  # ping that waits gets no pong.
  defp pong_sent(%{pong: {:next, payload}, sent_close: false} = state),
    do: write_pong(state, payload)

  defp pong_sent(state), do: %{state | pong: nil}

  # A text message is UTF-8: the check examines each fragment, thus it
  # fails at the first bad fragment. The size of a message is the size of
  # its bytes after the decompression: the UTF-8 bytes of a text.
  defp fragment(state, message, fin, payload) do
    with {:ok, data} <- decompress(state, message, payload, fin),
         {:ok, tail} <- utf8(message, data) do
      size = message.size + byte_size(data)
      message = %{message | data: append(message.data, data, fin), size: size, tail: tail}

      cond do
        not fin -> %{state | message: message}
        tail != "" -> fail(state, 1007)
        true -> deliver(%{state | message: nil}, message)
      end
    else
      {:error, code} -> fail(state, code)
    end
  end

  # The data of a message is one binary, not a list of the fragments. The
  # first fragment is a copy, and each next fragment appends its bytes: the
  # runtime appends in place. Thus a message keeps no read of the socket,
  # its memory is near its size, and an empty fragment adds nothing. The
  # payload of a frame is a part of the read of the socket, with no copy:
  # a message in one frame is a copy only when its payload is less than
  # half of that read.
  defp append("", data, true), do: own(data)
  defp append(message_data, data, _fin), do: <<message_data::binary, data::binary>>

  defp own(data) do
    if :binary.referenced_byte_size(data) > 2 * byte_size(data),
      do: :binary.copy(data),
      else: data
  end

  defp decompress(_state, %{compressed: false}, payload, _fin), do: {:ok, payload}

  # The decoder checked the size of an uncompressed frame. The
  # decompression stops when the message becomes larger than the limit.
  defp decompress(state, message, payload, fin) do
    room =
      if state.max_message_size == :infinity,
        do: :infinity,
        else: state.max_message_size - message.size

    case Deflate.decompress(state.deflate, payload, fin, room) do
      {:ok, data} -> {:ok, data}
      :too_large -> {:error, 1009}
    end
  rescue
    ErlangError -> {:error, 1002}
  end

  defp utf8(%{opcode: @text, tail: tail}, data) do
    case Frame.utf8(tail, data) do
      {:ok, tail} -> {:ok, tail}
      :error -> {:error, 1007}
    end
  end

  defp utf8(_binary, _data), do: {:ok, ""}

  # "When a WebSocket message has been received": a task of a
  # `Web.WebSocket` (see `run_task/2`). A WebSocketStream gets no message
  # when the ready state is not OPEN. After the stop of the holder, the
  # ready state is not OPEN.
  defp deliver(%{mode: :socket} = state, message) do
    queue_task(state, {:message, message.opcode, message.data})
  end

  defp deliver(state, message) do
    if ready_state(state.cells) == @open do
      deliver(state, message.opcode, message.data)
    else
      state
    end
  end

  defp deliver(%{mode: :stream} = state, opcode, data) do
    chunk = if opcode == @text, do: data, else: Web.Uint8Array.from(data)
    ReadableStream.enqueue(state.stream.readable, chunk)
    complete_pull(state)
  end

  # The enqueue and the end of the pull go from this process to the
  # stream, thus the stream gets them in their sequence.
  defp complete_pull(%{stream: %{pull: {ref, stream}}} = state) do
    Web.Stream.__send_info__(stream, {ref, :pulled})
    %{state | stream: %{state.stream | pull: nil}}
  end

  defp complete_pull(state), do: state

  # ---------------------------------------------------------------------------
  # The closing handshake
  # ---------------------------------------------------------------------------

  # The close frame of the server. The client sends the same status code
  # back, when it did not send its close frame (RFC 6455, section 5.5.1).
  # Then it waits for the server to close the TCP connection.
  defp close_frame(state, payload) do
    case Frame.parse_close(payload) do
      {:ok, code, reason} ->
        state = closing(%{state | received_close: {code, reason}, message: nil})
        echo = if code == 1005, do: "", else: <<code::16>>
        state = if state.sent_close, do: state, else: send_close(state, echo)
        start_timer(state, :linger, @linger)

      {:error, code} ->
        fail(state, code)
    end
  end

  defp start_closing(state, payload) do
    state
    |> closing()
    |> send_close(payload)
    |> start_timer(:closing, closing_timeout(state.conn))
  end

  defp closing_timeout(%Upgraded{} = conn), do: Upgraded.closing_timeout(conn)
  defp closing_timeout(_conn), do: @closing_timeout

  # The end of the messages of a socket that a handler accepted: see
  # `Web.Internal.WebSocket.Upgraded`. The engine delivers the messages that
  # wait at once: the client sent them before its close frame. The readable
  # stream of a `Web.WebSocketStream` keeps them in its queue, after its close
  # also. Then the engine waits for the stop of the process of the server.
  # The close frame of the client can also come after the close frame of the
  # server.
  defp ended(state, messages, cause) do
    state =
      Enum.reduce(messages, state, fn {:message, opcode, data}, state ->
        deliver(state, %{opcode: opcode, data: data})
      end)

    case cause do
      # The server sends its close frame, when it did not send one.
      {:remote, code, reason} ->
        %{closing(state) | received_close: {code, reason}, sent_close: true}
        |> start_timer(:linger, @linger)

      {:local, _code} when not state.sent_close ->
        %{closing(state) | sent_close: true}
        |> start_timer(:closing, closing_timeout(state.conn))

      :failed ->
        %{state | failed: true}

      _lost_or_closing ->
        state
    end
  end

  defp send_close(%{conn: %Upgraded{} = conn} = state, payload),
    do: %{state | conn: Upgraded.shut(conn, payload), sent_close: true}

  defp send_close(state, payload) do
    frame = Frame.encode(Frame.opcode(:close), payload)
    conn = Connection.write(state.conn, frame, {:notify, :close})
    %{state | conn: conn, sent_close: true}
  end

  # The steps "fail the WebSocket connection" of an open connection: a
  # close frame with the status code, when the client did not send one.
  defp fail(state, code) do
    frame = if state.sent_close, do: [], else: Frame.encode(Frame.opcode(:close), <<code::16>>)
    conn = Connection.write(state.conn, frame, {:notify, :flush})

    %{closing(state) | conn: conn, failed: true, sent_close: true, message: nil}
    |> start_timer(:flush, @linger)
  end

  # The server closed the connection, or the connection failed. After the
  # two close frames, the close is clean (RFC 6455, section 7.1.4). A
  # connection with no close frame of the server has the code 1006.
  defp lost(%{received_close: {code, reason}, sent_close: true} = state),
    do: closed(state, true, code, reason, false)

  defp lost(state), do: closed(state, false, 1006, "", state.failed)

  defp start_timer(state, kind, time) do
    cancel_timer(state.timer)
    %{state | timer: {:erlang.start_timer(time, self(), kind), kind}}
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer({timer, _kind}), do: :erlang.cancel_timer(timer)

  # ---------------------------------------------------------------------------
  # The writes
  # ---------------------------------------------------------------------------

  # The module of the connection.
  defp transport(%Upgraded{}), do: Upgraded
  defp transport(_conn), do: Connection

  # "If the WebSocket connection is established and the WebSocket closing
  # handshake has not yet started".
  defp writable?(state),
    do: state.phase == :open and not state.sent_close and state.received_close == nil

  # One frame for each message, compressed when the extension is in use.
  # The first compressed message makes the deflate context: see
  # `Web.Internal.WebSocket.Deflate`.
  defp encode(%{conn: %Upgraded{}} = state, opcode, bytes), do: {{opcode, bytes}, state}

  defp encode(state, opcode, bytes) do
    case state.deflate && Deflate.compress(state.deflate, bytes) do
      {:ok, compressed, deflate} ->
        {Frame.encode(opcode, compressed, true), %{state | deflate: deflate}}

      _no_compression ->
        {Frame.encode(opcode, bytes), state}
    end
  end
end
