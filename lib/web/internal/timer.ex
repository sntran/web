defmodule Web.Internal.Timer do
  @moduledoc false

  # The timers of the HTML Standard: `Web.set_timeout/3`,
  # `Web.set_interval/3`, `Web.clear_timeout/1`, and `Web.clear_interval/1`.
  # A timer is a thin wrapper of an Erlang timer. The specification is
  # `tla/Timers.tla`.
  #
  # ## The handle
  #
  # The handle is `{server, gate}`. With no event loop, the server is the
  # host of the holder: the process that keeps the Erlang timer. With an
  # event loop, it is the reference of the Erlang timer. The gate is an
  # `:atomics` array with one slot. The slot is 0 while the timer is active,
  # and a clear sets it to 1. The clear also cancels the Erlang timer: the
  # steps "clear" of the Standard remove the entry from the map of active
  # timers, and the task that the timer queued earlier then does nothing.
  # The gate is this map for one timer: the task reads it when it runs.
  # Thus the handle of a timeout and of an interval is the same kind of
  # term.
  #
  # ## Plain Elixir
  #
  # With no event loop, one process for each holder, the host
  # (`Web.Internal.Timer.Host`), keeps the Erlang timers of the holder. At
  # the time of a timer, the host starts a new short process (`fire/1`).
  # The process acts for the global object of the caller (see "The global
  # object"), and runs the callback in the `Web.AsyncContext` snapshot of
  # the call. An interval starts its next timer in the same host after the
  # end of its callback: thus two callbacks of one interval never run at
  # the same time, and the next timeout counts from the end of the
  # callback, as the Standard repeats the timer initialization steps after
  # the task. The callbacks of two timers run in different processes, at
  # the same time.
  #
  # The host monitors the holder, and stops when the holder stops: the
  # Erlang timers of the holder stop with it. A clear tells the host, and
  # the host cancels the Erlang timer of the gate, also the next timer of
  # an interval. The host reads the gate when it gets the next timer of an
  # interval. Before the callback, the process of a timer also reads the
  # gate, and tells if the holder is alive (`Process.alive?/1`): a timer of
  # a holder that stopped does not run its callback.
  #
  # ## An event loop
  #
  # When the global object of the caller has an event loop (see
  # `Web.Internal.EventLoop`), the timer is a task of the event loop: the
  # Erlang timer sends message 1 of the task to the event loop, and the
  # event loop runs the task in a new process (`fire/1`), after the task
  # that runs now. The Erlang timers of one process send their messages in
  # the sequence of their ends, and two timers with the same end in the
  # sequence of their start: the sequence of "run steps after a timeout".
  # The Erlang timers of the event loop stop with the event loop.
  #
  # ## The global object
  #
  # The process of a callback acts for the global object of the caller: it
  # has the group leader of the caller, the same owner of the promises and
  # the streams that it makes (`Web.Promise.owner/0`, the holder), the same
  # event loop and host, and the performance timeline of the global object
  # when the global object has one (an observer). A timer that the callback
  # sets has the same holder.
  #
  # ## The nesting level
  #
  # The timer nesting level of a task is in the process dictionary of the
  # process of the task: 0 in each other process. The timer initialization
  # steps set a timeout of less than 4 ms to 4 ms when that level is more
  # than 5, and give the task of the timer the level plus 1. An interval
  # does these steps again in its task: thus after 5 callbacks, an interval
  # of 0 ms waits 4 ms.

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventLoop
  alias Web.Internal.PerformanceTimeline
  alias Web.Internal.Report
  alias Web.Internal.Timer.Host

  # The timer nesting level of the task that runs in this process.
  @nesting {__MODULE__, :nesting}

  defstruct [
    :callback,
    :arguments,
    :timeout,
    :repeat,
    :snapshot,
    :holder,
    :gate,
    :leader,
    :host,
    :timeline,
    nesting: 0
  ]

  @typedoc """
  The handle of a timer: the host with no event loop, or the reference of
  the Erlang timer of the event loop, and the gate.
  """
  @type handle :: {pid() | reference(), :atomics.atomics_ref()}

  @type t :: %__MODULE__{}

  @doc """
  The timer initialization steps: starts a timer, and returns its handle.
  `repeat` is true for an interval.
  """
  @spec start(function(), number(), list(), boolean()) :: handle()
  def start(callback, timeout, arguments, repeat) when is_list(arguments) do
    if not is_function(callback, length(arguments)) do
      raise Web.TypeError,
            "The handler must be a function of arity #{length(arguments)}, " <>
              "got: #{inspect(callback)}. The library does not run a string of code."
    end

    gate = :atomics.new(1, signed: false)

    timer = %__MODULE__{
      callback: callback,
      arguments: arguments,
      timeout: timeout!(timeout),
      repeat: repeat,
      snapshot: Snapshot.new(),
      holder: Web.Promise.owner(),
      gate: gate,
      leader: Process.group_leader(),
      host: EventLoop.host(),
      timeline: PerformanceTimeline.timeline()
    }

    {arm(timer), gate}
  end

  # The conversion of Web IDL to a `long`, then a timeout below 0 is 0.
  defp timeout!(timeout) when is_integer(timeout) do
    long = Integer.mod(timeout, 4_294_967_296)
    if long >= 2_147_483_648, do: 0, else: long
  end

  defp timeout!(timeout) when is_float(timeout), do: timeout |> trunc() |> timeout!()

  defp timeout!(timeout),
    do: raise(Web.TypeError, "The timeout must be a number, got: #{inspect(timeout)}")

  # The timer initialization steps, from the step of the nesting level:
  # the timeout of a timer at a nesting level of more than 5 is 4 ms at
  # least, and the task of the timer has the next nesting level.
  defp arm(timer) do
    nesting = Process.get(@nesting, 0)
    timeout = if nesting > 5 and timer.timeout < 4, do: 4, else: timer.timeout
    schedule(%{timer | nesting: nesting + 1}, timeout)
  end

  defp schedule(%__MODULE__{host: nil} = timer, timeout), do: Host.arm(timer, timeout)

  defp schedule(%__MODULE__{host: {loop, _fire}} = timer, timeout),
    do: EventLoop.task_after(loop, timeout, {__MODULE__, :fire, [timer]})

  @doc """
  The steps "clear": the timer is no longer active. A handle that is not
  active, and `nil`, change nothing.
  """
  @spec clear(handle() | nil) :: :ok
  def clear(nil), do: :ok

  def clear({server, gate}) do
    :ok = :atomics.put(gate, 1, 1)
    cancel(server, gate)
  end

  defp cancel(host, gate) when is_pid(host), do: Host.clear(host, gate)

  defp cancel(ref, _gate) when is_reference(ref) do
    :erlang.cancel_timer(ref, async: true, info: false)
  end

  @doc false
  # The task of the timer, in a new process: the steps of the task of
  # "timer initialization steps". The callback runs when the timer is still
  # active and its holder is alive. Then an interval starts its next timer.
  @spec fire(t()) :: :ok
  def fire(%__MODULE__{} = timer) do
    if active?(timer) do
      enter(timer)
      run(timer)
      if timer.repeat, do: rearm(timer)
    end

    :ok
  end

  # With no event loop, the host reads the gate when it gets the next
  # timer: a clear that comes first, also from the callback, leaves no
  # timer. With an event loop, the process reads the gate and the holder.
  defp rearm(%__MODULE__{host: nil} = timer), do: arm(timer)
  defp rearm(timer), do: if(active?(timer), do: arm(timer))

  defp active?(timer), do: :atomics.get(timer.gate, 1) == 0 and Process.alive?(timer.holder)

  defp enter(timer) do
    _previous = Process.put(@nesting, timer.nesting)
    true = Process.group_leader(self(), timer.leader)
    :ok = Web.Promise.put_owner(timer.holder)
    if timer.host, do: :ok = EventLoop.enter(timer.host)
    if timer.timeline, do: :ok = PerformanceTimeline.enter(timer.timeline)
    :ok
  end

  # An exception of the callback is reported: see `Web.Internal.Report`.
  defp run(timer) do
    Snapshot.run(timer.snapshot, fn ->
      try do
        apply(timer.callback, timer.arguments)
      catch
        kind, reason ->
          Report.exception(kind, reason, __STACKTRACE__, "The callback of a timer failed.")
      end
    end)
  end
end
