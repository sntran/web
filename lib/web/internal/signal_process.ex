defmodule Web.Internal.SignalProcess do
  @moduledoc false

  # The process of a `Web.AbortSignal`.
  #
  # The struct of a signal is a value, and has the state of the signal, or
  # its place: see `Web.AbortSignal`. Thus a read needs no process. A signal
  # has a process only while something waits for its abort: a listener, an
  # event handler, an abort algorithm, a subscriber, a signal of `any/1`
  # that depends on it, or an operation that adds one of these.
  #
  # ## The life
  #
  # The process registers itself in the registry of `LazyStream` with the
  # key `{Web.AbortSignal, ref}`. All the copies of the signal thus use one
  # process. A copy:
  #
  #   1. looks in the registry. With no live process, it starts one. The new
  #      process registers the key before its start continues: thus one start
  #      wins, and each other start gets the process of the winner;
  #   2. keeps the process for the operation. The start of a process
  #      includes this keep. A process that stopped before the keep did not
  #      get the operation: the copy looks again;
  #   3. does the operation, and then releases the process.
  #
  # The start reads the state of the signal after the registration, and
  # stops at once for a signal that aborted: the operation has no effect.
  # The process has no owner and no link. It stops when it has no use, and
  # after its abort. A process with no use has the state of a new process:
  # thus the next operation starts a new one, with the same effect. A copy
  # on a different node does the steps on the node of the signal. See
  # `tla/LazySignal.tla`.
  #
  # ## The abort
  #
  # The process learns the abort from:
  #
  #   * the store `Web.Internal.AbortStore`, for a signal of a controller;
  #   * the server of the timeouts `Web.Internal.AbortTimeouts`, for a
  #     signal of `timeout/1`;
  #   * the process of a source, for a signal of `any/1` or of a request.
  #
  # The process that aborts the signal, the aborter, runs the steps of the
  # abort: see `run_abort/1`. The process marks itself at the first of these
  # messages: it tells its subscribers, marks the signals that depend on it,
  # and gives its algorithms to the aborter. It stops when the aborter ran
  # the listeners, or stopped. See `tla/AbortSignal.tla` and
  # `tla/AbortSteps.tla`.
  #
  # ## The messages
  #
  # Only the right process can change the state. Each message that changes
  # it has a reference that only that process knows, comes from a monitor of
  # this process, or tells something that this process examines:
  #
  #   * an abort: this process reads the state of its signal, which only the
  #     controller or the clock changes. The abort of a source has the key
  #     that this process gave to its sources;
  #   * `{:abort_done, ref}` has the monitor of the aborter;
  #   * an unsubscribe, a release, and the remove of an abort algorithm have
  #     the token of their subscribe, keep, and add.
  #
  # The process ignores each other message. The node has no trust boundary
  # between its processes: these rules make the signal robust against a
  # wrong message, not against a process that wants to do harm.

  use GenServer

  alias Web.AbortSignal
  alias Web.Internal.AbortTimeouts
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Listeners
  alias Web.Internal.LazyStream

  @typedoc "The process of the signal and the token of an abort algorithm."
  @type algorithm_handle :: {pid(), reference()}

  # ---------------------------------------------------------------------------
  # The copies of the signal
  # ---------------------------------------------------------------------------

  @doc "The live process of the signal with the reference `ref`, or `nil`."
  @spec whereis(reference()) :: pid() | nil
  def whereis(ref) when node(ref) == node(), do: LazyStream.whereis({AbortSignal, ref})

  def whereis(ref) do
    :erpc.call(node(ref), __MODULE__, :whereis, [ref])
  catch
    :error, {:erpc, _reason} -> nil
  end

  @doc """
  Runs `fun` with the process of the signal, and starts the process if
  necessary. The process stays while `fun` runs. Returns `default` when the
  signal aborted before the process got the operation.
  """
  @spec with_process(AbortSignal.t(), term(), (pid() -> term())) :: term()
  def with_process(signal, default, fun) do
    case keep(signal, self()) do
      {:ok, pid, token} ->
        try do
          fun.(pid)
        after
          release(pid, token)
        end

      :aborted ->
        default
    end
  end

  @doc """
  The steps 1 and 2 of "The life", for the process `keeper`. The process of
  the signal stays until `release/2` with the token, or until the stop of
  the keeper. Returns `:aborted` for a signal that aborted.
  """
  @spec keep(AbortSignal.t(), pid()) :: {:ok, pid(), reference()} | :aborted
  def keep(%AbortSignal{ref: ref} = signal, keeper) when node(ref) == node() do
    token = make_ref()

    case whereis(ref) || start(signal, keeper, token) do
      {:started, pid} ->
        {:ok, pid, token}

      :aborted ->
        :aborted

      pid ->
        case call(pid, {:keep, keeper, token}) do
          :ok -> {:ok, pid, token}
          :gone -> keep(signal, keeper)
        end
    end
  end

  # With no node of the signal, no process can keep its state.
  def keep(%AbortSignal{ref: ref} = signal, keeper) do
    :erpc.call(node(ref), __MODULE__, :keep, [signal, keeper])
  catch
    :error, {:erpc, _reason} -> :aborted
  end

  @doc "Ends a keep of `keep/2`."
  @spec release(pid(), reference()) :: :ok
  def release(pid, token), do: GenServer.cast(pid, {:release, token})

  # A different process can take the key between the look and the start.
  defp start(%AbortSignal{ref: ref} = signal, keeper, token) do
    case LazyStream.start_server(__MODULE__, {signal, keeper, token}, {AbortSignal, ref}) do
      {:ok, pid} -> {:started, pid}
      {:error, {:already_started, pid}} -> pid
      {:error, {:shutdown, {:aborted, _reason}}} -> :aborted
    end
  end

  @doc """
  The steps "add an algorithm": see `Web.AbortSignal.__add_algorithm__/4`.
  """
  @spec add_algorithm(AbortSignal.t(), {module(), atom(), list()}, pid(), reference()) ::
          {:ok, algorithm_handle()} | :aborted
  def add_algorithm(signal, algorithm, owner, token) do
    with_process(signal, :aborted, fn pid ->
      case call(pid, {:add_algorithm, algorithm, owner, token}) do
        :ok -> {:ok, {pid, token}}
        # A signal that aborted, or a token that the signal has already.
        _aborted_or_denied -> :aborted
      end
    end)
  end

  @doc "See `Web.AbortSignal.__remove_algorithm__/1`."
  @spec remove_algorithm(algorithm_handle()) :: :ok
  def remove_algorithm({pid, token}) when is_pid(pid) and is_reference(token),
    do: GenServer.cast(pid, {:remove_algorithm, token})

  @doc """
  Subscribes the calling process to the abort. The signal gives a token: the
  unsubscribe must have it.
  """
  @spec subscribe(AbortSignal.t()) :: {:ok, map()} | {:error, :aborted}
  def subscribe(%AbortSignal{ref: ref} = signal) do
    with_process(signal, {:error, :aborted}, fn pid ->
      case call(pid, :subscribe) do
        {:ok, token} -> {:ok, subscription(pid, ref, token)}
        _aborted_or_gone -> {:error, :aborted}
      end
    end)
  end

  @doc """
  The subscription of the calling process to the signal `ref`, with a monitor
  of its process.
  """
  @spec subscription(pid(), reference(), reference() | nil) :: map()
  def subscription(pid, ref, token) do
    %{type: :abort_signal, pid: pid, ref: ref, monitor_ref: Process.monitor(pid), token: token}
  end

  @doc "Ends a subscription of the calling process that has its token."
  @spec unsubscribe(map()) :: :ok
  def unsubscribe(%{type: :abort_signal, pid: pid, monitor_ref: monitor_ref, token: token}) do
    Process.demonitor(monitor_ref, [:flush])
    GenServer.cast(pid, {:unsubscribe, self(), token})
  end

  @doc """
  The steps "run the abort steps", in the calling process: the algorithms and
  the listeners of the signal, then these of each signal that depends on it.
  The state of the signal is "aborted" before this call.
  """
  @spec run_abort(pid()) :: :ok
  def run_abort(pid) do
    case call(pid, {:abort_steps, self()}) do
      {:ok, steps} -> run_steps(steps)
      # A process that stopped, or a signal whose steps have an aborter.
      _none -> :ok
    end
  end

  # Each process stops after the steps: the message `:abort_done` has the
  # reference that the process gave with its algorithms.
  defp run_steps(steps) do
    Enum.each(steps, fn {signal, pid, algorithms, _done} ->
      Enum.each(algorithms, fn {module, function, args} -> apply(module, function, args) end)
      event = Web.Event.__create__("abort")
      _result = Dispatch.dispatch(signal, event, pid, trusted: true)
    end)
  after
    Enum.each(steps, fn {_signal, pid, _algorithms, done} ->
      GenServer.cast(pid, {:abort_done, done})
    end)
  end

  # A process that stopped has no answer.
  defp call(pid, request) do
    GenServer.call(pid, request, :infinity)
  catch
    :exit, _reason -> :gone
  end

  # ---------------------------------------------------------------------------
  # The start
  # ---------------------------------------------------------------------------

  @impl true
  def init({%AbortSignal{} = signal, keeper, token}) do
    state = %{
      signal: signal,
      # The sources of the signal get this key.
      key: make_ref(),
      # The processes that keep this process for an operation: the token of
      # each keep, and its monitor.
      keepers: %{token => monitor_keeper(keeper, token)},
      # Each subscriber, with its monitor and the count of its
      # subscriptions.
      subscribers: %{},
      # The listeners of the event `abort`, and the abort algorithms of
      # other operations. Each one belongs to a process: `monitors` has a
      # monitor for each of these processes. The algorithms are in a tree,
      # in the sequence of their numbers. `algorithm_tokens` maps the token
      # of each algorithm to its number and its owner, and
      # `algorithm_owners` has the tokens of each owner.
      listeners: Listeners.new(),
      algorithms: :gb_trees.empty(),
      algorithm_tokens: %{},
      algorithm_owners: %{},
      next_algorithm: 0,
      monitors: %{},
      # The signals that depend on this signal, in a tree, in the sequence
      # in which they were made: the key of each one is its sequence and its
      # pid. `dependent_keys` has the key and the monitor of each pid.
      dependents: :gb_trees.empty(),
      dependent_keys: %{},
      # `{:aborted, reason}` after the abort, and the monitor of the aborter:
      # it is also the reference of the message `:abort_done`. `steps` are
      # the steps of the abort until the aborter gets them.
      aborted: nil,
      aborter_ref: nil,
      steps: nil
    }

    case watch(signal, state.key) do
      nil -> {:ok, state}
      {:aborted, reason} -> {:stop, {:shutdown, {:aborted, reason}}}
    end
  end

  defp monitor_keeper(keeper, token), do: Process.monitor(keeper, tag: {:keeper_down, token})

  # The source of the abort. The result is `nil`, or `{:aborted, reason}` for
  # a signal that aborted.
  #
  # A signal of `any/1` or of a request adds itself to its sources in the
  # sequence of their references. A source that aborts waits for the answer
  # of each signal that depends on it, also of a process that did not end
  # its start. With the same sequence for each process, a process waits only
  # for a source after each source that waits for it: thus no two processes
  # wait for each other. See the bug "unsorted_adds" of `tla/LazyAny.tla`.
  defp watch(%AbortSignal{kind: {:any, sequence, sources}}, key) do
    sources
    |> Enum.sort_by(& &1.ref)
    |> Enum.find_value(fn source ->
      with_process(source, :gone, &call(&1, {:add_dependent, self(), key, sequence}))
      |> case do
        :ok -> nil
        {:aborted, reason} -> {:aborted, reason}
        :gone -> {:aborted, AbortSignal.__end_reason__(source)}
      end
    end)
  end

  defp watch(%AbortSignal{kind: {:timeout, _end_time, _number, _maker}} = signal, _key) do
    with nil <- AbortSignal.__read__(signal) do
      :ok = AbortTimeouts.add(signal)
      nil
    end
  end

  defp watch(%AbortSignal{kind: :flag} = signal, _key), do: AbortSignal.__read__(signal)

  # ---------------------------------------------------------------------------
  # The requests
  # ---------------------------------------------------------------------------

  @impl true
  def handle_call({:keep, keeper, token}, _from, state)
      when is_pid(keeper) and is_reference(token) do
    keepers = Map.put(state.keepers, token, monitor_keeper(keeper, token))
    {:reply, :ok, %{state | keepers: keepers}}
  end

  def handle_call(:subscribe, _from, %{aborted: {:aborted, _reason}} = state),
    do: {:reply, {:error, :aborted}, state}

  # A process can subscribe more than one time. The count shows how many
  # subscriptions it has. The monitor is the token of the subscriptions.
  def handle_call(:subscribe, {subscriber, _tag}, %{subscribers: subscribers} = state) do
    {monitor_ref, _count} =
      entry =
      case subscribers do
        %{^subscriber => {monitor_ref, count}} -> {monitor_ref, count + 1}
        _ -> {Process.monitor(subscriber), 1}
      end

    {:reply, {:ok, monitor_ref}, %{state | subscribers: Map.put(subscribers, subscriber, entry)}}
  end

  # The aborter asks for the steps of the abort. Its request can come before
  # the message of the store. The steps have one aborter.
  def handle_call({:abort_steps, aborter}, _from, state) when is_pid(aborter) do
    case see_abort(state, aborter) do
      %{steps: nil} = state -> {:reply, :already, state}
      %{steps: steps} = state -> {:reply, {:ok, steps}, %{state | steps: nil}}
    end
  end

  # The abort of a source. A signal with more sources has the reason of the
  # source that aborted first: see `Web.AbortSignal.__abort_reason__/2`.
  def handle_call(
        {:abort_dependent, key, reason, aborter},
        _from,
        %{key: key, aborted: nil} = state
      ) do
    state = mark(state, AbortSignal.__abort_reason__(state.signal, reason), aborter)
    {:reply, {:ok, state.steps}, %{state | steps: nil}}
  end

  def handle_call({:abort_dependent, key, _reason, _aborter}, _from, %{key: key} = state),
    do: {:reply, :already, state}

  # The listeners: see `Web.Internal.EventTarget.Listeners`.
  def handle_call({:listeners, request}, {client, _tag}, state) do
    {reply, listeners} = Listeners.handle(state.listeners, request, client)
    reply(reply, monitor_owners(%{state | listeners: listeners}, []))
  end

  def handle_call(
        {:add_algorithm, _algorithm, _owner, _token},
        _from,
        %{aborted: {_, _}} = state
      ),
      do: {:reply, :aborted, state}

  # The algorithm belongs to `owner`, and only its token removes it. A token
  # that the signal has already is refused.
  def handle_call(
        {:add_algorithm, {module, function, args} = algorithm, owner, token},
        _from,
        state
      )
      when is_atom(module) and is_atom(function) and is_list(args) and is_pid(owner) and
             is_reference(token) and not is_map_key(state.algorithm_tokens, token) do
    number = state.next_algorithm

    state = %{
      state
      | algorithms: :gb_trees.insert(number, algorithm, state.algorithms),
        algorithm_tokens: Map.put(state.algorithm_tokens, token, {number, owner}),
        algorithm_owners:
          Map.update(state.algorithm_owners, owner, MapSet.new([token]), &MapSet.put(&1, token)),
        next_algorithm: number + 1
    }

    {:reply, :ok, monitor_owners(state, [owner])}
  end

  def handle_call(
        {:add_dependent, _pid, _key, _sequence},
        _from,
        %{aborted: {:aborted, _reason} = aborted} = state
      ),
      do: {:reply, aborted, state}

  # A process adds itself one time, in its start. The tree keeps the
  # sequence in which the signals were made, as the Standard specifies.
  def handle_call({:add_dependent, pid, key, sequence}, _from, state)
      when is_pid(pid) and is_reference(key) and not is_map_key(state.dependent_keys, pid) do
    tree_key = {sequence, pid}

    {:reply, :ok,
     %{
       state
       | dependents: :gb_trees.insert(tree_key, {pid, key}, state.dependents),
         dependent_keys: Map.put(state.dependent_keys, pid, {tree_key, Process.monitor(pid)})
     }}
  end

  # A request with a wrong key, or a request that the signal does not know,
  # changes nothing.
  def handle_call(_request, _from, state), do: {:reply, :denied, state}

  @impl true
  def handle_cast({:release, token}, state) when is_map_key(state.keepers, token) do
    {monitor_ref, keepers} = Map.pop!(state.keepers, token)
    Process.demonitor(monitor_ref, [:flush])
    noreply(%{state | keepers: keepers})
  end

  def handle_cast({:unsubscribe, subscriber, token}, %{subscribers: subscribers} = state) do
    subscribers =
      case subscribers do
        %{^subscriber => {^token, 1}} ->
          Process.demonitor(token, [:flush])
          Map.delete(subscribers, subscriber)

        %{^subscriber => {^token, count}} ->
          Map.put(subscribers, subscriber, {token, count - 1})

        _ ->
          subscribers
      end

    noreply(%{state | subscribers: subscribers})
  end

  # The listener of an abort algorithm left its target, or the operation of
  # the algorithm ended. The owner keeps its monitor only for its other
  # algorithms and listeners. A token that the signal does not have changes
  # nothing.
  def handle_cast({:remove_algorithm, token}, state)
      when is_map_key(state.algorithm_tokens, token) do
    {{number, owner}, tokens} = Map.pop!(state.algorithm_tokens, token)
    owned = MapSet.delete(Map.fetch!(state.algorithm_owners, owner), token)

    owners =
      if MapSet.size(owned) == 0,
        do: Map.delete(state.algorithm_owners, owner),
        else: Map.put(state.algorithm_owners, owner, owned)

    state = %{
      state
      | algorithms: :gb_trees.delete(number, state.algorithms),
        algorithm_tokens: tokens,
        algorithm_owners: owners
    }

    noreply(monitor_owners(state, [owner]))
  end

  # The aborter ran the listeners.
  def handle_cast({:abort_done, ref}, %{aborter_ref: ref} = state) when is_reference(ref),
    do: stop_aborted(state)

  def handle_cast(_request, state), do: {:noreply, state}

  @impl true
  def handle_info({:signal_aborted, aborter}, state) when is_pid(aborter),
    do: {:noreply, see_abort(state, aborter)}

  def handle_info({{:keeper_down, token}, _ref, :process, _pid, _reason}, state)
      when is_map_key(state.keepers, token),
      do: noreply(%{state | keepers: Map.delete(state.keepers, token)})

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    cond do
      ref == state.aborter_ref ->
        stop_aborted(state)

      match?(%{^pid => {^ref, _count}}, state.subscribers) ->
        noreply(%{state | subscribers: Map.delete(state.subscribers, pid)})

      match?(%{^pid => ^ref}, state.monitors) ->
        noreply(remove_owner(state, pid))

      match?(%{^pid => {_tree_key, ^ref}}, state.dependent_keys) ->
        {{tree_key, _ref}, dependent_keys} = Map.pop!(state.dependent_keys, pid)

        noreply(%{
          state
          | dependents: :gb_trees.delete(tree_key, state.dependents),
            dependent_keys: dependent_keys
        })

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ---------------------------------------------------------------------------
  # The abort
  # ---------------------------------------------------------------------------

  # The first message of an abort marks the signal. The state of the signal
  # tells if the message is true.
  defp see_abort(%{aborted: nil} = state, aborter) do
    case AbortSignal.__read__(state.signal) do
      {:aborted, reason} -> mark(state, reason, aborter)
      nil -> state
    end
  end

  defp see_abort(state, _aborter), do: state

  # The steps "signal abort", steps 2 to 4: the subscribers get the abort
  # now, and the signals that depend on this signal are aborted. The
  # algorithms go to the aborter, which runs them.
  defp mark(state, reason, aborter) do
    Enum.each(Map.keys(state.subscribers), fn subscriber ->
      send(subscriber, {:abort, state.signal.ref, reason})
    end)

    aborter_ref = Process.monitor(aborter)
    steps = {state.signal, self(), :gb_trees.values(state.algorithms), aborter_ref}
    clients = Map.keys(state.algorithm_owners)

    dependents =
      state.dependents
      |> :gb_trees.values()
      |> Enum.flat_map(fn {pid, key} -> mark_dependent(pid, key, reason, aborter) end)

    state = %{
      state
      | aborted: {:aborted, reason},
        aborter_ref: aborter_ref,
        steps: [steps | dependents],
        algorithms: :gb_trees.empty(),
        algorithm_tokens: %{},
        algorithm_owners: %{}
    }

    monitor_owners(state, clients)
  end

  defp mark_dependent(pid, key, reason, aborter) do
    case call(pid, {:abort_dependent, key, reason, aborter}) do
      {:ok, steps} -> steps
      _already_or_gone -> []
    end
  end

  defp stop_aborted(state), do: {:stop, {:shutdown, state.aborted}, state}

  # ---------------------------------------------------------------------------
  # The use
  # ---------------------------------------------------------------------------

  # The process monitors each process that owns a listener or an abort
  # algorithm. Only the processes whose listeners changed, and `clients`,
  # can have a different state now.
  defp monitor_owners(state, clients) do
    {touched, listeners} = Listeners.take_touched(state.listeners)

    monitors =
      Enum.reduce(touched ++ clients, state.monitors, fn pid, monitors ->
        owner? =
          Listeners.owner?(listeners, pid) or Map.has_key?(state.algorithm_owners, pid)

        Listeners.monitor_owner(monitors, pid, owner?)
      end)

    %{state | listeners: listeners, monitors: monitors}
  end

  defp remove_owner(state, pid) do
    {tokens, algorithm_owners} = Map.pop(state.algorithm_owners, pid, MapSet.new())
    {numbers, algorithm_tokens} = Map.split(state.algorithm_tokens, MapSet.to_list(tokens))
    {_owners, listeners} = Listeners.take_touched(Listeners.remove_owner(state.listeners, pid))

    %{
      state
      | listeners: listeners,
        algorithms:
          Enum.reduce(numbers, state.algorithms, fn {_token, {number, _owner}}, tree ->
            :gb_trees.delete(number, tree)
          end),
        algorithm_tokens: algorithm_tokens,
        algorithm_owners: algorithm_owners,
        monitors: Map.delete(state.monitors, pid)
    }
  end

  defp reply(reply, state) do
    if unused?(state), do: {:stop, :normal, reply, state}, else: {:reply, reply, state}
  end

  defp noreply(state) do
    if unused?(state), do: {:stop, :normal, state}, else: {:noreply, state}
  end

  defp unused?(state) do
    state.aborted == nil and state.keepers == %{} and state.subscribers == %{} and
      state.monitors == %{} and state.dependent_keys == %{}
  end
end
