defmodule Web.LockManagerTest do
  # The Web Locks API: `Web.LockManager`, `Web.Lock`, and the lock manager
  # of the node (`Web.Internal.LockManager`). Each test uses its own names:
  # the lock manager is one for the node. `test/tla/web_locks_conformance_test.exs`
  # compares random sequences of requests, releases, aborts, and stops with
  # the specification `tla/WebLocks.tla`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AsyncContext.Variable
  alias Web.DOMException
  alias Web.Internal.EventLoop
  alias Web.Internal.LockManager, as: Manager
  alias Web.Lock
  alias Web.LockManager
  alias Web.Test.LazyProcess
  alias Web.Test.LockRequest
  alias Web.Test.Poll
  alias Web.Test.Signals

  doctest Web.LockManager
  doctest Web.Lock

  defp unique, do: "lock test #{System.unique_integer([:positive])}"

  # A callback that tells the test that it started, and holds the lock until
  # the test sends `{:release, tag, value}`.
  defp holding(tag) do
    test = self()

    fn lock ->
      send(test, {:started, tag, self(), lock})

      receive do
        {:release, ^tag, value} -> value
      end
    end
  end

  defp started(tag) do
    assert_receive {:started, ^tag, pid, lock}
    {pid, lock}
  end

  defp release(pid, tag, value \\ :done), do: send(pid, {:release, tag, value})

  # The modes of the held locks and of the requests that wait, for one name.
  defp state(name) do
    %{held: held, pending: pending} = Web.await(LockManager.query())
    %{held: modes(held, name), pending: modes(pending, name)}
  end

  defp modes(infos, name), do: for(info <- infos, info.name == name, do: info.mode)

  # The release by a callback process, or its stop, comes from that
  # process: a query of the test can come first. The test asks again until
  # the lock manager has it.
  defp await_state(name, expected, tries \\ 100_000) do
    state = state(name)
    if state == expected or tries == 0, do: state, else: await_state(name, expected, tries - 1)
  end

  defp free, do: %{held: [], pending: []}

  # Tells if the lock manager waits for an answer of the process `pid`.
  # Each try is a call to the lock manager: it comes after the messages
  # that the lock manager got before it.
  defp subscribing?(manager, pid, tries \\ 100_000) do
    labels = :gen_server.reqids_to_list(:sys.get_state(manager).subscribing)
    waiting? = Enum.any?(labels, fn {_id, {_ref, label_pid}} -> label_pid == pid end)
    if waiting? and tries > 0, do: subscribing?(manager, pid, tries - 1), else: waiting?
  end

  defp client_id(pid), do: pid |> :erlang.pid_to_list() |> List.to_string()

  defp spawn_client, do: spawn(fn -> receive(do: (:stop -> :ok)) end)

  # ---------------------------------------------------------------------------
  # The method request
  # ---------------------------------------------------------------------------

  describe "request" do
    test "the callback gets an exclusive lock, and the promise gets its result" do
      name = unique()
      assert Web.await(LockManager.request(name, fn lock -> lock end)) == %Lock{name: name}
      assert state(name) == free()
    end

    test "the callback gets a shared lock with the mode shared" do
      name = unique()
      promise = LockManager.request(name, [mode: "shared"], fn lock -> lock.mode end)
      assert Web.await(promise) == "shared"
    end

    test "a callback with no argument is a callback" do
      assert Web.await(LockManager.request(unique(), fn -> :no_argument end)) == :no_argument
    end

    test "the name becomes a string" do
      assert Web.await(LockManager.request(:atom_name, fn lock -> lock.name end)) == "atom_name"
      # Web IDL converts null to the DOMString "null".
      assert Web.await(LockManager.request(nil, fn lock -> lock.name end)) == "null"
    end

    test "the lock is held until the promise of the callback settles" do
      name = unique()
      {result, resolve, _reject} = Web.Promise.with_resolvers()
      promise = LockManager.request(name, holding(:result))
      {pid, _lock} = started(:result)

      # The trace shows the messages that the callback process sends after
      # the callback: it waits for the promise of the result.
      :erlang.trace(pid, true, [:send])
      release(pid, :result, result)
      result_pid = result.pid
      assert_receive {:trace, ^pid, :send, _subscribe, ^result_pid}
      refute_received {:trace, ^pid, :send, _release, Web.Internal.LockManager}
      assert state(name) == %{held: ["exclusive"], pending: []}

      resolve.(:later)
      assert Web.await(promise) == :later
      assert state(name) == free()
    end

    test "the promise rejects with the rejection of the result of the callback" do
      name = unique()
      {result, _resolve, reject} = Web.Promise.with_resolvers()
      promise = LockManager.request(name, fn _lock -> result end)
      reject.(:failed)
      assert Web.Promise.wait(promise) == {:rejected, :failed}
      assert state(name) == free()
    end

    test "a settled promise as the result settles the request" do
      promise = LockManager.request(unique(), fn _lock -> Web.Promise.reject(:no) end)
      assert Web.Promise.wait(promise) == {:rejected, :no}
    end

    test "an exception, a throw, or an exit of the callback rejects the promise" do
      raised = LockManager.request(unique(), fn _lock -> raise "bad" end)
      thrown = LockManager.request(unique(), fn _lock -> throw(:thrown) end)
      exited = LockManager.request(unique(), fn _lock -> exit(:exited) end)

      assert {:rejected, %RuntimeError{message: "bad"}} = Web.Promise.wait(raised)
      assert Web.Promise.wait(thrown) == {:rejected, :thrown}
      assert Web.Promise.wait(exited) == {:rejected, :exited}
    end

    test "the promise settles after the release of the lock" do
      name = unique()
      promise = LockManager.request(name, holding(:first))
      {pid, _lock} = started(:first)
      monitor = Process.monitor(pid)
      manager = Process.whereis(Web.Internal.LockManager)
      :ok = :sys.suspend(manager)

      try do
        release(pid, :first, :first)
        assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
        # The release waits in the mailbox of the lock manager: the promise
        # does not settle before the release.
        assert Web.Promise.peek(promise) == :pending
      after
        :sys.resume(manager)
      end

      assert Web.await(promise) == :first
      # The next request finds the lock free.
      promise = LockManager.request(name, [if_available: true], fn lock -> lock end)
      assert Web.await(promise) == %Lock{name: name}
    end

    test "the callback runs with the values of Web.AsyncContext of the caller" do
      variable = Variable.new()

      promise =
        Variable.run(variable, :value, fn ->
          LockManager.request(unique(), fn _lock -> Variable.get(variable) end)
        end)

      assert Web.await(promise) == :value
    end

    test "the output of the callback goes to the group leader of the caller" do
      output =
        ExUnit.CaptureIO.capture_io(fn ->
          promise = LockManager.request(unique(), fn _lock -> IO.write("in the callback") end)
          assert Web.await(promise) == :ok
        end)

      assert output == "in the callback"
    end
  end

  describe "the errors of request" do
    defp rejection(promise) do
      assert {:rejected, reason} = Web.Promise.wait(promise)
      reason
    end

    test "a callback that is not a function is a TypeError" do
      assert %Web.TypeError{} = rejection(LockManager.request(unique(), :callback))
      assert %Web.TypeError{} = rejection(LockManager.request(unique(), fn _a, _b -> :ok end))
    end

    test "a mode that is not a LockMode is a TypeError" do
      assert %Web.TypeError{} =
               rejection(LockManager.request(unique(), [mode: "x"], fn -> :ok end))
    end

    test "options that are not a keyword list are a TypeError" do
      assert %Web.TypeError{} = rejection(LockManager.request(unique(), %{}, fn -> :ok end))
    end

    test "a signal that is not an AbortSignal is a TypeError" do
      promise = LockManager.request(unique(), [signal: :signal], fn -> :ok end)
      assert %Web.TypeError{} = rejection(promise)
    end

    test "a name with no string form is a TypeError" do
      assert %Web.TypeError{} = rejection(LockManager.request({:name}, fn -> :ok end))
    end

    test "a name that starts with - is a NotSupportedError" do
      assert %DOMException{name: "NotSupportedError"} =
               rejection(LockManager.request("-name", fn -> :ok end))
    end

    test "steal with if_available, steal with shared, and signal with steal or if_available" do
      signal = AbortController.new().signal

      for options <- [
            [steal: true, if_available: true],
            [steal: true, mode: "shared"],
            [steal: true, signal: signal],
            [if_available: true, signal: signal]
          ] do
        promise = LockManager.request(unique(), options, fn -> :ok end)
        assert %DOMException{name: "NotSupportedError"} = rejection(promise)
      end
    end

    test "an aborted signal rejects with its reason, and makes no request" do
      name = unique()
      controller = AbortController.new()
      AbortController.abort(controller, :why)
      promise = LockManager.request(name, [signal: controller.signal], fn -> :ok end)
      # The calling process does the check: the promise rejected at once.
      assert Web.Promise.peek(promise) == {:rejected, :why}
      assert rejection(promise) == :why
      assert state(name) == free()
    end
  end

  # ---------------------------------------------------------------------------
  # The grant order
  # ---------------------------------------------------------------------------

  describe "the grant order" do
    test "exclusive and shared requests get their locks in the sequence of the queue" do
      name = unique()
      x1 = LockManager.request(name, holding(:x1))
      {x1_pid, _lock} = started(:x1)
      s1 = LockManager.request(name, [mode: "shared"], holding(:s1))
      s2 = LockManager.request(name, [mode: "shared"], holding(:s2))
      x2 = LockManager.request(name, holding(:x2))
      s3 = LockManager.request(name, [mode: "shared"], holding(:s3))

      assert state(name) == %{
               held: ["exclusive"],
               pending: ["shared", "shared", "exclusive", "shared"]
             }

      # The two shared requests get their locks together. The shared request
      # after the exclusive request waits for it.
      release(x1_pid, :x1, :x1)
      assert Web.await(x1) == :x1
      {s1_pid, %Lock{mode: "shared"}} = started(:s1)
      {s2_pid, _lock} = started(:s2)
      assert state(name) == %{held: ["shared", "shared"], pending: ["exclusive", "shared"]}

      release(s1_pid, :s1, :s1)
      assert Web.await(s1) == :s1
      assert state(name) == %{held: ["shared"], pending: ["exclusive", "shared"]}
      refute_received {:started, :x2, _pid, _lock}

      release(s2_pid, :s2, :s2)
      assert Web.await(s2) == :s2
      {x2_pid, _lock} = started(:x2)
      assert state(name) == %{held: ["exclusive"], pending: ["shared"]}

      release(x2_pid, :x2, :x2)
      assert Web.await(x2) == :x2
      {s3_pid, _lock} = started(:s3)
      release(s3_pid, :s3, :s3)
      assert Web.await(s3) == :s3
      assert state(name) == free()
    end

    test "shared locks have more than one holder" do
      name = unique()
      promises = for tag <- 1..3, do: LockManager.request(name, [mode: "shared"], holding(tag))
      pids = for tag <- 1..3, do: elem(started(tag), 0)
      assert state(name) == %{held: ["shared", "shared", "shared"], pending: []}
      Enum.zip_with([pids, 1..3], fn [pid, tag] -> release(pid, tag, tag) end)
      assert Enum.map(promises, &Web.await/1) == [1, 2, 3]
    end

    # The queue of a name is a list with links in the index of the lock
    # manager: an add at its end costs constant time. The sequence stays through an abort in its middle, a steal at
    # its start, and a request with if_available.
    test "a long queue keeps its sequence through an abort, a steal, and the grants" do
      name = unique()
      test = self()
      held = LockManager.request(name, holding(:held))
      {_held_pid, _lock} = started(:held)
      controller = AbortController.new()

      promises =
        for index <- 1..60 do
          options = if index == 30, do: [signal: controller.signal], else: []
          LockManager.request(name, options, fn _lock -> send(test, {:granted, index}) end)
        end

      assert state(name).pending == List.duplicate("exclusive", 60)
      AbortController.abort(controller, :stop)
      assert Web.Promise.wait(Enum.at(promises, 29)) == {:rejected, :stop}
      assert length(state(name).pending) == 59

      # A request with if_available gets nil: other requests wait.
      assert Web.await(LockManager.request(name, [if_available: true], & &1)) == nil

      stealer = LockManager.request(name, [steal: true], holding(:stealer))
      {stealer_pid, _lock} = started(:stealer)
      assert {:rejected, %DOMException{name: "AbortError"}} = Web.Promise.wait(held)
      assert state(name) == %{held: ["exclusive"], pending: List.duplicate("exclusive", 59)}

      release(stealer_pid, :stealer, :stole)
      assert Web.await(stealer) == :stole
      granted = for _index <- 1..59, do: receive(do: ({:granted, index} -> index))
      assert granted == Enum.to_list(1..60) -- [30]
      assert await_state(name, free()) == free()
    end

    # The lock manager keeps the count of the shared locks of a name: the
    # release of one shared lock leaves a shared lock that a new shared
    # request can join.
    test "a shared request joins a shared lock after the release of an other shared lock" do
      name = unique()
      first = LockManager.request(name, [mode: "shared"], holding(:first))
      _second = LockManager.request(name, [mode: "shared"], holding(:second))
      {first_pid, _lock} = started(:first)
      {second_pid, _lock} = started(:second)
      release(first_pid, :first)
      assert Web.await(first) == :done

      promise = LockManager.request(name, [mode: "shared", if_available: true], & &1)
      assert Web.await(promise) == %Lock{name: name, mode: "shared"}
      assert Web.await(LockManager.request(name, [if_available: true], & &1)) == nil
      release(second_pid, :second)
    end

    test "the names are independent" do
      first = unique()
      second = unique()
      _held = LockManager.request(first, holding(:first))
      {pid, _lock} = started(:first)
      assert Web.await(LockManager.request(second, fn lock -> lock.name end)) == second
      release(pid, :first)
    end
  end

  # ---------------------------------------------------------------------------
  # query
  # ---------------------------------------------------------------------------

  # The steps of the lock manager in a new process, with requests of
  # `Web.Test.LockRequest`: the callbacks of the locks stop with that
  # process.
  defp in_manager(fun) do
    task =
      Task.async(fn ->
        # The test does not read the registry: the callback processes of the
        # lock manager of the node are not callback processes of this state.
        {:ok, state, {:continue, :fence}} = Manager.init(nil)
        fun.(state, self())
      end)

    Task.await(task)
  end

  # 40 shared locks of 40 clients, in the sequence of the clients: more
  # than 32 keys, thus a map of Erlang does not keep them in a sorted
  # sequence. The clients stop with the process `owner`.
  defp grant_many(state, owner, reject) do
    clients = for _index <- 1..40, do: spawn(fn -> await_down(owner) end)

    state =
      clients
      |> Enum.with_index(1)
      |> Enum.reduce(state, fn {client, index}, state ->
        options = [mode: "shared", client: client, reject: &reject.(index, &1)]
        LockRequest.handle(state, {:request, LockRequest.new("many", owner, options)})
      end)

    {state, clients}
  end

  defp await_down(pid) do
    monitor = Process.monitor(pid)

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    end
  end

  describe "query" do
    test "gives many held locks in the sequence of their grants" do
      {held, clients} =
        in_manager(fn state, owner ->
          {state, clients} = grant_many(state, owner, fn _index, _reason -> :ok end)
          {:reply, %{held: held}, _state} = Manager.handle_call(:query, {self(), nil}, state)
          {held, clients}
        end)

      assert Enum.map(held, & &1.client_id) == Enum.map(clients, &client_id/1)
    end

    test "gives the held locks and the requests that wait, with the client id" do
      [a, b] = Enum.sort([unique(), unique()])
      _held = LockManager.request(b, holding(:b))
      {b_pid, _lock} = started(:b)
      _held = LockManager.request(a, [mode: "shared"], holding(:a))
      {a_pid, _lock} = started(:a)
      _waiting = LockManager.request(b, [mode: "shared"], fn -> :ok end)
      _waiting = LockManager.request(a, fn -> :ok end)

      %{held: held, pending: pending} = Web.await(LockManager.query())
      id = client_id(self())
      # The held locks in the sequence of their grants.
      assert [
               %{name: ^b, mode: "exclusive", client_id: ^id},
               %{name: ^a, mode: "shared", client_id: ^id}
             ] = Enum.filter(held, &(&1.name in [a, b]))

      # The requests that wait, for each name in its sequence.
      assert [
               %{name: ^a, mode: "exclusive", client_id: ^id},
               %{name: ^b, mode: "shared", client_id: ^id}
             ] = Enum.filter(pending, &(&1.name in [a, b]))

      release(a_pid, :a)
      release(b_pid, :b)
    end

    test "a request in a callback has the client of the request of the callback" do
      [outer, inner] = [unique(), unique()]

      promise =
        LockManager.request(outer, fn _lock ->
          Web.await(
            LockManager.request(inner, fn _lock ->
              %{held: held} = Web.await(LockManager.query())
              for info <- held, info.name in [outer, inner], do: info.client_id
            end)
          )
        end)

      assert Web.await(promise) == [client_id(self()), client_id(self())]
    end
  end

  # ---------------------------------------------------------------------------
  # if_available
  # ---------------------------------------------------------------------------

  describe "if_available" do
    test "a request gets nil when the lock is not grantable now" do
      name = unique()
      _held = LockManager.request(name, [mode: "shared"], holding(:held))
      {pid, _lock} = started(:held)

      assert Web.await(LockManager.request(name, [if_available: true], fn lock -> lock end)) ==
               nil

      # A shared request is grantable with a shared lock.
      shared = LockManager.request(name, [mode: "shared", if_available: true], & &1)
      assert Web.await(shared) == %Lock{name: name, mode: "shared"}
      release(pid, :held)
    end

    test "a request gets nil when an other request waits" do
      name = unique()
      _held = LockManager.request(name, [mode: "shared"], holding(:held))
      {pid, _lock} = started(:held)
      waiting = LockManager.request(name, fn -> :waited end)
      shared = LockManager.request(name, [mode: "shared", if_available: true], & &1)
      assert Web.await(shared) == nil
      assert state(name) == %{held: ["shared"], pending: ["exclusive"]}
      release(pid, :held)
      assert Web.await(waiting) == :waited
    end

    test "a callback with nil that stops rejects its promise" do
      name = unique()
      _held = LockManager.request(name, holding(:held))
      {held_pid, _lock} = started(:held)
      promise = LockManager.request(name, [if_available: true], holding(nil))
      {pid, nil} = started(nil)
      Process.exit(pid, :kill)
      assert Web.Promise.wait(promise) == {:rejected, :killed}
      release(held_pid, :held)
    end
  end

  # ---------------------------------------------------------------------------
  # steal
  # ---------------------------------------------------------------------------

  describe "steal" do
    test "a steal takes the lock, and the promises of the held locks reject" do
      name = unique()
      first = LockManager.request(name, [mode: "shared"], holding(:first))
      second = LockManager.request(name, [mode: "shared"], holding(:second))
      {first_pid, _lock} = started(:first)
      {second_pid, _lock} = started(:second)
      waiting = LockManager.request(name, fn -> :waited end)
      stealer = LockManager.request(name, [steal: true], holding(:stealer))
      {stealer_pid, %Lock{mode: "exclusive"}} = started(:stealer)

      for promise <- [first, second] do
        assert {:rejected, %DOMException{name: "AbortError"}} = Web.Promise.wait(promise)
      end

      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      # The callbacks of the stolen locks continue. Their releases have no
      # effect.
      monitor = Process.monitor(first_pid)
      release(first_pid, :first)
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
      release(second_pid, :second)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      release(stealer_pid, :stealer, :stole)
      assert Web.await(stealer) == :stole
      assert Web.await(waiting) == :waited
    end

    test "a steal rejects many held locks in the sequence of their grants" do
      test = self()

      in_manager(fn state, owner ->
        reject = fn index, reason -> send(test, {:rejected, index, reason}) end
        {state, _clients} = grant_many(state, owner, reject)
        stealer = LockRequest.new("many", owner, steal: true)
        state = LockRequest.handle(state, {:request, stealer})
        assert Map.keys(state.held["many"].locks) == [stealer.ref]
      end)

      rejected = for _index <- 1..40, do: receive(do: ({:rejected, index, _reason} -> index))
      assert rejected == Enum.to_list(1..40)
    end
  end

  # ---------------------------------------------------------------------------
  # signal
  # ---------------------------------------------------------------------------

  describe "signal" do
    test "an abort ends a request that waits" do
      name = unique()
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      other = LockManager.request(name, fn -> :other end)
      controller = AbortController.new()
      waiting = LockManager.request(name, [signal: controller.signal], fn -> :never end)
      # The lock manager subscribed to the signal.
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive", "exclusive"]}

      AbortController.abort(controller, :stop)
      assert Web.Promise.wait(waiting) == {:rejected, :stop}
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}
      release(pid, :held)
      assert Web.await(other) == :other
    end

    # A signal of `Web.AbortSignal.any/1` with two sources has no process:
    # the lock manager watches each source, and does not wait for a process
    # of the signal (audit M-11).
    test "an abort of a source of a signal of any/1 ends a request that waits" do
      name = unique()
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      [first, second] = [AbortController.new(), AbortController.new()]
      signal = Web.AbortSignal.any([first.signal, second.signal])
      waiting = LockManager.request(name, [signal: signal], fn -> :never end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}
      assert LazyProcess.whereis(signal) == nil

      AbortController.abort(second, :second)
      assert Web.Promise.wait(waiting) == {:rejected, :second}
      assert state(name) == %{held: ["exclusive"], pending: []}
      AbortController.abort(first, :first)
      release(pid, :held)
    end

    test "the abort algorithm of the request runs before the event abort" do
      name = unique()
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      controller = AbortController.new()
      waiting = LockManager.request(name, [signal: controller.signal], fn -> :never end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      # The listener waits for the promise of the request: the request ends
      # before the listeners of the event end.
      test = self()

      Web.AbortSignal.onabort(controller.signal, fn _event ->
        send(test, {:in_event, Web.Promise.wait(waiting)})
      end)

      AbortController.abort(controller, :stop)
      assert_receive {:in_event, {:rejected, :stop}}
      release(pid, :held)
    end

    test "the stop of the process of the signal ends a request that waits" do
      name = unique()
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      controller = AbortController.new()
      waiting = LockManager.request(name, [signal: controller.signal], fn -> :never end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      Signals.exit_process(controller.signal)
      assert {:rejected, %DOMException{name: "AbortError"}} = Web.Promise.wait(waiting)
      assert state(name) == %{held: ["exclusive"], pending: []}
      release(pid, :held)
    end

    # Two requests wait with one signal. The abort of the first request
    # makes the second request grantable: it gets its lock, and its abort
    # then has no effect, as an abort after the grant.
    test "an abort of two requests with one signal, where the first abort grants the second" do
      name = unique()
      _held = LockManager.request(name, [mode: "shared"], holding(:held))
      {held_pid, _lock} = started(:held)
      controller = AbortController.new()
      manager_monitor = Process.monitor(Process.whereis(Web.Internal.LockManager))
      first = LockManager.request(name, [signal: controller.signal], fn -> :never end)
      options = [mode: "shared", signal: controller.signal]
      second = LockManager.request(name, options, holding(:second))
      assert state(name) == %{held: ["shared"], pending: ["exclusive", "shared"]}

      AbortController.abort(controller, :stop)
      assert Web.Promise.wait(first) == {:rejected, :stop}
      {second_pid, _lock} = started(:second)
      release(second_pid, :second, :kept)
      assert Web.await(second) == :kept
      refute_received {:DOWN, ^manager_monitor, :process, _pid, _reason}
      release(held_pid, :held)
      assert await_state(name, free()) == free()
    end

    test "an abort after the grant has no effect" do
      name = unique()
      controller = AbortController.new()
      promise = LockManager.request(name, [signal: controller.signal], holding(:held))
      {pid, _lock} = started(:held)
      AbortController.abort(controller, :late)
      release(pid, :held, :kept)
      assert Web.await(promise) == :kept
    end
  end

  # ---------------------------------------------------------------------------
  # The stops
  # ---------------------------------------------------------------------------

  describe "stops" do
    test "the stop of a client removes its requests, and releases its locks" do
      name = unique()
      client = spawn_client()
      _held = Web.Promise.with_owner(client, fn -> LockManager.request(name, holding(:held)) end)
      {holder, _lock} = started(:held)
      monitor = Signals.monitor(holder)
      _waiting = Web.Promise.with_owner(client, fn -> LockManager.request(name, holding(:no)) end)
      other = LockManager.request(name, fn lock -> lock.mode end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive", "exclusive"]}

      Process.exit(client, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}
      assert Web.await(other) == "exclusive"
      refute_received {:started, :no, _pid, _lock}
      assert state(name) == free()
    end

    test "the stop of a client stops its callback with nil" do
      name = unique()
      _held = LockManager.request(name, holding(:held))
      {held_pid, _lock} = started(:held)
      client = spawn_client()

      _promise =
        Web.Promise.with_owner(client, fn ->
          LockManager.request(name, [if_available: true], holding(nil))
        end)

      {pid, nil} = started(nil)
      monitor = Signals.monitor(pid)
      Process.exit(client, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
      release(held_pid, :held)
    end

    # The client has two requests that wait. The removal of the first one
    # makes the next request (of a different client) grantable, and the
    # grant of that request makes the second request of the client
    # grantable. The lock manager removes all the requests of the client
    # first: the second request does not get the lock.
    test "the stop of a client removes all its requests before the next grant" do
      name = unique()
      _held = LockManager.request(name, [mode: "shared"], holding(:held))
      {held_pid, _lock} = started(:held)
      client = spawn_client()
      manager = Process.whereis(Web.Internal.LockManager)
      manager_monitor = Process.monitor(manager)

      Web.Promise.with_owner(client, fn -> LockManager.request(name, holding(:first)) end)
      other = LockManager.request(name, [mode: "shared"], holding(:other))

      Web.Promise.with_owner(client, fn ->
        LockManager.request(name, [mode: "shared"], holding(:second))
      end)

      assert state(name) == %{held: ["shared"], pending: ["exclusive", "shared", "shared"]}
      Process.exit(client, :kill)
      {other_pid, _lock} = started(:other)

      assert await_state(name, %{held: ["shared", "shared"], pending: []}) == %{
               held: ["shared", "shared"],
               pending: []
             }

      refute_received {:started, :second, _pid, _lock}
      refute_received {:DOWN, ^manager_monitor, :process, _pid, _reason}
      release(other_pid, :other, :other)
      assert Web.await(other) == :other
      release(held_pid, :held)
    end

    test "the stop of a client grants no lock to the requests of that client" do
      in_manager(fn state, owner ->
        client = spawn(fn -> await_down(owner) end)
        other = spawn(fn -> await_down(owner) end)
        held = LockRequest.new("stop", owner, mode: "shared", client: other)
        first = LockRequest.new("stop", owner, client: client)

        later =
          for _index <- 1..10, do: LockRequest.new("stop", owner, mode: "shared", client: client)

        state = Enum.reduce([held, first | later], state, &LockRequest.handle(&2, {:request, &1}))
        {monitor, _refs} = state.clients[client]

        state = LockRequest.handle(state, {:DOWN, monitor, :process, client, :killed})
        assert Map.keys(state.held["stop"].locks) == [held.ref]
        refute is_map_key(state.queues, "stop")
        refute is_map_key(state.clients, client)
        refute Enum.any?([first | later], &is_map_key(state.index, &1.ref))
      end)
    end

    test "the stop of the callback process releases its lock, and rejects its promise" do
      name = unique()
      held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      next = LockManager.request(name, fn -> :next end)
      Process.exit(pid, :kill)
      assert Web.Promise.wait(held) == {:rejected, :killed}
      assert Web.await(next) == :next
    end
  end

  # ---------------------------------------------------------------------------
  # The event loop of a host
  # ---------------------------------------------------------------------------

  describe "with an event loop" do
    # The test process acts for a global object whose event loop is the test
    # process: it gets each message 1, and it runs each task.
    setup do
      :ok = EventLoop.enter(self())
    end

    defp run_task(pid) do
      ref = EventLoop.run(pid)
      assert_receive {:web_task_done, ^ref, 0}
      Process.demonitor(ref, [:flush])
    end

    test "the callback runs in a task of the event loop" do
      name = unique()
      test = self()

      promise =
        LockManager.request(name, fn lock ->
          send(test, {:ran, lock.name})
          :done
        end)

      assert_receive {:web_task, pid}
      refute_received {:ran, _name}
      run_task(pid)
      assert_received {:ran, ^name}
      assert Web.await(promise) == :done
      assert Web.await(LockManager.query()).held |> modes(name) == []
    end

    test "the client of a request is the event loop" do
      name = unique()
      test = self()

      # A process of the global object of the test.
      spawn(fn ->
        :ok = EventLoop.enter(test)
        LockManager.request(name, fn -> :ok end)
      end)

      assert_receive {:web_task, pid}
      %{held: held} = Web.await(LockManager.query())
      assert [%{client_id: id}] = Enum.filter(held, &(&1.name == name))
      assert id == client_id(self())
      run_task(pid)
    end

    test "a callback with nil runs in a task" do
      name = unique()
      _held = LockManager.request(name, fn -> :held end)
      assert_receive {:web_task, held_pid}
      promise = LockManager.request(name, [if_available: true], fn lock -> {:got, lock} end)
      assert_receive {:web_task, pid}
      run_task(pid)
      assert Web.await(promise) == {:got, nil}
      run_task(held_pid)
    end

    test "an abort before the task rejects at once, and the callback does not run" do
      name = unique()
      controller = AbortController.new()
      test = self()
      promise = LockManager.request(name, [signal: controller.signal], fn -> send(test, :ran) end)
      assert_receive {:web_task, pid}

      # The promise rejects before the listeners of the event abort end.
      Web.AbortSignal.onabort(controller.signal, fn _event ->
        send(test, {:in_event, Web.Promise.wait(promise)})
      end)

      AbortController.abort(controller, :before_task)
      assert_receive {:in_event, {:rejected, :before_task}}
      run_task(pid)
      refute_received :ran
      assert await_state(name, free()) == free()
    end

    test "the stop of the process of the signal before the task rejects the promise" do
      name = unique()
      controller = AbortController.new()
      promise = LockManager.request(name, [signal: controller.signal], fn -> :ran end)
      assert_receive {:web_task, pid}

      Signals.exit_process(controller.signal)
      assert {:rejected, %DOMException{name: "AbortError"}} = Web.Promise.wait(promise)
      run_task(pid)
      assert await_state(name, free()) == free()
    end

    test "an abort between the grant and the start of the callback process" do
      name = unique()
      controller = AbortController.new()
      {result, resolve, _reject} = Web.Promise.with_resolvers()
      first = LockManager.request(name, fn -> result end)
      assert_receive {:web_task, first_pid}
      run_task(first_pid)
      test = self()
      second = LockManager.request(name, [signal: controller.signal], fn -> send(test, :ran) end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      # The release of the first lock waits in the mailbox of the lock
      # manager, then the signal aborts: the grant comes before the abort.
      manager = Process.whereis(Web.Internal.LockManager)
      :ok = :sys.suspend(manager)

      try do
        resolve.(:first)
        await_message(manager, {:release, :first})
        AbortController.abort(controller, :after_grant)
      after
        :sys.resume(manager)
      end

      assert Web.await(first) == :first
      assert_receive {:web_task, second_pid}
      assert Web.Promise.wait(second) == {:rejected, :after_grant}
      run_task(second_pid)
      refute_received :ran
      assert await_state(name, free()) == free()
    end

    test "the stop of the event loop releases the lock" do
      name = unique()
      test = self()
      loop = spawn_client()

      # A process of a global object whose event loop stops.
      spawn(fn ->
        :ok = EventLoop.enter(loop)
        LockManager.request(name, fn -> :never end)
        send(test, :requested)
      end)

      assert_receive :requested

      assert await_state(name, %{held: ["exclusive"], pending: []}) == %{
               held: ["exclusive"],
               pending: []
             }

      Process.exit(loop, :kill)
      assert await_state(name, free()) == free()
    end
  end

  # ---------------------------------------------------------------------------
  # The messages of other processes (M-6 and M-8 of the security audit)
  # ---------------------------------------------------------------------------

  describe "the messages of other processes" do
    # M-6: one message with no clause stopped the lock manager. Its
    # supervisor started an empty lock manager: a callback of the old lock
    # manager continued, and a different client got the same lock.
    test "a message that the lock manager does not know has no effect" do
      name = unique()
      manager = Process.whereis(Web.Internal.LockManager)
      held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      _waiting = LockManager.request(name, fn -> :waited end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      held_ref =
        Enum.find_value(:sys.get_state(manager).index, fn
          {ref, {:held, ^name}} -> ref
          _entry -> nil
        end)

      for message <- [
            :hello,
            {:release, held_ref, :not_an_outcome},
            {:request, :x},
            {:request, %{ref: make_ref()}},
            {:release, make_ref(), {:fulfilled, :x}},
            {:release, make_ref(), :not_an_outcome},
            {:abort, make_ref(), :x},
            {:DOWN, make_ref(), :process, pid, :killed},
            {:EXIT, pid, :killed},
            {make_ref(), :ok}
          ],
          do: send(manager, message)

      # An exit signal of a different process is a message. A call that the
      # lock manager does not know gets an error.
      Process.exit(manager, :stop)
      GenServer.cast(manager, :hello)
      assert GenServer.call(manager, :hello) == {:error, :unknown_request}

      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}
      assert Process.whereis(Web.Internal.LockManager) == manager
      release(pid, :held, :kept)
      assert Web.await(held) == :kept
    end

    test "a request with fields of a wrong type has no effect" do
      name = unique()
      manager = Process.whereis(Web.Internal.LockManager)
      request = LockRequest.new(name, self())

      for change <- [
            %{client: :not_a_pid},
            %{mode: "both"},
            %{reject: :not_a_function},
            %{group_leader: nil},
            %{snapshot: nil},
            %{signal: :signal},
            %{keeps: :none},
            %{keeps: [{:signal, self(), make_ref()}]},
            %{keeps: [{AbortController.new().signal, self(), :token}]}
          ],
          do: send(manager, {:request, Map.merge(request, change)})

      assert state(name) == free()
      assert Process.whereis(Web.Internal.LockManager) == manager
    end

    # A process that has the signal knows its reference: it can send an
    # abort message of the signal.
    test "an abort message of a signal that did not abort has no effect" do
      name = unique()
      held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      controller = AbortController.new()
      waiting = LockManager.request(name, [signal: controller.signal], fn -> :waited end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      send(Web.Internal.LockManager, {:abort, controller.signal.ref, :forged})
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}
      assert Web.Promise.peek(waiting) == :pending

      # The real abort uses the reason of the signal.
      AbortController.abort(controller, :real)
      assert Web.Promise.wait(waiting) == {:rejected, :real}
      release(pid, :held)
      assert Web.await(held) == :done
    end

    # The process of a signal of a different node stops after its abort: the
    # lock manager reads no flag for it, and its exit reason has the reason
    # of the abort.
    test "the stop of the process of an aborted signal ends the request with its reason" do
      name = unique()
      test = self()
      signal = fake_signal(fn _request -> {:forward, test} end)
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      waiting = LockManager.request(name, [signal: signal], fn -> :waited end)
      assert_receive {:subscription, from}
      GenServer.reply(from, {:ok, make_ref()})
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      signal_pid = LazyProcess.whereis(signal)
      Process.unlink(signal_pid)
      Process.exit(signal_pid, {:shutdown, {:aborted, :why}})
      assert Web.Promise.wait(waiting) == {:rejected, :why}
      release(pid, :held)
    end

    # M-8: the lock manager called the process of the signal of each
    # request. A signal that did not answer stopped each lock of the node
    # for 10 s.
    test "a signal that does not answer the lock manager delays no other request" do
      name = unique()
      signal = fake_signal(fn _request -> :no_answer end)
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      waiting = LockManager.request(name, [signal: signal], fn -> :waited end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

      # The lock manager takes the next requests at once.
      assert Web.await(LockManager.request(unique(), fn -> :other end)) == :other
      release(pid, :held)
      assert Web.await(waiting) == :waited
      assert await_state(name, free()) == free()
    end

    # The signal aborts after the check of the calling process, and before
    # the subscription of the lock manager.
    test "the answer aborted of the signal ends the request that waits" do
      name = unique()
      signal = fake_signal(fn _request -> {:reply, {:error, :aborted}} end)
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      waiting = LockManager.request(name, [signal: signal], fn -> :waited end)

      assert {:rejected, %DOMException{name: "AbortError"}} = Web.Promise.wait(waiting)
      assert state(name) == %{held: ["exclusive"], pending: []}
      release(pid, :held)
    end

    test "the stop of the process of the signal before its answer ends the request" do
      name = unique()
      signal = fake_signal(fn _request -> :stop end)
      signal_pid = LazyProcess.whereis(signal)
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      waiting = LockManager.request(name, [signal: signal], fn -> :waited end)

      assert {:rejected, %DOMException{name: "AbortError"}} = Web.Promise.wait(waiting)
      assert state(name) == %{held: ["exclusive"], pending: []}

      # The subscription does not wait for an answer any more. The stop of
      # the process of the signal sends two monitor messages: the first one
      # ends the request, and the second one, the answer of
      # `:gen_server.send_request/4`, can come after the rejection.
      manager = Process.whereis(Web.Internal.LockManager)
      refute subscribing?(manager, signal_pid)
      release(pid, :held)
    end

    # The lock manager grants the lock before the answer of the signal.
    # The signal aborts then: the abort has no effect on a held lock.
    test "the answer aborted of the signal after the grant has no effect" do
      name = unique()
      test = self()
      signal = fake_signal(fn _request -> {:forward, test} end)
      held = LockManager.request(name, [signal: signal], holding(:held))
      {pid, _lock} = started(:held)
      assert_receive {:subscription, from}

      GenServer.reply(from, {:error, :aborted})
      assert state(name) == %{held: ["exclusive"], pending: []}
      release(pid, :held)
      assert Web.await(held) == :done
    end

    # The answer of the signal has the token of the subscription: the cast
    # that stops the subscription must have it. The lock manager sends the
    # cast at the grant, or at the answer when the grant came first.
    test "each subscription of the lock manager ends at the process of the signal" do
      test = self()
      manager = Process.whereis(Web.Internal.LockManager)

      for answer_first <- [true, false] do
        name = unique()
        signal = fake_signal(fn _request -> {:forward, test} end)
        _held = LockManager.request(name, holding(:held))
        {pid, _lock} = started(:held)
        waiting = LockManager.request(name, [signal: signal], fn -> :waited end)
        assert_receive {:subscription, from}
        token = make_ref()

        if answer_first do
          GenServer.reply(from, {:ok, token})
          assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}
          refute_received {:cast, {:unsubscribe, ^manager, _token}}
          release(pid, :held)
          assert Web.await(waiting) == :waited
        else
          release(pid, :held)
          assert Web.await(waiting) == :waited
          refute_received {:cast, {:unsubscribe, ^manager, _token}}
          GenServer.reply(from, {:ok, token})
        end

        assert_receive {:cast, {:unsubscribe, ^manager, ^token}}
      end
    end

    # The calling process keeps the process of each source for the lock
    # manager. An abort of one source in that time rejects the promise, and
    # releases the other sources.
    test "an abort before the keep of a source makes no request" do
      name = unique()
      [first, second] = for _ <- 1..2, do: AbortController.new()
      signal = Web.AbortSignal.any([first.signal, second.signal])
      test = self()

      _pid =
        Signals.register_process(first.signal, fn ->
          receive do
            {:"$gen_call", _from, {:keep, _keeper, _token}} -> send(test, :keep)
          end

          receive do: (:stop -> :ok)
        end)

      {requester, monitor} =
        spawn_monitor(fn ->
          send(
            test,
            {:outcome, Web.Promise.wait(LockManager.request(name, [signal: signal], & &1))}
          )
        end)

      # The process of the first source stops after the abort.
      assert_receive :keep
      pid = LazyProcess.whereis(first.signal)
      :ok = Web.AbortSignal.subscribe(second.signal) |> elem(0)
      spawn(fn -> AbortController.abort(first, :first) end)
      Poll.eventually(fn -> Web.AbortSignal.aborted?(first.signal) end)
      send(pid, :stop)

      assert_receive {:outcome, {:rejected, :first}}
      assert_receive {:DOWN, ^monitor, :process, ^requester, :normal}
      assert LazyProcess.state(second.signal).keepers == %{}
      assert state(name) == free()
    end

    test "a request keeps no process of a signal after its grant" do
      controller = AbortController.new()
      signal = Web.AbortSignal.any([controller.signal, Web.AbortSignal.timeout(1_000_000)])
      assert Web.await(LockManager.request(unique(), [signal: signal], fn -> :done end)) == :done
      for source <- Web.AbortSignal.__sources__(signal), do: LazyProcess.await_stop(source)
    end

    # The signal of a `Web.Request` has no process: the lock manager
    # subscribes to the source of the signal.
    test "a request with the signal of a Web.Request waits for the source of the signal" do
      name = unique()
      _held = LockManager.request(name, holding(:held))
      {pid, _lock} = started(:held)
      controller = AbortController.new()
      dependent = Web.Request.new("https://example.com/", signal: controller.signal).signal
      no_source = Web.Request.new("https://example.com/").signal
      waiting = LockManager.request(name, [signal: dependent], fn -> :waited end)
      kept = LockManager.request(name, [signal: no_source], fn -> :kept end)
      assert state(name) == %{held: ["exclusive"], pending: ["exclusive", "exclusive"]}

      AbortController.abort(controller, :stop)
      assert Web.Promise.wait(waiting) == {:rejected, :stop}
      release(pid, :held)
      assert Web.await(kept) == :kept
    end

    property "the lock manager answers each request with any signal that answers or not" do
      check all(
              answers <- list_of(member_of([:ok, :aborted, :no_answer, :stop]), max_length: 6),
              max_runs: 30
            ) do
        name = unique()
        _held = LockManager.request(name, holding(:held))
        {pid, _lock} = started(:held)

        waiting =
          for answer <- answers do
            signal = fake_signal(&fake_answer(answer, &1))
            {answer, LockManager.request(name, [signal: signal], fn -> answer end)}
          end

        # Each signal answers, or not: the lock manager takes the next
        # request at once.
        assert Web.await(LockManager.request(unique(), fn -> :other end)) == :other

        # The release comes after each answer: an answer after the grant
        # has no effect.
        kept = Enum.count(answers, &(&1 in [:ok, :no_answer]))
        expected = %{held: ["exclusive"], pending: List.duplicate("exclusive", kept)}
        assert await_state(name, expected) == expected
        release(pid, :held)

        for {answer, promise} <- waiting do
          if answer in [:ok, :no_answer],
            do: assert(Web.await(promise) == answer),
            else: assert({:rejected, %DOMException{}} = Web.Promise.wait(promise))
        end

        assert await_state(name, free()) == free()
      end
    end
  end

  defp fake_answer(:ok, _request), do: {:reply, {:ok, make_ref()}}
  defp fake_answer(:aborted, _request), do: {:reply, {:error, :aborted}}
  defp fake_answer(answer, _request), do: answer

  # A signal whose process answers the keep of the calling process, and
  # gives `answer.(request)` to the subscription of the lock manager:
  # `{:reply, reply}`, `:no_answer`, `:stop`, or `{:forward, pid}`. With
  # `{:forward, pid}`, `pid` gets `{:subscription, from}` and answers, and
  # gets each cast as `{:cast, request}`.
  defp fake_signal(answer) do
    signal = AbortController.new().signal
    _pid = Signals.register_process(signal, fn -> fake_signal_loop(answer) end)
    signal
  end

  defp fake_signal_loop(answer) do
    receive do
      {:"$gen_call", from, {:keep, _keeper, _token}} ->
        GenServer.reply(from, :ok)

      {:"$gen_call", from, :subscribe = request} ->
        case answer.(request) do
          {:reply, reply} -> GenServer.reply(from, reply)
          :no_answer -> :ok
          :stop -> exit(:normal)
          {:forward, to} -> send(to, {:subscription, from})
        end

      {:"$gen_cast", request} ->
        with {:forward, to} <- answer.(request), do: send(to, {:cast, request})

      _other ->
        :ok
    end

    fake_signal_loop(answer)
  end

  # Waits until the mailbox of `pid` has the release with the value `value`.
  defp await_message(pid, {:release, value} = expected) do
    {:messages, messages} = Process.info(pid, :messages)

    if Enum.any?(messages, &match?({:release, _ref, {:fulfilled, ^value}}, &1)),
      do: :ok,
      else: await_message(pid, expected)
  end
end
