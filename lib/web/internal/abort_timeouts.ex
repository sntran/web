defmodule Web.Internal.AbortTimeouts do
  @moduledoc false

  # The steps "run steps after a timeout" of the HTML Standard for the
  # signals of `Web.AbortSignal.timeout/1` that one process makes, with no
  # event loop. The specification is `tla/AbortTimeouts.tla`.
  #
  # The global of a timeout is the process that makes it, the maker. The
  # Standard makes a timeout wait for the timeouts of the same global that
  # started before it with the same or a shorter time. Each such timeout
  # also has the same or an earlier end time. Thus a sequence by the end
  # time, and by the sequence of the start for the same end time, keeps
  # that rule. The step "optionally, wait a further implementation-defined
  # length of time" of the Standard permits the other waits of this
  # sequence.
  #
  # One process for each maker, the server, keeps the timeouts that wait, in
  # that sequence, with the Erlang timer of each one. The server aborts the
  # signals one at a time: when the first timeout of the sequence ended, a
  # new process aborts its signal and runs its listeners. When that process
  # stops, the server goes to the next timeout. Each timeout costs one
  # insert in a tree, one timer, and one monitor: the cost does not grow
  # with the number of timeouts.
  #
  # The server monitors each signal: a signal that stops with no abort,
  # because it has no use, goes out of the sequence. The server stops when
  # no timeout waits, and the maker starts a new server for its next
  # timeout. The server does not stop with the maker: a different process
  # can use a signal of the maker. The Erlang timers of the server stop
  # with the server.
  #
  # Only the maker adds a timeout, and only the timer of a timeout makes it
  # end: the server ignores each other message.

  use GenServer

  # The server of the maker, in the process dictionary of the maker.
  @key {__MODULE__, :server}

  @doc """
  Adds a timeout of `ms` milliseconds of the calling process: at the end
  of the time, a new process aborts the signal of the controller with
  `reason`.
  """
  @spec add(Web.AbortController.t(), non_neg_integer(), term()) :: :ok
  def add(%Web.AbortController{} = controller, ms, reason) do
    # The end time is a time of `System.monotonic_time(:millisecond)`,
    # rounded up: the timer does not end before `ms` milliseconds.
    unit = System.convert_time_unit(1, :millisecond, :native)
    end_time = Integer.floor_div(System.monotonic_time() + ms * unit + unit - 1, unit)
    request = {:add, controller, end_time, reason}

    case Process.get(@key) do
      nil -> add_new(request)
      server -> add(server, request)
    end
  end

  # A server that stopped had no timeout: a new server gets the timeout.
  defp add(server, request) do
    GenServer.call(server, request, :infinity)
  catch
    :exit, _reason -> add_new(request)
  end

  defp add_new(request) do
    {:ok, server} = GenServer.start(__MODULE__, self())
    Process.put(@key, server)
    add(server, request)
  end

  @impl true
  def init(maker) do
    {:ok,
     %{
       maker: maker,
       # The timeouts that wait: `{end_time, number}` to the timeout. The
       # number tells the sequence of the adds.
       timeouts: :gb_trees.empty(),
       next: 0,
       # The timer and the monitor of each timeout, to its key.
       timers: %{},
       monitors: %{},
       # The monitor of the process that aborts a signal now, or `nil`.
       running: nil
     }}
  end

  @impl true
  def handle_call({:add, controller, end_time, reason}, {maker, _tag}, %{maker: maker} = state) do
    key = {end_time, state.next}
    timer = :erlang.start_timer(end_time, self(), :end, abs: true)
    monitor = Process.monitor(controller.signal.pid)

    timeout = %{
      controller: controller,
      reason: reason,
      timer: timer,
      monitor: monitor,
      ended: false
    }

    state = %{
      state
      | timeouts: :gb_trees.insert(key, timeout, state.timeouts),
        next: state.next + 1,
        timers: Map.put(state.timers, timer, key),
        monitors: Map.put(state.monitors, monitor, key)
    }

    {:reply, :ok, state}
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

  # The process that aborted a signal stopped: its listeners ran.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{running: ref} = state) do
    next(%{state | running: nil})
  end

  # A signal stopped with no abort: its timeout goes out of the sequence.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{monitors: monitors} = state)
      when is_map_key(monitors, ref) do
    {key, monitors} = Map.pop!(monitors, ref)
    {timeout, timeouts} = take(key, state.timeouts)
    :erlang.cancel_timer(timeout.timer, async: true, info: false)
    timers = Map.delete(state.timers, timeout.timer)
    next(%{state | monitors: monitors, timeouts: timeouts, timers: timers})
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The first timeout of the sequence aborts its signal when its time
  # ended and no abort runs. The server stops when no timeout waits.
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

  defp start_abort(key, timeout, state) do
    Process.demonitor(timeout.monitor, [:flush])

    {_pid, running} =
      spawn_monitor(fn ->
        Web.AbortSignal.__signal_abort__(timeout.controller, timeout.reason)
      end)

    %{
      state
      | timeouts: :gb_trees.delete(key, state.timeouts),
        monitors: Map.delete(state.monitors, timeout.monitor),
        running: running
    }
  end

  defp take(key, tree), do: {:gb_trees.get(key, tree), :gb_trees.delete(key, tree)}
end
