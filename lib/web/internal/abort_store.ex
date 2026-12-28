defmodule Web.Internal.AbortStore do
  @moduledoc false

  # The state of the signal of each `Web.AbortController`, and the one
  # process that changes it.
  #
  # ## The flag
  #
  # A signal of a controller has no process while nothing waits for its
  # abort: its state is a flag, an `:atomics` array of three numbers. Each
  # copy of the signal, in each process of the node, has the reference of
  # the array, and reads the state with no message. The VM removes the array
  # after the last copy: thus a controller that goes out of use leaves
  # nothing, also in a process that lives for a long time.
  #
  #   1. the status: open, claimed, or aborted, with the place of the
  #      reason;
  #   2. the order of the abort (see below);
  #   3. the key of the controller. A process that has only the signal does
  #      not have the key, and the store refuses an abort with a wrong key.
  #
  # The reasons of `abort()` with no argument and of `timeout/1` are in the
  # status: they never go away. Each other reason is a row of the table of
  # the store, for the linger time (5000 ms with the linger time
  # `:infinity`). The row also stays while the signal has a process: the
  # steps of the abort then run. A read after the row went away gives the
  # default reason.
  #
  # ## The order of the aborts
  #
  # The signal of `Web.AbortSignal.any/1` has the reason of the source that
  # aborted first. Thus each abort has an order: a time of
  # `System.monotonic_time/0`, which is larger than the order of each abort
  # before it. The order can thus be compared with the end time of a signal
  # of `Web.AbortSignal.timeout/1`, which has no flag.
  #
  # Only the store changes a flag. It does one abort at a time:
  #
  #   1. it claims the flag;
  #   2. it takes the time: the order;
  #   3. it writes the row, the order, and then the status "aborted".
  #
  # The abort of a flag that a read finds open will have a later order. A
  # flag that it finds claimed can have an order before the time of the read:
  # the read waits for the store. See `tla/AbortOrder.tla`.
  #
  # ## The process of the signal
  #
  # Then the store looks for the process of the signal (see
  # `Web.Internal.SignalProcess`), and tells it the abort. A process that
  # starts reads the flag after it registered itself. Thus either the store
  # finds the process, or the process finds the abort. See
  # `tla/AbortSignal.tla`.
  #
  # ## The exceptions
  #
  #   * With no store (the application did not start, or it stops), the
  #     process of the abort changes the flag itself, with the default
  #     reason. A claim of a store that stopped also gets the default reason.
  #   * A signal can be on a different node. Its flag stays on its own node:
  #     a read and an abort go to that node. When no process of that node
  #     has a copy, the flag is gone. The abort is then only a row of the
  #     table.

  use GenServer

  alias Web.DOMException
  alias Web.Internal.SignalProcess

  @table __MODULE__
  @sweep_interval 1_000
  @handoff_linger 5_000

  # The places of the array.
  @status 1
  @order 2
  @key 3

  # The values of the status.
  @open 0
  @claimed 1
  @abort_error 2
  @timeout_error 3
  @stored 4

  @type flag :: reference()

  def start_link(_init), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Makes a flag that is open, and its key."
  @spec new() :: {flag(), integer()}
  def new do
    flag = :atomics.new(3, signed: true)
    key = :erlang.unique_integer()
    :ok = :atomics.put(flag, @key, key)
    {flag, key}
  end

  @doc """
  Aborts the signal of the flag. The process `aborter` runs the steps of the
  abort. Returns `{:ok, pid}` with the process of the signal, or `{:ok,
  nil}` when nothing waits for the abort. Returns `:already` when the signal
  aborted before, or for a wrong key. The reason `nil` is `undefined`: the
  steps "signal abort" then use a new `AbortError`.
  """
  @spec abort(flag(), integer() | nil, term(), pid()) :: {:ok, pid() | nil} | :already
  def abort(flag, key, nil, aborter), do: abort(flag, key, DOMException.abort_error(), aborter)

  def abort(flag, key, reason, aborter) when node(flag) == node() do
    GenServer.call(__MODULE__, {:abort, flag, key, reason, aborter}, :infinity)
  catch
    :exit, _reason -> abort_alone(flag, key)
  end

  def abort(flag, key, reason, aborter) do
    :erpc.call(node(flag), __MODULE__, :abort, [flag, key, reason, aborter])
  catch
    :error, {:erpc, _reason} -> :already
  end

  @doc """
  The order and the reason of the abort of a flag of this node, or `nil`
  for a flag that is open.
  """
  @spec entry(flag()) :: {integer(), term()} | nil
  def entry(flag) do
    case status(flag) do
      @open -> nil
      @claimed -> claimed(flag)
      @abort_error -> {:atomics.get(flag, @order), DOMException.abort_error()}
      @timeout_error -> {:atomics.get(flag, @order), DOMException.timeout_error()}
      @stored -> row(flag) || {:atomics.get(flag, @order), DOMException.abort_error()}
      :gone -> row(flag)
    end
  end

  # The status, or `:gone` for a flag that this node does not have any more.
  defp status(flag) do
    :atomics.get(flag, @status)
  rescue
    ArgumentError -> :gone
  end

  defp row(flag) do
    case :ets.lookup(@table, flag) do
      [{_flag, reason, _end_time, order}] -> {order, reason}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # The store completes each claim before its next answer. A claim that
  # stays is the claim of a store that stopped.
  defp claimed(flag) do
    try do
      :ok = GenServer.call(__MODULE__, :sync, :infinity)
    catch
      :exit, _reason -> :ok
    end

    :ok = complete(flag)
    entry(flag)
  end

  # The abort with no store. The store can stop at each step of the abort,
  # also after its write: the process of the signal then does not know the
  # abort. Thus the result has that process for each state of the flag: the
  # process gives the steps of the abort one time only.
  defp abort_alone(flag, key) do
    if :atomics.get(flag, @key) == key do
      _status = :atomics.compare_exchange(flag, @status, @open, @claimed)
      :ok = complete(flag)
      {:ok, SignalProcess.whereis(flag)}
    else
      :already
    end
  rescue
    ArgumentError -> :already
  end

  # Completes a claim with the default reason.
  defp complete(flag) do
    if :atomics.get(flag, @status) == @claimed do
      _order = :atomics.compare_exchange(flag, @order, 0, System.monotonic_time())
      _status = :atomics.compare_exchange(flag, @status, @claimed, @abort_error)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # The process
  # ---------------------------------------------------------------------------

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, %{timer: sweep_later(), last: System.monotonic_time()}}
  end

  @impl true
  def handle_call({:abort, flag, key, reason, aborter}, _from, state)
      when is_reference(flag) and is_pid(aborter) do
    if abort?(flag, key) do
      order = claim(flag, state.last)
      :ok = write(flag, reason, order)
      pid = SignalProcess.whereis(flag)
      if pid, do: send(pid, {:signal_aborted, aborter})
      {:reply, {:ok, pid}, %{state | last: order}}
    else
      {:reply, :already, state}
    end
  end

  def handle_call(:sync, _from, state), do: {:reply, :ok, state}
  def handle_call(_request, _from, state), do: {:reply, :denied, state}

  # A flag that is gone has no key.
  defp abort?(flag, key) do
    case status(flag) do
      @open -> :atomics.get(flag, @key) == key
      :gone -> row(flag) == nil
      _aborted -> false
    end
  end

  # The order comes after the claim, and it is larger than the order of the
  # last abort.
  defp claim(flag, last) do
    put(flag, @status, @claimed)
    max(System.monotonic_time(), last + 1)
  end

  defp write(flag, reason, order) do
    status = place(reason)

    if status == @stored or status(flag) == :gone,
      do: :ets.insert(@table, {flag, reason, now() + linger(), order})

    put(flag, @order, order)
    put(flag, @status, status)
  end

  defp place(reason) do
    cond do
      reason == DOMException.abort_error() -> @abort_error
      reason == DOMException.timeout_error() -> @timeout_error
      true -> @stored
    end
  end

  defp put(flag, place, value) do
    :atomics.put(flag, place, value)
  rescue
    # The flag is gone.
    ArgumentError -> :ok
  end

  @impl true
  def handle_cast(_request, state), do: {:noreply, state}

  # Only the timer of the process starts a sweep: a different message
  # does not start more sweeps.
  @impl true
  def handle_info({:sweep, timer}, %{timer: timer} = state) do
    expired = [{{:"$1", :_, :"$2", :_}, [{:<, :"$2", now()}], [:"$1"]}]

    for flag <- :ets.select(@table, expired), SignalProcess.whereis(flag) == nil do
      :ets.delete(@table, flag)
    end

    {:noreply, %{state | timer: sweep_later()}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp now, do: System.monotonic_time(:millisecond)

  defp linger do
    case Web.Promise.default_linger() do
      :infinity -> @handoff_linger
      linger -> linger
    end
  end

  defp sweep_later do
    timer = make_ref()
    Process.send_after(self(), {:sweep, timer}, @sweep_interval)
    timer
  end
end
