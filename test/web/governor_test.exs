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
  alias Web.Test.LazyProcess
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
    test "has no process with no use" do
      {:links, links} = Process.info(self(), :links)
      {:monitored_by, monitors} = Process.info(self(), :monitored_by)
      governors = for capacity <- 0..100, do: CountingGovernor.new(capacity)

      assert Enum.all?(governors, &(LazyProcess.whereis(&1) == nil))
      assert Process.info(self(), :links) == {:links, links}
      assert Process.info(self(), :monitored_by) == {:monitored_by, monitors}
    end

    test "has one process while a token is in use, and none after the release" do
      governor = CountingGovernor.new(2)
      first = await(Governor.acquire(governor))
      pid = LazyProcess.whereis(governor)
      assert is_pid(pid)

      second = await(Governor.acquire(governor))
      assert LazyProcess.whereis(governor) == pid

      monitor = Process.monitor(pid)
      assert :ok = GovernorToken.release(first)
      assert governor_state(governor).in_use == 1
      assert :ok = GovernorToken.release(second)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      assert LazyProcess.whereis(governor) == nil
    end

    test "has a process while an acquisition waits, and none after its abort" do
      governor = CountingGovernor.new(0)
      acquisition = AbortableGovernor.acquire_abortable(governor)
      assert map_size(governor_state(governor).waiting) == 1
      assert Promise.peek(acquisition.promise) == :pending

      assert :ok = acquisition.abort.()
      assert %Web.DOMException{name: "AbortError"} = catch_exit(await(acquisition.promise))
      assert :ok = LazyProcess.await_stop(governor)
    end

    test "starts a new process for each use after the stop" do
      governor = CountingGovernor.new(1)

      pids =
        for _ <- 1..5 do
          token = await(Governor.acquire(governor))
          pid = LazyProcess.whereis(governor)
          assert :ok = GovernorToken.release(token)
          assert :ok = LazyProcess.await_stop(governor)
          pid
        end

      assert pids == Enum.uniq(pids)
    end

    test "is one governor for its copies in different processes" do
      governor = CountingGovernor.new(1)
      token = await(Governor.acquire(governor))
      task = Task.async(fn -> await(Governor.with(governor, fn -> :work end)) end)

      # The copy of the task waits for the token of this process.
      await_waiters(governor, 1)
      assert :ok = GovernorToken.release(token)
      assert Task.await(task) == :work
      assert :ok = LazyProcess.await_stop(governor)
    end

    test "does not depend on the process that made it" do
      governor = fn -> CountingGovernor.new(1) end |> Task.async() |> Task.await()
      assert await(Governor.with(governor, fn -> :work end)) == :work
    end

    test "has no process after its holder and its waiters stopped" do
      governor = CountingGovernor.new(1)

      {holder, monitor} =
        spawn_monitor(fn ->
          await(Governor.acquire(governor))
          _waiting = Governor.acquire(governor)
          exit(:failure)
        end)

      assert_receive {:DOWN, ^monitor, :process, ^holder, :failure}
      assert :ok = LazyProcess.await_stop(governor)
    end

    # A process that has no use when it starts: the waiter stopped before.
    test "stops at once when its first acquisition has no waiter any more" do
      waiter = spawn(fn -> :ok end)
      monitor = Process.monitor(waiter)
      assert_receive {:DOWN, ^monitor, :process, ^waiter, _reason}

      # With no free token, the acquisition waits: the monitor of the waiter
      # then removes it.
      governor = CountingGovernor.new(0)
      assert {:ok, _pid} = CountingGovernor.__request__(governor, {waiter, make_ref(), self()})
      assert :ok = LazyProcess.await_stop(governor)
    end

    # Many processes use the governor at the same time: each start and each
    # stop of its process can come between the steps of a different process.
    test "keeps its limit, and each acquisition gets its token, during its starts and stops" do
      governor = CountingGovernor.new(2)
      in_use = :atomics.new(1, signed: true)

      1..8
      |> Enum.map(fn _ ->
        Task.async(fn ->
          for _ <- 1..60 do
            token = await(Governor.acquire(governor))
            count = :atomics.add_get(in_use, 1, 1)
            :atomics.sub(in_use, 1, 1)
            assert :ok = GovernorToken.release(token)
            count
          end
        end)
      end)
      |> Task.await_many(30_000)
      |> List.flatten()
      |> Enum.each(&assert &1 in 1..2)

      assert :ok = LazyProcess.await_stop(governor)
    end
  end

  @tag :cluster
  test "a governor of a different node has its process on that node" do
    {peer, node} = Web.TestCluster.start_peer()
    governor = :erpc.call(node, CountingGovernor, :new, [1])

    token = await(Governor.acquire(governor))
    waiting = AbortableGovernor.acquire_abortable(governor)
    pid = :erpc.call(node, LazyProcess, :whereis, [governor])
    assert node(pid) == node

    # The copy on that node is the same governor.
    assert :erpc.call(node, LazyProcess, :state, [governor]).in_use == 1

    monitor = Process.monitor(pid)
    assert :ok = waiting.abort.()
    assert %Web.DOMException{name: "AbortError"} = catch_exit(await(waiting.promise))
    assert :ok = GovernorToken.release(token)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 2_000

    :ok = :peer.stop(peer)
    assert %Web.TypeError{message: message} = catch_exit(await(Governor.acquire(governor)))
    assert message =~ "The governor is not available"
  end

  describe "a governor from start_link/1" do
    test "keeps its process with no use" do
      {:ok, pid} = CountingGovernor.start_link(capacity: 2)
      governor = CountingGovernor.get(pid)
      assert governor == %CountingGovernor{pid: pid, capacity: 2}

      token = await(Governor.acquire(governor))
      assert :ok = GovernorToken.release(token)
      assert :sys.get_state(pid).in_use == 0
      assert Process.alive?(pid)

      GenServer.stop(pid)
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
      {:ok, pid} = CountingGovernor.start_link(capacity: 1)
      before = :sys.get_state(pid)
      send(pid, :not_for_the_governor)
      assert :sys.get_state(pid) == before
      GenServer.stop(pid)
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
    governor = stopped_governor()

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
    # The governor has an acquisition when the call returns.
    test "is the sequence of the queue of the governor" do
      governor = CountingGovernor.new(1)
      token = await(Governor.acquire(governor))
      test = self()

      calls = [
        fn work -> Promise.then(Governor.acquire(governor), &release_after(&1, work)) end,
        fn work ->
          Promise.then(
            AbortableGovernor.acquire_abortable(governor).promise,
            &release_after(&1, work)
          )
        end,
        fn work -> Governor.with(governor, work) end,
        fn work -> Governor.wrap(governor, work).() end
      ]

      promises =
        for index <- 1..80 do
          promise = Enum.at(calls, rem(index, 4)).(fn -> send(test, {:work, index}) end)
          assert queue_length(governor) == index
          promise
        end

      assert :ok = GovernorToken.release(token)
      await(Promise.all(promises))
      for index <- 1..80, do: assert_receive({:work, ^index})
      assert Process.info(self(), :message_queue_len) == {:message_queue_len, 0}
    end

    defp release_after(token, work) do
      work.()
      GovernorToken.release(token)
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

  defp empty_state do
    {:ok, state} = CountingGovernor.init({:named, 1})
    state
  end

  test "dead waiting processes are cleaned up before the next grant" do
    governor = CountingGovernor.new(1)
    token = await(Governor.acquire(governor))

    waiter =
      spawn(fn ->
        {:ok, _pid} = CountingGovernor.__request__(governor, {self(), make_ref(), self()})
        Process.sleep(:infinity)
      end)

    Poll.eventually(fn -> map_size(governor_state(governor).waiting) == 1 end)

    Process.exit(waiter, :kill)
    Poll.eventually(fn -> map_size(governor_state(governor).waiting) == 0 end)
    assert queue_length(governor) == 0

    assert :ok = GovernorToken.release(token)
    assert governor_state(governor).in_use == 0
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
    pid = LazyProcess.whereis(governor)

    for message <- [
          :hello,
          {:acquire, :x},
          {:acquire, {:not_a_pid, make_ref(), self()}},
          {:acquire, {self(), :not_a_reference, self()}},
          # The reference of a waiter that waits.
          {:acquire, {self(), waiter_ref, self()}}
        ] do
      GenServer.cast(pid, message)
      assert {:timeout, _call} = catch_exit(GenServer.call(pid, message, 0))
    end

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
    {:ok, pid} = CountingGovernor.start_link(capacity: 1)
    governor = CountingGovernor.get(pid)
    before = :sys.get_state(pid)

    for _ <- 1..50 do
      acquisition = AbortableGovernor.acquire_abortable(governor)
      token = await(acquisition.promise)
      assert :ok = acquisition.abort.()
      assert :ok = GovernorToken.release(token)
    end

    assert :sys.get_state(pid) == before
    GenServer.stop(pid)
  end

  test "release and abort are harmless after the governor process stops" do
    {:ok, pid} = CountingGovernor.start_link(capacity: 1)
    governor = CountingGovernor.get(pid)
    token = await(Governor.acquire(governor))
    GenServer.stop(pid)

    acquisition = AbortableGovernor.acquire_abortable(governor)

    assert :ok = GovernorToken.release(token)
    assert :ok = acquisition.abort.()
    assert %Web.TypeError{} = catch_exit(await(acquisition.promise))
  end

  test "acquire/1 rejects when the governor process is gone" do
    assert %Web.TypeError{message: message} =
             catch_exit(await(Governor.acquire(stopped_governor())))

    assert message =~ "The governor is not available"
  end

  test "acquire/1 rejects when the governor process stops during the wait" do
    governor = CountingGovernor.new(1)
    _token = await(Governor.acquire(governor))

    waiting = Governor.acquire(governor)
    assert queue_length(governor) == 1
    Process.exit(LazyProcess.whereis(governor), :kill)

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
      {:monitors, monitors} = Process.info(LazyProcess.whereis(governor), :monitors)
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

  # A governor with no process has the state of a new one.
  defp governor_state(%{pid: nil} = governor), do: LazyProcess.state(governor) || empty_state()
  defp governor_state(%{pid: pid}), do: :sys.get_state(pid)

  defp stopped_governor do
    {:ok, pid} = CountingGovernor.start_link(capacity: 1)
    governor = CountingGovernor.get(pid)
    GenServer.stop(pid)
    governor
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
          state = empty_state()
          [_granted | refs] = for _index <- 0..count, do: make_ref()
          from = {self(), make_ref()}

          # The waiter is a different process: the messages of the governor
          # to it do not go to the mailbox of this process.
          waiter = spawn_link(fn -> receive(do: (:stop -> :ok)) end)

          state =
            Enum.reduce([make_ref() | refs], state, fn ref, state ->
              request = {:acquire, {waiter, ref, waiter}}
              {:reply, _reply, state} = CountingGovernor.handle_call(request, from, state)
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
