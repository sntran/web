defmodule Web.Internal.Timer.Host do
  @moduledoc false

  # The host of the timers of one holder, with no event loop: see
  # `Web.Internal.Timer`. The specification is `tla/Timers.tla`.
  #
  # The host keeps the Erlang timers of the holder. At the time of a timer,
  # the host starts a new process that runs the task of the timer
  # (`Web.Internal.Timer.fire/1`). The host monitors the process of an
  # interval, and keeps the gate of the interval while that process runs:
  # the process starts the next timer of the interval in the same host.
  # Thus a clear always finds the host of its timer.
  #
  # The host monitors the holder, and stops when the holder stops: its
  # Erlang timers stop with it, and no timer of the holder stays on the
  # node. The host also stops when it has no timer, and the next timer of
  # the holder starts a new host.
  #
  # Only a timer of the holder goes into the host, and only an Erlang timer
  # of the host makes a timer end: the host ignores each other message.

  use GenServer

  alias Web.Internal.Timer

  # The host of the holder, in the process dictionary of each process that
  # sets a timer of the holder: `{holder, host}`.
  @key {__MODULE__, :host}

  @doc """
  Starts the Erlang timer of `timer`, with the time `timeout`, in the host
  of its holder. Returns the host.
  """
  @spec arm(Timer.t(), non_neg_integer()) :: pid()
  def arm(%Timer{holder: holder} = timer, timeout) do
    case Process.get(@key) do
      {^holder, host} -> arm(host, timer, timeout)
      _other -> arm_new(timer, timeout)
    end
  end

  # A host that stopped had no timer: a new host gets the timer.
  defp arm(host, timer, timeout) do
    :ok = GenServer.call(host, {:arm, timer, timeout}, :infinity)
    host
  catch
    :exit, _reason -> arm_new(timer, timeout)
  end

  defp arm_new(timer, timeout) do
    {:ok, host} = GenServer.start(__MODULE__, timer.holder)
    Process.put(@key, {timer.holder, host})

    try do
      :ok = GenServer.call(host, {:arm, timer, timeout}, :infinity)
    catch
      # The holder stopped, and its new host stopped with it: the timer
      # does not run.
      :exit, _reason -> :ok
    end

    host
  end

  @doc """
  Cancels the Erlang timer of the gate, after a clear set the gate.
  """
  @spec clear(pid(), :atomics.atomics_ref()) :: :ok
  def clear(host, gate), do: GenServer.cast(host, {:clear, gate})

  @doc false
  # The process of a timer: it starts the next timers of the holder in the
  # same host.
  @spec fire({pid(), pid()}, Timer.t()) :: :ok
  def fire(host, timer) do
    _previous = Process.put(@key, host)
    Timer.fire(timer)
  end

  @impl true
  def init(holder) do
    {:ok,
     %{
       holder: holder,
       monitor: Process.monitor(holder),
       # The timers that wait: the reference of the Erlang timer to the
       # timer.
       timers: %{},
       # The gate of each timer of the host: to the reference of its Erlang
       # timer, or to `{:running, monitor}` while the process of an
       # interval runs.
       gates: %{},
       # The monitor of the process of each interval that runs, to its gate.
       running: %{}
     }}
  end

  @impl true
  def handle_call(
        {:arm, %Timer{holder: holder} = timer, timeout},
        from,
        %{holder: holder} = state
      ) do
    GenServer.reply(from, :ok)
    state = drop(state, timer.gate)

    # A clear that came before the call leaves no timer, and the host can
    # stop.
    if :atomics.get(timer.gate, 1) == 0 do
      tref = :erlang.start_timer(timeout, self(), :fire)
      timers = Map.put(state.timers, tref, timer)
      {:noreply, %{state | timers: timers, gates: Map.put(state.gates, timer.gate, tref)}}
    else
      next(state)
    end
  end

  def handle_call(_request, _from, state), do: {:reply, :denied, state}

  @impl true
  def handle_cast({:clear, gate}, %{gates: gates} = state) when is_map_key(gates, gate),
    do: next(drop(state, gate))

  def handle_cast(_request, state), do: {:noreply, state}

  # The time of a timer ended.
  @impl true
  def handle_info({:timeout, tref, :fire}, %{timers: timers} = state)
      when is_map_key(timers, tref) do
    {timer, timers} = Map.pop!(timers, tref)
    host = {state.holder, self()}

    state =
      if timer.repeat do
        {_pid, monitor} = spawn_monitor(__MODULE__, :fire, [host, timer])

        %{
          state
          | gates: Map.put(state.gates, timer.gate, {:running, monitor}),
            running: Map.put(state.running, monitor, timer.gate)
        }
      else
        _pid = spawn(__MODULE__, :fire, [host, timer])
        %{state | gates: Map.delete(state.gates, timer.gate)}
      end

    next(%{state | timers: timers})
  end

  # The holder stopped: the host and its Erlang timers stop.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{monitor: ref} = state),
    do: {:stop, :normal, state}

  # The process of an interval stopped, and did not start the next timer.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{running: running} = state)
      when is_map_key(running, monitor) do
    {gate, running} = Map.pop!(running, monitor)
    next(%{state | running: running, gates: Map.delete(state.gates, gate)})
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Removes the gate, its Erlang timer, and the monitor of its process.
  defp drop(state, gate) do
    case Map.pop(state.gates, gate) do
      {nil, _gates} ->
        state

      {{:running, monitor}, gates} ->
        Process.demonitor(monitor, [:flush])
        %{state | gates: gates, running: Map.delete(state.running, monitor)}

      {tref, gates} ->
        :erlang.cancel_timer(tref, async: true, info: false)
        %{state | gates: gates, timers: Map.delete(state.timers, tref)}
    end
  end

  # The host stops when it has no timer.
  defp next(state) when map_size(state.gates) == 0, do: {:stop, :normal, state}
  defp next(state), do: {:noreply, state}
end
