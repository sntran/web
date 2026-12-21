defmodule Web.Test.Rest do
  @moduledoc false

  # A barrier for processes that a test does not know one by one: for
  # example, the processes of a pipe, and the workers of the streams. The
  # processes have a group leader of their own. A process gets the group
  # leader of the process that starts it. Thus each process that the
  # processes of the group start is in the group too, as in the bridge of
  # the WPT runner.
  #
  #     group = Rest.start_group()
  #     stream = Rest.run_in_group(group, fn -> ReadableStream.new(source) end)
  #     Rest.await_rest(group)

  import ExUnit.Assertions

  @doc """
  Starts a group leader. It gives each request of input or output to the
  group leader of the caller. It stops when it gets `:stop`, or when the
  caller stops.
  """
  @spec start_group() :: pid()
  def start_group do
    leader = Process.group_leader()
    caller = self()
    spawn(fn -> forward(leader, Process.monitor(caller)) end)
  end

  defp forward(leader, monitor) do
    receive do
      :stop ->
        :ok

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :ok

      message ->
        send(leader, message)
        forward(leader, monitor)
    end
  end

  @doc """
  Calls `fun` in the calling process with the group leader `group`, and
  returns the result of `fun`. Thus each process that `fun` starts is in
  the group. The calling process gets its own group leader again before
  the function returns: the calling process is not in the group.
  """
  @spec run_in_group(pid(), (-> result)) :: result when result: term()
  def run_in_group(group, fun) do
    leader = Process.group_leader()
    Process.group_leader(self(), group)

    try do
      fun.()
    after
      Process.group_leader(self(), leader)
    end
  end

  @doc """
  Waits until the processes of the group are at rest.

  The processes of the group are at rest when two looks at them see the
  same processes, each one waiting with an empty queue, and with the same
  number of reductions: no process ran between the two looks. One look is
  not sufficient: it sees the processes one after the other, and a message
  can be on its way from a process that it saw to a process that it saw
  before.

  A process that waits for a timer is at rest. Thus the barrier does not
  wait for the steps of a timer.

  The default `timeout` is `:infinity`: the wait has no time limit. With a
  `timeout` in milliseconds, the test fails when the processes are not at
  rest at the end of that time, for example when a fault makes them work
  with no end. The failure message gives the processes of the group.
  """
  @spec await_rest(pid(), timeout()) :: :ok
  def await_rest(group, timeout \\ :infinity) do
    deadline =
      if timeout == :infinity, do: :infinity, else: System.monotonic_time(:millisecond) + timeout

    await_rest(group, deadline, nil)
  end

  defp await_rest(group, deadline, previous) do
    current = look(group)

    cond do
      current != nil and current == previous ->
        :ok

      deadline != :infinity and System.monotonic_time(:millisecond) >= deadline ->
        flunk("the processes of the group are not at rest: #{inspect(members(group))}")

      true ->
        Process.sleep(1)
        await_rest(group, deadline, current)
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

  @member [:group_leader, :status, :message_queue_len, :current_function]

  # Each process of the group, with its state, its queue, and its function.
  defp members(group) do
    for pid <- Process.list(),
        [{:group_leader, ^group} | info] <- [Process.info(pid, @member)],
        do: {pid, info}
  end
end
