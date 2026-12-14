defmodule Web.Internal.EventLoop do
  @moduledoc false

  # The event loop of a global object, for the events of a `Web.WebSocket`
  # and of a `Web.EventSource`. The specification is `tla/EventLoop.tla`.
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
  # that acts for the global object calls `enter/1` with the process of
  # the event loop. The constructor of a socket or an event source reads
  # it with `current/0`: one look-up in the process dictionary. The engine
  # then acts for the same global object (an object that a listener makes
  # gets the same event loop), and gives each of its tasks to the event
  # loop. A `Web.WebSocketStream` has promises and streams, not events: it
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

  # The event loop of the global object for which the process acts.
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

  @doc """
  The calling process acts from now on for a global object whose event
  loop is `loop`. The host calls this in each process that acts for the
  global object.
  """
  @spec enter(pid()) :: :ok
  def enter(loop) when is_pid(loop) do
    _previous = Process.put(@key, loop)
    :ok
  end

  @doc "The event loop of the global object of the calling process, or `nil`."
  @spec current() :: pid() | nil
  def current, do: Process.get(@key)

  # ---------------------------------------------------------------------------
  # The engine
  # ---------------------------------------------------------------------------

  @doc """
  The event loop of a new engine, in the engine: `nil` with no event loop.
  The engine monitors the event loop, and acts for the same global object.
  """
  @spec start(pid() | nil) :: t() | nil
  def start(nil), do: nil

  def start(loop) do
    :ok = enter(loop)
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
  """
  @spec run(pid()) :: reference()
  def run(engine) do
    ref = Process.monitor(engine)
    send(engine, {:web_run_task, ref})
    ref
  end
end
