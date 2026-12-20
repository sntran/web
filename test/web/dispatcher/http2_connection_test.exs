defmodule Web.Dispatcher.HTTP.HTTP2ConnectionTest do
  # The connection of HTTP/2 of the HTTP client. The test process is the
  # server: it gives the bytes of its frames to the connection as messages
  # of the socket, and it reads the frames of the client from the other end
  # of the socket.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Socket.Transport
  alias Web.Test.Cost

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @connection_window 16_777_216
  @stream_window 4_194_304
  @max_header_list_size 262_144

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port}
  end

  # ---------------------------------------------------------------------------
  # The test server
  # ---------------------------------------------------------------------------

  # A connection in the passive mode, and the socket of the server. The
  # server read the preface of the client.
  defp open(context, options \\ []) do
    {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
    {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
    scheme = Keyword.get(options, :scheme, :http)
    options = Keyword.merge([mode: :passive], options)
    {:ok, conn} = HTTP2.initiate(scheme, socket, "localhost", context.port, options)
    assert :gen_tcp.recv(server, 24, 1_000) == {:ok, @preface}

    assert sent(server, 2) == [
             {:settings,
              [
                no_rfc7540_priorities: true,
                enable_push: false,
                initial_window_size: @stream_window,
                max_header_list_size: @max_header_list_size
              ]},
             {:window_update, 0, @connection_window - 65_535}
           ]

    {conn, server}
  end

  # A connection after the SETTINGS frame of the server, and after its
  # acknowledgement of the SETTINGS frame of the client: the connection has
  # no time limit for the acknowledgement, thus a test does not depend on
  # the clock.
  defp ready(context, settings \\ [], options \\ []) do
    {conn, server} = open(context, options)
    assert {:ok, conn, []} = push(conn, [{:settings, settings}, :settings_ack])
    assert sent(server, 1) == [:settings_ack]
    assert conn.settings_deadline == nil
    {conn, server}
  end

  # The frames of the server come to the connection as one message of its
  # socket. A frame is a tuple of the codec, or its bytes.
  defp push(conn, frames), do: HTTP2.stream(conn, {:tcp, conn.socket, wire(frames)})

  defp wire(frames) do
    frames
    |> Enum.map(fn
      bytes when is_binary(bytes) -> bytes
      frame -> Frame.encode(frame)
    end)
    |> IO.iodata_to_binary()
  end

  # The next frames that the client sent.
  defp sent(server, count) do
    for _index <- 1..count//1 do
      {:ok, <<length::24, _rest::binary>> = header} = :gen_tcp.recv(server, 9, 1_000)
      {:ok, payload} = if length == 0, do: {:ok, ""}, else: :gen_tcp.recv(server, length, 1_000)
      {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
      frame
    end
  end

  # The client sent no frame: the next frame that the server reads is the
  # PING of this check.
  defp sent_nothing(conn, server) do
    assert {:ok, conn, _ref} = HTTP2.ping(conn, "the mark")
    assert sent(server, 1) == [{:ping, false, "the mark"}]
    conn
  end

  # The client sent the GOAWAY frame of a connection error, and closed the
  # socket.
  defp sent_goaway(server, code) do
    assert [{:goaway, 0, ^code, text}] = sent(server, 1)
    assert :gen_tcp.recv(server, 0, 1_000) == {:error, :closed}
    text
  end

  # The header blocks of the server go through one encoder, and the header
  # blocks of the client through one decoder, as on a connection.
  defp block(fields) do
    {block, encoder} = HPACK.encode(fields, Process.get(:encoder) || HPACK.encoder())
    Process.put(:encoder, encoder)
    IO.iodata_to_binary(block)
  end

  defp fields(block) do
    decoder = Process.get(:decoder) || HPACK.decoder()
    {:ok, fields, decoder} = HPACK.decode(IO.iodata_to_binary(block), decoder)
    Process.put(:decoder, decoder)
    fields
  end

  # A HEADERS frame of the server with a complete header block.
  defp head(id, fields, end_stream? \\ false),
    do: {:headers, id, block(fields), end_stream?, true, nil, nil}

  # The frames of a header block that is larger than a frame.
  defp head_frames(id, block, end_stream?) do
    [first | rest] = for <<part::binary-size(16_384) <- pad(block)>>, do: part
    last = List.last(rest)
    rest = Enum.drop(rest, -1)

    [{:headers, id, first, end_stream?, false, nil, nil}] ++
      Enum.map(rest, &{:continuation, id, &1, false}) ++
      [{:continuation, id, binary_part(last, 0, tail(block)), true}]
  end

  # The block with zeros up to a multiple of the frame size: the zeros
  # are not a part of the last frame.
  defp pad(block), do: block <> :binary.copy(<<0>>, 16_384 - tail(block))

  defp tail(block), do: rem(byte_size(block), 16_384)

  defp ok(id, fields \\ [], end_stream? \\ false),
    do: head(id, [{":status", "200"} | fields], end_stream?)

  # A request with no body, and its HEADERS frame.
  defp get(conn, server, path \\ "/", headers \\ []) do
    assert {:ok, conn, ref} = HTTP2.request(conn, "GET", path, headers, nil)
    assert [{:headers, id, block, true, true, nil, nil}] = sent(server, 1)
    {conn, ref, id, fields(block)}
  end

  defp connection_error(conn, server, frames, code) do
    assert {:error, conn, {:http2, {^code, text}}, events} = push(conn, frames)
    assert sent_goaway(server, code) == text
    assert conn.state == :closed
    refute HTTP2.open?(conn, :read)
    {conn, events}
  end

  # A stream error: the request gets the error, the stream gets a
  # RST_STREAM frame, and the connection stays open.
  defp stream_error(conn, server, ref, id, frames, code) do
    assert {:ok, conn, events} = push(conn, frames)
    assert {:error, ^ref, {:http2, reason}} = List.last(events)
    assert sent(server, 1) == [{:rst_stream, id, code}]
    assert HTTP2.open_request_count(conn) == 0
    assert HTTP2.open?(conn)
    {conn, reason, Enum.drop(events, -1)}
  end

  # ---------------------------------------------------------------------------
  # The start
  # ---------------------------------------------------------------------------

  # An increment of the window of a stream: small, or near the largest
  # window.
  defp window_increment do
    one_of([integer(0..1_000), integer((0x7FFFFFFF - 66_535)..(0x7FFFFFFF - 65_535))])
  end

  # A value of SETTINGS_INITIAL_WINDOW_SIZE: small, or near the largest
  # window.
  defp initial_window do
    one_of([integer(0..100_000), integer((0x7FFFFFFF - 2_000)..0x7FFFFFFF)])
  end

  # The windows of the streams after the frames, or the error. Each stream
  # has a request with a body from a stream, and the server adds the
  # increment to its window.
  defp settings_outcome(context, increments, frames) do
    {conn, server} = ready(context)

    conn =
      Enum.reduce(Enum.with_index(increments, 1), conn, fn {increment, index}, conn ->
        assert {:ok, conn, _ref} = HTTP2.request(conn, "POST", "/", [], :stream)
        assert {:ok, conn, []} = push(conn, [{:window_update, 2 * index - 1, max(increment, 1)}])
        conn
      end)

    outcome =
      case push(conn, frames) do
        {:ok, conn, []} ->
          windows = Map.new(conn.streams, fn {id, stream} -> {id, stream.send_window} end)
          {:ok, windows, HTTP2.get_server_setting(conn, :initial_window_size)}

        {:error, _conn, reason, []} ->
          {:error, reason}
      end

    :gen_tcp.close(server)
    Transport.close(conn.socket)
    outcome
  end

  # The reductions of the frames on a connection with `count` streams.
  defp settings_cost(context, count, frames) do
    {conn, server} = ready(context)

    conn =
      Enum.reduce(1..count, conn, fn _index, conn ->
        assert {:ok, conn, _ref} = HTTP2.request(conn, "GET", "/", [], nil)
        conn
      end)

    cost = Cost.reductions(fn -> assert {:ok, _conn, []} = push(conn, frames) end)
    :gen_tcp.close(server)
    cost
  end

  describe "the start of a connection (section 3.4)" do
    test "sends the preface, the settings, and the window of the connection", context do
      {conn, _server} = open(context)
      assert conn.state == :handshaking
      assert HTTP2.open?(conn)
      assert HTTP2.open?(conn, :read)
    end

    # See `Web.Dispatcher.HTTP.HTTP1.set_buffer/1`: the send buffer of the
    # system does not count.
    test "makes the buffer of the socket as large as its receive buffer, 256 KiB at most",
         context do
      {conn, _server} = open(context)
      {:ok, sizes} = :inet.getopts(conn.socket, [:recbuf, :buffer])
      assert sizes[:buffer] == min(max(sizes[:recbuf], 65_536), 262_144)
    end

    test "is open after the SETTINGS frame of the server, and acknowledges it", context do
      {conn, server} = open(context)
      assert {:ok, conn, []} = push(conn, [{:settings, [max_concurrent_streams: 7]}])
      assert conn.state == :open
      assert sent(server, 1) == [:settings_ack]
      assert HTTP2.get_server_setting(conn, :max_concurrent_streams) == 7
    end

    test "uses the default settings of the server before its SETTINGS frame", context do
      {conn, server} = open(context)
      assert HTTP2.get_server_setting(conn, :max_concurrent_streams) == 100
      assert HTTP2.get_server_setting(conn, :initial_window_size) == 65_535
      assert HTTP2.get_server_setting(conn, :max_frame_size) == 16_384
      assert HTTP2.get_server_setting(conn, :max_header_list_size) == :infinity
      assert HTTP2.get_server_setting(conn, :header_table_size) == 4_096
      assert HTTP2.get_window_size(conn, :connection) == 65_535

      # A request can go before the settings of the server.
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, events} = push(conn, [{:settings, []}, ok(1, [], true)])
      assert events == [{:status, ref, 200}, {:headers, ref, []}, {:done, ref}]
      assert conn.state == :open
    end

    for {name, frame} <- [
          {"a PING frame", {:ping, false, "12345678"}},
          {"an acknowledgement of SETTINGS", :settings_ack},
          {"a WINDOW_UPDATE frame", {:window_update, 0, 10}},
          {"a frame of a type that the client does not know", {:unknown, 0xFA, 0, 0, "x"}},
          {"a PRIORITY_UPDATE frame", {:unknown, 0x10, 0, 0, <<1::32, "u=1">>}},
          {"a PRIORITY frame of a wrong size", <<0, 0, 4, 2, 0, 0, 0, 0, 1, 0, 0, 0, 0>>}
        ] do
      test "is a connection error when the first frame is #{name}", context do
        {conn, server} = open(context)

        {_conn, []} =
          connection_error(conn, server, [unquote(Macro.escape(frame))], :protocol_error)
      end
    end

    test "gives the error of a server that refuses the connection with GOAWAY", context do
      {conn, server} = open(context)
      frames = [{:goaway, 0, :enhance_your_calm, "too many connections"}]

      assert {:error, conn, {:http2, reason}, []} = push(conn, frames)
      assert reason == {:server_closed_connection, :enhance_your_calm, "too many connections"}
      assert conn.state == :closed
      # The client sends no GOAWAY frame.
      assert :gen_tcp.recv(server, 0, 1_000) == {:error, :closed}
    end

    test "gives the error of a socket that cannot start, and closes the socket", context do
      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
      # The socket cannot send the preface.
      :ok = Transport.shutdown(socket, :write)
      assert :inet.port(socket) == {:ok, elem(:inet.sockname(socket), 1) |> elem(1)}
      assert {:error, :closed} = HTTP2.initiate(:http, socket, "localhost", context.port, [])
      assert :inet.port(socket) == {:error, :einval}
    end

    test "asks the socket for its next message in the active mode", context do
      {conn, server} = open(context, mode: :active)
      socket = conn.socket
      assert :inet.getopts(socket, [:active]) == {:ok, [active: :once]}
      :ok = :gen_tcp.send(server, wire([{:settings, []}]))
      assert_receive {:tcp, ^socket, _data} = message, 1_000
      assert :inet.getopts(socket, [:active]) == {:ok, [active: false]}
      assert {:ok, conn, []} = HTTP2.stream(conn, message)
      assert sent(server, 1) == [:settings_ack]

      # After `stream/2`, the socket gives its next message.
      assert :inet.getopts(socket, [:active]) == {:ok, [active: :once]}
      :ok = :gen_tcp.send(server, wire([{:ping, false, "12345678"}]))
      assert_receive {:tcp, ^socket, _data} = message, 1_000
      assert {:ok, _conn, []} = HTTP2.stream(conn, message)
      assert sent(server, 1) == [{:ping, true, "12345678"}]
    end

    test "does not ask the socket for a message in the passive mode", context do
      {conn, server} = open(context)
      assert :inet.getopts(conn.socket, [:active]) == {:ok, [active: false]}
      :ok = :gen_tcp.send(server, wire([{:settings, []}]))
      assert {:ok, data} = :gen_tcp.recv(conn.socket, 0, 1_000)
      assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp, conn.socket, data})
      assert :inet.getopts(conn.socket, [:active]) == {:ok, [active: false]}
      assert conn.mode == :passive
    end
  end

  # ---------------------------------------------------------------------------
  # The settings of the server
  # ---------------------------------------------------------------------------

  describe "the settings of the server (section 6.5)" do
    test "each SETTINGS frame gets an acknowledgement, and changes the settings", context do
      {conn, server} = ready(context)

      frames = [
        {:settings, [max_concurrent_streams: 3, max_frame_size: 20_000]},
        {:settings, [max_header_list_size: 5_000, enable_connect_protocol: true]},
        {:settings, [enable_push: false]}
      ]

      assert {:ok, conn, []} = push(conn, frames)
      assert sent(server, 3) == [:settings_ack, :settings_ack, :settings_ack]
      assert HTTP2.get_server_setting(conn, :max_concurrent_streams) == 3
      assert HTTP2.get_server_setting(conn, :max_frame_size) == 20_000
      assert HTTP2.get_server_setting(conn, :max_header_list_size) == 5_000
      assert HTTP2.get_server_setting(conn, :enable_connect_protocol) == true
      assert HTTP2.get_server_setting(conn, :enable_push) == false
    end

    test "a setting that the client does not know has no effect", context do
      {conn, server} = ready(context)
      before = conn.settings
      assert {:ok, conn, []} = push(conn, [{:settings, [{0x99, 5}, {0, 1}]}])
      assert sent(server, 1) == [:settings_ack]
      assert conn.settings == before
    end

    test "an acknowledgement of the server removes the time limit, and has no other effect",
         context do
      {conn, server} = open(context)
      assert {:ok, conn, []} = push(conn, [{:settings, []}])
      assert sent(server, 1) == [:settings_ack]
      assert is_integer(conn.settings_deadline)
      assert {:ok, acknowledged, []} = push(conn, [:settings_ack])
      assert acknowledged == %{conn | settings_deadline: nil}

      # A second acknowledgement has no effect.
      assert {:ok, same, []} = push(acknowledged, [:settings_ack, :settings_ack])
      assert same == acknowledged
      sent_nothing(same, server)
    end

    test "SETTINGS_ENABLE_PUSH of 1 is a connection error", context do
      {conn, server} = ready(context)
      frame = <<0, 0, 6, 4, 0, 0, 0, 0, 0, 2::16, 1::32>>
      connection_error(conn, server, [frame], :protocol_error)
    end

    test "a value that is not permitted is a connection error", context do
      {conn, server} = ready(context)
      frame = <<0, 0, 6, 4, 0, 0, 0, 0, 0, 4::16, 0x80000000::32>>
      connection_error(conn, server, [frame], :flow_control_error)
    end

    test "the client does not open more streams than SETTINGS_MAX_CONCURRENT_STREAMS", context do
      {conn, server} = ready(context, max_concurrent_streams: 2)
      {conn, _ref, 1, _fields} = get(conn, server)
      {conn, ref, 3, _fields} = get(conn, server)
      assert HTTP2.open_request_count(conn) == 2

      assert {:error, ^conn, {:http2, :too_many_concurrent_requests}} =
               HTTP2.request(conn, "GET", "/", [], nil)

      conn = sent_nothing(conn, server)

      # A stream that ends makes room for a request.
      assert {:ok, conn, [_status, _headers, {:done, ^ref}]} = push(conn, [ok(3, [], true)])
      assert HTTP2.open_request_count(conn) == 1
      {_conn, _ref, 5, _fields} = get(conn, server)
    end

    test "a request with a header list above SETTINGS_MAX_HEADER_LIST_SIZE is an error",
         context do
      {conn, server} = ready(context, max_header_list_size: 300)
      # The size of a field is the size of its name and its value plus
      # 32: `:method`, `:scheme`, `:authority`, `:path`, and `user-agent`.
      agent = byte_size(HTTP.user_agent())
      authority = byte_size("localhost:#{context.port}")
      used = 42 + 43 + (42 + authority) + 38 + (42 + agent)
      # The field `x` uses the rest of the 300 bytes.
      room = 300 - used - 33

      {conn, _ref, 1, _fields} = get(conn, server, "/", [{"x", String.duplicate("v", room)}])

      assert {:error, ^conn, {:http2, {:max_header_list_size_exceeded, 301, 300}}} =
               HTTP2.request(conn, "GET", "/", [{"x", String.duplicate("v", room + 1)}], nil)

      sent_nothing(conn, server)
    end

    test "SETTINGS_HEADER_TABLE_SIZE goes to the encoder of the header blocks", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server, "/", [{"x-one", "1"}])
      assert HPACK.size(conn.encoder) > 0

      assert {:ok, conn, []} = push(conn, [{:settings, [header_table_size: 0]}])
      assert sent(server, 1) == [:settings_ack]
      assert HPACK.size(conn.encoder) == 0

      # The next header block starts with the dynamic table size update
      # (RFC 7541, section 4.2), and the decoder of the server follows it.
      assert {:ok, conn, _ref} = HTTP2.request(conn, "GET", "/", [{"x-one", "1"}], nil)

      assert [{:headers, 3, <<0x20, _rest::binary>> = block, true, true, nil, nil}] =
               sent(server, 1)

      assert {"x-one", "1"} in fields(block)
      assert HPACK.size(conn.encoder) == 0
      assert HPACK.size(Process.get(:decoder)) == 0
    end

    test "SETTINGS_MAX_FRAME_SIZE is the largest frame that the client sends", context do
      {conn, server} = ready(context, max_frame_size: 20_000, initial_window_size: 100_000)
      body = :binary.copy("b", 50_000)
      assert {:ok, _conn, _ref} = HTTP2.request(conn, "POST", "/", [], body)

      assert [
               {:headers, 1, _block, false, true, nil, nil},
               {:data, 1, first, false, nil},
               {:data, 1, second, false, nil},
               {:data, 1, third, true, nil}
             ] = sent(server, 4)

      assert {byte_size(first), byte_size(second), byte_size(third)} == {20_000, 20_000, 10_000}
      assert first <> second <> third == body
    end
  end

  # ---------------------------------------------------------------------------
  # The acknowledgement of SETTINGS
  # ---------------------------------------------------------------------------

  describe "the acknowledgement of SETTINGS (section 6.5.3)" do
    # A connection whose time limit for the acknowledgement is `timeout`.
    # With 0, each message of the server comes after the limit.
    defp open_with_limit(context, timeout),
      do: open(context, transport_opts: [timeout: timeout])

    defp now, do: System.monotonic_time(:millisecond)

    test "a message with no acknowledgement after the time limit is a connection error",
         context do
      {conn, server} = open_with_limit(context, 0)
      assert {:error, conn, {:http2, reason}, []} = push(conn, [{:settings, []}])

      assert reason ==
               {:settings_timeout,
                "the server did not acknowledge the SETTINGS frame in its time limit"}

      # The answers that waited go before the GOAWAY frame, then the
      # socket closes.
      assert [:settings_ack, {:goaway, 0, :settings_timeout, text}] = sent(server, 2)
      assert text == elem(reason, 1)
      assert :gen_tcp.recv(server, 0, 1_000) == {:error, :closed}
      assert conn.state == :closed
      assert conn.out == []
      refute HTTP2.open?(conn, :read)
    end

    test "the error keeps the events of the frames of the message", context do
      {conn, server} = open_with_limit(context, 0)
      {conn, ref, 1, _fields} = get(conn, server)
      {conn, _other, 3, _fields} = get(conn, server)
      frames = [{:settings, []}, ok(1), {:data, 1, "body", true, nil}]

      assert {:error, conn, {:http2, {:settings_timeout, _text}}, events} = push(conn, frames)

      assert events == [
               {:status, ref, 200},
               {:headers, ref, []},
               {:data, ref, "body"},
               {:done, ref}
             ]

      assert [:settings_ack, {:goaway, 0, :settings_timeout, _text}] = sent(server, 2)
      assert conn.state == :closed
    end

    test "an acknowledgement in the message comes before the check of the limit", context do
      for frames <- [
            [{:settings, []}, :settings_ack],
            [{:settings, []}, {:ping, false, "12345678"}, :settings_ack],
            [{:settings, []}, :settings_ack, {:ping, false, "12345678"}]
          ] do
        {conn, server} = open_with_limit(context, 0)
        assert {:ok, conn, []} = push(conn, frames)
        assert conn.settings_deadline == nil
        assert conn.state == :open
        answers = Enum.count(frames, &(&1 != :settings_ack))
        assert [:settings_ack | _pings] = sent(server, answers)

        # A subsequent message comes after the limit: it is not an error.
        {conn, ref, 1, _fields} = get(conn, server)
        assert {:ok, conn, events} = push(conn, [ok(1, [], true)])
        assert List.last(events) == {:done, ref}
        sent_nothing(conn, server)
      end
    end

    test "an acknowledgement in a subsequent message, before the limit, removes the limit",
         context do
      {conn, server} = open_with_limit(context, 3_600_000)
      assert {:ok, conn, []} = push(conn, [{:settings, []}])
      assert sent(server, 1) == [:settings_ack]
      assert {:ok, conn, []} = push(conn, [{:ping, false, "12345678"}])
      assert sent(server, 1) == [{:ping, true, "12345678"}]
      assert is_integer(conn.settings_deadline)

      assert {:ok, conn, []} = push(conn, [:settings_ack])
      assert conn.settings_deadline == nil
      assert HTTP2.open?(conn)
      sent_nothing(conn, server)
    end

    test "the limit is the time of the SETTINGS frame plus the connect time limit", context do
      # The option `:timeout` of `:transport_opts`.
      before = now()
      {conn, _server} = open_with_limit(context, 5_000)
      assert conn.settings_deadline in (before + 5_000)..(now() + 5_000)

      # With no option: the setting `connect_timeout`.
      timeout = Web.Application.connect_timeout()
      assert is_integer(timeout)
      before = now()
      {conn, _server} = open(context)
      assert conn.settings_deadline in (before + timeout)..(now() + timeout)
    end

    test "a message at the time of the limit is an error, and a message before it is not",
         context do
      {conn, server} = open_with_limit(context, 3_600_000)
      assert {:ok, conn, []} = push(conn, [{:settings, []}])
      assert sent(server, 1) == [:settings_ack]

      # The clock is 1 ms before the limit at most: the limit is in the
      # future for a time that is longer than the test.
      future = %{conn | settings_deadline: now() + 3_600_000}
      assert {:ok, _conn, []} = push(future, [{:ping, false, "12345678"}])
      assert sent(server, 1) == [{:ping, true, "12345678"}]

      # The clock is at the limit, or after it.
      late = %{conn | settings_deadline: now()}
      {_conn, []} = connection_error(late, server, [{:window_update, 0, 1}], :settings_timeout)
    end

    test "a message in the millisecond of the limit is an error", context do
      # The clock of the check is the time of the limit when the clock
      # after the message is that time. This is so in most attempts: one
      # such attempt is sufficient.
      exact? =
        Enum.any?(1..1_000, fn _attempt ->
          {conn, server} = open_with_limit(context, 3_600_000)
          conn = %{conn | settings_deadline: now()}
          result = push(conn, [{:settings, []}])
          assert {:error, conn, {:http2, {:settings_timeout, _text}}, []} = result
          assert [:settings_ack, {:goaway, 0, :settings_timeout, _text}] = sent(server, 2)
          now() == conn.settings_deadline
        end)

      assert exact?
    end

    test "the limit `:infinity` gives no time limit", context do
      {conn, server} = open_with_limit(context, :infinity)
      assert conn.settings_deadline == nil
      assert {:ok, conn, []} = push(conn, [{:settings, []}])
      assert sent(server, 1) == [:settings_ack]
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, events} = push(conn, [ok(1, [], true)])
      assert List.last(events) == {:done, ref}
      assert conn.settings_deadline == nil
      assert HTTP2.open?(conn)
    end

    test "each message after the limit is examined, also one with a part of a frame", context do
      {conn, server} = open_with_limit(context, 3_600_000)
      assert {:ok, conn, []} = push(conn, [{:settings, []}])
      assert sent(server, 1) == [:settings_ack]
      <<part::binary-size(5), _rest::binary>> = wire([{:ping, false, "12345678"}])
      late = %{conn | settings_deadline: now()}
      {_conn, []} = connection_error(late, server, [part], :settings_timeout)
    end

    test "the limit continues after a GOAWAY frame of the server", context do
      {conn, server} = open_with_limit(context, 3_600_000)
      {conn, _ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, []} = push(conn, [{:settings, []}, {:goaway, 1, :no_error, ""}])
      assert sent(server, 1) == [:settings_ack]
      late = %{conn | settings_deadline: now()}
      {_conn, [_status, _headers]} = connection_error(late, server, [ok(1)], :settings_timeout)
    end

    test "a different connection error of the message comes first", context do
      {conn, server} = open_with_limit(context, 0)
      frames = [{:settings, []}, {:data, 1, "x", false, nil}]
      assert {:error, conn, {:http2, {:protocol_error, _text}}, []} = push(conn, frames)
      assert [:settings_ack, {:goaway, 0, :protocol_error, _text}] = sent(server, 2)
      assert conn.state == :closed
    end
  end

  # ---------------------------------------------------------------------------
  # A request
  # ---------------------------------------------------------------------------

  describe "the header section of a request (section 8.3.1)" do
    test "has the pseudo-header fields first, and the names in lower case", context do
      {conn, server} = ready(context)
      headers = [{"Accept", "text/html"}, {"X-Custom", "Value"}, {"user-agent", "test"}]
      {_conn, _ref, 1, fields} = get(conn, server, "/path?query=1", headers)

      assert fields == [
               {":method", "GET"},
               {":scheme", "http"},
               {":authority", "localhost:#{context.port}"},
               {":path", "/path?query=1"},
               {"accept", "text/html"},
               {"x-custom", "Value"},
               {"user-agent", "test"}
             ]
    end

    test "has the default user agent when the caller gives none", context do
      {conn, server} = ready(context)
      {_conn, _ref, 1, fields} = get(conn, server)

      assert List.keyfind(fields, "user-agent", 0) ==
               {"user-agent", HTTP.user_agent()}
    end

    test "has the scheme and the authority of the connection", context do
      {conn, server} = open(context, scheme: :https)
      {_conn, _ref, 1, fields} = get(conn, server)
      assert {":scheme", "https"} in fields
      assert {":authority", "localhost:#{context.port}"} in fields

      # The default port of the scheme is not in the authority, and an
      # IPv6 address has its brackets.
      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
      {:ok, _server} = :gen_tcp.accept(context.listener, 1_000)
      {:ok, conn} = HTTP2.initiate(:https, socket, "example.com", 443, mode: :passive)
      assert conn.authority == "example.com"
      {:ok, conn} = HTTP2.initiate(:http, socket, "::1", 8080, mode: :passive)
      assert conn.authority == "[::1]:8080"
    end

    test "uses the header `host` of the caller for `:authority`, and does not send it", context do
      {conn, server} = ready(context)
      headers = [{"Host", "other.example"}, {"x-a", "1"}, {"host", "second.example"}]
      {_conn, _ref, 1, fields} = get(conn, server, "/", headers)
      assert {":authority", "other.example"} in fields
      refute List.keymember?(fields, "host", 0)
      assert {"x-a", "1"} in fields
    end

    test "does not send the connection-specific fields (section 8.2.2)", context do
      {conn, server} = ready(context)

      headers = [
        {"Connection", "keep-alive"},
        {"keep-alive", "timeout=5"},
        {"proxy-connection", "keep-alive"},
        {"transfer-encoding", "chunked"},
        {"upgrade", "websocket"},
        {"te", "gzip"},
        {"x-stays", "yes"}
      ]

      {conn, _ref, 1, fields} = get(conn, server, "/", headers)
      names = for {name, _value} <- fields, do: name
      assert names == ~w(:method :scheme :authority :path user-agent x-stays)

      # `te` can go with the value `trailers` only.
      {_conn, _ref, 3, fields} = get(conn, server, "/", [{"TE", "Trailers"}])
      assert {"te", "Trailers"} in fields
    end

    test "refuses a method, a target, a name, or a value that is not valid", context do
      {conn, server} = ready(context)

      for {method, target, headers, reason} <- [
            {"GE T", "/", [], {:invalid_request_method, "GE T"}},
            {"", "/", [], {:invalid_request_method, ""}},
            {"GET", "", [], {:invalid_request_target, ""}},
            {"GET", "/a b", [], {:invalid_request_target, "/a b"}},
            {"GET", "/\r\n", [], {:invalid_request_target, "/\r\n"}},
            {"GET", "/é", [], {:invalid_request_target, "/é"}},
            {"GET", "/", [{"a b", "1"}], {:invalid_header_name, "a b"}},
            {"GET", "/", [{"", "1"}], {:invalid_header_name, ""}},
            {"GET", "/", [{":path", "/x"}], {:invalid_header_name, ":path"}},
            {"GET", "/", [{"X-A", "1\r\nx-b: 2"}], {:invalid_header_value, "x-a", "1\r\nx-b: 2"}},
            {"GET", "/", [{"x-a", "1\n"}], {:invalid_header_value, "x-a", "1\n"}},
            {"GET", "/", [{"x-a", <<0>>}], {:invalid_header_value, "x-a", <<0>>}}
          ] do
        assert HTTP2.request(conn, method, target, headers, nil) ==
                 {:error, conn, {:http2, reason}}
      end

      conn = sent_nothing(conn, server)
      # The connection did not use a stream identifier.
      {_conn, _ref, 1, _fields} = get(conn, server)
    end

    test "sends a header block that is larger than a frame in CONTINUATION frames", context do
      {conn, server} = ready(context)
      value = String.duplicate("v", 40_000)
      assert {:ok, _conn, _ref} = HTTP2.request(conn, "GET", "/", [{"x-large", value}], nil)

      assert [
               {:headers, 1, first, true, false, nil, nil},
               {:continuation, 1, second, false},
               {:continuation, 1, third, true}
             ] = sent(server, 3)

      assert {byte_size(first), byte_size(second)} == {16_384, 16_384}
      assert byte_size(third) in 1..16_384
      assert {"x-large", value} in fields(first <> second <> third)
    end

    test "sends a header block of exactly two frames", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      # After the first request, the block of a request is: 5 indexes of
      # 1 byte, and the literal `x`, with 3 bytes for its name and 4 bytes
      # for the length of its value.
      value = String.duplicate("v", 2 * 16_384 - 5 - 3 - 4)
      assert {:ok, _conn, _ref} = HTTP2.request(conn, "GET", "/", [{"x", value}], nil)

      assert [{:headers, 3, first, true, false, nil, nil}, {:continuation, 3, second, true}] =
               sent(server, 2)

      assert {byte_size(first), byte_size(second)} == {16_384, 16_384}
    end
  end

  describe "the body of a request" do
    test "of iodata goes with the request, and the last frame ends the stream", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], ["he", ["llo"]])

      assert [{:headers, 1, block, false, true, nil, nil}, {:data, 1, "hello", true, nil}] =
               sent(server, 2)

      assert {"content-length", "5"} in fields(block)
      assert HTTP2.get_window_size(conn, :connection) == 65_535 - 5
      assert HTTP2.get_window_size(conn, {:request, ref}) == 65_535 - 5

      assert {:error, ^conn, {:http2, :request_is_not_streaming}} =
               HTTP2.stream_request_body(conn, ref, "more")
    end

    test "that is empty ends the stream with the header section", context do
      {conn, server} = ready(context)
      assert {:ok, conn, _ref} = HTTP2.request(conn, "POST", "/", [], "")
      assert [{:headers, 1, block, true, true, nil, nil}] = sent(server, 1)
      assert {"content-length", "0"} in fields(block)
      sent_nothing(conn, server)
    end

    test "keeps the `content-length` of the caller", context do
      {conn, server} = ready(context)
      headers = [{"Content-Length", "5"}]
      assert {:ok, _conn, _ref} = HTTP2.request(conn, "POST", "/", headers, "hello")
      assert [{:headers, 1, block, false, true, nil, nil}, _data] = sent(server, 2)
      assert for({"content-length", value} <- fields(block), do: value) == ["5"]
    end

    test "has no `content-length` for a request with no body or with a stream", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, fields} = get(conn, server)
      refute List.keymember?(fields, "content-length", 0)

      assert {:ok, _conn, _ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      assert [{:headers, 3, block, false, true, nil, nil}] = sent(server, 1)
      refute List.keymember?(fields(block), "content-length", 0)
    end

    test "of a known length that goes in pieces has its `content-length`", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], {:stream, 70_000})

      # The header section does not end the stream, and has no data.
      assert [{:headers, 1, block, false, true, nil, nil}] = sent(server, 1)
      assert for({"content-length", value} <- fields(block), do: value) == ["70000"]
      assert HTTP2.get_window_size(conn, :connection) == 65_535
      assert HTTP2.get_window_size(conn, {:request, ref}) == 65_535

      # The pieces go as the pieces of a body from a stream.
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :binary.copy("a", 16_384))
      assert [{:data, 1, piece, false, nil}] = sent(server, 1)
      assert byte_size(piece) == 16_384
      assert HTTP2.get_window_size(conn, {:request, ref}) == 65_535 - 16_384

      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      assert sent(server, 1) == [{:data, 1, "", true, nil}]
      sent_nothing(conn, server)
    end

    test "of a known length in pieces keeps the `content-length` of the caller", context do
      {conn, server} = ready(context)

      for {name, id} <- [{"Content-Length", 1}, {"content-length", 3}], reduce: conn do
        conn ->
          headers = [{"x-a", "1"}, {name, "5"}]
          assert {:ok, conn, _ref} = HTTP2.request(conn, "POST", "/", headers, {:stream, 70_000})
          assert [{:headers, ^id, block, false, true, nil, nil}] = sent(server, 1)
          assert for({"content-length", value} <- fields(block), do: value) == ["5"]
          assert {"x-a", "1"} in fields(block)
          conn
      end
    end

    test "of a known length in pieces has the other fields of the caller", context do
      {conn, server} = ready(context)
      headers = [{"X-A", "1"}, {"Host", "other.example"}]
      assert {:ok, _conn, _ref} = HTTP2.request(conn, "POST", "/p", headers, {:stream, 0})
      assert [{:headers, 1, block, false, true, nil, nil}] = sent(server, 1)
      fields = fields(block)

      assert Enum.take(fields, 4) == [
               {":method", "POST"},
               {":scheme", "http"},
               {":authority", "other.example"},
               {":path", "/p"}
             ]

      assert {"x-a", "1"} in fields
      assert {"content-length", "0"} in fields
      assert Enum.count(fields, &match?({"user-agent", _value}, &1)) == 1
    end

    test "of a known length in pieces has the checks of each request", context do
      {conn, server} = ready(context, max_header_list_size: 150)
      body = {:stream, 70_000}

      assert {:error, ^conn, {:http2, {:invalid_header_name, "a b"}}} =
               HTTP2.request(conn, "POST", "/", [{"a b", "1"}], body)

      assert {:error, ^conn, {:http2, {:invalid_request_method, "P T"}}} =
               HTTP2.request(conn, "P T", "/", [], body)

      # The field `content-length` is in the size of the header list.
      assert {:error, ^conn, {:http2, {:max_header_list_size_exceeded, size, 150}}} =
               HTTP2.request(conn, "POST", "/", [{"user-agent", "a"}], body)

      assert {:error, ^conn, {:http2, {:max_header_list_size_exceeded, less, 150}}} =
               HTTP2.request(conn, "POST", "/", [{"user-agent", "a"}], :stream)

      assert size - less == byte_size("content-length") + byte_size("70000") + 32
      conn = sent_nothing(conn, server)

      {:ok, conn} = HTTP2.close(conn)
      assert HTTP2.request(conn, "POST", "/", [], body) == {:error, conn, {:http2, :closed}}
    end

    # `Exchange.body_argument/2` makes the body argument of a request from
    # a body in memory.
    test "in memory goes as one block in the window, and with its length above it", context do
      {conn, server} = ready(context)
      window = :binary.copy("w", 65_535)

      # A body of the size of the window goes with the request.
      assert Exchange.body_argument(conn, {:data, [window]}) == {[window], "", :sent}
      assert Exchange.body_argument(conn, {:data, ""}) == {"", "", :sent}

      # One byte more: the body goes in pieces, and the argument has the
      # length.
      assert Exchange.body_argument(conn, {:data, [window, "x"]}) ==
               {{:stream, 65_536}, window <> "x", :ready}

      # A request with no body, and a body from a stream.
      assert Exchange.body_argument(conn, nil) == {nil, "", :sent}
      assert Exchange.body_argument(conn, :stream) == {:stream, "", :waiting}
      assert Exchange.body_argument(conn, {:stream, ["a"]}) == {:stream, "", :waiting}

      # The window of the connection is the limit when it is smaller than
      # the window of a new stream.
      assert {:ok, conn, _ref} = HTTP2.request(conn, "POST", "/", [], :binary.copy("a", 65_000))
      assert [{:headers, 1, block, false, true, nil, nil} | data] = sent(server, 5)
      assert {"content-length", "65000"} in fields(block)
      assert length(data) == 4
      assert HTTP2.get_window_size(conn, :connection) == 535

      small = :binary.copy("b", 535)
      assert Exchange.body_argument(conn, {:data, small}) == {small, "", :sent}

      assert {{:stream, 536} = argument, pending, :ready} =
               Exchange.body_argument(conn, {:data, [small, "b"]})

      assert pending == small <> "b"

      # The request with that argument has the length of the body.
      assert {:ok, conn, _ref} = HTTP2.request(conn, "POST", "/", [], argument)
      assert [{:headers, 3, block, false, true, nil, nil}] = sent(server, 1)
      assert for({"content-length", value} <- fields(block), do: value) == ["536"]
      sent_nothing(conn, server)
    end

    test "of iodata that is larger than a window is an error", context do
      {conn, server} = ready(context, initial_window_size: 10)

      assert {:error, ^conn, {:http2, {:exceeds_window_size, :request, 10}}} =
               HTTP2.request(conn, "POST", "/", [], "12345678901")

      conn = sent_nothing(conn, server)
      assert {:ok, conn, []} = push(conn, [{:settings, [initial_window_size: 100_000]}])
      assert sent(server, 1) == [:settings_ack]

      assert {:error, ^conn, {:http2, {:exceeds_window_size, :connection, 65_535}}} =
               HTTP2.request(conn, "POST", "/", [], :binary.copy("b", 65_536))

      conn = sent_nothing(conn, server)
      # A body of the size of the window goes.
      assert {:ok, conn, _ref} = HTTP2.request(conn, "POST", "/", [], :binary.copy("b", 65_535))
      assert HTTP2.get_window_size(conn, :connection) == 0
    end

    test "of iodata of the size of the window of the stream goes", context do
      {conn, server} = ready(context, initial_window_size: 10)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], "1234567890")

      assert [{:headers, 1, _block, false, true, nil, nil}, {:data, 1, "1234567890", true, nil}] =
               sent(server, 2)

      assert HTTP2.get_window_size(conn, {:request, ref}) == 0
      assert HTTP2.get_window_size(conn, :connection) == 65_525
    end

    test "from a stream goes in pieces, and `:eof` ends the stream", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      assert [{:headers, 1, _block, false, true, nil, nil}] = sent(server, 1)

      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, ["one", "two"])
      assert sent(server, 1) == [{:data, 1, "onetwo", false, nil}]
      assert HTTP2.get_window_size(conn, :connection) == 65_535 - 6
      assert HTTP2.get_window_size(conn, {:request, ref}) == 65_535 - 6

      # An empty piece sends no frame.
      assert HTTP2.stream_request_body(conn, ref, "") == {:ok, conn}
      assert HTTP2.stream_request_body(conn, ref, []) == {:ok, conn}

      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      assert sent(server, 1) == [{:data, 1, "", true, nil}]

      assert {:error, ^conn, {:http2, :request_is_not_streaming}} =
               HTTP2.stream_request_body(conn, ref, "late")

      assert {:error, ^conn, {:http2, :request_is_not_streaming}} =
               HTTP2.stream_request_body(conn, ref, :eof)

      assert {:error, ^conn, {:http2, :unknown_request_to_stream}} =
               HTTP2.stream_request_body(conn, make_ref(), "x")

      sent_nothing(conn, server)
    end

    test "from a stream has frames of the largest size of the server at most", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      [_headers] = sent(server, 1)
      piece = :binary.copy("p", 40_000)
      assert {:ok, _conn} = HTTP2.stream_request_body(conn, ref, [piece])

      assert [{:data, 1, a, false, nil}, {:data, 1, b, false, nil}, {:data, 1, c, false, nil}] =
               sent(server, 3)

      assert {byte_size(a), byte_size(b), byte_size(c)} == {16_384, 16_384, 7_232}
      assert a <> b <> c == piece
    end

    test "from a stream does not go above a window", context do
      {conn, server} = ready(context, initial_window_size: 10)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      [_headers] = sent(server, 1)

      assert {:error, ^conn, {:http2, {:exceeds_window_size, :request, 10}}} =
               HTTP2.stream_request_body(conn, ref, "12345678901")

      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, "1234567890")
      assert HTTP2.get_window_size(conn, {:request, ref}) == 0

      assert {:error, ^conn, {:http2, {:exceeds_window_size, :request, 0}}} =
               HTTP2.stream_request_body(conn, ref, "1")

      # The window of the connection is the limit when the window of the
      # stream is larger.
      assert {:ok, conn, []} = push(conn, [{:window_update, 1, 100_000}])

      assert {:error, ^conn, {:http2, {:exceeds_window_size, :connection, 65_525}}} =
               HTTP2.stream_request_body(conn, ref, :binary.copy("b", 65_526))

      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :binary.copy("b", 65_525))
      assert HTTP2.get_window_size(conn, :connection) == 0
      assert HTTP2.get_window_size(conn, {:request, ref}) == 100_000 - 65_525
    end

    test "the window of a request that ended is 0", context do
      {conn, _server} = ready(context)
      assert HTTP2.get_window_size(conn, {:request, make_ref()}) == 0
    end
  end

  describe "a request on a connection that cannot take it" do
    test "is an error after the close of the connection", context do
      {conn, _server} = ready(context)
      {:ok, conn} = HTTP2.close(conn)
      assert HTTP2.request(conn, "GET", "/", [], nil) == {:error, conn, {:http2, :closed}}
      assert HTTP2.stream_request_body(conn, make_ref(), "x") == {:error, conn, {:http2, :closed}}
    end

    test "is an error after a GOAWAY frame of the server", context do
      {conn, _server} = ready(context)
      assert {:ok, conn, []} = push(conn, [{:goaway, 0, :no_error, ""}])

      assert HTTP2.request(conn, "GET", "/", [], nil) ==
               {:error, conn, {:http2, :closed_for_writing}}
    end

    test "is an error when each stream identifier is used (section 5.1.1)", context do
      {conn, server} = ready(context)
      conn = %{conn | next_id: 0x7FFFFFFF}
      assert HTTP2.open?(conn)
      {conn, _ref, 0x7FFFFFFF, _fields} = get(conn, server)
      refute HTTP2.open?(conn)
      assert HTTP2.open?(conn, :read)

      assert HTTP2.request(conn, "GET", "/", [], nil) ==
               {:error, conn, {:http2, :closed_for_writing}}
    end

    test "closes the connection when the socket cannot send", context do
      {conn, _server} = ready(context)
      :ok = :gen_tcp.close(conn.socket)
      assert {:error, closed, :closed} = HTTP2.request(conn, "GET", "/", [], nil)
      assert closed.state == :closed
      assert HTTP2.open_request_count(closed) == 0
    end

    test "closes the connection when the socket cannot send a piece of the body", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      [_headers] = sent(server, 1)
      :ok = :gen_tcp.close(conn.socket)
      assert {:error, closed, :closed} = HTTP2.stream_request_body(conn, ref, "piece")
      assert closed.state == :closed
      assert {:error, closed, :closed} = HTTP2.stream_request_body(conn, ref, :eof)
      assert closed.state == :closed
    end
  end

  # ---------------------------------------------------------------------------
  # A response
  # ---------------------------------------------------------------------------

  describe "a response (section 8.1)" do
    test "gives its status, its header fields, its data, and its end", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      frames = [
        ok(1, [{"content-type", "text/plain"}, {"x-a", "1"}]),
        {:data, 1, "hello ", false, nil},
        {:data, 1, "world", true, nil}
      ]

      assert {:ok, conn, events} = push(conn, frames)

      assert events == [
               {:status, ref, 200},
               {:headers, ref, [{"content-type", "text/plain"}, {"x-a", "1"}]},
               {:data, ref, "hello "},
               {:data, ref, "world"},
               {:done, ref}
             ]

      assert HTTP2.open_request_count(conn) == 0
      assert conn.refs == %{}
      sent_nothing(conn, server)
    end

    test "can end with its header section", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, events} = push(conn, [head(1, [{":status", "404"}, {"x-a", "1"}], true)])
      assert events == [{:status, ref, 404}, {:headers, ref, [{"x-a", "1"}]}, {:done, ref}]
      assert HTTP2.open_request_count(conn) == 0
    end

    test "can end with an empty DATA frame", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, _conn, events} = push(conn, [ok(1), {:data, 1, "", true, nil}])
      assert events == [{:status, ref, 200}, {:headers, ref, []}, {:data, ref, ""}, {:done, ref}]
    end

    test "is the same when its bytes come one at a time", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      data =
        wire([
          {:headers, 1, block([{":status", "200"}, {"x-a", "1"}]), false, true, {false, 0, 16},
           3},
          {:data, 1, "hello", false, 7},
          {:ping, false, "12345678"},
          {:data, 1, "", true, nil}
        ])

      {conn, events} =
        for <<byte <- data>>, reduce: {conn, []} do
          {conn, events} ->
            assert {:ok, conn, more} = HTTP2.stream(conn, {:tcp, conn.socket, <<byte>>})
            {conn, events ++ more}
        end

      assert conn.buffer == ""

      assert events == [
               {:status, ref, 200},
               {:headers, ref, [{"x-a", "1"}]},
               {:data, ref, "hello"},
               {:data, ref, ""},
               {:done, ref}
             ]

      assert sent(server, 1) == [{:ping, true, "12345678"}]
    end

    test "of two requests come to their requests", context do
      {conn, server} = ready(context)
      {conn, first, 1, _fields} = get(conn, server, "/one")
      {conn, second, 3, _fields} = get(conn, server, "/two")

      frames = [
        ok(3),
        ok(1),
        {:data, 1, "one", false, nil},
        {:data, 3, "two", true, nil},
        {:data, 1, "", true, nil}
      ]

      assert {:ok, conn, events} = push(conn, frames)

      assert for({kind, ^first, value} <- events, do: {kind, value}) == [
               status: 200,
               headers: [],
               data: "one",
               data: ""
             ]

      assert for({kind, ^second, value} <- events, do: {kind, value}) == [
               status: 200,
               headers: [],
               data: "two"
             ]

      assert {:done, first} in events and {:done, second} in events
      assert HTTP2.open_request_count(conn) == 0
    end

    test "gives each interim response before the final response", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      frames = [
        head(1, [{":status", "103"}, {"link", "</a>"}]),
        head(1, [{":status", "100"}]),
        ok(1, [], true)
      ]

      assert {:ok, _conn, events} = push(conn, frames)

      assert events == [
               {:status, ref, 103},
               {:headers, ref, [{"link", "</a>"}]},
               {:status, ref, 100},
               {:headers, ref, []},
               {:status, ref, 200},
               {:headers, ref, []},
               {:done, ref}
             ]
    end

    test "an interim response that ends the stream is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [head(1, [{":status", "100"}], true)]
      {_conn, reason, []} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "interim"
    end

    test "the status 101 is a stream error (section 8.6)", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      frames = [head(1, [{":status", "101"}])]
      {_conn, reason, []} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "101"
    end

    test "a trailer section ends the stream, and gives no event", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), {:data, 1, "body", false, nil}, head(1, [{"x-checksum", "abc"}], true)]
      assert {:ok, conn, events} = push(conn, frames)

      assert events == [
               {:status, ref, 200},
               {:headers, ref, []},
               {:data, ref, "body"},
               {:done, ref}
             ]

      assert HTTP2.open_request_count(conn) == 0
    end

    test "a trailer section that does not end the stream is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), head(1, [{"x-checksum", "abc"}], false)]
      {_conn, reason, events} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "END_STREAM"
      assert events == [{:status, ref, 200}, {:headers, ref, []}]
    end

    test "a trailer section with a pseudo-header field is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), head(1, [{":status", "200"}], true)]
      {_conn, reason, _events} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "trailer"
    end

    test "a trailer section with a field that is not valid is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), head(1, [{"X-Upper", "1"}], true)]
      {_conn, reason, _events} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert reason == {:invalid_header_name, "X-Upper"}
    end

    test "joins the `cookie` fields of a message (section 8.2.3)", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      fields = [{"cookie", "a=1"}, {"x-a", "1"}, {"cookie", "b=2"}, {"cookie", "c=3"}]
      assert {:ok, conn, events} = push(conn, [ok(1, fields, true)])
      assert {:headers, ref, [{"cookie", "a=1; b=2; c=3"}, {"x-a", "1"}]} in events

      # One field stays at its place.
      {conn, ref, 3, _fields} = get(conn, server)
      fields = [{"x-a", "1"}, {"cookie", "a=1"}]
      assert {:ok, _conn, events} = push(conn, [ok(3, fields, true)])
      assert {:headers, ref, fields} in events
    end

    test "stops the request body with no error when the response ends first", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      [_headers] = sent(server, 1)
      assert {:ok, conn, events} = push(conn, [ok(1, [], true)])
      assert List.last(events) == {:done, ref}
      assert sent(server, 1) == [{:rst_stream, 1, :no_error}]

      assert {:error, ^conn, {:http2, :unknown_request_to_stream}} =
               HTTP2.stream_request_body(conn, ref, "late")
    end

    test "sends no RST_STREAM frame when the request body ended", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      [_headers, _data] = sent(server, 2)
      assert {:ok, conn, _events} = push(conn, [ok(1, [], true)])
      sent_nothing(conn, server)
    end
  end

  describe "a response that is malformed (section 8.1.1)" do
    for {name, fields, reason} <- [
          {"with no `:status`", [{"x-a", "1"}], :missing_status_header},
          {"with no field", [], :missing_status_header},
          {"with `:status` after a regular field", [{"x-a", "1"}, {":status", "200"}],
           {:protocol_error, "after"}},
          {"with a pseudo-header field after a regular field",
           [{":status", "200"}, {"x-a", "1"}, {":status", "200"}], {:protocol_error, "after"}},
          {"with a pseudo-header field of a request", [{":status", "200"}, {":path", "/"}],
           {:protocol_error, ":path"}},
          {"with a pseudo-header field that is not known first", [{":unknown", "1"}],
           {:protocol_error, ":unknown"}},
          {"with two `:status`", [{":status", "200"}, {":status", "200"}],
           {:protocol_error, "two"}},
          {"with a status of two digits", [{":status", "20"}], {:invalid_status_header, "20"}},
          {"with a status that is not a number", [{":status", "abc"}],
           {:invalid_status_header, "abc"}},
          {"with a status below 100", [{":status", "099"}], {:invalid_status_header, "099"}},
          {"with a status of four digits", [{":status", "2000"}],
           {:invalid_status_header, "2000"}},
          {"with an upper-case letter in a name", [{":status", "200"}, {"X-Upper", "1"}],
           {:invalid_header_name, "X-Upper"}},
          {"with a space in a name", [{":status", "200"}, {"x a", "1"}],
           {:invalid_header_name, "x a"}},
          {"with an empty name", [{":status", "200"}, {"", "1"}], {:invalid_header_name, ""}},
          {"with a name that is not a token", [{":status", "200"}, {"x(a)", "1"}],
           {:invalid_header_name, "x(a)"}},
          {"with NUL in a value", [{":status", "200"}, {"x-a", "a\0b"}],
           {:invalid_header_value, "x-a", "a\0b"}},
          {"with CR in a value", [{":status", "200"}, {"x-a", "a\rb"}],
           {:invalid_header_value, "x-a", "a\rb"}},
          {"with LF in a value", [{":status", "200"}, {"x-a", "a\nb"}],
           {:invalid_header_value, "x-a", "a\nb"}},
          {"with a space at the start of a value", [{":status", "200"}, {"x-a", " a"}],
           {:invalid_header_value, "x-a", " a"}},
          {"with a tab at the start of a value", [{":status", "200"}, {"x-a", "\ta"}],
           {:invalid_header_value, "x-a", "\ta"}},
          {"with a space at the end of a value", [{":status", "200"}, {"x-a", "a "}],
           {:invalid_header_value, "x-a", "a "}},
          {"with a tab at the end of a value", [{":status", "200"}, {"x-a", "a\t"}],
           {:invalid_header_value, "x-a", "a\t"}},
          {"with the field `connection`", [{":status", "200"}, {"connection", "close"}],
           {:protocol_error, "connection"}},
          {"with the field `keep-alive`", [{":status", "200"}, {"keep-alive", "1"}],
           {:protocol_error, "keep-alive"}},
          {"with the field `proxy-connection`", [{":status", "200"}, {"proxy-connection", "x"}],
           {:protocol_error, "proxy-connection"}},
          {"with the field `te`", [{":status", "200"}, {"te", "trailers"}],
           {:protocol_error, "te"}},
          {"with the field `transfer-encoding`",
           [{":status", "200"}, {"transfer-encoding", "chunked"}],
           {:protocol_error, "transfer-encoding"}},
          {"with the field `upgrade`", [{":status", "200"}, {"upgrade", "h2c"}],
           {:protocol_error, "upgrade"}},
          {"with two different `content-length`",
           [{":status", "200"}, {"content-length", "1"}, {"content-length", "2"}],
           :disagreeing_content_length_headers},
          {"with a `content-length` that is not a number",
           [{":status", "200"}, {"content-length", "1x"}],
           {:invalid_content_length_header, "1x"}},
          {"with an empty `content-length`", [{":status", "200"}, {"content-length", ""}],
           {:invalid_content_length_header, ""}},
          {"with a `content-length` of 20 digits",
           [{":status", "200"}, {"content-length", "00000000000000000001"}],
           {:invalid_content_length_header, "00000000000000000001"}}
        ] do
      test "#{name} is a stream error", context do
        {conn, server} = ready(context)
        {conn, ref, 1, _fields} = get(conn, server)
        frames = [head(1, unquote(fields))]
        {conn, reason, []} = stream_error(conn, server, ref, 1, frames, :protocol_error)

        case unquote(Macro.escape(reason)) do
          {:protocol_error, part} ->
            assert {:protocol_error, text} = reason
            assert text =~ part

          expected ->
            assert reason == expected
        end

        # The connection continues with the next request.
        {conn, ref, 3, _fields} = get(conn, server)
        assert {:ok, _conn, events} = push(conn, [ok(3, [], true)])
        assert events == [{:status, ref, 200}, {:headers, ref, []}, {:done, ref}]
      end
    end

    test "valid values at the limits are not errors", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      fields = [
        {"x-empty", ""},
        {"x-inner", "a \t b"},
        {"x-bytes", <<1, 0x7F, 0xFF>>},
        {"content-length", "3"},
        {"content-length", "3"}
      ]

      assert {:ok, _conn, events} = push(conn, [ok(1, fields), {:data, 1, "abc", true, nil}])
      assert {:headers, ref, fields} in events
      assert List.last(events) == {:done, ref}
    end

    test "a DATA frame before the header section is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [{:data, 1, "early", false, nil}]
      {_conn, reason, []} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "before"
    end

    test "a DATA frame after an interim response is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [head(1, [{":status", "100"}]), {:data, 1, "early", true, nil}]

      {_conn, {:protocol_error, _text}, events} =
        stream_error(conn, server, ref, 1, frames, :protocol_error)

      assert events == [{:status, ref, 100}, {:headers, ref, []}]
    end

    test "a body that is longer than its `content-length` is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      frames = [
        ok(1, [{"content-length", "5"}]),
        {:data, 1, "123", false, nil},
        {:data, 1, "456", false, nil}
      ]

      {_conn, reason, events} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "longer"
      assert List.last(events) == {:data, ref, "123"}
    end

    test "a body that is shorter than its `content-length` is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1, [{"content-length", "5"}]), {:data, 1, "123", true, nil}]
      {conn, reason, events} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "3 bytes"
      # The data of the last frame comes before the error.
      assert List.last(events) == {:data, ref, "123"}

      # The same with the end in the header section, and in a trailer
      # section.
      {conn, ref, 3, _fields} = get(conn, server)
      frames = [ok(3, [{"content-length", "5"}], true)]

      {conn, {:protocol_error, _text}, events} =
        stream_error(conn, server, ref, 3, frames, :protocol_error)

      assert events == [{:status, ref, 200}, {:headers, ref, [{"content-length", "5"}]}]

      {conn, ref, 5, _fields} = get(conn, server)
      frames = [ok(5, [{"content-length", "5"}]), head(5, [{"x-t", "1"}], true)]

      {_conn, {:protocol_error, _text}, _events} =
        stream_error(conn, server, ref, 5, frames, :protocol_error)
    end

    test "a `content-length` of 19 digits is valid, and the text of an error does not have it",
         context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1, [{"content-length", "9999999999999999999"}]), {:data, 1, "abc", true, nil}]
      {conn, reason, events} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      assert reason == {:protocol_error, "the body has 3 bytes, less than its content-length"}
      assert List.last(events) == {:data, ref, "abc"}

      {conn, ref, 3, _fields} = get(conn, server)
      frames = [ok(3, [{"content-length", "0000000000000000002"}]), {:data, 3, "abc", true, nil}]
      {_conn, reason, _events} = stream_error(conn, server, ref, 3, frames, :protocol_error)
      assert reason == {:protocol_error, "the body is longer than its content-length"}
    end

    test "a body of the size of its `content-length` is complete", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      frames = [
        ok(1, [{"content-length", "5"}]),
        {:data, 1, "123", false, 10},
        {:data, 1, "45", true, nil}
      ]

      assert {:ok, _conn, events} = push(conn, frames)
      assert List.last(events) == {:done, ref}
    end
  end

  describe "a response with no body" do
    test "to HEAD can have a `content-length`", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "HEAD", "/", [], nil)
      [_headers] = sent(server, 1)
      assert {:ok, conn, events} = push(conn, [ok(1, [{"content-length", "1000"}], true)])
      assert List.last(events) == {:done, ref}

      # A DATA frame with bytes is a stream error.
      assert {:ok, conn, ref} = HTTP2.request(conn, "HEAD", "/", [], nil)
      [_headers] = sent(server, 1)
      frames = [ok(3, [{"content-length", "1000"}]), {:data, 3, "x", false, nil}]

      {conn, {:protocol_error, _text}, _events} =
        stream_error(conn, server, ref, 3, frames, :protocol_error)

      # An empty DATA frame ends the response.
      assert {:ok, conn, ref} = HTTP2.request(conn, "HEAD", "/", [], nil)
      [_headers] = sent(server, 1)
      frames = [ok(5, [{"content-length", "1000"}]), {:data, 5, "", true, nil}]
      assert {:ok, _conn, events} = push(conn, frames)
      assert List.last(events) == {:done, ref}
    end

    for status <- [204, 304] do
      test "with the status #{status} can have a `content-length`", context do
        status = Integer.to_string(unquote(status))
        {conn, server} = ready(context)
        {conn, ref, 1, _fields} = get(conn, server)
        fields = [{":status", status}, {"content-length", "10"}]
        assert {:ok, conn, events} = push(conn, [head(1, fields, true)])
        assert List.last(events) == {:done, ref}

        {conn, ref, 3, _fields} = get(conn, server)
        frames = [head(3, fields), {:data, 3, "x", true, nil}]

        {_conn, {:protocol_error, _text}, _events} =
          stream_error(conn, server, ref, 3, frames, :protocol_error)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Header blocks
  # ---------------------------------------------------------------------------

  describe "a header block in CONTINUATION frames (section 6.10)" do
    test "gives its events after its last frame", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      <<a::binary-size(3), b::binary-size(2), c::binary>> =
        block([{":status", "200"}, {"x-a", "value"}])

      assert {:ok, conn, []} = push(conn, [{:headers, 1, a, true, false, nil, nil}])
      assert {:ok, conn, []} = push(conn, [{:continuation, 1, b, false}])
      # An empty frame has no effect.
      assert {:ok, conn, []} = push(conn, [{:continuation, 1, "", false}])
      assert {:ok, conn, events} = push(conn, [{:continuation, 1, c, true}])
      assert events == [{:status, ref, 200}, {:headers, ref, [{"x-a", "value"}]}, {:done, ref}]
      assert conn.block == nil
    end

    for {name, frame} <- [
          {"a DATA frame", {:data, 1, "x", false, nil}},
          {"a HEADERS frame", {:headers, 1, "", false, true, nil, nil}},
          {"a PING frame", {:ping, false, "12345678"}},
          {"a SETTINGS frame", {:settings, []}},
          {"a frame of a type that the client does not know", {:unknown, 0xFA, 0, 1, ""}},
          {"a PRIORITY_UPDATE frame", {:unknown, 0x10, 0, 0, <<1::32, "u=1">>}},
          {"a CONTINUATION frame of a different stream", {:continuation, 3, "", true}},
          {"a PRIORITY frame of a wrong size", <<0, 0, 4, 2, 0, 0, 0, 0, 1, 0, 0, 0, 0>>},
          # The type of the frame gives the error: a different error of the
          # same frame does not come first.
          {"a SETTINGS frame with a value that is not valid",
           <<6::24, 4, 0, 0::32, 4::16, 0x80000000::32>>},
          {"a WINDOW_UPDATE frame of the connection with the increment 0",
           <<4::24, 8, 0, 0::32, 0::32>>},
          {"a DATA frame above the size limit", <<16_385::24, 0, 0, 1::32>>},
          {"a CONTINUATION frame of a different stream above the size limit",
           <<16_385::24, 9, 0, 3::32>>}
        ] do
      test "#{name} in a header block is a connection error", context do
        {conn, server} = ready(context)
        {conn, _ref, 1, _fields} = get(conn, server)
        {conn, _ref, 3, _fields} = get(conn, server)
        frames = [{:headers, 1, "", false, false, nil, nil}, unquote(Macro.escape(frame))]
        {_conn, []} = connection_error(conn, server, frames, :protocol_error)
      end
    end

    test "a CONTINUATION frame of the block above the size limit is a connection error",
         context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      frames = [{:headers, 1, "", false, false, nil, nil}, <<16_385::24, 9, 0, 1::32>>]
      {_conn, []} = connection_error(conn, server, frames, :frame_size_error)
    end

    test "a CONTINUATION frame with no header block is a connection error", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      connection_error(conn, server, [{:continuation, 1, "", true}], :protocol_error)
    end

    test "a header block above the limit of the client is a connection error", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      part = :binary.copy(<<0>>, 16_384)

      # 16 frames have the limit of 262,144 bytes: no error.
      frames = [
        {:headers, 1, part, false, false, nil, nil}
        | List.duplicate({:continuation, 1, part, false}, 15)
      ]

      assert {:ok, conn, []} = push(conn, frames)
      assert {1, false, block} = conn.block
      assert byte_size(block) == @max_header_list_size

      # One more byte is above the limit: the client does not keep it.
      {conn, []} =
        connection_error(conn, server, [{:continuation, 1, "x", false}], :protocol_error)

      assert {1, false, ^block} = conn.block
    end
  end

  describe "the header list of a response" do
    test "above the limit of the client is a stream error, and the connection continues",
         context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      # One entry of 3,993 bytes in the table, and 70 references to it: a
      # block of about 4 KiB gives a list that is above the limit.
      value = String.duplicate("v", 3_960)
      rest = 3_960 - 127
      entry = <<0x40, 1, "a", 0x7F, (rest &&& 0x7F) ||| 0x80, rest >>> 7>> <> value
      {:ok, _fields, encoder} = HPACK.decode(entry, HPACK.decoder())
      block = <<0x88>> <> entry <> :binary.copy(<<0xBE>>, 70)
      assert byte_size(block) < 4_100

      frames = [{:headers, 1, block, true, true, nil, nil}]
      {conn, reason, []} = stream_error(conn, server, ref, 1, frames, :protocol_error)
      size = 71 * (1 + 3_960 + 32) + (7 + 3 + 32)
      assert reason == {:max_header_list_size_exceeded, size, @max_header_list_size}

      # The table of the decoder has the entry of the block: the next
      # response uses its index.
      assert HPACK.entries(conn.decoder) == HPACK.entries(encoder)
      {conn, ref, 3, _fields} = get(conn, server)

      assert {:ok, _conn, events} =
               push(conn, [{:headers, 3, <<0x88, 0xBE>>, true, true, nil, nil}])

      assert events == [{:status, ref, 200}, {:headers, ref, [{"a", value}]}, {:done, ref}]
    end

    test "of the limit of the client is not an error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      # `:status` has 42 bytes, and each field `a` has 4,096 bytes.
      value = String.duplicate("v", 4_096 - 33)
      fields = List.duplicate({"a", value}, 63) ++ [{"b", String.duplicate("v", 4_054 - 33)}]
      frames = head_frames(1, block([{":status", "200"} | fields]), true)
      assert length(frames) == 16
      assert {:ok, _conn, events} = push(conn, frames)
      assert {:headers, ref, fields} in events
    end

    test "that the decoder cannot read is a connection error of compression", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      # The index 100 is not in a table.
      frames = [{:headers, 1, <<0x80 ||| 100>>, true, true, nil, nil}]
      assert {:error, conn, {:http2, {:compression_error, text}}, []} = push(conn, frames)
      assert text =~ "invalid_index"
      assert sent_goaway(server, :compression_error) == text
      assert conn.state == :closed
    end
  end

  # ---------------------------------------------------------------------------
  # RST_STREAM
  # ---------------------------------------------------------------------------

  describe "RST_STREAM (section 6.4)" do
    test "of the server ends the request with its code", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      {conn, other, 3, _fields} = get(conn, server)

      frames = [ok(1), {:rst_stream, 1, :internal_error}, {:rst_stream, 3, {:custom_error, 99}}]
      assert {:ok, conn, events} = push(conn, frames)

      assert events == [
               {:status, ref, 200},
               {:headers, ref, []},
               {:error, ref, {:http2, {:server_closed_request, :internal_error}}},
               {:error, other, {:http2, {:server_closed_request, {:custom_error, 99}}}}
             ]

      assert HTTP2.open_request_count(conn) == 0
      assert conn.refs == %{}
      # The client sends no RST_STREAM frame for a stream that the server
      # reset.
      sent_nothing(conn, server)
    end

    # Section 8.1. nghttp2 sends RST_STREAM with NO_ERROR, and no END_STREAM
    # flag before it, when a window of the client is 0 at the end of the
    # response.
    test "of the server with NO_ERROR after the response head ends the response", context do
      {conn, server} = ready(context)

      # A body with no `content-length`.
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), {:data, 1, "abc", false, nil}, {:rst_stream, 1, :no_error}]
      assert {:ok, conn, events} = push(conn, frames)

      assert events == [
               {:status, ref, 200},
               {:headers, ref, []},
               {:data, ref, "abc"},
               {:done, ref}
             ]

      # A body that has the size of its `content-length`, and a later
      # message of the socket.
      {conn, ref, 3, _fields} = get(conn, server)
      frames = [ok(3, [{"content-length", "3"}]), {:data, 3, "abc", false, nil}]
      assert {:ok, conn, [_status, _headers, {:data, ^ref, "abc"}]} = push(conn, frames)
      assert {:ok, conn, [{:done, ^ref}]} = push(conn, [{:rst_stream, 3, :no_error}])

      # A response with no body.
      {conn, ref, 5, _fields} = get(conn, server)
      frames = [ok(5), {:rst_stream, 5, :no_error}]
      assert {:ok, conn, [_status, _headers, {:done, ^ref}]} = push(conn, frames)

      # While the request body goes: the server stops it (section 8.1).
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      assert [{:headers, 7, _block, false, true, nil, nil}] = sent(server, 1)
      frames = [ok(7), {:data, 7, "early", false, nil}, {:rst_stream, 7, :no_error}]
      assert {:ok, conn, events} = push(conn, frames)
      assert List.last(events) == {:done, ref}

      assert {:error, conn, {:http2, :unknown_request_to_stream}} =
               HTTP2.stream_request_body(conn, ref, "late")

      assert HTTP2.open_request_count(conn) == 0
      assert conn.refs == %{}
      # The client sends no RST_STREAM frame as an answer.
      sent_nothing(conn, server)
    end

    test "of the server with NO_ERROR is an error when the response is not complete", context do
      {conn, server} = ready(context)
      error = {:http2, {:server_closed_request, :no_error}}

      # No response head.
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, [{:error, ^ref, ^error}]} = push(conn, [{:rst_stream, 1, :no_error}])

      # Only an interim response.
      {conn, ref, 3, _fields} = get(conn, server)
      frames = [head(3, [{":status", "103"}]), {:rst_stream, 3, :no_error}]
      assert {:ok, conn, [_status, _headers, {:error, ^ref, ^error}]} = push(conn, frames)

      # A body that is shorter than its `content-length`.
      {conn, ref, 5, _fields} = get(conn, server)

      frames = [
        ok(5, [{"content-length", "4"}]),
        {:data, 5, "abc", false, nil},
        {:rst_stream, 5, :no_error}
      ]

      assert {:ok, conn, events} = push(conn, frames)
      assert List.last(events) == {:error, ref, error}

      # A different code after the response head.
      {conn, ref, 7, _fields} = get(conn, server)
      frames = [ok(7), {:data, 7, "abc", false, nil}, {:rst_stream, 7, :cancel}]
      assert {:ok, conn, events} = push(conn, frames)
      assert List.last(events) == {:error, ref, {:http2, {:server_closed_request, :cancel}}}

      assert HTTP2.open_request_count(conn) == 0
      sent_nothing(conn, server)
    end

    test "of the server for a stream that is closed has no effect", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      frames = [ok(1, [], true), {:rst_stream, 1, :no_error}, {:rst_stream, 1, :cancel}]
      assert {:ok, conn, [_status, _headers, {:done, _ref}]} = push(conn, frames)
      sent_nothing(conn, server)
    end

    test "of the client cancels a request", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      {conn, other, 3, _fields} = get(conn, server)
      assert {:ok, conn} = HTTP2.cancel_request(conn, ref)
      assert sent(server, 1) == [{:rst_stream, 1, :cancel}]
      assert HTTP2.open_request_count(conn) == 1

      # A request that ended, or that the client does not know: no effect.
      assert HTTP2.cancel_request(conn, ref) == {:ok, conn}
      assert HTTP2.cancel_request(conn, make_ref()) == {:ok, conn}
      conn = sent_nothing(conn, server)

      # The frames of the server that were on their way give no event.
      # Their header block goes through the decoder, and their data counts
      # for the window of the connection.
      window = conn.receive_window

      frames = [
        ok(1, [{"x-new", "entry"}]),
        {:data, 1, "12345", false, 4},
        {:window_update, 1, 1_000},
        head(1, [{"x-trailer", "1"}], true),
        ok(3, [{"x-new", "entry"}], true)
      ]

      assert {:ok, conn, events} = push(conn, frames)

      assert events == [
               {:status, other, 200},
               {:headers, other, [{"x-new", "entry"}]},
               {:done, other}
             ]

      assert conn.receive_window == window - 10
      assert {"x-new", "entry"} in HPACK.entries(conn.decoder)
      sent_nothing(conn, server)
    end

    test "of the client closes the connection when the socket cannot send", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      :ok = :gen_tcp.close(conn.socket)
      assert {:error, closed, :closed} = HTTP2.cancel_request(conn, ref)
      assert closed.state == :closed
      assert HTTP2.open_request_count(closed) == 0
    end

    test "of the client sends no frame on a connection that is closed", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      {conn, []} = connection_error(conn, server, [{:continuation, 1, "", true}], :protocol_error)
      assert HTTP2.open_request_count(conn) == 1
      assert {:ok, conn} = HTTP2.cancel_request(conn, ref)
      assert HTTP2.open_request_count(conn) == 0
      assert conn.state == :closed
    end
  end

  # ---------------------------------------------------------------------------
  # Streams that are not open
  # ---------------------------------------------------------------------------

  describe "a frame for a stream that the client did not open (section 5.1.1)" do
    for {name, frame} <- [
          {"a DATA frame", quote(do: {:data, var!(id), "x", false, nil})},
          {"a HEADERS frame", quote(do: {:headers, var!(id), <<0x88>>, true, true, nil, nil})},
          {"a HEADERS frame of a block that continues",
           quote(do: {:headers, var!(id), "", true, false, nil, nil})},
          {"a RST_STREAM frame", quote(do: {:rst_stream, var!(id), :cancel})},
          {"a WINDOW_UPDATE frame", quote(do: {:window_update, var!(id), 1})}
        ],
        {kind, id} <- [
          {"the next stream of the client", 3},
          {"a later stream", 101},
          {"a stream of the server", 2}
        ] do
      test "#{name} for #{kind} is a connection error", context do
        {conn, server} = ready(context)
        {conn, _ref, 1, _fields} = get(conn, server)
        id = unquote(id)
        {_conn, []} = connection_error(conn, server, [unquote(frame)], :protocol_error)
      end
    end

    test "a PRIORITY frame has no effect on each stream (section 6.3)", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)

      frames =
        for id <- [1, 2, 3, 101, 1_000], do: {:priority, id, {true, 0, 256}}

      assert {:ok, same, []} = push(conn, frames)
      assert same == conn

      # Also for a stream that is closed.
      assert {:ok, conn, _events} = push(conn, [ok(1, [], true)])
      assert {:ok, ^conn, []} = push(conn, [{:priority, 1, {false, 3, 1}}])
      assert HTTP2.cancel_request(conn, ref) == {:ok, conn}
      sent_nothing(conn, server)
    end

    test "a PRIORITY frame of a wrong size is a stream error of an open stream", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      malformed = fn id -> <<0, 0, 4, 2, 0, 0::1, id::31, 0, 0, 0, 0>> end

      # A stream that is not open: no effect.
      assert {:ok, ^conn, []} = push(conn, [malformed.(3), malformed.(2)])
      conn = sent_nothing(conn, server)

      {conn, reason, []} = stream_error(conn, server, ref, 1, [malformed.(1)], :frame_size_error)
      assert {:frame_size_error, _text} = reason
      assert {:ok, ^conn, []} = push(conn, [malformed.(1)])
    end

    test "a frame of a type that the client does not know has no effect", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)

      frames = [
        {:unknown, 0xFA, 0xFF, 0, "x"},
        {:unknown, 0x0A, 0, 1, ""},
        {:unknown, 0xFF, 1, 99, "abc"}
      ]

      assert {:ok, same, []} = push(conn, frames)
      assert same == conn
      sent_nothing(conn, server)
    end

    test "a PUSH_PROMISE frame is a connection error (section 8.4)", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)

      block =
        block([{":method", "GET"}, {":scheme", "http"}, {":authority", "a"}, {":path", "/"}])

      {_conn, []} =
        connection_error(conn, server, [{:push_promise, 1, 2, block, true, nil}], :protocol_error)
    end

    test "a frame that the codec refuses is a connection error", context do
      for {frame, code} <- [
            # A DATA frame on the stream 0.
            {<<0, 0, 1, 0, 0, 0, 0, 0, 0, "x">>, :protocol_error},
            # A frame above the largest size of the client.
            {<<16_385::24, 0, 0, 0, 0, 0, 1>>, :frame_size_error},
            # A PING frame of 7 bytes.
            {<<0, 0, 7, 6, 0, 0, 0, 0, 0, "1234567">>, :frame_size_error},
            # A WINDOW_UPDATE frame of the connection with an increment of 0.
            {<<0, 0, 4, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0>>, :protocol_error}
          ] do
        {conn, server} = ready(context)
        {conn, _ref, 1, _fields} = get(conn, server)
        {_conn, []} = connection_error(conn, server, [frame], code)
      end
    end

    test "a connection error keeps the events of the frames before it", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), {:ping, false, "12345678"}, {:data, 3, "x", false, nil}]
      assert {:error, conn, {:http2, {:protocol_error, text}}, events} = push(conn, frames)
      assert events == [{:status, ref, 200}, {:headers, ref, []}]
      # The answers that waited go before the GOAWAY frame.
      assert [{:ping, true, "12345678"}, {:goaway, 0, :protocol_error, ^text}] = sent(server, 2)
      assert conn.out == []
    end
  end

  # ---------------------------------------------------------------------------
  # The priority
  # ---------------------------------------------------------------------------

  describe "the priority (section 5.3.2, and RFC 9218)" do
    test "the first SETTINGS frame of the client has SETTINGS_NO_RFC7540_PRIORITIES of 1",
         context do
      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
      {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
      {:ok, _conn} = HTTP2.initiate(:http, socket, "localhost", context.port, mode: :passive)
      assert :gen_tcp.recv(server, 24, 1_000) == {:ok, @preface}

      # The bytes of the frame: the type 4, no flag, the stream 0.
      assert {:ok, <<length::24, 4, 0, 0::32>>} = :gen_tcp.recv(server, 9, 1_000)
      assert {:ok, payload} = :gen_tcp.recv(server, length, 1_000)
      parameters = for <<number::16, value::32 <- payload>>, do: {number, value}
      assert {0x9, 1} in parameters
      assert Enum.count(parameters, fn {number, _value} -> number == 0x9 end) == 1
    end

    test "the client keeps the value of the first SETTINGS frame of the server", context do
      {conn, server} = open(context)
      assert HTTP2.get_server_setting(conn, :no_rfc7540_priorities) == false

      assert {:ok, conn, []} = push(conn, [{:settings, [no_rfc7540_priorities: true]}])
      assert sent(server, 1) == [:settings_ack]
      assert HTTP2.get_server_setting(conn, :no_rfc7540_priorities) == true

      # A server must not change the value: a change has no effect.
      frames = [{:settings, [no_rfc7540_priorities: false, max_concurrent_streams: 9]}]
      assert {:ok, conn, []} = push(conn, frames)
      assert sent(server, 1) == [:settings_ack]
      assert HTTP2.get_server_setting(conn, :no_rfc7540_priorities) == true
      assert HTTP2.get_server_setting(conn, :max_concurrent_streams) == 9
      assert HTTP2.open?(conn)
    end

    test "a value that comes after the first SETTINGS frame has no effect", context do
      # The first frame has no value: the value is 0.
      {conn, server} = ready(context, max_concurrent_streams: 5)

      for value <- [true, false] do
        assert {:ok, conn, []} = push(conn, [{:settings, [no_rfc7540_priorities: value]}])
        assert sent(server, 1) == [:settings_ack]
        assert HTTP2.get_server_setting(conn, :no_rfc7540_priorities) == false
        assert HTTP2.open?(conn)
      end
    end

    test "the last value of the first SETTINGS frame is the value", context do
      {conn, server} = open(context)
      frames = [{:settings, [no_rfc7540_priorities: false, no_rfc7540_priorities: true]}]
      assert {:ok, conn, []} = push(conn, frames)
      assert sent(server, 1) == [:settings_ack]
      assert HTTP2.get_server_setting(conn, :no_rfc7540_priorities) == true
    end

    test "a value that is not 0 or 1 is a connection error", context do
      frame = <<0, 0, 6, 4, 0, 0, 0, 0, 0, 9::16, 2::32>>

      # In the first SETTINGS frame.
      {conn, server} = open(context)
      {_conn, []} = connection_error(conn, server, [frame], :protocol_error)

      # In a subsequent frame, although its value has no effect.
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      {_conn, []} = connection_error(conn, server, [frame], :protocol_error)
    end

    test "a request does not wait for the value of the server, and has no priority signal",
         context do
      {conn, server} = open(context)
      assert {:ok, conn, _ref} = HTTP2.request(conn, "GET", "/", [{"priority", "u=1"}], nil)

      # The HEADERS frame has no priority of RFC 7540. The field `priority`
      # of the caller goes as each other field.
      assert [{:headers, 1, block, true, true, nil, nil}] = sent(server, 1)
      assert {"priority", "u=1"} in fields(block)

      assert {:ok, conn, []} = push(conn, [{:settings, [no_rfc7540_priorities: true]}])
      assert sent(server, 1) == [:settings_ack]
      assert {:ok, _conn, _ref} = HTTP2.request(conn, "GET", "/", [], nil)
      assert [{:headers, 3, block, true, true, nil, nil}] = sent(server, 1)
      refute List.keymember?(fields(block), "priority", 0)
    end

    for {name, frame} <- [
          {"for a stream", {:unknown, 0x10, 0, 0, <<1::32, "u=1">>}},
          {"for a stream that is not open", {:unknown, 0x10, 0, 0, <<99::32, "u=5, i">>}},
          {"with no payload", {:unknown, 0x10, 0, 0, ""}},
          {"with flags", {:unknown, 0x10, 0xFF, 0, <<1::32>>}},
          {"with a stream identifier", {:unknown, 0x10, 0, 1, <<1::32, "u=1">>}}
        ] do
      test "a PRIORITY_UPDATE frame #{name} is a connection error (RFC 9218, section 7.1)",
           context do
        {conn, server} = ready(context)
        {conn, _ref, 1, _fields} = get(conn, server)

        {_conn, []} =
          connection_error(conn, server, [unquote(Macro.escape(frame))], :protocol_error)
      end
    end

    test "a PRIORITY_UPDATE frame tells its cause, and keeps the events before it", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), {:ping, false, "12345678"}, {:unknown, 0x10, 0, 0, <<1::32, "u=1">>}]
      assert {:error, conn, {:http2, {:protocol_error, text}}, events} = push(conn, frames)
      assert text == "the server sent a PRIORITY_UPDATE frame"
      assert events == [{:status, ref, 200}, {:headers, ref, []}]
      assert [{:ping, true, "12345678"}, {:goaway, 0, :protocol_error, ^text}] = sent(server, 2)
      assert conn.state == :closed
    end

    test "a PRIORITY_UPDATE frame after a GOAWAY frame is a connection error", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, []} = push(conn, [{:goaway, 1, :no_error, ""}])
      frame = {:unknown, 0x10, 0, 0, <<1::32, "u=1">>}
      {_conn, []} = connection_error(conn, server, [frame], :protocol_error)
    end

    test "a PRIORITY_UPDATE frame above the size limit is an error of the frame size",
         context do
      # Section 4.2: the size of the frame gives the error, before its
      # payload comes.
      {conn, server} = ready(context)

      {_conn, []} =
        connection_error(conn, server, [<<16_385::24, 0x10, 0, 0::32>>], :frame_size_error)
    end

    test "the frame types near PRIORITY_UPDATE have no effect", context do
      {conn, server} = ready(context)

      frames = [
        {:unknown, 0x0F, 0, 0, <<1::32, "u=1">>},
        {:unknown, 0x11, 0, 0, <<1::32, "u=1">>}
      ]

      assert {:ok, same, []} = push(conn, frames)
      assert same == conn
      sent_nothing(conn, server)
    end
  end

  # ---------------------------------------------------------------------------
  # GOAWAY
  # ---------------------------------------------------------------------------

  describe "GOAWAY (section 6.8)" do
    test "with no error closes the connection for new requests", context do
      {conn, server} = ready(context)
      {conn, first, 1, _fields} = get(conn, server)
      {conn, second, 3, _fields} = get(conn, server)
      {conn, third, 5, _fields} = get(conn, server)

      assert {:ok, conn, events} = push(conn, [{:goaway, 1, :no_error, "bye"}])
      assert conn.state == {:goaway, :no_error, "bye"}
      refute HTTP2.open?(conn)
      refute HTTP2.open?(conn, :write)
      assert HTTP2.open?(conn, :read)

      # The server did not process the streams above the last stream
      # identifier.
      assert Enum.sort(events) ==
               Enum.sort([
                 {:error, second, {:http2, :unprocessed}},
                 {:error, third, {:http2, :unprocessed}}
               ])

      assert HTTP2.open_request_count(conn) == 1

      # The response of the stream that the server processed comes.
      assert {:ok, conn, events} = push(conn, [ok(1), {:data, 1, "done", true, nil}])
      assert List.last(events) == {:done, first}
      assert HTTP2.open_request_count(conn) == 0

      # The close of the connection sends no GOAWAY frame.
      assert {:ok, conn} = HTTP2.close(conn)
      assert conn.state == :closed
      assert :gen_tcp.recv(server, 0, 1_000) == {:error, :closed}
    end

    test "with an error code is the error of each message of the socket", context do
      {conn, server} = ready(context)
      {conn, first, 1, _fields} = get(conn, server)
      {conn, second, 3, _fields} = get(conn, server)
      error = {:http2, {:server_closed_connection, :internal_error, "failed"}}

      frames = [ok(1), {:goaway, 1, :internal_error, "failed"}]
      assert {:error, conn, ^error, events} = push(conn, frames)

      assert events == [
               {:status, first, 200},
               {:headers, first, []},
               {:error, second, {:http2, :unprocessed}}
             ]

      assert HTTP2.open?(conn, :read)
      refute HTTP2.open?(conn, :write)

      assert {:error, conn, ^error, events} = push(conn, [{:data, 1, "x", true, nil}])
      assert events == [{:data, first, "x"}, {:done, first}]
      sent_nothing(conn, server)
    end

    test "with an error code does not ask the socket for a message in the active mode", context do
      {conn, server} = open(context, mode: :active)
      socket = conn.socket
      :ok = :gen_tcp.send(server, wire([{:settings, []}, {:goaway, 0, :internal_error, ""}]))
      assert_receive {:tcp, ^socket, _data} = message, 1_000
      assert {:error, conn, {:http2, _reason}, []} = HTTP2.stream(conn, message)
      assert :inet.getopts(socket, [:active]) == {:ok, [active: false]}

      # The caller asks for the next message.
      :ok = :gen_tcp.send(server, wire([{:ping, false, "12345678"}]))
      assert {:ok, conn} = HTTP2.set_mode(conn, :active)
      assert_receive {:tcp, ^socket, _data} = message, 1_000
      assert {:error, _conn, {:http2, _reason}, []} = HTTP2.stream(conn, message)
    end

    test "a second GOAWAY frame can stop more streams", context do
      {conn, server} = ready(context)
      {conn, _first, 1, _fields} = get(conn, server)
      {conn, second, 3, _fields} = get(conn, server)
      assert {:ok, conn, []} = push(conn, [{:goaway, 0x7FFFFFFF, :no_error, ""}])
      assert HTTP2.open_request_count(conn) == 2
      assert {:ok, conn, events} = push(conn, [{:goaway, 1, :no_error, "now"}])
      assert events == [{:error, second, {:http2, :unprocessed}}]
      assert conn.state == {:goaway, :no_error, "now"}
    end

    # Section 6.8: a server must not make the last stream identifier
    # larger. The streams above the first identifier got their error, and
    # their requests can be on a different connection. They do not come
    # back.
    test "a second GOAWAY frame with a larger identifier brings no stream back", context do
      {conn, server} = ready(context)
      {conn, first, 1, _fields} = get(conn, server)
      {conn, second, 3, _fields} = get(conn, server)
      {conn, third, 5, _fields} = get(conn, server)

      assert {:ok, conn, events} = push(conn, [{:goaway, 1, :no_error, "one"}])

      assert Enum.sort(events) ==
               Enum.sort([
                 {:error, second, {:http2, :unprocessed}},
                 {:error, third, {:http2, :unprocessed}}
               ])

      for last <- [3, 5, 0x7FFFFFFF], reduce: conn do
        conn ->
          assert {:ok, conn, []} = push(conn, [{:goaway, last, :no_error, "two"}])
          assert conn.state == {:goaway, :no_error, "two"}
          assert HTTP2.open_request_count(conn) == 1
          assert HTTP2.get_window_size(conn, {:request, second}) == 0
          conn
      end

      # The connection takes no new request.
      assert {:error, ^conn, {:http2, :closed_for_writing}} =
               HTTP2.request(conn, "GET", "/", [], nil)

      # A response on a stream that got its error gives no event. The
      # response of the stream that the server processed comes.
      frames = [ok(3), {:data, 3, "late", true, nil}, ok(5, [], true), ok(1, [], true)]
      assert {:ok, conn, events} = push(conn, frames)
      assert events == [{:status, first, 200}, {:headers, first, []}, {:done, first}]
      assert HTTP2.open_request_count(conn) == 0
      sent_nothing(conn, server)
    end

    test "the body of a request that the server processes continues", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      [_headers] = sent(server, 1)
      assert {:ok, conn, []} = push(conn, [{:goaway, 1, :no_error, ""}])
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, "piece")
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      assert sent(server, 2) == [{:data, 1, "piece", false, nil}, {:data, 1, "", true, nil}]
      assert {:ok, _conn, events} = push(conn, [ok(1, [], true)])
      assert List.last(events) == {:done, ref}
    end
  end

  # ---------------------------------------------------------------------------
  # PING
  # ---------------------------------------------------------------------------

  describe "PING (section 6.7)" do
    test "of the server gets an acknowledgement with the same bytes", context do
      {conn, server} = ready(context)

      assert {:ok, conn, []} =
               push(conn, [{:ping, false, "abcdefgh"}, {:ping, false, "ijklmnop"}])

      assert sent(server, 2) == [{:ping, true, "abcdefgh"}, {:ping, true, "ijklmnop"}]
      assert conn.out == []
    end

    test "of the client gets the event of its acknowledgement", context do
      {conn, server} = ready(context)
      assert {:ok, conn, first} = HTTP2.ping(conn)
      assert {:ok, conn, second} = HTTP2.ping(conn, "abcdefgh")
      assert sent(server, 2) == [{:ping, false, <<0::64>>}, {:ping, false, "abcdefgh"}]

      # An acknowledgement that is not of the oldest PING has no effect.
      assert {:ok, ^conn, []} = push(conn, [{:ping, true, "abcdefgh"}])

      assert {:ok, conn, events} =
               push(conn, [{:ping, true, <<0::64>>}, {:ping, true, "abcdefgh"}])

      assert events == [{:pong, first}, {:pong, second}]
      assert conn.pings == :queue.new()

      # An acknowledgement with no PING has no effect.
      assert {:ok, ^conn, []} = push(conn, [{:ping, true, "abcdefgh"}])
    end

    test "of the client closes the connection when the socket cannot send", context do
      {conn, _server} = ready(context)
      :ok = :gen_tcp.close(conn.socket)
      assert {:error, closed, :closed} = HTTP2.ping(conn)
      assert closed.state == :closed
    end

    test "a flood of PING and SETTINGS frames gets its answers in one write", context do
      {conn, server} = ready(context)

      frames =
        for index <- 1..1_000,
            frame <- [{:ping, false, <<index::64>>}, {:settings, []}],
            do: frame

      assert {:ok, conn, []} = push(conn, frames)
      # The answers do not stay in the connection.
      assert conn.out == []

      expected =
        for index <- 1..1_000, frame <- [{:ping, true, <<index::64>>}, :settings_ack], do: frame

      assert sent(server, 2_000) == expected
    end
  end

  # ---------------------------------------------------------------------------
  # Flow control
  # ---------------------------------------------------------------------------

  describe "the windows of the client for the data of the server (section 6.9)" do
    test "the client gives the window of a stream back at half of its size", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      data = :binary.copy("d", 16_384)
      half = div(@stream_window, 2)

      # 127 frames of 16,384 bytes: one byte more than the half stays.
      frames = [ok(1) | List.duplicate({:data, 1, data, false, nil}, 127)]
      assert {:ok, conn, events} = push(conn, frames)
      assert length(events) == 129
      assert conn.streams[1].receive_window == @stream_window - 127 * 16_384
      assert conn.streams[1].receive_window == half + 16_384
      conn = sent_nothing(conn, server)

      # The next frame makes the window the half: the client gives all
      # the bytes back.
      assert {:ok, conn, [{:data, ^ref, ^data}]} = push(conn, [{:data, 1, data, false, nil}])
      assert sent(server, 1) == [{:window_update, 1, half}]
      assert conn.streams[1].receive_window == @stream_window
      assert conn.receive_window == @connection_window - 128 * 16_384
    end

    test "the client gives the window of the connection back at half of its size", context do
      {conn, server} = ready(context)
      data = :binary.copy("d", 16_384)
      half = div(@connection_window, 2)

      # 4 responses of 2 MiB minus one frame: 8 MiB minus 4 frames.
      conn =
        for id <- [1, 3, 5, 7], reduce: conn do
          conn ->
            {conn, _ref, ^id, _fields} = get(conn, server)
            frames = [ok(id) | List.duplicate({:data, id, data, false, nil}, 127)]
            assert {:ok, conn, _events} = push(conn, frames)
            conn
        end

      assert conn.receive_window == half + 4 * 16_384
      conn = sent_nothing(conn, server)

      # 3 frames more, with the end of their streams: no update. The
      # fourth one makes the window the half.
      frames = for id <- [1, 3, 5], do: {:data, id, data, true, nil}
      assert {:ok, conn, _events} = push(conn, frames)
      assert conn.receive_window == half + 16_384
      conn = sent_nothing(conn, server)

      assert {:ok, conn, _events} = push(conn, [{:data, 7, data, true, nil}])
      # The stream ended: only the connection gets its window back.
      assert sent(server, 1) == [{:window_update, 0, half}]
      assert conn.receive_window == @connection_window
      sent_nothing(conn, server)
    end

    test "the padding of a DATA frame counts for the windows (section 6.1)", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      frames = [ok(1), {:data, 1, "12345", false, 100}, {:data, 1, "", false, 0}]
      assert {:ok, conn, _events} = push(conn, frames)
      # 5 bytes of data, 100 bytes of padding, and 2 length bytes.
      assert conn.receive_window == @connection_window - 107
      assert conn.streams[1].receive_window == @stream_window - 107
      # The padding is not a part of the body.
      assert conn.streams[1].received == 5
    end

    test "the data of a stream that is closed counts for the window of the connection", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn} = HTTP2.cancel_request(conn, ref)
      [_rst_stream] = sent(server, 1)
      data = :binary.copy("d", 16_384)
      half = div(@connection_window, 2)

      frames = List.duplicate({:data, 1, data, false, nil}, 511)
      assert {:ok, conn, []} = push(conn, frames)
      assert conn.receive_window == half + 16_384
      conn = sent_nothing(conn, server)

      # The client gives the window back: the other streams continue.
      assert {:ok, conn, []} = push(conn, [{:data, 1, data, false, nil}])
      assert sent(server, 1) == [{:window_update, 0, half}]
      assert conn.receive_window == @connection_window
    end
  end

  describe "the window of a stream with `flow: :credit` (section 6.9)" do
    # A request, the head of its response, and DATA frames of 16,384 bytes
    # that fill the window of the stream: the frames come in messages of
    # 64 frames.
    defp fill_stream(conn, server) do
      {conn, ref, id, _fields} = get(conn, server)
      assert {:ok, conn, [_status, _headers]} = push(conn, [ok(id)])
      data = :binary.copy("d", 16_384)

      conn =
        for _message <- 1..4, reduce: conn do
          conn ->
            frames = List.duplicate({:data, id, data, false, nil}, 64)
            assert {:ok, conn, events} = push(conn, frames)
            assert events == List.duplicate({:data, ref, data}, 64)
            conn
        end

      assert conn.streams[id].receive_window == 0
      {conn, ref, id}
    end

    test "does not go back when the data comes", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, _ref, 1} = fill_stream(conn, server)
      assert conn.receive_window == @connection_window - @stream_window
      sent_nothing(conn, server)
    end

    test "goes back with `credit/3`: a WINDOW_UPDATE frame with the bytes of the reader",
         context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1} = fill_stream(conn, server)

      assert {:ok, conn} = HTTP2.credit(conn, ref, 1_000)
      assert sent(server, 1) == [{:window_update, 1, 1_000}]
      assert conn.streams[1].receive_window == 1_000
      # The window of the connection does not change.
      assert conn.receive_window == @connection_window - @stream_window

      # The server uses the window: the last byte is not above it.
      data = :binary.copy("e", 1_000)
      assert {:ok, conn, [{:data, ^ref, ^data}]} = push(conn, [{:data, 1, data, false, nil}])
      assert conn.streams[1].receive_window == 0

      assert {:ok, conn} = HTTP2.credit(conn, ref, @stream_window)
      assert sent(server, 1) == [{:window_update, 1, @stream_window}]
      assert conn.streams[1].receive_window == @stream_window
      sent_nothing(conn, server)
    end

    test "the smallest credit of a caller is half of the window" do
      assert HTTP2.credit_step() == div(@stream_window, 2)
    end

    test "a credit of a request that ended has no effect", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ended, 1, _fields} = get(conn, server)
      {conn, cancelled, 3, _fields} = get(conn, server)
      assert {:ok, conn, _events} = push(conn, [ok(1, [], true)])
      assert {:ok, conn} = HTTP2.cancel_request(conn, cancelled)
      assert sent(server, 1) == [{:rst_stream, 3, :cancel}]

      assert HTTP2.credit(conn, ended, 1_000) == {:ok, conn}
      assert HTTP2.credit(conn, cancelled, 1_000) == {:ok, conn}
      # A request that the caller does not know has no reference.
      assert HTTP2.credit(conn, nil, 1_000) == {:ok, conn}
      sent_nothing(conn, server)
    end

    test "a credit closes the connection when the socket cannot send", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1} = fill_stream(conn, server)
      :ok = :gen_tcp.close(conn.socket)
      assert {:error, closed, :closed} = HTTP2.credit(conn, ref, 1_000)
      assert closed.state == :closed
    end

    test "the padding of a DATA frame goes back when the frame comes", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1, _fields} = get(conn, server)
      frames = [ok(1), {:data, 1, "12345", false, 100}, {:data, 1, "678", false, nil}]
      assert {:ok, conn, events} = push(conn, frames)
      assert [_status, _headers, {:data, ^ref, "12345"}, {:data, ^ref, "678"}] = events

      # 100 bytes of padding, and the length byte. The 8 bytes of data wait
      # for a reader.
      assert sent(server, 1) == [{:window_update, 1, 101}]
      assert conn.streams[1].receive_window == @stream_window - 8
      assert conn.receive_window == @connection_window - 109
      sent_nothing(conn, server)
    end

    test "the padding of the last DATA frame of a response sends no frame", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, events} = push(conn, [ok(1), {:data, 1, "end", true, 100}])
      assert [_status, _headers, {:data, ^ref, "end"}, {:done, ^ref}] = events
      sent_nothing(conn, server)
    end

    test "the window of the connection goes back when the data comes", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, _ref, 1} = fill_stream(conn, server)
      conn = sent_nothing(conn, server)

      # The second stream makes the window of the connection the half: the
      # connection gets its bytes back, and the two streams get none.
      {conn, _ref, 3} = fill_stream(conn, server)
      assert sent(server, 1) == [{:window_update, 0, div(@connection_window, 2)}]
      assert conn.receive_window == @connection_window
      assert conn.streams[1].receive_window == 0
      assert conn.streams[3].receive_window == 0
      sent_nothing(conn, server)
    end
  end

  describe "a server that sends more than a window (section 6.9.1)" do
    test "of a stream gets a stream error of FLOW_CONTROL_ERROR", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1} = fill_stream(conn, server)
      {conn, other, 3, _fields} = get(conn, server)

      # One byte above the window: the request gets no data of the frame.
      assert {:ok, conn, events} = push(conn, [{:data, 1, "x", false, nil}, ok(3, [], true)])

      assert [{:error, ^ref, {:http2, {:flow_control_error, text}}}, _status, _headers, done] =
               events

      assert text == "the server sent more DATA than the window of the stream"
      assert done == {:done, other}
      assert sent(server, 1) == [{:rst_stream, 1, :flow_control_error}]
      assert HTTP2.open?(conn)
      assert HTTP2.open_request_count(conn) == 0

      # The byte counts for the window of the connection, and also the data
      # that comes after the error.
      assert conn.receive_window == @connection_window - @stream_window - 1
      assert {:ok, conn, []} = push(conn, [{:data, 1, "more", false, nil}])
      assert conn.receive_window == @connection_window - @stream_window - 5
      sent_nothing(conn, server)
    end

    test "of a stream gets the error for the frame that is above the window only", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1} = fill_stream(conn, server)
      assert {:ok, conn} = HTTP2.credit(conn, ref, 10)
      [_window_update] = sent(server, 1)

      # 10 bytes are in the window. The 11th byte is not: the frame with the
      # padding is 5 + 5 + 1 bytes.
      frames = [{:data, 1, "12345", false, nil}, {:data, 1, "12345", false, 5}]
      {conn, reason, events} = stream_error(conn, server, ref, 1, frames, :flow_control_error)
      assert {:flow_control_error, _text} = reason
      assert events == [{:data, ref, "12345"}]
      assert conn.receive_window == @connection_window - @stream_window - 16
    end

    test "of a stream gets the error also for the last frame of the response", context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1} = fill_stream(conn, server)
      frames = [{:data, 1, "x", true, nil}]
      {_conn, reason, []} = stream_error(conn, server, ref, 1, frames, :flow_control_error)
      assert {:flow_control_error, _text} = reason
    end

    test "of a stream gets no error for an empty frame, and for the end of the response",
         context do
      {conn, server} = ready(context, [], flow: :credit)
      {conn, ref, 1} = fill_stream(conn, server)
      frames = [{:data, 1, "", false, nil}, {:data, 1, "", true, nil}]
      assert {:ok, conn, events} = push(conn, frames)
      assert events == [{:data, ref, ""}, {:data, ref, ""}, {:done, ref}]
      sent_nothing(conn, server)
    end

    # The window of the connection goes back at half of its size, and a
    # frame has 16,384 bytes at most. Thus a server cannot make this window
    # empty: the test makes it small in the connection.
    for flow <- [:arrival, :credit] do
      test "of the connection gets a connection error of FLOW_CONTROL_ERROR with `flow: #{flow}`",
           context do
        {conn, server} = ready(context, [], flow: unquote(flow))
        {conn, ref, 1, _fields} = get(conn, server)
        conn = %{conn | receive_window: 10}

        # A frame of 11 bytes is one byte above the window: the request
        # gets no data of the frame.
        frames = [ok(1), {:data, 1, "12345678901", false, nil}]

        assert {:error, conn, {:http2, {:flow_control_error, text}}, events} =
                 push(conn, frames)

        assert text == "the server sent more DATA than the window of the connection"
        assert sent_goaway(server, :flow_control_error) == text
        assert events == [{:status, ref, 200}, {:headers, ref, []}]
        assert conn.state == :closed
      end
    end

    test "of the connection gets no error for a frame that uses the window to its end",
         context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      conn = %{conn | receive_window: 10}

      assert {:ok, conn, events} = push(conn, [ok(1), {:data, 1, "1234567890", false, nil}])
      assert List.last(events) == {:data, ref, "1234567890"}
      assert sent(server, 1) == [{:window_update, 0, @connection_window}]
      assert conn.receive_window == @connection_window
    end

    test "of the connection gets the error also on a stream that is closed", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn} = HTTP2.cancel_request(conn, ref)
      [_rst_stream] = sent(server, 1)
      conn = %{conn | receive_window: 10}

      {_conn, []} =
        connection_error(
          conn,
          server,
          [{:data, 1, "12345678901", false, nil}],
          :flow_control_error
        )
    end

    # With `flow: :arrival`, the window goes back when the data comes: the
    # client cannot see such a server, and it gives no error.
    test "of a stream gets no error with `flow: :arrival`", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      data = :binary.copy("d", 16_384)
      half = div(@stream_window, 2)

      # 300 frames in one message: more than the window of 256 frames.
      frames = [ok(1) | List.duplicate({:data, 1, data, false, nil}, 300)]
      assert {:ok, conn, [_status, _headers | events]} = push(conn, frames)
      assert events == List.duplicate({:data, ref, data}, 300)
      assert sent(server, 2) == [{:window_update, 1, half}, {:window_update, 1, half}]
      assert conn.streams[1].receive_window == @stream_window - 44 * 16_384
      sent_nothing(conn, server)
    end

    # Section 6.9.2: SETTINGS_INITIAL_WINDOW_SIZE of the server is for the
    # data of the client. The window for the data of the server is the
    # value that the client sent at the start.
    for value <- [0, 0x7FFFFFFF] do
      test "uses the window of the client when the server has the initial window #{value}",
           context do
        {conn, server} = ready(context, [], flow: :credit)
        {conn, ref, 1} = fill_stream(conn, server)

        # The server changes its initial window while the stream is open:
        # the window for the data of the server does not change.
        assert {:ok, conn, []} = push(conn, [{:settings, initial_window_size: unquote(value)}])
        assert sent(server, 1) == [:settings_ack]
        assert conn.streams[1].receive_window == 0

        # A new stream has the window of the client also.
        {conn, _ref, 3, _fields} = get(conn, server)
        assert conn.streams[3].receive_window == @stream_window

        frames = [{:data, 1, "x", false, nil}]
        assert {:ok, conn, [{:error, ^ref, {:http2, reason}}]} = push(conn, frames)
        assert {:flow_control_error, _text} = reason
        assert sent(server, 1) == [{:rst_stream, 1, :flow_control_error}]
        assert HTTP2.open_request_count(conn) == 1
      end
    end

    # The client sends its settings one time, at the start, and its windows
    # are not smaller than the defaults. Thus the client uses them before
    # the acknowledgement of the server: a server that has the settings can
    # use the full window, and a server that does not have them uses less.
    test "uses the window of the client before the server acknowledges its settings", context do
      {conn, server} = open(context, flow: :credit)
      assert {:ok, conn, []} = push(conn, [{:settings, []}])
      assert sent(server, 1) == [:settings_ack]
      {conn, ref, 1} = fill_stream(conn, server)

      frames = [:settings_ack, {:data, 1, "x", false, nil}]
      {_conn, reason, []} = stream_error(conn, server, ref, 1, frames, :flow_control_error)
      assert {:flow_control_error, _text} = reason
    end
  end

  describe "the windows of the server for the data of the client (section 6.9)" do
    test "a WINDOW_UPDATE frame makes a window larger", context do
      {conn, server} = ready(context)
      assert {:ok, conn, ref} = HTTP2.request(conn, "POST", "/", [], :stream)
      [_headers] = sent(server, 1)
      assert {:ok, conn, []} = push(conn, [{:window_update, 0, 1_000}, {:window_update, 1, 5}])
      assert HTTP2.get_window_size(conn, :connection) == 66_535
      assert HTTP2.get_window_size(conn, {:request, ref}) == 65_540

      # Up to 2^31-1.
      frames = [
        {:window_update, 0, 0x7FFFFFFF - 66_535},
        {:window_update, 1, 0x7FFFFFFF - 65_540}
      ]

      assert {:ok, conn, []} = push(conn, frames)
      assert HTTP2.get_window_size(conn, :connection) == 0x7FFFFFFF
      assert HTTP2.get_window_size(conn, {:request, ref}) == 0x7FFFFFFF
      sent_nothing(conn, server)
    end

    test "a window of the connection above 2^31-1 is a connection error", context do
      {conn, server} = ready(context)
      frames = [{:window_update, 0, 0x7FFFFFFF - 65_535}, {:window_update, 0, 1}]
      {conn, []} = connection_error(conn, server, frames, :flow_control_error)
      assert conn.send_window == 0x7FFFFFFF
    end

    test "a window of a stream above 2^31-1 is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      {conn, _other, 3, _fields} = get(conn, server)
      frames = [{:window_update, 1, 0x7FFFFFFF - 65_535}, {:window_update, 1, 1}]

      assert {:ok, conn, [{:error, ^ref, {:http2, {:flow_control_error, _text}}}]} =
               push(conn, frames)

      assert sent(server, 1) == [{:rst_stream, 1, :flow_control_error}]
      assert HTTP2.open_request_count(conn) == 1
    end

    test "a WINDOW_UPDATE frame with an increment of 0 is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      frame = <<0, 0, 4, 8, 0, 0, 0, 0, 1, 0, 0, 0, 0>>
      {conn, reason, []} = stream_error(conn, server, ref, 1, [frame], :protocol_error)
      assert {:protocol_error, text} = reason
      assert text =~ "increment of 0"
      # For a stream that is closed, the frame has no effect.
      assert {:ok, ^conn, []} = push(conn, [frame])
    end

    test "a WINDOW_UPDATE frame for a stream that is closed has no effect", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, _events} = push(conn, [ok(1, [], true)])
      assert {:ok, ^conn, []} = push(conn, [{:window_update, 1, 0x7FFFFFFF}])
      sent_nothing(conn, server)
    end

    test "a change of SETTINGS_INITIAL_WINDOW_SIZE changes each stream (section 6.9.2)",
         context do
      {conn, server} = ready(context)
      assert {:ok, conn, first} = HTTP2.request(conn, "POST", "/", [], :stream)
      assert {:ok, conn, second} = HTTP2.request(conn, "POST", "/", [], :stream)
      [_headers, _other] = sent(server, 2)
      assert {:ok, conn} = HTTP2.stream_request_body(conn, first, :binary.copy("a", 1_000))
      [_data] = sent(server, 1)

      assert {:ok, conn, []} = push(conn, [{:settings, [initial_window_size: 70_000]}])
      assert HTTP2.get_window_size(conn, {:request, first}) == 69_000
      assert HTTP2.get_window_size(conn, {:request, second}) == 70_000
      # The window of the connection does not change.
      assert HTTP2.get_window_size(conn, :connection) == 64_535

      # A smaller value can make a window negative: the request sends no
      # data.
      assert {:ok, conn, []} = push(conn, [{:settings, [initial_window_size: 500]}])
      assert conn.streams[1].send_window == -500
      assert HTTP2.get_window_size(conn, {:request, first}) == 0
      assert HTTP2.get_window_size(conn, {:request, second}) == 500

      assert {:error, ^conn, {:http2, {:exceeds_window_size, :request, 0}}} =
               HTTP2.stream_request_body(conn, first, "x")

      # The window is positive again after the updates of the server.
      assert {:ok, conn, []} = push(conn, [{:window_update, 1, 600}])
      assert HTTP2.get_window_size(conn, {:request, first}) == 100

      # A new stream has the new value.
      assert {:ok, conn, third} = HTTP2.request(conn, "POST", "/", [], :stream)
      assert HTTP2.get_window_size(conn, {:request, third}) == 500
    end

    test "a change of the initial window that makes a window above 2^31-1 is a connection error",
         context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, []} = push(conn, [{:window_update, 1, 10}])
      frames = [{:settings, [initial_window_size: 0x7FFFFFFF - 9]}]
      {_conn, []} = connection_error(conn, server, frames, :flow_control_error)
    end

    test "the largest initial window with no larger stream window is not an error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      assert {:ok, conn, []} = push(conn, [{:settings, [initial_window_size: 0x7FFFFFFF]}])
      assert HTTP2.get_window_size(conn, {:request, ref}) == 0x7FFFFFFF
      assert sent(server, 1) == [:settings_ack]
    end

    # Section 6.5.3: the values of a SETTINGS frame are used in their
    # sequence. One frame with many values thus has the effect of one frame
    # for each value: the same windows, or the same first error.
    property "a SETTINGS frame with many values has the effect of a frame for each value",
             context do
      check all(
              increments <- list_of(window_increment(), max_length: 3),
              values <- list_of(initial_window(), min_length: 1, max_length: 6),
              push_at <- one_of([constant(nil), integer(0..6)]),
              max_runs: 50
            ) do
        parameters = Enum.map(values, &{:initial_window_size, &1})

        parameters =
          if push_at,
            do: List.insert_at(parameters, push_at, {:enable_push, true}),
            else: parameters

        one = settings_outcome(context, increments, [{:settings, parameters}])
        each = settings_outcome(context, increments, Enum.map(parameters, &{:settings, [&1]}))
        assert one == each
      end
    end

    # A SETTINGS frame of 16,384 bytes has 2,730 values. Each value of
    # SETTINGS_INITIAL_WINDOW_SIZE changed the window of each stream: the
    # cost was the values times the streams. Now the windows change one
    # time, at the end of the frame.
    test "a SETTINGS frame with many window values costs the values plus the streams",
         context do
      values = for index <- 1..2_730, do: {:initial_window_size, 65_535 + rem(index, 2)}
      frames = [{:settings, values}]
      few = settings_cost(context, 1, frames)
      many = settings_cost(context, 100, frames)
      assert many - few < 100_000
    end
  end

  # ---------------------------------------------------------------------------
  # The socket
  # ---------------------------------------------------------------------------

  describe "the frames of the server in two or more messages of the socket" do
    # A frame that is not complete stays in the connection, and the next
    # message has its other bytes. The events do not depend on the places
    # where the messages end.
    defp response(id, sizes) do
      data =
        for {size, index} <- Enum.with_index(sizes) do
          padding = if rem(index, 2) == 1, do: 2
          {:data, id, :binary.copy(<<index>>, size), false, padding}
        end

      wire([ok(id)] ++ data ++ [{:data, id, "", true, nil}])
    end

    defp events(ref, sizes) do
      data =
        for {size, index} <- Enum.with_index(sizes),
            do: {:data, ref, :binary.copy(<<index>>, size)}

      [{:status, ref, 200}, {:headers, ref, []}] ++ data ++ [{:data, ref, ""}, {:done, ref}]
    end

    # Gives the bytes in messages of the sizes `cuts`, and then the other
    # bytes in one message. Returns the events of the messages together.
    defp messages(conn, bytes, cuts) do
      {conn, events, rest} =
        Enum.reduce(cuts, {conn, [], bytes}, fn cut, {conn, events, rest} ->
          size = min(cut, byte_size(rest))
          <<piece::binary-size(^size), rest::binary>> = rest
          assert {:ok, conn, new} = HTTP2.stream(conn, {:tcp, conn.socket, piece})
          {conn, events ++ new, rest}
        end)

      assert {:ok, conn, new} = HTTP2.stream(conn, {:tcp, conn.socket, rest})
      {conn, events ++ new}
    end

    test "give the same events for each place where the first message ends", context do
      {conn, server} = ready(context)
      sizes = [3, 40, 0, 1]

      Enum.reduce(1..(byte_size(response(1, sizes)) - 1), conn, fn cut, conn ->
        {conn, ref, id, _fields} = get(conn, server)
        {conn, events} = messages(conn, response(id, sizes), [cut])
        assert events == events(ref, sizes)
        assert conn.buffer == ""
        conn
      end)
    end

    test "give the same events when each message has one byte", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      sizes = [3, 40, 0, 1]
      bytes = response(1, sizes)
      {conn, events} = messages(conn, bytes, List.duplicate(1, byte_size(bytes)))
      assert events == events(ref, sizes)
      assert conn.buffer == ""
    end

    # The frames of a large body: a message of the socket is smaller or
    # larger than a frame, and ends at each place of a frame.
    property "give the same events for messages of each size", context do
      {conn, server} = ready(context)
      Process.put(:connection, conn)
      sizes = [16_384, 5_000, 16_384, 1, 9, 0]

      check all(cuts <- list_of(integer(1..20_000), max_length: 12), max_runs: 60) do
        {conn, ref, id, _fields} = get(Process.get(:connection), server)
        {conn, events} = messages(conn, response(id, sizes), cuts)
        assert events == events(ref, sizes)
        assert conn.buffer == ""
        Process.put(:connection, conn)
      end
    end

    test "keep the bytes of a frame whose header is not complete", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      <<first::binary-size(4), second::binary-size(3), rest::binary>> = response(1, [5])

      assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp, conn.socket, first})
      assert conn.buffer == first
      # The header is not complete after the second message also.
      assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp, conn.socket, second})
      assert conn.buffer == first <> second
      assert {:ok, conn, events} = HTTP2.stream(conn, {:tcp, conn.socket, rest})
      assert events == events(ref, [5])
      assert conn.buffer == ""
    end

    test "keep the bytes of a frame whose payload is not complete", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      head = wire([ok(1)])

      <<first::binary-size(12), second::binary-size(2), rest::binary>> =
        wire([{:data, 1, "0123456789", true, nil}])

      assert {:ok, conn, [{:status, ^ref, 200}, {:headers, ^ref, []}]} =
               HTTP2.stream(conn, {:tcp, conn.socket, head <> first})

      assert conn.buffer == first
      assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp, conn.socket, second})
      assert conn.buffer == first <> second
      assert {:ok, conn, events} = HTTP2.stream(conn, {:tcp, conn.socket, rest})
      assert events == [{:data, ref, "0123456789"}, {:done, ref}]
      assert conn.buffer == ""
    end

    # The largest frame that the client takes has 16,384 bytes of payload.
    test "give a frame of the largest size that came in two messages", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      data = :binary.copy("a", 16_384)
      bytes = wire([ok(1), {:data, 1, data, true, nil}])
      size = byte_size(bytes) - 100
      <<first::binary-size(^size), rest::binary>> = bytes

      assert {:ok, conn, [{:status, ^ref, 200}, {:headers, ^ref, []}]} =
               HTTP2.stream(conn, {:tcp, conn.socket, first})

      assert byte_size(conn.buffer) == 9 + 16_384 - 100
      assert {:ok, conn, events} = HTTP2.stream(conn, {:tcp, conn.socket, rest})
      assert events == [{:data, ref, data}, {:done, ref}]
      assert conn.buffer == ""
    end

    test "keep the bytes after a frame that the second message completes", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      bytes = wire([ok(1), {:data, 1, "0123456789", false, nil}, {:data, 1, "ab", true, nil}])
      # The second message completes the HEADERS frame, has the first DATA
      # frame, and has 5 bytes of the last DATA frame.
      tail = binary_part(bytes, byte_size(bytes) - 11, 5)
      size = byte_size(bytes) - 9
      <<first::binary-size(3), second::binary-size(^size), rest::binary>> = bytes

      assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp, conn.socket, first})
      assert {:ok, conn, events} = HTTP2.stream(conn, {:tcp, conn.socket, second})
      assert events == [{:status, ref, 200}, {:headers, ref, []}, {:data, ref, "0123456789"}]
      assert conn.buffer == tail
      assert {:ok, conn, events} = HTTP2.stream(conn, {:tcp, conn.socket, rest})
      assert events == [{:data, ref, "ab"}, {:done, ref}]
      assert conn.buffer == ""
    end

    # Section 4.2: a frame above SETTINGS_MAX_FRAME_SIZE is a connection
    # error. The error comes when the header of the frame is complete.
    for cut <- 1..8 do
      test "give the error of a frame that is too large, after #{cut} bytes of it", context do
        {conn, server} = ready(context)
        <<first::binary-size(unquote(cut)), rest::binary>> = <<16_385::24, 0, 0, 1::32, 0, 0>>
        assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp, conn.socket, first})
        assert conn.buffer == first
        connection_error(conn, server, [rest], :frame_size_error)
      end
    end

    test "give the events of the frames before a connection error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      # A PING frame of 7 bytes is a connection error (section 6.7).
      bytes = wire([ok(1), <<7::24, 6, 0, 0::32, "1234567">>])
      <<first::binary-size(5), rest::binary>> = bytes
      assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp, conn.socket, first})
      {_conn, events} = connection_error(conn, server, [rest], :frame_size_error)
      assert events == [{:status, ref, 200}, {:headers, ref, []}]
    end
  end

  describe "a message of the socket" do
    test "of a close with no open request closes the connection", context do
      {conn, _server} = ready(context)
      assert {:ok, conn, []} = HTTP2.stream(conn, {:tcp_closed, conn.socket})
      assert conn.state == :closed
      refute HTTP2.open?(conn, :read)
      assert :inet.port(conn.socket) == {:error, :einval}
    end

    test "of a close with an open request is an error of the socket", context do
      {conn, server} = ready(context)
      {conn, _ref, 1, _fields} = get(conn, server)
      assert {:error, conn, :closed, []} = HTTP2.stream(conn, {:tcp_closed, conn.socket})
      assert conn.state == :closed
    end

    test "of an error of the socket is the error", context do
      {conn, _server} = ready(context)

      assert {:error, conn, :etimedout, []} =
               HTTP2.stream(conn, {:tcp_error, conn.socket, :etimedout})

      assert conn.state == :closed
    end

    test "of a TLS socket has the tags of `:ssl`", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      # The connection examines the tag and the socket of a message.
      data = wire([ok(1)])

      assert {:ok, conn, [{:status, ^ref, 200}, _headers]} =
               HTTP2.stream(conn, {:ssl, conn.socket, data})

      assert {:error, closed, :closed, []} = HTTP2.stream(conn, {:ssl_closed, conn.socket})
      assert closed.state == :closed

      assert {:error, _closed, :reason, []} =
               HTTP2.stream(conn, {:ssl_error, conn.socket, :reason})
    end

    test "that is not of the socket of the connection is not known", context do
      {conn, _server} = ready(context)
      assert HTTP2.stream(conn, {:tcp, make_ref(), "data"}) == :unknown
      assert HTTP2.stream(conn, {:tcp_closed, make_ref()}) == :unknown
      assert HTTP2.stream(conn, {:tcp_error, make_ref(), :reason}) == :unknown
      assert HTTP2.stream(conn, :other) == :unknown
    end

    test "with data for a connection that is closed is an error of the socket", context do
      {conn, _server} = ready(context)
      {:ok, conn} = HTTP2.close(conn)
      message = {:tcp, conn.socket, wire([{:ping, false, "12345678"}])}
      assert HTTP2.stream(conn, message) == {:error, conn, :closed, []}
      # The data does not go to the codec: a SETTINGS frame of one byte is
      # not a connection error.
      message = {:tcp, conn.socket, <<1::24, 4, 0, 0::32, 0>>}
      assert HTTP2.stream(conn, message) == {:error, conn, :closed, []}
    end

    test "closes the connection when the socket cannot send the answers", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = get(conn, server)
      :ok = :gen_tcp.close(conn.socket)
      frames = [ok(1), {:ping, false, "12345678"}]
      assert {:error, conn, :closed, events} = push(conn, frames)
      assert events == [{:status, ref, 200}, {:headers, ref, []}]
      assert conn.state == :closed
      assert conn.out == []
    end

    test "closes the connection when the socket cannot give its next message", context do
      {conn, _server} = open(context, mode: :active)
      :ok = :gen_tcp.close(conn.socket)
      # A message with no complete frame: the client has nothing to send.
      assert {:error, conn, :einval, []} = push(conn, [<<0, 0>>])
      assert conn.buffer == <<0, 0>>
      assert conn.state == :closed
    end
  end

  # ---------------------------------------------------------------------------
  # The other functions
  # ---------------------------------------------------------------------------

  describe "a connection" do
    test "sends a GOAWAY frame with no error when it closes", context do
      {conn, server} = ready(context)
      assert {:ok, conn} = HTTP2.close(conn)
      assert conn.state == :closed
      refute HTTP2.open?(conn)
      refute HTTP2.open?(conn, :read)
      assert sent(server, 1) == [{:goaway, 0, :no_error, ""}]
      assert :gen_tcp.recv(server, 0, 1_000) == {:error, :closed}
      # A second close has no effect.
      assert HTTP2.close(conn) == {:ok, conn}
    end

    test "sends a GOAWAY frame when it closes before the settings of the server", context do
      {conn, server} = open(context)
      assert {:ok, _conn} = HTTP2.close(conn)
      assert sent(server, 1) == [{:goaway, 0, :no_error, ""}]
    end

    test "changes the mode of its socket", context do
      {conn, server} = ready(context)
      socket = conn.socket
      assert {:ok, conn} = HTTP2.set_mode(conn, :active)
      assert conn.mode == :active
      :ok = :gen_tcp.send(server, wire([{:ping, false, "12345678"}]))
      assert_receive {:tcp, ^socket, _data}, 1_000

      assert {:ok, conn} = HTTP2.set_mode(conn, :passive)
      assert conn.mode == :passive
      assert :inet.getopts(socket, [:active]) == {:ok, [active: false]}

      :ok = :gen_tcp.close(socket)
      assert HTTP2.set_mode(conn, :active) == {:error, :einval}
    end

    test "gives its socket to a different process", context do
      {conn, server} = ready(context)
      test = self()

      pid =
        spawn_link(fn ->
          receive do
            {:tcp, _socket, _data} = message -> send(test, {:got, message})
          end

          # The socket closes when its owner stops: the process waits.
          receive do
            :stop -> :ok
          end
        end)

      assert HTTP2.controlling_process(conn, pid) == {:ok, conn}
      assert {:ok, _conn} = HTTP2.set_mode(conn, :active)
      :ok = :gen_tcp.send(server, wire([{:ping, false, "12345678"}]))
      socket = conn.socket
      assert_receive {:got, {:tcp, ^socket, _data}}, 1_000

      # The process is not the owner of the socket now.
      assert HTTP2.controlling_process(conn, self()) == {:error, :not_owner}
      send(pid, :stop)
    end

    test "has its socket and its private data", context do
      {conn, _server} = ready(context)
      assert is_port(HTTP2.get_socket(conn))
      assert HTTP2.get_private(conn, :key) == nil
      assert HTTP2.get_private(conn, :key, :default) == :default
      conn = HTTP2.put_private(conn, :key, :value)
      assert HTTP2.get_private(conn, :key) == :value
      assert HTTP2.get_private(conn, :key, :default) == :value
    end

    # The functions of `Conn` are the same for the two versions. A
    # connection of the pool is of HTTP/1.1, thus this test is the only
    # user of these functions with a connection of HTTP/2.
    test "works through the functions of Conn", context do
      {conn, server} = ready(context)
      assert Conn.open?(conn)
      assert {:ok, conn, ref} = Conn.request(conn, "GET", "/", [], nil)
      assert [{:headers, 1, _block, true, true, nil, nil}] = sent(server, 1)

      assert {:ok, conn, [{:status, ^ref, 200}, {:headers, ^ref, []}, {:done, ^ref}]} =
               Conn.stream(conn, {:tcp, conn.socket, wire([ok(1, [], true)])})

      assert Conn.stream(conn, :other) == :unknown
      assert {:ok, conn} = Conn.set_mode(conn, :active)
      assert conn.mode == :active
    end
  end
end
