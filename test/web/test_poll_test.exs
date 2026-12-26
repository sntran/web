defmodule Web.Test.PollTest do
  # The poll of the tests: `Web.Test.Poll`.
  use ExUnit.Case, async: true

  alias Web.Test.Poll

  # A function that gives the values of `values`, one for each call, and
  # then the last value again.
  defp values(values) do
    counter = :counters.new(1, [])

    fun = fn ->
      :counters.add(counter, 1, 1)
      Enum.at(values, :counters.get(counter, 1) - 1, List.last(values))
    end

    {fun, fn -> :counters.get(counter, 1) end}
  end

  test "returns the first value that is not nil or false" do
    {fun, calls} = values([nil, false, nil, %{slot: 1}, :later])
    assert Poll.eventually(fun) == %{slot: 1}
    assert calls.() == 4
  end

  test "returns at once a value that is true at the first call" do
    {fun, calls} = values([:ok])
    assert Poll.eventually(fun) == :ok
    assert calls.() == 1
  end

  test "fails at the time limit, and examines the state at the limit or after it" do
    started = System.monotonic_time(:millisecond)
    test = self()

    error =
      assert_raise ExUnit.AssertionError, fn ->
        Poll.eventually(
          fn ->
            send(test, {:examined, System.monotonic_time(:millisecond)})
            false
          end,
          timeout: 20
        )
      end

    assert error.message == "the condition did not become true in 20 ms"
    times = examined([])
    assert length(times) > 1
    assert List.last(times) >= started + 20
  end

  defp examined(times) do
    receive do
      {:examined, time} -> examined([time | times])
    after
      0 -> Enum.reverse(times)
    end
  end

  test "gives a value that comes at the time limit" do
    deadline = System.monotonic_time(:millisecond) + 20
    assert Poll.eventually(fn -> System.monotonic_time(:millisecond) >= deadline end, timeout: 20)
  end

  test "puts the message in the failure" do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        Poll.eventually(fn -> nil end, timeout: 0, message: "the pool has no idle slot")
      end

    assert error.message ==
             "the pool has no idle slot: the condition did not become true in 0 ms"
  end

  test "calls a function of the message only at the failure" do
    test = self()

    message = fn ->
      send(test, :message_called)
      "the stream is not closed"
    end

    assert Poll.eventually(fn -> :closed end, message: message) == :closed
    refute_received :message_called

    error =
      assert_raise ExUnit.AssertionError, fn ->
        Poll.eventually(fn -> false end, timeout: 0, message: message)
      end

    assert_received :message_called
    assert error.message == "the stream is not closed: the condition did not become true in 0 ms"
  end
end
