defmodule Web.Internal.AbortTimeouts do
  @moduledoc false

  # The steps "run steps after a timeout" of the HTML Standard for the
  # signals of `Web.AbortSignal.timeout/1` that one process makes, with no
  # event loop. The specification is `tla/AbortTimeouts.tla`.
  #
  # A signal of `timeout/1` is a value: its end time, its number, and the
  # process that made it, the maker. It is aborted when its time ended. Only
  # a signal with a process (see `Web.Internal.SignalProcess`) needs a step
  # at the end of its time: the process adds the timeout here at its start.
  #
  # The global of a timeout is the maker. The Standard makes a timeout wait
  # for the timeouts of the same global that started before it with the same
  # or a shorter time. Each such timeout also has the same or an earlier
  # end time. Thus a sequence by the end time, and by the number for the
  # same end time, keeps that rule. The step "optionally, wait a further
  # implementation-defined length of time" of the Standard permits the
  # other waits of this sequence.
  #
  # One process for each maker, the server, keeps the timeouts that wait, in
  # that sequence, with the Erlang timer of each one. It has a key in the
  # registry of `LazyStream`. The first timeout starts it, and it stops when
  # no timeout waits. The server runs the steps of the aborts one at a time:
  # when the first timeout of the sequence ended, a new process runs the
  # listeners of its signal. When that process stops, the server goes to the
  # next timeout. Each timeout costs one insert in a tree, one timer, and
  # one monitor: the cost does not grow with the number of timeouts.
  #
  # The server monitors the process of each signal: the timeout of a process
  # that stops goes out of the sequence. The server does not stop with the
  # maker: a different process can use a signal of the maker. The Erlang
  # timers of the server stop with the server.
  #
  # Only the timer of a timeout makes it end, and the process of a signal
  # examines its end time: the server ignores each other message.

  use GenServer

  alias Web.AbortSignal
  alias Web.Internal.LazyStream
  alias Web.Internal.SignalProcess

  @doc """
  The end time of a timeout of `ms` milliseconds from now: a time of
  `System.monotonic_time(:millisecond)`, rounded up. Thus the timeout does
  not end before `ms` milliseconds.
  """
  @spec end_time(non_neg_integer()) :: integer()
  def end_time(ms) do
    unit = System.convert_time_unit(1, :millisecond, :native)
    Integer.floor_div(System.monotonic_time() + ms * unit + unit - 1, unit)
  end

  @doc """
  Adds the timeout of a signal, for its process, which is the calling
  process. At the end of the time, a new process runs the steps of the
  abort, with the group leader of the calling process.
  """
  @spec add(AbortSignal.t()) :: :ok
  def add(%AbortSignal{kind: {:timeout, end_time, number, maker}}),
    do: add(maker, {{end_time, number, self()}, Process.group_leader()})

  # A server that stopped before the add had no timeout: a new server gets
  # the timeout.
  defp add(maker, timeout) do
    key = {__MODULE__, maker}

    case LazyStream.whereis(key) || start(key, timeout) do
      {:ok, _new_server} -> :ok
      server -> with :gone <- call(server, {:add, timeout}), do: add(maker, timeout)
    end
  end

  # `{:ok, server}` for a new server, which has the timeout. The process of a
  # different signal can start the server between the look and the start: the
  # result is then that server.
  defp start(key, timeout) do
    started = LazyStream.start_server(__MODULE__, timeout, key)
    with {:error, {:already_started, server}} <- started, do: server
  end

  defp call(server, request) do
    GenServer.call(server, request, :infinity)
  catch
    :exit, _reason -> :gone
  end

  @impl true
  def init(timeout) do
    {:ok,
     insert(timeout, %{
       # The timeouts that wait: `{end_time, number, pid}` to the timeout,
       # with the process of the signal. A signal can get a new process
       # before the server knows the stop of the old one: the pid makes a
       # different key.
       timeouts: :gb_trees.empty(),
       # The timer and the monitor of each timeout, to its key.
       timers: %{},
       monitors: %{},
       # The monitor of the process that runs the steps of an abort now, or
       # `nil`.
       running: nil
     })}
  end

  defp insert({{end_time, _number, pid} = key, leader}, state) do
    timer = :erlang.start_timer(end_time, self(), :end, abs: true)
    monitor = Process.monitor(pid)
    timeout = %{leader: leader, timer: timer, monitor: monitor, ended: false}

    %{
      state
      | timeouts: :gb_trees.insert(key, timeout, state.timeouts),
        timers: Map.put(state.timers, timer, key),
        monitors: Map.put(state.monitors, monitor, key)
    }
  end

  @impl true
  def handle_call({:add, {{end_time, number, pid} = key, leader} = timeout}, _from, state)
      when is_integer(end_time) and is_integer(number) and is_pid(pid) and is_pid(leader) do
    if :gb_trees.is_defined(key, state.timeouts),
      do: {:reply, :denied, state},
      else: {:reply, :ok, insert(timeout, state)}
  end

  def handle_call(_request, _from, state), do: {:reply, :denied, state}

  @impl true
  def handle_cast(_request, state), do: {:noreply, state}

  # The time of a timeout ended.
  @impl true
  def handle_info({:timeout, timer, :end}, %{timers: timers} = state)
      when is_map_key(timers, timer) do
    {key, timers} = Map.pop!(timers, timer)

    timeouts =
      :gb_trees.update(key, %{:gb_trees.get(key, state.timeouts) | ended: true}, state.timeouts)

    next(%{state | timers: timers, timeouts: timeouts})
  end

  # The process that ran the steps of an abort stopped.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{running: ref} = state) do
    next(%{state | running: nil})
  end

  # The process of a signal stopped, because nothing waits for the abort:
  # its timeout goes out of the sequence.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{monitors: monitors} = state)
      when is_map_key(monitors, ref) do
    {key, monitors} = Map.pop!(monitors, ref)
    timeout = :gb_trees.get(key, state.timeouts)
    :erlang.cancel_timer(timeout.timer, async: true, info: false)

    next(%{
      state
      | monitors: monitors,
        timeouts: :gb_trees.delete(key, state.timeouts),
        timers: Map.delete(state.timers, timeout.timer)
    })
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The steps of the first timeout of the sequence run when its time ended
  # and no other steps run. The server stops when no timeout waits.
  defp next(%{running: nil} = state) do
    if :gb_trees.is_empty(state.timeouts) do
      {:stop, :normal, state}
    else
      case :gb_trees.smallest(state.timeouts) do
        {key, %{ended: true} = timeout} -> {:noreply, start_abort(key, timeout, state)}
        {_key, _timeout} -> {:noreply, state}
      end
    end
  end

  defp next(state), do: {:noreply, state}

  defp start_abort({_end_time, _number, pid} = key, timeout, state) do
    %{leader: leader, monitor: monitor} = timeout
    Process.demonitor(monitor, [:flush])

    {_pid, running} =
      spawn_monitor(fn ->
        Process.group_leader(self(), leader)
        SignalProcess.run_abort(pid)
      end)

    %{
      state
      | timeouts: :gb_trees.delete(key, state.timeouts),
        monitors: Map.delete(state.monitors, monitor),
        running: running
    }
  end
end
