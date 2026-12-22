defmodule Web.Test.Poll do
  @moduledoc false

  # A poll with a time limit, for a state that no message tells: for
  # example, the state of a process that `:sys.get_state/1` gives, or the
  # count of the processes of a supervisor.
  #
  #     Poll.eventually(fn -> :sys.get_state(pool).idle == [] end)
  #     slot = Poll.eventually(fn -> Map.get(:sys.get_state(pool).slots, ref) end)
  #
  # Use a poll only when no message, monitor, trace, or barrier tells the
  # state. A barrier such as `Web.Test.ScriptedIterator.settle/2` or
  # `Web.Test.Rest.await_rest/2` is better when the test waits for
  # processes that do work.
  #
  # The interval between two examinations is short, thus a state that comes
  # soon does not make the test slow. The time limit is only for a state
  # that does not come: then the test fails with a message, and does not
  # wait with no end.

  import ExUnit.Assertions

  # The time in milliseconds between two examinations.
  @interval 2

  # The default time limit in milliseconds.
  @timeout 5_000

  @doc """
  Calls `fun` until it returns a value that is not `nil` or `false`, and
  returns that value. The function must return `false` for a state that
  did not come, not raise: a raise, such as a failed `assert`, ends the
  poll at once.

  When the value does not come in the time limit, the test fails. The
  last examination comes at the time limit or after it: thus a slow
  examination that ends after the limit with a true value does not make
  the test fail.

  Options:

    * `:timeout`: the time limit in milliseconds. The default is 5000.
    * `:message`: a text that tells the state that did not come, or a
      function that returns this text. The test calls the function only at
      the failure: thus it can examine the state at that time.
  """
  @spec eventually((-> result), keyword()) :: result when result: term()
  def eventually(fun, options \\ []) when is_function(fun, 0) and is_list(options) do
    timeout = Keyword.get(options, :timeout, @timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline, timeout, options)
  end

  # The time is read before the examination: thus the examination that
  # makes the test fail starts at the time limit or after it.
  defp poll(fun, deadline, timeout, options) do
    now = System.monotonic_time(:millisecond)

    case fun.() do
      result when result not in [nil, false] ->
        result

      _no when now >= deadline ->
        flunk(failure(timeout, Keyword.get(options, :message)))

      _no ->
        Process.sleep(@interval)
        poll(fun, deadline, timeout, options)
    end
  end

  defp failure(timeout, nil), do: "the condition did not become true in #{timeout} ms"

  defp failure(timeout, message) when is_function(message, 0),
    do: failure(timeout, message.())

  defp failure(timeout, message) when is_binary(message),
    do: "#{message}: the condition did not become true in #{timeout} ms"
end
