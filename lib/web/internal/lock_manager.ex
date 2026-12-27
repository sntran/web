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
  # The calling process does the check of an aborted signal: an aborted
  # signal rejects the promise at once, and makes no request. It also gets
  # the process of each signal that can abort the signal of the request,
  # its sources (see `Web.Internal.SignalProcess`), and keeps it for the
  # lock manager: the process stays until the lock manager releases it. The
  # lock manager then subscribes to these processes, with no wait: it sends
  # the subscription with `:gen_server.send_request/4`, monitors the
  # process, and puts the request in its queue at once. The release of the
  # keep comes after the subscription. A node-wide process does not wait
  # for a process that a caller gave it: a signal that does not answer stops
  # only its own request. The answer of the signal comes later as a
  # message:
  #
  #   * `{:ok, token}`: the lock manager gets the abort as a message. The
  #     cast that stops the subscription must have the token. When the
  #     request does not wait any more, the lock manager sends that cast at
  #     once: thus each subscription ends at the process of the signal;
  #   * `{:error, :aborted}`: the signal aborted after the check of the
  #     calling process. The lock manager removes the request, as for an
  #     abort.
  #
  # The subscription stops at the grant. An abort while the request waits:
  # the lock manager removes the request, and rejects the promise. With no
  # event loop, the callback starts at the grant: an abort after the grant
  # comes after the start of the callback, and has no effect. With an event
  # loop, the callback process subscribes to the signal until its task
  # starts. An abort in that time rejects the promise. The task then
  # releases the lock, and the callback does not run.
  #
  # An abort message has the reference of the signal, and each process
  # that has the signal knows it. Thus the lock manager uses an abort
  # message for a request only when the state of the source reads as aborted
  # (see `Web.AbortSignal.__abort_reason__/2`): the state changes before the
  # process of the source sends its abort messages. For a source on a
  # different node, the lock manager does not read the state: the monitor
  # message of the process ends the request, because the process stops after
  # the abort. For a signal with more sources, the reason is the reason of
  # the source that aborted first.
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
  # ## The messages of other processes
  #
  # Each process of the node can send a message to the registered name.
  # The lock manager ignores each message that it does not know: a message
  # of a different form, a request or a release with fields of a wrong
  # type, a monitor message of a monitor that it did not make, a release of
  # a lock that it does not know, and an abort of a signal that did not
  # abort. Thus such a message does not stop the lock manager, and does not
  # change its state. A call that the lock manager does not know gets the
  # answer `{:error, :unknown_request}`, and does not change the state. The
  # lock manager traps exits: an exit signal of a different process is also
  # a message that it ignores. Only its supervisor and an exit with the
  # reason `:kill` can stop it.
  #
  # ## The stop of the lock manager
  #
  # The state of the lock manager is in its process. When the process stops
  # (for example, with the reason `:kill`), its supervisor starts a new lock
  # manager with no lock and no request. The requests that waited go away,
  # and their promises do not settle. The new lock manager must not grant a
  # lock while a callback of the old lock manager runs: else two callbacks
  # can hold one exclusive lock. Thus:
  #
  #   1. The lock manager links each callback process at its spawn. When
  #      the lock manager stops, each of its callback processes stops,
  #      also while its callback runs. A callback process removes the link
  #      before its release, because its callback does not run then.
  #   2. Each callback process registers in the registry of
  #      `Web.Internal.LazyStream` before its callback, and then examines
  #      the lock manager that started it. A callback process that finds it
  #      stopped stops, and its callback does not run.
  #   3. A new lock manager reads the registry at its start, and monitors
  #      each callback process that it finds there. It grants no lock until
  #      each of them sent its release or stopped. A release settles the
  #      promise of the callback process. A stop rejects it with a
  #      `Web.DOMException` `"AbortError"`: the old lock manager can have
  #      settled it, and then the rejection has no effect.
  #
  # A callback process that runs its callback registered before the check,
  # and the lock manager was alive at the check. Thus the lock manager
  # stopped after the registration, and the new lock manager reads the
  # registry after that stop: it finds the callback process. See
  # `tla/WebLocks.tla`.
  #
  # ## The cost
  #
  # The lock manager is one process for the node: each lock operation of
  # the node waits for its work. Thus each step costs constant time for
  # each request that it changes, with no read of the other requests:
  #
  #   * The queue of a name is a list with links: the place of each request
  #     that waits (`index`) has the references of the request before it
  #     and after it, and `queues` has the first and the last reference of
  #     each queue. An add at the end or at the start, and a remove from
  #     any place (an abort, a stop of a client), change two links. With a
  #     list and `++`, each add copied the queue.
  #   * The held locks of a name are a map from the reference of each lock
  #     to its request, with the count of the shared locks. A lock request
  #     is grantable when the name has no held lock, or, for a shared
  #     request, when the count of the shared locks is the count of all the
  #     held locks. Thus a grant and a release do not read the other held
  #     locks. With a list, each release of one of `k` shared locks read the
  #     list, and `k` releases cost time that grows as the square of `k`.
  #   * `signals` has the requests that wait for the abort of each signal,
  #     and `clients` has the requests and the held locks of each client.
  #     Thus an abort and the stop of a client read only their own
  #     requests, not all the queues.
  #
  # Only `query/0` and a steal read all the locks that they give: a steal
  # puts the stolen locks in the sequence of their grants.

  use GenServer

  alias Web.AbortSignal
  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventLoop
  alias Web.Internal.LazyStream
  alias Web.Internal.SignalProcess

  # The outcome of a callback: `nil` when the lock manager settles no
  # promise.
  defguardp is_outcome(outcome)
            when outcome == nil or
                   (is_tuple(outcome) and tuple_size(outcome) == 2 and
                      elem(outcome, 0) in [:fulfilled, :rejected])

  @typedoc """
  A lock request. The fields `callback` to `snapshot` are the data of the
  callback process, and `group_leader` is its group leader. `keeps` has,
  for each source of the signal, the source, its process, and the token of
  the keep for the lock manager. `subscriptions` are the subscriptions of
  the lock manager to these processes while the request waits, each one with
  its source. `pid` and `monitor` are the callback process after the grant.
  """
  @type request :: %{
          ref: reference(),
          name: String.t(),
          mode: String.t(),
          if_available: boolean(),
          steal: boolean(),
          signal: AbortSignal.t() | nil,
          keeps: [{AbortSignal.t(), pid(), reference()}],
          subscriptions: [map()],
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
  promise, and sends the request to the lock manager. For a signal that
  aborts before this process has its process, throws `{:rejected, reason}`.
  """
  @spec request(String.t(), String.t(), boolean(), boolean(), AbortSignal.t() | nil, fun()) ::
          Web.Promise.t()
  def request(name, mode, if_available, steal, signal, callback) do
    manager = Process.whereis(__MODULE__) || LazyStream.not_started!()
    keeps = keep(AbortSignal.__sources__(signal), manager, [])
    {promise, resolve, reject} = Web.Promise.__with_resolvers__([])
    owner = Web.Promise.owner()
    host = EventLoop.host()

    send(manager, {
      :request,
      %{
        ref: make_ref(),
        name: name,
        mode: mode,
        if_available: if_available,
        steal: steal,
        signal: signal,
        keeps: keeps,
        subscriptions: [],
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

  # The process of each source stays for the lock manager: see "The signal".
  defp keep([], _manager, keeps), do: keeps

  defp keep([source | sources], manager, keeps) do
    case SignalProcess.keep(source, manager) do
      {:ok, pid, token} ->
        keep(sources, manager, [{source, pid, token} | keeps])

      :aborted ->
        release_keeps(keeps)
        throw({:rejected, AbortSignal.__end_reason__(source)})
    end
  end

  defp release_keeps(keeps),
    do: Enum.each(keeps, fn {_source, pid, token} -> SignalProcess.release(pid, token) end)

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
    # An exit signal of a different process is a message: see "The messages
    # of other processes".
    Process.flag(:trap_exit, true)

    # `queues` maps each name with a request that waits to the first and
    # the last reference of its queue. `held` maps each name with a held
    # lock to its locks (a map from the reference of each lock to its
    # request) and the count of its shared locks. `index` maps the
    # reference of each known request to its place:
    #
    #   * `{:queued, request, previous, next}`: the request waits in the
    #     queue of its name, after the reference `previous` and before the
    #     reference `next` (`nil` at the start and at the end);
    #   * `{:held, name}`: the request holds its lock;
    #   * `{:unavailable, request}`: a request with `if_available` that got
    #     `nil`, while its callback process runs;
    #   * `{:fenced, holder}`: a callback process of an old lock manager.
    #
    # `watch` maps each monitor of a callback process, of a signal, or of a
    # client to its request or its client. `signals` maps the reference of
    # each signal to the requests that wait for its abort, with their
    # sequence numbers. `clients` maps each client to its monitor and the
    # references of its known requests. `seq` gives the sequence number of
    # each request when it comes, and again at its grant. `subscribing` has
    # the subscriptions to the signals that did not answer, and `fenced` is
    # the count of the callback processes of an old lock manager.
    state = %{
      queues: %{},
      held: %{},
      index: %{},
      watch: %{},
      signals: %{},
      clients: %{},
      seq: 0,
      subscribing: :gen_server.reqids_new(),
      fenced: 0
    }

    {:ok, state, {:continue, :fence}}
  end

  # The read of the registry comes before the first message.
  @impl true
  def handle_continue(:fence, state), do: {:noreply, Enum.reduce(old_holders(), state, &fence/2)}

  # The callback processes of an old lock manager: see "The stop of the lock
  # manager".
  defp old_holders do
    Registry.select(LazyStream.registry(), [
      {{{__MODULE__, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
    ])
  end

  defp fence({ref, pid, {resolve, reject}}, state) do
    monitor = Process.monitor(pid)
    holder = %{monitor: monitor, resolve: resolve, reject: reject}

    %{
      state
      | index: Map.put(state.index, ref, {:fenced, holder}),
        watch: Map.put(state.watch, monitor, {:holder, ref}),
        fenced: state.fenced + 1
    }
  end

  # A callback process of an old lock manager sent its release or stopped.
  # The lock manager grants the locks after the last one.
  defp unfence(state, ref) do
    state = %{state | index: Map.delete(state.index, ref), fenced: state.fenced - 1}

    if state.fenced == 0,
      do: state.queues |> Map.keys() |> Enum.reduce(state, &process(&2, &1)),
      else: state
  end

  @impl true
  def handle_call(:query, _from, state) do
    held =
      state.held
      |> Map.values()
      |> Enum.flat_map(&Map.values(&1.locks))
      |> Enum.sort_by(& &1.seq)
      |> Enum.map(&info/1)

    pending =
      state.queues
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {_name, {first, _last}} -> queued(state.index, first, []) end)
      |> Enum.map(&info/1)

    {:reply, %{held: held, pending: pending}, state}
  end

  # A call that the lock manager does not know gets an error, and does not
  # change the state. Thus a caller that waits with no time limit does not
  # wait forever.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_request}, state}

  # The lock manager has no cast: it ignores each cast.
  @impl true
  def handle_cast(_request, state), do: {:noreply, state}

  @impl true
  def handle_info({:request, request}, state) when is_map(request) do
    if valid_request?(request) and not is_map_key(state.index, request.ref) do
      request = %{request | subscriptions: [], pid: nil, monitor: nil, seq: state.seq}
      state = watch_client(%{state | seq: state.seq + 1}, request)

      state =
        cond do
          request.steal -> steal(state, request)
          request.if_available -> request_if_available(state, request)
          true -> wait(state, request)
        end

      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  # The callback ended: release the lock, then settle the promise. The
  # release of a lock that the lock manager does not know (a stolen lock)
  # has no effect.
  def handle_info({:release, ref, outcome}, state)
      when is_reference(ref) and is_outcome(outcome) do
    case Map.fetch(state.index, ref) do
      {:ok, {:held, name}} ->
        {request, state} = take_held(state, name, ref)
        Process.demonitor(request.monitor, [:flush])
        state = state |> forget(request, request.monitor) |> process(name)
        if outcome, do: settle(request, outcome)
        {:noreply, state}

      {:ok, {:fenced, holder}} ->
        Process.demonitor(holder.monitor, [:flush])
        state = unfence(%{state | watch: Map.delete(state.watch, holder.monitor)}, ref)
        if outcome, do: settle(holder, outcome)
        {:noreply, state}

      _unknown ->
        {:noreply, state}
    end
  end

  # The signal of requests that wait aborted: the steps "abort the
  # request" for each of them, in the sequence of the requests. The abort
  # of one request can grant a lock to a later request of the same signal:
  # that request does not wait any more, and its abort has no effect, as an
  # abort after the grant. The reason comes from the state of the signal:
  # see "The signal".
  def handle_info({:abort, signal_ref, _reason}, state)
      when is_map_key(state.signals, signal_ref),
      do: {:noreply, abort_signal(state, signal_ref)}

  # A monitor message of a monitor that the lock manager did not make, or
  # that it stopped, has no effect. The monitor of a subscription that
  # waits for its answer gives the answer: see below.
  def handle_info({:DOWN, monitor, :process, _pid, reason} = message, state) do
    case Map.fetch(state.watch, monitor) do
      {:ok, {:holder, ref}} ->
        {:noreply, holder_down(state, Map.fetch!(state.index, ref), ref, reason)}

      # The process of the signal stopped with no message: the signal
      # aborted, or a failure stopped the process. The request then gets the
      # default reason, because no process tells it an abort any more.
      {:ok, {:signal, ref}} ->
        {:noreply, abort(state, ref, &stop_reason(&1, monitor, reason))}

      {:ok, {:client, client}} ->
        {:noreply, client_down(state, client, monitor)}

      :error ->
        answer(message, state)
    end
  end

  def handle_info(message, state), do: answer(message, state)

  # The answer of a signal to the subscription of a request, or a message
  # that the lock manager does not know. A process of a signal that stops
  # before its answer gives an error: the lock manager then removes the
  # subscription from the subscriptions that wait for an answer.
  defp answer(message, state) do
    case :gen_server.check_response(message, state.subscribing, true) do
      {response, ref, subscribing} ->
        {:noreply, subscribed(%{state | subscribing: subscribing}, ref, response)}

      _no_answer ->
        {:noreply, state}
    end
  end

  # The fields of a request that the lock manager and the callback process
  # use. A request of `request/6` has them.
  # The caller matched a map.
  defp valid_request?(request) do
    Enum.all?(request_fields(), fn {key, valid?} ->
      case Map.fetch(request, key) do
        {:ok, value} -> valid?.(value)
        :error -> false
      end
    end)
  end

  defp request_fields do
    [
      ref: &is_reference/1,
      name: &is_binary/1,
      mode: &(&1 in ["exclusive", "shared"]),
      if_available: &is_boolean/1,
      steal: &is_boolean/1,
      signal: &(&1 == nil or is_struct(&1, AbortSignal)),
      keeps: &keeps?/1,
      callback: &(is_function(&1, 0) or is_function(&1, 1)),
      owner: &is_pid/1,
      group_leader: &is_pid/1,
      loop: &(&1 == nil or is_tuple(&1)),
      client: &is_pid/1,
      snapshot: &is_struct(&1, Snapshot),
      resolve: &is_function(&1, 1),
      reject: &is_function(&1, 1),
      subscriptions: &is_list/1,
      pid: &any?/1,
      monitor: &any?/1,
      seq: &any?/1
    ]
  end

  defp keeps?(keeps) when is_list(keeps) do
    Enum.all?(keeps, fn keep ->
      match?({%AbortSignal{}, pid, token} when is_pid(pid) and is_reference(token), keep)
    end)
  end

  defp keeps?(_value), do: false

  defp any?(_value), do: true

  # The lock manager subscribes to the signal of a request that waits, with
  # no wait: see "The signal". The process of each source gets the call
  # `:subscribe`, and answers with a token. The cast of
  # `Web.AbortSignal.unsubscribe/1` with that token stops the subscription.
  # The token is `nil` until the answer comes.
  defp subscribe(state, request) do
    {subscriptions, subscribing} =
      Enum.map_reduce(request.keeps, state.subscribing, fn {source, pid, _token}, subscribing ->
        subscription = Map.put(SignalProcess.subscription(pid, source.ref, nil), :source, source)
        label = {request.ref, pid}
        {subscription, :gen_server.send_request(pid, :subscribe, label, subscribing)}
      end)

    :ok = release_keeps(request.keeps)
    {%{state | subscribing: subscribing}, %{request | keeps: [], subscriptions: subscriptions}}
  end

  # The answer of the signal. The token goes into the subscription of a
  # request that waits. For a request that does not wait any more, the
  # lock manager stops the subscription with the token at once. A signal
  # that aborted after the check of the calling process ends the request
  # that waits. A process of the signal that stopped before its answer
  # sends its monitor message too.
  defp subscribed(state, {ref, pid}, {:reply, {:ok, token}}) do
    case Map.fetch(state.index, ref) do
      {:ok, {:queued, request, previous, next}} ->
        request = %{request | subscriptions: put_token(request.subscriptions, pid, token)}
        %{state | index: Map.put(state.index, ref, {:queued, request, previous, next})}

      _not_waiting ->
        GenServer.cast(pid, {:unsubscribe, self(), token})
        state
    end
  end

  defp subscribed(state, {ref, pid}, {:reply, {:error, :aborted}}) do
    case Map.fetch(state.index, ref) do
      {:ok, {:queued, request, _previous, _next}} ->
        subscription = Enum.find(request.subscriptions, &(&1.pid == pid))
        given = signal_reason(subscription) || AbortSignal.default_reason()
        abort(state, ref, &AbortSignal.__abort_reason__(&1.signal, given))

      _not_waiting ->
        state
    end
  end

  defp subscribed(state, _label, _response), do: state

  # A request that waits has a subscription for each process that it asked.
  defp put_token(subscriptions, pid, token) do
    Enum.map(subscriptions, fn
      %{pid: ^pid} = subscription -> %{subscription | token: token}
      subscription -> subscription
    end)
  end

  defp abort_signal(state, signal_ref) do
    state.signals
    |> Map.fetch!(signal_ref)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.reduce(state, fn {ref, _seq}, state -> abort_queued(state, ref, signal_ref) end)
  end

  # A request that waits aborts only when the state of the source reads as
  # aborted.
  defp abort_queued(state, ref, signal_ref) do
    with {:ok, {:queued, request, _previous, _next}} <- Map.fetch(state.index, ref),
         %{} = subscription <- Enum.find(request.subscriptions, &(&1.ref == signal_ref)),
         reason when reason != nil <- signal_reason(subscription) do
      abort(state, ref, &AbortSignal.__abort_reason__(&1.signal, reason))
    else
      _no_abort -> state
    end
  end

  # The reason of a source of this node that aborted, or nil.
  defp signal_reason(%{source: source}) do
    if AbortSignal.__aborted_here__(source) == true, do: AbortSignal.reason(source)
  end

  # The reason of a signal with a process that stopped: the exit reason of
  # an abort, else the state of the source, else the default reason. The
  # monitor tells the subscription.
  defp stop_reason(request, monitor, exit_reason) do
    given =
      case exit_reason do
        {:shutdown, {:aborted, reason}} ->
          reason

        _no_abort ->
          request.subscriptions
          |> Enum.find(&(&1.monitor_ref == monitor))
          |> signal_reason() || AbortSignal.default_reason()
      end

    AbortSignal.__abort_reason__(request.signal, given)
  end

  # A request with no option waits in the queue of its name, with its
  # subscription to its signal.
  defp wait(state, request) do
    {state, request} = subscribe(state, request)
    state |> enqueue(request, :back) |> process(request.name)
  end

  defp abort(state, ref, reason) do
    {request, state} = unlink(state, ref)
    state = state |> unsubscribe(request) |> forget(request, nil) |> process(request.name)
    request.reject.(reason.(request))
    state
  end

  # The callback process stopped before its release: its lock is released.
  defp holder_down(state, {:fenced, holder}, ref, _reason) do
    holder.reject.(Web.DOMException.new("The lock manager stopped.", "AbortError"))
    unfence(%{state | watch: Map.delete(state.watch, holder.monitor)}, ref)
  end

  defp holder_down(state, {:unavailable, request}, ref, reason) do
    state = forget(%{state | index: Map.delete(state.index, ref)}, request, request.monitor)
    if reason != :normal, do: request.reject.(reason)
    state
  end

  defp holder_down(state, {:held, name}, ref, reason) do
    {request, state} = take_held(state, name, ref)
    state = state |> forget(request, request.monitor) |> process(name)
    if reason != :normal, do: request.reject.(reason)
    state
  end

  # The client stopped: the steps "terminate remaining locks and requests"
  # of the Standard. The requests that wait go away. Each callback process of
  # the client stops, and the lock manager releases its lock when its
  # monitor tells that it stopped. A callback that got `nil` stops too: the
  # tasks of a client that stopped do not run. All the requests of the
  # client go away before the lock manager processes their queues: else a
  # grant could give the lock to a later request of the same client.
  defp client_down(state, client, monitor) do
    {{^monitor, refs}, clients} = Map.pop!(state.clients, client)
    state = %{state | clients: clients, watch: Map.delete(state.watch, monitor)}

    {state, names} =
      Enum.reduce(refs, {state, %{}}, fn ref, {state, names} ->
        case Map.fetch!(state.index, ref) do
          {:queued, _request, _previous, _next} ->
            {request, state} = unlink(state, ref)
            {unsubscribe(state, request), Map.put(names, request.name, true)}

          {:held, name} ->
            Process.exit(
              state.held |> Map.fetch!(name) |> held_lock(ref) |> Map.fetch!(:pid),
              :kill
            )

            {state, names}

          {:unavailable, request} ->
            Process.exit(request.pid, :kill)
            {state, names}
        end
      end)

    names |> Map.keys() |> Enum.reduce(state, &process(&2, &1))
  end

  # The steps of `steal`: the held locks of the name go away, and their
  # promises reject, in the sequence of their grants. The request goes to
  # the start of the queue.
  defp steal(state, request) do
    {group, held} = Map.pop(state.held, request.name, %{locks: %{}})
    stolen = group.locks |> Map.values() |> Enum.sort_by(& &1.seq)

    state =
      Enum.reduce(stolen, %{state | held: held}, fn lock, state ->
        Process.demonitor(lock.monitor, [:flush])
        lock.reject.(Web.DOMException.new("The lock was stolen.", "AbortError"))
        forget(%{state | index: Map.delete(state.index, lock.ref)}, lock, lock.monitor)
      end)

    state |> enqueue(request, :front) |> process(request.name)
  end

  # A request with `if_available`: a request that is not grantable now
  # does not wait. Its callback gets `nil` at once. The lock manager
  # monitors its callback process until it stops, as for the stop of its
  # client.
  defp request_if_available(state, request) do
    if state.fenced == 0 and not is_map_key(state.queues, request.name) and
         grantable?(request, Map.get(state.held, request.name)) do
      state |> enqueue(request, :back) |> process(request.name)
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

  # Puts the request in the queue of its name, and keeps its subscriptions
  # to the signal: the monitor of each process, and the request in the
  # requests of each signal.
  defp enqueue(state, request, side) do
    state = link(state, request, side)

    Enum.reduce(request.subscriptions, state, fn %{ref: signal_ref, monitor_ref: monitor},
                                                 state ->
      waiting = state.signals |> Map.get(signal_ref, %{}) |> Map.put(request.ref, request.seq)

      %{
        state
        | watch: Map.put(state.watch, monitor, {:signal, request.ref}),
          signals: Map.put(state.signals, signal_ref, waiting)
      }
    end)
  end

  # The steps "process the lock request queue": the first request of the
  # queue gets the lock while it is grantable. Only the first request can
  # be grantable. While a callback process of an old lock manager runs, no
  # request is grantable: see "The stop of the lock manager".
  defp process(%{fenced: fenced} = state, _name) when fenced > 0, do: state

  defp process(state, name) do
    case Map.fetch(state.queues, name) do
      {:ok, {first, _last}} ->
        {:queued, request, nil, _next} = Map.fetch!(state.index, first)

        if grantable?(request, Map.get(state.held, name)) do
          {request, state} = unlink(state, first)
          state |> grant(request) |> process(name)
        else
          state
        end

      :error ->
        state
    end
  end

  # The steps "lock request is grantable", for the first request of the
  # queue, with the held locks of its name (`nil` for none): an exclusive
  # lock needs no held lock of the name, and a shared lock needs no held
  # exclusive lock of the name, thus a count of shared locks that is the
  # count of all the held locks.
  defp grantable?(%{mode: "exclusive"}, group), do: group == nil
  defp grantable?(%{mode: "shared"}, nil), do: true

  defp grantable?(%{mode: "shared"}, %{locks: locks, shared: shared}),
    do: map_size(locks) == shared

  # The grant: the request stops its wait for the signal, and its callback
  # process starts.
  defp grant(state, request) do
    state = unsubscribe(state, request)
    lock = %Web.Lock{name: request.name, mode: request.mode}
    {pid, monitor} = spawn_holder(request, lock)
    request = %{request | subscriptions: [], pid: pid, monitor: monitor, seq: state.seq}
    shared = shared_count(request)

    held =
      Map.update(
        state.held,
        request.name,
        %{locks: %{request.ref => request}, shared: shared},
        fn group ->
          %{locks: Map.put(group.locks, request.ref, request), shared: group.shared + shared}
        end
      )

    %{
      state
      | held: held,
        index: Map.put(state.index, request.ref, {:held, request.name}),
        watch: Map.put(state.watch, monitor, {:holder, request.ref}),
        seq: state.seq + 1
    }
  end

  defp shared_count(%{mode: "shared"}), do: 1
  defp shared_count(%{mode: "exclusive"}), do: 0

  defp held_lock(%{locks: locks}, ref), do: Map.fetch!(locks, ref)

  # Removes a held lock. The name with no held lock has no key, and no
  # count.
  defp take_held(state, name, ref) do
    %{locks: locks, shared: shared} = Map.fetch!(state.held, name)
    {request, locks} = Map.pop!(locks, ref)

    held =
      if map_size(locks) == 0,
        do: Map.delete(state.held, name),
        else: Map.put(state.held, name, %{locks: locks, shared: shared - shared_count(request)})

    {request, %{state | held: held, index: Map.delete(state.index, ref)}}
  end

  # Adds a request at the end (`:back`) or at the start (`:front`) of the
  # queue of its name. A name with no request that waits has no key.
  defp link(state, request, side) do
    %{ref: ref, name: name} = request

    {node, ends, index} =
      case {Map.fetch(state.queues, name), side} do
        {:error, _side} ->
          {{:queued, request, nil, nil}, {ref, ref}, state.index}

        {{:ok, {first, last}}, :back} ->
          {{:queued, request, last, nil}, {first, ref}, put_link(state.index, last, 3, ref)}

        {{:ok, {first, last}}, :front} ->
          {{:queued, request, nil, first}, {ref, last}, put_link(state.index, first, 2, ref)}
      end

    %{state | queues: Map.put(state.queues, name, ends), index: Map.put(index, ref, node)}
  end

  # Removes a request that waits from the queue of its name: the requests
  # before it and after it get links to each other.
  defp unlink(state, ref) do
    {{:queued, request, previous, next}, index} = Map.pop!(state.index, ref)
    {first, last} = Map.fetch!(state.queues, request.name)
    index = index |> put_link(previous, 3, next) |> put_link(next, 2, previous)

    queues =
      case {if(previous, do: first, else: next), if(next, do: last, else: previous)} do
        {nil, nil} -> Map.delete(state.queues, request.name)
        ends -> Map.put(state.queues, request.name, ends)
      end

    {request, %{state | queues: queues, index: index}}
  end

  # Changes the link `previous` (the element 2) or `next` (the element 3)
  # of a request that waits. `nil` is no request.
  defp put_link(index, nil, _element, _ref), do: index
  defp put_link(index, at, element, ref), do: Map.update!(index, at, &put_elem(&1, element, ref))

  # The requests that wait in a queue, from the reference `ref` to the end.
  defp queued(_index, nil, acc), do: Enum.reverse(acc)

  defp queued(index, ref, acc) do
    {:queued, request, _previous, next} = Map.fetch!(index, ref)
    queued(index, next, [request | acc])
  end

  # The lock manager monitors each client with a known request: one monitor
  # for each client, and the references of the known requests of the
  # client.
  defp watch_client(state, %{client: client, ref: ref}) do
    case Map.fetch(state.clients, client) do
      {:ok, {monitor, refs}} ->
        %{state | clients: Map.put(state.clients, client, {monitor, MapSet.put(refs, ref)})}

      :error ->
        monitor = Process.monitor(client)

        %{
          state
          | clients: Map.put(state.clients, client, {monitor, MapSet.new([ref])}),
            watch: Map.put(state.watch, monitor, {:client, client})
        }
    end
  end

  # The lock manager knows the request no more: it removes the monitor of
  # its callback process from `watch`, and the request from its client.
  defp forget(state, request, monitor) do
    state = %{state | watch: Map.delete(state.watch, monitor)}

    case Map.fetch(state.clients, request.client) do
      {:ok, {client_monitor, refs}} ->
        refs = MapSet.delete(refs, request.ref)

        if MapSet.size(refs) == 0 do
          Process.demonitor(client_monitor, [:flush])

          %{
            state
            | clients: Map.delete(state.clients, request.client),
              watch: Map.delete(state.watch, client_monitor)
          }
        else
          %{state | clients: Map.put(state.clients, request.client, {client_monitor, refs})}
        end

      # The client stopped before its last lock was released.
      :error ->
        state
    end
  end

  # Stops the subscriptions of a request to its signal: no abort message,
  # and no monitor message of the signal, comes after this. With no token,
  # the answer of the signal did not come: the lock manager stops the
  # subscription when it comes (see `subscribed/3`).
  defp unsubscribe(state, request) do
    Enum.reduce(request.subscriptions, state, fn subscription, state ->
      if subscription.token,
        do: AbortSignal.unsubscribe(subscription),
        else: Process.demonitor(subscription.monitor_ref, [:flush])

      waiting = state.signals |> Map.fetch!(subscription.ref) |> Map.delete(request.ref)

      signals =
        if map_size(waiting) == 0,
          do: Map.delete(state.signals, subscription.ref),
          else: Map.put(state.signals, subscription.ref, waiting)

      %{state | watch: Map.delete(state.watch, subscription.monitor_ref), signals: signals}
    end)
  end

  defp info(request),
    do: %{name: request.name, mode: request.mode, client_id: client_id(request.client)}

  defp client_id(pid), do: pid |> :erlang.pid_to_list() |> List.to_string()

  # ---------------------------------------------------------------------------
  # The callback process
  # ---------------------------------------------------------------------------

  # The callback process gets the group leader of the requester at its
  # spawn: the lock manager has that group leader for the time of the
  # spawn. The link and the monitor start with the process: see "The stop
  # of the lock manager".
  defp spawn_holder(request, lock) do
    leader = Process.group_leader()
    Process.group_leader(self(), request.group_leader)
    manager = self()

    spawned =
      :erlang.spawn_opt(fn -> start_holder(holder(request, lock, manager)) end, [:link, :monitor])

    Process.group_leader(self(), leader)
    spawned
  end

  # The data of the callback process: `lock` is `nil` for a request with
  # `if_available` that is not grantable, and `manager` is the lock manager
  # that started it.
  defp holder(request, lock, manager) do
    request
    |> Map.take([:ref, :callback, :signal, :owner, :loop, :snapshot, :resolve, :reject])
    |> Map.merge(%{lock: lock, manager: manager})
  end

  defp start_holder(holder) do
    # The registration comes before the check of the lock manager: see
    # "The stop of the lock manager".
    {:ok, _owner} =
      Registry.register(
        LazyStream.registry(),
        {__MODULE__, holder.ref},
        {holder.resolve, holder.reject}
      )

    if Process.alive?(holder.manager) do
      # The callback process acts for the global object of the requester:
      # the same owner of its promises, and the same event loop.
      Web.Promise.put_owner(holder.owner)
      holder = %{holder | loop: EventLoop.start(holder.loop)}
      Snapshot.run(holder.snapshot, fn -> run(holder) end)
    end
  end

  # With no event loop, the callback runs at once.
  defp run(%{loop: nil} = holder), do: finish(holder, result(holder))

  # With an event loop, the callback runs in a task of the loop. The
  # process subscribes to the signal until the task starts.
  defp run(holder) do
    holder =
      case AbortSignal.subscribe(holder.signal) do
        {:ok, subscription} ->
          Map.merge(holder, %{subscription: subscription, aborted: false})

        {:error, :aborted} ->
          holder
          |> Map.merge(%{subscription: nil, aborted: false})
          |> signal_aborted(AbortSignal.__end_reason__(holder.signal))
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
        wait_task(signal_aborted(holder, AbortSignal.__end_reason__(holder.signal)))
    end
  end

  # The signal aborted before the task: the promise rejects at once, as the
  # Standard specifies.
  defp signal_aborted(holder, reason) do
    AbortSignal.unsubscribe(holder.subscription)
    holder.reject.(reason)
    %{holder | subscription: nil, aborted: true}
  end

  # The task of the lock: with an aborted signal, the lock is released and
  # the callback does not run. Else the callback runs, and the lock is
  # released when its result settles.
  defp run_task(%{aborted: true} = holder) do
    EventLoop.done(holder.loop)
    release(holder, nil)
  end

  defp run_task(holder) do
    AbortSignal.unsubscribe(holder.subscription)
    outcome = invoke(holder.callback, holder.lock)
    EventLoop.done(holder.loop)
    finish(holder, await(outcome))
  end

  # The outcome of the result of the callback releases the lock. With no
  # lock, the callback process settles the promise itself.
  defp finish(%{lock: nil} = holder, outcome) do
    Process.unlink(holder.manager)
    settle(holder, outcome)
  end

  defp finish(holder, outcome), do: release(holder, outcome)

  # The callback does not run any more: a stop of the lock manager does not
  # stop this process now. The release goes to the lock manager of the
  # registered name: after a stop, the new lock manager knows this process
  # from the registry. With no lock manager, the release has no effect.
  defp release(holder, outcome) do
    Process.unlink(holder.manager)

    case Process.whereis(__MODULE__) do
      # The lock manager stopped, and its supervisor did not start the new
      # lock manager yet.
      # coveralls-ignore-next-line
      nil -> :ok
      pid -> send(pid, {:release, holder.ref, outcome})
    end
  end

  defp result(holder), do: await(invoke(holder.callback, holder.lock))

  # The steps "invoke a callback function": an exception is a rejected
  # result.
  defp invoke(callback, argument) do
    {:fulfilled, if(is_function(callback, 1), do: callback.(argument), else: callback.())}
  catch
    kind, reason -> {:rejected, Exception.normalize(kind, reason, __STACKTRACE__)}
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
