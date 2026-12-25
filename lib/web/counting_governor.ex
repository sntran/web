defmodule Web.CountingGovernor do
  @moduledoc """
  A governor with a fixed number of tokens, as `CountingGovernor` of the
  TC39 proposal "concurrency control": a counting semaphore. Use it with
  the functions of `Web.Governor` and `Web.AbortableGovernor`.

  The field `capacity` is the number of tokens. An acquisition gets a
  token when a token is free. Else it waits in a queue, and gets the token
  of the next release, in the sequence of the acquisitions. The
  acquisitions of one process are in the sequence of its calls. An
  acquisition, a release, an abort, and the stop of a waiter cost constant
  time, also with a long queue. The governor ignores a message that it
  does not know.

      iex> governor = Web.CountingGovernor.new(1)
      iex> token = Web.await(Web.Governor.acquire(governor))
      iex> waiting = Web.Governor.acquire(governor)
      iex> Web.GovernorToken.release(token)
      :ok
      iex> %Web.GovernorToken{} = Web.await(waiting)

  ## The holder of a token

  A token belongs to the owner of the process that called
  `Web.Governor.acquire/1`. A process is its own owner. The process of a
  promise, and the process of a stream callback, have the owner of the
  promise or of the stream.

  When the owner stops, the governor takes the token back. Thus a process
  that stops with a failure, or that forgets the release, does not decrease
  the capacity. This is also applicable to `Web.Governor.with/2`: when its
  owner stops, its work stops, and the governor takes the token back.

  If you give a token to a different process, keep the owner alive until the
  release.

  ## The life of a governor

  There are two procedures to make a governor:

    * `new/1` makes a governor as the constructor
      `new CountingGovernor(capacity)`. It is a value with no process and no
      owner: a process that lives for a long time, for example a
      `GenServer`, can make a governor for each piece of work. The first
      acquisition starts a process, which keeps the tokens and the queue.
      The process stops when no token is in use and no acquisition waits,
      and the next acquisition starts a new one. All the copies of the
      governor are one governor, also in different processes.

    * `start_link/1` makes a governor for a supervision tree. Such a
      governor has no owner, and limits the work of all the processes of an
      application. `get/1` gives the governor of the process:

          children = [
            {Web.CountingGovernor, capacity: 4, name: MyApp.FetchLimit}
          ]

          governor = Web.CountingGovernor.get(MyApp.FetchLimit)
          Web.Governor.with(governor, fn -> Web.fetch(url) end)

  The specifications are `tla/Acquisition.tla` and `tla/GovernorLife.tla`.
  """

  use GenServer

  alias Web.GovernorToken
  alias Web.Internal.LazyStream
  alias Web.Promise

  # A governor of `new/1` has the field `ref`, and its process registers
  # itself with that reference. A governor of `get/1` has the field `pid`.
  defstruct [:pid, :capacity, :ref]

  @typedoc "A governor. The fields `pid` and `ref` are private."
  @type t :: %__MODULE__{
          pid: GenServer.server() | nil,
          capacity: non_neg_integer(),
          ref: reference() | nil
        }

  @typedoc false
  @type waiter :: %{
          waiter_ref: reference(),
          pid: pid(),
          holder: pid(),
          monitor_ref: reference()
        }

  @typedoc false
  # An acquisition: the process that gets the token, its reference, and the
  # holder of the token.
  @type acquisition :: {pid(), reference(), pid()}

  @typedoc false
  @type state :: %{
          lazy: boolean(),
          capacity: non_neg_integer(),
          in_use: non_neg_integer(),
          queue: :queue.queue(reference()),
          stale: non_neg_integer(),
          active_tokens: %{optional(reference()) => reference()},
          holder_monitors: %{optional(reference()) => reference()},
          waiting: %{optional(reference()) => waiter()},
          waiter_monitors: %{optional(reference()) => reference()}
        }

  @doc """
  Makes a governor with a fixed capacity, as the constructor
  `new CountingGovernor(capacity)`. It has a process only while a token is
  in use or an acquisition waits. See the section "The life of a governor".

  Raises `ArgumentError` for a capacity that is not an integer, or that is
  negative.
  """
  @spec new(non_neg_integer()) :: t()
  def new(capacity) do
    validate_capacity!(capacity)
    %__MODULE__{capacity: capacity, ref: make_ref()}
  end

  @doc """
  Starts a governor for a supervision tree. Its process stays also when no
  process uses it.

  ## Options

    * `:capacity` - the number of tokens. This option is necessary.
    * `:name` - a name for the process, as for `GenServer.start_link/3`.

  The proposal has no such function: see "The life of a governor".
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    capacity = Keyword.fetch!(opts, :capacity)
    validate_capacity!(capacity)
    GenServer.start_link(__MODULE__, {:named, capacity}, Keyword.take(opts, [:name]))
  end

  @doc """
  Returns the governor of a process that `start_link/1` started. `server`
  is the pid or the name of the process.

  The proposal has no such function: a supervisor starts a process, and the
  functions of `Web.Governor` need the struct of the governor.
  """
  @spec get(GenServer.server()) :: t()
  def get(server) do
    %__MODULE__{pid: server, capacity: GenServer.call(server, :capacity)}
  end

  defp validate_capacity!(capacity) when is_integer(capacity) and capacity >= 0, do: :ok

  defp validate_capacity!(capacity) do
    raise ArgumentError,
          "CountingGovernor capacity must be a non-negative integer, got: #{inspect(capacity)}"
  end

  @doc false
  @spec acquire(t()) :: Promise.t()
  def acquire(%__MODULE__{} = governor), do: acquire_abortable(governor).promise

  @doc false
  # The owner of the process that calls this function is the holder of the
  # token. A process is its own owner, unless it is the process of a promise
  # or of a stream callback: such a process stops after its work, and its
  # owner continues.
  #
  # The caller gives the acquisition to the governor itself, before it gets
  # the promise. Thus the governor gets the acquisitions of one process in
  # the sequence of the calls, as `acquire()` does in JavaScript. The
  # processes of the promises have no such sequence. See
  # `tla/Acquisition.tla`.
  @spec acquire_abortable(t()) :: %{abort: (-> :ok), promise: Promise.t()}
  def acquire_abortable(%__MODULE__{} = governor) do
    holder = Promise.owner()
    waiter_ref = make_ref()
    {promise, resolve, reject} = Promise.with_resolvers()

    settle = fn
      {:granted, token_ref} -> resolve.(%GovernorToken{governor: governor, ref: token_ref})
      {:rejected, reason} -> reject.(reason)
      :released -> :ok
    end

    waiter = spawn(fn -> waiter_ref |> wait_for_token(promise.pid) |> settle.() end)

    # The governor has the acquisition after `request/2`. Thus an abort
    # always comes after the acquisition.
    abort =
      case request(governor, {waiter, waiter_ref, holder}) do
        {:ok, pid} ->
          fn -> GenServer.cast(pid, {:abort_waiter, waiter_ref}) end

        :gone ->
          send(waiter, {:governor_rejected, waiter_ref, not_available()})
          fn -> :ok end
      end

    %{abort: abort, promise: promise}
  end

  @doc false
  # The reference of a token has the process that gave it.
  @spec release_token(t(), {pid(), reference()}) :: :ok
  def release_token(%__MODULE__{}, {pid, token_ref}) when is_pid(pid) and is_reference(token_ref),
    do: GenServer.cast(pid, {:release, token_ref})

  @doc false
  # The first acquisition of a governor of `new/1` starts its process, and
  # the start handles the acquisition. Thus the process has a use when its
  # start ends. The monitor of a waiter or of a holder that stopped before
  # ends that use.
  def init({:lazy, capacity, acquisition}),
    do: {:ok, acquire_token(acquisition, new_state(true, capacity))}

  def init({:named, capacity}), do: {:ok, new_state(false, capacity)}

  defp new_state(lazy?, capacity) do
    %{
      # TRUE for the process of a governor of `new/1`: it stops when it has
      # no use.
      lazy: lazy?,
      capacity: capacity,
      in_use: 0,
      # The references of the waiters, the oldest first, and the count of
      # the references of waiters that went away: see `drop_waiter/1`.
      queue: :queue.new(),
      stale: 0,
      # token_ref => the monitor of the process that holds the token
      active_tokens: %{},
      # the monitor of a holder => token_ref
      holder_monitors: %{},
      waiting: %{},
      waiter_monitors: %{}
    }
  end

  @doc false
  def handle_call(:capacity, _from, state), do: {:reply, state.capacity, state}

  # The answer has the process that has the acquisition. A process that is
  # not a waiter can send an acquisition with a known reference: the
  # governor ignores it.
  def handle_call({:acquire, {waiter_pid, waiter_ref, holder} = acquisition}, _from, state)
      when is_pid(waiter_pid) and is_reference(waiter_ref) and is_pid(holder) and
             not is_map_key(state.waiting, waiter_ref) do
    {:reply, {:ok, self()}, acquire_token(acquisition, state)}
  end

  # A call that the governor does not know: the governor ignores it, and the
  # caller gets no answer.
  def handle_call(_request, _from, state), do: with_lifetime({:noreply, state})

  @doc false
  def handle_cast(message, state), do: message |> do_cast(state) |> with_lifetime()

  @doc false
  def handle_info(message, state), do: message |> do_info(state) |> with_lifetime()

  # ---------------------------------------------------------------------------
  # The life of the process of a governor of `new/1`
  #
  # With no token in use and no acquisition that waits, the state of the
  # governor is its capacity, which each copy has. Thus the process stops
  # then, and the next acquisition starts a new process with the same
  # state. The caller of an acquisition waits for the answer of the process:
  # a process that stopped before it handled the acquisition gives no
  # answer, and the caller starts a new one. See `tla/GovernorLife.tla`.
  # ---------------------------------------------------------------------------

  defp with_lifetime({:noreply, %{lazy: true, in_use: 0, waiting: waiting} = state})
       when map_size(waiting) == 0,
       do: {:stop, :normal, state}

  defp with_lifetime(result), do: result

  defp do_cast({:abort_waiter, waiter_ref}, state) do
    case Map.pop(state.waiting, waiter_ref) do
      # The waiter has its token, or it stopped.
      {nil, _waiting} ->
        {:noreply, state}

      {waiter, waiting} ->
        Process.demonitor(waiter.monitor_ref, [:flush])
        send(waiter.pid, {:governor_rejected, waiter_ref, abort_reason()})

        {:noreply,
         state
         |> Map.put(:waiting, waiting)
         |> update_in([:waiter_monitors], &Map.delete(&1, waiter.monitor_ref))
         |> drop_waiter()}
    end
  end

  defp do_cast({:release, token_ref}, state) do
    case Map.pop(state.active_tokens, token_ref) do
      # The token went back already: its holder released it two times, or
      # its holder stopped.
      {nil, _active_tokens} ->
        {:noreply, state}

      {holder_monitor, active_tokens} ->
        Process.demonitor(holder_monitor, [:flush])

        state =
          state
          |> Map.put(:active_tokens, active_tokens)
          |> update_in([:holder_monitors], &Map.delete(&1, holder_monitor))
          |> Map.put(:in_use, max(state.in_use - 1, 0))
          |> grant_next_waiters()

        {:noreply, state}
    end
  end

  # A cast that the governor does not know.
  defp do_cast(_message, state), do: {:noreply, state}

  defp acquire_token({waiter_pid, waiter_ref, holder}, state) do
    monitor_ref = Process.monitor(waiter_pid)

    waiter = %{
      waiter_ref: waiter_ref,
      pid: waiter_pid,
      holder: holder,
      monitor_ref: monitor_ref
    }

    state = put_in(state.waiting[waiter_ref], waiter)
    state = put_in(state.waiter_monitors[monitor_ref], waiter_ref)

    maybe_grant_or_queue(waiter, state)
  end

  defp do_info({:DOWN, monitor_ref, :process, _pid, _reason}, state) do
    case Map.pop(state.waiter_monitors, monitor_ref) do
      {nil, _waiter_monitors} ->
        holder_down(monitor_ref, state)

      {waiter_ref, waiter_monitors} ->
        state =
          state
          |> Map.put(:waiter_monitors, waiter_monitors)
          |> update_in([:waiting], &Map.delete(&1, waiter_ref))
          |> drop_waiter()

        {:noreply, state}
    end
  end

  defp do_info(_message, state), do: {:noreply, state}

  # The process that holds the token stopped. The governor takes the token
  # back, and gives it to the next waiter.
  defp holder_down(monitor_ref, state) do
    case Map.pop(state.holder_monitors, monitor_ref) do
      {nil, _holder_monitors} ->
        {:noreply, state}

      {token_ref, holder_monitors} ->
        state =
          state
          |> Map.put(:holder_monitors, holder_monitors)
          |> update_in([:active_tokens], &Map.delete(&1, token_ref))
          |> Map.put(:in_use, max(state.in_use - 1, 0))
          |> grant_next_waiters()

        {:noreply, state}
    end
  end

  # Gives the acquisition to the process of the governor. Returns
  # `{:ok, pid}` with that process, or `:gone` when a governor of
  # `start_link/1` has no process.
  defp request(%__MODULE__{ref: nil, pid: server}, acquisition), do: call(server, acquisition)

  defp request(%__MODULE__{ref: ref} = governor, acquisition) when node(ref) == node() do
    init = {:lazy, governor.capacity, acquisition}

    with nil <- LazyStream.whereis({__MODULE__, ref}),
         {:ok, pid} <- LazyStream.start_server(__MODULE__, init, {__MODULE__, ref}) do
      {:ok, pid}
    else
      {:error, {:already_started, pid}} -> request_again(governor, pid, acquisition)
      pid -> request_again(governor, pid, acquisition)
    end
  end

  defp request(%__MODULE__{ref: ref} = governor, acquisition) do
    :erpc.call(node(ref), __MODULE__, :__request__, [governor, acquisition])
  catch
    :error, {:erpc, _reason} -> :gone
  end

  @doc false
  # The acquisition of a process on a different node.
  def __request__(governor, acquisition), do: request(governor, acquisition)

  # The process of the governor stopped before it got the acquisition: it
  # had no use.
  defp request_again(governor, pid, acquisition) do
    with :gone <- call(pid, acquisition), do: request(governor, acquisition)
  end

  defp call(server, acquisition) do
    GenServer.call(server, {:acquire, acquisition}, :infinity)
  catch
    :exit, _reason -> :gone
  end

  # The wait ends also when the governor stops, and when the process of the
  # promise stops: it stops with the owner. The governor then removes the
  # waiter, or takes the token back from the holder. A governor that puts
  # the acquisition in its queue gives its process to the waiter: thus the
  # waiter monitors the process that has the acquisition, also when a
  # supervisor starts a new governor with the same name now.
  defp wait_for_token(waiter_ref, promise),
    do: wait_for_token(waiter_ref, Process.monitor(promise), nil)

  defp wait_for_token(waiter_ref, promise_monitor, governor_monitor) do
    receive do
      {:governor_granted, ^waiter_ref, token_ref} ->
        {:granted, token_ref}

      {:governor_rejected, ^waiter_ref, reason} ->
        {:rejected, reason}

      {:governor_queued, ^waiter_ref, pid} ->
        wait_for_token(waiter_ref, promise_monitor, Process.monitor(pid))

      {:DOWN, ^governor_monitor, :process, _pid, _reason} ->
        {:rejected, not_available()}

      {:DOWN, ^promise_monitor, :process, _pid, _reason} ->
        :released
    end
  end

  defp not_available,
    do: Web.TypeError.exception("The governor is not available. Its process stopped.")

  defp abort_reason, do: Web.DOMException.abort_error()

  defp maybe_grant_or_queue(waiter, state) do
    if state.in_use < state.capacity do
      grant_waiter(waiter, state)
    else
      send(waiter.pid, {:governor_queued, waiter.waiter_ref, self()})
      update_in(state.queue, &:queue.in(waiter.waiter_ref, &1))
    end
  end

  defp grant_next_waiters(state) do
    if state.in_use >= state.capacity do
      state
    else
      case pop_next_waiter(state) do
        {:empty, next_state} ->
          next_state

        {:waiter, waiter, next_state} ->
          waiter |> grant_waiter(next_state) |> grant_next_waiters()
      end
    end
  end

  defp pop_next_waiter(state) do
    case :queue.out(state.queue) do
      {:empty, _queue} ->
        {:empty, state}

      {{:value, waiter_ref}, queue} ->
        case Map.pop(state.waiting, waiter_ref) do
          # A waiter that went away: see `drop_waiter/1`.
          {nil, _waiting} ->
            pop_next_waiter(%{state | queue: queue, stale: state.stale - 1})

          {waiter, waiting} ->
            {:waiter, waiter, compact(%{state | queue: queue, waiting: waiting})}
        end
    end
  end

  defp grant_waiter(waiter, state) do
    Process.demonitor(waiter.monitor_ref, [:flush])
    token_ref = make_ref()

    # If the holder stopped already, its DOWN message comes immediately.
    holder_monitor = Process.monitor(waiter.holder)
    send(waiter.pid, {:governor_granted, waiter.waiter_ref, {self(), token_ref}})

    state
    |> update_in([:waiting], &Map.delete(&1, waiter.waiter_ref))
    |> update_in([:waiter_monitors], &Map.delete(&1, waiter.monitor_ref))
    |> put_in([:active_tokens, token_ref], holder_monitor)
    |> put_in([:holder_monitors, holder_monitor], token_ref)
    |> Map.put(:in_use, state.in_use + 1)
  end

  # An abort and the stop of a waiter remove it from `waiting` only: its
  # reference stays in the queue, and `pop_next_waiter/1` skips it. Thus a
  # removal costs constant time. When the queue has more such references
  # than waiters, one pass removes them: its cost is less than two times the
  # removals before it. Thus the queue has at most two times the waiters.
  defp drop_waiter(state), do: compact(%{state | stale: state.stale + 1})

  defp compact(%{stale: stale, waiting: waiting} = state) when stale > map_size(waiting) do
    %{state | queue: :queue.filter(&is_map_key(waiting, &1), state.queue), stale: 0}
  end

  defp compact(state), do: state
end
