defmodule Web.GovernorTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Web, only: [await: 1, using: 2]
  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.AbortableGovernor
  alias Web.AsyncContext.Variable
  alias Web.CountingGovernor
  alias Web.Governor
  alias Web.GovernorToken
  alias Web.Promise
  alias Web.Test.Poll

  doctest Web.Governor
  doctest Web.GovernorToken
  doctest Web.AbortableGovernor
  doctest Web.CountingGovernor

  defmodule TrackingDispatcher do
    @behaviour Web.Dispatcher

    # The dispatcher tells the test that it started. Then it waits until the
    # test lets it continue. Thus the test controls the work that runs at
    # the same time.
    def fetch(%Web.Request{} = request) do
      tracker = Keyword.fetch!(request.options, :tracker)
      test_pid = Keyword.fetch!(request.options, :test_pid)

      Agent.update(tracker, fn %{current: current, max: max} = state ->
        next = current + 1
        %{state | current: next, max: Kernel.max(max, next)}
      end)

      send(test_pid, {:job_started, self()})

      receive do
        :finish -> :ok
      end

      Agent.update(tracker, fn %{current: current} = state ->
        %{state | current: max(current - 1, 0)}
      end)

      {:ok, Web.Response.__network__(status: 200, body: ["ok"], url: Web.URL.href(request.url))}
    end
  end

  test "new/1 validates capacity" do
    assert_raise ArgumentError, ~r/non-negative integer/, fn ->
      CountingGovernor.new(-1)
    end

    assert_raise ArgumentError, ~r/non-negative integer/, fn ->
      CountingGovernor.new(dynamic("2"))
    end
  end

  test "acquire/1 resolves immediately under capacity" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    assert %GovernorToken{} = token
    assert token.governor == governor
    assert governor_state(governor).in_use == 1

    # The release is a cast from this process. The call of governor_state/1
    # comes after it, thus the governor handled it.
    assert :ok = GovernorToken.release(token)
    assert governor_state(governor).in_use == 0
  end

  describe "the life of a governor from new/1" do
    @linger 60

    setup do
      previous = Application.get_env(:web, :linger)
      Application.put_env(:web, :linger, @linger)

      on_exit(fn ->
        if previous == nil do
          Application.delete_env(:web, :linger)
        else
          Application.put_env(:web, :linger, previous)
        end
      end)
    end

    # Makes a governor in a process, and returns after that process stopped.
    defp governor_of_stopped_owner(capacity, exit_reason \\ :normal) do
      parent = self()

      {owner, monitor} =
        spawn_monitor(fn ->
          send(parent, {:governor, CountingGovernor.new(capacity)})
          if exit_reason != :normal, do: exit(exit_reason)
        end)

      assert_receive {:governor, governor}, 500
      assert_receive {:DOWN, ^monitor, :process, ^owner, _reason}, 500
      governor
    end

    defp assert_stops(governor, timeout \\ 1_000) do
      monitor = Process.monitor(governor.pid)
      # The reason is `:noproc` if the governor stopped before this monitor.
      assert_receive {:DOWN, ^monitor, :process, _pid, reason}, timeout
      assert reason in [:normal, :noproc]
    end

    defp refute_stops(governor, time) do
      monitor = Process.monitor(governor.pid)
      refute_receive {:DOWN, ^monitor, :process, _pid, _reason}, time
      Process.demonitor(monitor, [:flush])
    end

    test "stays while its owner is alive" do
      governor = CountingGovernor.new(1)
      refute_stops(governor, 4 * @linger)

      token = await(Governor.acquire(governor))
      assert :ok = GovernorToken.release(token)
      refute_stops(governor, 4 * @linger)
    end

    test "stops after the linger time when its owner stopped and it has no use" do
      governor = governor_of_stopped_owner(1)
      assert Process.alive?(governor.pid)
      assert_stops(governor)
    end

    test "stops with no linger time when its owner stopped with a failure" do
      Application.put_env(:web, :linger, 60_000)
      governor = governor_of_stopped_owner(1, :failure)
      assert_stops(governor, 500)
    end

    test "can be used by a different process in the linger time" do
      governor = governor_of_stopped_owner(1)

      token = await(Governor.acquire(governor))
      assert %GovernorToken{} = token

      # A token in use keeps the governor.
      refute_stops(governor, 4 * @linger)

      assert :ok = GovernorToken.release(token)
      assert_stops(governor)
    end

    test "stays while an acquisition waits" do
      governor = governor_of_stopped_owner(0)
      waiting = Governor.acquire(governor)

      refute_stops(governor, 4 * @linger)
      assert Promise.peek(waiting) == :pending
    end

    test "answers a request in the linger time, and then stops" do
      governor = governor_of_stopped_owner(3)

      assert GenServer.call(governor.pid, :capacity) == 3
      assert Process.alive?(governor.pid)
      assert_stops(governor)
    end

    test "starts the linger time again for each message" do
      # The sleeps are the scenario: each sleep is much shorter than the
      # linger time, and the sum of the sleeps is longer. On a busy machine,
      # a sleep can take much more time. Thus the margin is almost 1 s.
      linger = 16 * @linger
      Application.put_env(:web, :linger, linger)
      governor = governor_of_stopped_owner(1)

      for _ <- 1..18 do
        Process.sleep(@linger)
        token = await(Governor.acquire(governor))
        assert :ok = GovernorToken.release(token)
      end

      assert Process.alive?(governor.pid)
      assert_stops(governor, 3 * linger)
    end

    test "stops after its owner stopped when its last token comes back from a stopped holder" do
      governor = governor_of_stopped_owner(1)

      {holder, monitor} = spawn_monitor(fn -> await(Governor.acquire(governor)) end)
      assert_receive {:DOWN, ^monitor, :process, ^holder, _reason}, 500
      assert_stops(governor)
    end

    test "rejects an acquisition after it stopped" do
      governor = governor_of_stopped_owner(1)
      assert_stops(governor)

      assert %Web.TypeError{message: message} = catch_exit(await(Governor.acquire(governor)))
      assert message =~ "The governor is not available"
    end

    test "uses the handoff time when the linger time is :infinity" do
      Application.put_env(:web, :linger, :infinity)
      governor = governor_of_stopped_owner(1)

      assert {:noreply, _state, 5_000} =
               CountingGovernor.handle_cast({:release, make_ref()}, governor_state(governor))
    end
  end

  describe "a governor from start_link/1" do
    test "has no owner and does not stop" do
      Application.put_env(:web, :linger, 20)
      on_exit(fn -> Application.delete_env(:web, :linger) end)
      parent = self()

      # The process that starts the governor traps exits, as a supervisor.
      starter =
        spawn(fn ->
          Process.flag(:trap_exit, true)
          {:ok, pid} = CountingGovernor.start_link(capacity: 2)
          send(parent, {:started, pid})
          Process.sleep(:infinity)
        end)

      assert_receive {:started, pid}
      governor = CountingGovernor.get(pid)
      assert governor == %CountingGovernor{pid: pid, capacity: 2}

      token = await(Governor.acquire(governor))
      assert :ok = GovernorToken.release(token)

      # The governor must stay after the linger time of 20 ms. This negative
      # check has no other end than a time limit.
      refute_stops(governor, 100)

      Process.exit(starter, :kill)
    end

    test "can have a name and a place in a supervision tree" do
      name = :"governor_#{System.unique_integer([:positive])}"

      # The supervisor of the test has the governor as its child.
      start_supervised!({CountingGovernor, capacity: 1, name: name})

      governor = CountingGovernor.get(name)
      assert governor == %CountingGovernor{pid: name, capacity: 1}

      assert await(Governor.with(governor, fn -> :work end)) == :work

      # A waiter gets its token after a release, also with a name.
      token = await(Governor.acquire(governor))
      waiting = Governor.acquire(governor)
      Poll.eventually(fn -> queue_length(governor) == 1 end)
      assert :ok = GovernorToken.release(token)
      assert %GovernorToken{} = second = await(waiting)
      assert :ok = GovernorToken.release(second)

      # The supervisor starts the governor again after a failure.
      first_pid = Process.whereis(name)
      Process.exit(first_pid, :kill)

      Poll.eventually(fn ->
        is_pid(Process.whereis(name)) and Process.whereis(name) != first_pid
      end)

      assert await(Governor.with(governor, fn -> :again end)) == :again
    end

    test "validates its options" do
      assert_raise KeyError, fn -> CountingGovernor.start_link(name: :no_capacity) end
      assert_raise ArgumentError, fn -> CountingGovernor.start_link(capacity: -1) end
    end

    test "ignores a message that is not for it" do
      %CountingGovernor{pid: pid} = CountingGovernor.new(1)
      before = :sys.get_state(pid)
      send(pid, :not_for_the_governor)
      assert :sys.get_state(pid) == before
      Process.exit(pid, :kill)
    end
  end

  # A process that acquires one token, gives it to the test, and stays alive.
  # The token belongs to this process, thus the process must not stop before
  # the release.
  defp start_holder(governor, label) do
    parent = self()

    spawn_link(fn ->
      token = await(Governor.acquire(governor))
      send(parent, {:acquired, label, token})

      receive do
        :stop -> :ok
      end
    end)
  end

  test "queued acquisitions are granted in FIFO order" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    _second = start_holder(governor, :second)
    Poll.eventually(fn -> queue_length(governor) == 1 end)
    _third = start_holder(governor, :third)
    Poll.eventually(fn -> queue_length(governor) == 2 end)

    assert governor_state(governor).in_use == 1
    assert :ok = GovernorToken.release(token)

    assert_receive {:acquired, :second, second_token}, 500
    refute_receive {:acquired, :third, _token}, 50

    assert :ok = GovernorToken.release(second_token)
    assert_receive {:acquired, :third, third_token}, 500
    assert :ok = GovernorToken.release(third_token)
  end

  test "release/1 is idempotent and wakes exactly one waiter" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    for index <- 1..2, do: start_holder(governor, index)
    Poll.eventually(fn -> queue_length(governor) == 2 end)

    assert :ok = GovernorToken.release(token)
    assert :ok = GovernorToken.release(token)

    assert_receive {:acquired, first_index, first}, 500
    assert first_index in [1, 2]
    refute_receive {:acquired, _index, _token}, 50
    assert governor_state(governor).in_use == 1

    assert :ok = GovernorToken.release(first)
    assert_receive {:acquired, second_index, second}, 500
    assert second_index in [1, 2]
    assert second_index != first_index

    assert :ok = GovernorToken.release(second)
    assert governor_state(governor).in_use == 0
  end

  test "Governor.with/2 releases the token on success" do
    governor = CountingGovernor.new(1)

    assert :ok = await(Governor.with(governor, fn -> :ok end))
    Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
  end

  test "Governor.with/2 adopts nested promises and releases on rejection" do
    governor = CountingGovernor.new(1)

    assert :boom == catch_exit(await(Governor.with(governor, fn -> Promise.reject(:boom) end)))
    Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
  end

  test "Governor.with/2 releases on exception" do
    governor = CountingGovernor.new(1)
    result = catch_exit(await(Governor.with(governor, fn -> raise "broken" end)))

    assert %RuntimeError{message: "broken"} = result
    Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
  end

  test "Governor.with/2 calls the function with no argument, as with(fn) of the proposal" do
    governor = CountingGovernor.new(1)

    # A dynamic call: the compiler gives a warning for a function with one
    # argument, because it is not the type of `with/2`.
    assert_raise FunctionClauseError, fn ->
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(Governor, :with, [governor, fn _token -> :ok end])
    end

    assert governor_state(governor).in_use == 0
  end

  test "Web.using/2 releases a token at the end of its block, as [Symbol.dispose]()" do
    governor = CountingGovernor.new(1)

    result =
      using _token <- await(Governor.acquire(governor)) do
        assert governor_state(governor).in_use == 1
        :done
      end

    assert result == :done
    assert governor_state(governor).in_use == 0

    token = await(Governor.acquire(governor))
    assert :ok = Web.Symbol.Protocol.symbol(token, :async_dispose, [])
    assert :unsupported = Web.Symbol.Protocol.symbol(token, :iterator, [])
    assert governor_state(governor).in_use == 0
  end

  test "Governor.wrap/2 forwards arguments and returns a promise" do
    governor = CountingGovernor.new(1)
    wrapped = Governor.wrap(governor, fn a, b -> a + b end)

    promise = wrapped.(2, 3)
    assert %Promise{} = promise
    assert 5 == await(promise)
  end

  test "Governor.wrap/2 supports arities 0 and 3 through 8" do
    governor = CountingGovernor.new(1)

    assert :zero == governor |> Governor.wrap(fn -> :zero end) |> apply_fun(& &1.()) |> await()

    assert 6 ==
             governor
             |> Governor.wrap(fn a, b, c -> a + b + c end)
             |> apply_fun(& &1.(1, 2, 3))
             |> await()

    assert 10 ==
             governor
             |> Governor.wrap(fn a, b, c, d -> a + b + c + d end)
             |> apply_fun(& &1.(1, 2, 3, 4))
             |> await()

    assert 15 ==
             governor
             |> Governor.wrap(fn a, b, c, d, e -> a + b + c + d + e end)
             |> apply_fun(& &1.(1, 2, 3, 4, 5))
             |> await()

    assert 21 ==
             governor
             |> Governor.wrap(fn a, b, c, d, e, f -> a + b + c + d + e + f end)
             |> apply_fun(& &1.(1, 2, 3, 4, 5, 6))
             |> await()

    assert 28 ==
             governor
             |> Governor.wrap(fn a, b, c, d, e, f, g -> a + b + c + d + e + f + g end)
             |> apply_fun(& &1.(1, 2, 3, 4, 5, 6, 7))
             |> await()

    assert 36 ==
             governor
             |> Governor.wrap(fn a, b, c, d, e, f, g, h -> a + b + c + d + e + f + g + h end)
             |> apply_fun(& &1.(1, 2, 3, 4, 5, 6, 7, 8))
             |> await()
  end

  test "Governor.wrap/2 supports arity 1" do
    governor = CountingGovernor.new(1)
    wrapped = Governor.wrap(governor, fn value -> value * 2 end)

    assert 8 == wrapped.(4) |> await()
  end

  # A function with `arity` arguments that returns the list of them.
  defp function_of_arity(arity) do
    arguments = Enum.map_join(1..arity//1, ", ", &"a#{&1}")
    {fun, _binding} = Code.eval_string("fn #{arguments} -> [#{arguments}] end")
    fun
  end

  test "Governor.wrap/2 supports 0 to 20 arguments, and refuses more" do
    governor = CountingGovernor.new(1)
    wrapped = Governor.wrap(governor, function_of_arity(20))
    assert {:arity, 20} = Function.info(wrapped, :arity)
    assert await(apply(wrapped, Enum.to_list(1..20))) == Enum.to_list(1..20)

    # The evaluator of Erlang makes 20 arguments at most: the function of
    # 21 arguments is in the code of the test.
    too_long = fn _a1,
                  _a2,
                  _a3,
                  _a4,
                  _a5,
                  _a6,
                  _a7,
                  _a8,
                  _a9,
                  _a10,
                  _a11,
                  _a12,
                  _a13,
                  _a14,
                  _a15,
                  _a16,
                  _a17,
                  _a18,
                  _a19,
                  _a20,
                  _a21 ->
      :ok
    end

    assert_raise ArgumentError, ~r/0 to 20 arguments, got: 21/, fn ->
      Governor.wrap(governor, too_long)
    end
  end

  # A governor that gives each token at once, and tells the test about each
  # acquisition and each release.
  defmodule TellingGovernor do
    defstruct [:test]

    def acquire(%__MODULE__{test: test} = governor) do
      ref = make_ref()
      send(test, {:acquired, ref})
      Promise.resolve(%GovernorToken{governor: governor, ref: ref})
    end

    def release_token(%__MODULE__{test: test}, ref) do
      send(test, {:released, ref})
      :ok
    end
  end

  describe "Governor.wrap_iterator/2" do
    alias Web.AsyncIterator, as: Iterator
    alias Web.ReadableStream

    # An enumerable that tells the test about each step, with the token
    # count of the governor at that time.
    defp watched(values, governor) do
      test = self()

      Stream.map(values, fn value ->
        send(test, {:step, value, governor_state(governor).in_use})
        value
      end)
    end

    test "gives the values of an enumerable, one step for each next" do
      governor = CountingGovernor.new(1)
      iterator = Governor.wrap_iterator(governor, watched([:a, :b], governor))

      # The iterator takes no value before the first next. The check of an
      # absence waits a short time: a fault that takes a value too early
      # does it in that time.
      refute_receive {:step, _value, _in_use}, 100

      assert await(Iterator.next(iterator)) == %{value: :a, done: false}
      assert_received {:step, :a, 1}
      refute_receive {:step, :b, _in_use}, 100

      assert await(Iterator.next(iterator)) == %{value: :b, done: false}
      assert_received {:step, :b, 1}
      assert await(Iterator.next(iterator)) == %{value: nil, done: true}
      Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
    end

    test "a step waits for a token of the governor" do
      governor = CountingGovernor.new(1)
      token = await(Governor.acquire(governor))
      iterator = Governor.wrap_iterator(governor, watched([:a], governor))

      next = Iterator.next(iterator)
      Poll.eventually(fn -> queue_length(governor) == 1 end)
      assert Promise.peek(next) == :pending
      refute_received {:step, _value, _in_use}

      GovernorToken.release(token)
      assert await(next) == %{value: :a, done: false}
      assert_received {:step, :a, 1}
    end

    test "the governor limits the steps of two iterators" do
      governor = CountingGovernor.new(1)
      test = self()

      blocking = fn name ->
        Stream.map([name], fn value ->
          send(test, {:started, value, self()})

          receive do
            :go -> value
          end
        end)
      end

      first = Governor.wrap_iterator(governor, blocking.(:first))
      second = Governor.wrap_iterator(governor, blocking.(:second))
      first_next = Iterator.next(first)
      second_next = Iterator.next(second)

      assert_receive {:started, started, step}
      Poll.eventually(fn -> queue_length(governor) == 1 end)
      refute_received {:started, _other, _step}

      send(step, :go)
      assert_receive {:started, _other, other_step}
      send(other_step, :go)

      assert Enum.sort([await(first_next).value, await(second_next).value]) == [:first, :second]
      assert started in [:first, :second]
    end

    test "each step acquires a token and releases it, also a step that raises" do
      governor = %TellingGovernor{test: self()}

      source =
        Stream.map([1, 2], fn value -> if value == 2, do: raise("step failed"), else: value end)

      iterator = Governor.wrap_iterator(governor, source)

      assert await(Iterator.next(iterator)) == %{value: 1, done: false}
      assert_received {:acquired, first}
      assert_received {:released, ^first}

      assert %RuntimeError{message: "step failed"} = catch_exit(await(Iterator.next(iterator)))
      assert_received {:acquired, second}
      assert_received {:released, ^second}
    end

    test "an async iterator is a source, and return/2 stops it" do
      governor = CountingGovernor.new(1)
      source = ReadableStream.from([1, 2, 3])
      iterator = Governor.wrap_iterator(governor, ReadableStream.values(source))

      assert await(Iterator.next(iterator)) == %{value: 1, done: false}
      # The method return() of the iterator has no argument.
      assert await(Iterator.return(iterator, :enough)) == %{value: nil, done: true}

      # The return of the source releases its lock.
      Poll.eventually(fn -> not ReadableStream.locked?(source) end)

      ended = Governor.wrap_iterator(governor, ReadableStream.values(ReadableStream.from([:x])))
      assert await(Iterator.next(ended)) == %{value: :x, done: false}
      assert await(Iterator.next(ended)) == %{value: nil, done: true}
    end

    test "return/2 stops an enumerable" do
      governor = CountingGovernor.new(1)
      test = self()

      source =
        Stream.resource(
          fn -> 0 end,
          fn count -> {[count], count + 1} end,
          fn _count -> send(test, :source_halted) end
        )

      iterator = Governor.wrap_iterator(governor, source)
      assert await(Iterator.next(iterator)) == %{value: 0, done: false}
      assert await(Iterator.return(iterator)) == %{value: nil, done: true}
      assert_receive :source_halted
    end

    test "raises TypeError for a value that is not an iterator" do
      assert_raise Web.TypeError, ~r/not an async iterator or an iterable/, fn ->
        Governor.wrap_iterator(CountingGovernor.new(1), :not_an_iterator)
      end
    end
  end

  test "acquire_abortable/1 rejects when aborted before grant and removes the waiter" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    acquisition = AbortableGovernor.acquire_abortable(governor)
    assert :ok = acquisition.abort.()

    assert %Web.DOMException{name: "AbortError"} =
             catch_exit(await(acquisition.promise))

    assert map_size(governor_state(governor).waiting) == 0
    assert :queue.is_empty(governor_state(governor).queue)

    assert :ok = GovernorToken.release(token)
  end

  test "Governor.with/2 rejects when acquisition fails" do
    governor = CountingGovernor.new(1)
    Process.unlink(governor.pid)
    kill_and_wait(governor.pid)

    assert %Web.TypeError{message: message} =
             catch_exit(await(Governor.with(governor, fn -> :ok end)))

    assert message =~ "The governor is not available"
  end

  # `with(fn)` is an async function of the proposal: an error of
  # `acquire()` rejects its promise.
  test "Governor.with/2 rejects when the governor raises, and does not call the function" do
    defmodule RaisingGovernor do
      defstruct []
      def acquire(_governor), do: raise(ArgumentError, "no token")
    end

    test = self()
    promise = Governor.with(struct!(RaisingGovernor), fn -> send(test, :called) end)
    assert catch_exit(await(promise)) == %ArgumentError{message: "no token"}
    refute_received :called
  end

  describe "the sequence of the calls of one process" do
    defp acquisitions(pid) do
      {:messages, messages} = Process.info(pid, :messages)
      for {:"$gen_cast", {:acquire, waiter, _ref, _holder, _flag}} <- messages, do: waiter
    end

    # The governor does not read its mailbox: an acquisition that a call
    # sent is there when the call returns.
    test "is the sequence of the acquisitions in the mailbox of the governor" do
      governor = CountingGovernor.new(1)
      :sys.suspend(governor.pid)

      calls = [
        fn -> Governor.acquire(governor) end,
        fn -> AbortableGovernor.acquire_abortable(governor).promise end,
        fn -> Governor.with(governor, fn -> :ok end) end,
        Governor.wrap(governor, fn -> :ok end)
      ]

      for index <- 1..80 do
        assert %Promise{} = Enum.at(calls, rem(index, 4)).()
        assert length(acquisitions(governor.pid)) == index
      end

      waiters = acquisitions(governor.pid)
      :sys.resume(governor.pid)

      # The first call has the token, and the others wait in their sequence.
      state = governor_state(governor)
      queue = state.queue |> :queue.to_list() |> Enum.map(&state.waiting[&1].pid)
      assert queue == tl(waiters)
    end

    property "is the sequence of the work, with one token" do
      check all(calls <- list_of(member_of([:with, :wrap, :acquire]), max_length: 12)) do
        governor = CountingGovernor.new(1)
        {:ok, log} = Agent.start_link(fn -> [] end)

        calls
        |> Enum.with_index(&run_call(&1, governor, log, &2))
        |> Promise.all()
        |> await()

        assert Agent.get(log, &Enum.reverse/1) == Enum.to_list(0..(length(calls) - 1)//1)
      end
    end

    defp write(log, index), do: Agent.update(log, &[index | &1])

    defp run_call(:with, governor, log, index),
      do: Governor.with(governor, fn -> write(log, index) end)

    defp run_call(:wrap, governor, log, index),
      do: Governor.wrap(governor, &write(log, &1)).(index)

    defp run_call(:acquire, governor, log, index) do
      governor
      |> Governor.acquire()
      |> Promise.then(fn token ->
        write(log, index)
        GovernorToken.release(token)
      end)
    end
  end

  test "a waiter stops with its owner when a different process keeps the token" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))
    test = self()

    owner =
      spawn(fn ->
        send(test, {:promises, for(_index <- 1..3, do: Governor.acquire(governor))})
        Process.sleep(:infinity)
      end)

    assert_receive {:promises, promises}
    Poll.eventually(fn -> queue_length(governor) == 3 end)
    waiters = for {_ref, waiter} <- governor_state(governor).waiting, do: waiter.pid
    refs = for pid <- waiters ++ Enum.map(promises, & &1.pid), do: Process.monitor(pid)

    Process.exit(owner, :kill)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, :normal}, 2_000)
    Poll.eventually(fn -> governor_state(governor).waiting == %{} end)
    assert GovernorToken.release(token) == :ok
  end

  test "an acquisition of a governor with a name rejects when no process has the name" do
    name = :"#{__MODULE__}.NoGovernor"
    {:ok, pid} = CountingGovernor.start_link(capacity: 1, name: name)
    governor = CountingGovernor.get(name)
    assert %GovernorToken{} = await(Governor.acquire(governor))
    GenServer.stop(pid)

    assert %Web.TypeError{message: message} = catch_exit(await(Governor.acquire(governor)))
    assert message =~ "The governor is not available"
  end

  test "a governor can have a name of a registry" do
    registry = :"#{__MODULE__}.Registry"
    start_supervised!({Registry, keys: :unique, name: registry})
    name = {:via, Registry, {registry, :limit}}
    start_supervised!({CountingGovernor, capacity: 1, name: name})
    governor = CountingGovernor.get(name)
    assert await(Governor.with(governor, fn -> :done end)) == :done
  end

  test "Governor.with/2 gives the rejection of a promise that the callback returns" do
    governor = CountingGovernor.new(1)

    assert :callback_rejected ==
             catch_exit(
               await(
                 Governor.with(governor, fn ->
                   Promise.new(fn _resolve, reject -> reject.(:callback_rejected) end)
                 end)
               )
             )

    assert :settled_rejection ==
             catch_exit(
               await(Governor.with(governor, fn -> Promise.reject(:settled_rejection) end))
             )

    Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
  end

  test "Governor.with/2 limits pending promises to the capacity" do
    governor = CountingGovernor.new(2)
    counter = :counters.new(2, [])
    parent = self()

    work = fn ->
      Promise.new(fn resolve, _reject ->
        :counters.add(counter, 1, 1)
        active = :counters.get(counter, 1)
        if active > :counters.get(counter, 2), do: :counters.put(counter, 2, active)
        send(parent, {:job_started, self()})

        receive do
          :finish -> :ok
        end

        :counters.sub(counter, 1, 1)
        resolve.(active)
      end)
    end

    promises = for _ <- 1..8, do: Governor.with(governor, work)
    finish_two_at_a_time(governor, 8)
    results = await(Promise.all(promises))

    assert length(results) == 8
    assert :counters.get(counter, 2) == 2
    Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
  end

  test "acquire_abortable/1 is best-effort after grant" do
    governor = CountingGovernor.new(1)
    acquisition = AbortableGovernor.acquire_abortable(governor)
    token = await(acquisition.promise)

    assert :ok = acquisition.abort.()
    assert governor_state(governor).in_use == 1

    assert :ok = GovernorToken.release(token)
    assert governor_state(governor).in_use == 0
  end

  test "queued work preserves async context values" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    task =
      Task.async(fn ->
        request_id = Variable.new(name: "request_id")

        Variable.run(request_id, "req-42", fn ->
          await(Governor.with(governor, fn -> Variable.get(request_id) end))
        end)
      end)

    # The work of the task waits in the queue of the governor.
    Poll.eventually(fn -> queue_length(governor) == 1 end)
    assert :ok = GovernorToken.release(token)
    assert Task.await(task, 500) == "req-42"
  end

  # The message that the process of an acquisition sends to the governor.
  defp acquire_message(waiter_ref, flag \\ :atomics.new(1, signed: false)) do
    {:acquire, self(), waiter_ref, self(), flag}
  end

  defp empty_state do
    %{
      owner: nil,
      linger: nil,
      capacity: 1,
      in_use: 0,
      queue: :queue.new(),
      stale: 0,
      active_tokens: %{},
      holder_monitors: %{},
      waiting: %{},
      waiter_monitors: %{}
    }
  end

  test "dead waiting processes are cleaned up before the next grant" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    waiter =
      spawn(fn ->
        GenServer.cast(governor.pid, acquire_message(make_ref()))
        Process.sleep(:infinity)
      end)

    Poll.eventually(fn -> map_size(governor_state(governor).waiting) == 1 end)

    Process.exit(waiter, :kill)
    Poll.eventually(fn -> map_size(governor_state(governor).waiting) == 0 end)
    assert queue_length(governor) == 0

    assert :ok = GovernorToken.release(token)
    assert governor_state(governor).in_use == 0
  end

  test "an acquisition that was aborted before it came to the governor is rejected" do
    waiter_ref = make_ref()
    flag = :atomics.new(1, signed: false)
    :atomics.put(flag, 1, 1)

    assert {:noreply, next_state} =
             CountingGovernor.handle_cast(acquire_message(waiter_ref, flag), empty_state())

    assert_receive {:governor_rejected, ^waiter_ref, %Web.DOMException{name: "AbortError"}}
    assert next_state == empty_state()
  end

  test "an abort, a release, and a DOWN message that are not known do not change the state" do
    state = empty_state()

    assert {:noreply, ^state} = CountingGovernor.handle_cast({:abort_waiter, make_ref()}, state)
    assert {:noreply, ^state} = CountingGovernor.handle_cast({:release, make_ref()}, state)

    assert {:noreply, ^state} =
             CountingGovernor.handle_info({:DOWN, make_ref(), :process, self(), :normal}, state)
  end

  # M-12: a cast that the governor did not know stopped the governor, and
  # its tokens and its waiters went away.
  test "a call, a cast, and an acquisition of a wrong form do not change the governor" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))
    waiting = Governor.acquire(governor)
    before = await_waiters(governor, 1)
    [waiter_ref] = Map.keys(before.waiting)
    flag = :atomics.new(1, signed: false)

    for message <- [
          :hello,
          {:acquire, :x},
          {:acquire, :not_a_pid, make_ref(), self(), flag},
          # The flag is not an array of atomics.
          {:acquire, self(), make_ref(), self(), make_ref()},
          # The reference of a waiter that waits.
          {:acquire, self(), waiter_ref, self(), flag}
        ],
        do: GenServer.cast(governor.pid, message)

    assert {:timeout, _call} = catch_exit(GenServer.call(governor.pid, :hello, 0))
    assert governor_state(governor) == before
    assert :ok = GovernorToken.release(token)
    assert %GovernorToken{} = await(waiting)
  end

  # M-12: an abort and the stop of a waiter read the full queue. Thus the
  # stop of 20,000 waiters cost 24.9 times the time of 5,000.
  test "the removal of a waiter costs constant time, also with a long queue" do
    for removal <- [:abort, :stop] do
      small = removal_cost(removal, 2_000)
      large = removal_cost(removal, 4_000)

      assert large < 2.5 * small,
             "#{removal}: 2,000 removals cost #{small} reductions, 4,000 cost #{large}"
    end
  end

  test "an abort of a registered waiter removes it and rejects its acquisition" do
    waiter_ref = make_ref()
    monitor_ref = Process.monitor(self())

    try do
      waiter = %{waiter_ref: waiter_ref, pid: self(), holder: self(), monitor_ref: monitor_ref}

      state = %{
        empty_state()
        | in_use: 1,
          queue: :queue.from_list([waiter_ref]),
          waiting: %{waiter_ref => waiter},
          waiter_monitors: %{monitor_ref => waiter_ref}
      }

      assert {:noreply, next_state} =
               CountingGovernor.handle_cast({:abort_waiter, waiter_ref}, state)

      assert_receive {:governor_rejected, ^waiter_ref, %Web.DOMException{name: "AbortError"}}
      refute Map.has_key?(next_state.waiting, waiter_ref)
      refute Map.has_key?(next_state.waiter_monitors, monitor_ref)
      assert :queue.is_empty(next_state.queue)
    after
      Process.demonitor(monitor_ref, [:flush])
    end
  end

  test "an abort after the grant keeps no data in the governor" do
    governor = CountingGovernor.new(1)
    before = governor_state(governor)

    for _ <- 1..50 do
      acquisition = AbortableGovernor.acquire_abortable(governor)
      token = await(acquisition.promise)
      assert :ok = acquisition.abort.()
      assert :ok = GovernorToken.release(token)
    end

    Poll.eventually(fn -> governor_state(governor) == before end)
  end

  test "release and abort are harmless after the governor process stops" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    kill_and_wait(governor.pid)

    acquisition = AbortableGovernor.acquire_abortable(governor)

    assert :ok = GovernorToken.release(token)
    assert :ok = acquisition.abort.()
    assert %Web.TypeError{} = catch_exit(await(acquisition.promise))
  end

  test "acquire/1 rejects when the governor process is gone" do
    governor = CountingGovernor.new(1)
    kill_and_wait(governor.pid)

    assert %Web.TypeError{message: message} = catch_exit(await(Governor.acquire(governor)))
    assert message =~ "The governor is not available"
  end

  test "acquire/1 rejects when the governor process stops during the wait" do
    governor = CountingGovernor.new(1)
    _token = await(Governor.acquire(governor))

    waiting = Governor.acquire(governor)
    Poll.eventually(fn -> queue_length(governor) == 1 end)
    Process.exit(governor.pid, :kill)

    assert %Web.TypeError{} = catch_exit(await(waiting))
  end

  describe "the holder of a token" do
    # Runs `fun` in a process, and returns after that process stopped.
    defp in_stopped_process(fun, exit_reason \\ :normal) do
      {pid, monitor} =
        spawn_monitor(fn ->
          fun.()
          if exit_reason != :normal, do: exit(exit_reason)
        end)

      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1_000
    end

    test "is the process that acquired it: the token comes back when the process stops" do
      for exit_reason <- [:normal, :failure, :kill] do
        governor = CountingGovernor.new(1)
        in_stopped_process(fn -> await(Governor.acquire(governor)) end, exit_reason)

        Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
        assert governor_state(governor).active_tokens == %{}
        assert governor_state(governor).holder_monitors == %{}

        # The capacity is not lost.
        assert %GovernorToken{} = token = await(Governor.acquire(governor))
        assert :ok = GovernorToken.release(token)
      end
    end

    test "gives its token to the next waiter when it stops" do
      governor = CountingGovernor.new(1)
      first = start_holder(governor, :first)
      assert_receive {:acquired, :first, _token}, 500

      _second = start_holder(governor, :second)
      Poll.eventually(fn -> queue_length(governor) == 1 end)

      Process.unlink(first)
      Process.exit(first, :kill)
      assert_receive {:acquired, :second, token}, 500
      assert governor_state(governor).in_use == 1
      assert :ok = GovernorToken.release(token)
    end

    test "is not the process of a promise: the token stays after that process stopped" do
      governor = CountingGovernor.new(1)
      parent = self()

      # The acquisition runs in the process of the promise. The owner of that
      # process is the test process.
      promise =
        Promise.new(fn resolve, _reject ->
          send(parent, {:executor, self()})
          resolve.(await(Governor.acquire(governor)))
        end)

      assert_receive {:executor, executor}
      token = await(promise)
      monitor = Process.monitor(executor)
      assert_receive {:DOWN, ^monitor, :process, ^executor, _reason}

      # The governor must not monitor the process of the promise. If it does,
      # the monitor is in this list, or the governor gets the DOWN message
      # before the call of governor_state/1.
      {:monitors, monitors} = Process.info(governor.pid, :monitors)
      refute {:process, executor} in monitors
      assert governor_state(governor).in_use == 1

      assert :ok = GovernorToken.release(token)
      assert governor_state(governor).in_use == 0
    end

    test "can release a token after the governor took it back, with no effect" do
      governor = CountingGovernor.new(2)
      parent = self()

      in_stopped_process(fn -> send(parent, {:token, await(Governor.acquire(governor))}) end)
      assert_receive {:token, stale}
      Poll.eventually(fn -> governor_state(governor).in_use == 0 end)

      current = await(Governor.acquire(governor))
      assert :ok = GovernorToken.release(stale)
      # The release is a cast from this process. The call of
      # governor_state/1 comes after it, thus the governor handled it.
      assert governor_state(governor).in_use == 1
      assert :ok = GovernorToken.release(current)
    end

    test "of Governor.with/2 is the owner: the token comes back when the owner stops" do
      governor = CountingGovernor.new(1)
      parent = self()

      in_stopped_process(fn ->
        owner = self()

        Governor.with(governor, fn ->
          work = Promise.new(fn _resolve, _reject -> Process.sleep(:infinity) end)
          send(parent, {:work, self()})
          send(owner, :work_started)
          work
        end)

        # The owner stops when the work has the token.
        receive do
          :work_started -> :ok
        end
      end)

      # The work stopped with its owner, and the governor has its capacity.
      assert_receive {:work, work}
      monitor = Process.monitor(work)
      assert_receive {:DOWN, ^monitor, :process, ^work, _reason}, 5_000
      Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
      assert await(Governor.with(governor, fn -> :next end)) == :next
    end

    test "of Governor.with/2 keeps the token for the full time of the work" do
      governor = CountingGovernor.new(1)
      parent = self()

      slow =
        Governor.with(governor, fn ->
          send(parent, {:holder, self()})

          Promise.new(fn resolve, _reject ->
            send(parent, {:work, self()})

            receive do
              :finish -> resolve.(:slow)
            end
          end)
        end)

      assert_receive {:holder, holder}
      assert_receive {:work, work}

      # The process of with/2 waits for the work. If it releases the token
      # too early, it sends the release before this wait.
      Poll.eventually(fn -> Process.info(holder, :status) == {:status, :waiting} end)
      assert governor_state(governor).in_use == 1

      send(work, :finish)
      assert await(slow) == :slow
      Poll.eventually(fn -> governor_state(governor).in_use == 0 end)
    end
  end

  test "governor-limited fetch usage caps concurrent dispatcher work" do
    {:ok, tracker} = Agent.start_link(fn -> %{current: 0, max: 0} end)
    governor = CountingGovernor.new(2)
    parent = self()

    requests =
      for label <- 1..5 do
        Governor.with(governor, fn ->
          request = Web.Request.new("mock://#{label}", tracker: tracker, test_pid: parent)
          Web.fetch(%{request | dispatcher: TrackingDispatcher})
        end)
      end

    finish_two_at_a_time(governor, 5)
    responses = await(Promise.all(requests))

    assert length(responses) == 5
    assert Enum.all?(responses, &match?(%Web.Response{status: 200}, &1))
    assert Agent.get(tracker, & &1.max) == 2
  end

  defp governor_state(governor) do
    :sys.get_state(governor.pid)
  end

  # Returns the state of the governor when `count` acquisitions wait.
  defp await_waiters(governor, count) do
    Poll.eventually(fn ->
      state = governor_state(governor)
      map_size(state.waiting) == count && state
    end)
  end

  # The reductions of `count` removals of waiters (`:abort` or `:stop`) from
  # the queue of a governor, in a new process with a large heap.
  defp removal_cost(removal, count) do
    parent = self()
    tag = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          {:ok, state} = CountingGovernor.init(%{capacity: 1, owner: nil, linger: nil})
          [_granted | refs] = for _index <- 0..count, do: make_ref()
          flag = :atomics.new(1, signed: false)

          # The waiter is a different process: the messages of the governor
          # to it do not go to the mailbox of this process.
          waiter = spawn_link(fn -> receive(do: (:stop -> :ok)) end)

          state =
            Enum.reduce([make_ref() | refs], state, fn ref, state ->
              message = {:acquire, waiter, ref, waiter, flag}
              {:noreply, state} = CountingGovernor.handle_cast(message, state)
              state
            end)

          messages = Enum.map(refs, &removal_message(removal, &1, state))
          {:reductions, before} = Process.info(self(), :reductions)

          state =
            Enum.reduce(messages, state, fn {callback, message}, state ->
              {:noreply, state} = apply(CountingGovernor, callback, [message, state])
              state
            end)

          {:reductions, later} = Process.info(self(), :reductions)
          send(waiter, :stop)
          assert :queue.is_empty(state.queue)
          send(parent, {tag, later - before})
        end,
        [:monitor, min_heap_size: 1_000_000]
      )

    receive do
      {^tag, cost} ->
        assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
        cost

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  defp removal_message(:abort, ref, _state), do: {:handle_cast, {:abort_waiter, ref}}

  defp removal_message(:stop, ref, state) do
    waiter = state.waiting[ref]
    {:handle_info, {:DOWN, waiter.monitor_ref, :process, waiter.pid, :killed}}
  end

  defp queue_length(governor) do
    governor
    |> governor_state()
    |> Map.fetch!(:queue)
    |> :queue.len()
  end

  defp apply_fun(value, fun), do: fun.(value)

  # Stops a process, and returns after it stopped.
  defp kill_and_wait(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  # Lets `count` jobs of a governor with the capacity 2 end. Each job sends
  # `{:job_started, pid}`, and then it waits for `:finish`. The helper waits
  # until two jobs run and the other jobs wait in the queue of the governor.
  # Then it lets the oldest job end each time that a new job starts. Thus
  # two jobs run at the same time, with no time limit.
  defp finish_two_at_a_time(governor, count) do
    first = assert_job_started()
    second = assert_job_started()
    Poll.eventually(fn -> queue_length(governor) == count - 2 end)

    {oldest, newest} =
      Enum.reduce(3..count//1, {first, second}, fn _index, {oldest, newest} ->
        send(oldest, :finish)
        {newest, assert_job_started()}
      end)

    send(oldest, :finish)
    send(newest, :finish)
  end

  defp assert_job_started do
    assert_receive {:job_started, pid}, 1_000
    pid
  end
end
