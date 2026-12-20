defmodule Web.Internal.EventTarget.Store do
  @moduledoc false

  # The process that keeps the event listener list of an event target (see
  # `Web.Internal.EventTarget.Listeners`). It answers each request at once:
  # it never runs the code of a user. The process that dispatches an event
  # runs the listeners: see `Web.Internal.EventTarget.Dispatch`.
  #
  # The store has one of two lifetimes:
  #
  #   * `:linger`, for a target of `Web.EventTarget.new/0`. The process
  #     monitors its owner, the process that made the target, and the
  #     owners of the listeners: a listener goes away when each process
  #     that added it stopped. When the owner stopped and no listener is
  #     left, the target has no use. The process then waits for the linger
  #     time, because a different process can have the target from a
  #     message, and it stops when no request came in that time.
  #   * `:with_owner`, for a message port and a broadcast channel. The
  #     owner is the listener process of the port or the channel. The
  #     store stops when its owner stops: after the close or the transfer
  #     of the port, when the event that the listener process does now is
  #     complete. A listener stays until a process removes it, or until its
  #     signal aborts: the store adds the abort algorithm of the listener
  #     itself, thus the algorithm stays also when the process that added
  #     the listener stops.
  #
  # The store changes its state only for a request of a client, or for the
  # stop of a process that it monitors: a message `:DOWN` with a different
  # reference changes nothing. The store ignores each message that it does
  # not know.
  #
  # A process that fires its events itself, and runs their listeners, keeps
  # its listeners in its process dictionary with the lifetime
  # `:with_owner`: a `Web.EventSource`. It is the store of its target: see
  # `start_local/0`. A request from that process does not go through a
  # message, thus a listener can add a listener, or read a handler, during
  # a dispatch of the process.
  #
  # The specification is `tla/EventTarget.tla`.

  use GenServer

  alias Web.Internal.EventTarget.Listeners

  @handoff_linger 5_000

  # The listeners of a process that is the store of its own target.
  @local {__MODULE__, :local}

  @spec start(pid(), :linger | :with_owner) :: pid()
  def start(owner, mode \\ :linger) when mode in [:linger, :with_owner] do
    {:ok, pid} = GenServer.start(__MODULE__, {owner, mode})
    pid
  end

  @doc """
  Does a request of `Web.Internal.EventTarget.Listeners.handle/3`. Returns
  `default` when the process stopped. A request to the calling process
  goes to its local listeners: see `start_local/0`.
  """
  @spec request(pid(), term(), term()) :: term()
  def request(pid, request, default) when pid == self(), do: local(request, self(), default)

  def request(pid, request, default) do
    GenServer.call(pid, {:listeners, request}, :infinity)
  catch
    :exit, _reason -> default
  end

  @doc """
  Makes the calling process the store of its own target, with the lifetime
  `:with_owner`: the listeners stay in its process dictionary. The process
  gives each request `{:listeners, request}` of a call to `local/3`.
  """
  @spec start_local() :: :ok
  def start_local do
    _previous = Process.put(@local, Listeners.new())
    :ok
  end

  @doc """
  Does a request of `client` on the local listeners of the calling
  process. Returns `default` when the process is not a store.
  """
  @spec local(term(), pid(), term()) :: term()
  def local(request, client, default) do
    case Process.get(@local) do
      nil ->
        default

      listeners ->
        {reply, listeners} = Listeners.handle(listeners, request, client)
        {reply, listeners} = watch_signal(request, reply, listeners)
        # The process monitors no owner: see the lifetime `:with_owner`.
        {_owners, listeners} = Listeners.take_touched(listeners)
        _previous = Process.put(@local, listeners)
        reply
    end
  end

  @doc false
  # The abort steps of a listener with a signal: "remove an event listener".
  @spec remove_listener(pid(), non_neg_integer()) :: :ok
  def remove_listener(pid, id) do
    _ok = request(pid, {:remove_id, id}, :ok)
    :ok
  end

  @impl true
  def init({owner, mode}) do
    {:ok,
     %{
       mode: mode,
       listeners: Listeners.new(),
       monitors: %{},
       owner_ref: Process.monitor(owner),
       owner_down?: false,
       idle_at: nil
     }}
  end

  @impl true
  def handle_call({:listeners, request}, {client, _tag}, %{mode: :with_owner} = state) do
    {reply, listeners} = Listeners.handle(state.listeners, request, client)
    {reply, listeners} = watch_signal(request, reply, listeners)
    {_owners, listeners} = Listeners.take_touched(listeners)
    {:reply, reply, %{state | listeners: listeners}}
  end

  def handle_call({:listeners, request}, {client, _tag}, state) do
    {reply, listeners} = Listeners.handle(state.listeners, request, client)
    {listeners, monitors} = Listeners.monitor_owners(listeners, state.monitors)
    reply(reply, %{state | listeners: listeners, monitors: monitors})
  end

  def handle_call(_request, _from, state), do: reply({:error, :unknown_request}, state)

  @impl true
  def handle_cast(_request, state), do: noreply(state)

  @impl true
  def handle_info({:DOWN, ref, :process, _owner, _reason}, %{owner_ref: ref, mode: :with_owner}) do
    {:stop, :normal, nil}
  end

  def handle_info({:DOWN, ref, :process, _owner, _reason}, %{owner_ref: ref} = state) do
    noreply(%{state | owner_down?: true})
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{monitors: monitors} = state)
      when :erlang.map_get(pid, monitors) == ref do
    {_owners, listeners} = Listeners.take_touched(Listeners.remove_owner(state.listeners, pid))
    noreply(%{state | listeners: listeners, monitors: Map.delete(monitors, pid)})
  end

  # The linger time is complete, and no request came in that time. A
  # message `:timeout` from a different process before that time changes
  # nothing.
  def handle_info(:timeout, state) do
    if unused?(state) and idle?(state), do: {:stop, :normal, state}, else: noreply(state)
  end

  def handle_info(_message, state), do: noreply(state)

  # The steps "add an event listener", step 6, in the store: the abort of
  # the signal removes the listener. A signal that aborted after the check
  # of the caller removes the listener now. The caller adds no algorithm.
  defp watch_signal({:add, _type, _callback, %{signal: %Web.AbortSignal{} = signal}}, reply, list) do
    case reply do
      {:added, id} ->
        algorithm = {__MODULE__, :remove_listener, [self(), id]}

        case Web.AbortSignal.__add_algorithm__(signal, algorithm) do
          :ok -> {:added, list}
          :aborted -> {:added, Listeners.remove_id(list, id)}
        end

      :exists ->
        {:exists, list}
    end
  end

  defp watch_signal(_request, reply, list), do: {reply, list}

  # A store with no use keeps the time of its last message.
  defp reply(reply, state) do
    if unused?(state),
      do: {:reply, reply, idle(state), linger()},
      else: {:reply, reply, state}
  end

  defp noreply(state) do
    if unused?(state), do: {:noreply, idle(state), linger()}, else: {:noreply, state}
  end

  defp idle(state), do: %{state | idle_at: System.monotonic_time()}

  # A store with no use got the stop of its owner in a message: thus it has
  # the time of a message.
  defp idle?(%{idle_at: idle_at}),
    do:
      System.monotonic_time() - idle_at >=
        System.convert_time_unit(linger(), :millisecond, :native)

  defp unused?(state), do: state.owner_down? and Listeners.empty?(state.listeners)

  defp linger do
    case Web.Promise.default_linger() do
      linger when is_integer(linger) -> linger
      _infinity -> @handoff_linger
    end
  end
end
