defmodule Web.TLA.ConnectionPoolConformanceTest do
  # Compares a real `Web.Dispatcher.HTTP.Pool` with the specification
  # `tla/ConnectionPool.tla`.
  #
  # The test makes a random list of operations. Each process of the
  # specification is a real client process that speaks the protocol of the
  # pool, with real connections to a server of the test. The test does each
  # operation on the pool and on the specification, and it compares the two
  # states.
  #
  # The idle time of the pool is long: the test ends a timer of the pool
  # itself, with the message of the timer. The time limit of a wait is a
  # timer of the process of the request: a client stops its wait itself
  # (`WaitTimeout`). The test stops the pool with the reason `:shutdown`
  # (`PoolCrash`), as the stop of the application does.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.Poll
  alias Web.Test.Signals
  alias Web.Test.SpecModel

  @procs ["a", "b", "c"]
  @size 2
  @constants {"Size = 2", "Size = #{@size}"}
  @idle_time 600_000
  @registry Web.Dispatcher.HTTP.Registry

  defp command do
    proc = member_of(@procs)

    frequency([
      {6, tuple({constant("Checkout"), proc})},
      {3, tuple({constant("Return"), proc})},
      {2, tuple({constant("Release"), proc})},
      {2, tuple({constant("Cancel"), constant(:waiting)})},
      {2, tuple({constant("WaitTimeout"), constant(:waiting)})},
      {2, tuple({constant("Stop"), proc})},
      {1, constant("ServerClose")},
      {1, constant("IdleClose")},
      {1, constant("PoolStop")},
      {1, constant("PoolCrash")},
      {1, constant(:stale_timers)}
    ])
  end

  property "the pool does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 24), max_runs: 200) do
      system = start_system()

      try do
        Enum.reduce(commands, {SpecModel.start("ConnectionPool", @constants), system}, fn
          command, {model, system} ->
            {model, system} = run(command, model, system)
            assert_same_state(model, system)
            {model, system}
        end)
      after
        stop_system(system)
      end
    end
  end

  # The pool stops when its stop timer ends, and the request of a process
  # is in its mailbox after that message. The process gets the stop from
  # its monitor, and asks again: the next pool answers. The test sends the
  # two messages itself, thus they come in this sequence.
  test "a process asks again when the pool stopped before it got the request" do
    system = start_system()
    model = SpecModel.start("ConnectionPool", @constants)

    try do
      {model, system} = run({"Checkout", "a"}, model, system)
      {model, system} = run({"Release", "a"}, model, system)
      assert_same_state(model, system)

      pool = pool(system)
      %{stop_timer: timer} = :sys.get_state(pool)
      monitor = Process.monitor(pool)
      {"asking", slot} = call(system, "b", :ask)
      model = SpecModel.step!(model, "Ask", ["b"])

      send(pool, {:timeout, timer, :stop})
      send(pool, {:checkout, system.clients["b"], slot})
      assert_receive {:DOWN, ^monitor, :process, ^pool, :normal}, 2_000
      model = SpecModel.step!(model, "PoolStop")
      assert_same_state(model, system)

      assert {"slot", _slot} = call(system, "b", "Retry")
      model = SpecModel.step!(model, "Retry", ["b"])
      assert_same_state(model, system)
      refute pool(system) == pool
    after
      stop_system(system)
    end
  end

  # ---------------------------------------------------------------------------
  # The real system: a server, a pool, and one client for each process
  # ---------------------------------------------------------------------------

  defp start_system do
    test = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    server = spawn(fn -> server(listener, test) end)

    # The origin is only the name of the pool: the clients connect to the
    # server. A new name for each run, as the port of a run can come again.
    # The pool starts at the first request, as in the specification.
    origin = {:http, "pool-#{System.unique_integer([:positive])}.test", port}

    system = %{server: server, origin: origin, port: port, clients: %{}}
    Enum.reduce(@procs, system, &start_client(&2, &1))
  end

  defp stop_system(system) do
    for {_name, pid} <- system.clients, do: Process.exit(pid, :kill)
    if pool = pool(system), do: Process.exit(pool, :kill)
    Process.exit(system.server, :kill)
  end

  # The pool of the origin, or `nil` when it stopped.
  defp pool(%{origin: origin}), do: lookup(origin)

  defp lookup(origin) do
    case Registry.lookup(@registry, {Pool, origin}) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  # The pool of the origin, or a new pool: see `Pool.get/1`. The new pool
  # has no link to the client.
  defp get_pool(origin) do
    with nil <- lookup(origin) do
      {:ok, pool} = Pool.start_link(origin, @size, @idle_time)
      Process.unlink(pool)
      pool
    end
  end

  # The server accepts each connection, and closes the connection that the
  # test names with the local port of the client.
  defp server(listener, _test) do
    server = self()
    {:ok, acceptor} = Task.start_link(fn -> accept(listener, server) end)
    server_loop(acceptor, %{})
  end

  # The listener closes when the test kills the server at its end. The
  # acceptor can see that close before it gets the exit signal of its link:
  # then it stops normally, with no crash report. An accept that starts while the
  # listener closes gives `:einval`.
  defp accept(listener, server) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} -> give(listener, server, socket)
      {:error, reason} when reason in [:closed, :einval] -> :ok
    end
  end

  # The test can kill the server after the accept: the server cannot then
  # get the socket (`{:error, :badarg}`), and the acceptor stops normally
  # before the exit signal of its link comes.
  defp give(listener, server, socket) do
    case :gen_tcp.controlling_process(socket, server) do
      :ok ->
        {:ok, {_address, port}} = :inet.peername(socket)
        send(server, {:accepted, port, socket})
        accept(listener, server)

      {:error, :badarg} ->
        :gen_tcp.close(socket)
    end
  end

  defp server_loop(acceptor, sockets) do
    receive do
      {:accepted, port, socket} ->
        server_loop(acceptor, Map.put(sockets, port, socket))

      # The acceptor can tell the connection after the test names it.
      {:close, port, from} ->
        socket =
          Map.get_lazy(sockets, port, fn ->
            receive do
              {:accepted, ^port, socket} -> socket
            end
          end)

        :gen_tcp.close(socket)
        send(from, :closed)
        server_loop(acceptor, Map.delete(sockets, port))
    end
  end

  defp start_client(system, name) do
    test = self()
    state = %{holder: "none", slot: nil}
    pid = spawn(fn -> client(test, system.origin, system.port, state) end)
    put_in(system.clients[name], pid)
  end

  # A client speaks the protocol of the pool. It does one command at a
  # time. After each message to the pool, it waits until the pool handled
  # it: an answer of the pool to that message is then in its mailbox. A
  # client monitors its pool while it waits, as the process of a request
  # does, and gives its connection back to the pool that gave it.
  defp client(test, origin, port, state) do
    receive do
      {:command, command} ->
        state = client_command(command, origin, port, state)
        send(test, {:client, self(), {state.holder, state.slot}})
        client(test, origin, port, state)
    end
  end

  defp client_command("Checkout", origin, port, state) do
    pool = get_pool(origin)
    slot = make_ref()
    monitor = Process.monitor(pool)
    send(pool, {:checkout, self(), slot})
    _sync = :sys.get_state(pool)
    state = Map.merge(state, %{holder: "waiting", slot: slot, pool: pool, monitor: monitor})
    take_grant(state, port)
  end

  # The pool of the connection can be a pool that stopped with a failure:
  # the connection then closes, as in `Web.Dispatcher.HTTP.Exchange`.
  defp client_command("Return", _origin, _port, state) do
    case Conn.controlling_process(state.conn, state.pool) do
      {:ok, conn} ->
        send(state.pool, {:checkin, state.slot, conn})

      {:error, _reason} ->
        Conn.close(state.conn)
        send(state.pool, {:checkin, state.slot, :closed})
    end

    sync(state.pool)
    %{holder: "none", slot: nil}
  end

  defp client_command("Release", _origin, _port, state) do
    Conn.close(state.conn)
    send(state.pool, {:checkin, state.slot, :closed})
    sync(state.pool)
    %{holder: "none", slot: nil}
  end

  defp client_command("Cancel", _origin, _port, state) do
    slot = state.slot
    send(state.pool, {:cancel, self(), slot})
    assert_receive {^slot, :canceled}, 2_000
    Process.demonitor(state.monitor, [:flush])
    %{holder: "none", slot: nil}
  end

  # The time limit of the wait ends: the process of a request stops its
  # wait as at an abort, and its request fails.
  defp client_command("WaitTimeout", origin, port, state) do
    %{holder: "none"} = client_command("Cancel", origin, port, state)
    %{holder: "timedout", slot: nil}
  end

  # The test sends the request for the client: the client monitors the
  # pool, as the process of a request does. The pool can stop on a message
  # of the test, not of the client: it must have the monitor before the
  # client answers the test. See `Web.Test.Signals.monitor/1`.
  defp client_command(:ask, origin, _port, state) do
    pool = lookup(origin)
    monitor = Signals.monitor(pool)
    Map.merge(state, %{holder: "asking", slot: make_ref(), monitor: monitor})
  end

  # The pool stopped before it got the request: the client gets the stop
  # from its monitor, and asks again. See `Web.Dispatcher.HTTP.Exchange`.
  defp client_command("Retry", origin, port, %{holder: "asking", monitor: monitor} = state) do
    assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, 2_000
    client_command("Checkout", origin, port, Map.delete(state, :monitor))
  end

  defp client_command(:status, _origin, port, state), do: take_grant(state, port)

  # A client that waits can have its grant in its mailbox. With a slot, the
  # client opens its connection. A grant comes before the stop of the pool
  # that sent it. A pool that stopped with a failure gives no grant: the
  # request fails.
  defp take_grant(%{holder: "waiting", slot: slot, monitor: monitor} = state, port) do
    receive do
      {^slot, {:conn, conn}} ->
        Process.demonitor(monitor, [:flush])
        Map.merge(state, %{holder: "conn", conn: conn})

      {^slot, :connect} ->
        Process.demonitor(monitor, [:flush])
        options = [hostname: "localhost", protocols: [:http1], mode: :passive]
        {:ok, conn} = Conn.connect(:http, "localhost", port, options)
        Map.merge(state, %{holder: "slot", conn: conn})

      {:DOWN, ^monitor, :process, _pid, :shutdown} ->
        %{holder: "lost", slot: nil}
    after
      0 -> state
    end
  end

  defp take_grant(state, _port), do: state

  # The client waits until the pool handled its message. A pool that
  # stopped handles no message.
  defp sync(pool), do: if(Process.alive?(pool), do: :sys.get_state(pool))

  defp call(system, name, command) do
    pid = system.clients[name]
    send(pid, {:command, command})

    receive do
      {:client, ^pid, result} -> result
    after
      2_000 -> flunk("the client #{name} gave no answer")
    end
  end

  # ---------------------------------------------------------------------------
  # One operation, on the real pool and on the specification
  # ---------------------------------------------------------------------------

  defp run("ServerClose", model, system) do
    if SpecModel.enabled?(model, "ServerClose") do
      pool = pool(system)
      [conn | _rest] = idle = :sys.get_state(pool).idle
      {:ok, {_address, port}} = :inet.sockname(Conn.get_socket(conn))
      send(system.server, {:close, port, self()})
      assert_receive :closed, 2_000

      # The pool sees the close, and removes the connection.
      Poll.eventually(fn -> length(:sys.get_state(pool).idle) == length(idle) - 1 end)
      {SpecModel.step!(model, "ServerClose"), system}
    else
      {model, system}
    end
  end

  # The idle time of the connection that came back last ends. Its socket
  # closes.
  defp run("IdleClose", model, system) do
    if SpecModel.enabled?(model, "IdleClose") do
      pool = pool(system)
      [conn | _rest] = :sys.get_state(pool).idle
      socket = Conn.get_socket(conn)
      send(pool, {:timeout, Conn.get_private(conn, :web_idle_timer), :idle})
      _sync = :sys.get_state(pool)
      assert Port.info(socket) == nil
      {SpecModel.step!(model, "IdleClose"), system}
    else
      {model, system}
    end
  end

  # The stop timer of the pool ends: the pool closes its idle connections,
  # leaves the registry, and stops.
  defp run("PoolStop", model, system) do
    if SpecModel.enabled?(model, "PoolStop") do
      pool = pool(system)
      %{stop_timer: timer, idle: idle} = :sys.get_state(pool)
      monitor = Process.monitor(pool)
      send(pool, {:timeout, timer, :stop})
      assert_receive {:DOWN, ^monitor, :process, ^pool, :normal}, 2_000
      for conn <- idle, do: assert(Port.info(Conn.get_socket(conn)) == nil)
      {SpecModel.step!(model, "PoolStop"), system}
    else
      {model, system}
    end
  end

  # The pool stops with the reason `:shutdown`, as at the stop of the
  # application. Its idle connections close with it, and it leaves the
  # registry.
  defp run("PoolCrash", model, system) do
    if SpecModel.enabled?(model, "PoolCrash") do
      pool = pool(system)
      idle = :sys.get_state(pool).idle
      monitor = Process.monitor(pool)
      Process.exit(pool, :shutdown)
      assert_receive {:DOWN, ^monitor, :process, ^pool, :shutdown}, 2_000
      for conn <- idle, do: assert(Port.info(Conn.get_socket(conn)) == nil)
      {SpecModel.step!(model, "PoolCrash"), system}
    else
      {model, system}
    end
  end

  # The message of a timer that ended after its connection left the pool,
  # or after a checkout, changes nothing. The specification has no step.
  defp run(:stale_timers, model, system) do
    if pool = pool(system) do
      send(pool, {:timeout, make_ref(), :idle})
      send(pool, {:timeout, make_ref(), :stop})
      _sync = :sys.get_state(pool)
    end

    {model, system}
  end

  defp run({"Stop", name}, model, system) do
    if SpecModel.enabled?(model, "Stop", [name]) do
      pid = system.clients[name]
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000

      # The pool gets the stop from its monitor: the comparison waits for
      # it.
      {SpecModel.step!(model, "Stop", [name]), start_client(system, name)}
    else
      {model, system}
    end
  end

  # A wait ends only for a process that waits: the command takes the first
  # of them, as a random process seldom waits.
  defp run({action, :waiting}, model, system) do
    case Enum.find(@procs, &(SpecModel.get(model, "holder")[&1] == "waiting")) do
      nil -> {model, system}
      name -> run({action, name}, model, system)
    end
  end

  defp run({action, name}, model, system) do
    if SpecModel.enabled?(model, action, [name]) do
      {holder, _slot} = call(system, name, action)
      model = SpecModel.step!(model, action, [name])
      assert holder == SpecModel.get(model, "holder")[name], "#{action} of #{name}"
      {model, system}
    else
      {model, system}
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  # The pool does some steps after a message to it, for example at the stop
  # of a client: the comparison waits for them. At the time limit, the
  # message gives the difference that the last comparison found.
  defp assert_same_state(model, system) do
    Poll.eventually(fn -> difference(model, system) == nil end,
      message: fn ->
        "the pool does not have the state of the specification: " <>
          (difference(model, system) || "the last comparison found no difference")
      end
    )
  end

  # The message of the first assertion of `compare/2` that fails, or `nil`.
  defp difference(model, system) do
    compare(model, system)
    nil
  rescue
    error in ExUnit.AssertionError -> Exception.message(error)
  end

  defp compare(model, system) do
    statuses = Map.new(@procs, &{&1, call(system, &1, :status)})
    names_of_slots = Map.new(statuses, fn {name, {_holder, slot}} -> {slot, name} end)
    names_of_pids = Map.new(system.clients, fn {name, pid} -> {pid, name} end)

    holders = Map.new(statuses, fn {name, {holder, _slot}} -> {name, holder} end)
    assert holders == SpecModel.get(model, "holder")

    # A pool that stopped has no connection, no slot, and no process that
    # waits: the state of a new pool.
    pid = pool(system)
    assert pid != nil == (SpecModel.get(model, "pool") == "up")
    pool = if pid, do: :sys.get_state(pid), else: %{idle: [], slots: %{}, waiting: :queue.new()}

    # The stop timer runs while the pool has no slot in use and no process
    # that waits, and the timer of each idle connection runs.
    if pid do
      unused? = pool.slots == %{} and :queue.is_empty(pool.waiting)
      assert is_reference(pool.stop_timer) == unused?
      if unused?, do: assert(is_integer(:erlang.read_timer(pool.stop_timer)))

      for conn <- pool.idle do
        assert is_integer(:erlang.read_timer(Conn.get_private(conn, :web_idle_timer)))
      end
    end

    assert length(pool.idle) == SpecModel.get(model, "idle")

    slots = pool.slots |> Map.keys() |> MapSet.new(&Map.get(names_of_slots, &1))
    assert slots == MapSet.new(SpecModel.get(model, "slots"))

    queue = for {pid, _slot, _monitor} <- :queue.to_list(pool.waiting), do: names_of_pids[pid]
    assert queue == SpecModel.get(model, "queue")
  end
end
