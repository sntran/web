defmodule Web.Dispatcher.HTTP.HTTP2 do
  @moduledoc false

  # A connection of HTTP/2 (RFC 9113) of the HTTP client, on a socket of
  # `:gen_tcp` or `:ssl` that `Web.Socket.Transport` opened. The functions
  # have the same meaning as the functions of
  # `Web.Dispatcher.HTTP.HTTP1`: see `Web.Dispatcher.HTTP.Conn`. The
  # frames come from `Web.Dispatcher.HTTP.HTTP2.Frame`, and the header
  # blocks from `Web.Dispatcher.HTTP.HPACK`.
  #
  # The connection is data: it has no process. The process that owns the
  # socket gives each message of the socket to `stream/2`, and gets the
  # events of the responses: `{:status, ref, status}`, `{:headers, ref,
  # headers}`, `{:data, ref, data}`, `{:done, ref}`, `{:error, ref,
  # reason}`, and `{:pong, ref}`.
  #
  # ## The start (section 3.4)
  #
  # `initiate/5` sends the connection preface: the 24 bytes of the client,
  # a SETTINGS frame, and a WINDOW_UPDATE frame for the window of the
  # connection. The settings of the client:
  #
  #   * SETTINGS_ENABLE_PUSH is 0: the client does not use server push. A
  #     PUSH_PROMISE frame is a connection error (section 8.4).
  #   * SETTINGS_INITIAL_WINDOW_SIZE is 4 MiB, and the window of the
  #     connection is 16 MiB.
  #   * SETTINGS_MAX_HEADER_LIST_SIZE is 256 KiB, as the limit of the
  #     parser of HTTP/1.1.
  #   * SETTINGS_NO_RFC7540_PRIORITIES is 1 (RFC 9218, section 2.1): see
  #     "The priority".
  #   * Each other setting has its default value: a dynamic table of
  #     4,096 bytes, and frames of 16,384 bytes at most.
  #
  # The first frame of the server is a SETTINGS frame: before it, the
  # state is `:handshaking`, and the client uses the default settings of
  # the server, with 100 concurrent streams.
  #
  # ## The acknowledgement of SETTINGS (section 6.5.3)
  #
  # The server acknowledges the SETTINGS frame of the client.
  # `settings_deadline` is the time limit for the acknowledgement: a
  # monotonic time in milliseconds. The limit has the length of the connect
  # time limit of the connection: the option `:timeout` of
  # `:transport_opts`, or else the setting `connect_timeout`. It starts
  # when the client sent its SETTINGS frame: the time of the connect and of
  # the TLS handshake is not a part of it. The value `:infinity` gives no
  # limit.
  #
  # The connection has no timer. `stream/2` examines the limit after the
  # frames of each message of the socket. When the acknowledgement did not
  # come and the limit is not in the future, the result is a connection
  # error of type SETTINGS_TIMEOUT. An acknowledgement in the message comes
  # first. After the acknowledgement, the limit is `nil`, and `stream/2`
  # reads no clock. A server that sends nothing gives no message: the time
  # limits of the request handle that case. See `tla/Http2Settings.tla`.
  #
  # ## The streams (section 5.1)
  #
  # A request opens a stream with the next odd identifier. `streams` has
  # the streams that are not closed, thus its size is the number of the
  # open requests. A stream is `:open` while the request body goes, and
  # `:half_closed_local` after its end. A stream that the server ends, or
  # that one side resets, leaves the map.
  #
  # A frame on a stream that is not in the map:
  #
  #   * an identifier that the client did not use (an odd one from
  #     `next_id`, or an even one: the client permits no push) is a
  #     connection error of type PROTOCOL_ERROR (section 5.1.1), but not
  #     for PRIORITY;
  #   * a stream that is closed gets no event. Its DATA counts for the
  #     window of the connection, and its header block goes through the
  #     HPACK decoder: the two ends keep the same state (section 5.1).
  #     The client does not keep the closed streams, thus it does not
  #     know which side closed a stream.
  #
  # ## The extended CONNECT (RFC 8441)
  #
  # `tunnel/4` opens a tunnel: a stream with the method CONNECT and the
  # pseudo-header field `:protocol`, for example `websocket`. The client
  # sends it only after the server sent SETTINGS_ENABLE_CONNECT_PROTOCOL
  # with the value 1 (RFC 8441, section 3). `extended_connect/1` tells the
  # value: `nil` before the first SETTINGS frame of the server. A server
  # that sends the value 1, and later the value 0, makes a connection error
  # of type PROTOCOL_ERROR.
  #
  # A tunnel stream has the phase `:connect` until its final response. A
  # 2xx response opens the tunnel: the phase is `:tunnel`, and each DATA
  # frame after it is data of the tunnel. The response has no length: the
  # client ignores `content-length` in a 2xx response to CONNECT (RFC 9110,
  # section 9.3.6). Each other final status closes the stream: the client
  # resets a stream that the server did not end, and the stream gives the
  # event `{:done, ref}` after its head.
  #
  # The END_STREAM flag of the server ends its side of the tunnel, as the
  # FIN bit of TCP (RFC 9113, section 8.5). The event is `{:done, ref}`.
  # When the side of the client is open, the stream is then
  # `:half_closed_remote`: the client can send DATA, and `:eof` of
  # `stream_request_body/3` closes the stream. A DATA frame or a HEADERS
  # frame of the server after the END_STREAM flag is a stream error of type
  # STREAM_CLOSED (section 5.1). A HEADERS frame after the response is a
  # stream error of type PROTOCOL_ERROR (section 8.5). A RST_STREAM frame
  # of the server is always an error of a tunnel, also with the code
  # NO_ERROR (RFC 8441, section 5).
  #
  # ## The priority (section 5.3.2, and RFC 9218)
  #
  # Section 5.3.2 deprecates the priority scheme of RFC 7540. The client
  # sends no signal of that scheme, and it tells the server so with
  # SETTINGS_NO_RFC7540_PRIORITIES. The priority of a HEADERS frame and a
  # PRIORITY frame of the server have no effect.
  #
  # The priority of a request is its header field `priority` (RFC 9218,
  # section 4): the caller gives it, see `Web.Dispatcher.HTTP.Exchange`.
  # The client sends no PRIORITY_UPDATE frame. A PRIORITY_UPDATE frame of
  # the server is a connection error of type PROTOCOL_ERROR (RFC 9218,
  # section 7.1).
  #
  # `settings` has SETTINGS_NO_RFC7540_PRIORITIES of the first SETTINGS
  # frame of the server. A server must not change the value (RFC 9218,
  # section 2.1): a different value in a subsequent frame has no effect.
  # The value changes nothing that the client sends.
  #
  # ## Flow control (sections 5.2 and 6.9)
  #
  # `send_window` and the `send_window` of a stream are the bytes of DATA
  # that the client can send. `stream_request_body/3` does not send more:
  # the caller reads `get_window_size/2` first. A change of
  # SETTINGS_INITIAL_WINDOW_SIZE of the server changes the window of each
  # stream, and can make it negative (section 6.9.2). A window above
  # 2^31-1 is an error (section 6.9.1).
  #
  # `receive_window` and the `receive_window` of a stream are the bytes of
  # DATA that the server can send: the payload of a DATA frame with its
  # padding (section 6.1). The client gives the bytes back with
  # WINDOW_UPDATE. The window of the connection goes back when the data
  # comes: at half of its size or less, the client gives back each byte
  # that it took. Thus one response does not stop the other responses.
  # The option `:flow` of `initiate/5` selects how the window of a stream
  # goes back:
  #
  #   * `:arrival` (the default): when the data comes, as the window of
  #     the connection. It does not wait for a reader of the body: the
  #     process that owns the socket stops to read the socket when it has
  #     too much data. This is for a connection with one request at a
  #     time.
  #   * `:credit`: only at `credit/3`. The caller tells the bytes of the
  #     body that a reader took, and the stream gets a WINDOW_UPDATE frame
  #     for them. Thus the data that no reader took is not larger than
  #     the window of the stream. The padding has no reader: its bytes go
  #     back when the frame comes. This is for a connection that many
  #     requests share: see `Web.Dispatcher.HTTP.Multiplex` and
  #     `tla/Http2Credit.tla`.
  #
  # A DATA frame that is larger than the window of its stream is a stream
  # error of type FLOW_CONTROL_ERROR, and a DATA frame that is larger than
  # the window of the connection is a connection error of the same type
  # (section 6.9.1). The client tells its windows one time, in its first
  # frames and before its first request, and it does not make them
  # smaller after that. Thus the server has the windows at the start of
  # each stream, and a window of the client is never smaller than the
  # window that the server has: a server that obeys the windows gets no
  # such error. A server that did not apply the settings of the client
  # has the default window, which is smaller. With `:arrival`, a window
  # of the client is larger than its half after each frame, and a frame
  # is not larger than 16,384 bytes: the error cannot occur. With
  # `:credit`, the window of a stream can be empty: a server that does
  # not stop then gets the error, and does not fill the memory.
  #
  # ## The frames that the client sends in `stream/2`
  #
  # The acknowledgements of SETTINGS and PING, the WINDOW_UPDATE frames,
  # and the RST_STREAM frames of one message of the socket go in one
  # write, at the end of `stream/2`. Thus their memory has the limit of
  # the size of the message: a flood of SETTINGS or PING frames does not
  # fill the memory.
  #
  # ## The errors
  #
  # A connection error (section 5.4.1) sends a GOAWAY frame, closes the
  # socket, and is the error of `stream/2`. A stream error (section 5.4.2)
  # sends a RST_STREAM frame, and is the event `{:error, ref, reason}` of
  # its request. An error of the protocol is `{:http2, reason}`: see
  # `Web.Dispatcher.HTTP.Conn.error/2`. An error of the socket is the
  # reason of `Web.Socket.Transport`.
  #
  # A RST_STREAM frame of the server is the error `{:server_closed_request,
  # code}` of its request. The code NO_ERROR after the response head is
  # not an error: it is the end of the response (section 8.1).
  #
  # After a GOAWAY frame of the server (section 6.8), the state is
  # `{:goaway, code, debug}`: the connection takes no new request, and the
  # requests that the server did not process get the error `:unprocessed`
  # or `:refused`, see `unprocessed/1`. `accepted?` tells if the server
  # accepted a stream of the connection: a response head came, or a GOAWAY
  # frame with a last stream identifier above 0. A server that accepts no
  # stream of the connection gives the error `:refused`, else the error is
  # `:unprocessed`. The caller limits the new attempts for the two errors:
  # a server can take back a stream with a second GOAWAY frame, with a
  # smaller last stream identifier.
  # A GOAWAY frame with an error code makes `stream/2` give the error
  # `{:server_closed_connection, code, debug}` for each message: the
  # caller asks the socket for the next message itself.

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Internal.Ascii
  alias Web.Socket.Transport

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  @default_window 65_535
  @max_window 0x7FFFFFFF
  @max_stream 0x7FFFFFFF

  # The values that the client tells the server.
  @connection_window 16_777_216
  @stream_window 4_194_304
  @max_header_list_size 262_144
  # The largest frame that the client takes: the default of
  # SETTINGS_MAX_FRAME_SIZE.
  @max_frame_size 16_384
  # The bytes of the header of a frame (section 4.1).
  @frame_header 9

  # The type of a CONTINUATION frame (section 6.10).
  @continuation 0x9

  # The type of a PRIORITY_UPDATE frame (RFC 9218, section 7.1).
  @priority_update 0x10

  # Section 8.2.2: a message of HTTP/2 does not have these fields.
  @connection_specific ~w(connection keep-alive proxy-connection te transfer-encoding upgrade)

  defstruct socket: nil,
            scheme: "https",
            authority: "",
            mode: :active,
            # How the window of a stream goes back to the server: `:arrival`
            # or `:credit`.
            flow: :arrival,
            state: :handshaking,
            # The bytes of a frame that is not complete.
            buffer: "",
            # The frames to send at the end of `stream/2`, the last one
            # first.
            out: [],
            encoder: nil,
            decoder: nil,
            # The settings of the server (section 6.5.2).
            settings: %{
              header_table_size: 4_096,
              max_concurrent_streams: 100,
              initial_window_size: @default_window,
              max_frame_size: 16_384,
              max_header_list_size: :infinity,
              enable_connect_protocol: false,
              no_rfc7540_priorities: false
            },
            send_window: @default_window,
            receive_window: @connection_window,
            next_id: 1,
            streams: %{},
            refs: %{},
            # A header block that continues: the stream, its END_STREAM
            # flag, and the bytes of the block.
            block: nil,
            pings: :queue.new(),
            # The server accepted a stream of the connection: see "The
            # errors".
            accepted?: false,
            # The time limit for the acknowledgement of the SETTINGS frame
            # of the client, or `nil` after the acknowledgement and for no
            # limit.
            settings_deadline: nil,
            private: %{}

  @type t :: %__MODULE__{}

  @type event ::
          {:status, reference(), 100..999}
          | {:headers, reference(), [{String.t(), String.t()}]}
          | {:data, reference(), binary()}
          | {:done, reference()}
          | {:error, reference(), term()}
          | {:pong, reference()}

  # ---------------------------------------------------------------------------
  # The start and the end
  # ---------------------------------------------------------------------------

  @doc """
  A connection on an open socket. `hostname` and `port` give the
  pseudo-header field `:authority`. The option `:mode` is `:active` (the
  default) or `:passive`. The option `:flow` is `:arrival` (the default)
  or `:credit`: see "Flow control" above. The socket closes when the
  connection cannot start.
  """
  @spec initiate(:http | :https, term(), String.t(), :inet.port_number(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def initiate(scheme, socket, hostname, port, options) do
    mode = Keyword.get(options, :mode, :active)
    flow = Keyword.get(options, :flow, :arrival)

    settings = [
      no_rfc7540_priorities: true,
      enable_push: false,
      initial_window_size: @stream_window,
      max_header_list_size: @max_header_list_size
    ]

    preface = [
      @preface,
      Frame.encode({:settings, settings}),
      Frame.encode({:window_update, 0, @connection_window - @default_window})
    ]

    with :ok <- HTTP1.set_buffer(socket),
         :ok <- Transport.send(socket, preface),
         :ok <- if(mode == :active, do: Transport.setopts(socket, active: :once), else: :ok) do
      {:ok,
       %__MODULE__{
         socket: socket,
         scheme: Atom.to_string(scheme),
         authority: HTTP1.host(scheme, hostname, port),
         mode: mode,
         settings_deadline: settings_deadline(options),
         flow: flow,
         encoder: HPACK.encoder(),
         decoder: HPACK.decoder()
       }}
    else
      {:error, reason} ->
        Transport.close(socket)
        {:error, reason}
    end
  end

  # Section 6.5.3: the time limit for the acknowledgement of the SETTINGS
  # frame starts now, after the frame went to the socket. Its length is
  # the connect time limit: see `Web.Socket.Transport.connect/3`.
  defp settings_deadline(options) do
    timeout =
      options
      |> Keyword.get(:transport_opts, [])
      |> Keyword.get_lazy(:timeout, &Web.Application.connect_timeout/0)

    case timeout do
      :infinity -> nil
      timeout -> System.monotonic_time(:millisecond) + timeout
    end
  end

  @doc """
  Tells if the connection is open: for new requests (`:write`, the
  default), or for the responses of its requests (`:read`).
  """
  @spec open?(t(), :read | :write) :: boolean()
  def open?(conn, type \\ :write)
  def open?(%__MODULE__{state: :closed}, _type), do: false
  def open?(%__MODULE__{state: {:goaway, _code, _debug}}, type), do: type == :read
  def open?(%__MODULE__{next_id: next_id}, type), do: type == :read or next_id <= @max_stream

  @doc """
  The error of a request that the connection gives back before the server
  processed it: a request that did not go to the server, or a stream above
  the last stream identifier of a GOAWAY frame. The error is `:unprocessed`
  when the server accepted a stream of the connection, and `:refused` when
  it accepted none.
  """
  @spec unprocessed(t()) :: {:http2, :unprocessed | :refused}
  def unprocessed(%__MODULE__{accepted?: true}), do: error(:unprocessed)
  def unprocessed(%__MODULE__{}), do: error(:refused)

  @doc "Closes the connection. An open connection sends a GOAWAY frame first."
  @spec close(t()) :: {:ok, t()}
  def close(%__MODULE__{state: state} = conn) when state in [:handshaking, :open] do
    _ = Transport.send(conn.socket, Frame.encode({:goaway, 0, :no_error, ""}))
    {:ok, shut(conn)}
  end

  def close(%__MODULE__{} = conn), do: {:ok, shut(conn)}

  defp shut(%{state: :closed} = conn), do: conn

  defp shut(conn) do
    Transport.close(conn.socket)
    %{conn | state: :closed}
  end

  @doc """
  Gives the socket to another process, with its messages in the mailbox:
  see `Web.Socket.Transport.controlling_process/2`.
  """
  @spec controlling_process(t(), pid()) :: {:ok, t()} | {:error, term()}
  def controlling_process(%__MODULE__{} = conn, pid) do
    with :ok <- Transport.controlling_process(conn.socket, pid), do: {:ok, conn}
  end

  @doc """
  Sets the mode of the socket: `:active` gives the next message of the
  socket, and `:passive` gives no message.
  """
  @spec set_mode(t(), :active | :passive) :: {:ok, t()} | {:error, term()}
  def set_mode(%__MODULE__{} = conn, mode) do
    active = if mode == :active, do: :once, else: false
    with :ok <- Transport.setopts(conn.socket, active: active), do: {:ok, %{conn | mode: mode}}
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
  A setting of the server (RFC 9113, section 6.5.2), for example
  `:max_concurrent_streams`. Before the SETTINGS frame of the server, the
  value is the default.
  """
  @spec get_server_setting(t(), atom()) :: term()
  def get_server_setting(%__MODULE__{settings: settings}, name), do: Map.fetch!(settings, name)

  @doc """
  Tells if the server permits the extended CONNECT of RFC 8441: the value
  of SETTINGS_ENABLE_CONNECT_PROTOCOL. The result is `nil` before the
  first SETTINGS frame of the server: the client does not know it yet.
  """
  @spec extended_connect(t()) :: boolean() | nil
  def extended_connect(%__MODULE__{state: :handshaking}), do: nil
  def extended_connect(%__MODULE__{settings: settings}), do: settings.enable_connect_protocol

  @doc """
  The bytes of a request body that the window of the connection, or of a
  request, permits now. A request that ended has no window. The window of
  a request can be negative (section 6.9.2): the result is then 0.
  """
  @spec get_window_size(t(), :connection | {:request, reference()}) :: non_neg_integer()
  def get_window_size(%__MODULE__{send_window: window}, :connection), do: window

  def get_window_size(%__MODULE__{} = conn, {:request, ref}) do
    case conn.refs do
      %{^ref => id} -> max(Map.fetch!(conn.streams, id).send_window, 0)
      _ended -> 0
    end
  end

  @doc "The number of the requests that did not end."
  @spec open_request_count(t()) :: non_neg_integer()
  def open_request_count(%__MODULE__{streams: streams}), do: map_size(streams)

  # ---------------------------------------------------------------------------
  # A request
  # ---------------------------------------------------------------------------

  @doc """
  Sends a request. The body is `nil`, iodata, `:stream`, or `{:stream,
  length}`: the pieces of a body from a stream go with
  `stream_request_body/3`. A body of iodata goes in the windows of flow
  control: a larger one is an error. The response comes as events of
  `stream/2`.

  `{:stream, length}` is a body of a known length that goes in pieces, for
  example because it is larger than a window. The request has the field
  `content-length` with the length, as a request with a body of iodata. A
  field `content-length` of the caller stays: the request has one such
  field at most.
  """
  @spec request(
          t(),
          String.t(),
          String.t(),
          [{String.t(), String.t()}],
          nil | iodata() | :stream | {:stream, non_neg_integer()}
        ) :: {:ok, t(), reference()} | {:error, t(), term()}
  def request(%__MODULE__{state: :closed} = conn, _method, _target, _headers, _body),
    do: {:error, conn, error(:closed)}

  # After a GOAWAY frame, and when each stream identifier is used
  # (section 5.1.1), a new request needs a new connection.
  def request(%__MODULE__{state: state, next_id: next_id} = conn, _method, _target, _headers, _b)
      when is_tuple(state) or next_id > @max_stream,
      do: {:error, conn, error(:closed_for_writing)}

  def request(%__MODULE__{} = conn, method, target, headers, {:stream, length}),
    do: request(conn, method, target, put_length(headers, length), :stream)

  def request(%__MODULE__{} = conn, method, target, headers, body) do
    settings = conn.settings

    with :ok <- check_method(method),
         :ok <- check_target(target),
         :ok <- check_streams(conn, settings.max_concurrent_streams),
         {:ok, authority, fields} <- fields(headers, HTTP1.pattern(), nil, []),
         fields = pseudo(conn, method, target, authority, defaults(fields, body)),
         :ok <- check_list_size(fields, settings.max_header_list_size),
         {:ok, size} <- check_body(body, conn.send_window, settings.initial_window_size) do
      id = conn.next_id
      {block, encoder} = HPACK.encode(fields, conn.encoder)
      end_stream? = body == nil or (body != :stream and size == 0)
      max = settings.max_frame_size

      frames = [
        header_frames(id, block, end_stream?, max)
        | if(size == 0, do: [], else: data_frames(id, body, size, max, true))
      ]

      case Transport.send(conn.socket, frames) do
        :ok ->
          ref = make_ref()

          stream = %{
            ref: ref,
            state: if(body == :stream, do: :open, else: :half_closed_local),
            send_window: settings.initial_window_size - size,
            receive_window: @stream_window,
            head?: method == "HEAD",
            # `:head` before the final response, and then `:body`.
            phase: :head,
            # The value of `content-length`, and the bytes of DATA.
            length: nil,
            received: 0
          }

          {:ok,
           %{
             conn
             | encoder: encoder,
               next_id: id + 2,
               send_window: conn.send_window - size,
               streams: Map.put(conn.streams, id, stream),
               refs: Map.put(conn.refs, ref, id)
           }, ref}

        {:error, reason} ->
          {:error, shut(conn), reason}
      end
    else
      {:error, reason} -> {:error, conn, error(reason)}
    end
  end

  @doc """
  Opens a tunnel with the extended CONNECT of RFC 8441: `protocol` is the
  pseudo-header field `:protocol`, for example `"websocket"`, and `target`
  is the path and the query. The stream has no END_STREAM flag: the data of
  the tunnel goes with `stream_request_body/3`, after a 2xx response. See
  "The extended CONNECT" above. The error `{:http2, :no_extended_connect}`
  tells that the server did not send SETTINGS_ENABLE_CONNECT_PROTOCOL with
  the value 1: the client sent nothing.
  """
  @spec tunnel(t(), String.t(), String.t(), [{String.t(), String.t()}]) ::
          {:ok, t(), reference()} | {:error, t(), term()}
  def tunnel(%__MODULE__{state: :closed} = conn, _protocol, _target, _headers),
    do: {:error, conn, error(:closed)}

  def tunnel(%__MODULE__{state: state, next_id: next_id} = conn, _protocol, _target, _headers)
      when is_tuple(state) or next_id > @max_stream,
      do: {:error, conn, error(:closed_for_writing)}

  # RFC 8441, section 3: before the SETTINGS frame of the server, the value
  # is the default, 0.
  def tunnel(%__MODULE__{settings: %{enable_connect_protocol: false}} = conn, _p, _target, _h),
    do: {:error, conn, error(:no_extended_connect)}

  def tunnel(%__MODULE__{} = conn, protocol, target, headers) do
    settings = conn.settings

    with :ok <- check_protocol(protocol),
         :ok <- check_target(target),
         :ok <- check_streams(conn, settings.max_concurrent_streams),
         {:ok, authority, fields} <- fields(headers, HTTP1.pattern(), nil, []),
         fields = tunnel_fields(conn, protocol, target, authority, fields),
         :ok <- check_list_size(fields, settings.max_header_list_size) do
      id = conn.next_id
      {block, encoder} = HPACK.encode(fields, conn.encoder)

      case Transport.send(conn.socket, header_frames(id, block, false, settings.max_frame_size)) do
        :ok ->
          ref = make_ref()

          stream = %{
            ref: ref,
            state: :open,
            send_window: settings.initial_window_size,
            receive_window: @stream_window,
            head?: false,
            phase: :connect,
            length: nil,
            received: 0
          }

          {:ok,
           %{
             conn
             | encoder: encoder,
               next_id: id + 2,
               streams: Map.put(conn.streams, id, stream),
               refs: Map.put(conn.refs, ref, id)
           }, ref}

        {:error, reason} ->
          {:error, shut(conn), reason}
      end
    else
      {:error, reason} -> {:error, conn, error(reason)}
    end
  end

  # The value of `:protocol` is an upgrade token (RFC 8441, section 4): a
  # token of RFC 9110.
  defp check_protocol(protocol) do
    if Ascii.token?(protocol), do: :ok, else: {:error, {:invalid_protocol, protocol}}
  end

  # RFC 8441, sections 4 and 5: `:scheme`, `:path`, and `:authority` give
  # the target URI. The fields `connection` and `upgrade` do not go: see
  # `fields/4`.
  defp tunnel_fields(conn, protocol, target, authority, fields) do
    [
      {":method", "CONNECT"},
      {":protocol", protocol},
      {":scheme", conn.scheme},
      {":authority", authority || conn.authority},
      {":path", target}
      | put_new(fields, "user-agent", &HTTP.user_agent/0)
    ]
  end

  # The field `content-length` of a body of a known length that goes in
  # pieces (RFC 9110, section 8.6). The names of the caller can have upper
  # case here.
  defp put_length(headers, length) do
    if Enum.any?(headers, fn {name, _value} -> Ascii.downcase(name) == "content-length" end),
      do: headers,
      else: [{"content-length", Integer.to_string(length)} | headers]
  end

  # A method is a token (RFC 9110, section 9.1).
  defp check_method(method) do
    if Ascii.token?(method), do: :ok, else: {:error, {:invalid_request_method, method}}
  end

  # The URL parser makes the request target, and it encodes each byte that
  # is not visible ASCII: see `Web.Dispatcher.HTTP.HTTP1.Request`.
  defp check_target(""), do: {:error, {:invalid_request_target, ""}}
  defp check_target(target), do: check_target(target, target)

  defp check_target(<<char, rest::binary>>, target) when char in 0x21..0x7E,
    do: check_target(rest, target)

  defp check_target(<<>>, _target), do: :ok
  defp check_target(_rest, target), do: {:error, {:invalid_request_target, target}}

  # Section 5.1.2: the client does not open more streams than the server
  # permits.
  defp check_streams(conn, max) do
    if map_size(conn.streams) < max, do: :ok, else: {:error, :too_many_concurrent_requests}
  end

  # The regular fields of the request, with their names in lower case
  # (section 8.2.1). A name is a token, and a value has no NUL, CR, or LF,
  # as for HTTP/1.1. The field `host` gives the pseudo-header field
  # `:authority` (section 8.3.1), and the connection-specific fields do
  # not go (section 8.2.2): the framing of HTTP/2 does their work.
  defp fields([{name, value} | rest], pattern, authority, acc) do
    name = Ascii.downcase(name)

    cond do
      not Ascii.token?(name) -> {:error, {:invalid_header_name, name}}
      :binary.match(value, pattern) != :nomatch -> {:error, {:invalid_header_value, name, value}}
      name == "host" -> fields(rest, pattern, authority || value, acc)
      skip?(name, value) -> fields(rest, pattern, authority, acc)
      true -> fields(rest, pattern, authority, [{name, value} | acc])
    end
  end

  defp fields([], _pattern, authority, acc), do: {:ok, authority, :lists.reverse(acc)}

  # `te` can have the value `trailers` only.
  defp skip?("te", value), do: Ascii.downcase(value) != "trailers"
  defp skip?(name, _value), do: name in @connection_specific

  defp defaults(fields, body) do
    fields = put_new(fields, "user-agent", &HTTP.user_agent/0)

    if body in [nil, :stream],
      do: fields,
      else: put_new(fields, "content-length", fn -> body |> IO.iodata_length() |> to_string() end)
  end

  defp put_new(fields, name, value) do
    if List.keymember?(fields, name, 0), do: fields, else: [{name, value.()} | fields]
  end

  # Section 8.3.1: the pseudo-header fields come first.
  defp pseudo(conn, method, target, authority, fields) do
    [
      {":method", method},
      {":scheme", conn.scheme},
      {":authority", authority || conn.authority},
      {":path", target}
      | fields
    ]
  end

  # SETTINGS_MAX_HEADER_LIST_SIZE of the server (section 6.5.2): the size
  # of the names and the values, plus 32 for each field.
  defp check_list_size(_fields, :infinity), do: :ok

  defp check_list_size(fields, max) do
    size =
      Enum.reduce(fields, 0, fn {name, value}, acc ->
        acc + byte_size(name) + byte_size(value) + 32
      end)

    if size <= max, do: :ok, else: {:error, {:max_header_list_size_exceeded, size, max}}
  end

  # A body of iodata goes with the request: it must be in the window of
  # the new stream and in the window of the connection.
  defp check_body(body, _connection, _stream) when body in [nil, :stream], do: {:ok, 0}

  defp check_body(body, connection, stream) do
    size = IO.iodata_length(body)

    cond do
      size > stream -> {:error, {:exceeds_window_size, :request, stream}}
      size > connection -> {:error, {:exceeds_window_size, :connection, connection}}
      true -> {:ok, size}
    end
  end

  # A header block that is larger than a frame continues in CONTINUATION
  # frames (section 6.10).
  defp header_frames(id, block, end_stream?, max) do
    if IO.iodata_length(block) <= max do
      Frame.encode({:headers, id, block, end_stream?, true, nil, nil})
    else
      <<first::binary-size(^max), rest::binary>> = IO.iodata_to_binary(block)

      [
        Frame.encode({:headers, id, first, end_stream?, false, nil, nil})
        | continuation_frames(id, rest, max)
      ]
    end
  end

  defp continuation_frames(id, block, max) when byte_size(block) <= max,
    do: [Frame.encode({:continuation, id, block, true})]

  defp continuation_frames(id, block, max) do
    <<part::binary-size(^max), rest::binary>> = block
    [Frame.encode({:continuation, id, part, false}) | continuation_frames(id, rest, max)]
  end

  # The DATA frames of a part of the body: each one has the largest size
  # that the server permits at most (section 4.2).
  defp data_frames(id, data, size, max, end_stream?) when size <= max,
    do: Frame.encode({:data, id, data, end_stream?, nil})

  defp data_frames(id, data, _size, max, end_stream?),
    do: split_data(id, IO.iodata_to_binary(data), max, end_stream?)

  defp split_data(id, data, max, end_stream?) when byte_size(data) <= max,
    do: [Frame.encode({:data, id, data, end_stream?, nil})]

  defp split_data(id, data, max, end_stream?) do
    <<part::binary-size(^max), rest::binary>> = data
    [Frame.encode({:data, id, part, false, nil}) | split_data(id, rest, max, end_stream?)]
  end

  @doc """
  Sends a piece of the request body from a stream, or its end (`:eof`). A
  piece that is larger than a window is an error: see `get_window_size/2`.
  The data of a tunnel goes the same way, also after the end of the side
  of the server.
  """
  @spec stream_request_body(t(), reference(), iodata() | :eof) ::
          {:ok, t()} | {:error, t(), term()}
  def stream_request_body(%__MODULE__{state: :closed} = conn, _ref, _data),
    do: {:error, conn, error(:closed)}

  def stream_request_body(%__MODULE__{} = conn, ref, data) do
    with %{^ref => id} <- conn.refs,
         %{state: state} = stream when state != :half_closed_local <-
           Map.fetch!(conn.streams, id) do
      send_body(conn, id, stream, data)
    else
      %{state: :half_closed_local} -> {:error, conn, error(:request_is_not_streaming)}
      _refs -> {:error, conn, error(:unknown_request_to_stream)}
    end
  end

  # The end of the side of the client closes a tunnel whose server ended
  # its side.
  defp send_body(conn, id, %{state: :half_closed_remote} = stream, :eof) do
    conn = remove(conn, id, stream.ref)

    case Transport.send(conn.socket, Frame.encode({:data, id, "", true, nil})) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, shut(conn), reason}
    end
  end

  defp send_body(conn, id, stream, :eof) do
    send_data(conn, Frame.encode({:data, id, "", true, nil}), id, %{
      stream
      | state: :half_closed_local
    })
  end

  defp send_body(conn, id, stream, data) do
    size = IO.iodata_length(data)

    cond do
      size == 0 ->
        {:ok, conn}

      size > stream.send_window ->
        {:error, conn, error({:exceeds_window_size, :request, max(stream.send_window, 0)})}

      size > conn.send_window ->
        {:error, conn, error({:exceeds_window_size, :connection, conn.send_window})}

      true ->
        frames = data_frames(id, data, size, conn.settings.max_frame_size, false)
        stream = %{stream | send_window: stream.send_window - size}
        send_data(%{conn | send_window: conn.send_window - size}, frames, id, stream)
    end
  end

  defp send_data(conn, frames, id, stream) do
    case Transport.send(conn.socket, frames) do
      :ok -> {:ok, %{conn | streams: Map.put(conn.streams, id, stream)}}
      {:error, reason} -> {:error, shut(conn), reason}
    end
  end

  @doc """
  Stops a request: the stream gets a RST_STREAM frame with the code CANCEL
  (section 8.1), and no more events of the request come. A request that
  ended already has no effect.
  """
  @spec cancel_request(t(), reference()) :: {:ok, t()} | {:error, t(), term()}
  def cancel_request(%__MODULE__{} = conn, ref) do
    case conn.refs do
      %{^ref => id} -> conn |> remove(id, ref) |> reset(id)
      _ended -> {:ok, conn}
    end
  end

  # A connection that is closed has no stream to reset.
  defp reset(%{state: :closed} = conn, _id), do: {:ok, conn}

  defp reset(conn, id) do
    case Transport.send(conn.socket, Frame.encode({:rst_stream, id, :cancel})) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, shut(conn), reason}
    end
  end

  @doc """
  Gives a part of the window of a request back to the server: a reader
  took `bytes` of the body of its response. The stream gets a
  WINDOW_UPDATE frame at once. This is for a connection with the option
  `flow: :credit`. A request that ended has no effect, and a tunnel whose
  server ended its side has no effect: the server sends no more data.
  """
  @spec credit(t(), reference() | nil, pos_integer()) :: {:ok, t()} | {:error, t(), term()}
  def credit(%__MODULE__{} = conn, ref, bytes) when is_integer(bytes) and bytes > 0 do
    with %{^ref => id} <- conn.refs,
         %{state: state} = stream when state != :half_closed_remote <-
           Map.fetch!(conn.streams, id) do
      stream = %{stream | receive_window: stream.receive_window + bytes}
      send_data(conn, Frame.encode({:window_update, id, bytes}), id, stream)
    else
      # A request that ended, and a tunnel whose server ended its side.
      _ended -> {:ok, conn}
    end
  end

  @doc """
  The smallest credit that a caller gives to `credit/3`: half of the
  window of a stream. A caller collects the bytes that a reader took, and
  gives them at this size or more. Thus a response that is smaller sends
  no WINDOW_UPDATE frame, and the server always has half of the window or
  more when the reader took each byte.

  A smaller step sends more frames, and it did not make a large body
  faster in the measurements. A step that is much larger is not possible:
  the server cannot send, and the caller holds less than its limit and
  thus waits for the network with its time limit. See
  `NoTimeLimitAtReader` in `tla/Http2Credit.tla`.
  """
  @spec credit_step() :: pos_integer()
  def credit_step, do: div(@stream_window, 2)

  @doc """
  Sends a PING frame with 8 bytes (section 6.7). The answer of the server
  is the event `{:pong, ref}` of `stream/2`.
  """
  @spec ping(t(), <<_::64>>) :: {:ok, t(), reference()} | {:error, t(), term()}
  def ping(%__MODULE__{} = conn, <<_::64>> = opaque \\ <<0::64>>) do
    case Transport.send(conn.socket, Frame.encode({:ping, false, opaque})) do
      :ok ->
        ref = make_ref()
        {:ok, %{conn | pings: :queue.in({ref, opaque}, conn.pings)}, ref}

      {:error, reason} ->
        {:error, shut(conn), reason}
    end
  end

  # ---------------------------------------------------------------------------
  # The messages of the socket
  # ---------------------------------------------------------------------------

  @doc """
  Takes a message of the socket. Returns the events of the responses, or
  `:unknown` for a different message.
  """
  @spec stream(t(), term()) ::
          {:ok, t(), [event()]} | {:error, t(), term(), [event()]} | :unknown
  def stream(%__MODULE__{socket: socket, state: :closed} = conn, {tag, socket, _data})
      when tag in [:tcp, :ssl],
      do: {:error, conn, :closed, []}

  def stream(%__MODULE__{socket: socket} = conn, {tag, socket, data}) when tag in [:tcp, :ssl] do
    {conn, events} =
      case conn.buffer do
        "" -> frames(conn, data, [])
        buffer -> join(conn, buffer, data)
      end

    :ok = check_settings_deadline(conn, events)
    finish(conn, :lists.reverse(events))
  catch
    {__MODULE__, conn, reason, events} -> {:error, conn, reason, :lists.reverse(events)}
  end

  # A close with open requests is an error of the socket.
  def stream(%__MODULE__{socket: socket} = conn, {tag, socket})
      when tag in [:tcp_closed, :ssl_closed] do
    if map_size(conn.streams) == 0,
      do: {:ok, shut(conn), []},
      else: {:error, shut(conn), :closed, []}
  end

  def stream(%__MODULE__{socket: socket} = conn, {tag, socket, reason})
      when tag in [:tcp_error, :ssl_error],
      do: {:error, shut(conn), reason, []}

  def stream(%__MODULE__{}, _message), do: :unknown

  # Section 6.5.3: a connection error when the server did not acknowledge
  # the SETTINGS frame of the client in its time limit. The check is after
  # the frames of a message: an acknowledgement in the message removes the
  # limit first.
  defp check_settings_deadline(%{settings_deadline: nil}, _events), do: :ok

  defp check_settings_deadline(conn, events) do
    if System.monotonic_time(:millisecond) < conn.settings_deadline do
      :ok
    else
      text = "the server did not acknowledge the SETTINGS frame in its time limit"
      connection_error(conn, :settings_timeout, text, events)
    end
  end

  # After the frames of a message: the frames of the client go in one
  # write, and the socket gives its next message.
  defp finish(conn, events) do
    with {:ok, conn} <- flush(conn),
         {:ok, conn} <- goaway_error(conn),
         :ok <- arm(conn) do
      {:ok, conn, events}
    else
      {:error, conn, reason} -> {:error, conn, reason, events}
    end
  end

  defp flush(%{out: []} = conn), do: {:ok, conn}

  defp flush(%{out: out} = conn) do
    case Transport.send(conn.socket, :lists.reverse(out)) do
      :ok -> {:ok, %{conn | out: []}}
      {:error, reason} -> {:error, shut(%{conn | out: []}), reason}
    end
  end

  defp goaway_error(%{state: {:goaway, code, debug}} = conn) when code != :no_error,
    do: {:error, conn, error({:server_closed_connection, code, debug})}

  defp goaway_error(conn), do: {:ok, conn}

  defp arm(%{mode: :active} = conn) do
    with {:error, reason} <- Transport.setopts(conn.socket, active: :once),
         do: {:error, shut(conn), reason}
  end

  defp arm(_conn), do: :ok

  # `buffer` has the first bytes of a frame that was not complete, and
  # `data` is the next message of the socket. Only that frame is made from
  # its two parts. The other frames of the message stay parts of the binary
  # of the message: the message is not copied. A body that is large comes in
  # messages that are much larger than a frame, and each message starts in
  # a frame.
  defp join(conn, buffer, data) when byte_size(buffer) < @frame_header do
    need = @frame_header - byte_size(buffer)

    case data do
      <<part::binary-size(^need), rest::binary>> ->
        join(conn, <<buffer::binary, part::binary>>, rest)

      _short ->
        frames(conn, <<buffer::binary, data::binary>>, [])
    end
  end

  defp join(conn, <<length::24, _rest::binary>> = buffer, data)
       when length <= @max_frame_size do
    need = @frame_header + length - byte_size(buffer)

    case data do
      <<part::binary-size(^need), rest::binary>> ->
        {conn, events} = frames(conn, <<buffer::binary, part::binary>>, [])
        frames(conn, rest, events)

      _short ->
        frames(conn, <<buffer::binary, data::binary>>, [])
    end
  end

  # The header is complete, and the frame is too large: the decode gives
  # the connection error from the header.
  defp join(conn, buffer, _data), do: frames(conn, buffer, [])

  defp frames(conn, data, events) do
    case Frame.decode(data, @max_frame_size) do
      {:ok, frame, rest} ->
        {conn, events} = frame(conn, frame, events)
        frames(conn, rest, events)

      # The bytes of a frame that is not complete stay for the next message:
      # this is `""` after the last frame of a message.
      :more ->
        {%{conn | buffer: data}, events}

      {:error, {:stream, id, code, text}, rest} ->
        {conn, events} = frame(conn, {:malformed, id, code, text}, events)
        frames(conn, rest, events)

      # After a header block that is not complete, the type and the stream
      # of a frame give the error: a different error of the same frame
      # does not come first.
      {:error, {:connection, code, text}} ->
        if continuation?(conn.block, data),
          do: connection_error(conn, code, text, events),
          else: block_error(conn, events)
    end
  end

  # Tells if a frame can come now: no header block continues, or the frame
  # is a CONTINUATION frame of the stream of the block.
  defp continuation?(nil, _data), do: true

  defp continuation?(
         {id, _end, _block},
         <<_length::24, type, _flags, _::1, other::31, _::binary>>
       ),
       do: type == @continuation and other == id

  # The usual case: a frame on an open connection, and no header block
  # that continues.
  defp frame(%{block: nil, state: state} = conn, frame, events) when state != :handshaking,
    do: handle(frame, conn, events)

  # Section 3.4: the first frame of the server is a SETTINGS frame. The
  # state changes after the frame: `setting/3` knows the first frame.
  defp frame(%{state: :handshaking} = conn, {:settings, _parameters} = frame, events) do
    {conn, events} = handle(frame, conn, events)
    {%{conn | state: :open}, events}
  end

  # A server that refuses the connection tells why.
  defp frame(%{state: :handshaking} = conn, {:goaway, _last, code, debug}, events) do
    throw({__MODULE__, shut(conn), error({:server_closed_connection, code, debug}), events})
  end

  defp frame(%{state: :handshaking} = conn, _frame, events) do
    connection_error(conn, :protocol_error, "the first frame is not a SETTINGS frame", events)
  end

  # Section 6.10: only CONTINUATION frames of the same stream can come
  # after a header block that is not complete.
  defp frame(%{block: {id, _end, _block}} = conn, {:continuation, id, _f, _e} = frame, events),
    do: handle(frame, conn, events)

  defp frame(conn, _frame, events), do: block_error(conn, events)

  defp block_error(conn, events) do
    text = "a header block continues, and the next frame is not its CONTINUATION frame"
    connection_error(conn, :protocol_error, text, events)
  end

  # ---------------------------------------------------------------------------
  # The frames
  # ---------------------------------------------------------------------------

  # DATA (section 6.1). The payload counts for the window of the
  # connection also when the stream is closed.
  defp handle({:data, id, data, end_stream?, padding}, conn, events) do
    size = Frame.flow_size(data, padding)
    conn = connection_received(conn, size, events)

    case conn.streams do
      %{^id => stream} -> data(conn, id, stream, data, size, end_stream?, events)
      _closed -> {not_idle(conn, id, events), events}
    end
  end

  # HEADERS (section 6.2). The priority has no effect (section 5.3.2).
  defp handle({:headers, id, fragment, end_stream?, end_headers?, _priority, _pad}, conn, events) do
    conn = if is_map_key(conn.streams, id), do: conn, else: not_idle(conn, id, events)

    if end_headers?,
      do: header_block(conn, id, fragment, end_stream?, events),
      else: {%{conn | block: {id, end_stream?, fragment}}, events}
  end

  # CONTINUATION (section 6.10). A block has the limit of the header list
  # of the client: the bytes of a larger block do not stay in memory.
  defp handle({:continuation, id, fragment, end_headers?}, %{block: block} = conn, events)
       when block != nil do
    {^id, end_stream?, acc} = block
    acc = <<acc::binary, fragment::binary>>

    cond do
      byte_size(acc) > @max_header_list_size ->
        text = "a header block is larger than #{@max_header_list_size} bytes"
        connection_error(conn, :protocol_error, text, events)

      end_headers? ->
        header_block(%{conn | block: nil}, id, acc, end_stream?, events)

      true ->
        {%{conn | block: {id, end_stream?, acc}}, events}
    end
  end

  defp handle({:continuation, _id, _fragment, _end_headers?}, conn, events) do
    connection_error(conn, :protocol_error, "a CONTINUATION frame continues no block", events)
  end

  # PRIORITY (section 6.3): the frame has no effect, on each stream.
  defp handle({:priority, _id, _priority}, conn, events), do: {conn, events}

  # RST_STREAM (section 6.4). The client sends no RST_STREAM frame as an
  # answer.
  defp handle({:rst_stream, id, code}, conn, events) do
    case conn.streams do
      %{^id => stream} -> {remove(conn, id, stream.ref), [reset_event(stream, code) | events]}
      _closed -> {not_idle(conn, id, events), events}
    end
  end

  # SETTINGS (section 6.5). The client uses the values in the sequence of
  # the frame (section 6.5.3), and then sends the acknowledgement. The
  # windows of the streams change one time, with the sum of the changes of
  # SETTINGS_INITIAL_WINDOW_SIZE: see `window_setting/5`.
  defp handle({:settings, parameters}, conn, events) do
    base = conn.settings.initial_window_size
    {conn, _largest} = Enum.reduce(parameters, {conn, :unknown}, &setting(&1, &2, base, events))
    conn = move_windows(conn, conn.settings.initial_window_size - base)
    {%{conn | out: [Frame.encode(:settings_ack) | conn.out]}, events}
  end

  # The settings of the client have no value that the acknowledgement
  # changes: the client uses them from the start. The acknowledgement
  # removes its time limit (section 6.5.3).
  defp handle(:settings_ack, %{settings_deadline: nil} = conn, events), do: {conn, events}
  defp handle(:settings_ack, conn, events), do: {%{conn | settings_deadline: nil}, events}

  # PUSH_PROMISE (section 8.4): the client told the server that it does
  # not permit push.
  defp handle({:push_promise, _id, _promised, _fragment, _end_headers?, _pad}, conn, events) do
    text = "a PUSH_PROMISE frame came, and SETTINGS_ENABLE_PUSH is 0"
    connection_error(conn, :protocol_error, text, events)
  end

  # PING (section 6.7).
  defp handle({:ping, false, opaque}, conn, events),
    do: {%{conn | out: [Frame.encode({:ping, true, opaque}) | conn.out]}, events}

  # An acknowledgement answers the oldest PING of the client.
  defp handle({:ping, true, opaque}, conn, events) do
    case :queue.peek(conn.pings) do
      {:value, {ref, ^opaque}} ->
        {%{conn | pings: :queue.drop(conn.pings)}, [{:pong, ref} | events]}

      _other ->
        {conn, events}
    end
  end

  # GOAWAY (section 6.8): the server did not process the streams above the
  # last stream identifier.
  defp handle({:goaway, last_stream, code, debug}, conn, events) do
    conn = if last_stream > 0, do: accepted(conn), else: conn
    error = unprocessed(conn)

    {conn, events} =
      Enum.reduce(conn.streams, {conn, events}, fn
        {id, stream}, {conn, events} when id > last_stream ->
          {remove(conn, id, stream.ref), [{:error, stream.ref, error} | events]}

        _processed, acc ->
          acc
      end)

    {%{conn | state: {:goaway, code, debug}}, events}
  end

  # WINDOW_UPDATE (section 6.9).
  defp handle({:window_update, 0, increment}, conn, events) do
    case conn.send_window + increment do
      window when window > @max_window ->
        text = "the window of the connection is larger than 2^31-1"
        connection_error(conn, :flow_control_error, text, events)

      window ->
        {%{conn | send_window: window}, events}
    end
  end

  defp handle({:window_update, id, increment}, conn, events) do
    case conn.streams do
      %{^id => stream} when stream.send_window + increment > @max_window ->
        text = "the window of the stream is larger than 2^31-1"
        stream_error(conn, id, stream, :flow_control_error, {:flow_control_error, text}, events)

      %{^id => stream} ->
        stream = %{stream | send_window: stream.send_window + increment}
        {%{conn | streams: Map.put(conn.streams, id, stream)}, events}

      _closed ->
        {not_idle(conn, id, events), events}
    end
  end

  # PRIORITY_UPDATE (RFC 9218, section 7.1): only a client sends this
  # frame.
  defp handle({:unknown, @priority_update, _flags, _id, _payload}, conn, events) do
    connection_error(conn, :protocol_error, "the server sent a PRIORITY_UPDATE frame", events)
  end

  # Section 4.1: a frame of a type that the client does not know has no
  # effect.
  defp handle({:unknown, _type, _flags, _id, _payload}, conn, events), do: {conn, events}

  # A frame that the codec refused with a stream error: an open stream
  # ends with the error. A frame for a stream that is not open has no
  # effect.
  defp handle({:malformed, id, code, text}, conn, events) do
    case conn.streams do
      %{^id => stream} -> stream_error(conn, id, stream, code, {code, text}, events)
      _closed -> {conn, events}
    end
  end

  # Section 8.1: a server can stop a request with the code NO_ERROR after
  # its response. A server can send this frame, and no END_STREAM flag
  # before it: nghttp2 does not send its last DATA frame, which is empty,
  # while a window is 0. Thus NO_ERROR after the response head is the end
  # of the response, as in a browser. A body that is shorter than its
  # `content-length` stays an error.
  defp reset_event(%{phase: :body, length: length, received: received, ref: ref}, :no_error)
       when length == nil or length == received,
       do: {:done, ref}

  defp reset_event(%{ref: ref}, code),
    do: {:error, ref, error({:server_closed_request, code})}

  # ---------------------------------------------------------------------------
  # The settings of the server
  # ---------------------------------------------------------------------------

  # Section 4.3.1 of RFC 7541: the encoder tells its new size in the next
  # header block.
  defp setting({:header_table_size, size} = setting, conn, _events),
    do: put_setting(%{conn | encoder: HPACK.resize(conn.encoder, size)}, setting)

  # Section 6.5.2: a server cannot permit push.
  defp setting({:enable_push, true}, conn, events) do
    connection_error(conn, :protocol_error, "the server sent SETTINGS_ENABLE_PUSH of 1", events)
  end

  # RFC 8441, section 3: a server must not send the value 0 after the
  # value 1. The codec refuses each other value than 0 and 1.
  defp setting(
         {:enable_connect_protocol, false},
         %{settings: %{enable_connect_protocol: true}} = conn,
         events
       ) do
    text = "the server sent SETTINGS_ENABLE_CONNECT_PROTOCOL of 0 after the value 1"
    connection_error(conn, :protocol_error, text, events)
  end

  # RFC 9218, section 2.1: the value of the first SETTINGS frame stays. A
  # server must not change it, and the client can ignore a change.
  defp setting({:no_rfc7540_priorities, _value} = setting, conn, _events) do
    if conn.state == :handshaking, do: put_setting(conn, setting), else: conn
  end

  # A setting that the client does not know has a number for its name: it
  # has no effect.
  defp setting({name, _value}, conn, _events) when is_integer(name), do: conn
  defp setting(setting, conn, _events), do: put_setting(conn, setting)

  defp put_setting(conn, {name, value}),
    do: %{conn | settings: Map.put(conn.settings, name, value)}

  # A value of a SETTINGS frame, with the largest window of a stream: see
  # `window_setting/5`.
  defp setting({:initial_window_size, size}, {conn, largest}, base, events),
    do: window_setting(size, conn, largest, base, events)

  defp setting(parameter, {conn, largest}, _base, events),
    do: {setting(parameter, conn, events), largest}

  # Section 6.9.2: each value of SETTINGS_INITIAL_WINDOW_SIZE changes the
  # window of each stream, and a value that makes a window larger than
  # 2^31-1 is an error. After the values before it, the window of a stream
  # is its window at the start of the frame, plus the value, minus `base`:
  # the value at the start of the frame. Thus the client checks each value
  # with the largest window at the start of the frame, and changes the
  # windows one time, at the end of the frame. A frame with many values
  # then costs the values plus the streams, not the values times the
  # streams. `largest` is `:unknown` before the first value of the frame,
  # and `nil` when the connection has no stream.
  defp window_setting(size, conn, :unknown, base, events),
    do: window_setting(size, conn, largest_window(conn.streams), base, events)

  defp window_setting(size, conn, largest, base, events)
       when is_integer(largest) and largest + size - base > @max_window do
    text = "SETTINGS_INITIAL_WINDOW_SIZE makes a window larger than 2^31-1"
    connection_error(conn, :flow_control_error, text, events)
  end

  defp window_setting(size, conn, largest, _base, _events),
    do: {put_setting(conn, {:initial_window_size, size}), largest}

  defp largest_window(streams) do
    Enum.reduce(streams, nil, fn {_id, stream}, largest ->
      if largest == nil, do: stream.send_window, else: max(largest, stream.send_window)
    end)
  end

  defp move_windows(conn, 0), do: conn

  defp move_windows(conn, change) do
    streams =
      Map.new(conn.streams, fn {id, stream} ->
        {id, %{stream | send_window: stream.send_window + change}}
      end)

    %{conn | streams: streams}
  end

  # ---------------------------------------------------------------------------
  # The body of a response
  # ---------------------------------------------------------------------------

  # The bytes of a DATA frame leave the window of the connection. The
  # client gives the window back when it is at half of its size or less.
  defp connection_received(conn, size, events) do
    case conn.receive_window - size do
      # Section 6.9.1: the server does not send more than the window.
      window when window < 0 ->
        text = "the server sent more DATA than the window of the connection"
        connection_error(conn, :flow_control_error, text, events)

      window when window <= div(@connection_window, 2) ->
        update = Frame.encode({:window_update, 0, @connection_window - window})
        %{conn | receive_window: @connection_window, out: [update | conn.out]}

      window ->
        %{conn | receive_window: window}
    end
  end

  # Section 5.1: the server ended its side of the tunnel.
  defp data(conn, id, %{state: :half_closed_remote} = stream, _data, _size, _end?, events) do
    text = "a DATA frame came after the end of the stream"
    stream_error(conn, id, stream, :stream_closed, {:stream_closed, text}, events)
  end

  defp data(conn, id, stream, data, size, end_stream?, events) do
    window = stream.receive_window - size
    received = stream.received + byte_size(data)

    cond do
      # Section 6.9.1: the server does not send more than the window.
      window < 0 ->
        text = "the server sent more DATA than the window of the stream"
        stream_error(conn, id, stream, :flow_control_error, {:flow_control_error, text}, events)

      # Section 8.1: a response starts with a HEADERS frame.
      stream.phase in [:head, :connect] ->
        text = "a DATA frame came before the header section of the response"
        stream_error(conn, id, stream, :protocol_error, {:protocol_error, text}, events)

      # Section 8.1.1: the body is not longer than its `content-length`.
      stream.length != nil and received > stream.length ->
        text = "the body is longer than its content-length"
        stream_error(conn, id, stream, :protocol_error, {:protocol_error, text}, events)

      end_stream? ->
        end_stream(conn, id, %{stream | received: received}, [{:data, stream.ref, data} | events])

      # The window goes back at `credit/3`. The padding has no reader: its
      # bytes go back at once.
      conn.flow == :credit ->
        padding = size - byte_size(data)
        stream = %{stream | receive_window: window + padding, received: received}
        conn = %{conn | streams: Map.put(conn.streams, id, stream)}
        {give_back(conn, id, padding), [{:data, stream.ref, data} | events]}

      window <= div(@stream_window, 2) ->
        update = Frame.encode({:window_update, id, @stream_window - window})
        stream = %{stream | receive_window: @stream_window, received: received}
        conn = %{conn | streams: Map.put(conn.streams, id, stream), out: [update | conn.out]}
        {conn, [{:data, stream.ref, data} | events]}

      true ->
        stream = %{stream | receive_window: window, received: received}

        {%{conn | streams: Map.put(conn.streams, id, stream)},
         [{:data, stream.ref, data} | events]}
    end
  end

  defp give_back(conn, _id, 0), do: conn

  defp give_back(conn, id, bytes),
    do: %{conn | out: [Frame.encode({:window_update, id, bytes}) | conn.out]}

  # RFC 9113, section 8.5: the END_STREAM flag of the server ends its side
  # of a tunnel. The side of the client stays open.
  defp end_stream(conn, id, %{phase: :tunnel, state: :open} = stream, events) do
    stream = %{stream | state: :half_closed_remote}
    {%{conn | streams: Map.put(conn.streams, id, stream)}, [{:done, stream.ref} | events]}
  end

  # The server ended the stream. Section 8.1.1: the body has the size of
  # its `content-length`. When the request body did not end, the client
  # stops it with no error (section 8.1).
  defp end_stream(conn, id, %{length: length, received: received} = stream, events)
       when length == nil or length == received do
    conn = remove(conn, id, stream.ref)

    conn =
      if stream.state == :open,
        do: %{conn | out: [Frame.encode({:rst_stream, id, :no_error}) | conn.out]},
        else: conn

    {conn, [{:done, stream.ref} | events]}
  end

  defp end_stream(conn, id, stream, events) do
    text = "the body has #{stream.received} bytes, less than its content-length"
    stream_error(conn, id, stream, :protocol_error, {:protocol_error, text}, events)
  end

  # ---------------------------------------------------------------------------
  # The header section of a response
  # ---------------------------------------------------------------------------

  # A complete header block goes through the decoder, also for a stream
  # that is closed: the dynamic table must have each block. The decoder
  # stops to keep the fields at the limit of the header list.
  defp header_block(conn, id, block, end_stream?, events) do
    case HPACK.decode(block, conn.decoder, @max_header_list_size) do
      {:ok, result, decoder} ->
        conn = %{conn | decoder: decoder}

        case conn.streams do
          %{^id => stream} -> response(conn, id, stream, result, end_stream?, events)
          _closed -> {conn, events}
        end

      {:error, reason} ->
        text = "a header block cannot be decoded: #{inspect(reason)}"
        connection_error(conn, :compression_error, text, events)
    end
  end

  defp response(conn, id, stream, {:too_large, size}, _end_stream?, events) do
    reason = {:max_header_list_size_exceeded, size, @max_header_list_size}
    stream_error(conn, id, stream, :protocol_error, reason, events)
  end

  # Section 5.1: the server ended its side of the tunnel. Section 8.5: after
  # its response, a tunnel has only DATA frames of the server.
  defp response(conn, id, %{phase: :tunnel} = stream, _fields, _end_stream?, events) do
    {code, text} =
      if stream.state == :half_closed_remote,
        do: {:stream_closed, "a HEADERS frame came after the end of the stream"},
        else: {:protocol_error, "a HEADERS frame came after the response of a tunnel"}

    stream_error(conn, id, stream, code, {code, text}, events)
  end

  # RFC 8441, section 5: a 2xx response opens the tunnel. A different final
  # status closes the stream: the client does not read its body.
  defp response(conn, id, %{phase: :connect} = stream, fields, end_stream?, events) do
    with {:ok, status} <- check_fields(fields, :head),
         {:ok, nil} <- head(stream, status, tl(fields), end_stream?) do
      ref = stream.ref
      conn = accepted(conn)
      events = [{:headers, ref, join_cookies(tl(fields))}, {:status, ref, status} | events]

      cond do
        status < 200 ->
          {conn, events}

        status < 300 and end_stream? ->
          end_stream(conn, id, %{stream | phase: :tunnel}, events)

        status < 300 ->
          {%{conn | streams: Map.put(conn.streams, id, %{stream | phase: :tunnel})}, events}

        end_stream? ->
          end_stream(conn, id, stream, events)

        true ->
          conn = remove(conn, id, ref)

          {%{conn | out: [Frame.encode({:rst_stream, id, :cancel}) | conn.out]},
           [{:done, ref} | events]}
      end
    else
      {:error, reason} -> stream_error(conn, id, stream, :protocol_error, reason, events)
    end
  end

  # Section 8.1: the trailer section ends the stream. It gives no event:
  # the Fetch Standard does not use it.
  defp response(conn, id, %{phase: :body} = stream, fields, end_stream?, events) do
    with {:ok, nil} <- check_fields(fields, :trailers),
         true <- end_stream? or {:error, {:protocol_error, "a trailer section has no END_STREAM"}} do
      end_stream(conn, id, stream, events)
    else
      {:error, reason} -> stream_error(conn, id, stream, :protocol_error, reason, events)
    end
  end

  defp response(conn, id, stream, fields, end_stream?, events) do
    with {:ok, status} <- check_fields(fields, :head),
         {:ok, length} <- head(stream, status, tl(fields), end_stream?) do
      ref = stream.ref
      conn = accepted(conn)
      events = [{:headers, ref, join_cookies(tl(fields))}, {:status, ref, status} | events]

      cond do
        # An interim response: the final response comes later.
        status < 200 ->
          {conn, events}

        end_stream? ->
          end_stream(conn, id, %{stream | length: length}, events)

        true ->
          stream = %{stream | phase: :body, length: length}
          {%{conn | streams: Map.put(conn.streams, id, stream)}, events}
      end
    else
      {:error, reason} -> stream_error(conn, id, stream, :protocol_error, reason, events)
    end
  end

  # A response head, or a GOAWAY frame with a last stream identifier above
  # 0: the server accepted a stream of the connection.
  defp accepted(%{accepted?: true} = conn), do: conn
  defp accepted(conn), do: %{conn | accepted?: true}

  # Sections 8.2 and 8.3: the pseudo-header fields come first, a response
  # has only `:status`, one time, and a trailer section has none. A
  # message with a field that is not valid is malformed. The result is the
  # status, or `nil` for a trailer section.
  defp check_fields(fields, kind), do: check_fields(fields, kind, nil, false, HTTP1.pattern())

  defp check_fields([{<<?:, _rest::binary>> = name, value} | rest], kind, status, regular?, p) do
    cond do
      kind == :trailers ->
        {:error, {:protocol_error, "the trailer section has the pseudo-header field #{name}"}}

      regular? ->
        {:error, {:protocol_error, "the pseudo-header field #{name} is after a regular field"}}

      name != ":status" ->
        {:error, {:protocol_error, "a response has the pseudo-header field #{name}"}}

      status != nil ->
        {:error, {:protocol_error, "a response has two pseudo-header fields :status"}}

      not status?(value) ->
        {:error, {:invalid_status_header, value}}

      true ->
        check_fields(rest, kind, String.to_integer(value), false, p)
    end
  end

  defp check_fields([{name, value} | rest], kind, status, _regular?, pattern) do
    cond do
      not name?(name) ->
        {:error, {:invalid_header_name, name}}

      not value?(value, pattern) ->
        {:error, {:invalid_header_value, name, value}}

      name in @connection_specific ->
        {:error, {:protocol_error, "a response has the connection-specific field #{name}"}}

      true ->
        check_fields(rest, kind, status, true, pattern)
    end
  end

  defp check_fields([], :head, nil, _regular?, _pattern), do: {:error, :missing_status_header}
  defp check_fields([], _kind, status, _regular?, _pattern), do: {:ok, status}

  # RFC 9110, section 15: a status code has 3 digits.
  defp status?(<<a, b, c>>) when a in ?1..?9 and b in ?0..?9 and c in ?0..?9, do: true
  defp status?(_value), do: false

  # Section 8.2.1: a name is a token with no upper-case letter.
  defp name?(name), do: Ascii.token?(name) and Ascii.downcase(name) == name

  # Section 8.2.1: a value has no NUL, CR, or LF, and no whitespace at its
  # start or at its end.
  defp value?("", _pattern), do: true

  defp value?(<<first, _rest::binary>> = value, pattern) do
    first not in [?\s, ?\t] and :binary.last(value) not in [?\s, ?\t] and
      :binary.match(value, pattern) == :nomatch
  end

  # The rules of a response head, and the size that its body must have
  # (section 8.1.1): no body for a response to HEAD, and for the status
  # 204 and 304.
  defp head(_stream, 101, _fields, _end_stream?),
    do: {:error, {:protocol_error, "the status 101 is not permitted in HTTP/2"}}

  defp head(_stream, status, _fields, true) when status < 200,
    do: {:error, {:protocol_error, "an interim response has END_STREAM"}}

  defp head(_stream, status, _fields, false) when status < 200, do: {:ok, nil}

  # RFC 9110, section 9.3.6: the client ignores `content-length` in a 2xx
  # response to CONNECT. The client does not read the body of a different
  # status.
  defp head(%{phase: :connect}, _status, _fields, _end_stream?), do: {:ok, nil}
  defp head(%{head?: true}, _status, _fields, _end_stream?), do: {:ok, 0}
  defp head(_stream, status, _fields, _end_stream?) when status in [204, 304], do: {:ok, 0}

  # A `content-length` of more than 19 digits makes the response malformed
  # (section 8.1.1): no body is so large, and the conversion of a very long
  # number to an integer costs much time.
  defp head(_stream, _status, fields, _end_stream?) do
    case for {"content-length", value} <- fields, do: value do
      [] ->
        {:ok, nil}

      [value | rest] ->
        cond do
          Enum.any?(rest, &(&1 != value)) ->
            {:error, :disagreeing_content_length_headers}

          byte_size(value) > 19 or not Ascii.digits?(value) ->
            {:error, {:invalid_content_length_header, value}}

          true ->
            {:ok, String.to_integer(value)}
        end
    end
  end

  # Section 8.2.3: the `cookie` fields of a message become one field.
  defp join_cookies(fields) do
    case for {"cookie", value} <- fields, do: value do
      [_first, _second | _rest] = cookies ->
        [{"cookie", Enum.join(cookies, "; ")} | Enum.reject(fields, &(elem(&1, 0) == "cookie"))]

      _one_or_none ->
        fields
    end
  end

  # ---------------------------------------------------------------------------
  # The errors
  # ---------------------------------------------------------------------------

  # Section 5.1.1: a frame for a stream that the client did not open is a
  # connection error. The client permits no push, thus each stream of the
  # server (an even identifier) is not open.
  defp not_idle(conn, id, events) do
    if rem(id, 2) == 0 or id >= conn.next_id do
      text = "a frame came for the stream #{id}, which is not open"
      connection_error(conn, :protocol_error, text, events)
    else
      conn
    end
  end

  # Section 5.4.2: the stream closes with a RST_STREAM frame, and its
  # request gets the error.
  defp stream_error(conn, id, stream, code, reason, events) do
    conn = remove(conn, id, stream.ref)
    conn = %{conn | out: [Frame.encode({:rst_stream, id, code}) | conn.out]}
    {conn, [{:error, stream.ref, error(reason)} | events]}
  end

  # Section 5.4.1: the client sends a GOAWAY frame, and closes the
  # connection. The frames that wait go first: the server gets each
  # answer.
  @spec connection_error(t(), atom(), String.t(), [event()]) :: no_return()
  defp connection_error(conn, code, text, events) do
    goaway = Frame.encode({:goaway, 0, code, text})
    _ = Transport.send(conn.socket, :lists.reverse([goaway | conn.out]))
    throw({__MODULE__, shut(%{conn | out: []}), error({code, text}), events})
  end

  defp remove(conn, id, ref),
    do: %{conn | streams: Map.delete(conn.streams, id), refs: Map.delete(conn.refs, ref)}

  defp error(reason), do: Conn.error(:http2, reason)
end
