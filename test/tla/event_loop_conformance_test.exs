defmodule Web.TLA.EventLoopConformanceTest do
  # Compares the tasks of a real `Web.WebSocket` and the event loop of its
  # global object with the specification `tla/EventLoop.tla`.
  #
  # A relay process is the event loop: it sends each message that it gets
  # to the test process, and it runs a task when the test tells it to. The
  # listeners send their events to the relay too: thus the test gets the
  # events of a task before message 3 of the task. A holder process makes
  # the socket. The first event is the response of the server (the event
  # `open`), and each next event is a frame of the server (an event
  # `message` with the number of the event).
  #
  # The test makes a random list of commands. It does each command on the
  # real system, and it does on the specification the steps that the real
  # system did: the number of the new tasks in message 3 comes from the
  # real engine. The engine queues the task of the next frame when no task
  # waits: then the test waits for message 1. Then the test compares the
  # tasks of the engine, the events, and the engine that runs or stopped.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.EventLoop
  alias Web.Test.Signals
  alias Web.Test.SpecModel
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket

  @constants {"MaxEvents = 3", "MaxEvents = 8"}

  # A message of the event loop comes at once: a time limit of 1 s fails a
  # wrong command fast. A stop of the engine waits for the closing
  # handshake.
  @notice 1_000
  @timeout 5_000

  defp command do
    frequency([
      {6, constant(:produce)},
      {5, constant(:run)},
      {1, constant(:holder_stop)},
      {1, constant(:loop_stop)}
    ])
  end

  property "the engine and the event loop do each step as the specification permits" do
    server = Server.start()

    check all(commands <- list_of(command(), max_length: 24), max_runs: 100) do
      system = start_system(server)

      try do
        model =
          "EventLoop"
          |> SpecModel.start(@constants)
          |> SpecModel.step!("AddListener")
          |> SpecModel.step!("ScriptEnd")

        Enum.reduce(commands, {model, system}, fn command, {model, system} ->
          {model, system} = run(command, model, system)
          assert_same_state(model, system, command)
          {model, system}
        end)
      after
        stop_system(system)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  defp start_system(server) do
    test = self()
    tag = make_ref()
    relay = spawn(fn -> relay(test, tag) end)

    holder =
      spawn(fn ->
        :ok = EventLoop.enter(relay)
        send(test, {tag, WebSocket.new(server.url <> "/loop")})

        receive do
          :stop -> :ok
        end
      end)

    socket =
      receive do
        {^tag, socket} -> socket
      end

    for type <- ["open", "message"] do
      WebSocket.add_event_listener(socket, type, fn event ->
        send(
          relay,
          {:event, if(event.type == "open", do: 1, else: String.to_integer(event.data))}
        )
      end)
    end

    assert_receive {:web_socket_request, conn, head}

    %{
      tag: tag,
      relay: relay,
      holder: holder,
      engine: socket.address,
      # The holder or the event loop stops the engine: see `Web.Test.Signals`.
      monitor: Signals.monitor(socket.address),
      conn: conn,
      head: head,
      events: [],
      alive: true
    }
  end

  # The event loop. It stops at the message `:stop`.
  defp relay(test, tag) do
    receive do
      {:run, engine} ->
        _ref = EventLoop.run(engine)
        relay(test, tag)

      {:web_task_done, ref, _count} = message ->
        Process.demonitor(ref, [:flush])
        send(test, {tag, message})
        relay(test, tag)

      :stop ->
        :ok

      message ->
        send(test, {tag, message})
        relay(test, tag)
    end
  end

  # The engine stops when its holder stopped and its connection closed. A
  # new monitor: the test can have the message of the first.
  defp stop_system(system) do
    send(system.holder, :stop)
    send(system.relay, :stop)
    :ok = Server.close_conn(system.conn)
    ref = Process.monitor(system.engine)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      @timeout -> flunk("the engine did not stop")
    end

    Process.demonitor(system.monitor, [:flush])
    flush(system.conn)
  end

  defp flush(conn) do
    receive do
      {:client_frame, ^conn, _frame} -> flush(conn)
      {:client_closed, ^conn} -> flush(conn)
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The commands
  # ---------------------------------------------------------------------------

  # The server gives the next event: the response, then the frames.
  defp run(:produce, model, system) do
    if SpecModel.enabled?(model, "Produce") do
      case SpecModel.get(model, "produced") do
        0 -> :ok = Server.send_bytes(system.conn, Server.response(system.head))
        n -> :ok = Server.send_bytes(system.conn, Server.frame(0x1, Integer.to_string(n + 1)))
      end

      model |> SpecModel.step!("Produce") |> decode(system)
    else
      {model, system}
    end
  end

  # The event loop runs the next task.
  defp run(:run, model, system) do
    if SpecModel.enabled?(model, "LoopRun") do
      send(system.relay, {:run, system.engine})
      {events, last} = task_end(system.tag, [])
      model = SpecModel.step!(model, "LoopRun")

      model =
        case last do
          {:web_task_done, _ref, count} -> SpecModel.step!(model, "EngineRun", [count])
          {:DOWN, _ref, :process, _pid, :noproc} -> SpecModel.step!(model, "RunAfterStop")
        end

      model
      |> SpecModel.step!("LoopReceive")
      |> decode(%{system | events: system.events ++ events})
    else
      {model, system}
    end
  end

  defp run(:holder_stop, model, system) do
    if SpecModel.enabled?(model, "HolderStop") do
      send(system.holder, :stop)
      model |> SpecModel.step!("HolderStop") |> engine_stop(system)
    else
      {model, system}
    end
  end

  defp run(:loop_stop, model, system) do
    if SpecModel.enabled?(model, "LoopStop") do
      send(system.relay, :stop)
      model |> SpecModel.step!("LoopStop") |> engine_stop(system)
    else
      {model, system}
    end
  end

  # The events of the task, and message 3, or the stop of the engine.
  defp task_end(tag, events) do
    assert_receive {^tag, message}, @notice

    case message do
      {:event, n} -> task_end(tag, [n | events])
      {:web_task_done, _ref, _count} -> {Enum.reverse(events), message}
      {:DOWN, _ref, :process, _pid, _reason} -> {Enum.reverse(events), message}
    end
  end

  # With no task that waits, the engine queues the task of the next event
  # that the server gave: it sends message 1.
  defp decode(model, system) do
    if SpecModel.get(model, "engine_up") and SpecModel.get(model, "queue") == [] and
         SpecModel.get(model, "produced") > SpecModel.get(model, "decoded") do
      tag = system.tag
      engine = system.engine
      assert_receive {^tag, {:web_task, ^engine}}, @notice
      model |> SpecModel.step!("Decode") |> SpecModel.step!("LoopReceive") |> decode(system)
    else
      {model, system}
    end
  end

  # The engine sees the stop of the holder or of the event loop. An engine
  # whose connection is open sends its close frame, and stops at the end of
  # the closing handshake.
  defp engine_stop(model, system) do
    if SpecModel.get(model, "engine_up") do
      if SpecModel.get(model, "produced") > 0 do
        conn = system.conn
        assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}, @timeout
        :ok = Server.send_bytes(conn, Server.frame(0x8, ""))
        :ok = Server.close_conn(conn)
      end

      ref = system.monitor
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, @timeout
      model = model |> SpecModel.step!("EngineSees") |> SpecModel.step!("EngineStop")
      {model, %{system | alive: false}}
    else
      {model, system}
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system, command) do
    message = "after #{inspect(command)}: #{inspect(SpecModel.to_map(model))}"
    assert system.events == SpecModel.get(model, "delivered"), message
    assert system.alive == SpecModel.get(model, "engine_up"), message

    if system.alive do
      tasks = :sys.get_state(system.engine).loop.tasks
      assert :queue.len(tasks) == length(SpecModel.get(model, "queue")), message
    end
  end
end
