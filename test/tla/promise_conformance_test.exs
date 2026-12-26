defmodule Web.TLA.PromiseConformanceTest do
  # Compares the real `Web.Promise` with the specification `tla/Promise.tla`.
  #
  # The test makes a random list of operations. It does each operation on a
  # real promise and on the specification, and it compares what the clients
  # see, and the reports of a rejection that no code handled. A difference
  # shows that the code and the specification do not agree.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Web.Promise
  alias Web.PromiseRejectionEvent
  alias Web.Test.Poll
  alias Web.Test.ReportForwarder
  alias Web.Test.SpecModel

  @clients [:c1, :c2, :c3]
  @linger 15
  # A time that does not end in a run.
  @long 600_000

  defp command do
    frequency([
      {3, tuple({constant(:settle), member_of(["fulfilled", "rejected"])})},
      {6, tuple({constant(:await), member_of(@clients)})},
      {1, constant(:mark_handled)},
      {1, constant(:watch)},
      {1, constant(:owner_stop)},
      {1, tuple({constant(:stray_exit), member_of([:normal, :stray])})},
      {1, constant(:pause)}
    ])
  end

  # The operations with the setting `:unawaited_promise_timeout`. The test
  # sends the message of each timer: the real timers are too long to end in
  # the run. Thus the test controls the time.
  defp unawaited_command do
    frequency([
      {3, tuple({constant(:settle), member_of(["fulfilled", "rejected"])})},
      {6, tuple({constant(:await), member_of(@clients)})},
      {1, constant(:mark_handled)},
      {1, constant(:watch)},
      {1, constant(:owner_stop)},
      {1, tuple({constant(:stray_exit), member_of([:normal, :stray])})},
      {2, constant(:unawaited_time)},
      {1, constant(:linger_time)}
    ])
  end

  setup do
    id = ReportForwarder.attach(self())
    on_exit(fn -> ReportForwarder.detach(id) end)
  end

  # The run ends with the stop of the owner: a rejection that no code
  # handled then has its report.
  property "the promise does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 14), max_runs: 120) do
      system = start_system()

      capture_log(fn ->
        try do
          Enum.reduce(commands ++ [:owner_stop], SpecModel.start("Promise"), fn command, model ->
            model = run(command, model, system)
            assert_same_state(model, system)
            model
          end)
        after
          stop_system(system)
        end
      end)
    end
  end

  # The specification with the constant Unawaited set to TRUE: the setting
  # `:unawaited_promise_timeout` is a time (audit L-30).
  property "the promise with an unawaited time does each step as the specification permits" do
    check all(commands <- list_of(unawaited_command(), max_length: 14), max_runs: 120) do
      system = start_system(linger: @long, unawaited: @long)
      start = SpecModel.start("Promise", {"Unawaited = FALSE", "Unawaited = TRUE"})

      capture_log(fn ->
        try do
          Enum.reduce(commands ++ [:owner_stop], start, fn command, model ->
            model = run(command, model, system)
            assert_same_state(model, system)
            model
          end)
        after
          stop_system(system)
        end
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # The real system: an owner that makes the promise, and three clients
  # ---------------------------------------------------------------------------

  defp start_system(options \\ [linger: @linger]) do
    test = self()

    owner =
      spawn(fn ->
        send(test, {:promise, Promise.__with_resolvers__(options)})
        Process.sleep(:infinity)
      end)

    assert_receive {:promise, {promise, resolve, reject}}

    # The messages of the clients have the reference of this run. Thus a
    # message of a run that failed does not go to the next run.
    run = make_ref()
    clients = Map.new(@clients, fn name -> {name, spawn(fn -> client(name, {test, run}) end)} end)

    %{
      run: run,
      owner: owner,
      promise: promise,
      resolve: resolve,
      reject: reject,
      clients: clients,
      monitor: Process.monitor(promise.pid),
      # The test sends the timer messages only with long timers.
      timers: if(options[:linger] == @long, do: :test, else: :real),
      token: token(resolve)
    }
  end

  # The reference that the messages of the timers of the promise carry. The
  # function `resolve` has it.
  defp token(resolve) do
    {:env, env} = Function.info(resolve, :env)
    Enum.find(env, &is_reference/1)
  end

  defp stop_system(system) do
    Process.exit(system.owner, :kill)
    Enum.each(system.clients, fn {_name, pid} -> Process.exit(pid, :kill) end)
  end

  defp client(name, {test, run} = target) do
    receive do
      {:await, promise} ->
        send(test, {:seen, run, name, seen(Promise.wait(promise))})
        client(name, target)
    end
  end

  defp seen({:fulfilled, :value}), do: "fulfilled"
  defp seen({:rejected, :reason}), do: "rejected"
  defp seen({:rejected, %Web.TypeError{}}), do: "released"

  # ---------------------------------------------------------------------------
  # One operation, on the real promise and on the specification
  # ---------------------------------------------------------------------------

  defp run({:settle, outcome}, model, system) do
    case outcome do
      "fulfilled" -> system.resolve.(:value)
      "rejected" -> system.reject.(:reason)
    end

    if SpecModel.enabled?(model, "Settle", [outcome]) do
      # Each client that waits gets the outcome.
      for client <- SpecModel.get(model, "waiting") do
        assert_seen(system, client, outcome)
      end

      SpecModel.step!(model, "Settle", [outcome])
    else
      SpecModel.step!(model, "SettleAgain", [outcome])
    end
  end

  defp run({:await, client}, model, system) do
    if to_string(client) in SpecModel.get(model, "waiting") do
      # The client waits already. It cannot await a second time.
      model
    else
      send(system.clients[client], {:await, system.promise})
      observed = observe_await(client, system)

      # The linger time can be complete at this moment. Then the
      # specification does the step Expire before the await.
      [model, expire(model)]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&SpecModel.step!(&1, "Await", [client]))
      |> Enum.find(&(expected_await(&1, client) == observed)) ||
        flunk(
          "the await of #{client} gave #{inspect(observed)}, in #{inspect(SpecModel.to_map(model))}"
        )
    end
  end

  # A combinator with a settled input does not wait for the promise: it
  # marks the promise as handled. The inspect comes after the mark, thus the
  # promise read the mark when the inspect returns.
  defp run(:mark_handled, model, system) do
    _race = Promise.race([Promise.resolve(:settled), system.promise])
    _status = Promise.peek(system.promise)

    if SpecModel.enabled?(model, "MarkHandled"),
      do: SpecModel.step!(model, "MarkHandled"),
      else: model
  end

  # The test process waits for the settlement, as the keeper of an event
  # (`Web.ExtendableEvent`). The peek comes after the message of the watch.
  # The comparison of the states reads the answer.
  defp run(:watch, model, system) do
    if SpecModel.enabled?(model, "Watch") do
      Process.put({:watch, system.run}, Promise.__watch__(system.promise))
      _status = Promise.peek(system.promise)
      SpecModel.step!(model, "Watch")
    else
      model
    end
  end

  defp run(:owner_stop, model, system) do
    if SpecModel.enabled?(model, "OwnerStop") do
      waiting = SpecModel.get(model, "waiting")
      Process.exit(system.owner, :kill)
      assert_stopped(system)

      for client <- waiting do
        assert_seen(system, client, "released")
      end

      # The promise gets the message DOWN, if it did not stop before.
      model = SpecModel.step!(model, "OwnerStop")

      if SpecModel.enabled?(model, "OwnerDown"),
        do: SpecModel.step!(model, "OwnerDown"),
        else: model
    else
      model
    end
  end

  # A process that is not the executor sends an exit signal that the promise
  # can trap. The signal comes before the request of `Promise.peek/1`, because
  # the two come from the same process. Thus the promise read the signal when
  # the peek returns.
  defp run({:stray_exit, reason}, model, system) do
    Process.exit(system.promise.pid, reason)
    _status = Promise.peek(system.promise)

    if SpecModel.enabled?(model, "StrayExit"),
      do: SpecModel.step!(model, "StrayExit"),
      else: model
  end

  # The test waits for more than the linger time. After that time, the
  # promise is stopped if, and only if, the specification permits the step
  # Expire.
  defp run(:pause, model, system) do
    Process.sleep(3 * @linger)

    if SpecModel.enabled?(model, "Expire") do
      assert_stopped(system)
      SpecModel.step!(model, "Expire")
    else
      model
    end
  end

  # The time of the setting `:unawaited_promise_timeout` is complete. The
  # test sends the message of the timer at each time, also before the
  # settlement: the promise must ignore it then. The message comes before
  # the request of `Promise.peek/1`, thus the promise read it when the peek
  # returns.
  defp run(:unawaited_time, model, system) do
    send(system.promise.pid, {:unawaited, system.token})
    _status = Promise.peek(system.promise)

    if SpecModel.enabled?(model, "UnawaitedExpire") do
      assert_stopped(system)
      SpecModel.step!(model, "UnawaitedExpire")
    else
      model
    end
  end

  # The linger time is complete. The promise starts that timer only at the
  # first delivery, thus the test sends its message only then.
  defp run(:linger_time, model, system) do
    if SpecModel.enabled?(model, "Expire") do
      send(system.promise.pid, {:expire, system.token})
      assert_stopped(system)
      SpecModel.step!(model, "Expire")
    else
      model
    end
  end

  defp assert_seen(%{run: run}, client, result) do
    name = String.to_existing_atom(client)
    assert_receive {:seen, ^run, ^name, ^result}, 1_000
  end

  defp expire(model) do
    if SpecModel.enabled?(model, "Expire"), do: SpecModel.step!(model, "Expire")
  end

  # What the client sees after the await: the result, or `:waits`.
  defp expected_await(model, client) do
    name = to_string(client)

    if name in SpecModel.get(model, "waiting") do
      :waits
    else
      SpecModel.get(model, "seen")[name]
    end
  end

  # The client gives its result in a message, or it waits for the promise.
  # No message tells the test that the client waits: the poll examines the
  # client and the promise.
  defp observe_await(client, system) do
    observed =
      Poll.eventually(fn -> seen(system.run, client) || waits(system, client) end,
        message: "the await of #{client} gave no result"
      )

    case observed do
      {:seen, result} -> result
      :waits -> :waits
    end
  end

  defp seen(run, client) do
    receive do
      {:seen, ^run, ^client, result} -> {:seen, result}
    after
      0 -> nil
    end
  end

  defp waits(system, client) do
    if waits?(system.clients[client], system.promise.pid), do: :waits
  end

  # The client is in the receive of `Promise.wait/1` and has no message to
  # read. The promise has no message to read. Thus the promise has the
  # subscription of the client and gave no answer.
  #
  # The test examines the client before and after the promise. An answer that
  # the promise sent between the two examinations is thus not missed.
  defp waits?(client, promise_pid) do
    in_wait?(client) and idle?(promise_pid) and in_wait?(client)
  end

  defp in_wait?(client) do
    Process.info(client, [:current_function, :message_queue_len, :status]) ==
      [current_function: {Promise, :wait, 1}, message_queue_len: 0, status: :waiting]
  end

  defp idle?(pid) do
    Process.info(pid, [:message_queue_len, :status]) == [message_queue_len: 0, status: :waiting]
  end

  defp assert_stopped(system) do
    monitor = system.monitor
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 2_000
    # Put the message back for a second call.
    send(self(), {:DOWN, monitor, :process, system.promise.pid, :seen})
  end

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)

    # A promise that the specification stopped is stopped. A promise that the
    # specification keeps can be stopped only if the step Expire is possible:
    # then the linger time was complete at this moment.
    if state["alive"] do
      assert Process.alive?(system.promise.pid) or
               (system.timers == :real and SpecModel.enabled?(model, "Expire")),
             "the promise stopped, but the specification keeps it: #{inspect(state)}"
    else
      refute Process.alive?(system.promise.pid),
             "the promise is alive, but the specification stopped it: #{inspect(state)}"
    end

    # No client has a result that the test did not read.
    run = system.run
    refute_received {:seen, ^run, _client, _result}

    assert_watcher(state["watcher"], Process.get({:watch, run}), run)

    # The reports of the promise: a report comes before the stop of the
    # process of the promise.
    count = Process.get({:reports, run}, 0) + receive_reports(system.promise.pid, 0)
    Process.put({:reports, run}, count)
    assert count == state["reports"], "#{count} reports, in #{inspect(state)}"
  end

  # The watcher gets one answer: the settlement, or the stop of the promise.
  defp assert_watcher("none", nil, _run), do: :ok

  defp assert_watcher("waits", ref, _run) do
    refute_received {:web_promise, ^ref, _settled}
    refute_received {:DOWN, ^ref, :process, _pid, _reason}
  end

  defp assert_watcher("told", :told, _run), do: :ok

  defp assert_watcher("told", ref, run) do
    receive do
      {:web_promise, ^ref, answer} -> assert answer == :settled
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      1_000 -> flunk("the watcher got no answer")
    end

    Process.put({:watch, run}, :told)
  end

  defp receive_reports(pid, count) do
    receive do
      {:report, %PromiseRejectionEvent{promise: %Promise{pid: ^pid}, reason: :reason}, _meta} ->
        receive_reports(pid, count + 1)
    after
      0 -> count
    end
  end
end
