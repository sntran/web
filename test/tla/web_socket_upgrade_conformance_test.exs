defmodule Web.TLA.WebSocketUpgradeConformanceTest do
  # Compares the upgrade of the connection of a request with the specification
  # `tla/WebSocketUpgrade.tla`.
  #
  # The engine of the socket (E), the watcher of the exchange (W), and the
  # process of the handler are real. Two processes of the test are the server,
  # as Cowboy: R, which has the functions of the process of the plug, and P,
  # the process of the connection, which calls the real callbacks of
  # `Web.Internal.WebSocket.Server`. The test makes a random list of commands,
  # and does each one on the real processes and on the specification. Then it
  # compares the state of E, the process that each of E and W monitors, and the
  # signal of the request.
  #
  # The time for the upgrade is a command: the test sends the message of the
  # timer.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortSignal
  alias Web.DOMException
  alias Web.Internal.FetchEvent
  alias Web.Internal.WebSocket.Server
  alias Web.Request
  alias Web.Test.Poll
  alias Web.Test.SpecModel
  alias Web.Test.WebSock
  alias Web.WebSocket

  # The commands, and their actions. Most lists have the usual sequence, with
  # one different command at a random place.
  @actions %{
    tell_watcher: "TellWatcher",
    tell_engine: "TellEngine",
    plug_fails: "PlugFails",
    switch: "Switch",
    plug_stops: "PlugStops",
    open: "Open",
    client_closes: "ClientCloses",
    client_gone: "ClientGone",
    connection_killed: "ConnectionKilled",
    time: "UpgradeTime",
    handler_closes: "HandlerCloses"
  }

  @usual [:tell_watcher, :tell_engine, :switch, :open]
  @others Map.keys(@actions) -- @usual

  # The steps that the processes do with no command.
  @internal [
    {"EngineTakesPlug", []},
    {"EngineTakesConnection", []},
    {"EngineSeesStop", []},
    {"EngineDown", []},
    {"WatcherTakesPlug", []},
    {"WatcherTakesEngine", []},
    {"WatcherTakesConnection", []},
    {"WatcherSeesStop", []}
  ]

  defp commands do
    bind(list_of(member_of(@others), max_length: 4), fn others ->
      map(list_of(integer(0..8), length: length(others)), fn places ->
        others |> Enum.zip(places) |> Enum.reduce(@usual, &insert/2)
      end)
    end)
  end

  defp insert({command, place}, commands), do: List.insert_at(commands, place, command)

  property "the exchange goes to the connection as the specification permits" do
    check all(commands <- commands(), max_runs: 150) do
      system = start_system()

      try do
        model = SpecModel.start("WebSocketUpgrade")
        assert_same_state(model, system, :start)
        Enum.reduce(commands, model, &run(&1, &2, system))
      after
        for pid <- [system.r, system.p, system.h], do: Process.exit(pid, :kill)
      end
    end
  end

  # The specification permits it: the messages of two processes have no
  # sequence. The runtime gives this sequence only seldom.
  test "the notice of the engine can come before the notice of the plug" do
    system = start_system()
    :ok = FetchEvent.opened({system.w, system.event.exchange}, system.p)
    for command <- [:tell_watcher, :tell_engine, :plug_stops], do: do_command(command, system)
    monitor = Process.monitor(system.r)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}

    # W answers a call after the messages before it.
    assert Poll.eventually(fn ->
             Process.info(system.w, :message_queue_len) == {:message_queue_len, 0}
           end)

    assert watcher_state(system) == "connection"

    # The process of the handler gets no message: it stays in hibernation.
    assert Process.info(system.h, :messages) == {:messages, []}

    for pid <- [system.p, system.h], do: Process.exit(pid, :kill)
  end

  defp run(command, model, system) do
    action = Map.fetch!(@actions, command)

    if SpecModel.enabled?(model, action) do
      do_command(command, system)
      model = model |> SpecModel.step!(action) |> SpecModel.settle(@internal)
      assert_same_state(model, system, command)
      model
    else
      # The timer of the upgrade can send its message at the time of the open.
      if command == :time and SpecModel.get(model, "e") == "open" do
        do_command(:time, system)
        assert_same_state(model, system, command)
      end

      model
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  defp start_system do
    test = self()
    r = spawn(fn -> plug(test) end)
    p = spawn(fn -> connection() end)
    assert_receive {:accepted, h, socket, signal}
    assert_receive {:upgrade, event, upgrade}

    %{r: r, p: p, e: socket.address, w: event.w, h: h, socket: socket, signal: signal}
    |> Map.merge(%{event: event, upgrade: upgrade})
  end

  # R: it starts the handler, as `Web.Internal.PlugExchange`, and then it does
  # the functions of the test.
  defp plug(test) do
    event =
      FetchEvent.start(%{
        handler: fn request, _event ->
          socket = WebSocket.new(request)
          send(test, {:accepted, self(), socket, request.signal})
          socket
        end,
        request: fn signal, {_w, exchange} ->
          request =
            Request.new("http://localhost/", headers: WebSock.headers(), signal: signal)

          %{request | upgrade: {exchange, :"HTTP/1.1", self(), []}}
        end,
        info: %{},
        head: & &1,
        context: FetchEvent.context()
      })

    %{exchange: exchange} = event
    receive do: ({^exchange, :upgrade, upgrade} -> send(test, {:upgrade, event, upgrade}))
    work()
  end

  defp work do
    receive do
      {:do, fun} ->
        fun.()
        work()
    end
  end

  # P: a server with the callbacks of the library.
  defp connection do
    receive do: ({:open, state} -> state |> Server.init() |> serve())
  end

  defp serve({:ok, state}) do
    receive do
      {:finish, reason} -> Server.terminate(reason, state)
      message -> message |> Server.handle_info(state) |> serve()
    end
  end

  defp serve({:stop, :normal, _detail, state}), do: Server.terminate(:normal, state)

  # ---------------------------------------------------------------------------
  # The commands
  # ---------------------------------------------------------------------------

  defp do_command(:tell_watcher, %{event: event, e: engine} = system),
    do: in_plug(system, fn -> FetchEvent.upgraded(event, engine) end)

  defp do_command(:tell_engine, %{p: p} = system),
    do: in_plug(system, fn -> tell_engine(system, {:upgrade, p}) end)

  defp do_command(:plug_fails, system) do
    in_plug(system, fn ->
      tell_engine(system, :failed)
      FetchEvent.stop(system.event, {:abort, DOMException.abort_error()})
      exit(:normal)
    end)
  end

  defp do_command(stop, system) when stop in [:switch, :plug_stops],
    do: in_plug(system, fn -> exit(:normal) end)

  defp do_command(:open, %{p: p, upgrade: upgrade, event: event}),
    do: send(p, {:open, Server.new(upgrade, event)})

  defp do_command(:client_closes, %{p: p}), do: send(p, {:finish, :remote})
  defp do_command(:client_gone, %{p: p}), do: send(p, {:finish, {:error, :closed}})
  defp do_command(:connection_killed, %{p: p}), do: Process.exit(p, :kill)
  defp do_command(:time, system), do: tell_engine(system, :failed)
  defp do_command(:handler_closes, %{socket: socket}), do: WebSocket.close(socket)

  defp in_plug(%{r: r}, fun), do: send(r, {:do, fun})

  defp tell_engine(%{upgrade: upgrade}, message),
    do: send(upgrade.engine, {upgrade.ref, message})

  # ---------------------------------------------------------------------------
  # The states
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system, command) do
    expected = SpecModel.to_map(model)

    same? = fn ->
      expected == Map.merge(expected, real_state(system))
    end

    assert Poll.eventually(same?),
           "after #{command}, the specification has #{inspect(expected)}, " <>
             "and the processes have #{inspect(real_state(system))}"
  end

  # The words of the specification.
  defp real_state(system) do
    %{
      "e" => engine_state(system),
      "w" => watcher_state(system),
      "aborted" => AbortSignal.aborted?(system.signal)
    }
  end

  defp engine_state(%{e: engine, r: r, p: p}) do
    case :sys.get_state(engine) do
      %{phase: :connecting, conn: %{socket: ^r}} -> "connecting"
      %{phase: :connecting, conn: %{socket: ^p}} -> "moving"
      %{phase: :open, conn: %{socket: ^p}} -> "open"
      %{phase: :closed} -> "stopped"
    end
  catch
    :exit, _reason -> "stopped"
  end

  # W monitors H also. It stops after the end of the exchange, with H.
  defp watcher_state(%{w: w, r: r, e: e, p: p}) do
    case Process.info(w, :monitors) do
      {:monitors, monitors} ->
        monitored(monitors, %{r => "plug", e => "engine", p => "connection"})

      nil ->
        "ended"
    end
  end

  defp monitored(monitors, names),
    do: Enum.find_value(monitors, "none", fn {:process, pid} -> names[pid] end)
end
