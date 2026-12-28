defmodule Web.PromiseLeakTest do
  # These tests set the linger time for the application. Thus they cannot
  # run at the same time as other tests. They count only the processes that
  # the test made: see `Web.Test.Processes`.
  use ExUnit.Case, async: false

  import Web, only: [await: 1]

  alias Web.Promise
  alias Web.Test.Processes

  @count 2_000
  # A short linger time, thus the tests do not wait for the default time.
  @linger 100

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

  test "the application setting gives the default linger time" do
    promise = Promise.new(fn resolve, _reject -> resolve.(:value) end)
    assert await(promise) == :value

    ref = Process.monitor(promise.pid)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000
  end

  test "settled promises start no process" do
    processes = Processes.track()

    for index <- 1..@count do
      assert await(Promise.resolve(index)) == index
      assert catch_exit(await(Promise.reject(index))) == index
    end

    Processes.assert_stopped(processes, 0)
  end

  test "a process that stays alive does not keep the promises that it awaited" do
    processes = Processes.track()

    for index <- 1..@count do
      assert await(Promise.new(fn resolve, _reject -> resolve.(index) end)) == index
    end

    Processes.assert_stopped(processes)
  end

  test "a process that stays alive does not keep awaited chains and combinators" do
    processes = Processes.track()

    for index <- 1..div(@count, 10) do
      first = Promise.new(fn resolve, _reject -> resolve.(index) end)
      second = Promise.then(first, &(&1 + 1))
      third = Promise.catch(second, fn _reason -> :not_used end)

      assert await(Promise.all([first, second, third])) == [index, index + 1, index + 1]
      assert await(Promise.race([first, second])) in [index, index + 1]
    end

    Processes.assert_stopped(processes)
  end

  test "pending promises stop when their owner stops" do
    processes = Processes.track()
    parent = self()

    owner =
      spawn(fn ->
        for _ <- 1..@count do
          Promise.new(fn _resolve, _reject -> Process.sleep(:infinity) end)
        end

        send(parent, :promises_started)
        Process.sleep(:infinity)
      end)

    assert_receive :promises_started, 5_000
    assert length(Processes.list(processes)) > @count

    Process.exit(owner, :kill)
    Processes.assert_stopped(processes)
  end
end
