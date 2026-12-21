defmodule Web.Test.Rest do
  @moduledoc false

  # A barrier for processes that a test does not know one by one. The
  # processes have a group leader of their own. A process gets the group
  # leader of the process that starts it. Thus each process that the
  # processes of the group start is in the group too, as in the bridge of
  # the WPT runner.

  @doc """
  Waits until the processes of the group are at rest. The wait has no time
  limit.

  The processes of the group are at rest when two looks at them see the
  same processes, each one waiting with an empty queue, and with the same
  number of reductions: no process ran between the two looks. One look is
  not sufficient: it sees the processes one after the other, and a message
  can be on its way from a process that it saw to a process that it saw
  before.
  """
  @spec await_rest(pid()) :: :ok
  def await_rest(group), do: await_rest(group, nil)

  defp await_rest(group, previous) do
    current = look(group)

    if current != nil and current == previous do
      :ok
    else
      Process.sleep(1)
      await_rest(group, current)
    end
  end

  @at_rest [:group_leader, :status, :message_queue_len, :reductions]

  # The reductions of each process of the group, or `nil` when a process
  # runs or has a message.
  defp look(group) do
    Enum.reduce_while(Process.list(), %{}, fn pid, snapshot ->
      case Process.info(pid, @at_rest) do
        [group_leader: ^group, status: :waiting, message_queue_len: 0, reductions: reductions] ->
          {:cont, Map.put(snapshot, pid, reductions)}

        [{:group_leader, ^group} | _busy] ->
          {:halt, nil}

        _other ->
          {:cont, snapshot}
      end
    end)
  end
end
