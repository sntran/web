defmodule Web.Internal.PromiseCell do
  @moduledoc false

  # The state of a promise in a process of this library that runs its own
  # loop, for example the process of a `fetch` request: see
  # `Web.Dispatcher.HTTP`. Thus the promise and the work are one process,
  # and the outcome goes to the processes that await it with no other
  # process between them.
  #
  # The functions speak the protocol of the cell of `Web.Promise`: an await
  # sends `{:subscribe, ref}`, an inspect sends `{:peek, ref}`, the call that
  # makes a chained promise sends `:web_promise_handled`, and a process that
  # needs only the settlement sends `{:subscribe, ref, :settled}`. They keep
  # the state in the process dictionary of the process, thus each receive of
  # the process can give its messages to `handle/1`.
  #
  # The rules are the rules of `Web.Promise`: a pending promise stops when
  # its owner stops, and a settled promise keeps its outcome for the linger
  # time after its first delivery. The process can continue after that time
  # for its other work. A rejection that no code handled is reported when
  # the owner stops: see `Web.Internal.Report.rejection/3`.
  #
  # ## The task of the outcome
  #
  # The Fetch Standard settles the promise of `fetch()` in a task: the step
  # "processResponse" is a fetch task that the network queues on the event
  # loop of the global object of the caller. Thus a script that calls
  # `fetch()` and then aborts the signal always aborts first. With the event
  # loop of a host (see `Web.Internal.EventLoop`), `settle_in_task/1` keeps
  # the outcome in a task: the process is the engine of this one task. The
  # outcome goes to the promise when the event loop runs the task, in
  # `handle/1`. An abort before the task settles the promise at once with
  # `settle/1`: the task then has no effect, as a second outcome has none.
  # With no event loop, `settle_in_task/1` settles at once, with no message.
  #
  # The process monitors the event loop while the task waits. When the
  # event loop stops, no task can run: the promise acts as for the stop of
  # its owner. When the owner stops while the task waits, the promise is
  # pending: the process stops, and its task ends with no outcome.

  alias Web.Internal.EventLoop
  alias Web.Internal.Report

  @key {__MODULE__, :cell}

  @doc """
  Starts the promise of the calling process. Returns its struct. `host` is
  the host of the global object of the owner (see
  `Web.Internal.EventLoop.host/0`): it gets the report of a rejection that
  no code handled.
  """
  @spec start(pid(), Web.Internal.EventLoop.host() | nil) :: Web.Promise.t()
  def start(owner, host) do
    Process.put(@key, %{
      owner: owner,
      owner_monitor: Process.monitor(owner),
      token: make_ref(),
      status: :pending,
      # The stack of a rejection, or `nil`: see `put_stack/1`.
      stack: nil,
      # The references that get the outcome: `ref`, or `{ref, :stack}`.
      waiters: [],
      # The references that get the settlement, and not the outcome: see
      # `Web.Promise.__watch__/1`.
      watchers: [],
      expiry_started?: false,
      # A delivery of the outcome, or a waiter, handles the promise.
      handled?: false,
      host: host,
      # The linger time ended, or the owner stopped, while the process did
      # its other work: see `linger/0`.
      done?: false,
      # The event loop of the task of the outcome, until the task runs: see
      # `settle_in_task/1`.
      loop: nil
    })

    promise(self())
  end

  @doc "The promise of a process that runs `start/1`."
  @spec promise(pid()) :: Web.Promise.t()
  def promise(pid), do: %Web.Promise{pid: pid}

  @doc """
  Keeps the stacktrace of an exception for a rejection of the promise: see
  "The place of an exception" in `Web.Promise`. Call it before the
  settlement.
  """
  @spec put_stack(Exception.stacktrace()) :: :ok
  def put_stack(stack) do
    Process.put(@key, %{Process.get(@key) | stack: stack})
    :ok
  end

  @doc """
  Settles the promise, and gives the outcome to each process that awaits.
  A second outcome has no effect.
  """
  @spec settle(Web.Promise.outcome()) :: :ok
  def settle(outcome) do
    case Process.get(@key) do
      %{status: :pending, waiters: waiters} = cell ->
        # The look at the owner comes before the messages, as in
        # `Web.Promise`: a process that gets one can stop the owner at once.
        handled? = handled?(cell, outcome)
        for waiter <- waiters, do: deliver(waiter, outcome, cell.stack)
        for ref <- cell.watchers, do: deliver(ref, :settled)
        cell = %{cell | status: outcome, waiters: [], watchers: [], handled?: handled?}
        Process.put(@key, start_expiry(cell, waiters != []))
        :ok

      _settled ->
        :ok
    end
  end

  @doc """
  Settles the promise in a task of the event loop of the host: the steps
  "queue a fetch task". The process sends message 1 of the protocol of
  `Web.Internal.EventLoop`, and `handle/1` settles the promise when the
  event loop runs the task. With no event loop, the promise settles at once.
  """
  @spec settle_in_task(Web.Promise.outcome()) :: :ok
  def settle_in_task(outcome) do
    case Process.get(@key) do
      %{status: :pending, host: {_loop, _fire} = host, loop: nil} = cell ->
        loop = host |> EventLoop.start() |> EventLoop.queue(outcome)
        Process.put(@key, %{cell | loop: loop})
        :ok

      _no_event_loop ->
        settle(outcome)
    end
  end

  @doc "Tells if the promise is pending while its task waits for the event loop."
  @spec queued?() :: boolean()
  def queued?, do: match?(%{status: :pending, loop: %EventLoop{}}, Process.get(@key))

  @doc """
  Handles a message of the promise. Returns `:handled`,
  `{:owner_down, reason}`, `:expired` at the end of the linger time, or
  `:unknown` for each other message.
  """
  @spec handle(term()) :: :handled | {:owner_down, term()} | :expired | :unknown
  def handle(message) do
    cell = Process.get(@key)

    case message do
      {:subscribe, ref} when is_reference(ref) ->
        subscribe(cell, ref)
        :handled

      # A subscription for the outcome with the stack of a rejection.
      {:subscribe, ref, :stack} when is_reference(ref) ->
        subscribe(cell, {ref, :stack})
        :handled

      {:subscribe, ref, :settled} when is_reference(ref) ->
        watch(cell, ref)
        :handled

      {:peek, ref} when is_reference(ref) ->
        deliver(ref, public_status(cell.status))
        :handled

      :web_promise_handled ->
        Process.put(@key, %{cell | handled?: true})
        :handled

      {:DOWN, monitor, :process, _owner, reason} when monitor == cell.owner_monitor ->
        Process.put(@key, %{cell | owner_monitor: nil, done?: true})
        report_unhandled(cell)
        {:owner_down, reason}

      {:expire, token} when token == cell.token ->
        Process.put(@key, %{cell | done?: true})
        :expired

      _other ->
        task_message(cell, message)
    end
  end

  # The messages of the task of the outcome while it waits: see "The task of
  # the outcome".
  defp task_message(%{loop: %EventLoop{monitor: monitor}} = cell, message) do
    case message do
      {:web_run_task, ref} when is_reference(ref) ->
        run_task(cell, ref)
        :handled

      # The event loop stopped before the task.
      {:DOWN, ^monitor, :process, _loop, reason} ->
        Process.put(@key, %{cell | done?: true})
        report_unhandled(cell)
        {:owner_down, reason}

      _other ->
        :unknown
    end
  end

  defp task_message(_cell, _message), do: :unknown

  # The event loop runs the task: message 2. The promise settles, unless an
  # abort settled it before. The task queues no other task: message 3 has
  # the count 0.
  defp run_task(cell, ref) do
    {outcome, loop} = EventLoop.take(cell.loop, ref)
    Process.demonitor(loop.monitor, [:flush])
    Process.put(@key, %{cell | loop: nil})
    settle(outcome)
    _loop = EventLoop.done(loop)
    :ok
  end

  @doc """
  Keeps the outcome for the processes that await it, until the end of the
  linger time or the end of the owner, and then the process stops.

  The process first lets the other processes run: a process that awaits
  the outcome gets it at once. Then it hibernates: the VM makes its memory
  as small as its data. Thus a process that had a large heap for its work
  does not keep that heap for the linger time.
  """
  @spec linger() :: no_return()
  def linger do
    if Process.get(@key).done?, do: exit(:normal)
    :erlang.yield()
    Process.flag(:min_heap_size, 233)
    wait()
  end

  @doc false
  def wait, do: :erlang.hibernate(__MODULE__, :wake, [])

  @doc false
  def wake do
    receive do
      message ->
        case handle(message) do
          :handled -> wait()
          :unknown -> wait()
          _expired_or_owner_down -> exit(:normal)
        end
    end
  end

  defp subscribe(%{status: :pending} = cell, waiter) do
    Process.put(@key, %{cell | waiters: [waiter | cell.waiters], handled?: true})
  end

  defp subscribe(cell, waiter) do
    deliver(waiter, cell.status, cell.stack)
    Process.put(@key, start_expiry(%{cell | handled?: true}, true))
  end

  # A watcher does not handle the promise, and it does not start the linger
  # time.
  defp watch(%{status: :pending} = cell, ref),
    do: Process.put(@key, %{cell | watchers: [ref | cell.watchers]})

  defp watch(_cell, ref), do: deliver(ref, :settled)

  # A rejection after the stop of the owner has no report, as in
  # `Web.Promise`.
  defp handled?(%{handled?: true}, _outcome), do: true
  defp handled?(cell, {:rejected, _reason}), do: not Process.alive?(cell.owner)
  defp handled?(_cell, _fulfilled), do: false

  # After the end of the owner, no code can handle the promise.
  defp report_unhandled(%{status: {:rejected, reason}, handled?: false, host: host}),
    do: Report.rejection(promise(self()), reason, host)

  defp report_unhandled(_cell), do: :ok

  defp deliver({ref, :stack}, outcome, stack),
    do: send(ref, {:web_promise, ref, outcome, stack})

  defp deliver(ref, outcome, _stack), do: deliver(ref, outcome)
  defp deliver(ref, outcome), do: send(ref, {:web_promise, ref, outcome})

  defp public_status(:pending), do: :pending
  defp public_status(outcome), do: outcome

  defp start_expiry(%{expiry_started?: false} = cell, true) do
    case Web.Promise.default_linger() do
      :infinity ->
        cell

      linger ->
        Process.send_after(self(), {:expire, cell.token}, linger)
        %{cell | expiry_started?: true}
    end
  end

  defp start_expiry(cell, _delivered?), do: cell
end
