defmodule Web.TLA.TimerHostConformanceTest do
  # Compares the real timers of `Web.set_timeout/3` and `Web.set_interval/3`
  # of a holder with no event loop with the specification
  # `tla/Timers.tla`: the host of the holder (`Web.Internal.Timer.Host`)
  # keeps the Erlang timers.
  #
  # The time of each timer is one hour: no timer ends in the test. The test
  # ends a timer itself: it cancels the Erlang timer and sends its message
  # to the host (the steps Expire and Fire). The host starts the process
  # of the timer at once, and the process reads the gate (the step Check):
  # thus the test does the three steps together. The callback tells the
  # test that it runs, and waits for the test. The test waits for each
  # message of the host to the end with a trace, and for the stop of a
  # process with a monitor. Thus each step of the test is a step of the
  # specification.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Test.Signals
  alias Web.Test.SpecModel

  @procs [:p1, :p2]
  @hour 3_600_000

  defp command do
    frequency([
      {1, constant(:clear)},
      {2, tuple({constant(:clear_from), member_of(@procs)})},
      {1, constant(:stop)},
      {6, tuple({constant(:fire), member_of(@procs)})},
      {6, tuple({constant(:end), member_of(@procs)})}
    ])
  end

  property "the host does the steps that the specification permits" do
    # Each run sets its timer first. An interval can run its callback many
    # times in a run.
    check all(
            repeat <- boolean(),
            commands <- list_of(command(), max_length: 30),
            max_runs: 300
          ) do
      system = %{holder: start_holder(), host: nil, tref: nil, procs: %{}}
      commands = [{:set, repeat} | commands]

      {_model, system} =
        Enum.reduce(commands, {SpecModel.start("Timers"), system}, fn command, {model, system} ->
          {model, system} = run(command, model, system)
          assert_same_state(model, system, command)
          {model, system}
        end)

      stop(system)
    end
  end

  # The holder sets the timer and clears it. It has no event loop.
  defp start_holder do
    test = self()
    spawn(fn -> holder_loop(test, nil) end)
  end

  defp holder_loop(test, handle) do
    receive do
      {:set, repeat} ->
        callback = fn -> callback(test) end
        set = if repeat, do: &Web.set_interval/2, else: &Web.set_timeout/2
        handle = set.(callback, @hour)
        send(test, {:set, handle})
        holder_loop(test, handle)

      :clear ->
        :ok = Web.clear_timeout(handle)
        send(test, :cleared)
        holder_loop(test, handle)
    end
  end

  # The callback tells the test that it runs. It can clear its timer. It
  # ends when the test tells it to.
  defp callback(test) do
    send(test, {:running, self()})
    callback_loop(test)
  end

  defp callback_loop(test) do
    receive do
      {:clear, handle} ->
        :ok = Web.clear_interval(handle)
        send(test, :cleared)
        callback_loop(test)

      :go ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # One operation, on the real timer and on the specification
  # ---------------------------------------------------------------------------

  defp run({:set, repeat}, model, system) do
    send(system.holder, {:set, repeat})
    assert_receive {:set, {host, _gate} = handle}
    _monitor = Process.monitor(host)
    model = SpecModel.step!(model, "Set", [repeat])
    {model, %{system | host: host, tref: tref(host)} |> Map.put(:handle, handle)}
  end

  defp run(:clear, model, system) do
    if SpecModel.get(model, "alive") and SpecModel.enabled?(model, "Clear") do
      clear(model, system, system.holder)
    else
      {model, system}
    end
  end

  # A callback that runs clears its own timer.
  defp run({:clear_from, p}, model, system) do
    if proc(model, p) == "run" and SpecModel.enabled?(model, "Clear") do
      clear(model, system, system.procs[p])
    else
      {model, system}
    end
  end

  # The holder stops. The host sees it, and stops.
  defp run(:stop, model, system) do
    if SpecModel.enabled?(model, "Stop") do
      holder = system.holder
      monitor = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}
      model = SpecModel.step!(model, "Stop")

      if SpecModel.get(model, "host") == "up" do
        host = system.host
        assert_receive {:DOWN, _monitor, :process, ^host, :normal}
        {SpecModel.step!(model, "HostStop"), system}
      else
        {model, system}
      end
    else
      {model, system}
    end
  end

  # The time of the Erlang timer ends: the host starts process p, and the
  # callback runs. The host of a timeout then has no timer, and stops.
  defp run({:fire, p}, model, system) do
    if SpecModel.enabled?(model, "Expire") and proc(model, p) == "idle" do
      host = system.host
      tref = system.tref
      assert is_integer(:erlang.cancel_timer(tref))
      send(host, {:timeout, tref, :fire})
      assert_receive {:running, pid}

      model =
        model
        |> SpecModel.step!("Expire")
        |> SpecModel.step!("Fire", [p])
        |> SpecModel.step!("Check", [p])

      assert proc(model, p) == "run"
      system = put_in(system.procs[p], pid)

      if SpecModel.get(model, "repeat") do
        {model, system}
      else
        assert_receive {:DOWN, _monitor, :process, ^host, :normal}
        {SpecModel.step!(model, "HostIdle"), system}
      end
    else
      {model, system}
    end
  end

  # The callback of process p ends. An interval starts its next timer in
  # the same host, then the process ends. The host reads the gate: when a
  # clear came first, the host has no timer. A host that stopped had no
  # timer: then the process starts a new host, which stops at once.
  defp run({:end, p}, model, system) do
    if SpecModel.enabled?(model, "End", [p]) do
      pid = system.procs[p]
      monitor = Process.monitor(pid)
      1 = :erlang.trace(pid, true, [:procs])
      send(pid, :go)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

      for host <- spawned(pid) do
        monitor = Process.monitor(host)
        assert_receive {:DOWN, ^monitor, :process, ^host, _reason}
      end

      model = model |> SpecModel.step!("End", [p]) |> SpecModel.step!("After", [p])
      system = %{system | procs: Map.delete(system.procs, p)}

      if SpecModel.get(model, "armed") == "wait" do
        {model, %{system | tref: tref(system.host)}}
      else
        {model, system}
      end
    else
      {model, system}
    end
  end

  # The holder or a callback clears the timer. The test waits until the
  # host got the clear. A host with no timer then stops.
  defp clear(model, system, pid) do
    message = if pid == system.holder, do: :clear, else: {:clear, system.handle}

    clear = fn ->
      send(pid, message)
      assert_receive :cleared
    end

    if SpecModel.get(model, "host") == "up" do
      Signals.after_message(system.host, &match?({:"$gen_cast", {:clear, _gate}}, &1), clear)
    else
      clear.()
    end

    model = SpecModel.step!(model, "Clear")

    if SpecModel.get(model, "host") == "up" and not Process.alive?(system.host) do
      {SpecModel.step!(model, "HostIdle"), system}
    else
      {model, system}
    end
  end

  defp proc(model, p), do: SpecModel.get(model, "proc")[to_string(p)]

  # The processes that the traced process `pid` started.
  defp spawned(pid) do
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
    collect_spawned(pid, [])
  end

  defp collect_spawned(pid, spawned) do
    receive do
      {:trace, ^pid, :spawn, child, _mfa} ->
        collect_spawned(pid, [child | spawned])

      message when elem(message, 0) == :trace and elem(message, 1) == pid ->
        collect_spawned(pid, spawned)
    after
      0 -> spawned
    end
  end

  # The Erlang timer of the gate in the host.
  defp tref(host) do
    [tref] = Map.keys(:sys.get_state(host).timers)
    tref
  end

  # The host runs when the specification has a host. The Erlang timer
  # waits in the host when the specification has one, and is gone in the
  # other case. Each callback that runs in the specification waits for the
  # test, and no other callback runs.
  defp assert_same_state(model, system, command) do
    message = "after #{inspect(command)}: #{inspect(SpecModel.to_map(model))}"
    host_up = system.host != nil and Process.alive?(system.host)
    assert SpecModel.get(model, "host") == "up" == host_up, message

    case SpecModel.get(model, "armed") do
      "wait" ->
        assert [system.tref] == Map.keys(:sys.get_state(system.host).timers), message
        assert is_integer(:erlang.read_timer(system.tref)), message

      "none" ->
        if host_up, do: assert(:sys.get_state(system.host).timers == %{}, message)
        if system.tref, do: assert(:erlang.read_timer(system.tref) == false, message)
    end

    for p <- @procs do
      case proc(model, p) do
        "run" -> assert Process.alive?(system.procs[p]), message
        "idle" -> refute Map.has_key?(system.procs, p), message
      end
    end

    refute_received {:running, _pid}, message
    assert SpecModel.get(model, "alive") == Process.alive?(system.holder), message
  end

  # The processes of the run stop.
  defp stop(system) do
    Process.exit(system.holder, :kill)
    for {_p, pid} <- system.procs, do: Process.exit(pid, :kill)
  end
end
