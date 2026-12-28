defmodule Web.Dispatcher.HTTP.Tunnel do
  @moduledoc false

  # A tunnel of the extended CONNECT of RFC 8441 ("Bootstrapping WebSockets
  # with HTTP/2") on the shared HTTP/2 connection of an origin, for the
  # setting `http_protocols: [:http2]`. The tunnel is a stream of the
  # connection: it lives in the process of the connection, as a request
  # does, and it has no process of its own. See
  # `Web.Dispatcher.HTTP.Multiplex`, `Web.Dispatcher.HTTP.HTTP2`, and
  # `tla/Http2Tunnel.tla`.
  #
  # The process that calls `open/4` is the owner. The handle has the
  # field `tag`: a monitor of the process of the connection, and an alias
  # of the owner. The owner gets these messages:
  #
  #   * `{tag, {:response, status, headers}}`, one time: the final
  #     response. A 2xx status opens the tunnel. After a different status,
  #     the stream is closed, and no other message of the tunnel comes.
  #     An interim response gives no message.
  #   * `{tag, {:data, binary}}` for the data of each DATA frame of the
  #     server. A frame with no data gives no message. The bytes stay in
  #     the window of the stream until the owner gives them back with
  #     `credit/2`: the backpressure.
  #   * `{tag, :sent}` when the last byte of a `write/2` left the process
  #     of the connection, in the windows of flow control. The writes go in
  #     their sequence, and each write gets one `:sent`.
  #   * `{tag, :end}` when the server ends its side (END_STREAM). The side
  #     of the owner stays open until `finish/1` or `cancel/1`.
  #   * `{tag, {:error, reason}}`: a RST_STREAM frame of the server
  #     (`{:http2, {:server_closed_request, code}}`), an error of the
  #     connection, or a GOAWAY frame that did not include the stream. After
  #     it, the stream is closed, and no other message of the tunnel
  #     comes. The reason
  #     `:no_extended_connect` tells that the first SETTINGS frame of the
  #     server did not have SETTINGS_ENABLE_CONNECT_PROTOCOL with the value
  #     1: no stream was opened, and the owner can use HTTP/1.1.
  #   * `{:DOWN, tag, :process, pid, reason}` when the process of the
  #     connection stops. The monitor stays after the end of the tunnel:
  #     this message can come after each other message, until
  #     `cancel/1`. An owner that is done with the tunnel calls
  #     `cancel/1`: it also removes the credit that the owner collected.
  #
  # The errors `{:http2, :unprocessed}` and `{:http2, :refused}` tell that
  # the server did not process the tunnel: the owner can open a new
  # tunnel. The library does not open it again for the owner, thus the
  # limit of the refusals of a request does not apply. A `:DOWN` message
  # with the reason `:normal` or `:noproc` before the response tells the
  # same: the process of the connection stopped before it took the
  # tunnel. An owner that opens a new tunnel after each refusal must limit
  # its attempts itself.
  #
  # A tunnel has no time limit: an open WebSocket can be idle for a long
  # time. When the connection closes, the owner gets the error, and the
  # process of the connection stops: the tunnel does not keep it.
  #
  # When the owner stops, the process of the connection resets the stream
  # (RST_STREAM with CANCEL), as for a request.
  #
  # The owner gives back each byte that it took from a message, also
  # before a message of its protocol is complete: a server that has no
  # window cannot send the rest of that message. `credit/2` collects the
  # bytes in the dictionary of the owner, and sends them to the process of
  # the connection at half of the window of a stream or more: a small
  # message costs no message and no frame. Thus the owner holds one window
  # of data at most, and the server always has half of the window or more
  # when the owner took each byte. See `tla/Http2Credit.tla`.

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Multiplex

  @enforce_keys [:pid, :tag]
  defstruct [:pid, :tag]

  @type t :: %__MODULE__{pid: pid(), tag: reference()}

  # The smallest credit that goes to the process of the connection.
  @step HTTP2.credit_step()

  @doc """
  Opens a tunnel on the shared connection of `origin`: an extended CONNECT
  with the pseudo-header fields `:method` (CONNECT), `:protocol`,
  `:scheme`, `:path`, and `:authority`. `path` is the path and the query,
  and `headers` are the other fields, with names in lower case. The
  calling process is the owner. In place of the origin, the argument can
  be the process of a connection that exists: see
  `Web.Dispatcher.HTTP.Multiplex.lookup/1`.
  """
  @spec open(
          {:http | :https, String.t(), :inet.port_number()} | pid(),
          String.t(),
          String.t(),
          [{String.t(), String.t()}]
        ) :: t()
  def open(origin, path, protocol, headers) do
    pid = if is_pid(origin), do: origin, else: Multiplex.get(origin)
    tag = Process.monitor(pid, alias: :demonitor)
    send(pid, {:tunnel, self(), tag, {protocol, path, headers}})
    %__MODULE__{pid: pid, tag: tag}
  end

  @doc """
  Sends data on the tunnel: DATA frames with no END_STREAM flag. The owner
  gets `{tag, :sent}` when the last byte left the process of the
  connection. An empty write sends nothing, and gets `:sent` in its turn.
  The bytes become a binary here, in the process of the owner: the process
  of the connection does not copy them.
  """
  @spec write(t(), iodata()) :: :ok
  def write(%__MODULE__{pid: pid, tag: tag}, data) do
    send(pid, {:write, tag, IO.iodata_to_binary(data)})
    :ok
  end

  @doc """
  The owner took `bytes` of the data of the server: their window goes back
  to the server. See the credit above.
  """
  @spec credit(t(), non_neg_integer()) :: :ok
  def credit(%__MODULE__{pid: pid, tag: tag}, bytes) when is_integer(bytes) and bytes >= 0 do
    key = {__MODULE__, tag}

    case Process.get(key, 0) + bytes do
      total when total >= @step ->
        Process.delete(key)
        send(pid, {:credit, tag, total})

      total ->
        Process.put(key, total)
    end

    :ok
  end

  @doc """
  Ends the side of the owner: an empty DATA frame with the END_STREAM flag,
  after the bytes of each write. The side of the server continues.
  """
  @spec finish(t()) :: :ok
  def finish(%__MODULE__{pid: pid, tag: tag}) do
    send(pid, {:finish, tag})
    :ok
  end

  @doc """
  Stops the tunnel: the stream gets RST_STREAM with CANCEL. After this
  call, no message of the tunnel comes: the alias is not active, the
  monitor is removed, and the messages in the mailbox go away. A tunnel
  that ended has no stream to reset: the call only removes the monitor.
  """
  @spec cancel(t()) :: :ok
  def cancel(%__MODULE__{pid: pid, tag: tag}) do
    send(pid, {:cancel, tag})
    Process.demonitor(tag, [:flush])
    Process.delete({__MODULE__, tag})
    flush(tag)
  end

  defp flush(tag) do
    receive do
      {^tag, _message} -> flush(tag)
    after
      0 -> :ok
    end
  end
end
