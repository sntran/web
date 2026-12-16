defmodule Web.TLA.Http2CreditConformanceTest do
  # Compares the flow control by credit of the HTTP/2 connection,
  # `Web.Dispatcher.HTTP.HTTP2` with the option `flow: :credit`, with the
  # specification `tla/Http2Credit.tla`.
  #
  # The test process owns the connection, and it is the server: it gives
  # the DATA frames of the server to the connection as messages of the
  # socket, and it reads the frames of the client from the other end of the
  # socket. The requests and their readers are only in the specification:
  # the test gives each message of a request (a credit, or a cancel) to the
  # connection when the specification handles it. The test makes a random
  # list of steps. It does each step on the connection and on the
  # specification, and it compares the windows, the streams, and the frames
  # that the client sent. The specification has the numbers of the client.
  #
  # `test/tla/http2_credit_property_test.exs` checks the properties of the
  # specification on the real requests.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Socket.Transport
  alias Web.Test.SpecModel

  @names ["s1", "s2", "s3", "s4"]
  @window 4_194_304
  @conn_window 16_777_216
  @frame 16_384
  # A body of one window and a half: 384 frames.
  @body 6_291_456

  @constants [
    {~s(Streams = {"s1"}), ~s(Streams = {"s1", "s2", "s3", "s4"})},
    {~s(Readers = {"s1"}), ~s(Readers = {"s1", "s2", "s3", "s4"})},
    {"Window = 2", "Window = #{@window}"},
    {"ConnWindow = 3", "ConnWindow = #{@conn_window}"},
    {"Step = 1", "Step = #{HTTP2.credit_step()}"},
    {"Limit = 1", "Limit = 65536"},
    {"Body = 3", "Body = #{@body}"},
    {"Padding = 1", "Padding = 1000000000"}
  ]

  # The bytes of the largest DATA frame.
  @bytes :binary.copy("d", @frame)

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

  defp stream, do: member_of(@names)

  # A DATA frame: the bytes of the body and the padding are a payload of
  # one frame at most. The field Pad Length is one byte of the padding.
  defp data do
    gen all(
          stream <- stream(),
          padding <- frequency([{3, constant(0)}, {1, integer(1..256)}]),
          body <-
            frequency([{2, constant(@frame - padding)}, {1, integer(0..(@frame - padding))}])
        ) do
      {:data, stream, body, padding}
    end
  end

  defp command do
    frequency([
      {4, data()},
      # Full DATA frames: 256 frames are the window of a stream.
      {8, tuple({constant(:burst), stream(), integer(1..300)})},
      {2, tuple({constant(:finish), stream()})},
      # A frame that is 1 to 100 bytes above the window of its stream.
      {3, tuple({constant(:over), stream(), integer(1..100)})},
      # The reader takes 1 to 8 eighths of the bytes of the request.
      {10, tuple({constant(:read), stream(), integer(1..8)})},
      {10, constant(:take)},
      {6, constant(:server_read)},
      {1, tuple({constant(:cancel), stream()})}
    ])
  end

  property "the connection gives the windows back as the specification permits", context do
    check all(commands <- list_of(command(), min_length: 20, max_length: 120), max_runs: 100) do
      context |> start() |> run_all(commands) |> finish()
    end
  end

  # The random steps come to these states only some times.
  test "a credit of a stream that ended, or that had an error, has no effect", context do
    state = start(context)

    # The end of the body comes while a credit is on its way.
    state =
      run_all(state, [
        {:burst, "s1", 256},
        {:read, "s1", 4},
        :take,
        :server_read,
        {:read, "s1", 8},
        {:burst, "s1", 128}
      ])

    assert [%{"type" => "credit", "stream" => "s1", "size" => 2_097_152}] =
             SpecModel.get(state.model, "mail")

    assert SpecModel.get(state.model, "request")["s1"] == "ended"
    refute live?(state, "s1")
    state = run_all(state, [:take])
    assert SpecModel.get(state.model, "mail") == []

    # The server sends more than the window while a credit is on its way.
    state = run_all(state, [{:burst, "s2", 256}, {:read, "s2", 8}, {:over, "s2", 1}])

    assert [%{"type" => "credit", "stream" => "s2", "size" => @window}] =
             SpecModel.get(state.model, "mail")

    assert SpecModel.get(state.model, "request")["s2"] == "failed"
    refute live?(state, "s2")
    state = run_all(state, [:take])
    assert SpecModel.get(state.model, "mail") == []

    finish(state)
  end

  test "the data of a stream that the client stopped counts for the connection", context do
    state = start(context)
    state = run_all(state, [{:cancel, "s1"}, :take])
    refute live?(state, "s1")
    assert SpecModel.get(state.model, "server")["s1"] == "open"

    # The server did not read the RST_STREAM frame: it sends two windows
    # of the stream, and the client gives the window of the connection
    # back one time.
    before = length(SpecModel.get(state.model, "wire"))
    state = run_all(state, [{:burst, "s1", 256}, {:burst, "s2", 256}])

    assert state.model |> SpecModel.get("wire") |> Enum.drop(before) ==
             [%{"type" => "update", "stream" => "connection", "size" => @window * 2}]

    assert SpecModel.get(state.model, "held") == %{
             "s1" => 0,
             "s2" => @window,
             "s3" => 0,
             "s4" => 0
           }

    finish(state)
  end

  defp run_all(state, commands) do
    Enum.reduce(commands, state, fn command, state ->
      state = run(command, state)
      assert_same_state(state)
      state
    end)
  end

  # ---------------------------------------------------------------------------
  # The connection and the server
  # ---------------------------------------------------------------------------

  # A connection in the passive mode, with a request on each stream, and
  # the header section of each response: the initial state of the
  # specification.
  defp start(context) do
    {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
    {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
    options = [mode: :passive, flow: :credit]
    {:ok, conn} = HTTP2.initiate(:http, socket, "localhost", context.port, options)
    {:ok, _preface} = :gen_tcp.recv(server, 24, 1_000)
    assert [{:settings, _settings}, {:window_update, 0, _increment}] = sent(server, 2)
    assert {:ok, conn, []} = push(conn, [{:settings, []}])
    assert sent(server, 1) == [:settings_ack]

    {conn, streams} =
      for {name, index} <- Enum.with_index(@names), reduce: {conn, %{}} do
        {conn, streams} ->
          id = 2 * index + 1
          assert {:ok, conn, ref} = HTTP2.request(conn, "GET", "/", [], nil)
          assert [{:headers, ^id, _block, true, true, nil, nil}] = sent(server, 1)

          assert {:ok, conn, [_status, _headers]} =
                   push(conn, [{:headers, id, @ok, false, true, nil, nil}])

          {conn, Map.put(streams, name, {ref, id})}
      end

    %{
      conn: conn,
      server: server,
      model: SpecModel.start("Http2Credit", @constants),
      streams: streams
    }
  end

  # The client sent no other frame: the next frame is the PING of this
  # check.
  defp finish(state) do
    assert {:ok, _conn, _ref} = HTTP2.ping(state.conn, "the mark")
    assert sent(state.server, 1) == [{:ping, false, "the mark"}]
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

  defp run({:data, name, body, padding}, state) do
    if SpecModel.enabled?(state.model, "ServerData", [name, body, padding]),
      do: server_data(state, name, [{body, padding}], [{body, padding}]),
      else: state
  end

  # Full DATA frames in one message of the socket, while the windows of
  # the server permit them. The specification has no size of a frame: the
  # frames of one stream with no frame of the client between them are one
  # step of the specification. The client sends a WINDOW_UPDATE frame for
  # the connection after the frame that makes its window low: the frames to
  # that frame are one step, and the frames after it are a second step.
  defp run({:burst, name, count}, state) do
    model = SpecModel.to_map(state.model)

    count =
      if model["server"][name] == "open" do
        [model["left"][name], model["peer"][name], model["peerConn"]]
        |> Enum.map(&div(&1, @frame))
        |> Enum.min()
        |> min(count)
      else
        0
      end

    low = div(model["recvConn"] - div(@conn_window, 2) + @frame - 1, @frame)

    steps =
      for frames <- [min(count, low), count - min(count, low)],
          frames > 0,
          do: {frames * @frame, 0}

    if count == 0,
      do: state,
      else: server_data(state, name, List.duplicate({@frame, 0}, count), steps)
  end

  # The last bytes of a body that are less than a frame.
  defp run({:finish, name}, state) do
    left = SpecModel.get(state.model, "left")[name]

    if left in 1..@frame and SpecModel.enabled?(state.model, "ServerData", [name, left, 0]),
      do: server_data(state, name, [{left, 0}], [{left, 0}]),
      else: state
  end

  # The server sends more than the window of the stream: the request gets
  # the error, and the stream gets a RST_STREAM frame.
  defp run({:over, name, extra}, state) do
    size = SpecModel.get(state.model, "recv")[name] + extra

    if size <= @frame and SpecModel.enabled?(state.model, "ServerOver", [name, size]) do
      {ref, id} = Map.fetch!(state.streams, name)
      frame = {:data, id, binary_part(@bytes, 0, size), false, nil}
      assert {:ok, conn, events} = push(state.conn, [frame])
      assert [{:error, ^ref, {:http2, {:flow_control_error, _text}}}] = events
      {state, frames} = advance(%{state | conn: conn}, "ServerOver", [name, size])
      assert List.last(frames) == {:rst_stream, id, :flow_control_error}
      state
    else
      state
    end
  end

  # The reader takes bytes of the request. The request is only in the
  # specification: a credit message goes to the connection at `:take`.
  defp run({:read, name, eighths}, state) do
    size = div(SpecModel.get(state.model, "held")[name] * eighths, 8)

    if size > 0 and SpecModel.enabled?(state.model, "Read", [name, size]),
      do: %{state | model: SpecModel.step!(state.model, "Read", [name, size])},
      else: state
  end

  defp run({:cancel, name}, state) do
    if SpecModel.enabled?(state.model, "Cancel", [name]),
      do: %{state | model: SpecModel.step!(state.model, "Cancel", [name])},
      else: state
  end

  # The connection handles the next message of a request.
  defp run(:take, state) do
    case SpecModel.get(state.model, "mail") do
      [] ->
        state

      [%{"type" => "credit", "stream" => name, "size" => size} | _rest] ->
        {ref, _id} = Map.fetch!(state.streams, name)
        assert {:ok, conn} = HTTP2.credit(state.conn, ref, size)
        {state, _frames} = advance(%{state | conn: conn}, "Take", [])
        state

      [%{"type" => "cancel", "stream" => name} | _rest] ->
        {ref, id} = Map.fetch!(state.streams, name)
        live? = live?(state, name)
        assert {:ok, conn} = HTTP2.cancel_request(state.conn, ref)
        {state, frames} = advance(%{state | conn: conn}, "Take", [])
        assert frames == if(live?, do: [{:rst_stream, id, :cancel}], else: [])
        state
    end
  end

  # The server reads a frame of the client: it sends nothing.
  defp run(:server_read, state) do
    if SpecModel.enabled?(state.model, "ServerRead"),
      do: %{state | model: SpecModel.step!(state.model, "ServerRead")},
      else: state
  end

  # DATA frames of one stream in one message of the socket. A frame has
  # the bytes of the body, and the bytes that its padding uses in the
  # windows. The frame with the last byte of the body ends the stream.
  # `steps` are the same bytes as steps of the specification.
  defp server_data(state, name, sizes, steps) do
    {ref, id} = Map.fetch!(state.streams, name)
    live? = live?(state, name)
    left = SpecModel.get(state.model, "left")[name]

    {_left, frames} =
      Enum.reduce(sizes, {left, []}, fn {body, padding}, {left, frames} ->
        # The field Pad Length is one byte of the padding.
        field = if padding == 0, do: nil, else: padding - 1
        {left - body, [{:data, id, binary_part(@bytes, 0, body), left == body, field} | frames]}
      end)

    frames = :lists.reverse(frames)
    assert {:ok, conn, events} = push(state.conn, frames)

    expected =
      for {:data, _id, data, fin?, _padding} <- frames,
          event <- [{:data, ref, data}] ++ if(fin?, do: [{:done, ref}], else: []),
          do: event

    assert events == if(live?, do: expected, else: [])

    model =
      Enum.reduce(steps, state.model, fn {body, padding}, model ->
        SpecModel.step!(model, "ServerData", [name, body, padding])
      end)

    state = %{state | conn: conn}
    assert_sent(state, added(state.model, model))
    %{state | model: model}
  end

  # Does the action on the specification. The frames that the
  # specification adds to the wire are the next frames of the client.
  defp advance(state, action, arguments) do
    model = SpecModel.step!(state.model, action, arguments)
    frames = assert_sent(state, added(state.model, model))
    {%{state | model: model}, frames}
  end

  # The frames that a step added to the wire. `ServerRead` takes no frame
  # in these steps.
  defp added(before, model),
    do: Enum.drop(SpecModel.get(model, "wire"), length(SpecModel.get(before, "wire")))

  defp assert_sent(state, items) do
    frames = sent(state.server, length(items))
    assert Enum.map(frames, &wire_frame/1) == Enum.map(items, &wire_frame(&1, state))
    frames
  end

  # A frame of the client in the form of the specification.
  defp wire_frame({:rst_stream, id, _code}), do: {"reset", id, 0}
  defp wire_frame({:window_update, id, increment}), do: {"update", id, increment}

  defp wire_frame(%{"type" => type, "stream" => "connection", "size" => size}, _state),
    do: {type, 0, size}

  defp wire_frame(%{"type" => type, "stream" => name, "size" => size}, state),
    do: {type, state.streams |> Map.fetch!(name) |> elem(1), size}

  defp live?(state, name), do: SpecModel.get(state.model, "conn")[name] == "open"

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(%{conn: conn} = state) do
    model = SpecModel.to_map(state.model)
    assert conn.state == :open
    assert conn.receive_window == model["recvConn"]

    for {name, {_ref, id}} <- state.streams do
      assert_same_stream(conn, model, name, id)
      # HeldBounded.
      assert model["held"][name] <= @window
    end

    assert HTTP2.open_request_count(conn) == Enum.count(model["conn"], &(elem(&1, 1) == "open"))
  end

  defp assert_same_stream(conn, model, name, id) do
    case model["conn"][name] do
      "open" ->
        assert conn.streams[id].receive_window == model["recv"][name]
        if model["request"][name] == "open", do: assert_window_agrees(model, name)

      "closed" ->
        refute is_map_key(conn.streams, id)
    end
  end

  # WindowAgrees.
  defp assert_window_agrees(model, name) do
    credit =
      for %{"type" => "credit", "stream" => ^name, "size" => size} <- model["mail"], do: size

    assert model["recv"][name] + model["held"][name] + model["taken"][name] +
             Enum.sum(credit) == @window
  end
end
