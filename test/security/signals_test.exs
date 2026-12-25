defmodule Web.Security.SignalsTest do
  # The security tests of the abort signals, the event targets, and the
  # timers. Each test asserts the safe behavior.
  #
  # The node has no trust boundary between its processes. These tests make
  # sure that a wrong message, from a process that is not the right party,
  # does not change the state of a signal or of a target, and does not stop
  # it. Some tests change the linger time of the application: thus the
  # module is not async.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.Event
  alias Web.EventTarget
  alias Web.Internal.AbortStore
  alias Web.Internal.AbortTimeouts
  alias Web.Internal.EventTarget.Listeners
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.LazyStream
  alias Web.Internal.MessageTarget
  alias Web.Internal.SignalProcess
  alias Web.Test.Cost
  alias Web.Test.EchoServer
  alias Web.Test.LazyProcess
  alias Web.Test.Poll
  alias Web.Test.Signals

  setup do
    previous = Application.get_env(:web, :linger)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :linger),
        else: Application.put_env(:web, :linger, previous)
    end)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Runs `fun` in a new process that stays, and returns the result.
  defp in_process(fun) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:result, fun.()})
        Process.sleep(:infinity)
      end)

    assert_receive {:result, result}
    {pid, result}
  end

  # Sends a message to the process, and waits until the process handled it.
  defp deliver(pid, {:call, request}) do
    GenServer.call(pid, request)
  catch
    :exit, reason -> {:exit, reason}
  end

  defp deliver(pid, {:cast, request}), do: deliver_and_sync(pid, {:"$gen_cast", request})
  defp deliver(pid, {:info, message}), do: deliver_and_sync(pid, message)

  defp deliver_and_sync(pid, message) do
    send(pid, message)
    _state = :sys.get_state(pid)
    :ok
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
  end

  # Waits until the clock is after `end_time`: the test waits for the time,
  # not for a process.
  defp pass_time(end_time) do
    if System.monotonic_time(:millisecond) > end_time, do: :ok, else: pass_time(end_time)
  end

  # The store of the aborts does a sweep now.
  defp sweep_aborts do
    store = Process.whereis(AbortStore)
    deliver(store, {:info, {:sweep, :sys.get_state(store).timer}})
  end

  # Runs `fun` while the process does not answer.
  defp while_suspended(pid, fun) do
    true = :erlang.suspend_process(pid)

    try do
      fun.()
    after
      true = :erlang.resume_process(pid)
    end
  end

  # A controller whose signal has a listener of `abort` that waits for
  # `:go`. The process that aborts sends `{:in_steps, pid}` to the test.
  defp controller_with_slow_steps do
    controller = AbortController.new()
    test = self()

    EventTarget.add_event_listener(controller.signal, "abort", fn _event ->
      send(test, {:in_steps, self()})

      receive do
        :go -> :ok
      end
    end)

    controller
  end

  # Wrong messages for the process of a signal. `others` are processes
  # that the messages name.
  defp signal_message(others) do
    pid = member_of(others)
    ref = constant(:wrong) |> map(fn _ -> make_ref() end)

    one_of([
      tuple({constant(:call), tuple({constant(:abort), constant(:forged)})}),
      tuple({constant(:call), tuple({constant(:abort_steps), pid})}),
      tuple({constant(:call), tuple({constant(:abort_steps), constant(:forged)})}),
      tuple({constant(:call), tuple({constant(:abort_dependent), ref, constant(:forged), pid})}),
      tuple({constant(:info), tuple({constant(:signal_aborted), pid})}),
      tuple({constant(:info), tuple({constant(:signal_aborted), constant(:forged)})}),
      tuple({constant(:call), tuple({constant(:listeners), constant(:unknown)})}),
      tuple({constant(:call), constant(:unknown)}),
      tuple({constant(:cast), constant(:abort_done)}),
      tuple({constant(:cast), tuple({constant(:abort_done), ref})}),
      tuple({constant(:cast), tuple({constant(:unsubscribe), pid, ref})}),
      tuple({constant(:cast), tuple({constant(:release), ref})}),
      tuple({constant(:cast), tuple({constant(:remove_algorithm), ref})}),
      tuple({constant(:cast), tuple({constant(:remove_algorithm), constant(0)})}),
      tuple({constant(:call), tuple({constant(:add_algorithm), constant(:x), pid, ref})}),
      tuple({constant(:cast), constant(:unknown)}),
      tuple(
        {constant(:info), tuple({constant(:DOWN), ref, constant(:process), pid, constant(:x)})}
      ),
      tuple({constant(:info), constant(:timeout)}),
      tuple({constant(:info), constant(:unknown)})
    ])
  end

  # ---------------------------------------------------------------------------
  # Wrong messages to a signal
  # ---------------------------------------------------------------------------

  describe "a process that has only the signal" do
    test "cannot abort it with a message to its process" do
      controller = AbortController.new()
      signal = controller.signal
      {:ok, subscription} = AbortSignal.subscribe(signal)
      pid = LazyProcess.whereis(signal)

      assert GenServer.call(pid, {:abort, :forged}) == :denied
      # The process reads the state of the signal for each of these messages.
      assert GenServer.call(pid, {:abort_steps, self()}) == :already
      deliver(pid, {:info, {:signal_aborted, self()}})
      refute AbortSignal.aborted?(signal)
      assert AbortSignal.receive_abort(subscription, 0, true) == :ok

      # A controller with a wrong key changes nothing.
      for key <- [nil, 0, make_ref(), controller.key + 1] do
        forged = %AbortController{signal: signal, key: key}
        assert AbortController.abort(forged, :forged) == :ok
        assert is_reference(AbortSignal.__signal_abort_later__(forged, :forged))
        refute AbortSignal.aborted?(signal)
      end

      assert AbortController.abort(controller, :real) == :ok
      assert AbortSignal.reason(signal) == :real
      assert AbortSignal.receive_abort(subscription, 2_000, true) == {:error, :aborted, :real}
    end

    test "cannot abort a signal of any/1 with the message of a source" do
      controller = AbortController.new()
      dependent = AbortSignal.any([controller.signal, AbortController.new().signal])
      EventTarget.add_event_listener(dependent, "abort", fn -> :ok end)
      pid = LazyProcess.whereis(dependent)

      assert GenServer.call(pid, {:abort_dependent, make_ref(), :forged, self()}) == :denied
      refute AbortSignal.aborted?(dependent)

      # The sources of the signal did not change: a new signal of any/1
      # still depends on the source.
      second = AbortSignal.any([dependent])
      assert AbortController.abort(controller, :real) == :ok
      assert AbortSignal.reason(dependent) == :real
      assert AbortSignal.reason(second) == :real
    end

    test "cannot stop the signal before the listeners of its abort run" do
      controller = AbortController.new()
      signal = controller.signal
      test = self()

      EventTarget.add_event_listener(signal, "abort", fn ->
        # The process of the signal gets a wrong message `:abort_done`
        # during the abort.
        pid = LazyProcess.whereis(signal)
        deliver(pid, {:cast, :abort_done})
        deliver(pid, {:cast, {:abort_done, make_ref()}})
        # The steps of the abort have one aborter.
        :already = GenServer.call(pid, {:abort_steps, self()})
        send(test, :first)
      end)

      EventTarget.add_event_listener(signal, "abort", fn -> send(test, :second) end)

      assert AbortController.abort(controller, :real) == :ok
      assert_received :first
      assert_received :second
      refute_received :first
    end

    test "cannot remove the subscription of a different process" do
      controller = AbortController.new()
      signal = controller.signal
      test = self()

      subscriber =
        spawn(fn ->
          {:ok, subscription} = AbortSignal.subscribe(signal)
          send(test, :subscribed)
          send(test, AbortSignal.receive_abort(subscription, :infinity, true))
        end)

      assert_receive :subscribed
      deliver(LazyProcess.whereis(signal), {:cast, {:unsubscribe, subscriber, make_ref()}})
      deliver(LazyProcess.whereis(signal), {:cast, {:unsubscribe, subscriber}})
      assert Map.has_key?(LazyProcess.state(signal).subscribers, subscriber)

      assert AbortController.abort(controller, :real) == :ok
      assert_receive {:error, :aborted, :real}
    end

    test "cannot release the keep of a different process" do
      controller = AbortController.new()
      signal = AbortSignal.__dependent__(controller.signal)
      test = self()

      SignalProcess.with_process(signal, :aborted, fn pid ->
        deliver(pid, {:cast, {:release, make_ref()}})
        deliver(pid, {:cast, {:release, self()}})
        deliver(pid, {:info, {{:keeper_down, make_ref()}, make_ref(), :process, self(), :x}})
        send(test, {:keepers, :sys.get_state(pid).keepers})
      end)

      assert_received {:keepers, keepers}
      assert map_size(keepers) == 1
      assert LazyProcess.await_stop(signal) == :ok
      assert AbortController.abort(controller, :real) == :ok
    end

    property "cannot change the state of the signal with a wrong message" do
      check all(
              messages <-
                list_of(signal_message([:owner, :listener, :subscriber, :target]), max_length: 12),
              max_runs: 50
            ) do
        test = self()
        controller = AbortController.new()
        signal = controller.signal

        {listener, _signal} =
          in_process(fn ->
            EventTarget.add_event_listener(signal, "abort", fn event ->
              send(test, {:listener, AbortSignal.reason(event.target)})
            end)
          end)

        {subscriber, {:ok, _subscription}} = in_process(fn -> AbortSignal.subscribe(signal) end)

        # A listener of a target, with the signal: its abort algorithm
        # stays on the signal.
        target = EventTarget.new()
        callback = fn -> send(test, :target_listener) end
        EventTarget.add_event_listener(target, "x", callback, signal: signal)
        names = %{owner: self(), listener: listener, subscriber: subscriber, target: target.pid}

        pid = LazyProcess.whereis(signal)
        for message <- messages, do: deliver(pid, put_in_pid(message, names))

        assert LazyProcess.whereis(signal) == pid
        refute AbortSignal.aborted?(signal)
        state = :sys.get_state(pid)
        assert Map.has_key?(state.subscribers, subscriber)
        assert Map.has_key?(state.monitors, listener)
        assert [{_token, {_number, owner}}] = Map.to_list(state.algorithm_tokens)
        assert owner == target.pid
        assert :gb_trees.size(state.algorithms) == 1

        assert AbortController.abort(controller, :real) == :ok
        assert_received {:listener, :real}
        refute_received {:listener, _reason}
        {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
        refute_received :target_listener
        Enum.each([listener, subscriber, target.pid], &Process.exit(&1, :kill))
      end
    end
  end

  defp put_in_pid({kind, message}, names) when is_tuple(message) do
    message = message |> Tuple.to_list() |> Enum.map(&Map.get(names, &1, &1)) |> List.to_tuple()
    {kind, message}
  end

  defp put_in_pid(message, _names), do: message

  # ---------------------------------------------------------------------------
  # The timeouts of a process (audit M-9)
  # ---------------------------------------------------------------------------

  describe "the timeouts of a process" do
    # Before the fix, each timeout kept the list of the earlier timeouts of
    # its process, and the process looked at each earlier timeout: 4,000
    # timeouts cost 570 ms and 174 MiB.
    test "cost linear time, and the state of a signal does not grow" do
      {small_cost, small_size} = timeouts_cost(1_000)
      {large_cost, large_size} = timeouts_cost(2_000)

      assert large_cost < 2.5 * small_cost,
             "1,000 timeouts cost #{small_cost} reductions, 2,000 cost #{large_cost}"

      assert large_size == small_size
    end

    test "a timeout that a different process adds aborts no signal" do
      signal = AbortSignal.timeout(1_000_000)
      EventTarget.add_event_listener(signal, "abort", fn -> :ok end)
      controller = AbortController.new()
      test = self()
      EventTarget.add_event_listener(controller.signal, "abort", fn -> send(test, :listener) end)
      victim = LazyProcess.whereis(controller.signal)

      # The end time of the forged timeout passed.
      now = System.monotonic_time(:millisecond)
      request = {:add, {{now, 0, victim}, self()}}
      server = timeouts_server()
      done? = &match?({:DOWN, _ref, :process, _aborter, _reason}, &1)

      Signals.after_message(server, done?, fn ->
        from_other_process(fn -> :ok = deliver(server, {:call, request}) end)
      end)

      refute AbortSignal.aborted?(controller.signal)
      refute_received :listener
      assert LazyProcess.whereis(controller.signal) == victim

      # The timeout of the signal stays, and the server takes it one time.
      assert [{key, %{ended: false}}] = :gb_trees.to_list(:sys.get_state(server).timeouts)
      assert deliver(server, {:call, {:add, {key, self()}}}) == :denied
      Signals.exit_process(signal)
      assert_down(server)
      assert AbortController.abort(controller, :real) == :ok
      assert_received :listener
    end

    property "the server ignores each message that it does not know" do
      check all(
              messages <-
                list_of(
                  one_of([
                    tuple({constant(:info), term()}),
                    tuple({constant(:cast), term()}),
                    tuple({constant(:other_call), term()}),
                    tuple({constant(:info), constant(:timer)}),
                    tuple({constant(:info), constant(:down)})
                  ]),
                  max_length: 8
                ),
              max_runs: 50
            ) do
        test = self()
        signal = AbortSignal.timeout(1_000_000)
        EventTarget.add_event_listener(signal, "abort", fn -> send(test, :listener) end)
        server = timeouts_server()
        pid = LazyProcess.whereis(signal)

        for message <- messages do
          case message do
            {:other_call, request} ->
              from_other_process(fn -> deliver(server, {:call, request}) end)

            {:info, :timer} ->
              deliver(server, {:info, {:timeout, make_ref(), :end}})

            {:info, :down} ->
              deliver(server, {:info, {:DOWN, make_ref(), :process, pid, :forged}})

            message ->
              deliver(server, message)
          end
        end

        state = :sys.get_state(server)
        assert [{_key, %{ended: false}}] = :gb_trees.to_list(state.timeouts)
        refute_received :listener

        # The server stops with its last timeout.
        Signals.exit_process(signal)
        assert_down(server)
      end
    end
  end

  # The reductions of the process that makes `count` timeouts with a
  # listener and of its server, and the size of the state of the last signal.
  defp timeouts_cost(count) do
    test = self()

    maker_cost =
      Cost.reductions(fn ->
        signals = for _ <- 1..count, do: timeout_with_listener()
        {:reductions, server_cost} = Process.info(timeouts_server(), :reductions)
        size = :erts_debug.size(LazyProcess.state(List.last(signals)))
        send(test, {:timeouts, server_cost, size})
      end)

    assert_receive {:timeouts, server_cost, size}
    {maker_cost + server_cost, size}
  end

  # A guard: the check stops before it uses too much memory.
  defp timeout_with_listener do
    true = :erlang.memory(:total) < 1_000_000_000
    signal = AbortSignal.timeout(1_000_000)
    EventTarget.add_event_listener(signal, "abort", fn -> :ok end)
  end

  # The server of the timeouts that the calling process made.
  defp timeouts_server, do: LazyStream.whereis({AbortTimeouts, self()})

  defp from_other_process(fun), do: fun |> Task.async() |> Task.await()

  # ---------------------------------------------------------------------------
  # The listeners of a target (audit M-10)
  # ---------------------------------------------------------------------------

  describe "the listeners of a target" do
    # Before the fix, the process of a target looked at each listener for
    # each add and for the call of each listener in a dispatch: 4,000
    # listeners took 528 ms to add and 721 ms to dispatch.
    test "of an event target cost linear time to add and to dispatch" do
      {small_add, small_dispatch} = listeners_cost(:target, 1_000)
      {large_add, large_dispatch} = listeners_cost(:target, 2_000)

      assert large_add < 2.5 * small_add,
             "1,000 adds cost #{small_add} reductions, 2,000 cost #{large_add}"

      assert large_dispatch < 2.5 * small_dispatch,
             "a dispatch to 1,000 listeners costs #{small_dispatch} reductions, " <>
               "to 2,000 #{large_dispatch}"
    end

    test "of a signal cost linear time to add and to abort" do
      {small_add, small_abort} = listeners_cost(:signal, 1_000)
      {large_add, large_abort} = listeners_cost(:signal, 2_000)

      assert large_add < 2.5 * small_add,
             "1,000 adds cost #{small_add} reductions, 2,000 cost #{large_add}"

      assert large_abort < 2.5 * small_abort,
             "an abort with 1,000 listeners costs #{small_abort} reductions, " <>
               "with 2,000 #{large_abort}"
    end
  end

  # The reductions of the process of the target for `count` adds of a
  # listener and of an abort algorithm, and for a dispatch, or the abort
  # of a signal.
  defp listeners_cost(kind, count) do
    {target, fire} =
      case kind do
        :target ->
          target = EventTarget.new()
          {target, fn -> EventTarget.dispatch_event(target, Event.new("x")) end}

        :signal ->
          controller = AbortController.new()
          {controller.signal, fn -> AbortController.abort(controller) end}
      end

    type = if kind == :signal, do: "abort", else: "x"
    counter = :counters.new(1, [])
    # The process of a signal starts for the first listener.
    start = if kind == :signal, do: 0, else: reductions(target.pid)

    for i <- 1..count do
      # A guard: the check stops before it uses too much memory.
      true = :erlang.memory(:total) < 1_000_000_000
      EventTarget.add_event_listener(target, type, fn -> :counters.add(counter, 1, i) end)

      if kind == :signal,
        do:
          {:ok, _handle} =
            AbortSignal.__add_algorithm__(
              target,
              {:counters, :add, [counter, 1, 0]},
              self(),
              make_ref()
            )
    end

    pid = if kind == :signal, do: LazyProcess.whereis(target), else: target.pid
    added = reductions(pid)

    # The last listener reads the reductions: the process of a signal
    # stops after its abort.
    test = self()
    EventTarget.add_event_listener(target, type, fn -> send(test, {:fired, reductions(pid)}) end)
    fire.()
    assert_received {:fired, fired}
    assert :counters.get(counter, 1) == div(count * (count + 1), 2)
    Process.exit(pid, :kill)
    {added - start, fired - added}
  end

  defp reductions(pid) do
    {:reductions, count} = Process.info(pid, :reductions)
    count
  end

  # ---------------------------------------------------------------------------
  # The signals of any/1 (audit M-11)
  # ---------------------------------------------------------------------------

  describe "the signals of any/1" do
    # Before the fix, the source put each new signal in its list in the
    # sequence of the signals: 8,000 calls of any/1 on one source took
    # 3.2 s, 19.8 times the time of 2,000 calls.
    test "cost linear time for the source" do
      small = dependents_cost(1_000)
      large = dependents_cost(2_000)

      assert large < 2.5 * small,
             "1,000 signals cost #{small} reductions of the source, 2,000 cost #{large}"
    end

    test "are in the list of the source one time" do
      source = AbortController.new().signal
      dependent = AbortSignal.any([source, AbortController.new().signal])
      EventTarget.add_event_listener(dependent, "abort", fn -> :ok end)
      [pid] = Signals.dependents(source)
      add = {:add_dependent, pid, make_ref(), 0}
      assert GenServer.call(LazyProcess.whereis(source), add) == :denied
      assert Signals.dependents(source) == [pid]
    end

    property "abort in the sequence in which they were made" do
      check all(kinds <- list_of(member_of([:any, :request]), min_length: 1, max_length: 8)) do
        controller = AbortController.new()
        source = controller.signal
        test = self()

        # The process of a signal starts for its listener: the test adds the
        # listeners in the reverse sequence.
        signals =
          for {kind, index} <- Enum.with_index(kinds) do
            signal =
              case kind do
                :any -> AbortSignal.any([source])
                :request -> AbortSignal.__dependent__(source)
              end

            {index, signal}
          end

        for {index, signal} <- Enum.reverse(signals) do
          EventTarget.add_event_listener(signal, "abort", fn -> send(test, index) end)
        end

        # The listeners ran before the abort returned.
        assert AbortController.abort(controller, :real) == :ok
        assert events() == Enum.map(signals, &elem(&1, 0))
      end
    end

    # Before the fix, each signal of any/1 was a process that stayed while
    # the process that called any/1 was alive, in the lists of its sources.
    # In one process that stays, 2,000 requests left 2,000 processes, 2,001
    # dependent signals of the shared source, and 146,952 bytes in that
    # process (38,952 bytes after 500 requests).
    @tag timeout: 120_000
    test "leave no process and no memory in a process that stays, after each request" do
      # The promises of the requests stay for the linger time.
      Application.put_env(:web, :linger, 20)
      url = "http://127.0.0.1:#{EchoServer.start(self())}/echo"

      {owner, sources} =
        in_process(fn -> [AbortController.new().signal, AbortController.new().signal] end)

      [shutdown, deadline] = sources

      # A signal of any/1 with one source and a request signal, and a
      # signal of any/1 with two sources.
      for signal_of <- [
            fn -> AbortSignal.any([shutdown, Web.Request.new(url).signal]) end,
            fn -> AbortSignal.any([shutdown, deadline]) end
          ] do
        caller = spawn_link(fn -> request_loop(signal_of, url) end)
        first = run_requests(caller, 1, sources)

        for count <- [500, 1_500] do
          _size = run_requests(caller, count, sources)

          Poll.eventually(fn -> no_growth?(size(caller), first) end,
            message: fn ->
              "after 1 request: #{inspect(first)}, after #{count} more: #{inspect(size(caller))}"
            end
          )
        end

        Process.unlink(caller)
        Process.exit(caller, :kill)
      end

      Process.exit(owner, :kill)
    end
  end

  # A process that stays, and does `count` requests for each message
  # `{:run, count, from}`. Each request uses a new signal of any/1 in the
  # usual ways.
  defp request_loop(signal_of, url) do
    receive do
      {:run, count, from} ->
        for _ <- 1..count do
          # A guard: the check stops before it uses too much memory.
          true = :erlang.memory(:total) < 1_000_000_000
          request(signal_of.(), url)
        end

        send(from, {:ran, self()})
        request_loop(signal_of, url)
    end
  end

  defp request(signal, url) do
    response = Web.await(Web.fetch(url, signal: signal))
    _text = Web.await(Web.Response.text(response))
    false = AbortSignal.aborted?(signal)
    nil = AbortSignal.reason(signal)
    :ok = AbortSignal.throw_if_aborted(signal)
    listener = fn -> :ok end
    EventTarget.add_event_listener(signal, "abort", listener)
    EventTarget.remove_event_listener(signal, "abort", listener)
    :ok = Web.await(Web.LockManager.request("audit M-11", [signal: signal], fn _lock -> :ok end))
  end

  # Runs `count` requests in `caller`. Then no signal has a process.
  defp run_requests(caller, count, sources) do
    send(caller, {:run, count, self()})
    assert_receive {:ran, ^caller}, 100_000
    for source <- sources, do: assert(LazyProcess.await_stop(source) == :ok)
    size(caller)
  end

  # The number of processes, and the memory of `caller`.
  defp size(caller) do
    true = :erlang.garbage_collect(caller)
    {:memory, memory} = Process.info(caller, :memory)
    %{processes: length(Process.list()), memory: memory}
  end

  defp no_growth?(size, first) do
    size.processes < first.processes + 50 and size.memory <= first.memory + 2_000
  end

  defp events do
    receive do
      index when is_integer(index) -> [index | events()]
    after
      0 -> []
    end
  end

  # The reductions of the source for `count` signals of any/1.
  defp dependents_cost(count) do
    source = AbortController.new().signal

    # The process of a signal of any/1 starts for a listener, and adds
    # itself to the dependent signals of the source. The first one starts
    # the process of the source.
    pids =
      for _ <- 1..count do
        # A guard: the check stops before it uses too much memory.
        true = :erlang.memory(:total) < 1_000_000_000
        signal = AbortSignal.any([source])
        EventTarget.add_event_listener(signal, "abort", fn -> :ok end)
        LazyProcess.whereis(signal)
      end

    pid = LazyProcess.whereis(source)
    cost = reductions(pid)
    Enum.each([pid | pids], &Process.exit(&1, :kill))
    cost
  end

  # ---------------------------------------------------------------------------
  # The abort algorithm of a listener (audit M-11)
  # ---------------------------------------------------------------------------

  describe "the abort algorithm of a listener" do
    # Before the fix, the abort algorithm of the option :signal stayed on
    # the signal until the abort, or until the process that added the
    # listener stopped. In one process that stays, after 1, 501, and 2,001
    # listeners that left their targets, the signal that stays had 0, 100,
    # and 400 algorithms, a signal of any/1 had 1, 101, and 401
    # algorithms, and 1, 101, and 401 more processes stayed (the processes of
    # that signal and of the signals of any/1). At 2,001 listeners, the
    # process of the signal used 401,248 bytes. After the fix: no algorithm
    # and no more processes after each step.
    @tag timeout: 120_000
    test "leaves the signal when the listener leaves its target, in a process that stays" do
      {owner, {controller, target}} =
        in_process(fn -> {AbortController.new(), EventTarget.new()} end)

      dependent = AbortSignal.any([controller.signal])
      worker = spawn_link(fn -> listener_loop(controller.signal, dependent, target) end)

      first = run_listeners(worker, 1, controller.signal, dependent, target)
      small = run_listeners(worker, 500, controller.signal, dependent, target)
      large = run_listeners(worker, 1_500, controller.signal, dependent, target)

      message = "1, 501, 2,001 listeners: #{inspect([first, small, large])}"

      for round <- [first, small, large], do: assert(round.handles == 0, message)
      assert small.processes - first.processes < 50, message
      assert large.processes - small.processes < 50, message

      # The listeners that stay on a target keep their algorithms, and the
      # abort removes them.
      send(worker, {:keep, self()})
      assert_receive {:kept, ^worker}

      for signal <- [controller.signal, dependent],
          do: assert(:gb_trees.size(LazyProcess.state(signal).algorithms) == 1)

      AbortController.abort(controller, :stop)
      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      refute_received :listener

      Process.unlink(worker)
      Enum.each([worker, owner], &Process.exit(&1, :kill))
    end

    # Before the fix, the algorithm belonged to the process that added the
    # listener: it stayed on the signal when the target stopped first.
    test "leaves the signal when the target stops" do
      controller = AbortController.new()
      signal = controller.signal
      target = EventTarget.new()
      EventTarget.add_event_listener(target, "x", fn -> :ok end, signal: signal)
      assert :gb_trees.size(LazyProcess.state(signal).algorithms) == 1

      # The process of the signal then has no use.
      Process.exit(target.pid, :kill)
      assert LazyProcess.await_stop(signal) == :ok
      assert AbortController.abort(controller, :stop) == :ok
    end

    test "takes no second algorithm with the same token, and removes one only with its token" do
      controller = AbortController.new()
      signal = controller.signal
      counter = :counters.new(1, [])
      token = make_ref()
      algorithm = {:counters, :add, [counter, 1, 1]}
      assert {:ok, handle} = AbortSignal.__add_algorithm__(signal, algorithm, self(), token)
      assert AbortSignal.__add_algorithm__(signal, algorithm, self(), token) == :aborted

      pid = LazyProcess.whereis(signal)
      assert handle == {pid, token}
      :ok = AbortSignal.__remove_algorithm__({pid, make_ref()})
      assert :gb_trees.size(:sys.get_state(pid).algorithms) == 1
      :ok = AbortSignal.__remove_algorithm__(handle)
      assert LazyProcess.await_stop(signal) == :ok
      assert AbortController.abort(controller, :stop) == :ok
      assert :counters.get(counter, 1) == 0
    end

    test "ignores the remove of an algorithm during the abort" do
      controller = AbortController.new()
      signal = controller.signal
      token = make_ref()
      algorithm = {__MODULE__, :remove_in_abort, [signal, token, self()]}
      assert {:ok, _handle} = AbortSignal.__add_algorithm__(signal, algorithm, self(), token)
      assert AbortController.abort(controller, :stop) == :ok
      assert_received {:tokens, tokens}
      assert tokens == %{}
    end

    test "leaves the process of a signal of any/1 free to stop" do
      controller = AbortController.new()
      dependent = AbortSignal.any([controller.signal])
      target = EventTarget.new()
      callback = fn -> :ok end
      EventTarget.add_event_listener(target, "x", callback, signal: dependent)
      assert is_pid(LazyProcess.whereis(dependent))

      EventTarget.remove_event_listener(target, "x", callback)
      assert LazyProcess.await_stop(dependent) == :ok
      assert LazyProcess.await_stop(controller.signal) == :ok
    end

    property "stays while the listener is on its target, for each order of the steps" do
      check all(steps <- list_of(member_of([:add, :remove, :abort]), max_length: 8)) do
        controller = AbortController.new()
        signal = controller.signal
        target = EventTarget.new()
        test = self()
        callback = fn -> send(test, :listener) end

        on? =
          Enum.reduce(steps, false, fn
            :add, on? ->
              EventTarget.add_event_listener(target, "x", callback, signal: signal)
              on? or not AbortSignal.aborted?(signal)

            :remove, _on? ->
              EventTarget.remove_event_listener(target, "x", callback)
              false

            :abort, _on? ->
              AbortController.abort(controller, :stop)
              false
          end)

        expected = if on?, do: 1, else: 0
        assert algorithms(signal, expected, 1_000) == expected, inspect(steps)
        {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
        assert_listener(on?, steps)
        Process.exit(target.pid, :kill)
      end
    end

    # Before the fix, a signal that aborted after the add of the algorithm,
    # and before the add of the listener, ran the algorithm while the
    # target had no listener: the algorithm had no effect. Only the read of
    # the signal after the add, in the process that added the listener,
    # removed the listener. When that process stopped before its read, the
    # listener stayed on the target after the abort: on a message port until
    # it closed, and on a target of new/0 or a signal while a second process
    # kept it. Now the target reads the signal at the add, and adds no
    # listener.
    test "takes no listener of a signal that aborted in the add, on each kind of target" do
      for kind <- [:event_target, :message_port, :abort_signal], dependent? <- [false, true] do
        {target, store, type, stop} = gap_target(kind)
        controller = AbortController.new()
        signal = if dependent?, do: AbortSignal.any([controller.signal]), else: controller.signal
        test = self()
        callback = fn -> send(test, :listener) end
        options = %{signal: signal}

        # Two processes add the same listener. Each one adds its algorithm
        # before the abort. The algorithms run at the abort, and find no
        # listener.
        first = add_algorithm(signal, store)
        second = add_algorithm(signal, store)
        assert AbortController.abort(controller, :stop) == :ok

        # The first process gives the add, and stops before its read of the
        # signal. The second process (this test) gives the add, and stays.
        first_answer = add_and_stop(store, type, callback, options, first)
        second_answer = Store.request(store, {:add, type, callback, options, second}, :exists)

        assert Listeners.entries(:sys.get_state(store).listeners) == [],
               inspect({kind, dependent?})

        assert {first_answer, second_answer} == {:aborted, :aborted}
        {_target, true} = EventTarget.dispatch_event(target, Event.new(type))
        refute_received :listener
        stop.()
      end
    end
  end

  # A target of each kind, the process of its store, the type of its
  # listeners, and a function that stops it.
  defp gap_target(:event_target) do
    target = EventTarget.new()
    {target, target.pid, "x", fn -> Process.exit(target.pid, :kill) end}
  end

  defp gap_target(:message_port) do
    %Web.MessageChannel{port1: port1, port2: port2} = Web.MessageChannel.new()
    {:ok, store} = MessageTarget.call(port1, :store)
    {port1, store, "message", fn -> Enum.each([port1, port2], &Web.MessagePort.close/1) end}
  end

  # A subscription keeps the process of the signal.
  defp gap_target(:abort_signal) do
    %{signal: signal} = controller = AbortController.new()
    {:ok, _subscription} = AbortSignal.subscribe(signal)
    {signal, LazyProcess.whereis(signal), "x", fn -> AbortController.abort(controller) end}
  end

  # The first step of a process that adds a listener with a signal: the
  # abort algorithm, with the store of the target as its owner, as
  # `Web.EventTarget.__add__/4` adds it. Returns the handle.
  defp add_algorithm(signal, store) do
    token = make_ref()
    algorithm = {Store, :remove_listener, [store, token]}
    assert {:ok, handle} = AbortSignal.__add_algorithm__(signal, algorithm, store, token)
    handle
  end

  # The add of the listener by a process that stops before its read of the
  # signal after the add. Returns the answer of the store.
  defp add_and_stop(store, type, callback, options, handle) do
    {pid, monitor} =
      spawn_monitor(fn ->
        exit({:answer, Store.request(store, {:add, type, callback, options, handle}, :exists)})
      end)

    assert_receive {:DOWN, ^monitor, :process, ^pid, {:answer, answer}}
    answer
  end

  # The number of algorithms of the signal, when the signal handled the
  # casts of the target. A signal with no process has no algorithm.
  defp algorithms(signal, expected, attempts) do
    state = LazyProcess.state(signal)
    size = if state, do: :gb_trees.size(state.algorithms), else: 0

    if size != expected and attempts > 0,
      do: algorithms(signal, expected, attempts - 1),
      else: size
  end

  defp assert_listener(true, _steps), do: assert_received(:listener)
  defp assert_listener(false, steps), do: refute_received(:listener, inspect(steps))

  # An abort algorithm: it removes itself from the signal, as the store of
  # a listener does, and sends the tokens of the signal to the test.
  @doc false
  def remove_in_abort(signal, token, test) do
    pid = LazyProcess.whereis(signal)
    :ok = AbortSignal.__remove_algorithm__({pid, token})
    send(test, {:tokens, :sys.get_state(pid).algorithm_tokens})
  end

  # A process that stays, and adds and removes `count` listeners with a
  # signal for each message `{:run, count, from}`, in five ways in turn.
  defp listener_loop(signal, dependent, target) do
    receive do
      {:run, count, from} ->
        for i <- 1..count do
          # A guard: the check stops before it uses too much memory.
          true = :erlang.memory(:total) < 1_000_000_000
          add_and_leave(rem(i, 5), signal, dependent, target)
        end

        send(from, {:ran, self()})
        listener_loop(signal, dependent, target)

      {:keep, from} ->
        test = from
        callback = fn -> send(test, :listener) end
        EventTarget.add_event_listener(target, "x", callback, signal: signal)
        EventTarget.add_event_listener(target, "x", callback, signal: dependent, capture: true)
        send(from, {:kept, self()})
        listener_loop(signal, dependent, target)
    end
  end

  # A remove of the listener.
  defp add_and_leave(0, signal, _dependent, target) do
    callback = fn -> :ok end
    EventTarget.add_event_listener(target, "x", callback, signal: signal)
    EventTarget.remove_event_listener(target, "x", callback)
  end

  # A listener with the option once that runs, with a dependent signal.
  defp add_and_leave(1, _signal, dependent, target) do
    EventTarget.add_event_listener(target, "once", fn -> :ok end, signal: dependent, once: true)
    {_target, true} = EventTarget.dispatch_event(target, Event.new("once"))
  end

  # A target that stops with the listener: the ports of a channel that
  # close.
  defp add_and_leave(2, signal, _dependent, _target) do
    %Web.MessageChannel{port1: port1, port2: port2} = Web.MessageChannel.new()
    {:ok, store} = MessageTarget.call(port1, :store)
    EventTarget.add_event_listener(port1, "message", fn -> :ok end, signal: signal)
    pids = [port1.address, port2.address, store]
    monitors = Enum.map(pids, &Process.monitor/1)
    Enum.each([port1, port2], &Web.MessagePort.close/1)

    for {pid, monitor} <- Enum.zip(pids, monitors) do
      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      end
    end
  end

  # A new signal of any/1 for each listener, and a remove.
  defp add_and_leave(3, signal, _dependent, target) do
    callback = fn -> :ok end
    EventTarget.add_event_listener(target, "x", callback, signal: AbortSignal.any([signal]))
    EventTarget.remove_event_listener(target, "x", callback)
  end

  # A process that adds the listener and stops: the listener goes away.
  defp add_and_leave(4, signal, _dependent, target) do
    {adder, monitor} =
      spawn_monitor(fn ->
        EventTarget.add_event_listener(target, "x", fn -> :ok end, signal: signal)
      end)

    receive do
      {:DOWN, ^monitor, :process, ^adder, _reason} -> :ok
    end
  end

  # Runs `count` listeners in `worker`. Then no signal has a process: each
  # algorithm left its signal. Returns the number of processes, and the
  # number of handles of the target.
  defp run_listeners(worker, count, signal, dependent, target) do
    send(worker, {:run, count, self()})
    assert_receive {:ran, ^worker}, 100_000
    for signal <- [dependent, signal], do: assert(LazyProcess.await_stop(signal) == :ok)

    %{
      processes: length(Process.list()),
      # The target keeps no handle of a listener that went away.
      handles: map_size(:sys.get_state(target.pid).listeners.watched)
    }
  end

  # ---------------------------------------------------------------------------
  # The owners of a listener (audit L-31)
  # ---------------------------------------------------------------------------

  describe "a listener that two processes added" do
    # Before the fix, the listener belonged only to the process that added
    # it first: it went away when that process stopped.
    test "stays on an event target when the first process stops" do
      target = EventTarget.new()
      test = self()
      callback = fn -> send(test, :listener) end

      {first, _target} =
        in_process(fn -> EventTarget.add_event_listener(target, "x", callback) end)

      EventTarget.add_event_listener(target, "x", callback)

      stop_owner(target.pid, first)
      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      assert_received :listener
      refute_received :listener
    end

    test "stays on a signal when the first process stops, also as an event handler" do
      controller = AbortController.new()
      signal = controller.signal
      test = self()
      callback = fn -> send(test, :listener) end
      handler = fn -> send(test, :handler) end

      {first, _signal} =
        in_process(fn ->
          EventTarget.add_event_listener(signal, "abort", callback)
          AbortSignal.onabort(signal, handler)
        end)

      EventTarget.add_event_listener(signal, "abort", callback)
      AbortSignal.onabort(signal, handler)

      stop_owner(LazyProcess.whereis(signal), first)
      assert AbortController.abort(controller, :real) == :ok
      assert_received :listener
      assert_received :handler
    end

    test "goes away when the two processes stopped" do
      target = EventTarget.new()
      test = self()
      callback = fn -> send(test, :listener) end

      {first, _target} =
        in_process(fn -> EventTarget.add_event_listener(target, "x", callback) end)

      {second, _target} =
        in_process(fn -> EventTarget.add_event_listener(target, "x", callback) end)

      stop_owner(target.pid, first)
      stop_owner(target.pid, second)
      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      refute_received :listener
    end

    # Before the fix, the algorithm of the signal went away when the first
    # process stopped: the abort did not remove the listener that the
    # second process kept (audit M-11).
    test "goes away at the abort of the signal of the first process, after it stopped" do
      controller = AbortController.new()
      signal = controller.signal
      target = EventTarget.new()
      test = self()
      callback = fn -> send(test, :listener) end

      {first, _signal} =
        in_process(fn ->
          EventTarget.add_event_listener(target, "x", callback, signal: signal)
          # The signal also monitors this process: thus the test knows when
          # the signal handled the stop.
          EventTarget.add_event_listener(signal, "abort", fn -> :ok end)
        end)

      EventTarget.add_event_listener(target, "x", callback)
      down? = &match?({:DOWN, _ref, :process, ^first, _reason}, &1)
      pid = LazyProcess.whereis(signal)
      Signals.after_message(pid, down?, fn -> stop_owner(target.pid, first) end)

      assert AbortController.abort(controller, :stop) == :ok
      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      refute_received :listener
    end
  end

  # ---------------------------------------------------------------------------
  # The store of the aborts (audit L-32)
  # ---------------------------------------------------------------------------

  describe "the store of the aborts" do
    # Before the fix, the table was public: each process could change the
    # reason of each signal. With the linger time :infinity, each abort
    # added a row that stayed.
    test "does not let a different process change the reason of a signal" do
      controller = AbortController.new()
      %{signal: signal, key: key} = controller
      assert AbortStore.abort(signal.ref, make_ref(), :forged, self()) == :already
      refute AbortSignal.aborted?(signal)
      assert AbortController.abort(controller, :real) == :ok
      assert AbortStore.abort(signal.ref, key, :forged, self()) == :already

      assert_raise ArgumentError, fn ->
        :ets.insert(AbortStore, {signal.ref, :forged, 0, 0})
      end

      assert AbortSignal.reason(signal) == :real
    end

    test "ignores each message that it does not know" do
      store = Process.whereis(AbortStore)
      state = :sys.get_state(store)
      assert GenServer.call(store, :unknown) == :denied
      assert GenServer.call(store, {:abort, :not_a_flag, 0, :forged, self()}) == :denied

      for message <- [{:cast, :unknown}, {:info, :sweep}, {:info, {:sweep, make_ref()}}],
          do: deliver(store, message)

      # A wrong message does not start one more sweep.
      assert :sys.get_state(store) == state
    end

    property "keeps each reason for a limited time" do
      check all(linger <- one_of([integer(0..60_000), constant(:infinity)]), max_runs: 20) do
        Application.put_env(:web, :linger, linger)
        controller = AbortController.new()
        start = System.monotonic_time(:millisecond)
        assert AbortController.abort(controller, :real) == :ok
        elapsed = System.monotonic_time(:millisecond) - start
        limit = if linger == :infinity, do: 5_000, else: linger

        case :ets.lookup(AbortStore, controller.signal.ref) do
          [{_flag, :real, end_time, _order}] ->
            assert (end_time - start) in limit..(limit + elapsed)

          # A sweep removed the row of a short linger time.
          [] ->
            assert limit <= elapsed + 1_000
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # A read of the state of a signal (audit M-8)
  # ---------------------------------------------------------------------------

  describe "a read of the state of a signal" do
    # Before the fix, `throw_if_aborted/1` made two calls to the process of
    # the signal. A process that did not answer stopped the caller for
    # 10,001 ms, and then the call raised an "AbortError", but the signal did
    # not abort. `aborted?/1` and `reason/1` waited 5,000 ms, and gave `true`
    # and an "AbortError".
    test "does not wait for the process of a signal that does not answer" do
      signal = AbortController.new().signal
      {:ok, subscription} = AbortSignal.subscribe(signal)

      {elapsed, results} =
        while_suspended(LazyProcess.whereis(signal), fn ->
          :timer.tc(
            fn ->
              {AbortSignal.throw_if_aborted(signal), AbortSignal.aborted?(signal),
               AbortSignal.reason(signal)}
            end,
            :millisecond
          )
        end)

      assert results == {:ok, false, nil}
      assert elapsed < 1_000
      assert AbortSignal.unsubscribe(subscription) == :ok
    end

    test "gives the reason while the steps of the abort run, also after the linger time" do
      Application.put_env(:web, :linger, 0)
      controller = controller_with_slow_steps()
      signal = controller.signal
      aborter = spawn(fn -> AbortController.abort(controller, :slow) end)
      assert_receive {:in_steps, ^aborter}

      [{_flag, :slow, end_time, _order}] = :ets.lookup(AbortStore, signal.ref)
      pass_time(end_time)
      sweep_aborts()

      while_suspended(LazyProcess.whereis(signal), fn ->
        assert AbortSignal.aborted?(signal)
        assert AbortSignal.reason(signal) == :slow
        assert catch_error(AbortSignal.throw_if_aborted(signal)) == :slow
      end)

      # The process of the signal stops after the steps. The store then
      # removes the reason, and the reason is the default reason.
      send(aborter, :go)
      assert LazyProcess.await_stop(signal) == :ok
      sweep_aborts()
      assert :ets.lookup(AbortStore, signal.ref) == []
      assert AbortSignal.aborted?(signal)
      assert %Web.DOMException{name: "AbortError"} = AbortSignal.reason(signal)
    end

    # The process of an event target reads the signal of a listener at the
    # add, and never sends a message to a signal and waits for it (audit
    # M-8). The read sends no message, for each kind of signal. A signal on
    # a different node needs a call: the read does not know its state.
    test "at the add of a listener, sends no message" do
      live = AbortController.new()
      any = AbortSignal.any([live.signal, AbortSignal.timeout(1_000_000)])
      source = AbortController.new()
      any_aborted = AbortSignal.any([live.signal, source.signal])
      :ok = AbortController.abort(source, :stop)
      remote = %{live.signal | ref: Signals.remote_ref()}
      remote_timeout = %{remote | kind: {:timeout, 0, 0, self()}}
      now = System.monotonic_time(:millisecond)
      ended = %{AbortSignal.timeout(0) | kind: {:timeout, now, 0, self()}}
      with_remote = %{any | kind: {:any, 0, [live.signal, remote]}}
      aborted_with_remote = %{any | kind: {:any, 0, [source.signal, remote]}}

      # A signal whose process runs the steps of its abort.
      in_steps = controller_with_slow_steps()
      aborter = spawn(fn -> AbortController.abort(in_steps, :slow) end)
      assert_receive {:in_steps, ^aborter}

      for {signal, expected} <- [
            {nil, false},
            {:not_a_signal, false},
            {AbortSignal.abort(:stop), true},
            {live.signal, false},
            {in_steps.signal, true},
            {source.signal, true},
            {AbortSignal.timeout(1_000_000), false},
            {ended, true},
            {any, false},
            {any_aborted, true},
            {AbortSignal.__dependent__(nil), false},
            {remote, :unknown},
            {remote_timeout, :unknown},
            {with_remote, :unknown},
            {aborted_with_remote, true}
          ] do
        assert Signals.sent_by(fn -> AbortSignal.__aborted_here__(signal) end) == {expected, []},
               inspect(signal)
      end

      send(aborter, :go)
    end

    # The state of a signal is on its node: a read of a signal of a different
    # node makes one call to that node.
    @tag :cluster
    test "reads a signal on a different node with a call to that node" do
      {_peer, node} = Web.TestCluster.start_peer()
      {:ok, owner} = :erpc.call(node, Agent, :start, [AbortController, :new, []])
      controller = :erpc.call(node, Agent, :get, [owner, Function, :identity, []])
      signal = controller.signal
      assert node(signal.ref) == node

      assert AbortSignal.throw_if_aborted(signal) == :ok
      refute AbortSignal.aborted?(signal)
      assert AbortSignal.reason(signal) == nil

      assert :erpc.call(node, AbortController, :abort, [controller, :remote]) == :ok
      assert AbortSignal.aborted?(signal)
      assert catch_error(AbortSignal.throw_if_aborted(signal)) == :remote
      assert AbortSignal.reason(signal) == :remote
    end
  end

  # ---------------------------------------------------------------------------
  # The timers (audit L-33)
  # ---------------------------------------------------------------------------

  describe "the timers" do
    # Before the fix, `set_interval(f, 0)` ran 344,465 callbacks in a
    # second. From the sixth callback, each callback waits 4 ms at least:
    # thus no more than 5 + 1 + elapsed / 4 ms callbacks run.
    test "an interval of 0 ms runs no more than one callback in 4 ms" do
      counter = :counters.new(1, [])
      start = System.monotonic_time()
      interval = Web.set_interval(fn -> :counters.add(counter, 1, 1) end, 0)
      test = self()
      _timer = Web.set_timeout(fn -> send(test, :done) end, 100)
      assert_receive :done
      :ok = Web.clear_interval(interval)
      elapsed = System.convert_time_unit(System.monotonic_time() - start, :native, :millisecond)
      assert :counters.get(counter, 1) <= 6 + div(elapsed, 4)
    end

    # Before the fix, the timers of a process that stopped stayed in the
    # timer server of the node until their end: 20,000 timers grew its
    # heap from 3 KiB to 4,972 KiB, for up to 24.8 days.
    test "the timers of the processes that stopped do not stay" do
      true = :erlang.memory(:total) < 1_000_000_000
      test = self()

      hosts =
        for _count <- 1..2_000 do
          {pid, monitor} =
            spawn_monitor(fn ->
              timer = Web.set_timeout(fn -> :ok end, 3_600_000)
              send(test, {:timer, self(), timer})
            end)

          assert_receive {:timer, ^pid, {host, _gate}}
          assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
          host
        end

      for host <- hosts, do: assert_down(host)
    end

    test "a host ignores each message that it does not know" do
      {_holder, timer} = in_process(fn -> Web.set_timeout(fn -> :ok end, 3_600_000) end)
      {host, _gate} = timer
      state = :sys.get_state(host)
      [tref] = Map.keys(state.timers)

      # A timer of a different holder does not go into the host.
      {_other, {other_host, _other_gate}} =
        in_process(fn -> Web.set_timeout(fn -> :ok end, 3_600_000) end)

      [other_tref] = Map.keys(:sys.get_state(other_host).timers)
      other_timer = :sys.get_state(other_host).timers[other_tref]
      assert GenServer.call(host, {:arm, other_timer, 0}) == :denied
      assert GenServer.call(host, :unknown) == :denied

      for message <- [
            {:cast, {:clear, :atomics.new(1, signed: false)}},
            {:cast, :unknown},
            {:info, {:timeout, make_ref(), :fire}},
            {:info, {:timeout, tref, :other}},
            {:info, {:DOWN, make_ref(), :process, self(), :normal}},
            {:info, :unknown}
          ],
          do: deliver(host, message)

      assert :sys.get_state(host) == state
      assert is_integer(:erlang.read_timer(tref))
    end

    property "a host ignores a message that it does not know" do
      {_holder, {host, _gate}} =
        in_process(fn -> Web.set_timeout(fn -> :ok end, 3_600_000) end)

      state = :sys.get_state(host)

      check all(
              message <- term(),
              kind <- member_of([:call, :cast, :info]),
              max_runs: 100
            ) do
        result = deliver(host, {kind, message})
        if kind == :call, do: assert(result == :denied)
        assert :sys.get_state(host) == state
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Wrong messages to the store of an event target
  # ---------------------------------------------------------------------------

  describe "the store of an event target" do
    test "keeps the listener of a live process after a wrong message :DOWN" do
      target = EventTarget.new()
      test = self()

      {listener, _target} =
        in_process(fn ->
          EventTarget.add_event_listener(target, "x", fn -> send(test, :listener) end)
        end)

      deliver(target.pid, {:info, {:DOWN, make_ref(), :process, listener, :forged}})
      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      assert_received :listener
      Process.exit(listener, :kill)
    end

    test "keeps a listener of a message port after a wrong message :DOWN" do
      %{port1: port1, port2: port2} = Web.MessageChannel.new()
      test = self()

      {listener, _port} =
        in_process(fn ->
          Web.EventTarget.add_event_listener(port2, "message", fn event ->
            send(test, {:message, event.data})
          end)
        end)

      store = :sys.get_state(port2.address).target.store
      deliver(store, {:info, {:DOWN, make_ref(), :process, listener, :forged}})
      Web.MessagePort.start(port2)
      Web.MessagePort.post_message(port1, :ping)
      assert_receive {:message, :ping}
      Process.exit(listener, :kill)
    end

    property "ignores each message that it does not know" do
      check all(
              messages <-
                list_of(
                  one_of([
                    tuple({constant(:info), term()}),
                    tuple({constant(:cast), term()}),
                    tuple({constant(:call), term()}),
                    tuple({constant(:call), tuple({constant(:listeners), term()})})
                  ]),
                  max_length: 8
                ),
              max_runs: 50
            ) do
        target = EventTarget.new()
        test = self()
        EventTarget.add_event_listener(target, "x", fn -> send(test, :listener) end)
        for message <- messages, do: deliver(target.pid, message)

        assert Process.alive?(target.pid)
        {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
        assert_received :listener
      end
    end

    # Before the fix, a process removed a listener with a signal with the
    # message of its abort steps and a number that it guessed (audit M-11).
    test "removes a listener with a signal only at the abort of the signal" do
      controller = AbortController.new()
      target = EventTarget.new()
      test = self()
      callback = fn -> send(test, :listener) end
      EventTarget.add_event_listener(target, "x", callback, signal: controller.signal)

      for id <- 0..3, do: deliver(target.pid, {:call, {:listeners, {:remove_id, id}}})

      for _attempt <- 1..3,
          do: deliver(target.pid, {:call, {:listeners, {:remove_watched, make_ref()}}})

      # A handle with a token that the target has already adds nothing.
      [{token, _id}] = Map.to_list(:sys.get_state(target.pid).listeners.watched)
      add = {:add, "x", fn -> :ok end, %{}, {self(), token}}
      deliver(target.pid, {:call, {:listeners, add}})

      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      assert_received :listener
      assert map_size(:sys.get_state(target.pid).listeners.entries) == 1

      assert AbortController.abort(controller, :stop) == :ok
      {_target, true} = EventTarget.dispatch_event(target, Event.new("x"))
      refute_received :listener
    end

    test "cannot stop a target with no use before the linger time" do
      Application.put_env(:web, :linger, 100)
      {owner, target} = in_process(&EventTarget.new/0)
      stop_owner(target.pid, owner)
      assert_down_when_owner_gone(target)
    end
  end

  # ---------------------------------------------------------------------------
  # The listener process of a message port (audit second-pass Informational 3)
  # ---------------------------------------------------------------------------

  # The function of a forged task: it sends a message to the test, and
  # makes no event.
  def forged_build(test) do
    send(test, :forged)
    nil
  end

  describe "the listener process of a message port" do
    # Before the fix, each process could give a task to the listener process
    # of a port or a channel: the process ran the function of the task, and
    # fired its event as a trusted event. A cast :stop from each process
    # stopped the events of the port.
    property "runs a task and stops only with the key of its owner" do
      test = self()
      %{port1: port1, port2: port2} = Web.MessageChannel.new()

      Web.EventTarget.add_event_listener(port2, "message", fn event ->
        send(test, {:message, event.data})
      end)

      Web.MessagePort.start(port2)
      listener = :sys.get_state(port2.address).target.listener

      task = %{
        build: {__MODULE__, :forged_build, [test]},
        snapshot: %Web.AsyncContext.Snapshot{},
        target: nil,
        store: nil
      }

      wrong_key = one_of([constant(:atomics.new(1, signed: false)), constant(make_ref()), term()])

      check all(
              messages <-
                list_of(
                  one_of([
                    constant({:cast, {:task, task}}),
                    map(wrong_key, &{:cast, {:task, &1, task}}),
                    constant({:cast, :stop}),
                    map(wrong_key, &{:cast, {:stop, &1}}),
                    tuple({constant(:cast), term()}),
                    tuple({constant(:info), term()})
                  ]),
                  max_length: 6
                ),
              max_runs: 50
            ) do
        for message <- messages, do: deliver(listener, message)

        refute_received :forged
        assert Process.alive?(listener)
        Web.MessagePort.post_message(port1, :ping)
        assert_receive {:message, :ping}
      end
    end
  end

  defp assert_down_when_owner_gone(target) do
    # The store got the stop of its owner. A message `:timeout` from a
    # different process does not stop it.
    assert :sys.get_state(target.pid).owner_down?
    deliver(target.pid, {:info, :timeout})
    assert Process.alive?(target.pid)
    assert_down(target.pid)
  end

  # Stops the owner, and returns when the process `pid` handled the stop.
  defp stop_owner(pid, owner) do
    down? = fn message -> match?({:DOWN, _ref, :process, ^owner, _reason}, message) end
    Signals.after_message(pid, down?, fn -> Process.exit(owner, :kill) end)
  end
end
