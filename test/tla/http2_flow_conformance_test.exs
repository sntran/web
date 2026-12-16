defmodule Web.TLA.Http2FlowConformanceTest do
  # Compares the flow control of the HTTP/2 connection,
  # `Web.Dispatcher.HTTP.HTTP2`, with the specification
  # `tla/Http2Flow.tla`.
  #
  # The test process owns the connection, and it is the server: it gives
  # the frames of the server to the connection as messages of the socket,
  # and it reads the frames of the client from the other end of the socket.
  # The test makes a random list of steps. It does each step on the
  # connection and on the specification, and it compares the windows, the
  # streams, and the frames that the client sent. The specification has the
  # numbers of the protocol and of the client.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Socket.Transport
  alias Web.Test.SpecModel

  @max_window 2_147_483_647
  @default 65_535
  @frame 16_384

  @constants [
    {~s(Streams = {"s1"}), ~s(Streams = {"s1", "s2", "s3", "s4", "s5", "s6"})},
    {"MaxWindow = 4", "MaxWindow = #{@max_window}"},
    {"Default = 2", "Default = #{@default}"},
    {"ConnWindow = 4", "ConnWindow = 16777216"},
    {"StreamWindow = 3", "StreamWindow = 4194304"},
    {"Padding = 1", "Padding = 1000000000"}
  ]

  # The block of the header section of a response with the status 200: one
  # index of the static table of HPACK.
  @ok <<0x88>>

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port}
  end

  # ---------------------------------------------------------------------------
  # The steps
  # ---------------------------------------------------------------------------

  defp stream, do: member_of(["s1", "s2", "s3", "s4", "s5", "s6"])

  # The window of a WINDOW_UPDATE frame: a stream, or the connection.
  defp target, do: one_of([stream(), constant("connection")])

  # The sizes of a request body: small, near the default window, and
  # larger than it.
  defp size do
    frequency([
      {4, integer(1..40_000)},
      {1, integer(65_000..70_000)},
      {1, constant(@default)}
    ])
  end

  # An increment of a WINDOW_UPDATE frame. The large values are at the
  # limit of a window that has its default size: one is the largest
  # increment that is not an error.
  defp increment do
    frequency([
      {9, integer(1..100_000)},
      {1, member_of([@max_window, @max_window - @default, @max_window - @default + 1])}
    ])
  end

  # A value of SETTINGS_INITIAL_WINDOW_SIZE.
  defp initial do
    frequency([
      {4, integer(0..200_000)},
      {2, member_of([0, @default, @max_window - 1, @max_window])}
    ])
  end

  # A DATA frame: the bytes of the body and the padding are a payload of
  # one frame at most. The field Pad Length is one byte of the padding.
  defp data do
    gen all(
          stream <- stream(),
          padding <- frequency([{3, constant(0)}, {1, integer(1..256)}]),
          body <-
            frequency([{3, constant(@frame - padding)}, {1, integer(0..(@frame - padding))}]),
          fin <- frequency([{9, constant(false)}, {1, constant(true)}])
        ) do
      {:data, stream, body, padding, fin}
    end
  end

  defp command do
    frequency([
      {6, tuple({constant(:request), stream()})},
      {6, tuple({constant(:send), stream(), size()})},
      {1, tuple({constant(:finish), stream()})},
      {1, tuple({constant(:cancel), stream()})},
      {8, constant(:read)},
      {6, data()},
      {8, tuple({constant(:burst), stream(), integer(1..300)})},
      {1, tuple({constant(:reset), stream()})},
      {4, tuple({constant(:update), target(), increment()})},
      {2, tuple({constant(:fill), target(), member_of([0, 1])})},
      {3, tuple({constant(:settings), initial()})}
    ])
  end

  property "the connection does the flow control as the specification permits", context do
    check all(commands <- list_of(command(), min_length: 20, max_length: 120), max_runs: 100) do
      state = start(context)

      state =
        Enum.reduce_while(commands, state, fn command, state ->
          state = run(command, state)
          assert_same_state(state)
          if SpecModel.get(state.model, "open"), do: {:cont, state}, else: {:halt, state}
        end)

      finish(state)
    end
  end

  # ---------------------------------------------------------------------------
  # The connection and the server
  # ---------------------------------------------------------------------------

  # A connection in the passive mode after the SETTINGS frame of the
  # server: the initial state of the specification.
  defp start(context) do
    {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
    {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
    {:ok, conn} = HTTP2.initiate(:http, socket, "localhost", context.port, mode: :passive)
    {:ok, _preface} = :gen_tcp.recv(server, 24, 1_000)
    assert [{:settings, _settings}, {:window_update, 0, _increment}] = sent(server, 2)
    assert {:ok, conn, []} = push(conn, [{:settings, []}])
    assert sent(server, 1) == [:settings_ack]

    %{
      conn: conn,
      server: server,
      model: SpecModel.start("Http2Flow", @constants),
      # The reference and the identifier of each stream of the test.
      streams: %{},
      next_id: 1
    }
  end

  # The client sent no other frame: the next frame is the PING of this
  # check.
  defp finish(state) do
    if SpecModel.get(state.model, "open") do
      assert {:ok, _conn, _ref} = HTTP2.ping(state.conn, "the mark")
      assert sent(state.server, 1) == [{:ping, false, "the mark"}]
    end

    :gen_tcp.close(state.server)
    HTTP2.close(state.conn)
  end

  # The frames of the server come to the connection as one message of its
  # socket.
  defp push(conn, frames) do
    HTTP2.stream(
      conn,
      {:tcp, conn.socket, Enum.map(frames, &Frame.encode/1) |> IO.iodata_to_binary()}
    )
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

  # ---------------------------------------------------------------------------
  # One step, on the connection and on the specification
  # ---------------------------------------------------------------------------

  defp run({:request, name}, state) do
    if SpecModel.enabled?(state.model, "Request", [name]) do
      assert {:ok, conn, ref} = HTTP2.request(state.conn, "POST", "/", [], :stream)
      streams = Map.put(state.streams, name, {ref, state.next_id})

      %{state | conn: conn, streams: streams, next_id: state.next_id + 2}
      |> advance("Request", [name])
    else
      state
    end
  end

  defp run({:send, name, size}, state) do
    cond do
      SpecModel.enabled?(state.model, "Send", [name, size]) ->
        {ref, id} = Map.fetch!(state.streams, name)
        body = :binary.copy("a", size)
        assert {:ok, conn} = HTTP2.stream_request_body(state.conn, ref, body)
        frames = sent(state.server, ceil(size / @frame))
        assert Enum.all?(frames, &match?({:data, ^id, _data, false, nil}, &1))
        assert frames |> Enum.map(&elem(&1, 2)) |> IO.iodata_to_binary() == body
        advance(%{state | conn: conn}, "Send", [name, size])

      # The body is above a window: the client sends nothing.
      SpecModel.get(state.model, "client")[name] == "open" ->
        {ref, _id} = Map.fetch!(state.streams, name)

        assert {:error, conn, {:http2, {:exceeds_window_size, level, window}}} =
                 HTTP2.stream_request_body(state.conn, ref, :binary.copy("a", size))

        assert conn == state.conn
        assert window < size
        assert window == window(state, level, name)
        state

      true ->
        state
    end
  end

  defp run({:finish, name}, state) do
    if SpecModel.enabled?(state.model, "End", [name]) do
      {ref, id} = Map.fetch!(state.streams, name)
      assert {:ok, conn} = HTTP2.stream_request_body(state.conn, ref, :eof)
      assert sent(state.server, 1) == [{:data, id, "", true, nil}]
      advance(%{state | conn: conn}, "End", [name])
    else
      state
    end
  end

  defp run({:cancel, name}, state) do
    if SpecModel.enabled?(state.model, "Cancel", [name]) do
      {ref, _id} = Map.fetch!(state.streams, name)
      assert {:ok, conn} = HTTP2.cancel_request(state.conn, ref)
      advance(%{state | conn: conn}, "Cancel", [name])
    else
      state
    end
  end

  # The server reads a frame. It answers a request with the header section
  # of the response: a stream that the client closed gets no event.
  defp run(:read, state) do
    if SpecModel.enabled?(state.model, "ServerRead") do
      [frame | _rest] = SpecModel.get(state.model, "wire")
      answer(%{state | model: SpecModel.step!(state.model, "ServerRead")}, frame)
    else
      state
    end
  end

  defp run({:data, name, body, padding, fin}, state) do
    if SpecModel.enabled?(state.model, "ServerData", [name, body, padding, fin]) do
      {ref, id} = Map.fetch!(state.streams, name)
      live? = live?(state, name)
      data = :binary.copy("d", body)
      # The field Pad Length is one byte of the padding.
      frame = {:data, id, data, fin, if(padding == 0, do: nil, else: padding - 1)}
      assert {:ok, conn, events} = push(state.conn, [frame])

      cond do
        not live? -> assert events == []
        fin -> assert events == [{:data, ref, data}, {:done, ref}]
        true -> assert events == [{:data, ref, data}]
      end

      advance(%{state | conn: conn}, "ServerData", [name, body, padding, fin])
    else
      state
    end
  end

  # Full DATA frames in one message of the socket: the windows of the
  # client come to the size where the client gives them back.
  defp run({:burst, name, count}, state) do
    step = [name, @frame, 0, false]

    {model, count} =
      Enum.reduce_while(1..count, {state.model, 0}, fn _index, {model, count} ->
        if SpecModel.enabled?(model, "ServerData", step),
          do: {:cont, {SpecModel.step!(model, "ServerData", step), count + 1}},
          else: {:halt, {model, count}}
      end)

    if count == 0 do
      state
    else
      {ref, id} = Map.fetch!(state.streams, name)
      data = :binary.copy("d", @frame)
      frames = List.duplicate({:data, id, data, false, nil}, count)
      assert {:ok, conn, events} = push(state.conn, frames)

      if live?(state, name),
        do: assert(events == List.duplicate({:data, ref, data}, count)),
        else: assert(events == [])

      state = %{state | conn: conn}
      assert_sent(state, added(state.model, model))
      %{state | model: model}
    end
  end

  defp run({:reset, name}, state) do
    if SpecModel.enabled?(state.model, "ServerReset", [name]) do
      {ref, id} = Map.fetch!(state.streams, name)
      assert {:ok, conn, events} = push(state.conn, [{:rst_stream, id, :cancel}])

      if live?(state, name),
        do: assert(events == [{:error, ref, {:http2, {:server_closed_request, :cancel}}}]),
        else: assert(events == [])

      advance(%{state | conn: conn}, "ServerReset", [name])
    else
      state
    end
  end

  defp run({:update, target, increment}, state) do
    if SpecModel.enabled?(state.model, "ServerUpdate", [target, increment]) do
      id = if target == "connection", do: 0, else: state.streams |> Map.fetch!(target) |> elem(1)
      model = SpecModel.step!(state.model, "ServerUpdate", [target, increment])
      updated(state, model, target, push(state.conn, [{:window_update, id, increment}]))
    else
      state
    end
  end

  # A WINDOW_UPDATE frame that makes the window the largest window, or one
  # byte larger.
  defp run({:fill, target, extra}, state) do
    window =
      if target == "connection",
        do: SpecModel.get(state.model, "sendConn"),
        else: SpecModel.get(state.model, "send")[target]

    increment = @max_window - window + extra
    if increment in 1..@max_window, do: run({:update, target, increment}, state), else: state
  end

  defp run({:settings, value}, state) do
    if SpecModel.enabled?(state.model, "ServerSettings", [value]) do
      model = SpecModel.step!(state.model, "ServerSettings", [value])

      case push(state.conn, [{:settings, [initial_window_size: value]}]) do
        {:ok, conn, []} ->
          assert SpecModel.get(model, "open")
          assert sent(state.server, 1) == [:settings_ack]
          assert HTTP2.get_server_setting(conn, :initial_window_size) == value
          %{state | conn: conn, model: model}

        # A window of a stream above the largest window is a connection
        # error.
        {:error, conn, {:http2, {:flow_control_error, _text}}, []} ->
          refute SpecModel.get(model, "open")
          closed(%{state | conn: conn, model: model})
      end
    else
      state
    end
  end

  # The answer of the server to a frame that it read.
  defp answer(state, %{"type" => "request", "stream" => name}) do
    {ref, id} = Map.fetch!(state.streams, name)
    assert {:ok, conn, events} = push(state.conn, [{:headers, id, @ok, false, true, nil, nil}])

    if live?(state, name),
      do: assert([{:status, ^ref, 200}, {:headers, ^ref, []}] = events),
      else: assert(events == [])

    %{state | conn: conn}
  end

  # The server sends nothing for a RST_STREAM frame or a WINDOW_UPDATE
  # frame.
  defp answer(state, _frame), do: state

  # The connection after a WINDOW_UPDATE frame. A window of a stream above
  # the largest window is a stream error: the specification ends the
  # stream.
  defp updated(state, model, target, {:ok, conn, events}) do
    assert SpecModel.get(model, "open")
    state = %{state | conn: conn}

    if live?(state, target) and not live?(%{state | model: model}, target) do
      {ref, _id} = Map.fetch!(state.streams, target)
      assert [{:error, ^ref, {:http2, {:flow_control_error, _text}}}] = events
    else
      assert events == []
    end

    assert_sent(state, added(state.model, model))
    %{state | model: model}
  end

  # A window of the connection above the largest window is a connection
  # error.
  defp updated(state, model, _target, {:error, conn, {:http2, {:flow_control_error, _text}}, []}) do
    refute SpecModel.get(model, "open")
    closed(%{state | conn: conn, model: model})
  end

  # The client sent the GOAWAY frame of a connection error, and closed the
  # socket.
  defp closed(state) do
    assert [{:goaway, 0, :flow_control_error, _text}] = sent(state.server, 1)
    assert :gen_tcp.recv(state.server, 0, 1_000) == {:error, :closed}
    state
  end

  # Does the action on the specification. The frames that the
  # specification adds to the wire are the next frames of the client.
  defp advance(state, action, arguments) do
    model = SpecModel.step!(state.model, action, arguments)
    assert_sent(state, added(state.model, model))
    %{state | model: model}
  end

  defp added(before, model),
    do: Enum.drop(SpecModel.get(model, "wire"), length(SpecModel.get(before, "wire")))

  defp assert_sent(state, frames) do
    sent = state.server |> sent(length(frames)) |> Enum.map(&wire_frame/1)
    assert sent == Enum.map(frames, &wire_frame(&1, state))
  end

  # A frame of the client in the form of the specification.
  defp wire_frame({:headers, id, _block, false, true, nil, nil}), do: {"request", id, 0}
  defp wire_frame({:rst_stream, id, _code}), do: {"reset", id, 0}
  defp wire_frame({:window_update, id, increment}), do: {"update", id, increment}

  defp wire_frame(%{"type" => type, "stream" => "connection", "size" => size}, _state),
    do: {type, 0, size}

  defp wire_frame(%{"type" => type, "stream" => name, "size" => size}, state),
    do: {type, state.streams |> Map.fetch!(name) |> elem(1), size}

  defp live?(state, name), do: SpecModel.get(state.model, "client")[name] in ["open", "half"]

  # The window that the error of a body above a window tells.
  defp window(state, :connection, _name), do: SpecModel.get(state.model, "sendConn")
  defp window(state, :request, name), do: max(SpecModel.get(state.model, "send")[name], 0)

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(%{conn: conn} = state) do
    model = SpecModel.to_map(state.model)
    closed? = conn.state == :closed
    assert closed? == not model["open"]
    if model["open"], do: assert_same_windows(conn, state.streams, model)
  end

  defp assert_same_windows(conn, streams, model) do
    assert conn.send_window == model["sendConn"]
    assert conn.receive_window == model["recvConn"]
    assert HTTP2.get_window_size(conn, :connection) == model["sendConn"]
    assert HTTP2.get_server_setting(conn, :initial_window_size) == model["initial"]

    for {name, {ref, id}} <- streams do
      assert_same_stream(
        conn,
        ref,
        id,
        model["client"][name],
        model["send"][name],
        model["recv"][name]
      )
    end

    assert HTTP2.open_request_count(conn) ==
             Enum.count(model["client"], fn {_name, client} -> client in ["open", "half"] end)
  end

  # A stream that ended is not in the connection, and has no window.
  defp assert_same_stream(conn, ref, id, "closed", _send, _receive) do
    refute is_map_key(conn.streams, id)
    assert HTTP2.get_window_size(conn, {:request, ref}) == 0
  end

  defp assert_same_stream(conn, ref, id, client, send, receive) do
    stream = Map.fetch!(conn.streams, id)
    assert stream.state == if(client == "open", do: :open, else: :half_closed_local)
    assert stream.send_window == send
    assert stream.receive_window == receive
    # A negative window shows as 0.
    assert HTTP2.get_window_size(conn, {:request, ref}) == max(send, 0)
  end
end
