defmodule Web.Internal.Timer do
  @moduledoc false

  # The timers of the HTML Standard: `Web.set_timeout/3`,
  # `Web.set_interval/3`, `Web.clear_timeout/1`, and `Web.clear_interval/1`.
  # A timer is a thin wrapper of an Erlang timer: the library keeps no
  # table and starts no process while a timer waits. The specification is
  # `tla/Timers.tla`.
  #
  # ## The handle
  #
  # The handle is `{tref, gate}`: the reference of the Erlang timer, and an
  # `:atomics` array with one slot. The slot is 0 while the timer is
  # active, and a clear sets it to 1. The clear also cancels the Erlang
  # timer: the steps "clear" of the Standard remove the entry from the map
  # of active timers, and the task that the timer queued earlier then does
  # nothing. The gate is this map for one timer: the task reads it when it
  # runs. Thus a clear needs no message to the timer, and the handle of a
  # timeout and of an interval is the same kind of term.
  #
  # The handle has the reference of the first Erlang timer only. After a
  # callback of an interval, a clear does not cancel the next Erlang timer:
  # that timer ends at its time, and its process reads the gate and ends.
  #
  # ## Plain Elixir
  #
  # With no event loop, `:timer.apply_after/4` starts a new short process
  # at the time of the timer (`fire/1`). The process acts for the global
  # object of the caller (see "The global object"), and runs the callback
  # in the `Web.AsyncContext` snapshot of the call. An interval starts its
  # next timer after the end of its callback: thus two callbacks of one
  # interval never run at the same time, and the next timeout counts from
  # the end of the callback, as the Standard repeats the timer
  # initialization steps after the task. The callbacks of two timers run in
  # different processes, at the same time.
  #
  # The Erlang timers of `:timer.apply_after/4` do not stop with the caller.
  # Thus the process of the timer first reads the gate, and tells if the
  # holder is alive (`Process.alive?/1`): a timer of a holder that stopped
  # does not run its callback, and an interval stops.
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
  # The Standard sets a timeout of less than 4 ms to 4 ms when the timer
  # nesting level is more than 5. The Standard also lets a timer wait more
  # than its timeout, thus a program cannot see the clamp, other than in
  # the time that it takes. The library does not clamp.

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventLoop
  alias Web.Internal.PerformanceTimeline
  alias Web.Internal.Report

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
    :timeline
  ]

  @typedoc "The handle of a timer: the Erlang timer, and the gate."
  @type handle :: {:timer.tref() | reference(), :atomics.atomics_ref()}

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

  defp arm(%__MODULE__{host: nil} = timer) do
    {:ok, tref} = :timer.apply_after(timer.timeout, __MODULE__, :fire, [timer])
    tref
  end

  defp arm(%__MODULE__{host: {loop, _fire}} = timer),
    do: EventLoop.task_after(loop, timer.timeout, {__MODULE__, :fire, [timer]})

  @doc """
  The steps "clear": the timer is no longer active. A handle that is not
  active, and `nil`, change nothing.
  """
  @spec clear(handle() | nil) :: :ok
  def clear(nil), do: :ok

  def clear({tref, gate}) do
    :ok = :atomics.put(gate, 1, 1)
    cancel(tref)
  end

  # A timeout of 0 ms with no event loop starts its process at once: it has
  # no Erlang timer, and its process reads the gate.
  defp cancel({:instant, _ref}), do: :ok

  defp cancel({:once, _ref} = tref) do
    {:ok, :cancel} = :timer.cancel(tref)
    :ok
  end

  defp cancel(ref) when is_reference(ref) do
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
      if timer.repeat and active?(timer), do: arm(timer)
    end

    :ok
  end

  defp active?(timer), do: :atomics.get(timer.gate, 1) == 0 and Process.alive?(timer.holder)

  defp enter(timer) do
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
