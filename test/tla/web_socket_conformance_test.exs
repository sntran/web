defmodule Web.TLA.WebSocketConformanceTest do
  # Compares the real `Web.WebSocket` with the specification
  # `tla/WebSocket.tla`.
  #
  # The test makes a random list of commands. It does each command on a real
  # socket, with the scripted server of `Web.TestWebSocketServer`, and on the
  # specification. Then it lets the specification do the steps that the
  # engine and its writer do with no command, and waits for the events, the
  # frames of the client, and the stop that the specification gave. Then it
  # compares the ready state, `bufferedAmount`, the state of the engine
  # (also its pong), the events, and the frames of the client.
  #
  # The timers of the engine are commands: the test sends the message of
  # the timer, and does not wait for time.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Test.SpecModel
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket

  @constants [
    {"MaxFrames = 2", "MaxFrames = 1000"},
    {"MaxSends = 1", "MaxSends = 1000"},
    {"Forge = FALSE", "Forge = TRUE"}
  ]

  # The steps that the engine and the writer do with no command.
  @internal [
    {"Opened", []},
    {"Refused", []},
    {"ReadFrame", []},
    {"HandleInbox", []},
    {"WriterStep", []},
    {"HandleFlush", []},
    {"HandlePongDone", []},
    {"HandleHolderDown", []}
  ]

  @frames %{
    "msg" => {0x1, "m"},
    "ping" => {0x9, "p"},
    "close" => {0x8, <<1000::16>>},
    "bad" => {0x3, ""}
  }
  @opcodes %{0x1 => "msg", 0xA => "pong", 0x8 => "close"}

  defp command do
    frequency([
      {2, constant(:accept)},
      {1, constant(:refuse)},
      {4, tuple({constant(:frame), member_of(["msg", "ping"])})},
      {2, tuple({constant(:frame), constant("close")})},
      {1, tuple({constant(:frame), constant("bad")})},
      {1, constant(:big)},
      {2, constant(:eof)},
      {3, constant(:send)},
      {2, constant(:close)},
      {2, constant(:timer)},
      {1, constant(:holder_stop)},
      {1, constant(:forge)}
    ])
  end

  property "the socket does each step as the specification permits" do
    server = Server.start()

    check all(commands <- list_of(command(), max_length: 15), max_runs: 100) do
      system = start_system(server.url)

      try do
        model = SpecModel.start("WebSocket", @constants)

        Enum.reduce([:accept | commands], {model, system}, fn command, {model, system} ->
          step(command, model, system)
        end)
      after
        stop_system(system)
      end
    end
  end

  defp step(command, model, system) do
    model = command |> run(model, system) |> SpecModel.settle(@internal)
    system = sync(system, model)
    assert_same_state(model, system, command)
    {model, system}
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  # A holder process makes the socket. The test process adds the listeners,
  # and gets each event.
  defp start_system(url) do
    test = self()
    run = make_ref()

    holder =
      spawn(fn ->
        send(test, {run, WebSocket.new(url)})

        receive do
          :stop -> :ok
        end
      end)

    socket =
      receive do
        {^run, socket} -> socket
      end

    for type <- ["open", "message", "error", "close"] do
      WebSocket.add_event_listener(socket, type, fn event ->
        send(test, {run, :event, type, Map.get(event, :was_clean, false)})
      end)
    end

    assert_receive {:web_socket_request, conn, head}

    %{
      run: run,
      holder: holder,
      socket: socket,
      writer: :sys.get_state(socket.address).conn.pid,
      monitor: Process.monitor(socket.address),
      conn: conn,
      head: head,
      events: [],
      clean: false,
      sent: [],
      alive: true
    }
  end

  # The engine stops at the close of the connection. The message :DOWN
  # can be in the mailbox, or a step got it.
  defp stop_system(system) do
    send(system.holder, :stop)
    ref = system.monitor

    if Process.alive?(system.socket.address) do
      Server.close_conn(system.conn)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    end

    Process.demonitor(ref, [:flush])
    flush_server(system.conn)
  end

  defp flush_server(conn) do
    receive do
      {:client_frame, ^conn, _frame} -> flush_server(conn)
      {:client_closed, ^conn} -> flush_server(conn)
    after
      0 -> :ok
    end
  end

  defp run(:accept, model, system) do
    if_enabled(model, "ServerAnswer", ["accept"], fn ->
      server_send(system, Server.response(system.head))
    end)
  end

  defp run(:refuse, model, system) do
    if_enabled(model, "ServerAnswer", ["refuse"], fn ->
      Server.send_bytes(system.conn, "HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n")
    end)
  end

  defp run({:frame, frame}, model, system) do
    {opcode, payload} = Map.fetch!(@frames, frame)

    if_enabled(model, "ServerSends", [frame], fn ->
      server_send(system, Server.frame(opcode, payload))
    end)
  end

  # The header of a frame of 2^62 bytes, larger than the default limit of a
  # message: a frame "bad" of the specification.
  defp run(:big, model, system) do
    if_enabled(model, "ServerSends", ["bad"], fn ->
      server_send(system, <<0x82, 127, 0::1, 2 ** 62::63>>)
    end)
  end

  defp run(:eof, model, system) do
    if_enabled(model, "ServerSends", ["eof"], fn -> Server.close_conn(system.conn) end)
  end

  defp run(:send, model, system) do
    if_enabled(model, "CallSend", [], fn -> :ok = WebSocket.send(system.socket, "x") end)
  end

  defp run(:close, model, system) do
    if_enabled(model, "CallClose", [], fn -> :ok = WebSocket.close(system.socket) end)
  end

  defp run(:timer, model, system) do
    if_enabled(model, "TimerFires", [], fn ->
      {timer, kind} = :sys.get_state(system.socket.address).timer
      send(system.socket.address, {:timeout, timer, kind})
    end)
  end

  # A process that has only the pid of the engine sends requests with no
  # cells of the handle, and messages of the stream and of the event loop
  # that the socket does not use. The call of `:sys.get_state/1` comes
  # after them: the engine took them.
  defp run(:forge, model, system) do
    if_enabled(model, "ForgeSend", [], fn ->
      engine = system.socket.address

      for message <- [
            {:send, 1, "x"},
            {:send, make_ref(), 1, "x"},
            {:send, system.socket.cells, 3, "x"},
            {:close, make_ref(), ""},
            {:fail, make_ref()},
            :fail,
            :hello
          ],
          do: GenServer.cast(engine, message)

      send(engine, {:web_run_task, make_ref()})
      send(engine, {:web_stream_pull, make_ref(), self()})
      catch_exit(GenServer.call(engine, :hello, 0))
      catch_exit(GenServer.call(engine, {:write, make_ref(), 1, "x"}, 0))
      _state = :sys.get_state(engine)
    end)
  catch
    # The engine stopped before: the specification has the step too.
    :exit, _reason -> SpecModel.step!(model, "ForgeSend", [])
  end

  # The engine gets the stop of the holder in its own time: the test waits
  # for it.
  defp run(:holder_stop, model, system) do
    if_enabled(model, "HolderStops", [], fn ->
      ref = Process.monitor(system.holder)
      send(system.holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      wait_holder_down(system.socket.address)
    end)
  end

  # The bytes that the server sent go to a count: see `wait_reads/1`.
  defp server_send(system, bytes) do
    key = {:server_bytes, system.run}
    Process.put(key, Process.get(key, 0) + IO.iodata_length(bytes))
    Server.send_bytes(system.conn, bytes)
  end

  defp wait_holder_down(engine) do
    case :sys.get_state(engine) do
      %{holder?: true} -> wait_holder_down(engine)
      _state -> :ok
    end
  catch
    # The engine stopped.
    :exit, _reason -> :ok
  end

  defp if_enabled(model, action, args, fun) do
    if SpecModel.enabled?(model, action, args) do
      fun.()
      SpecModel.step!(model, action, args)
    else
      model
    end
  end

  # Waits for the events, the frames of the client, and the stop that the
  # specification gave.
  defp sync(system, model) do
    wait_reads(system)
    system = receive_events(system, length(SpecModel.get(model, "events")))
    system = receive_frames(system, length(SpecModel.get(model, "sent")))

    cond do
      SpecModel.get(model, "phase") == "stopped" and system.alive ->
        ref = system.monitor
        assert_receive {:DOWN, ^ref, :process, _pid, :normal}
        %{system | alive: false}

      system.alive and SpecModel.get(model, "phase") == "open" ->
        wait_writer(system.writer)
        system

      true ->
        system
    end
  end

  # Waits until the engine read each byte of the server: the socket got
  # them (its count of received bytes), and the engine handled the message
  # of the socket (a call comes after it). A frame can change the state of
  # the engine with no event and no frame of the client.
  defp wait_reads(system) do
    engine = system.socket.address

    with %{conn: %{socket: socket}} when socket != nil <- :sys.get_state(engine),
         {:ok, [recv_oct: count]} <- :inet.getstat(socket, [:recv_oct]) do
      if count >= Process.get({:server_bytes, system.run}, 0),
        do: :sys.get_state(engine),
        else: wait_reads(system)
    end
  catch
    # The engine stopped.
    :exit, _reason -> :ok
  end

  defp receive_events(system, count) when length(system.events) >= count, do: system

  defp receive_events(system, count) do
    run = system.run
    assert_receive {^run, :event, type, clean}
    receive_events(%{system | events: system.events ++ [type], clean: clean}, count)
  end

  defp receive_frames(system, count) when length(system.sent) >= count, do: system

  defp receive_frames(system, count) do
    conn = system.conn
    assert_receive {:client_frame, ^conn, %{opcode: opcode}}
    receive_frames(%{system | sent: system.sent ++ [Map.fetch!(@opcodes, opcode)]}, count)
  end

  # The writer has no work: each frame left it, and `bufferedAmount` has
  # its value. A stopped writer has no work.
  defp wait_writer(pid) do
    case Process.info(pid, [:message_queue_len, :current_function]) do
      [message_queue_len: 0, current_function: {_module, :write_loop, 4}] -> :ok
      nil -> :ok
      _busy -> wait_writer(pid)
    end
  end

  # The state of the engine, after it did its work. A call to the process
  # comes after the step that it does now.
  defp engine_state(%{alive: false}), do: %{phase: "stopped"}

  defp engine_state(system) do
    state = :sys.get_state(system.socket.address)

    %{
      phase: Atom.to_string(state.phase),
      sent_close: state.sent_close,
      received_close: state.received_close != nil,
      failed: state.failed,
      timer: timer_kind(state.timer),
      holder_down: not state.holder?,
      pong: pong_kind(state.pong)
    }
  end

  defp pong_kind(nil), do: "none"
  defp pong_kind(:sent), do: "sent"
  defp pong_kind({:next, _payload}), do: "next"

  defp timer_kind(nil), do: "none"
  defp timer_kind({_ref, kind}), do: Atom.to_string(kind)

  defp ready(0), do: "connecting"
  defp ready(1), do: "open"
  defp ready(2), do: "closing"
  defp ready(3), do: "closed"

  defp assert_same_state(model, system, command) do
    engine = engine_state(system)
    run = system.run
    conn = system.conn
    refute_received {^run, :event, _type, _clean}
    refute_received {:client_frame, ^conn, _frame}

    expected = %{
      ready: SpecModel.get(model, "ready"),
      buffered: SpecModel.get(model, "buffered"),
      events: SpecModel.get(model, "events"),
      sent: SpecModel.get(model, "sent"),
      engine: model_engine(model, engine.phase)
    }

    actual = %{
      ready: ready(WebSocket.ready_state(system.socket)),
      buffered: WebSocket.buffered_amount(system.socket),
      events: system.events,
      sent: system.sent,
      engine: engine
    }

    assert actual == expected,
           "after #{inspect(command)}: #{inspect(actual)} != #{inspect(expected)}"

    if "close" in system.events do
      assert system.clean == SpecModel.get(model, "wasClean"), "after #{inspect(command)}"
    end
  end

  defp model_engine(model, "stopped"), do: %{phase: SpecModel.get(model, "phase")}

  defp model_engine(model, _phase) do
    %{
      phase: SpecModel.get(model, "phase"),
      sent_close: SpecModel.get(model, "sentClose"),
      received_close: SpecModel.get(model, "receivedClose"),
      failed: SpecModel.get(model, "failed"),
      timer: SpecModel.get(model, "timer"),
      holder_down: SpecModel.get(model, "holderDown"),
      pong: SpecModel.get(model, "pong")
    }
  end
end
