defmodule Web.TLA.SharedConnectionConformanceTest do
  # Compares the real shared HTTP/2 connection of an origin with the
  # specification `tla/SharedConnection.tla`, for its idle stop: see
  # `Web.Dispatcher.HTTP.Multiplex` and `Web.Dispatcher.HTTP.Exchange`.
  #
  # The test makes a random list of operations: a request starts, the
  # process of the connection is suspended or resumed, the idle time of the
  # connection ends, and the server answers or refuses a stream. The
  # server is the test: see `Web.Test.HTTP2ScriptServer`. The test does
  # each operation on the real system and on the specification, and it
  # compares the two states.
  #
  # The idle time is long: the test ends the timer of the connection
  # itself, with the message of the timer. While the process of the
  # connection is suspended, the messages of the requests and of the timer
  # stay in its mailbox in the sequence of the test. Thus the stop can come
  # before a request that found the connection in the registry: the race
  # of the specification. A trace of the calls of the process of each
  # connection tells the test which requests it took. No test waits for a
  # time.
  #
  # The test changes the settings of the application, thus it does not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Test.HTTP2ScriptServer, as: Server
  alias Web.Test.SpecModel

  @moduletag capture_log: true

  @requests ["r1", "r2", "r3", "r4", "r5", "r6"]
  # The requests with a body from a stream. The others are GET requests.
  @stream_bodies ["r5", "r6"]
  @max_streams 2
  @max_conns 6
  @max_refusals 2

  @constants [
    {~s(Requests = {"r1", "r2"}), ~s(Requests = {"r1", "r2", "r3", "r4", "r5", "r6"})},
    {"StreamBodies = {}", ~s(StreamBodies = {"r5", "r6"})},
    {"MaxStreams = 1", "MaxStreams = #{@max_streams}"},
    {"MaxConns = 2", "MaxConns = #{@max_conns}"},
    {"MaxRefusals = 1", "MaxRefusals = #{@max_refusals}"}
  ]

  # The test ends the timer itself.
  @long 600_000

  setup do
    on_exit(&restart_pools/0)
    set_env(:http_protocols, [:http2])
    set_env(:pool_idle_timeout, @long)
    set_env(:refused_retry_delay, 0)
    restart_pools()
    :ok
  end

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # `:respond` and `:refuse` select one of the streams that are open. A
  # race is a list of operations: the message of the timer, and then the
  # messages of requests, wait in the mailbox of the suspended process.
  defp command do
    request = member_of(@requests)

    frequency([
      {4, tuple({constant(:submit), request})},
      {2, constant(:suspend)},
      {2, constant(:resume)},
      {3, constant(:idle)},
      {4, tuple({constant(:respond), integer(0..3)})},
      {1, tuple({constant(:refuse), integer(0..3)})},
      {2, map(list_of(request, min_length: 1, max_length: 3), &race/1)}
    ])
  end

  defp race(names), do: [:suspend, :idle] ++ Enum.map(names, &{:submit, &1}) ++ [:resume]

  property "the shared connection does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 30), max_runs: 60) do
      commands |> List.flatten() |> run_commands()
    end
  end

  # The race of the specification: the message of the timer comes before
  # the messages of two requests. The process of the connection stops, and
  # each request goes on a new connection, with no refusal that counts.
  # The body from a stream goes on the new connection.
  test "a request whose message comes after the idle stop goes on a new connection" do
    run_commands([
      :suspend,
      :idle,
      {:submit, "r1"},
      {:submit, "r5"},
      :resume,
      {:respond, 0},
      {:respond, 0}
    ])
  end

  # A request comes before the message of the timer: the message of the
  # timer finds no timer, and the connection stays.
  test "a request whose message comes before the message of the timer keeps the connection" do
    run_commands([:suspend, {:submit, "r2"}, :idle, :resume, {:respond, 0}])
  end

  # A refusal of the server counts after a new attempt of the idle stop:
  # the request has its 2 new attempts after a refusal.
  test "a request that went again after the idle stop has each new attempt after a refusal" do
    run_commands([
      :suspend,
      :idle,
      {:submit, "r1"},
      :resume,
      {:refuse, 0},
      {:refuse, 0},
      {:refuse, 0}
    ])
  end

  # The test keeps the last state of the real system in its dictionary, for
  # the end of a run that failed.
  defp run_commands(commands) do
    system = start_system()
    Process.put(:system, system)

    try do
      model = SpecModel.start("SharedConnection", @constants)
      assert_same_state(model, system)

      {model, system} =
        Enum.reduce(commands, {model, system}, fn command, {model, system} ->
          {model, system} = run(command, model, system)
          Process.put(:system, system)
          assert_same_state(model, system)
          {model, system}
        end)

      {model, system} = finish(model, system)
      Process.put(:system, system)
      assert_same_state(model, system)
      assert_reads(model, system)
    after
      stop_system(Process.delete(:system))
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  # A server, a trace of the requests that each new process of a connection
  # takes, and a first request: it opens the connection 0 of the
  # specification, and its response ends. Then the connection has no
  # stream, and its idle time runs.
  defp start_system do
    {server, port} =
      Server.start([max_concurrent_streams: @max_streams], connections: @max_conns + 1)

    Code.ensure_loaded!(Multiplex)
    session = :trace.session_create(:takes, self(), [])
    :trace.process(session, :new_processes, true, [:call])
    request = [{[{:request, :_, :_, :_}, :_], [], []}]
    1 = :trace.function(session, {Multiplex, :handle_info, 2}, request, [:local])

    system = %{
      server: server,
      port: port,
      session: session,
      origin: {:http, "localhost", port},
      base: "http://localhost:#{port}/",
      # The process of each connection of the specification, and its
      # monitor.
      muxes: %{},
      monitors: %{},
      suspended?: false,
      # The messages in the mailbox of a suspended process, in sequence.
      mailbox: [],
      promises: %{},
      # The frames of the client: the HPACK table of the connection, the
      # stream of each request, and the bodies.
      decoder: HPACK.decoder(),
      ids: %{},
      names: %{},
      heads: %{},
      bodies: %{},
      ends: %{},
      starts: %{},
      goaways: 0,
      closes: 0,
      # The pieces of each body from a stream that the request read.
      reads: %{}
    }

    promise = Web.fetch(system.base <> "warm")
    system = %{system | promises: %{"warm" => promise}}
    system = known_mux(system, 0, await_take(system, "warm"))
    system = pump_frames(system, &Map.has_key?(&1.ids, "warm"))
    Server.head(server, system.ids["warm"], [{":status", "200"}], true)
    assert %Web.Response{status: 200} = Web.await(promise)
    _state = :sys.get_state(system.muxes[0])
    system
  end

  defp stop_system(system) do
    for {_conn, mux} <- system.muxes, Process.alive?(mux) do
      :erlang.trace(mux, false, [:receive])
      if system.suspended?, do: :sys.resume(mux)
    end

    :trace.session_destroy(system.session)
    Server.stop(system.server)
    flush()
  end

  defp flush do
    receive do
      {:trace, _pid, _kind, _message} -> flush()
      {:read, _name, _chunk} -> flush()
      :client_closed -> flush()
    after
      0 -> :ok
    end
  end

  defp fetch_request(system, name) when name in @stream_bodies do
    test = self()
    body = Stream.map(["a", "b"], &tap(&1, fn chunk -> send(test, {:read, name, chunk}) end))
    Web.fetch(system.base <> name, method: "POST", body: body, duplex: "half")
  end

  defp fetch_request(system, name), do: Web.fetch(system.base <> name)

  # The process of a connection took the request of `name`: the trace of
  # its call. Returns that process.
  defp await_take(system, name) do
    pid = system.promises[name].pid
    message = {:request, pid, :_, :_}

    receive do
      {:trace, mux, :call, {Multiplex, :handle_info, [{:request, ^pid, _ref, _req}, _state]}} ->
        mux
    after
      5_000 -> flunk("no process of a connection took #{inspect(message)}")
    end
  end

  # The process of the connection `conn` of the specification.
  defp known_mux(system, conn, mux) do
    case system.muxes do
      %{^conn => known} ->
        assert known == mux
        system

      _new ->
        monitors = Map.put(system.monitors, mux, Process.monitor(mux))
        %{system | muxes: Map.put(system.muxes, conn, mux), monitors: monitors}
    end
  end

  # The real system is up to date: the process of the connection handled
  # each frame of the server and each message of the requests, and the test
  # has each frame that the client sent.
  defp settle(model, system) do
    if open?(model) do
      Server.ping(system.server)
      for {_name, promise} <- system.promises, do: Web.Promise.peek(promise)
      _state = :sys.get_state(current_mux(model, system))
      Server.ping(system.server)
    end

    drain(system)
  end

  # The messages from the server and from the bodies, in their sequence,
  # until `until` is true. The traces stay in the mailbox.
  defp pump_frames(system, until) do
    if until.(system),
      do: system,
      else: system |> next_message(5_000) |> pump_frames(until)
  end

  # Each message from the server and from the bodies that came.
  defp drain(system) do
    case next_message(system, 0) do
      nil -> system
      system -> drain(system)
    end
  end

  defp next_message(system, time) do
    receive do
      {:frame, _frame} = message -> handle(system, message)
      :client_closed = message -> handle(system, message)
      {:read, _name, _chunk} = message -> handle(system, message)
    after
      time -> if time == 0, do: nil, else: flunk("no frame of the client")
    end
  end

  defp handle(system, {:frame, {:headers, id, block, _end_stream?, true, _priority, _pad}}) do
    {:ok, fields, decoder} = HPACK.decode(block, system.decoder)
    {":path", "/" <> name} = List.keyfind(fields, ":path", 0)

    %{
      system
      | decoder: decoder,
        ids: Map.put(system.ids, name, id),
        names: Map.put(system.names, id, name),
        heads: Map.update(system.heads, name, 1, &(&1 + 1)),
        bodies: Map.put(system.bodies, name, ""),
        ends: Map.put(system.ends, name, false)
    }
  end

  defp handle(system, {:frame, {:data, id, data, end_stream?, _pad}}) do
    name = Map.fetch!(system.names, id)

    %{
      system
      | bodies: Map.update!(system.bodies, name, &(&1 <> data)),
        ends: Map.put(system.ends, name, end_stream?)
    }
  end

  # The client sends GOAWAY only at the idle stop. The last stream
  # identifier is 0: the client permits no push.
  defp handle(system, {:frame, {:goaway, last, code, debug}}) do
    assert {last, code, debug} == {0, :no_error, ""}
    %{system | goaways: system.goaways + 1}
  end

  defp handle(system, {:frame, _frame}), do: system

  # A new connection has a new HPACK table, and new stream identifiers.
  defp handle(system, :client_closed),
    do: %{system | closes: system.closes + 1, decoder: HPACK.decoder(), names: %{}}

  defp handle(system, {:read, name, chunk}),
    do: %{system | reads: Map.update(system.reads, name, [chunk], &(&1 ++ [chunk]))}

  # The process of the registry that sees the stop of a registered process.
  defp registry_partition do
    [{_id, pid, :worker, _modules}] = Supervisor.which_children(Web.Dispatcher.HTTP.Registry)
    pid
  end

  # The process of the connection handles the message of its timer, and
  # stops. The partition of the registry is suspended: it does not see the
  # stop, thus the process must leave the registry itself. Then GOAWAY
  # comes, and the socket closes.
  defp stop_idle(system, mux, fun) do
    partition = registry_partition()
    monitor = Map.fetch!(system.monitors, mux)
    :ok = :sys.suspend(partition)

    try do
      fun.()
      assert_receive {:DOWN, ^monitor, :process, ^mux, :normal}, 5_000
      refute Multiplex.lookup(system.origin) == mux
    after
      :sys.resume(partition)
    end

    stops = system.goaways + 1
    pump_frames(system, &(&1.goaways == stops and &1.closes == stops))
  end

  # ---------------------------------------------------------------------------
  # The operations
  # ---------------------------------------------------------------------------

  defp run({:submit, name}, model, system) do
    if Map.has_key?(system.promises, name) do
      {model, system}
    else
      promise = fetch_request(system, name)
      system = %{system | promises: Map.put(system.promises, name, promise)}

      if system.suspended? do
        # The request is in the mailbox of the process of the connection.
        mux = current_mux(model, system)
        pid = promise.pid
        assert_receive {:trace, ^mux, :receive, {:request, ^pid, _ref, _request}}, 5_000
        model = SpecModel.step!(model, "Submit", [name])
        {model, %{system | mailbox: system.mailbox ++ [{:request, name}]}}
      else
        advance(model, system)
      end
    end
  end

  defp run(:suspend, model, system) do
    if system.suspended? or not open?(model) do
      {model, system}
    else
      mux = current_mux(model, system)
      :ok = :sys.suspend(mux)
      1 = :erlang.trace(mux, true, [:receive])
      {model, %{system | suspended?: true, mailbox: []}}
    end
  end

  # The test keeps the last connection of the specification for the end:
  # see `finish/2`.
  defp run(:idle, model, system) do
    if open?(model) and SpecModel.get(model, "current") < @max_conns - 1 and
         :idle not in system.mailbox do
      idle(model, system)
    else
      {model, system}
    end
  end

  defp run(:resume, model, system) do
    if system.suspended? do
      resume(model, system)
    else
      {model, system}
    end
  end

  defp run({:respond, index}, model, system) do
    case select_open(model, system, index) do
      nil -> {model, system}
      name -> respond(model, system, name)
    end
  end

  defp run({:refuse, index}, model, system) do
    case select_open(model, system, index) do
      nil -> {model, system}
      name -> refuse(model, system, name)
    end
  end

  # The message of the timer goes to the process of the connection, when
  # the process has a timer: the connection has no request.
  defp idle(model, system) do
    mux = current_mux(model, system)

    case :sys.get_state(mux).idle_timer do
      nil ->
        {model, system}

      timer when system.suspended? ->
        send(mux, {:timeout, timer, :idle})
        assert_receive {:trace, ^mux, :receive, {:timeout, ^timer, :idle}}, 5_000
        {model, %{system | mailbox: system.mailbox ++ [:idle]}}

      timer ->
        model = SpecModel.step!(model, "IdleStop", [SpecModel.get(model, "current")])
        system = stop_idle(system, mux, fn -> send(mux, {:timeout, timer, :idle}) end)
        advance(model, system)
    end
  end

  # The process handles its mailbox in its sequence: it takes each request
  # until the message of the timer, which stops it when it has no request.
  # A request after the stop gets the stop from its monitor.
  defp resume(model, system) do
    mux = current_mux(model, system)
    :erlang.trace(mux, false, [:receive])
    flush_receives(mux)
    current = SpecModel.get(model, "current")

    {model, takes, stops?} =
      Enum.reduce(system.mailbox, {model, [], false}, fn
        {:request, name}, {model, takes, stops?} ->
          if SpecModel.enabled?(model, "Take", [name]),
            do: {SpecModel.step!(model, "Take", [name]), takes ++ [name], stops?},
            else: {model, takes, stops?}

        :idle, {model, takes, stops?} ->
          if SpecModel.enabled?(model, "IdleStop", [current]),
            do: {SpecModel.step!(model, "IdleStop", [current]), takes, true},
            else: {model, takes, stops?}
      end)

    system = %{system | suspended?: false, mailbox: []}

    system =
      if stops? do
        stop_idle(system, mux, fn -> :ok = :sys.resume(mux) end)
      else
        :ok = :sys.resume(mux)
        system
      end

    for name <- takes, do: assert(await_take(system, name) == mux)
    advance(model, system)
  end

  defp flush_receives(mux) do
    receive do
      {:trace, ^mux, :receive, _message} -> flush_receives(mux)
    after
      0 -> :ok
    end
  end

  # The server processes the request of the stream, and its response
  # comes. The server reads a body from a stream to its end first.
  defp respond(model, system, name) do
    system =
      if name in @stream_bodies do
        system = pump_frames(system, & &1.ends[name])
        assert system.bodies[name] == "ab"
        system
      else
        system
      end

    Server.head(system.server, system.ids[name], [{":status", "200"}], true)
    assert %Web.Response{status: 200} = Web.await(system.promises[name])
    model = model |> SpecModel.step!("Process", [name]) |> SpecModel.step!("Respond", [name])
    advance(model, system)
  end

  # The server refuses the stream of the request.
  defp refuse(model, system, name) do
    Server.frames(system.server, [{:rst_stream, system.ids[name], :refused_stream}])
    model = SpecModel.step!(model, "Refuse", [name])

    if SpecModel.get(model, "req")[name] == "error",
      do: assert({:rejected, _error} = Web.Promise.wait(system.promises[name]))

    advance(model, system)
  end

  # The steps that the processes do with no operation of the test: a
  # request whose connection stopped goes again, the wait of a request
  # ends, a request goes to the current connection (a new one when the
  # current one stopped), its process takes it, and a request in the queue
  # gets a stream when the server allows one more. The test waits for each
  # request that the specification takes.
  defp advance(model, system) do
    started = Map.keys(system.promises) -- ["warm"]
    actions = for name <- started, action <- ["Down", "Resume"], do: {action, [name]}
    model = SpecModel.settle(model, actions)
    again = Enum.filter(started, &(SpecModel.get(model, "req")[&1] == "new"))

    model =
      if again != [] and not open?(model),
        do: SpecModel.step!(model, "NewConnection"),
        else: model

    current = SpecModel.get(model, "current")

    model =
      Enum.reduce(again, model, fn name, model ->
        model |> SpecModel.step!("Submit", [name]) |> SpecModel.step!("Take", [name])
      end)

    system =
      Enum.reduce(again, system, fn name, system ->
        known_mux(system, current, await_take(system, name))
      end)

    model |> start_streams(settle(model, system))
  end

  # A stream of the client for each new HEADERS frame. Then no request in
  # the queue can get a stream: the process of the connection starts each
  # stream that the server allows.
  defp start_streams(model, system) do
    model =
      Enum.reduce(@requests, model, fn name, model ->
        case Map.get(system.heads, name, 0) - Map.get(system.starts, name, 0) do
          0 -> model
          1 -> SpecModel.step!(model, "Start", [name])
        end
      end)

    for name <- @requests,
        SpecModel.get(model, "req")[name] == "queued",
        do: refute(SpecModel.enabled?(model, "Start", [name]))

    {model, %{system | starts: system.heads}}
  end

  # The end: the process of the connection takes its mailbox, each stream
  # gets its response, and the idle time of the last connection ends.
  defp finish(model, system) do
    {model, system} = run(:resume, model, system)
    {model, system} = respond_all(model, system)

    if open?(model) do
      mux = current_mux(model, system)
      timer = :sys.get_state(mux).idle_timer
      model = SpecModel.step!(model, "IdleStop", [SpecModel.get(model, "current")])
      system = stop_idle(system, mux, fn -> send(mux, {:timeout, timer, :idle}) end)
      {model, drain(system)}
    else
      {model, drain(system)}
    end
  end

  defp respond_all(model, system) do
    case select_open(model, system, 0) do
      nil -> {model, system}
      name -> model |> respond(system, name) |> then(&respond_all(elem(&1, 0), elem(&1, 1)))
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp open?(model), do: SpecModel.get(model, "conn")[SpecModel.get(model, "current")] == "open"

  defp current_mux(model, system), do: Map.fetch!(system.muxes, SpecModel.get(model, "current"))

  # An open stream of the specification, when the process of the
  # connection is not suspended.
  defp select_open(model, system, index) do
    req = SpecModel.get(model, "req")
    open = for name <- @requests, req[name] == "open", do: name

    if open == [] or system.suspended?,
      do: nil,
      else: Enum.at(open, rem(index, length(open)))
  end

  defp model_set(model, states) do
    req = SpecModel.get(model, "req")
    on = SpecModel.get(model, "on")
    current = SpecModel.get(model, "current")

    for name <- @requests, on[name] == current, req[name] in states, into: MapSet.new(), do: name
  end

  defp assert_same_state(model, system) do
    conn = SpecModel.get(model, "conn")
    current = SpecModel.get(model, "current")
    registered = Multiplex.lookup(system.origin)

    case conn[current] do
      # The registry has the process of the current connection. The process
      # has the requests that the specification took. The timer of the idle
      # stop runs only while the connection has no stream and no request
      # in its queue.
      "open" ->
        mux = Map.fetch!(system.muxes, current)
        assert registered == mux
        state = :sys.get_state(mux)
        names = Map.new(system.promises, fn {name, promise} -> {promise.pid, name} end)

        taken =
          for {_ref, %{kind: :request, pid: pid}} <- state.entries,
              into: MapSet.new(),
              do: names[pid]

        queued =
          for ref <- :queue.to_list(state.queue),
              into: MapSet.new(),
              do: names[state.entries[ref].pid]

        assert taken == model_set(model, ["queued", "open", "processed"])
        assert queued == model_set(model, ["queued"])
        assert is_reference(state.idle_timer) == (taken == MapSet.new())

      # The connection stopped at its idle time, and left the registry.
      "stopped" ->
        assert registered == nil
        refute Process.alive?(Map.fetch!(system.muxes, current))
    end

    # Each connection before the current one stopped at its idle time: it
    # sent GOAWAY, and its socket closed.
    for c <- 0..(current - 1)//1 do
      assert conn[c] == "stopped"
      refute Process.alive?(Map.fetch!(system.muxes, c))
    end

    stops = Enum.count(conn, fn {_c, state} -> state == "stopped" end)
    assert {system.goaways, system.closes} == {stops, stops}
    assert_requests(model, system)
  end

  # The outcome of each request. The client counts only the refusals of
  # the server: the specification counts one more at the limit, for the
  # error.
  defp assert_requests(model, system) do
    req = SpecModel.get(model, "req")
    refusals = SpecModel.get(model, "refusals")
    read = SpecModel.get(model, "read")

    for {name, promise} <- system.promises, name != "warm" do
      case {req[name], Web.Promise.peek(promise)} do
        {_state, :released} -> :ok
        {"done", outcome} -> assert {:fulfilled, %Web.Response{}} = outcome
        {"error", outcome} -> assert {:rejected, _reason} = outcome
        {_state, outcome} -> assert outcome == :pending
      end

      case Server.exchange(promise, :refusals) do
        :undefined -> :ok
        count -> assert count == min(refusals[name], @max_refusals)
      end
    end

    # A body from a stream starts only when the process of a connection
    # took the request.
    for name <- @stream_bodies, not read[name], do: assert(Map.get(system.reads, name, []) == [])
  end

  # Each piece of a body from a stream that went to the server was read
  # one time.
  defp assert_reads(model, system) do
    req = SpecModel.get(model, "req")

    for name <- @stream_bodies, req[name] == "done", do: assert(system.reads[name] == ["a", "b"])
  end
end
