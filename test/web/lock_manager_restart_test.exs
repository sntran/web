defmodule Web.LockManagerRestartTest do
  # M-6 of the security audit: the stop of the lock manager of the node. Its
  # supervisor starts a new lock manager with no state. A test stops the
  # lock manager one time, and a different test compares the full state of
  # the lock manager: they run alone (`async: false`), because the other
  # tests use the same lock manager. See "The stop of the lock manager" in
  # `Web.Internal.LockManager`, and `tla/WebLocks.tla`.
  use ExUnit.Case, async: false

  alias Web.DOMException
  alias Web.LockManager
  alias Web.Test.ReportForwarder
  alias Web.Test.Signals

  @manager Web.Internal.LockManager

  defp unique, do: "restart test #{System.unique_integer([:positive])}"

  # A callback that traps exits: the stop of the lock manager does not stop
  # its process. It runs until the test sends `{tag, :release}` or
  # `{tag, :stop}`.
  defp trapping(tag) do
    test = self()

    fn _lock ->
      Process.flag(:trap_exit, true)
      send(test, {:started, tag, self()})

      receive do
        {^tag, :release} -> tag
        {^tag, :stop} -> Signals.kill_self()
      end
    end
  end

  # A callback that traps exits stays after a test that fails, and the
  # fence of the lock manager stays with it: the other tests of locks then
  # get no lock. Thus the test stops each callback at its end. A callback
  # that ended is not changed.
  defp started(tag) do
    assert_receive {:started, ^tag, pid}
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # Waits until the new lock manager fences `count` callbacks of the old
  # lock manager. The new lock manager fences each callback of the old one
  # in the registry. The registry removes the entry of a callback that
  # stopped a short time after the stop, thus the new lock manager can fence
  # a callback that stopped. It then gets the stop from its monitor. That
  # stop comes from the callback, not from the test: the messages of the
  # test can come before it. A trace of the messages of the new lock manager
  # tells when the stop came. A request for the state after the trace comes
  # after the messages that came before.
  defp await_fenced(manager, stopped, count) do
    session = :trace.session_create(:lock_manager_restart, self(), [])

    try do
      1 = :trace.process(session, manager, true, [:receive])

      case :sys.get_state(manager) do
        %{fenced: ^count} ->
          :ok

        %{fenced: more} when more == count + 1 ->
          assert_receive {:trace, ^manager, :receive, {:DOWN, _ref, :process, ^stopped, _reason}},
                         5_000

          assert %{fenced: ^count} = :sys.get_state(manager)
          :ok
      end
    after
      :trace.session_destroy(session)
    end
  end

  # The supervisor starts the new lock manager after the stop of the old
  # one: the test examines the registered name until it has a new process.
  defp await_manager(old) do
    case Process.whereis(@manager) do
      pid when is_pid(pid) and pid != old -> pid
      _old_or_none -> await_manager(old)
    end
  end

  defp modes(infos, name), do: for(info <- infos, info.name == name, do: info.mode)

  defp state(name) do
    %{held: held, pending: pending} = Web.await(LockManager.query())
    %{held: modes(held, name), pending: modes(pending, name)}
  end

  test "a new lock manager grants no lock while a callback of the old lock manager runs" do
    [kept_name, stopped_name, killed_name, next_name] = for _index <- 1..4, do: unique()
    kept = LockManager.request(kept_name, trapping(:kept))
    kept_pid = started(:kept)
    stopped = LockManager.request(stopped_name, trapping(:stopped))
    stopped_pid = started(:stopped)

    # A callback that does not trap exits stops with the lock manager. When
    # the new lock manager sees its stop, its promise rejects: no code
    # awaits that promise, thus the rejection has no report.
    test = self()

    _killed =
      LockManager.request(killed_name, fn ->
        send(test, {:started, :killed, self()})
        receive(do: (:never -> :ok))
      end)
      |> ReportForwarder.mark_handled()

    killed_pid = started(:killed)
    killed_monitor = Process.monitor(killed_pid)

    # A request that waits goes away with the lock manager.
    lost = LockManager.request(kept_name, fn -> :lost end)
    assert state(kept_name) == %{held: ["exclusive"], pending: ["exclusive"]}

    old = Process.whereis(@manager)
    Process.exit(old, :kill)
    new = await_manager(old)
    assert_receive {:DOWN, ^killed_monitor, :process, ^killed_pid, :killed}

    # The new lock manager knows no lock, and grants none: two callbacks of
    # the old lock manager run.
    next = LockManager.request(next_name, fn lock -> lock.mode end)
    assert Web.await(LockManager.request(unique(), [if_available: true], & &1)) == nil
    assert state(next_name) == %{held: [], pending: ["exclusive"]}
    await_fenced(new, killed_pid, 2)

    # A stop of a callback process of the old lock manager rejects its
    # promise. The fence stays for the other one.
    send(stopped_pid, {:stopped, :stop})
    assert {:rejected, %DOMException{name: "AbortError"}} = Web.Promise.wait(stopped)
    assert state(next_name) == %{held: [], pending: ["exclusive"]}

    # Its release goes to the new lock manager, and settles its promise.
    # Then the new lock manager grants the locks.
    send(kept_pid, {:kept, :release})
    assert Web.await(kept) == :kept
    assert Web.await(next) == "exclusive"
    assert %{fenced: 0} = :sys.get_state(new)
    assert Web.Promise.peek(lost) == :pending
  end

  # Before, the lock manager gave no answer to a call that it does not
  # know: a caller that waited with no time limit waited forever. Now the
  # call gets an error, and the lock manager does not change its state. The
  # short time limit of each call makes the test fail at once when no
  # answer comes. A stop of the lock manager writes a crash report: the
  # monitor tells that it did not stop.
  test "a call that the lock manager does not know gets an error, and changes no state" do
    name = unique()
    manager = Process.whereis(@manager)
    monitor = Process.monitor(manager)
    held = LockManager.request(name, trapping(:held))
    held_pid = started(:held)
    waiting = LockManager.request(name, fn lock -> lock.mode end)
    assert state(name) == %{held: ["exclusive"], pending: ["exclusive"]}

    before = :sys.get_state(manager)

    for request <- [:hello, :query!, {:request, %{}}, {:release, make_ref(), :x}, make_ref()],
        do: assert(GenServer.call(manager, request, 1_000) == {:error, :unknown_request})

    assert :sys.get_state(manager) == before

    # The held lock and the request that waits continue.
    send(held_pid, {:held, :release})
    assert Web.await(held) == :held
    assert Web.await(waiting) == "exclusive"
    assert state(name) == %{held: [], pending: []}
    refute_received {:DOWN, ^monitor, :process, _pid, _reason}
    assert Process.whereis(@manager) == manager
    Process.demonitor(monitor, [:flush])
  end
end
