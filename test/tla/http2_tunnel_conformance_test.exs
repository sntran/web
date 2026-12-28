defmodule Web.TLA.Http2TunnelConformanceTest do
  # Compares a tunnel of the extended CONNECT on the shared HTTP/2
  # connection, `Web.Dispatcher.HTTP.Tunnel` and the process
  # `Web.Dispatcher.HTTP.Multiplex`, with the specification
  # `tla/Http2Tunnel.tla`.
  #
  # The test process is the owner of the tunnel and the server: the server
  # is `Web.Test.HTTP2ScriptServer`, and it gives each frame of the client
  # to the test. The test makes a random list of steps of the owner and of
  # the server. It does each step on the real system and on the
  # specification. Then the process of the connection does the steps that
  # it does with no command (`settle/1`), and the test compares the
  # messages of the owner, the frames of the client, the stream, and the
  # windows. The specification has the numbers of the client.
  #
  # The process of the connection handles each message of the owner at
  # once, thus the messages of the owner do not wait in the specification.
  # The process of the owner does not stop: the unit tests of
  # `test/web/dispatcher/http_tunnel_test.exs` do that.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.Tunnel
  alias Web.Test.HTTP2ScriptServer, as: Server
  alias Web.Test.SpecModel

  @window 4_194_304
  @conn_window 16_777_216
  @frame 16_384
  # The window of the server for the data of the client: a write of 7
  # bytes waits for it.
  @initial 10
  # A body of two windows and a half: the window of the connection goes
  # back one time at least.
  @body 10_485_760

  @constants [
    {"Window = 1", "Window = #{@window}"},
    {"ConnWindow = 3", "ConnWindow = #{@conn_window}"},
    {"Initial = 1", "Initial = #{@initial}"},
    {"Step = 1", "Step = #{HTTP2.credit_step()}"},
    {"Body = 1", "Body = #{@body}"},
    {"Writes = 1", "Writes = 3"},
    {"Size = 1", "Size = 7"},
    {"Empty = FALSE", "Empty = TRUE"},
    {~s(Cancels = {"cancel", "down"}), ~s(Cancels = {"cancel"})}
  ]

  @bytes :binary.copy("d", @frame)

  # The steps of the process of the connection with no command.
  @process [
    {"Take", []},
    {"Start", []},
    {"Refuse", []},
    {"Flush", []},
    {"FlushEnd", []},
    {"Fail", []},
    {"Drop", []},
    {"Leave", []}
  ]

  # ---------------------------------------------------------------------------
  # The steps
  # ---------------------------------------------------------------------------

  defp command do
    frequency([
      {1, tuple({constant(:settings), member_of(["on", "off"])})},
      {12, constant(:server_read)},
      {3, tuple({constant(:respond), frequency([{5, constant(true)}, {1, constant(false)}])})},
      {6, tuple({constant(:burst), integer(1..300)})},
      {3, tuple({constant(:data), integer(1..@frame)})},
      {2, constant(:server_end)},
      {1, constant(:server_reset)},
      {1, constant(:goaway)},
      {1, constant(:close)},
      {6, constant(:write)},
      {8, tuple({constant(:read), integer(1..8)})},
      {2, constant(:finish)},
      {1, constant(:cancel)}
    ])
  end

  # Most runs start with a tunnel that the server opened.
  @open [{:settings, "on"}, :server_read, {:respond, true}]

  property "the tunnel does the steps that the specification permits" do
    check all(
            open? <- frequency([{4, constant(true)}, {1, constant(false)}]),
            commands <- list_of(command(), min_length: 5, max_length: 60),
            max_runs: 50
          ) do
      prefix = if open?, do: @open, else: []
      state = start() |> run_all(prefix ++ commands)
      finish(state)
    end
  end

  # The random steps come to these states only some times.
  test "the two sides end in the two sequences, with writes that wait for the window" do
    state = run_all(start(), [{:settings, "on"}, :server_read, {:respond, true}])
    state = run_all(state, [:write, :write, :server_read, :server_read, :server_read])
    state = run_all(state, [:server_end, :write, :write, :finish])
    state = run_all(state, List.duplicate(:server_read, 6))
    assert SpecModel.get(state.model, "stream") == "closed"
    assert SpecModel.get(state.model, "acks") == 4
    finish(state)

    state = run_all(start(), [{:settings, "on"}, :server_read, {:respond, true}, :finish])
    state = run_all(state, [{:burst, 10}, {:read, 8}, :server_read, :server_end])
    assert SpecModel.get(state.model, "stream") == "closed"
    finish(state)
  end

  test "a GOAWAY frame stops a tunnel that the server did not read, and keeps the other" do
    state = run_all(start(), [{:settings, "on"}, :goaway])
    assert SpecModel.get(state.model, "owner") == "ended"
    assert SpecModel.get(state.model, "proc") == "down"
    finish(state)

    state = run_all(start(), [{:settings, "on"}, :server_read, :goaway, {:respond, true}])
    state = run_all(state, [:write, :server_read, {:burst, 5}, :finish, :server_end])
    assert SpecModel.get(state.model, "owner") == "ended"
    refute SpecModel.get(state.model, "failed")
    assert SpecModel.get(state.model, "proc") == "down"
    finish(state)
  end

  test "a value 0 of the setting after the value 1 closes the connection" do
    state = run_all(start(), [{:settings, "on"}, :server_read, {:respond, true}])
    state = run_all(state, [{:burst, 3}, {:settings, "off"}])
    assert SpecModel.get(state.model, "failed")
    assert SpecModel.get(state.model, "proc") == "down"
    finish(state)
  end

  test "a status that is not 2xx closes the stream, and its body counts for the connection" do
    state = run_all(start(), [{:settings, "on"}, :server_read, {:respond, false}])
    state = run_all(state, [{:burst, 256}, :server_read, :server_read])
    assert SpecModel.get(state.model, "owner") == "ended"
    assert SpecModel.get(state.model, "recvConn") == @conn_window - @window
    finish(state)
  end

  test "the owner holds one window, and its credit opens it again" do
    state = run_all(start(), [{:settings, "on"}, :server_read, {:respond, true}])
    state = run_all(state, [{:burst, 300}, {:burst, 300}, {:read, 4}, {:read, 8}])
    assert SpecModel.get(state.model, "recv") == @window
    state = run_all(state, [:server_read, :server_read, {:burst, 300}, :cancel, :server_read])
    assert SpecModel.get(state.model, "owner") == "cancelled"
    finish(state)
  end

  defp run_all(state, commands) do
    Enum.reduce(commands, state, fn command, state ->
      state = state |> run(command) |> settle()
      assert_same_state(state)
      state
    end)
  end

  # ---------------------------------------------------------------------------
  # The start and the end
  # ---------------------------------------------------------------------------

  # The server waits with its SETTINGS frame. The owner opens the tunnel:
  # the process of the connection starts, and sends its first frames.
  defp start do
    # A run that failed can leave its server: it stops, and its frames go
    # away.
    for server <- Process.get(:servers, []), do: stop_server(server)
    {server, port} = Server.start(:later)
    Process.put(:servers, [server])
    model = "Http2Tunnel" |> SpecModel.start(@constants) |> SpecModel.step!("Open")
    tunnel = Tunnel.open({:http, "localhost", port}, "/chat", "websocket", [])
    assert_receive {:frame, {:settings, _settings}}, 5_000
    assert_receive {:frame, {:window_update, 0, _increment}}, 5_000

    %{
      server: server,
      tunnel: tunnel,
      monitor: Process.monitor(tunnel.pid),
      down?: false,
      model: model,
      owner: %{"owner" => "waiting", "failed" => false, "acks" => 0, "held" => 0}
    }
  end

  # The client sent each frame of the wire of the specification, and no
  # other frame. Then the server stops. A process of the connection that
  # stopped closed its socket: the server has each frame of the client when
  # it sees the close.
  defp finish(state) do
    model = SpecModel.to_map(state.model)

    if model["conn"] != "closed" do
      if model["proc"] == "down", do: assert_receive(:client_closed, 5_000)
      frames = take_frames()
      assert Enum.map(frames, &item/1) == Enum.map(model["wire"], &{&1["type"], &1["size"]})
    end

    Tunnel.cancel(state.tunnel)
    stop_server(state.server)

    if not state.down? do
      pid = state.tunnel.pid
      monitor = state.monitor
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
    end

    receive do
      :client_closed -> :ok
    after
      0 -> :ok
    end
  end

  # The server stops also by itself when the client closed its socket.
  defp stop_server(server) do
    Process.unlink(server)
    monitor = Process.monitor(server)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^server, _reason}, 5_000
    _frames = take_frames()
    :ok
  end

  defp take_frames do
    receive do
      {:frame, frame} -> [frame | take_frames()]
    after
      0 -> []
    end
  end

  # ---------------------------------------------------------------------------
  # One step, on the real system and on the specification
  # ---------------------------------------------------------------------------

  # The first SETTINGS frame of the server, and the value 0 after the value
  # 1: a connection error.
  defp run(state, {:settings, value}) do
    with_action(state, "ServerSettings", [value], fn ->
      if SpecModel.get(state.model, "setting") == "none" do
        settings = [enable_connect_protocol: value == "on", initial_window_size: @initial]
        Server.frames(state.server, [{:settings, settings}, :settings_ack])
        assert_receive {:frame, :settings_ack}, 5_000
      else
        Server.frames(state.server, [{:settings, [enable_connect_protocol: false]}])
      end
    end)
  end

  # The server reads the next frame of the client. It gives the window of
  # the DATA of the client back at once.
  defp run(state, :server_read) do
    with_action(state, "ServerRead", [], fn ->
      [expected | _rest] = SpecModel.get(state.model, "wire")
      assert_receive {:frame, frame}, 5_000
      assert item(frame) == {expected["type"], expected["size"]}

      with {:data, 1, data, false, nil} <- frame,
           do: Server.frames(state.server, [{:window_update, 1, byte_size(data)}])
    end)
  end

  defp run(state, {:respond, ok?}) do
    status = if ok?, do: "200", else: "404"

    with_action(state, "ServerRespond", [ok?], fn ->
      Server.head(state.server, 1, [{":status", status}])
    end)
  end

  # Full DATA frames in one message, while the windows of the server permit
  # them. The client gives the window of the connection back after the
  # frame that makes it low: the frames to that frame are one step of the
  # specification, and the frames after it are a second step.
  defp run(state, {:burst, count}) do
    model = SpecModel.to_map(state.model)

    count =
      [model["left"], model["peerWin"], model["peerConn"]]
      |> Enum.map(&div(&1, @frame))
      |> Enum.min()
      |> min(count)

    low = div(model["recvConn"] - div(@conn_window, 2) + @frame - 1, @frame)

    steps =
      for frames <- [min(count, low), count - min(count, low)], frames > 0, do: frames * @frame

    if count > 0 and SpecModel.enabled?(state.model, "ServerData", [hd(steps)]) do
      Server.frames(state.server, List.duplicate({:data, 1, @bytes, false, nil}, count))
      model = Enum.reduce(steps, state.model, &SpecModel.step!(&2, "ServerData", [&1]))
      %{state | model: model}
    else
      state
    end
  end

  defp run(state, {:data, size}) do
    model = SpecModel.to_map(state.model)
    size = Enum.min([size, model["left"], model["peerWin"], model["peerConn"]])

    if size > 0 do
      with_action(state, "ServerData", [size], fn ->
        Server.frames(state.server, [{:data, 1, binary_part(@bytes, 0, size), false, nil}])
      end)
    else
      state
    end
  end

  defp run(state, :server_end) do
    with_action(state, "ServerEnd", [], fn ->
      Server.frames(state.server, [{:data, 1, "", true, nil}])
    end)
  end

  defp run(state, :server_reset) do
    with_action(state, "ServerReset", [], fn ->
      Server.frames(state.server, [{:rst_stream, 1, :cancel}])
    end)
  end

  # The GOAWAY frame includes the tunnel when the server read its CONNECT.
  # The first frame of the server is its SETTINGS frame (RFC 9113, section
  # 3.4).
  defp run(state, :goaway) do
    model = SpecModel.to_map(state.model)
    last = if model["peer"] == "idle", do: 0, else: 1

    if model["setting"] == "none" do
      state
    else
      with_action(state, "ServerGoaway", [], fn ->
        Server.frames(state.server, [{:goaway, last, :no_error, ""}])
      end)
    end
  end

  # The socket closes: the frames on their way go away.
  defp run(state, :close) do
    with_action(state, "ServerClose", [], fn -> stop_server(state.server) end)
  end

  defp run(state, :write) do
    model = SpecModel.to_map(state.model)

    with_action(state, "Write", [], fn ->
      size = if model["writes"] < 3, do: 7, else: 0
      Tunnel.write(state.tunnel, :binary.copy("w", size))
    end)
  end

  # The owner takes bytes. The credit goes to the process of the
  # connection only while the tunnel is open for the owner.
  defp run(state, {:read, eighths}) do
    model = SpecModel.to_map(state.model)
    read(state, div(model["held"] * eighths, 8), model["owner"] == "open")
  end

  defp run(state, :finish) do
    with_action(state, "Finish", [], fn -> Tunnel.finish(state.tunnel) end)
  end

  defp run(state, :cancel) do
    if SpecModel.enabled?(state.model, "Cancel", ["cancel"]) do
      Tunnel.cancel(state.tunnel)
      model = SpecModel.step!(state.model, "Cancel", ["cancel"])
      owner = %{state.owner | "owner" => "cancelled", "held" => 0}
      %{state | model: model, owner: owner}
    else
      state
    end
  end

  defp read(state, 0, _open?), do: state

  defp read(state, size, open?) do
    state =
      with_action(state, "Read", [size], fn ->
        if open?, do: Tunnel.credit(state.tunnel, size)
      end)

    put_in(state.owner["held"], state.owner["held"] - size)
  end

  # Does the step on the real system when the specification permits it.
  defp with_action(state, action, arguments, fun) do
    if SpecModel.enabled?(state.model, action, arguments) do
      fun.()
      %{state | model: SpecModel.step!(state.model, action, arguments)}
    else
      state
    end
  end

  # The process of the connection handles each message and each frame:
  # the specification does the steps of the process with no command. The
  # owner then has each message of the process, and the server has each
  # frame of the client.
  defp settle(state) do
    model = SpecModel.settle(state.model, @process)

    state =
      cond do
        # The server sent no frame: the first frame is its SETTINGS frame.
        SpecModel.get(model, "proc") == "up" and SpecModel.get(model, "setting") == "none" ->
          _state = :sys.get_state(state.tunnel.pid)
          state

        SpecModel.get(model, "proc") == "up" ->
          Server.ping(state.server)
          _state = :sys.get_state(state.tunnel.pid)
          Server.ping(state.server)
          state

        state.down? ->
          state

        true ->
          pid = state.tunnel.pid
          monitor = state.monitor
          assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
          %{state | down?: true}
      end

    %{state | model: model, owner: messages(state.owner, state.tunnel.tag)}
  end

  # The messages of the tunnel, in the form of the variables of the owner.
  defp messages(owner, tag) do
    receive do
      {^tag, {:response, status, _headers}} when status in 200..299 ->
        messages(%{owner | "owner" => "open"}, tag)

      {^tag, {:response, _status, _headers}} ->
        messages(%{owner | "owner" => "ended"}, tag)

      {^tag, {:data, data}} ->
        messages(%{owner | "held" => owner["held"] + byte_size(data)}, tag)

      {^tag, :sent} ->
        messages(%{owner | "acks" => owner["acks"] + 1}, tag)

      {^tag, :end} ->
        messages(owner, tag)

      {^tag, {:error, _reason}} ->
        messages(%{owner | "owner" => "ended", "failed" => true}, tag)

      {:DOWN, ^tag, :process, _pid, :normal} ->
        messages(%{owner | "owner" => "ended"}, tag)
    after
      0 -> owner
    end
  end

  # A frame of the client in the form of the specification.
  defp item({:headers, 1, _block, false, true, nil, nil}), do: {"connect", 0}
  defp item({:data, 1, "", true, nil}), do: {"end", 0}
  defp item({:data, 1, data, false, nil}), do: {"data", byte_size(data)}
  defp item({:rst_stream, 1, _code}), do: {"reset", 0}
  defp item({:window_update, 1, increment}), do: {"update", increment}
  defp item({:window_update, 0, increment}), do: {"update_conn", increment}

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(state) do
    model = SpecModel.to_map(state.model)
    assert state.owner == Map.take(model, ["owner", "failed", "acks", "held"])
    # HeldBounded, and NoLateMessage.
    assert model["held"] <= @window
    refute model["late"]

    if model["proc"] == "up" do
      mux = :sys.get_state(state.tunnel.pid)
      entry = mux.entries[state.tunnel.tag]
      assert mux.conn.receive_window == model["recvConn"]
      assert_same_stream(model, entry, mux.conn.streams[1])
    end
  end

  defp assert_same_stream(%{"stream" => stream} = model, entry, conn_stream)
       when stream in ["connect", "open", "remote", "local"] do
    state =
      case stream do
        "remote" -> :half_closed_remote
        "local" -> :half_closed_local
        _open -> :open
      end

    assert conn_stream.state == state
    assert conn_stream.receive_window == model["recv"]
    assert conn_stream.send_window == model["send"]
    assert entry.body_end == String.to_existing_atom(model["fin"])

    waiting =
      if entry.ack?,
        do: [byte_size(entry.pending) | Enum.map(:queue.to_list(entry.writes), &byte_size/1)],
        else: []

    assert waiting == model["queue"]
  end

  defp assert_same_stream(%{"stream" => "queued"}, entry, nil) do
    assert entry.request_ref == nil
  end

  defp assert_same_stream(_model, nil, nil), do: :ok
end
