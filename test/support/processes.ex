defmodule Web.Test.Processes do
  @moduledoc false

  # A test that looks for a leak of processes must count only the processes
  # that it made. A count of all the processes of the node also counts the
  # processes of other tests, and the processes of an earlier test that
  # stop or start late. Such a count can fail by chance, and it can also
  # hide a leak.
  #
  # `track/0` gives the calling process a new group leader. A process gets
  # the group leader of the process that starts it. Thus each process that
  # the calling process starts after `track/0`, and each process that those
  # processes start, has the new group leader. Where the library sets a
  # group leader itself, for example in the process of a timer, it sets the
  # group leader of the caller. A process of a supervisor of the
  # application, for example a pool of connections, has the group leader of
  # the application: this module does not count it.
  #
  # A process that the test started before `track/0`, for example the
  # acceptor of a test server, keeps its group leader. A task that such a
  # process starts has the test process in `$callers` and `$ancestors`.
  # Thus this module also counts a process that started after `track/0`
  # and has the test process in one of these lists.
  #
  # The new group leader gives each request of input or output to the
  # group leader of the test process. It stops with the test process.

  import ExUnit.Assertions

  # The count of pids that the message of a failure shows for each kind of
  # process.
  @shown 5

  @enforce_keys [:owner, :group, :known]
  defstruct @enforce_keys

  @type t :: %__MODULE__{owner: pid(), group: pid(), known: MapSet.t(pid())}

  @doc """
  Gives the calling process a new group leader. Returns the handle for
  `list/1` and `assert_stopped/2`.
  """
  @spec track() :: t()
  def track do
    owner = self()
    known = MapSet.new(Process.list())
    leader = Process.group_leader()
    group = spawn_link(fn -> forward(leader) end)
    true = Process.group_leader(owner, group)
    %__MODULE__{owner: owner, group: group, known: known}
  end

  defp forward(leader) do
    receive do
      message ->
        send(leader, message)
        forward(leader)
    end
  end

  @doc """
  The processes of the test that are alive: each process that started
  after `track/0`, and that has the new group leader, or that has the test
  process in `$callers` or `$ancestors`.
  """
  @spec list(t()) :: [pid()]
  def list(%__MODULE__{} = tracked) do
    for pid <- Process.list(),
        pid != tracked.group,
        not MapSet.member?(tracked.known, pid),
        of_test?(pid, tracked),
        do: pid
  end

  defp of_test?(pid, %{owner: owner, group: group}) do
    case Process.info(pid, [:group_leader, :dictionary]) do
      [group_leader: ^group, dictionary: _dictionary] ->
        true

      [group_leader: _other, dictionary: dictionary] ->
        owner in lineage(dictionary, :"$callers") or owner in lineage(dictionary, :"$ancestors")

      # The process stopped.
      nil ->
        false
    end
  end

  defp lineage(dictionary, key) do
    case List.keyfind(dictionary, key, 0) do
      {^key, pids} when is_list(pids) -> pids
      _other -> []
    end
  end

  @doc """
  Waits until each process of the test stopped, for at most `timeout` ms.
  At the limit, fails with a message that names each process that stays:
  its registered name, its initial call, and its current function. With a
  `timeout` of 0, examines the processes one time.

  The wait uses a monitor of each process: no sleep. A process of the test
  can start a new process before it stops. Thus the wait looks again until
  it finds no process of the test.
  """
  @spec assert_stopped(t(), non_neg_integer()) :: :ok
  def assert_stopped(%__MODULE__{} = tracked, timeout \\ 5_000) do
    await_stopped(tracked, System.monotonic_time(:millisecond) + timeout)
  end

  defp await_stopped(tracked, deadline) do
    case list(tracked) do
      [] ->
        :ok

      pids ->
        monitors = Map.new(pids, &{Process.monitor(&1), &1})

        if await_down(monitors, deadline) do
          await_stopped(tracked, deadline)
        else
          flunk_stays(list(tracked))
        end
    end
  end

  # The last processes can stop at the limit. The message has one line for
  # each kind of process: the processes with the same name, initial call,
  # and current function. The line gives their count, and some of their
  # pids.
  defp flunk_stays([]), do: :ok

  defp flunk_stays(stays) do
    kinds =
      stays
      |> Enum.group_by(&describe/1)
      |> Enum.map_join("\n", fn {kind, pids} ->
        shown = pids |> Enum.take(@shown) |> Enum.map_join(", ", &inspect/1)
        more = if length(pids) > @shown, do: ", ...", else: ""
        "  #{length(pids)}: #{kind} (#{shown}#{more})"
      end)

    flunk("#{length(stays)} processes of the test did not stop:\n" <> kinds)
  end

  defp await_down(monitors, _deadline) when map_size(monitors) == 0, do: true

  defp await_down(monitors, deadline) do
    time = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, ref, :process, _pid, _reason} when is_map_key(monitors, ref) ->
        await_down(Map.delete(monitors, ref), deadline)
    after
      time ->
        Enum.each(monitors, fn {ref, _pid} -> Process.demonitor(ref, [:flush]) end)
        false
    end
  end

  @doc """
  Tells which process `pid` is: its registered name, its initial call, and
  its current function. The initial call of a process of `:proc_lib`, for
  example a `GenServer`, is the call that its `$initial_call` gives.
  """
  @spec describe(pid()) :: String.t()
  def describe(pid) do
    case Process.info(pid, [:registered_name, :initial_call, :current_function, :dictionary]) do
      [
        registered_name: name,
        initial_call: initial,
        current_function: current,
        dictionary: dictionary
      ] ->
        name = if name == [], do: nil, else: name

        initial =
          case List.keyfind(dictionary, :"$initial_call", 0) do
            {:"$initial_call", call} -> call
            nil -> initial
          end

        "name: #{inspect(name)}, initial call: #{mfa(initial)}, current function: #{mfa(current)}"

      nil ->
        "stopped"
    end
  end

  defp mfa({module, function, arity}), do: Exception.format_mfa(module, function, arity)
  defp mfa(other), do: inspect(other)
end
