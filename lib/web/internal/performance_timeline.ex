defmodule Web.Internal.PerformanceTimeline do
  @moduledoc false

  # The performance timeline of one global object, and the steps of the
  # Performance Timeline Standard for its observers, and of the Resource
  # Timing Standard for its resource timing buffer. The specifications are
  # `tla/PerformanceObserver.tla` and `tla/ResourceTiming.tla`.
  #
  # ## The global object
  #
  # The Standards give each global object a performance entry buffer and a
  # list of registered performance observers. In the library a process is a
  # global object. A process with no observer keeps its buffer in its
  # process dictionary: a mark then costs no message.
  #
  # The callback of an observer runs with the relevant global object of the
  # observer: a mark of the callback is an entry of that global object, and
  # its observers get the entry. The callback runs in a different process,
  # and a process cannot change the process dictionary of a different
  # process. Thus the first observer of a global object moves the buffer of
  # the global object to an ETS table of a server, the timeline server. From
  # then on, each process that acts for the global object writes its
  # entries to the table: the process of the global object, and the
  # callback process.
  #
  # ## The table and the reads
  #
  # The table is an `ordered_set`: a row is `{key, entry, writer}`. The key
  # comes from `:erlang.unique_integer([:monotonic])`, thus the rows are in
  # the sequence in which the processes made the entries. A process writes
  # the table itself, and no read or write waits for a message.
  #
  #   * The process of the global object also keeps its buffer in its
  #     process dictionary, as a process with no observer does. Its reads
  #     use that copy. A write of a different process to the table adds one
  #     to a counter (`:atomics`). The process reads the table again when
  #     the counter is not the counter of its copy: it reads the counter
  #     first, then the table.
  #   * A different process that acts for the global object reads the
  #     table.
  #
  # Thus a read sees each earlier write of the same process.
  #
  # ## The server
  #
  # The server owns the table. It keeps the list of registered performance
  # observers, and the state of each observer of the global object: its
  # callback, its observer buffer, its observer type, and its flag
  # "requires dropped entries". It never runs the code of a user, thus it
  # always answers.
  #
  # A process that adds an entry to the table sends it to the server, and
  # does not wait. The server does the observer part of "queue a
  # PerformanceEntry": the interested observers get the entry. The server
  # keeps the key of the last entry that it got from each process: an entry
  # of a process with a larger key is on its way. A buffered
  # `observe(options)` copies only the entries that the server got. Thus an
  # entry gets to an observer one time: from the buffer, or from the queue,
  # not from the two. The messages from one process arrive in their
  # sequence: a call of the observer (for example `take_records/1`) comes
  # after the earlier entries of the same process.
  #
  # ## The task
  #
  # The global object has one flag "performance observer task queued", and
  # one callback process. The callback process runs one task at a time: it
  # is a `Web.Internal.EventTarget.Runner`. It starts with the first
  # observer or the first task: a global object that only fetches has no
  # callback process. The server sends a task when the
  # flag goes up and the callback process has no task. The task sets the
  # flag down when it starts (step 1 of the task), then takes the observer
  # buffer of each registered observer, one after the other, and invokes
  # the callbacks. At its end it tells the server. A flag that went up
  # during the task gives the next task then. Thus the mailbox of the
  # callback process has no task while a callback runs: a process that
  # examines the processes at rest, as the runner of WPT does, sees the
  # callback process at rest while a callback waits.
  #
  # ## Resource Timing
  #
  # A fetch starts in a process of the global object, but its entry comes
  # from the process of the request, at the end of the body. The resource
  # timing buffer of each global object is a table of
  # `Web.Internal.ResourceTimingBuffer` that the global object owns: the
  # process of the request writes the entry itself, with no message, and a
  # fetch starts no process. The buffer is not in the table of the server,
  # thus a global object with no server has a buffer too.
  #
  # When the global object had a server at the place of the entry, the
  # process of the request also sends the entry to the server, and does not
  # wait: the server does the steps "queue a PerformanceEntry" for the
  # observers. When the buffer is full, or the flag "resource timing buffer
  # full event pending" is up, the process sends the entry to the server,
  # which does the steps "add a PerformanceResourceTiming entry" when the
  # entry comes: the secondary buffer, the flag, and the task. The server
  # keeps the secondary buffer, and only the server sets the flag.
  #
  # The task "fire a buffer full event" runs in the callback process, as
  # the tasks of the observers do, in the sequence of the tasks: the
  # performance timeline task source. Its listeners thus run with the
  # global object. The listeners of the `Performance` object are in a store
  # of the server, which starts at the first listener (see
  # `Web.Internal.EventTarget.Store`).
  #
  # ## The lifetime
  #
  # The server monitors its global object, and stops when it stops. The
  # table goes away with the server: a later read gives no entry, and a
  # later write has no effect. The callback process then drops the task that
  # it did not start. A callback that runs completes, but its calls of the
  # server have no effect.

  use GenServer, restart: :temporary

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Runner
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.Report
  alias Web.Internal.ResourceTiming
  alias Web.Internal.ResourceTimingBuffer
  alias Web.PerformanceObserver
  alias Web.PerformanceObserverEntryList

  # The frozen array of supported entry types: the types of the entries
  # that the library makes, in alphabetical order.
  @supported_entry_types ["mark", "measure", "resource"]

  # The timeline of the global object for which the process acts, and the
  # role of the process: `:own` for the process of the global object,
  # `:other` for a different process.
  @server_key {__MODULE__, :server}
  # The performance entry buffer of a process with no server, or the copy
  # of the process of the global object, with the last entry first.
  @entries_key {__MODULE__, :entries}
  # The counter of the writes of the other processes when the process of
  # the global object made its copy.
  @version_key {__MODULE__, :version}

  @type entry :: Web.Performance.entry()

  @typedoc """
  The server, the table, the counter of the writes of the other
  processes, and the resource timing buffer of a global object with an
  observer.
  """
  @type timeline :: {pid(), :ets.table(), :atomics.atomics_ref(), pid()}

  @spec supported_entry_types() :: [String.t()]
  def supported_entry_types, do: @supported_entry_types

  # ---------------------------------------------------------------------------
  # The buffer of the global object of the calling process
  # ---------------------------------------------------------------------------

  @doc """
  The steps "queue a PerformanceEntry", and "add entry to the performance
  entry buffer", for a mark and a measure. The registry gives "mark" and
  "measure" no buffer limit: each entry goes to the buffer. A global object
  with no server has no observer.
  """
  @spec put(entry()) :: :ok
  def put(entry) do
    case Process.get(@server_key) do
      nil ->
        push(entry)

      {timeline, :own} ->
        write(timeline, entry)
        push(entry)

      {timeline, :other} ->
        write(timeline, entry)
        changed(timeline)
    end
  end

  @doc """
  The performance entry buffer: the marks and the measures, in the
  sequence in which the entries came, then the resource timing buffer.
  """
  @spec entries() :: [entry()]
  def entries do
    entries =
      case Process.get(@server_key) do
        nil ->
          @entries_key |> Process.get([]) |> Enum.reverse()

        {timeline, :own} ->
          timeline |> own_copy() |> Enum.reverse()

        {{_server, table, _counter, _resources}, :other} ->
          select(table, [{{:_, :"$1", :_}, [], [:"$1"]}])
      end

    entries ++ Enum.map(ResourceTimingBuffer.entries(resources(false)), &ResourceTiming.entry/1)
  end

  @doc """
  Removes the entries of the type, and with the name when it is not `nil`:
  the steps of `clearMarks()` and `clearMeasures()`.
  """
  @spec clear(String.t(), String.t() | nil) :: :ok
  def clear(type, name) do
    case Process.get(@server_key) do
      nil ->
        remove_own(type, name)

      {{_server, table, _counter, _resources}, :own} ->
        delete(table, type, name)
        remove_own(type, name)

      {{_server, table, _counter, _resources} = timeline, :other} ->
        delete(table, type, name)
        changed(timeline)
    end
  end

  @doc """
  The start time of the mark that the global object made last with the
  name, or `nil`: the steps "convert a mark to a timestamp".
  """
  @spec last_mark(String.t()) :: float() | nil
  def last_mark(name) do
    case Process.get(@server_key) do
      nil -> find_mark(Process.get(@entries_key, []), name)
      {timeline, :own} -> timeline |> own_copy() |> find_mark(name)
      {{_server, table, _counter, _resources}, :other} -> last_mark_in(table, name)
    end
  end

  @doc """
  The steps of `clearResourceTimings()`: the resource timing buffer has no
  entry, and its current size is 0.
  """
  @spec clear_resources() :: :ok
  def clear_resources, do: ResourceTimingBuffer.clear(resources(false))

  @doc """
  The steps of `setResourceTimingBufferSize(maxSize)`: the new size limit.
  No entry goes away, and no process starts.
  """
  @spec resource_limit(non_neg_integer()) :: :ok
  def resource_limit(max_size),
    do: ResourceTimingBuffer.set_limit(resources(true), max_size)

  @doc """
  The resource timing buffer of the global object of the calling process:
  the buffer of the process itself, or of the global object for which it
  acts. With `create` true, a process with no buffer makes it, else it
  gets `nil`. See `Web.Internal.ResourceTimingBuffer`.
  """
  @spec resources(boolean()) :: ResourceTimingBuffer.t() | nil
  def resources(create) do
    case Process.get(@server_key) do
      {{_server, _table, _counter, resources}, :other} -> resources
      _none_or_own -> ResourceTimingBuffer.own(create)
    end
  end

  @doc """
  The store of the listeners of the `Performance` object of the global
  object. With `start: false`, a global object with no server or no store
  gives `nil`.
  """
  @spec store(keyword()) :: pid() | nil
  def store(options \\ []) do
    case {Process.get(@server_key), Keyword.get(options, :start, true)} do
      {nil, false} ->
        nil

      {nil, true} ->
        {server, _table, _counter, _resources} = share()
        call(server, {:store, true}, nil)

      {{{server, _table, _counter, _resources}, _role}, start} ->
        call(server, {:store, start}, nil)
    end
  end

  defp push(entry) do
    _previous = Process.put(@entries_key, [entry | Process.get(@entries_key, [])])
    :ok
  end

  defp remove_own(type, name) do
    _previous = Process.put(@entries_key, remove(Process.get(@entries_key, []), type, name))
    :ok
  end

  # The copy of the process of the global object. A write of a different
  # process changed the counter: the process reads the counter, then the
  # table. A later write then changes the counter again.
  defp own_copy({_server, table, counter, _global}) do
    version = :atomics.get(counter, 1)

    if Process.get(@version_key) == version do
      Process.get(@entries_key, [])
    else
      entries = table |> select([{{:_, :"$1", :_}, [], [:"$1"]}]) |> Enum.reverse()
      _previous = Process.put(@entries_key, entries)
      _previous = Process.put(@version_key, version)
      entries
    end
  end

  # The entry goes to the table, then to the server, which does the steps
  # for the observers.
  defp write({server, table, _counter, _resources}, entry) do
    key = :erlang.unique_integer([:monotonic])
    true = :ets.insert(table, {key, entry, self()})
    GenServer.cast(server, {:queue, self(), key, entry})
  rescue
    # The table went away with its server.
    ArgumentError -> :ok
  end

  # A different process changed the table.
  defp changed({_server, _table, counter, _global}), do: :atomics.add(counter, 1, 1)

  defp select(table, spec) do
    :ets.select(table, spec)
  rescue
    ArgumentError -> []
  end

  defp delete(table, type, name) do
    pattern = if name == nil, do: %{entry_type: type}, else: %{entry_type: type, name: name}
    _count = :ets.select_delete(table, [{{:_, pattern, :_}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The table is in the sequence of the entries: the search starts at the
  # end.
  defp last_mark_in(table, name) do
    previous_mark(table, :ets.last(table), name)
  rescue
    ArgumentError -> nil
  end

  defp previous_mark(_table, :"$end_of_table", _name), do: nil

  defp previous_mark(table, key, name) do
    case :ets.lookup(table, key) do
      [{_key, %Web.Performance.Mark{name: ^name, start_time: start_time}, _writer}] -> start_time
      _other -> previous_mark(table, :ets.prev(table, key), name)
    end
  end

  # The list has the last entry first.
  defp find_mark(entries, name) do
    Enum.find_value(entries, fn
      %Web.Performance.Mark{name: ^name, start_time: start_time} -> start_time
      _other -> nil
    end)
  end

  defp remove(entries, type, name) do
    Enum.reject(entries, &(&1.entry_type == type and (name == nil or &1.name == name)))
  end

  # ---------------------------------------------------------------------------
  # The global object
  # ---------------------------------------------------------------------------

  @doc """
  The timeline of the global object of the calling process. The function
  starts the server when the global object has none: the buffer of the
  process goes to the table of the server, and stays as the copy of the
  process.
  """
  @spec share() :: timeline()
  def share do
    case Process.get(@server_key) do
      nil ->
        # The buffer of the process stays as its copy.
        entries = Process.get(@entries_key, [])
        ref = make_ref()
        resources = ResourceTimingBuffer.own(true)
        init = {self(), ref, Enum.reverse(entries), resources}
        {:ok, server} = GenServer.start(__MODULE__, init)

        # The server sends the timeline before the end of its start.
        timeline =
          receive do
            {^ref, {^server, _table, _counter, _resources} = timeline} -> timeline
          end

        _previous = Process.put(@version_key, 0)
        _previous = Process.put(@server_key, {timeline, :own})
        timeline

      {timeline, _role} ->
        timeline
    end
  end

  @doc """
  The timeline of the global object of the calling process when the global
  object has a server, or `nil`. A process that acts for the global object
  enters it with `enter/1`, as a callback of a timer does.
  """
  @spec timeline() :: timeline() | nil
  def timeline do
    case Process.get(@server_key) do
      {timeline, _role} -> timeline
      nil -> nil
    end
  end

  @doc """
  The calling process acts for the global object of `timeline` from now on:
  the callback process of the global object, or a process of a test that
  plays the role of one page of JavaScript.
  """
  @spec enter(timeline()) :: :ok
  def enter({server, _table, _counter, _resources} = timeline) when is_pid(server) do
    _previous = Process.put(@server_key, {timeline, :other})
    :ok
  end

  @doc """
  Makes an observer of the global object of the calling process, as the
  constructor `new PerformanceObserver(callback)`. The observer stops with
  the global object.
  """
  @spec new_observer(PerformanceObserver.callback()) :: PerformanceObserver.t()
  def new_observer(callback) do
    {server, _table, _counter, _resources} = share()
    token = make_ref()
    _reply = call(server, {:new_observer, token, callback}, :closed)
    %PerformanceObserver{address: server, token: token}
  end

  # A call of a server that stopped gives `default`.
  defp call(server, request, default) do
    GenServer.call(server, request, :infinity)
  catch
    :exit, _reason -> default
  end

  # ---------------------------------------------------------------------------
  # The task, in the callback process
  # ---------------------------------------------------------------------------

  @doc false
  # The task of "queue the PerformanceObserver task", in the callback
  # process. The task gives no event to the runner.
  def run_task({server, _table, _counter, _resources} = timeline) do
    :ok = enter(timeline)

    # Steps 1 and 2: the server sets the flag down, and gives a copy of the
    # list of registered performance observers.
    for {token, callback} <- call(server, :begin_task, []) do
      notify(server, token, callback)
    end

    nil
  after
    # The end of the task is a call: when the callback process takes its
    # next message, the server has sent the next task.
    _reply = call(server, :task_done, :ok)
  end

  # Step 3, for one registered observer. With no entries, the steps go to
  # the next observer: the text of the Standard says "return", but an empty
  # buffer of one observer does not stop the callbacks of the others.
  defp notify(server, token, callback) do
    case call(server, {:take_buffer, token}, :empty) do
      {:ok, entries, options} ->
        observer = %PerformanceObserver{address: server, token: token}
        list = %PerformanceObserverEntryList{entries: entries}
        invoke(callback, [list, observer, options])

      :empty ->
        :ok
    end
  end

  # The callback gets as many of the arguments as its arity. The steps
  # "invoke" with "report": an exception goes to the log.
  defp invoke(callback, arguments) do
    {:arity, arity} = Function.info(callback, :arity)
    apply(callback, Enum.take(arguments, arity))
  catch
    kind, reason ->
      context = "The callback of a PerformanceObserver failed."
      Report.exception(kind, reason, __STACKTRACE__, context)
  end

  @doc false
  # The task "fire a buffer full event" of the Resource Timing Standard, in
  # the callback process. The task gives no event to the runner: it fires
  # its events itself, at the `Performance` object.
  def run_buffer_full({server, _table, _counter, _resources} = timeline) do
    :ok = enter(timeline)
    buffer_full(server)
    nil
  after
    _reply = call(server, :task_done, :ok)
  end

  # One round of the loop "while resource timing secondary buffer is not
  # empty". The server takes "number of excess entries before" and "can
  # add resource timing entry", and then copies the secondary buffer and
  # compares the sizes. An empty secondary buffer ends the task: the server
  # sets the flag down in the same step, thus no entry stays in the
  # secondary buffer with the flag down.
  defp buffer_full(server) do
    case call(server, :begin_buffer_full, :done) do
      :done ->
        :ok

      {before, can_add?, store} ->
        # The steps "fire an event": the event is trusted.
        if not can_add? do
          event = Web.Event.__create__("resourcetimingbufferfull")
          Dispatch.dispatch(Web.Performance.__target__(), event, store, trusted: true)
        end

        case call(server, {:copy_secondary, before}, :done) do
          :again -> buffer_full(server)
          :done -> :ok
        end
    end
  end

  # ---------------------------------------------------------------------------
  # The server
  # ---------------------------------------------------------------------------

  @impl true
  def init({global, ref, entries, resources}) do
    Process.flag(:message_queue_data, :off_heap)
    gate = :atomics.new(1, signed: false)

    # The performance entry buffer. The earlier entries of the process had
    # their steps "queue a PerformanceEntry": they have no writer.
    table = :ets.new(__MODULE__, [:ordered_set, :public])

    for entry <- entries,
        do: :ets.insert(table, {:erlang.unique_integer([:monotonic]), entry, nil})

    counter = :atomics.new(1, signed: false)
    :ok = ResourceTimingBuffer.attach(resources, self())
    send(global, {ref, {self(), table, counter, resources}})

    {:ok,
     %{
       global: global,
       monitor: Process.monitor(global),
       table: table,
       counter: counter,
       # The resource timing buffer: see `Web.Internal.ResourceTimingBuffer`.
       resources: resources,
       # The key of the last entry that the server got from each process.
       queued: %{},
       # The state of each observer, by its token.
       observers: %{},
       # The list of registered performance observers: the token and the
       # options list of each, in the sequence of their registration.
       registered: [],
       # The flag "performance observer task queued" of the global object.
       task_queued: false,
       # The tasks of the performance timeline task source that wait for the
       # callback process, in their sequence: `:observer` or `:buffer_full`.
       tasks: :queue.new(),
       # The callback process has a task.
       task_running: false,
       # The callback process, or `nil` before the first observer or task.
       runner: nil,
       gate: gate,
       # The flag "resource timing buffer full event pending" (the copy of
       # the server: only the server sets it), and the secondary buffer and
       # its current size. The buffer is in the tables of
       # `Web.Internal.ResourceTimingBuffer`.
       resource: %{pending: false, secondary: :queue.new(), secondary_size: 0},
       # The store of the listeners of the `Performance` object.
       store: nil
     }}
  end

  @impl true
  def handle_cast({:queue, writer, key, entry}, state) do
    state = queue_entry(state, entry)
    {:noreply, %{state | queued: Map.put(state.queued, writer, key)}}
  end

  # An entry in the resource timing buffer, from the process of the
  # request: the observers get it.
  def handle_cast({:queue_resource, key, record}, state) do
    state = queue_entry(state, ResourceTiming.entry(record))
    :ok = ResourceTimingBuffer.received(state.resources, key)
    {:noreply, state}
  end

  # An entry that the process of the request did not add: the buffer was
  # full, or the flag was up.
  def handle_cast({:resource, record}, state) do
    {:noreply, state |> queue_entry(ResourceTiming.entry(record)) |> add_resource_entry(record)}
  end

  @impl true
  def handle_call({:new_observer, token, callback}, _from, state) do
    observer = %{
      callback: callback,
      # The observer buffer, with the last entry first.
      buffer: [],
      observer_type: :undefined,
      requires_dropped_entries: false
    }

    state = start_runner(state)
    {:reply, :ok, %{state | observers: Map.put(state.observers, token, observer)}}
  end

  def handle_call(:begin_task, _from, state) do
    notify_list =
      for {token, _options} <- state.registered, do: {token, state.observers[token].callback}

    {:reply, notify_list, %{state | task_queued: false}}
  end

  def handle_call({:take_buffer, token}, _from, state), do: take_buffer(state, token)

  def handle_call(:task_done, _from, state) do
    {:reply, :ok, send_task(%{state | task_running: false})}
  end

  def handle_call({:store, start}, _from, state) do
    case state do
      %{store: nil} when start ->
        store = Store.start(state.global, :with_owner)
        {:reply, store, %{state | store: store}}

      %{store: store} ->
        {:reply, store, state}
    end
  end

  def handle_call(:begin_buffer_full, _from, %{resource: resource} = state) do
    if resource.secondary_size == 0 do
      {:reply, :done, set_pending(state, false)}
    else
      can_add? = ResourceTimingBuffer.can_add?(state.resources)
      {:reply, {resource.secondary_size, can_add?, state.store}, state}
    end
  end

  def handle_call({:copy_secondary, before}, _from, state) do
    state = copy_secondary(state)

    # "If number of excess entries before is lower than or equals number of
    # excess entries after": the secondary buffer is dropped.
    if before <= state.resource.secondary_size do
      state = put_resource(state, secondary: :queue.new(), secondary_size: 0)
      {:reply, :done, set_pending(state, false)}
    else
      {:reply, :again, state}
    end
  end

  def handle_call({token, request}, _from, state) when is_reference(token) do
    case state.observers do
      %{^token => observer} -> request(request, token, observer, state)
      _unknown -> {:reply, {:error, :detached}, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{monitor: ref} = state) do
    {:stop, :normal, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The callback process drops each task that it did not start. A callback
  # that runs now completes.
  @impl true
  def terminate(_reason, state) do
    :atomics.put(state.gate, 1, 1)
    if state.runner, do: Runner.stop(state.runner, state.gate)
  end

  # ---------------------------------------------------------------------------
  # The steps of the Standard
  # ---------------------------------------------------------------------------

  # The steps "queue a PerformanceEntry" for the observers: each registered
  # observer whose options list has the type of the entry gets it. A mark
  # or a measure is in the table already, and a resource entry goes to the
  # resource timing buffer after this step. The steps "should add entry"
  # return true for each type of the library. A task with no entry in a
  # buffer does nothing, thus only an interested observer queues the task.
  defp queue_entry(state, entry) do
    interested =
      for {token, options} <- state.registered,
          Enum.any?(options, &observes?(&1, entry.entry_type)),
          do: token

    observers =
      Enum.reduce(interested, state.observers, fn token, observers ->
        Map.update!(observers, token, &%{&1 | buffer: [entry | &1.buffer]})
      end)

    state = %{state | observers: observers}
    if interested == [], do: state, else: queue_task(state)
  end

  defp observes?(%{entry_types: types}, type), do: type in types
  defp observes?(%{type: observed}, type), do: observed == type

  # The steps "queue the PerformanceObserver task".
  defp queue_task(%{task_queued: true} = state), do: state

  defp queue_task(state) do
    send_task(%{state | task_queued: true, tasks: :queue.in(:observer, state.tasks)})
  end

  # The step "queue a task on the performance timeline task source to run
  # fire a buffer full event".
  defp queue_buffer_full(state) do
    send_task(%{state | tasks: :queue.in(:buffer_full, state.tasks)})
  end

  # The callback process of the global object.
  defp start_runner(%{runner: nil} = state) do
    {:ok, runner} = Runner.start_link(state.gate)
    %{state | runner: runner}
  end

  defp start_runner(state), do: state

  # The next task goes to the callback process when it has no task. It runs
  # in the empty context, as the AsyncContext proposal specifies for the
  # callbacks of an observer.
  defp send_task(%{task_running: false} = state) do
    case :queue.out(state.tasks) do
      {{:value, task}, tasks} ->
        function = if task == :observer, do: :run_task, else: :run_buffer_full

        state = start_runner(state)

        Runner.run_task(state.runner, state.gate, %{
          build: {__MODULE__, function, [timeline(state)]},
          snapshot: %Snapshot{},
          target: nil,
          store: nil
        })

        %{state | tasks: tasks, task_running: true}

      {:empty, _tasks} ->
        state
    end
  end

  defp send_task(state), do: state

  # The steps "add a PerformanceResourceTiming entry", when the entry comes
  # to the server. An entry that does not go to the buffer adds one to the
  # dropped entries count, as the steps "determine if a performance entry
  # buffer is full" do for the tuple of "resource": its observers see the
  # count before the task drops the entry. The browsers count the same
  # way.
  #
  # With no listener and no task of the callback process, the server does
  # the buffer full task at once, in the same step: the event has no
  # listener, the buffer stays full, and the entry goes away. No task can
  # run before that task. Thus a process that fetches many times, and has
  # no listener, starts no task for each entry. A global object with no
  # server does the same in the process of the request: see
  # `Web.Internal.ResourceTimingBuffer`.
  defp add_resource_entry(%{resource: resource} = state, record) do
    cond do
      not resource.pending and ResourceTimingBuffer.add_server(state.resources, record) ->
        state

      state.store == nil and not state.task_running and :queue.is_empty(state.tasks) ->
        :ok = ResourceTimingBuffer.drop(state.resources)
        state

      true ->
        :ok = ResourceTimingBuffer.drop(state.resources)

        state =
          put_resource(state,
            secondary: :queue.in(record, resource.secondary),
            secondary_size: resource.secondary_size + 1
          )

        if resource.pending, do: state, else: state |> set_pending(true) |> queue_buffer_full()
    end
  end

  # The flag "resource timing buffer full event pending": the copy of the
  # server, and the row that the processes of the requests read.
  defp set_pending(state, pending) do
    :ok = ResourceTimingBuffer.set_pending(state.resources, pending)
    put_resource(state, pending: pending)
  end

  # The steps "copy secondary buffer": the oldest entries go to the buffer
  # while it can take them.
  defp copy_secondary(%{resource: resource} = state) do
    count = ResourceTimingBuffer.copy(state.resources, :queue.to_list(resource.secondary))
    {_copied, rest} = :queue.split(count, resource.secondary)
    put_resource(state, secondary: rest, secondary_size: resource.secondary_size - count)
  end

  defp put_resource(state, changes),
    do: %{state | resource: Map.merge(state.resource, Map.new(changes))}

  # Step 3 of the task, for one observer: a copy of its observer buffer,
  # and the options of the callback. The registry gives "mark" and
  # "measure" an infinite maxBufferSize: their dropped entries count is 0.
  defp take_buffer(state, token) do
    case state.observers do
      %{^token => %{buffer: [_ | _] = buffer} = observer} ->
        options =
          if observer.requires_dropped_entries,
            do: %{dropped_entries_count: dropped_count(state, token)},
            else: %{}

        observer = %{observer | buffer: [], requires_dropped_entries: false}
        state = %{state | observers: Map.put(state.observers, token, observer)}
        {:reply, {:ok, Enum.reverse(buffer), options}, state}

      _empty ->
        {:reply, :empty, state}
    end
  end

  # Step 3.6 of the task: the sum of the dropped entries counts of the
  # types of the options list of the observer.
  defp dropped_count(state, token) do
    types =
      for {^token, options} <- state.registered,
          option <- options,
          type <- Map.get(option, :entry_types) || [option.type],
          do: type

    if "resource" in types, do: ResourceTimingBuffer.dropped(state.resources), else: 0
  end

  # The steps 4 to 7 of `observe(options)`.
  defp request({:observe, request}, token, observer, state) do
    case observer_type(observer.observer_type, request) do
      {:ok, observer_type} ->
        observer = %{observer | observer_type: observer_type, requires_dropped_entries: true}
        state = %{state | observers: Map.put(state.observers, token, observer)}
        register(state, token, request)

      :error ->
        {:reply, :invalid_modification, state}
    end
  end

  # The steps of `disconnect()`: the observer leaves the list of registered
  # performance observers, and its buffer and its options list are empty.
  defp request(:disconnect, token, observer, state) do
    {:reply, :ok,
     %{
       state
       | registered: List.keydelete(state.registered, token, 0),
         observers: Map.put(state.observers, token, %{observer | buffer: []})
     }}
  end

  # The steps of `takeRecords()`.
  defp request(:take_records, token, observer, state) do
    observers = Map.put(state.observers, token, %{observer | buffer: []})
    {:reply, {:ok, Enum.reverse(observer.buffer)}, %{state | observers: observers}}
  end

  # Step 4: update or check the observer type.
  defp observer_type(:undefined, {:multiple, _types}), do: {:ok, :multiple}
  defp observer_type(:undefined, {:single, _type, _buffered}), do: {:ok, :single}
  defp observer_type(:multiple, {:multiple, _types}), do: {:ok, :multiple}
  defp observer_type(:single, {:single, _type, _buffered}), do: {:ok, :single}
  defp observer_type(_observer_type, _request), do: :error

  # Step 6: the observer type is "multiple". The options list has only the
  # options of this call. An unsupported type is ignored, and with no type
  # left the steps abort.
  defp register(state, token, {:multiple, types}) do
    {supported, ignored} = Enum.split_with(types, &(&1 in @supported_entry_types))

    if supported == [] do
      {:reply, {:aborted, ignored}, state}
    else
      state = put_options(state, token, fn _options -> [%{entry_types: supported}] end)
      {:reply, {:registered, ignored}, state}
    end
  end

  # Step 7: the observer type is "single". The options with the same type
  # take the place of the old options. Other options are added.
  defp register(state, _token, {:single, type, _buffered})
       when type not in @supported_entry_types do
    {:reply, {:aborted, [type]}, state}
  end

  defp register(state, token, {:single, type, buffered}) do
    state =
      put_options(state, token, fn options ->
        item = %{type: type, buffered: buffered}

        case Enum.find_index(options, &(Map.get(&1, :type) == type)) do
          nil -> options ++ [item]
          index -> List.replace_at(options, index, item)
        end
      end)

    {:reply, {:registered, []}, if(buffered, do: add_buffered(state, token, type), else: state)}
  end

  # Step 7.4: the entries of the type in the performance entry buffer go
  # to the observer buffer, in their sequence, and the task is queued. The
  # steps "should add entry" return true for each type of the library. An
  # entry that the server did not get yet gets to the observer from its
  # queue step.
  defp add_buffered(state, token, type) do
    buffered = Enum.reverse(buffered_entries(state, type))

    observers =
      Map.update!(state.observers, token, &%{&1 | buffer: buffered ++ &1.buffer})

    queue_task(%{state | observers: observers})
  end

  # The buffer of "resource" is the resource timing buffer: an entry of the
  # secondary buffer is not in it.
  defp buffered_entries(state, "resource"),
    do: Enum.map(ResourceTimingBuffer.observe(state.resources), &ResourceTiming.entry/1)

  defp buffered_entries(state, type) do
    for {key, entry, writer} <- :ets.tab2list(state.table),
        entry.entry_type == type,
        queued?(state, writer, key),
        do: entry
  end

  defp timeline(state), do: {self(), state.table, state.counter, state.resources}

  # The server got the entry, or the entry came before the first observer.
  # The keys of one process grow, and its messages arrive in their
  # sequence.
  defp queued?(_state, nil, _key), do: true

  defp queued?(state, writer, key) do
    case state.queued do
      %{^writer => last} -> key <= last
      _none -> false
    end
  end

  # The registered performance observer of the observer: a new one goes to
  # the end of the list.
  defp put_options(state, token, update) do
    registered =
      case List.keyfind(state.registered, token, 0) do
        {^token, options} ->
          List.keyreplace(state.registered, token, 0, {token, update.(options)})

        nil ->
          state.registered ++ [{token, update.([])}]
      end

    %{state | registered: registered}
  end
end
