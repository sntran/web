defmodule Web.Internal.LockManager do
  @moduledoc false

  # The lock manager of the Web Locks API, and the callback process of each
  # lock. The specification is `tla/WebLocks.tla`.
  #
  # ## The scope
  #
  # In a browser, the locks are for one storage key: all the tabs and the
  # workers of an origin share them. In the library, all the processes of
  # the node share one lock manager. The application starts it: a request
  # then sends one message to a registered name, with no look-up and no
  # race between two first requests. A lock manager that waits costs no
  # work.
  #
  # ## The client
  #
  # A client of the Standard is a global object. In the library, a process
  # is a global object: the client of a request is the owner of the promises
  # of the calling process (`Web.Promise.owner/0`). A callback process acts
  # for the owner of its request, thus a request in a callback has the same
  # client. A global object with an event loop of a host (see
  # `Web.Internal.EventLoop`) is one client: the process of its event loop.
  # The client id is the text of the pid of the client.
  #
  # ## The processes and the messages
  #
  # The lock manager is the lock task queue of the Standard: it does the
  # steps of the locks one after the other. It keeps the lock request queue
  # of each name and the held lock set. It never runs the code of a user,
  # thus it always answers.
  #
  # The process that calls `Web.LockManager.request/3` makes the promise of
  # the request (a process), and sends the request to the lock manager: the
  # requests of one process come to the lock manager in their sequence. A
  # request that waits is data of the lock manager, with no process. At the
  # grant, the lock manager starts the callback process of the request with
  # a monitor (`spawn_monitor/1`), and with the group leader of the
  # requester: the output of the callback goes to the output of the
  # requester, as for a process that the requester starts. A request with
  # no contention costs two messages:
  #
  #   1. `{:request, request}`, from the calling process to the lock
  #      manager. The lock manager grants the lock, and starts the callback
  #      process. The callback process runs the callback, and waits for its
  #      result.
  #   2. `{:release, ref, outcome}`, from the callback process to the lock
  #      manager, with the outcome of the result. The lock manager releases
  #      the lock, grants the next requests, and then settles the promise of
  #      the request. Thus a process that awaits the promise, and then sends
  #      a request, finds the lock released.
  #
  # A request with contention costs the same two messages: it waits in its
  # queue until a release grants it. A request with `if_available` that is
  # not grantable starts its callback process at once, with `nil`. That
  # process settles the promise itself: it has no lock to release.
  #
  # ## The event loop of a host
  #
  # The Standard runs the callback in a task of the event loop of the
  # requester. With an event loop of a host, the callback process queues a
  # task with the protocol of `Web.Internal.EventLoop`, and runs the
  # callback when the event loop runs the task: after the script of the
  # host that runs at the grant. Thus a request with no contention costs
  # five messages. With no event loop, the callback runs at once.
  #
  # ## The signal
  #
  # The lock manager subscribes to the signal of a request: a signal that
  # aborted rejects the promise, and makes no request. The subscription
  # stops at the grant. An abort while the request waits: the lock manager
  # removes the request, and rejects the promise. With no event
  # loop, the callback starts at the grant: an abort after the grant comes
  # after the start of the callback, and has no effect. With an event loop,
  # the callback process subscribes to the signal until its task starts. An
  # abort in that time rejects the promise. The task then releases the lock,
  # and the callback does not run.
  #
  # ## The stops
  #
  #   * The lock manager monitors each callback process. When it stops
  #     before its release, its lock is released. An exit that is not
  #     `:normal` rejects the promise with the exit reason.
  #   * The lock manager monitors each client. When a client stops, its
  #     requests that wait go away, and its callback processes stop. A held
  #     lock is released when its callback process stopped: thus no
  #     callback of a different client runs at the same time. With an event
  #     loop, the client is the event loop: when it stops, the callback
  #     process that waits for its task stops this way.
  #   * A steal removes the held locks of the name, and rejects their
  #     promises. Their callbacks continue, as the Standard specifies, and
  #     their releases have no effect.
  #   * The lock manager stops each monitor and each subscription of a
  #     request that it removes. Thus no message of a removed request comes.
  #
  # ## The cost
  #
  # The lock manager is one process for the node: each lock operation of
  # the node waits for its work. Thus it adds a request to the end of a
  # queue in constant time: the queue of each name is a `:queue`, and a
  # grant puts the request at the start of the list of the held locks of
  # its name. With a list and `++`, each add copied the queue, and many
  # requests of one name cost time that grows as the square of their count.

  use GenServer

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventLoop

  @typedoc """
  A lock request. The fields `callback` to `snapshot` are the data of the
  callback process, and `group_leader` is its group leader. `subscription`
  is the subscription of the lock manager to the signal while the request
  waits. `pid` and `monitor` are the callback process after the grant.
  """
  @type request :: %{
          ref: reference(),
          name: String.t(),
          mode: String.t(),
          if_available: boolean(),
          steal: boolean(),
          signal: Web.AbortSignal.t() | nil,
          subscription: map() | nil,
          callback: fun(),
          owner: pid(),
          group_leader: pid(),
          loop: EventLoop.host() | nil,
          client: pid(),
          snapshot: Snapshot.t(),
          resolve: (term() -> :ok),
          reject: (term() -> :ok),
          pid: pid() | nil,
          monitor: reference() | nil,
          seq: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # The calling process
  # ---------------------------------------------------------------------------

  @doc false
  def start_link(_init), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The steps "request a lock", after the checks of the method: makes the
  promise, and sends the request to the lock manager.
  """
  @spec request(String.t(), String.t(), boolean(), boolean(), Web.AbortSignal.t() | nil, fun()) ::
          Web.Promise.t()
  def request(name, mode, if_available, steal, signal, callback) do
    {promise, resolve, reject} = Web.Promise.__with_resolvers__([])
    owner = Web.Promise.owner()
    host = EventLoop.host()

    send(__MODULE__, {
      :request,
      %{
        ref: make_ref(),
        name: name,
        mode: mode,
        if_available: if_available,
        steal: steal,
        signal: signal,
        subscription: nil,
        callback: callback,
        owner: owner,
        group_leader: Process.group_leader(),
        loop: host,
        client: client(host, owner),
        snapshot: Snapshot.new(),
        resolve: resolve,
        reject: reject,
        pid: nil,
        monitor: nil,
        seq: 0
      }
    })

    promise
  end

  # The client of a request: the event loop of the host, or the owner of
  # the promises of the calling process.
  defp client({loop, _fire}, _owner), do: loop
  defp client(nil, owner), do: owner

  @doc """
  The steps "snapshot the lock state": the held locks in the sequence of
  their grants, and the requests that wait, in the sequence of each queue.
  """
  @spec query() :: %{held: [map()], pending: [map()]}
  def query, do: GenServer.call(__MODULE__, :query, :infinity)

  # ---------------------------------------------------------------------------
  # The lock manager
  # ---------------------------------------------------------------------------

  @impl true
  def init(nil) do
    # `queues` maps each name to a `:queue`, the first request first, and
    # `held` maps each name to a list, the last grant first. `index` maps
    # the reference of each known request to its place (or, for a request
    # with `if_available` that got `nil`, to the request).
    # `watch` maps each monitor of a callback process or of a signal to its
    # request, and `clients` maps each client to its monitor and its number
    # of known requests.
    {:ok, %{queues: %{}, held: %{}, index: %{}, watch: %{}, clients: %{}, seq: 0}}
  end

  @impl true
  def handle_call(:query, _from, state) do
    held =
      state.held
      |> Map.values()
      |> List.flatten()
      |> Enum.sort_by(& &1.seq)
      |> Enum.map(&info/1)

    pending =
      state.queues
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {_name, queue} -> :queue.to_list(queue) end)

    {:reply, %{held: held, pending: Enum.map(pending, &info/1)}, state}
  end

  @impl true
  def handle_info({:request, request}, state) do
    case subscribe(request) do
      {:ok, request} ->
        state = watch_client(state, request.client)

        state =
          cond do
            request.steal -> steal(state, request)
            request.if_available -> request_if_available(state, request)
            true -> state |> enqueue(request) |> process(request.name)
          end

        {:noreply, state}

      {:error, reason} ->
        request.reject.(reason)
        {:noreply, state}
    end
  end

  # The callback ended: release the lock, then settle the promise. The
  # release of a lock that the lock manager does not know (a stolen lock)
  # has no effect.
  def handle_info({:release, ref, outcome}, state) do
    case Map.fetch(state.index, ref) do
      {:ok, {:held, name}} ->
        {request, state} = take(state, :held, name, ref)
        Process.demonitor(request.monitor, [:flush])
        state = state |> forget(request, request.monitor) |> process(name)
        if outcome, do: settle(request, outcome)
        {:noreply, state}

      _unknown ->
        {:noreply, state}
    end
  end

  # The signal of requests that wait aborted: the steps "abort the
  # request". A request that got its lock does not wait for its signal.
  def handle_info({:abort, signal_ref, reason}, state) do
    aborted =
      for {_name, queue} <- state.queues,
          request <- :queue.to_list(queue),
          signal_ref(request.subscription) == signal_ref,
          do: request.ref

    {:noreply, Enum.reduce(aborted, state, &abort(&2, &1, fn _request -> reason end))}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Map.fetch(state.watch, monitor) do
      {:ok, {:holder, ref}} ->
        {:noreply, holder_down(state, Map.fetch!(state.index, ref), ref, reason)}

      # The process of the signal stopped with no message: the signal
      # aborted, or no abort can come. Its reason tells which.
      {:ok, {:signal, ref}} ->
        {:noreply, abort(state, ref, &Web.AbortSignal.reason(&1.signal))}

      :error ->
        {:noreply, client_down(state, monitor)}
    end
  end

  # The lock manager subscribes to the signal of a request: this is also the
  # check of an aborted signal.
  defp subscribe(%{signal: nil} = request), do: {:ok, request}

  defp subscribe(request) do
    case Web.AbortSignal.subscribe(request.signal) do
      {:ok, subscription} -> {:ok, %{request | subscription: subscription}}
      {:error, :aborted} -> {:error, Web.AbortSignal.reason(request.signal)}
    end
  end

  defp abort(state, ref, reason) do
    {:queued, name} = Map.fetch!(state.index, ref)
    {request, state} = take(state, :queued, name, ref)
    state = state |> unsubscribe(request) |> forget(request, nil) |> process(name)
    request.reject.(reason.(request))
    state
  end

  # The callback process stopped before its release: its lock is released.
  defp holder_down(state, {:unavailable, request}, ref, reason) do
    state = forget(%{state | index: Map.delete(state.index, ref)}, request, request.monitor)
    if reason != :normal, do: request.reject.(reason)
    state
  end

  defp holder_down(state, {:held, name}, ref, reason) do
    {request, state} = take(state, :held, name, ref)
    state = state |> forget(request, request.monitor) |> process(name)
    if reason != :normal, do: request.reject.(reason)
    state
  end

  # The client stopped: the steps "terminate remaining locks and requests"
  # of the Standard. The requests that wait go away. Each callback process of
  # the client stops, and the lock manager releases its lock when its
  # monitor tells that it stopped. A callback that got `nil` stops too: the
  # tasks of a client that stopped do not run.
  defp client_down(state, monitor) do
    {client, _entry} = Enum.find(state.clients, fn {_client, {ref, _count}} -> ref == monitor end)
    state = %{state | clients: Map.delete(state.clients, client)}

    for {_name, locks} <- state.held, request <- locks, request.client == client do
      Process.exit(request.pid, :kill)
    end

    for {_ref, {:unavailable, request}} <- state.index, request.client == client do
      Process.exit(request.pid, :kill)
    end

    waiting =
      for {_name, queue} <- state.queues,
          request <- :queue.to_list(queue),
          request.client == client,
          do: request

    Enum.reduce(waiting, state, fn request, state ->
      {request, state} = take(state, :queued, request.name, request.ref)
      state |> unsubscribe(request) |> process(request.name)
    end)
  end

  # The steps of `steal`: the held locks of the name go away, and their
  # promises reject, in the sequence of their grants. The request goes to
  # the start of the queue.
  defp steal(state, request) do
    stolen = state.held |> Map.get(request.name, []) |> Enum.reverse()
    state = %{state | held: Map.delete(state.held, request.name)}

    state =
      Enum.reduce(stolen, state, fn lock, state ->
        Process.demonitor(lock.monitor, [:flush])
        lock.reject.(Web.DOMException.new("The lock was stolen.", "AbortError"))
        forget(%{state | index: Map.delete(state.index, lock.ref)}, lock, lock.monitor)
      end)

    queue = queue(state, request.name)

    %{
      state
      | queues: Map.put(state.queues, request.name, :queue.in_r(request, queue)),
        index: Map.put(state.index, request.ref, {:queued, request.name})
    }
    |> process(request.name)
  end

  # A request with `if_available`: a request that is not grantable now
  # does not wait. Its callback gets `nil` at once. The lock manager
  # monitors its callback process until it stops, as for the stop of its
  # client.
  defp request_if_available(state, request) do
    if :queue.is_empty(queue(state, request.name)) and
         grantable?(request, Map.get(state.held, request.name, [])) do
      state |> enqueue(request) |> process(request.name)
    else
      {pid, monitor} = spawn_holder(request, nil)
      request = %{request | pid: pid, monitor: monitor}

      %{
        state
        | index: Map.put(state.index, request.ref, {:unavailable, request}),
          watch: Map.put(state.watch, monitor, {:holder, request.ref})
      }
    end
  end

  defp enqueue(state, request) do
    queue = queue(state, request.name)

    watch =
      case signal_monitor(request.subscription) do
        nil -> state.watch
        monitor -> Map.put(state.watch, monitor, {:signal, request.ref})
      end

    %{
      state
      | queues: Map.put(state.queues, request.name, :queue.in(request, queue)),
        index: Map.put(state.index, request.ref, {:queued, request.name}),
        watch: watch
    }
  end

  # The steps "process the lock request queue": the first request of the
  # queue gets the lock while it is grantable. Only the first request can
  # be grantable.
  defp process(state, name) do
    queue = queue(state, name)

    case :queue.peek(queue) do
      {:value, request} ->
        if grantable?(request, Map.get(state.held, name, [])) do
          state |> put_queue(name, :queue.drop(queue)) |> grant(request) |> process(name)
        else
          state
        end

      :empty ->
        state
    end
  end

  # The queue of a name: a name with no request that waits has no key.
  defp queue(state, name), do: Map.get(state.queues, name, :queue.new())

  defp put_queue(state, name, queue) do
    if :queue.is_empty(queue),
      do: %{state | queues: Map.delete(state.queues, name)},
      else: %{state | queues: Map.put(state.queues, name, queue)}
  end

  # The steps "lock request is grantable", for the first request of the
  # queue: an exclusive lock needs no held lock of the name, and a shared
  # lock needs no held exclusive lock of the name.
  defp grantable?(%{mode: "exclusive"}, held), do: held == []
  defp grantable?(%{mode: "shared"}, held), do: not Enum.any?(held, &(&1.mode == "exclusive"))

  # The grant: the request stops its wait for the signal, and its callback
  # process starts.
  defp grant(state, request) do
    state = unsubscribe(state, request)
    lock = %Web.Lock{name: request.name, mode: request.mode}
    {pid, monitor} = spawn_holder(request, lock)
    request = %{request | subscription: nil, pid: pid, monitor: monitor, seq: state.seq}

    %{
      state
      | held: Map.update(state.held, request.name, [request], &[request | &1]),
        index: Map.put(state.index, request.ref, {:held, request.name}),
        watch: Map.put(state.watch, monitor, {:holder, request.ref}),
        seq: state.seq + 1
    }
  end

  # Removes a known request from its queue or from the held locks.
  defp take(state, :held, name, ref) do
    {[request], rest} = state.held |> Map.fetch!(name) |> Enum.split_with(&(&1.ref == ref))

    held =
      if rest == [], do: Map.delete(state.held, name), else: Map.put(state.held, name, rest)

    {request, %{state | held: held, index: Map.delete(state.index, ref)}}
  end

  defp take(state, :queued, name, ref) do
    {[request], rest} =
      state.queues |> Map.fetch!(name) |> :queue.to_list() |> Enum.split_with(&(&1.ref == ref))

    {request,
     %{put_queue(state, name, :queue.from_list(rest)) | index: Map.delete(state.index, ref)}}
  end

  # The lock manager monitors each client with a known request: one monitor
  # for each client.
  defp watch_client(state, client) do
    entry =
      case Map.fetch(state.clients, client) do
        {:ok, {monitor, count}} -> {monitor, count + 1}
        :error -> {Process.monitor(client), 1}
      end

    %{state | clients: Map.put(state.clients, client, entry)}
  end

  # The lock manager knows the request no more: it removes the monitor of
  # its callback process from `watch`, and the request from the count of its
  # client.
  defp forget(state, request, monitor) do
    clients =
      case Map.fetch(state.clients, request.client) do
        {:ok, {client_monitor, 1}} ->
          Process.demonitor(client_monitor, [:flush])
          Map.delete(state.clients, request.client)

        {:ok, {client_monitor, count}} ->
          Map.put(state.clients, request.client, {client_monitor, count - 1})

        # The client stopped before its last lock was released.
        :error ->
          state.clients
      end

    %{state | watch: Map.delete(state.watch, monitor), clients: clients}
  end

  # Stops the subscription of a request to its signal: no abort message, and
  # no monitor message of the signal, comes after this.
  defp unsubscribe(state, request) do
    Web.AbortSignal.unsubscribe(request.subscription)
    %{state | watch: Map.delete(state.watch, signal_monitor(request.subscription))}
  end

  defp signal_monitor(%{type: :abort_signal, monitor_ref: monitor}), do: monitor
  defp signal_monitor(_none), do: nil

  defp signal_ref(%{type: :abort_signal, ref: ref}), do: ref
  defp signal_ref(_none), do: nil

  defp info(request),
    do: %{name: request.name, mode: request.mode, client_id: client_id(request.client)}

  defp client_id(pid), do: pid |> :erlang.pid_to_list() |> List.to_string()

  # ---------------------------------------------------------------------------
  # The callback process
  # ---------------------------------------------------------------------------

  # The callback process gets the group leader of the requester at its
  # spawn: the lock manager has that group leader for the time of the
  # spawn.
  defp spawn_holder(request, lock) do
    leader = Process.group_leader()
    Process.group_leader(self(), request.group_leader)
    spawned = spawn_monitor(fn -> start_holder(holder(request, lock)) end)
    Process.group_leader(self(), leader)
    spawned
  end

  # The data of the callback process: `lock` is `nil` for a request with
  # `if_available` that is not grantable.
  defp holder(request, lock) do
    request
    |> Map.take([:ref, :callback, :signal, :owner, :loop, :snapshot, :resolve, :reject])
    |> Map.put(:lock, lock)
  end

  defp start_holder(holder) do
    # The callback process acts for the global object of the requester: the
    # same owner of its promises, and the same event loop.
    Web.Promise.put_owner(holder.owner)
    holder = %{holder | loop: EventLoop.start(holder.loop)}
    Snapshot.run(holder.snapshot, fn -> run(holder) end)
  end

  # With no event loop, the callback runs at once.
  defp run(%{loop: nil} = holder), do: finish(holder, result(holder))

  # With an event loop, the callback runs in a task of the loop. The
  # process subscribes to the signal until the task starts.
  defp run(holder) do
    holder =
      case Web.AbortSignal.subscribe(holder.signal) do
        {:ok, subscription} ->
          Map.merge(holder, %{subscription: subscription, aborted: false})

        {:error, :aborted} ->
          holder
          |> Map.merge(%{subscription: nil, aborted: false})
          |> signal_aborted(Web.AbortSignal.reason(holder.signal))
      end

    wait_task(%{holder | loop: EventLoop.queue(holder.loop, :callback)})
  end

  # The stop of the event loop is the stop of the client: the lock manager
  # then stops this process.
  defp wait_task(holder) do
    {signal_ref, signal_monitor} = signal_refs(holder.subscription)

    receive do
      {:web_run_task, task} ->
        {:callback, loop} = EventLoop.take(holder.loop, task)
        run_task(%{holder | loop: loop})

      {:abort, ^signal_ref, reason} ->
        wait_task(signal_aborted(holder, reason))

      {:DOWN, ^signal_monitor, :process, _pid, _reason} ->
        wait_task(signal_aborted(holder, Web.AbortSignal.reason(holder.signal)))
    end
  end

  # The signal aborted before the task: the promise rejects at once, as the
  # Standard specifies.
  defp signal_aborted(holder, reason) do
    Web.AbortSignal.unsubscribe(holder.subscription)
    holder.reject.(reason)
    %{holder | subscription: nil, aborted: true}
  end

  # The task of the lock: with an aborted signal, the lock is released and
  # the callback does not run. Else the callback runs, and the lock is
  # released when its result settles.
  defp run_task(%{aborted: true} = holder) do
    EventLoop.done(holder.loop)
    send(__MODULE__, {:release, holder.ref, nil})
  end

  defp run_task(holder) do
    Web.AbortSignal.unsubscribe(holder.subscription)
    outcome = invoke(holder.callback, holder.lock)
    EventLoop.done(holder.loop)
    finish(holder, await(outcome))
  end

  # The outcome of the result of the callback releases the lock. With no
  # lock, the callback process settles the promise itself.
  defp finish(%{lock: nil} = holder, outcome), do: settle(holder, outcome)
  defp finish(holder, outcome), do: send(__MODULE__, {:release, holder.ref, outcome})

  defp result(holder), do: await(invoke(holder.callback, holder.lock))

  # The steps "invoke a callback function": an exception is a rejected
  # result.
  defp invoke(callback, argument) do
    {:fulfilled, if(is_function(callback, 1), do: callback.(argument), else: callback.())}
  catch
    _kind, reason -> {:rejected, reason}
  end

  # The result of the callback: a promise settles the lock later.
  defp await({:fulfilled, %Web.Promise{} = promise}), do: Web.Promise.wait(promise)
  defp await(outcome), do: outcome

  # Settles the promise of a request, or of its callback process.
  defp settle(request, {:fulfilled, value}), do: request.resolve.(value)
  defp settle(request, {:rejected, reason}), do: request.reject.(reason)

  # The references of the messages of a subscription to a signal. A
  # reference that no message has stands for no subscription.
  defp signal_refs(%{type: :abort_signal, ref: ref, monitor_ref: monitor}), do: {ref, monitor}
  defp signal_refs(_none), do: {make_ref(), make_ref()}
end
