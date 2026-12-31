defmodule Web.Internal.EventLoop do
  @moduledoc false

  # The event loop of a global object, for the events of a `Web.WebSocket`
  # and of a `Web.EventSource`, and for the response of `Web.fetch/2`. The
  # specification is `tla/EventLoop.tla`.
  #
  # ## The global object
  #
  # The HTML Standard gives each global object an event loop. For each
  # event of a socket or of an event source, the WebSockets Standard and
  # the HTML Standard "queue a task" on the event loop of the relevant
  # global object: the event fires when the event loop runs the task, after
  # the script that runs now. Thus a script adds its listeners after the
  # constructor, and the listeners get each event.
  #
  # In the library a process is a global object (see
  # `Web.Internal.PerformanceTimeline`). Plain Elixir has no event loop:
  # the process of the object (the engine) runs each task at once, as soon
  # as the network gives the event. This costs no message and no process.
  #
  # A host, for example a runtime of JavaScript, can give a global object
  # an event loop: a process of the host that runs tasks. Each process
  # that acts for the global object calls `enter/2` with the process of
  # the event loop. The constructor of a socket or an event source reads
  # it with `host/0`: one look-up in the process dictionary. The engine
  # then acts for the same global object (an object that a listener makes
  # gets the same event loop), and gives each of its tasks to the event
  # loop. The executor of a `Web.Promise` acts for the global object of its
  # caller: for example, `Web.Cache.add/2` does its fetch in an executor. A `Web.WebSocketStream` has promises and streams, not events: it
  # uses no event loop.
  #
  # ## The protocol
  #
  # The engine keeps its tasks in a queue, in their sequence. A task runs in
  # the engine, as with no event loop: the listeners of the object stay in
  # the engine, and the engine does the checks of the task (for example of
  # the ready state) when the task runs. Three messages:
  #
  #   1. `{:web_task, engine}`, from the engine to the event loop: the
  #      engine queued one task;
  #   2. `{:web_run_task, ref}`, from the event loop to the engine: run the
  #      first task of the queue now. `ref` is a monitor of the engine (see
  #      `run/1`);
  #   3. `{:web_task_done, ref, count}`, from the engine to the event loop:
  #      the task ended. During the task, the engine queued `count` new
  #      tasks, for example the next message of a socket: these tasks have
  #      no message 1. They go to the end of the queue of the event loop, in
  #      their sequence.
  #
  # The event loop runs one task at a time: it sends the next message 2
  # after message 3 of the task before. A task thus costs three messages,
  # and the message 1 of a task that the engine queues during a task goes
  # in the message 3.
  #
  # ## The stops
  #
  #   * The holder stops: the engine fires no more events. A task that
  #     waits gives no event. A later message 2 gets its message 3 with no
  #     event, or the stop of the engine.
  #   * The engine stops: its tasks go away. The monitor of message 2 tells
  #     the event loop: the task ended with no event.
  #   * The event loop stops: the engine monitors the event loop. No task
  #     can run, thus the engine acts as for the stop of the holder.
  #
  # ## A task with no engine
  #
  # A timer of `Web.set_timeout/3`, the abort of `Web.AbortSignal.timeout/1`,
  # and the report of a rejection that no code handled are tasks of the
  # global object, with no engine that keeps them. Message 1 of such a task
  # is `{:web_task, {module, function, args}}`: the task itself, from the
  # Erlang timer (see `task_after/3`) or from a process (see `task/2`). The
  # event loop runs it as the task of an engine: `run/1` starts a new
  # process, the engine of this one task, and sends it message 2. The
  # process applies the function, sends message 3 with the count 0, and
  # stops. Thus the event loop needs no other message, and the task process
  # starts only when the task runs. In `tla/EventLoop.tla`, this process is
  # an engine with one task in its queue; `tla/Timers.tla` has the steps of
  # the task of a timer.
  #
  # ## The task of the response of a fetch
  #
  # The process of a request of `Web.fetch/2` (see
  # `Web.Dispatcher.RequestProcess`) is an engine with one task: the step
  # "processResponse", which settles the promise. The process queues it
  # (message 1) when the response or the network error comes, and settles
  # the promise when the task runs: see `Web.Internal.PromiseCell`. In
  # `tla/EventLoop.tla`, the holder is the owner of the promise, `Decode` is
  # the queue of the task, `EngineRun` is the task, and its event is the
  # outcome. The stop of the owner or of the event loop while the task waits
  # is `EngineSees`: the pending promise stops (`EngineStop`), and the
  # monitor of message 2 gives "down" (`RunAfterStop`). An abort before the
  # task rejects the promise at once and keeps the task in the queue: the
  # task runs, and its outcome has no effect on a settled promise, as the
  # check "locallyAborted" of the Fetch Standard. Thus the abort is not a
  # step of the protocol.
  #
  # ## The host
  #
  # The global object of a host can be an `EventTarget`: the host then
  # gives, with its event loop, a function that fires an event at its
  # global object (`fire`). The steps "report an exception" and "notify
  # about rejected promises" use it: see `Web.Internal.Report`. A global
  # object with no `fire` gets the reports in `Logger`, as with no host.

  alias Web.Internal.Report

  # The host of the global object for which the process acts: the event
  # loop, and the function `fire` or `nil`.
  @key {__MODULE__, :loop}

  defstruct [:pid, :monitor, :running, tasks: :queue.new(), count: 0]

  @typedoc """
  The event loop of an engine: the process of the event loop and its
  monitor, the tasks that wait, and, during a task, the reference of its
  message 2 (`running`) and the number of tasks that the task queued.
  """
  @type t :: %__MODULE__{
          pid: pid(),
          monitor: reference(),
          running: reference() | nil,
          tasks: :queue.queue(term()),
          count: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # The global object
  # ---------------------------------------------------------------------------

  @typedoc """
  The steps of the host to fire an event at its global object, in the
  calling process. The function returns `false` when a listener canceled
  the event.
  """
  @type fire :: (Web.Event.event() -> boolean())

  @typedoc "The host of a global object: its event loop, and its `fire` or `nil`."
  @type host :: {pid(), fire() | nil}

  @typedoc "A task with no engine: see \"A task with no engine\"."
  @type task :: {module(), atom(), list()}

  @doc """
  The calling process acts from now on for a global object whose event
  loop is `loop`, and whose events fire with `fire` (see `t:fire/0`). The
  host calls this in each process that acts for the global object.
  """
  @spec enter(pid() | host(), fire() | nil) :: :ok
  def enter(loop, fire \\ nil)

  def enter({loop, fire}, nil), do: enter(loop, fire)

  def enter(loop, fire) when is_pid(loop) and (is_nil(fire) or is_function(fire, 1)) do
    _previous = Process.put(@key, {loop, fire})
    :ok
  end

  @doc "The event loop of the global object of the calling process, or `nil`."
  @spec current() :: pid() | nil
  def current do
    case Process.get(@key) do
      {loop, _fire} -> loop
      nil -> nil
    end
  end

  @doc """
  The host of the global object of the calling process, or `nil`. A new
  process that acts for the same global object enters it: see `start/1`.
  """
  @spec host() :: host() | nil
  def host, do: Process.get(@key)

  # ---------------------------------------------------------------------------
  # The engine
  # ---------------------------------------------------------------------------

  @doc """
  The event loop of a new engine, in the engine: `nil` with no event loop.
  The engine monitors the event loop, and acts for the same global object.
  `host` comes from `host/0` in the process of the constructor.
  """
  @spec start(host() | nil) :: t() | nil
  def start(nil), do: nil

  def start({loop, _fire} = host) do
    :ok = enter(host)
    %__MODULE__{pid: loop, monitor: Process.monitor(loop)}
  end

  @doc """
  The steps "queue a task": the task waits for the event loop. A task that
  the engine queues outside a task of the event loop sends message 1.
  """
  @spec queue(t(), term()) :: t()
  def queue(%__MODULE__{running: nil} = loop, task) do
    send(loop.pid, {:web_task, self()})
    %{loop | tasks: :queue.in(task, loop.tasks)}
  end

  def queue(loop, task), do: %{loop | tasks: :queue.in(task, loop.tasks), count: loop.count + 1}

  @doc """
  Message 2 came: gives the first task, or `nil` when no task waits (the
  holder stopped).
  """
  @spec take(t(), reference()) :: {term() | nil, t()}
  def take(loop, ref) do
    loop = %{loop | running: ref, count: 0}

    case :queue.out(loop.tasks) do
      {{:value, task}, tasks} -> {task, %{loop | tasks: tasks}}
      {:empty, _tasks} -> {nil, loop}
    end
  end

  @doc "The task ended: message 3."
  @spec done(t()) :: t()
  def done(loop) do
    send(loop.pid, {:web_task_done, loop.running, loop.count})
    %{loop | running: nil, count: 0}
  end

  @doc """
  The tasks that wait, in their sequence, and the event loop with no task.
  The engine runs them at once, with no event, when the holder stops.
  """
  @spec drop(t() | nil) :: {[term()], t() | nil}
  def drop(nil), do: {[], nil}
  def drop(loop), do: {:queue.to_list(loop.tasks), %{loop | tasks: :queue.new()}}

  @doc "Tells if no task waits. With no event loop, no task waits."
  @spec empty?(t() | nil) :: boolean()
  def empty?(nil), do: true
  def empty?(loop), do: :queue.is_empty(loop.tasks)

  # ---------------------------------------------------------------------------
  # The event loop
  # ---------------------------------------------------------------------------

  @doc """
  Runs the next task of `engine`: sends message 2. Returns the reference of
  message 3, which is also a monitor of the engine: the message `:DOWN`
  with this reference tells that the engine stopped, and its task ended
  with no event.

  `engine` is the term of message 1: the pid of an engine, or a task with
  no engine. Such a task runs in a new process: see "A task with no
  engine".
  """
  @spec run(pid() | task()) :: reference()
  def run({module, function, args}) when is_atom(module) and is_atom(function) do
    loop = self()

    engine =
      spawn(fn ->
        receive do
          {:web_run_task, ref} ->
            run_task(module, function, args)
            send(loop, {:web_task_done, ref, 0})
        end
      end)

    run(engine)
  end

  def run(engine) do
    ref = Process.monitor(engine)
    send(engine, {:web_run_task, ref})
    ref
  end

  # The function of a task catches the exceptions of the code of a user. A
  # different exception is a fault of the library: it is reported, and the
  # task ends.
  defp run_task(module, function, args) do
    apply(module, function, args)
  catch
    kind, reason ->
      context = "A task of the event loop failed."
      Report.exception(kind, reason, __STACKTRACE__, context)
  end

  @doc """
  Queues a task with no engine on the event loop `loop` now: message 1.
  """
  @spec task(pid(), task()) :: :ok
  def task(loop, {module, function, args} = task)
      when is_pid(loop) and is_atom(module) and is_atom(function) and is_list(args) do
    send(loop, {:web_task, task})
    :ok
  end

  @doc """
  Queues a task with no engine on the event loop `loop` after `ms`
  milliseconds: the Erlang timer sends message 1. Returns the reference of
  the timer, for `:erlang.cancel_timer/2`.

  The timers of one process with the same or a later end send their
  messages in the sequence in which the process started them. Thus the
  tasks run in the sequence of the steps "run steps after a timeout" of
  the HTML Standard.
  """
  @spec task_after(pid(), non_neg_integer(), task()) :: reference()
  def task_after(loop, ms, {module, function, args} = task)
      when is_pid(loop) and is_integer(ms) and ms >= 0 and is_atom(module) and is_atom(function) and
             is_list(args) do
    :erlang.send_after(ms, loop, {:web_task, task})
  end
end
