defmodule Web.TLA.ModelCheck.WebLocksTest do
  # The model check of the specifications of the Web Locks API. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  describe "WebLocks" do
    # With a load average of 6, the largest checks of this specification
    # take 62 s and 82 s. In a full run with a high load, they took more
    # than 120 s. The time limit is only for a check that does not end: a
    # check that passes does not wait longer.
    @describetag timeout: 600_000

    # The configuration of `tla/WebLocks.cfg` has three requests and no
    # option. Each other configuration has two requests and one option.
    @locks_steal [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {"Steal = {}", ~s(Steal = {"r3"})}
    ]
    @locks_if_available [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r2", "r3"})},
      {"IfAvailable = {}", ~s(IfAvailable = {"r2"})}
    ]
    @locks_loop [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {"Loop = FALSE", "Loop = TRUE"}
    ]
    # Two shared requests of two clients: the count of the shared locks goes
    # up to 2, and the client "c2" has two requests at its stop.
    @locks_two_shared [
      {~s(Shared = {"r2"}), ~s(Shared = {"r1", "r2"})},
      {~s(SecondClient = {"r3"}), ~s(SecondClient = {"r2", "r3"})}
    ]
    # M-6 and M-8 of the security audit. Messages of a different process,
    # with two requests: "r1" with a signal, and "r3".
    @locks_forge [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {"Forge = FALSE", "Forge = TRUE"}
    ]
    # The process of the signal of "r1" does not answer.
    @locks_silent [{~s(Silent = {}), ~s(Silent = {"r1"})}]
    # The lock manager can stop one time: two exclusive requests of two
    # clients, and a request with if_available that gets no lock.
    @locks_kill [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r1", "r3"})},
      {~s(Signal = {"r1"}), ~s(Signal = {})},
      {~s(Crashes = {"r3"}), ~s(Crashes = {})},
      {"Kill = FALSE", "Kill = TRUE"}
    ]
    @locks_kill_if_available [
      {~s(Requests = {"r1", "r2", "r3"}), ~s(Requests = {"r2", "r3"})},
      {"IfAvailable = {}", ~s(IfAvailable = {"r2"})},
      {~s(Crashes = {"r3"}), ~s(Crashes = {})},
      {"Kill = FALSE", "Kill = TRUE"}
    ]

    defp web_locks(replace \\ []), do: SpecModel.check("WebLocks", replace)

    test "the design has all its properties" do
      assert_holds(web_locks())
    end

    # Each configuration is a test of its own, with its own time limit: the
    # tests of a module run one after the other, and in a full run with a
    # high load, the four checks in one test took more than 120 seconds.
    test "the design has all its properties with steal" do
      assert_holds(web_locks(@locks_steal))
    end

    test "the design has all its properties with if_available" do
      assert_holds(web_locks(@locks_if_available))
    end

    test "the design has all its properties with an event loop" do
      assert_holds(web_locks(@locks_loop))
    end

    test "the design has all its properties with two shared requests" do
      assert_holds(web_locks(@locks_two_shared))
    end

    test "the design has all its properties with messages of other processes" do
      assert_holds(web_locks(@locks_forge))
    end

    test "the design has all its properties with a signal that does not answer" do
      assert_holds(web_locks(@locks_silent))
    end

    test "the design has all its properties with a stop of the lock manager" do
      assert_holds(web_locks(@locks_kill))
      assert_holds(web_locks(@locks_kill_if_available))
    end

    # M-6 of the security audit: a message with no clause stopped the lock
    # manager, and its supervisor started an empty lock manager.
    test "a lock manager that stops at a message of a different process is found" do
      assert_violates(web_locks([bug("stray_stops") | @locks_forge]), "ManagerRuns")
    end

    test "a lock manager that uses a forged abort message is found" do
      assert_violates(web_locks([bug("forged_abort") | @locks_forge]), "AbortOnlyBySignal")
    end

    # The cast that stops a subscription must have the token of the answer
    # of the signal. A lock manager that drops the answer of a request that
    # does not wait leaves its subscription at the process of the signal.
    test "a lock manager that drops the answer of a stopped subscription is found" do
      assert_violates(web_locks([bug("drop_answer")]), "SubscriptionEnds")
    end

    # M-8 of the security audit: the lock manager called the process of the
    # signal, and each lock of the node waited for it.
    test "a lock manager that waits for the answer of a signal is found" do
      assert_violates(web_locks([bug("wait_subscribe") | @locks_silent]), "NoLostRequest")
    end

    # M-6 of the security audit: after a stop of the lock manager, a
    # callback of the old lock manager ran, and the new lock manager granted
    # the same lock to a different client.
    test "a new lock manager that does not wait for the old callbacks is found" do
      assert_violates(web_locks([bug("no_fence") | @locks_kill]), "Exclusion")
    end

    test "a callback process that does not examine its lock manager is found" do
      assert_violates(web_locks([bug("no_alive_check") | @locks_kill]), "Exclusion")
    end

    test "a callback process that examines its lock manager before it registers is found" do
      assert_violates(web_locks([bug("check_first") | @locks_kill]), "Exclusion")
    end

    test "a grant of a request that is not the first of the queue is found" do
      assert_violates(web_locks([bug("grant_any")]), "GrantOrder")
    end

    test "an exclusive lock that does not wait for the held locks is found" do
      assert_violates(web_locks([bug("exclusive_ignores_held")]), "OneExclusiveHolder")
    end

    test "a shared lock that does not wait for an exclusive lock is found" do
      assert_violates(web_locks([bug("shared_ignores_exclusive")]), "NoSharedWithExclusive")
    end

    test "requests of a client that come in a different sequence are found" do
      assert_violates(web_locks([bug("any_order")]), "ClientOrder")
    end

    test "a release before the end of the callback is found" do
      assert_violates(web_locks([bug("release_early")]), "CallbackHoldsLock")
    end

    test "a promise that the callback process settles before the release is found" do
      assert_violates(web_locks([bug("holder_settles")]), "ReleaseBeforeSettle")
    end

    test "a callback process that continues after the stop of its client is found" do
      assert_violates(web_locks([bug("client_stop_keeps")]), "ClientProcessesStop")
    end

    test "a release at the stop of the client, before its callback stops, is found" do
      assert_violates(web_locks([bug("client_stop_releases_at_once")]), "CallbackHoldsLock")
    end

    test "a lock that stays after the stop of its callback process is found" do
      assert_violates(web_locks([bug("down_keeps_lock")]), "NoLostRequest")
    end

    test "an abort that does not end a request that waits is found" do
      assert_violates(web_locks([bug("abort_ignored")]), "AbortEndsWait")
    end

    test "a monitor that stays after the release is found" do
      assert_violates(web_locks([bug("no_flush")]), "NoStaleMonitor")
    end

    test "a steal that keeps the held locks is found" do
      assert_violates(web_locks([bug("steal_keeps_held") | @locks_steal]), "NoWaitForOptions")
    end

    test "a steal that does not reject the promises of the held locks is found" do
      assert_violates(web_locks([bug("steal_no_reject") | @locks_steal]), "StolenRejected")
    end

    test "a request with if_available that waits is found" do
      assert_violates(
        web_locks([bug("if_available_waits") | @locks_if_available]),
        "NoWaitForOptions"
      )
    end

    test "a callback that runs after an abort before its task is found" do
      assert_violates(web_locks([bug("no_abort_check") | @locks_loop]), "NoCallbackAfterAbort")
    end

    # BR-8 of the security audit: the lock manager added a request to the end
    # of a list with `++`, which copies the list.
    test "an add to the queue that copies the queue is found" do
      assert_violates(web_locks([bug("append_copies")]), "ConstantAdd")
    end

    # The count of the shared locks replaces a read of the held locks: a
    # release that does not change it makes a wrong grant possible.
    test "a count of the shared locks that a release does not change is found" do
      assert_violates(
        web_locks([bug("release_keeps_count") | @locks_two_shared]),
        "SharedCount"
      )
    end

    # The stop of a client finds its requests in the requests that the lock
    # manager knows for it. With no invariant of that index, the callback
    # of the client that continues is found.
    test "a grant that removes the request from the requests of its client is found" do
      assert_violates(web_locks([bug("grant_drops_client")]), "ClientIndex")

      assert_violates(
        web_locks([bug("grant_drops_client"), {"    ClientIndex\n", ""}]),
        "ClientProcessesStop"
      )
    end
  end
end
