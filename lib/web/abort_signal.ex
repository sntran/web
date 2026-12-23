# credo:disable-for-this-file Credo.Check.Refactor.Nesting
defmodule Web.AbortSignal.Reasons do
  @moduledoc false

  # Keeps the reason of each aborted signal for the linger time. The process
  # of a signal stops when the signal aborts, thus a later call to
  # `Web.AbortSignal.reason/1` reads the reason here.
  #
  # A row also stays while the process that wrote it is alive: the process
  # of a signal is alive while the steps of its abort run, and a read of the
  # state of the signal uses the row and no call (see `read_state/1` in
  # `Web.AbortSignal`). Of the rows of one process that is alive, only the
  # last one stays after its end time.
  #
  # Each row also has an order: the store gives each row a larger number
  # than each row before it. Thus the order tells which of two signals
  # aborted first: see `Web.AbortSignal.any/1`.
  #
  # Only this process writes to the table, and each process can read it.
  # The process of a signal writes its reason with a call: the key of the
  # row is the reference of the signal and the pid of that process. Thus a
  # different process cannot change the reason of a signal: a row that it
  # writes has its own pid. Each row has an end time: with the linger time
  # `:infinity`, the row stays for 5000 ms, as a signal with no use does.
  # The process ignores each message that it does not know.

  use GenServer

  @table __MODULE__
  @sweep_interval 1_000
  @handoff_linger 5_000

  def start_link(_init), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Keeps the reason of the signal of the calling process."
  @spec put(reference(), term()) :: :ok
  def put(ref, reason) when is_reference(ref) do
    GenServer.call(__MODULE__, {:put, ref, reason}, :infinity)
  catch
    # The application is not started.
    :exit, _reason -> :ok
  end

  @doc "Tells if the store has a reason of the signal `ref` of the process `pid`."
  @spec member?(reference(), pid()) :: boolean()
  def member?(ref, pid) do
    :ets.member(@table, {ref, pid})
  rescue
    ArgumentError -> false
  end

  @doc "The reason of the signal `ref` of the process `pid`, or `nil`."
  @spec get(reference(), pid() | nil) :: term() | nil
  def get(ref, pid) do
    case entry(ref, pid) do
      {_order, reason} -> reason
      nil -> nil
    end
  end

  @doc """
  The order and the reason of the signal `ref` of the process `pid`, or
  `nil`. A row that the store got first has a smaller order.
  """
  @spec entry(reference(), pid() | nil) :: {integer(), term()} | nil
  def entry(ref, pid) do
    case :ets.lookup(@table, {ref, pid}) do
      [{_key, reason, _end_time, order}] -> {order, reason}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp linger do
    case Web.Promise.default_linger() do
      :infinity -> @handoff_linger
      linger -> linger
    end
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, sweep_later()}
  end

  @impl true
  def handle_call({:put, ref, reason}, {writer, _tag}, timer) when is_reference(ref) do
    order = :erlang.unique_integer([:monotonic])
    true = :ets.insert(@table, {{ref, writer}, reason, now() + linger(), order})
    {:reply, :ok, timer}
  end

  def handle_call(_request, _from, timer), do: {:reply, :denied, timer}

  @impl true
  def handle_cast(_request, timer), do: {:noreply, timer}

  # Only the timer of the process starts a sweep: a different message
  # does not start more sweeps.
  @impl true
  def handle_info({:sweep, timer}, timer) do
    expired = [{{{:_, :"$1"}, :_, :"$2", :_}, [{:<, :"$2", now()}], [{{:"$1", :"$2", :"$_"}}]}]

    @table
    |> :ets.select(expired)
    |> Enum.group_by(fn {writer, _end_time, _row} -> writer end)
    |> Enum.each(fn {writer, rows} -> sweep(writer, rows) end)

    {:noreply, sweep_later()}
  end

  def handle_info(_message, timer), do: {:noreply, timer}

  # The expired rows of `writer`. A process that is alive keeps its last row.
  defp sweep(writer, rows) do
    rows = Enum.sort_by(rows, fn {_writer, end_time, _row} -> end_time end, :desc)
    rows = if alive?(writer), do: tl(rows), else: rows
    Enum.each(rows, fn {_writer, _end_time, row} -> :ets.delete_object(@table, row) end)
  end

  defp alive?(pid), do: node(pid) == node() and Process.alive?(pid)

  defp sweep_later do
    timer = make_ref()
    Process.send_after(self(), {:sweep, timer}, @sweep_interval)
    timer
  end
end

defmodule Web.AbortSignal do
  @moduledoc """
  A signal that tells an operation to stop, as `AbortSignal` of the DOM
  Standard.

  Give a signal to an operation, for example to `Web.fetch/2` with the
  option `:signal`. When the signal aborts, the operation stops: for
  example, the promise of `Web.fetch/2` rejects with the reason of the
  signal. A signal comes from `Web.AbortController.new/0`, `abort/1`,
  `timeout/1`, or `any/1`.

  The fields `aborted` and `reason` show only the state of a signal at the
  time that the struct was made. Use `aborted?/1` and `reason/1` to read
  the current state. `aborted?/1`, `reason/1`, and `throw_if_aborted/1` do
  not wait for the process of the signal, as the attributes of the
  Standard read a flag: they read the store of the reasons and the life
  of the process. For a signal on a different node, they make one call to
  its process.

  A signal of `Web.AbortController.new/0` that is not aborted is a small
  process. It stops when the process that made it stops and no process is
  subscribed to it, has a listener on it, or depends on it. It also stops
  after its abort. A signal whose process stopped with no abort reads as
  aborted, with the default reason, a `Web.DOMException` with the name
  `AbortError`. The reason of an aborted signal stays available while the
  steps of the abort run, and for the linger time (`config :web, linger:
  ms`, 5000 ms by default), and for 5000 ms with the linger time
  `:infinity`. After that time, `reason/1` gives the default reason. Only
  the process of a signal can keep its reason: a different process cannot
  change it. The signals of a request and of `any/1` are lazy: see below.

  ## Events

  A signal is an event target, as `AbortSignal : EventTarget` of the DOM
  Standard: the functions of `Web.EventTarget` accept it. When the signal
  aborts, it fires the event `abort`. `onabort/2` sets the event handler of
  that event.

  The process that aborts the signal runs the listeners, before
  `Web.AbortController.abort/2` returns, as the steps "signal abort"
  specify. The signals of `any/1` that depend on the signal are aborted
  before the first listener runs, and their listeners run after the
  listeners of the signal. A new process runs the listeners of a signal of
  `timeout/1`. The signals of `timeout/1` that one process made, with the
  same or a shorter time, abort in the sequence in which the process made
  them.

  The specifications are `tla/AbortSignal.tla` (the lifetime of a signal),
  `tla/AbortSteps.tla` (the steps of an abort), and `tla/AbortTimeouts.tla`
  (the sequence of the timeouts).

  ## Lazy signals: the signals of a request and of `any/1`

  `Web.Request.new/2` and `Web.Request.clone/1` give each request a new
  signal that depends on the signal of the option `:signal`, or on the
  signal of the input request, as the steps "create a dependent abort
  signal" of the DOM Standard specify. `any/1` also gives a signal of these
  steps. These signals are lazy: a lazy signal has no process until an
  operation needs one. Thus `Web.Request.new/2`, `any/1`, and
  `Web.fetch/2` start no process for it.

  A lazy signal depends on its sources: the signals with a process that
  the signals of the steps depend on. A lazy signal in the list of
  `any/1` gives its own sources, thus a source is never a lazy signal.
  The source of a request that the plug `Web` serves has no process until
  a use of the signal needs one: a read of the signal reads a flag. After
  the exchange, the state of that signal does not change any more.

    * `aborted?/1`, `reason/1`, and `throw_if_aborted/1` read the sources.
      The signal is aborted when a source is aborted, with the reason of
      the source that aborted first. `Web.fetch/2` and the other
      operations that wait for an abort use the process of the source. For
      a signal with more than one source, they use the process of the
      signal. `onabort/1` starts no process: a signal with no process has
      no event handler.
    * A listener, an event handler, and the option `:signal` of a listener
      need a process. The first of these operations starts it. Each copy
      of the struct is the same signal: all the copies use one process, and
      a listener of one copy runs when a source aborts.
    * The process has no owner. It stops when it has no use: no listener,
      no event handler, no abort algorithm, no subscriber, and no
      operation that runs. It also stops after its abort. The next
      operation starts a new process, with the same effect. Thus a process
      that lives for a long time can make a lazy signal for each request:
      after the request, no process and no memory stay for the signal.

  The option `:signal` of a listener adds an abort algorithm to the
  signal. The algorithm stays only while the listener is on a target that
  is alive. Each remove of the listener removes the algorithm: a call of
  `Web.EventTarget.remove_event_listener/4`, the call of a listener with
  the option `:once`, and the stop of the processes that added it (see
  "The lifetime" in `Web.EventTarget`). The stop of the target also
  removes it. Thus the process of a lazy signal stops after its last
  listener goes, and a signal that lives for a long time has an
  algorithm only for each listener that is on a target now. In the same
  way, the option `:signal` of `Web.WebSocketStream.new/2` adds an
  algorithm only until the end of the opening handshake.

  The target reads the signal when it adds the listener, with no message
  to the signal: it reads the store of the reasons and the life of the
  process, as `aborted?/1` does for a signal on its node. A signal that
  aborted takes no listener. The abort puts the reason in the store of
  the reasons before an abort algorithm runs, and the abort of a source
  does this before the algorithms of the lazy signals that depend on it.
  Thus the abort removes each listener of a signal on the node of the
  target, also when the signal aborts while a process adds the listener
  and that process stops. For a signal on a different node, or a lazy
  signal with a source on a different node, the process that adds the
  listener reads the signal after the add: see "The lifetime" in
  `Web.EventTarget`.

  The specifications are `tla/LazySignal.tla`, `tla/LazyAny.tla`,
  `tla/SignalFlag.tla`, and `tla/ListenerSignal.tla`.

      iex> controller = Web.AbortController.new()
      iex> request = Web.Request.new("https://example.com", signal: controller.signal)
      iex> {request.signal == controller.signal, request.signal.pid}
      {false, nil}
      iex> Web.AbortController.abort(controller, :stop)
      iex> {Web.AbortSignal.aborted?(request.signal), Web.AbortSignal.reason(request.signal)}
      {true, :stop}

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> signal = controller.signal
      iex> {Web.AbortSignal.aborted?(signal), Web.AbortSignal.reason(signal)}
      {false, nil}
      iex> timeout_signal = Web.AbortSignal.timeout(60_000)
      iex> Web.AbortSignal.aborted?(timeout_signal)
      false
      iex> aborted_signal = Web.AbortSignal.abort(:manual_cancel)
      iex> {aborted_signal.aborted, aborted_signal.reason}
      {true, :manual_cancel}
      iex> any_signal = Web.AbortSignal.any([signal, aborted_signal])
      iex> Web.AbortSignal.aborted?(any_signal)
      true
      iex> Web.AbortController.abort(controller)
      :ok
  """

  # A signal process is not a child of a supervisor: `child_spec/1` of
  # `use GenServer` is not part of the API.
  @doc false
  use GenServer

  alias Web.AbortSignal.Reasons
  alias Web.DOMException
  alias Web.Internal.AbortTimeouts
  alias Web.Internal.EventLoop
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Listeners
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.SignalFlag

  @handoff_linger 5_000
  # The largest safe integer of ECMAScript, and the largest time of a
  # timer here: the timers of Erlang/OTP refuse a time near 2^43 ms.
  @max_safe_integer 9_007_199_254_740_991
  @max_timer 4_398_046_511_104

  # The processes of the lazy signals register themselves in the registry of
  # the stream processes, with the key `{Web.AbortSignal, ref}`.
  @registry Web.StreamRegistry

  # The field `lazy` is `nil` for a signal with a process, or for an aborted
  # signal with no process. For a lazy signal, it is `{sequence, sources}`:
  # the sources are the signals that this signal depends on (`[]` when no
  # abort can reach the signal), and the sequence tells the time when the
  # signal was made. A source keeps its dependent signals in that sequence.
  # For the source of a request that the plug `Web` serves, it is `:flag`:
  # see `Web.Internal.SignalFlag`.
  defstruct aborted: false, reason: nil, pid: nil, ref: nil, lazy: nil

  @typedoc """
  A signal. The fields `pid`, `ref`, and `lazy` are private. Use
  `aborted?/1` and `reason/1` to read the state.
  """
  @type t :: %__MODULE__{
          aborted: boolean(),
          reason: any(),
          pid: pid() | nil,
          ref: reference() | nil,
          lazy: nil | :flag | {integer(), [t()]}
        }

  @typedoc false
  # The process of the signal and the token of an abort algorithm.
  @type algorithm_handle :: {pid(), reference()}

  @typedoc false
  @type subscription ::
          nil
          | %{type: :abort_signal, pid: pid(), ref: reference(), monitor_ref: reference()}
          | %{type: :pid, pid: pid(), monitor_ref: reference()}
          | %{type: :token, token: term()}

  @doc """
  Returns a new signal that is already aborted, as the static method
  `AbortSignal.abort(reason)`. The signal has no process.

  ## Examples

      iex> signal = Web.AbortSignal.abort(:timeout)
      iex> {signal.aborted, signal.reason, signal.pid == nil}
      {true, :timeout, true}

  With no reason, the reason is an `AbortError`:

      iex> Web.AbortSignal.abort().reason.name
      "AbortError"
  """
  def abort(reason \\ DOMException.abort_error()) do
    %__MODULE__{aborted: true, reason: reason, ref: make_ref()}
  end

  @doc """
  Returns a signal that aborts after `ms` milliseconds, as the static
  method `AbortSignal.timeout(milliseconds)`. Its reason is then a
  `Web.DOMException` with the name `"TimeoutError"`.

  A new process runs the listeners of the event `abort`. The signals of
  `timeout/1` that one process made abort one at a time, in the sequence of
  their end times, as the tasks of one event loop. Thus a signal aborts
  after each signal that the process made before it with the same or a
  shorter time, as the HTML Standard specifies. A listener that does not
  return delays the later timeouts of that process. Each timeout costs the
  same time and memory: the cost does not grow with the number of
  timeouts that wait.

  `ms` is converted as an `unsigned long long` with `[EnforceRange]` of
  Web IDL: a float is truncated, and a value that is not a number, or that
  is not from 0 to 2^53 - 1 after the truncation, raises `Web.TypeError`.
  A time of more than 2^42 ms (approximately 139 years) gives a signal
  that does not abort: the timers of Erlang/OTP have a limit.

  ## Examples

      iex> signal = Web.AbortSignal.timeout(60_000)
      iex> {Web.AbortSignal.aborted?(signal), Web.AbortSignal.reason(signal)}
      {false, nil}
  """
  def timeout(ms) do
    ms = enforce_range!(ms)
    controller = Web.AbortController.new()
    timeout_reason = DOMException.timeout_error()

    case EventLoop.host() do
      nil ->
        # The server of the timeouts of this process aborts the signal, in
        # the sequence of the steps "run steps after a timeout". See
        # `Web.Internal.AbortTimeouts`.
        if ms <= @max_timer, do: AbortTimeouts.add(controller, ms, timeout_reason)

      {loop, _fire} = host ->
        # The global object has an event loop: the abort is a task of the
        # event loop, in the sequence of the steps "run steps after a
        # timeout". See `Web.Internal.EventLoop.task_after/3`.
        arguments = [controller, timeout_reason, host, Process.group_leader()]

        if ms <= @max_timer,
          do: EventLoop.task_after(loop, ms, {__MODULE__, :__timeout_task__, arguments})
    end

    controller.signal
  end

  # The steps "convert to an unsigned long long" of Web IDL, with
  # `[EnforceRange]`.
  defp enforce_range!(ms) when is_integer(ms) and ms in 0..@max_safe_integer, do: ms

  defp enforce_range!(ms) when is_float(ms) and ms > -1.0 and ms < @max_safe_integer + 1,
    do: trunc(ms)

  defp enforce_range!(ms) do
    raise Web.TypeError,
          "The time of AbortSignal.timeout must be from 0 to 2^53 - 1, got: #{inspect(ms)}"
  end

  @doc false
  # The task of `timeout/1` on an event loop, in the process of the task.
  @spec __timeout_task__(Web.AbortController.t(), DOMException.t(), EventLoop.host(), pid()) ::
          :ok
  def __timeout_task__(controller, reason, host, leader) do
    true = Process.group_leader(self(), leader)
    :ok = EventLoop.enter(host)
    __signal_abort__(controller, reason)
  end

  @doc """
  Returns a signal that aborts when a signal of the list aborts, as the
  static method `AbortSignal.any(signals)` of the DOM Standard.

  The argument is a list of `Web.AbortSignal` values, as the type
  `sequence<AbortSignal>`. Each other value, also `nil`, raises
  `Web.TypeError`. A signal of the list that already aborted gives a new
  signal that is aborted with the same reason.

  The new signal depends on each signal of the list, as the steps "create
  a dependent abort signal" specify: the abort of a signal of the list
  aborts the new signal before the listeners of the abort run. A signal of
  `any/1` or of a request in the list gives its own sources: the new
  signal depends on each source one time. A source keeps its dependent
  signals in a tree: each call costs the same time for each number of
  signals that depend on a source.

  The new signal has the reason of the first abort, as the steps "signal
  abort" specify: a later abort of a different source does not change it.
  The store of the reasons gives the order of the aborts. A source whose
  process stopped with no abort reads as aborted, with the default reason
  (see the lifetime above): thus the new signal is aborted too. The stop
  of that process is an abort in the order. After the linger time of the
  reason of a source whose process stopped, the reason of the new signal
  is the default reason.

  The new signal is lazy (see "Lazy signals" above): `any/1` starts no
  process. Thus a process that lives for a long time can call `any/1` for
  each request: after the request, no process and no memory stay for the
  new signal.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> signal = Web.AbortSignal.any([controller.signal, Web.AbortSignal.abort(:boom)])
      iex> {signal.aborted, signal.reason}
      {true, :boom}
      iex> Web.AbortController.abort(controller)
      :ok

      iex> Web.AbortSignal.any([:token])
      ** (Web.TypeError) The value is not an AbortSignal: :token
  """
  @spec any([t()]) :: t()
  def any(signals) do
    signals = signals |> sequence!() |> Enum.map(&__convert__/1)

    case Enum.find_value(signals, &any_abort_result/1) do
      {:aborted, reason} -> abort(reason)
      nil -> signals |> Enum.flat_map(&sources_of/1) |> lazy()
    end
  end

  # The conversion of Web IDL to a sequence: the value must be a list or
  # another enumerable.
  defp sequence!(signals) when is_list(signals), do: signals

  defp sequence!(signals) do
    if Enumerable.impl_for(signals) do
      Enum.to_list(signals)
    else
      raise Web.TypeError, "The signals must be a list, not #{inspect(signals)}."
    end
  end

  @doc false
  # The conversion of Web IDL to the type `AbortSignal`: the value must be
  # a `Web.AbortSignal`. Each other value raises `Web.TypeError`. The
  # functions with an option `:signal` call it, for example
  # `Web.Request.new/2`.
  @spec __convert__(term()) :: t()
  def __convert__(%__MODULE__{} = signal), do: signal

  def __convert__(value) do
    raise Web.TypeError, "The value is not an AbortSignal: #{inspect(value)}"
  end

  # A new lazy signal that depends on the sources: see "Lazy signals". Each
  # source is a signal with a process or a flag, and is in the list one
  # time. The sequence tells the time when the signal was made.
  defp lazy([]), do: %__MODULE__{ref: make_ref(), lazy: {0, []}}

  defp lazy(sources) do
    sources = Enum.uniq_by(sources, & &1.pid)
    %__MODULE__{ref: make_ref(), lazy: {:erlang.unique_integer([:monotonic]), sources}}
  end

  # A new signal depends on the sources of a lazy signal, not on the lazy
  # signal, as the steps "create a dependent abort signal" specify. A
  # signal with no process that did not abort has no source.
  defp sources_of(%__MODULE__{lazy: {_sequence, sources}}), do: sources
  defp sources_of(%__MODULE__{pid: pid} = signal) when is_pid(pid), do: [signal]
  defp sources_of(%__MODULE__{}), do: []

  @doc false
  # The signal, with a signal with a process in the place of each source
  # with a flag (see `Web.Internal.SignalFlag`). For an operation that uses
  # the processes of the sources: the start of the process of a lazy
  # signal, and the lock manager. When such a source aborted, the result is
  # an aborted signal. A source that can abort no more is not in the result.
  @spec __with_processes__(t() | nil) :: t() | nil
  def __with_processes__(%__MODULE__{lazy: {sequence, sources}} = signal) do
    sources
    |> Enum.reduce_while([], fn source, sources ->
      case source_with_process(source) do
        nil -> {:cont, sources}
        %{aborted: true} = aborted -> {:halt, aborted}
        source -> {:cont, [source | sources]}
      end
    end)
    |> case do
      %__MODULE__{} = aborted -> aborted
      sources -> %{signal | lazy: {sequence, Enum.reverse(sources)}}
    end
  end

  def __with_processes__(signal), do: signal

  # With no signal from the owner of the flag, the flag does not change any
  # more. Thus the read comes after the answer.
  defp source_with_process(%__MODULE__{lazy: :flag} = source) do
    with nil <- SignalFlag.signal(source),
         {:aborted, reason} <- read_state(source),
         do: abort(reason)
  end

  defp source_with_process(source), do: source

  # Returns `:ok`, or `{:aborted, reason}` for a source that aborted.
  defp add_dependent(source, request) do
    GenServer.call(source.pid, request, :infinity)
  catch
    # The process of the source stopped: it aborted, or it had no use. A
    # signal whose process stopped is aborted.
    :exit, _reason -> {:aborted, reason(source)}
  end

  @doc false
  # The steps "create a dependent abort signal" for one signal, with no
  # process: the signal of a `Web.Request`. The new signal is lazy: see
  # "Lazy signals". `nil` gives a signal that no abort can reach. An aborted
  # signal gives a new aborted signal with the same reason, as step 2 of the
  # steps specifies. A lazy signal gives a new lazy signal with the same
  # sources.
  @spec __dependent__(t() | nil) :: t()
  def __dependent__(%__MODULE__{aborted: true, reason: reason}), do: abort(reason)
  def __dependent__(%__MODULE__{} = signal), do: signal |> sources_of() |> lazy()
  def __dependent__(_no_source), do: lazy([])

  @doc false
  # The signal whose abort aborts this signal: the source of a lazy signal
  # with one source, or the signal itself. `nil` when no abort can reach
  # the signal. A lazy signal with more than one source gives itself: a
  # subscription to it uses its process.
  @spec __source__(t() | nil) :: t() | nil
  def __source__(%__MODULE__{lazy: {_sequence, []}}), do: nil
  def __source__(%__MODULE__{lazy: {_sequence, [source]}}), do: source
  def __source__(signal), do: signal

  @doc false
  # Starts the process of a signal of `Web.AbortController.new/0`, and
  # returns the signal and its key. The process has no link: it monitors the
  # process that made it.
  #
  # Only a process with the key can abort the signal: the controller, and
  # the steps of `timeout/1` and `any/1`. A process that has only the signal
  # cannot abort it. The other messages that change the state of the signal
  # also have a reference that only the right process knows. See "The
  # messages" below.
  @spec __new__() :: {t(), reference()}
  def __new__ do
    ref = make_ref()
    key = make_ref()
    init = %{ref: ref, key: key, subscribers: %{}, owner: Web.Promise.owner()}
    {:ok, pid} = GenServer.start(__MODULE__, init)
    {%__MODULE__{pid: pid, ref: ref}, key}
  end

  @doc false
  # The start of the process of a lazy signal: see `keep_process/1`. The
  # process registers itself with the key of the signal before this
  # function runs. It adds itself to the dependent signals of its sources,
  # and only then answers a request. A process that finds a source aborted
  # stops at once: it has no listener yet, and its event has no effect. Only
  # the sources get the key of the process: no copy can abort it. The
  # process has no owner: see "The process of a lazy signal". It keeps
  # itself for the copy `keeper` that starts it, with a count of 0: the keep
  # of that copy completes this keep. Thus the process does not stop before
  # that keep.
  def init({:lazy, %__MODULE__{lazy: {sequence, sources}} = signal, keeper}) do
    key = make_ref()
    {:ok, state} = init(%{ref: signal.ref, key: key, subscribers: %{}, owner: nil})
    state = %{state | keepers: %{keeper => {Process.monitor(keeper), 0}}}
    handle = %{signal | pid: self()}

    case follow(__with_processes__(signal), {:add_dependent, handle, key, sequence}) do
      :ok -> {:ok, %{state | sources: sources}}
      {:aborted, reason} -> {:stop, {:shutdown, {:aborted, reason}}}
    end
  end

  def init(%{owner: owner} = state) do
    state =
      state
      |> Map.delete(:owner)
      |> Map.merge(%{
        owner_ref: owner && Process.monitor(owner),
        owner_down?: owner == nil,
        # The listeners of the event `abort`, and the abort algorithms of
        # the listeners of other targets. Each one belongs to a process:
        # `monitors` has a monitor for each of these processes. The
        # algorithms are in a tree, in the sequence of their numbers.
        # `algorithm_tokens` maps the token of each algorithm to its number
        # and its owner, and `algorithm_owners` has the tokens of each
        # owner.
        listeners: Listeners.new(),
        algorithms: :gb_trees.empty(),
        algorithm_tokens: %{},
        algorithm_owners: %{},
        next_algorithm: 0,
        monitors: %{},
        # The signals that depend on this signal, in a tree, in the sequence
        # in which they were made: the key of each one is its sequence and
        # its pid. `dependent_keys` has the key and the monitor of each pid.
        # `sources` has the sources of the process of a lazy signal, and is
        # `nil` for each other signal.
        dependents: :gb_trees.empty(),
        dependent_keys: %{},
        sources: nil,
        # The processes that keep the process of a lazy signal for an
        # operation, with a monitor and a count: see `keep_process/1`.
        keepers: %{},
        # `{:aborted, reason}` after the abort. The process stops when the
        # process that aborts it ran the listeners. The monitor of that
        # process is also the reference of its message `:abort_done`.
        aborted: nil,
        aborter_ref: nil,
        # The time of the last message, while the signal has no use: see
        # `handle_info(:timeout, state)`.
        idle_at: nil
      })

    {:ok, state}
  end

  # The process of a lazy signal adds itself to its sources in the sequence
  # of their pids. A source that aborts waits, in its call, for the answer
  # of each dependent signal, also of a process that did not end its start.
  # With the same sequence for each process, a process waits only for a
  # source after each source that waits for it: thus no two processes wait
  # for each other. See the bug "unsorted_adds" of `tla/LazyAny.tla`.
  defp follow(%__MODULE__{aborted: true, reason: reason}, _request), do: {:aborted, reason}

  defp follow(%__MODULE__{lazy: {_sequence, sources}}, request) do
    sources
    |> Enum.sort_by(& &1.pid)
    |> Enum.reduce_while(:ok, fn source, :ok ->
      case add_dependent(source, request) do
        :ok -> {:cont, :ok}
        {:aborted, reason} -> {:halt, {:aborted, reason}}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # The process of a lazy signal
  #
  # The struct of a lazy signal is a value: each copy, in each process, is
  # the same signal. The process registers itself in the registry with the
  # key `{Web.AbortSignal, ref}`, as the stream process of a
  # `Web.Internal.LazyStream` does. A copy:
  #
  #   1. looks in the registry. With no live process, it starts one. The new
  #      process registers the key before its start continues: thus one
  #      start wins, and each other start gets the process of the winner;
  #   2. keeps the process for the operation. The process answers the keep
  #      only after its start, and the lifetime rules do not stop a process
  #      that a copy keeps. A process that stopped before the keep did not
  #      get the operation: the copy looks again, while the signal is not
  #      aborted;
  #   3. does the operation, and then releases the process.
  #
  # The registry removes the key when the process stops, also when it is
  # killed. A copy on a different node does these steps on the node of the
  # reference of the signal. See `tla/LazySignal.tla`.
  #
  # The process has no owner. It stops after its abort, and when it has no
  # use: no copy keeps it, and it has no listener, no abort algorithm, and
  # no subscriber. A process with no use has the state of a new process,
  # and the reads of the signal do not use it: thus the next operation of a
  # copy starts a new process, with the same effect. The new process has the
  # sequence of the signal: its sources keep it in the sequence in which
  # the signals were made. See `tla/LazyAny.tla`.
  # ---------------------------------------------------------------------------

  @doc false
  # Runs `fun` with the pid of the process of a lazy signal, and starts the
  # process if necessary. The process stays while `fun` runs. Returns
  # `default` when the signal aborted before the process got the operation.
  @spec __with_process__(t(), term(), (pid() -> term())) :: term()
  def __with_process__(%__MODULE__{lazy: {_sequence, _sources}} = signal, default, fun) do
    case keep_process(signal) do
      {:ok, pid, token} ->
        try do
          fun.(pid)
        after
          GenServer.cast(pid, {:release, self(), token})
        end

      :aborted ->
        default
    end
  end

  # The steps 1 and 2 for the process `self()`.
  defp keep_process(%__MODULE__{ref: ref} = signal) do
    if node(ref) == node() do
      __keep__(signal, self())
    else
      :erpc.call(node(ref), __MODULE__, :__keep__, [signal, self()])
    end
  catch
    # The node of the signal is not available: no process can keep the
    # state of the signal.
    :error, {:erpc, _reason} -> :aborted
  end

  @doc false
  # The steps 1 and 2 on the node of the signal, for the process `keeper`. A
  # start that stops found a source aborted: the operation has no effect.
  # The keep gives a token: the release of the keep must have it.
  @spec __keep__(t(), pid()) :: {:ok, pid(), reference()} | :aborted
  def __keep__(signal, keeper) do
    case start_process(signal, keeper) do
      {:ok, pid} -> keep_or_again(signal, keeper, pid)
      # Only the race of `start_process/2` gives `:again`: see there.
      # coveralls-ignore-next-line
      :again -> __keep__(signal, keeper)
      :aborted -> :aborted
    end
  end

  # A process that stopped before the keep did not get the operation.
  defp keep_or_again(signal, keeper, pid) do
    case keep(pid, keeper) do
      {:ok, token} -> {:ok, pid, token}
      :gone -> if aborted?(signal), do: :aborted, else: __keep__(signal, keeper)
    end
  end

  defp keep(pid, keeper) do
    GenServer.call(pid, {:keep, keeper}, :infinity)
  catch
    :exit, _reason -> :gone
  end

  # The look in the registry, and the start of a process when the registry
  # has no live process: `GenServer.start/3` looks first. A different
  # process can take the key between the look and the start: the start then
  # gives that process. Returns `:aborted` for a start that stopped because
  # it found a source aborted.
  defp start_process(%__MODULE__{ref: ref} = signal, keeper) do
    name = {:via, Registry, {@registry, {__MODULE__, ref}}}

    case GenServer.start(__MODULE__, {:lazy, signal, keeper}, name: name) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} when is_pid(pid) ->
        {:ok, pid}

      {:error, {:shutdown, {:aborted, _reason}}} ->
        :aborted

      # The process with the key stopped after the look of the start. The
      # look and the stop come at the same time: a test cannot make it at a
      # known time.
      # coveralls-ignore-start
      {:error, {:already_started, _undefined}} ->
        :again
        # coveralls-ignore-stop
    end
  end

  @doc false
  # The live process of a lazy signal, or `nil`, with no start. For each
  # other signal, its pid.
  @spec __listener_pid__(t()) :: pid() | nil
  def __listener_pid__(%__MODULE__{lazy: {_sequence, _sources}, ref: ref} = signal) do
    if node(ref) == node(),
      do: live_process(signal),
      else: :erpc.call(node(ref), __MODULE__, :__listener_pid__, [signal])
  catch
    :error, {:erpc, _reason} -> nil
  end

  def __listener_pid__(%__MODULE__{pid: pid}), do: pid

  defp live_process(%__MODULE__{ref: ref}) do
    case Registry.lookup(@registry, {__MODULE__, ref}) do
      [{pid, _value}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  # The struct of a signal in an event: the process of a lazy signal has a
  # struct with its pid, and the event has the struct of the copies.
  defp event_target(%__MODULE__{lazy: {_sequence, _sources}} = signal), do: %{signal | pid: nil}
  defp event_target(signal), do: signal

  @doc """
  Returns the event handler of the event `abort`, as the attribute
  `onabort`, or `nil`.
  """
  @spec onabort(t()) :: Web.EventTarget.callback() | nil
  def onabort(%__MODULE__{} = signal) do
    case __listener_pid__(signal) do
      nil -> nil
      pid -> Store.request(pid, {:get_handler, "abort"}, nil)
    end
  end

  @doc """
  Sets the event handler of the event `abort`, as the setter of the
  attribute `onabort`. The value `nil` removes it. A signal that aborted
  fires no event again.
  """
  @spec onabort(t(), Web.EventTarget.callback() | nil) :: t()
  def onabort(%__MODULE__{lazy: {_sequence, _sources}} = signal, callback)
      when is_function(callback, 0) or is_function(callback, 1) do
    _ok = __with_process__(signal, :ok, &set_handler(&1, callback))
    signal
  end

  def onabort(%__MODULE__{} = signal, callback)
      when is_nil(callback) or is_function(callback, 0) or is_function(callback, 1) do
    case __listener_pid__(signal) do
      nil -> :ok
      pid -> set_handler(pid, callback)
    end

    signal
  end

  defp set_handler(pid, callback), do: Store.request(pid, {:set_handler, "abort", callback}, :ok)

  @doc false
  # The steps "add an algorithm": the abort of the signal calls `apply/3`
  # with the module, the function, and the arguments. Returns `:aborted`
  # for a signal that aborted: the algorithm does not run. A lazy signal
  # starts its process: the algorithm runs after the listeners of the
  # source, as the Standard specifies.
  #
  # The algorithm belongs to `owner`, the process of the operation that the
  # algorithm stops, for example the process of the target of a listener:
  # the signal removes the algorithm when that process stops. `token` is a
  # new reference of the caller. The result `{:ok, handle}` has the pid of
  # the process of the signal and the token: only the handle removes the
  # algorithm (see `__remove_algorithm__/1`).
  @spec __add_algorithm__(t(), {module(), atom(), list()}, pid(), reference()) ::
          {:ok, algorithm_handle()} | :aborted
  def __add_algorithm__(
        %__MODULE__{lazy: {_sequence, _sources}} = signal,
        algorithm,
        owner,
        token
      ) do
    __with_process__(signal, :aborted, &add_algorithm(&1, algorithm, owner, token))
  end

  def __add_algorithm__(
        %__MODULE__{pid: pid},
        {_module, _function, _args} = algorithm,
        owner,
        token
      )
      when is_pid(pid),
      do: add_algorithm(pid, algorithm, owner, token)

  def __add_algorithm__(%__MODULE__{}, _algorithm, _owner, _token), do: :aborted

  defp add_algorithm(pid, algorithm, owner, token) do
    case GenServer.call(pid, {:add_algorithm, algorithm, owner, token}, :infinity) do
      :ok -> {:ok, {pid, token}}
      # A signal that aborted, or a token that the signal has already.
      _aborted_or_denied -> :aborted
    end
  catch
    :exit, _reason -> :aborted
  end

  @doc false
  # Removes the abort algorithm of the handle of `__add_algorithm__/4`, with
  # no wait: a cast to the process of the signal. Thus the process of a
  # target can remove the algorithm of a listener also when the process of
  # the signal does not answer, or is on a different node. A signal that
  # aborted, or that stopped, ignores the message.
  @spec __remove_algorithm__(algorithm_handle()) :: :ok
  def __remove_algorithm__({pid, token}) when is_pid(pid) and is_reference(token),
    do: GenServer.cast(pid, {:remove_algorithm, token})

  @doc false
  # The steps "signal abort", in the calling process: the signal and the
  # signals that depend on it are aborted, then the abort algorithms and the
  # listeners of each one run, before this function returns. The controller
  # has the key of the signal: see `__new__/0`.
  @spec __signal_abort__(Web.AbortController.t(), term()) :: :ok
  def __signal_abort__(
        %Web.AbortController{signal: %__MODULE__{pid: pid} = signal} = controller,
        reason
      )
      when is_pid(pid) do
    case mark_aborted(pid, {:abort, controller.key, reason}) do
      {:ok, algorithms, dependents, done} -> run_abort_steps(signal, algorithms, dependents, done)
      _already_or_denied -> :ok
    end
  end

  def __signal_abort__(%Web.AbortController{}, _reason), do: :ok

  @doc false
  # The steps "signal abort" for a process that must answer other processes
  # while the listeners run, such as the process of a stream: the signals
  # are aborted before this function returns, and a new process runs the
  # abort algorithms and the listeners.
  @spec __signal_abort_later__(Web.AbortController.t(), term()) :: :ok
  def __signal_abort_later__(
        %Web.AbortController{signal: %__MODULE__{pid: pid} = signal} = controller,
        reason
      )
      when is_pid(pid) do
    # The new process is the process that aborts the signal: the signal
    # stops when it stops.
    runner =
      spawn(fn ->
        receive do
          {:abort_steps, algorithms, dependents, done} ->
            run_abort_steps(signal, algorithms, dependents, done)

          :already ->
            :ok
        end
      end)

    case mark_aborted(pid, {:abort, controller.key, reason, runner}) do
      {:ok, algorithms, dependents, done} ->
        send(runner, {:abort_steps, algorithms, dependents, done})

      _already_or_denied ->
        send(runner, :already)
    end

    :ok
  end

  def __signal_abort_later__(%Web.AbortController{}, _reason), do: :ok

  defp mark_aborted(pid, request) do
    GenServer.call(pid, request, :infinity)
  catch
    # The process of the signal stopped: it aborted, or it had no use.
    :exit, _reason -> :already
  end

  # The steps "run the abort steps" for the signal, then for each signal
  # that depends on it. Each process stops after its steps: the message
  # `:abort_done` has the reference that the process gave with its
  # algorithms.
  defp run_abort_steps(signal, algorithms, dependents, done) do
    run_abort_steps(signal, algorithms)

    Enum.each(dependents, fn {dependent, dependent_algorithms, _done} ->
      run_abort_steps(dependent, dependent_algorithms)
    end)
  after
    GenServer.cast(signal.pid, {:abort_done, done})

    Enum.each(dependents, fn {dependent, _algorithms, dependent_done} ->
      GenServer.cast(dependent.pid, {:abort_done, dependent_done})
    end)
  end

  defp run_abort_steps(signal, algorithms) do
    Enum.each(algorithms, fn {module, function, args} -> apply(module, function, args) end)
    event = Web.Event.__create__("abort")
    _result = Dispatch.dispatch(event_target(signal), event, signal.pid, trusted: true)
    :ok
  end

  @doc false
  def subscribe(nil), do: {:ok, nil}

  def subscribe(%__MODULE__{aborted: true}), do: {:error, :aborted}

  # A lazy signal with one source gets its abort from its source. A signal
  # that no abort can reach gives a subscription that never gets an abort.
  # A lazy signal with more sources gets its abort from its process: the
  # subscription keeps the process. Its messages are the messages of each
  # other signal, thus each subscriber can use them.
  def subscribe(%__MODULE__{lazy: {_sequence, []}, ref: ref}),
    do: {:ok, %{type: :token, token: ref}}

  def subscribe(%__MODULE__{lazy: {_sequence, [source]}}), do: subscribe(source)

  def subscribe(%__MODULE__{lazy: {_sequence, _sources}} = signal) do
    __with_process__(signal, {:error, :aborted}, &subscribe(%{signal | pid: &1, lazy: nil}))
  end

  # The source with a flag: the subscription goes to its signal with a
  # process.
  def subscribe(%__MODULE__{lazy: :flag, ref: ref} = source) do
    case source_with_process(source) do
      nil -> {:ok, %{type: :token, token: ref}}
      signal -> subscribe(signal)
    end
  end

  # The signal gives a token: the unsubscribe must have it.
  def subscribe(%__MODULE__{pid: pid, ref: ref}) when is_pid(pid) and is_reference(ref) do
    case GenServer.call(pid, :subscribe) do
      {:ok, token} ->
        monitor_ref = Process.monitor(pid)
        {:ok, %{type: :abort_signal, pid: pid, ref: ref, monitor_ref: monitor_ref, token: token}}

      {:error, :aborted} ->
        {:error, :aborted}
    end
  catch
    # The process of the signal stopped: the signal aborted, or it had no
    # more use.
    :exit, _reason -> {:error, :aborted}
  end

  def subscribe(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      {:ok, %{type: :pid, pid: pid, monitor_ref: Process.monitor(pid)}}
    else
      {:error, :aborted}
    end
  end

  def subscribe(token) do
    {:ok, %{type: :token, token: token}}
  end

  @doc false
  def unsubscribe(nil), do: :ok

  def unsubscribe(%{type: :abort_signal, pid: pid, monitor_ref: monitor_ref, token: token}) do
    Process.demonitor(monitor_ref, [:flush])
    GenServer.cast(pid, {:unsubscribe, self(), token})
  end

  def unsubscribe(%{monitor_ref: monitor_ref}) do
    Process.demonitor(monitor_ref, [:flush])
    :ok
  end

  def unsubscribe(%{type: :token}), do: :ok

  @doc false
  def check!(nil), do: :ok
  def check!(%__MODULE__{lazy: {_sequence, []}}), do: :ok
  def check!(%__MODULE__{lazy: {_sequence, [source]}}), do: check!(source)

  # A lazy signal with more sources, and a source with a flag: the read of
  # the state, with no process.
  def check!(%__MODULE__{lazy: lazy} = signal) when lazy != nil do
    case any_abort_result(signal) do
      {:aborted, reason} -> throw({:abort, reason})
      nil -> :ok
    end
  end

  def check!(signal) do
    case subscribe(signal) do
      {:ok, subscription} ->
        try do
          case receive_abort(subscription, 0, true) do
            :ok ->
              :ok

            {:error, :aborted, reason} ->
              throw({:abort, normalize_reason(signal, reason)})
          end
        after
          unsubscribe(subscription)
        end

      {:error, :aborted} ->
        throw({:abort, normalize_reason(signal, :aborted)})
    end
  end

  @doc """
  Returns `true` when the signal aborted, as the attribute `aborted`.
  `nil` gives `false`.

  ## Examples

      iex> Web.AbortSignal.aborted?(Web.AbortSignal.abort())
      true
      iex> Web.AbortSignal.aborted?(Web.AbortController.new().signal)
      false
  """
  def aborted?(nil), do: false
  def aborted?(%__MODULE__{aborted: true}), do: true
  def aborted?(%__MODULE__{lazy: {_sequence, sources}}), do: first_abort(sources) != nil

  def aborted?(%__MODULE__{pid: pid} = signal) when is_pid(pid), do: read_state(signal) != nil

  def aborted?(_), do: false

  @doc """
  Returns the abort reason, as the attribute `reason`. A signal that did
  not abort, and `nil`, give `nil`: the attribute is then `undefined`.

  ## Examples

      iex> Web.AbortSignal.reason(Web.AbortSignal.abort(:stop))
      :stop
      iex> Web.AbortSignal.reason(Web.AbortController.new().signal)
      nil
  """
  def reason(nil), do: nil
  def reason(%__MODULE__{aborted: true, reason: reason}), do: reason

  def reason(%__MODULE__{} = signal) do
    case any_abort_result(signal) do
      {:aborted, reason} -> reason
      nil -> nil
    end
  end

  def reason(_), do: nil

  @doc """
  Raises the reason of the signal when the signal aborted, as
  `throwIfAborted()`: "throw this's abort reason". Returns `:ok` for a
  signal that did not abort, and for `nil`.

  The reason is the error itself, also when it is not an exception:
  `catch :error, reason` gives it.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> Web.AbortSignal.throw_if_aborted(controller.signal)
      :ok
      iex> Web.AbortController.abort(controller, :stop)
      :ok
      iex> try do
      ...>   Web.AbortSignal.throw_if_aborted(controller.signal)
      ...> catch
      ...>   :error, reason -> reason
      ...> end
      :stop
  """
  @spec throw_if_aborted(t() | nil) :: :ok
  def throw_if_aborted(nil), do: :ok

  def throw_if_aborted(%__MODULE__{aborted: true, reason: reason}) do
    :erlang.error(reason)
  end

  def throw_if_aborted(%__MODULE__{} = signal) do
    case any_abort_result(signal) do
      {:aborted, reason} -> :erlang.error(reason)
      nil -> :ok
    end
  end

  @doc false
  # The reason of a signal that gave no reason: the process of the signal
  # stopped, or a token signal sent no reason.
  @spec default_reason() :: DOMException.t()
  def default_reason, do: DOMException.abort_error()

  defp normalize_reason(signal, :aborted), do: reason(signal) || default_reason()
  defp normalize_reason(_signal, reason), do: reason

  # The process of the signal stopped. The reason is in the store for the
  # linger time. After that time, or for a signal that stopped with no
  # abort, the reason is the default reason.
  defp receive_signal_reason(%__MODULE__{ref: ref, pid: pid, reason: fallback}) do
    stored_reason(ref, pid) || fallback || default_reason()
  end

  # The store of the reasons is on the node of the process of the signal:
  # a signal on a different node gets one more call, only after its
  # process stopped. A node that is not available has no reason.
  defp stored_reason(ref, pid) when node(pid) == node(), do: Reasons.get(ref, pid)

  defp stored_reason(ref, pid) do
    :erpc.call(node(pid), Reasons, :get, [ref, pid])
  catch
    :error, {:erpc, _reason} -> nil
  end

  @doc false
  # Waits `timeout` milliseconds for the abort of a subscription of
  # `subscribe/1`. Returns `:ok`, or `{:error, :aborted, reason}`.
  def receive_abort(nil, _timeout, _with_reason?), do: :ok

  def receive_abort(
        %{type: :abort_signal, pid: pid, ref: ref, monitor_ref: monitor_ref},
        timeout,
        true
      ) do
    receive do
      {:abort, ^ref, reason} ->
        {:error, :aborted, reason}

      {:DOWN, ^monitor_ref, :process, ^pid, {:shutdown, {:aborted, reason}}} ->
        {:error, :aborted, reason}

      # The process of the signal stopped with no abort.
      {:DOWN, ^monitor_ref, :process, ^pid, _exit_reason} ->
        {:error, :aborted, default_reason()}
    after
      timeout ->
        :ok
    end
  end

  def receive_abort(%{type: :pid, pid: pid, monitor_ref: monitor_ref}, timeout, true) do
    receive do
      {:DOWN, ^monitor_ref, :process, ^pid, reason} ->
        {:error, :aborted, reason}

      {:abort, ^pid, reason} ->
        {:error, :aborted, reason}
    after
      timeout ->
        if Process.alive?(pid), do: :ok, else: {:error, :aborted, default_reason()}
    end
  end

  def receive_abort(%{type: :token, token: token}, timeout, true) do
    receive do
      {:abort, ^token} ->
        {:error, :aborted, default_reason()}

      {:abort, ^token, reason} ->
        {:error, :aborted, reason}
    after
      timeout ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The messages
  #
  # Only the right process can change the state of a signal. Each message
  # that changes it has a reference that only that process knows, or comes
  # from a monitor of the signal:
  #
  #   * an abort has the key of the signal (see `__new__/0`), and the abort
  #     of a dependent signal has the key that the signal gave to its
  #     source;
  #   * `{:abort_done, ref}` has the monitor of the process that aborted the
  #     signal;
  #   * an unsubscribe and a release have the token of their subscribe and
  #     keep, and the remove of an abort algorithm has the token of its add;
  #   * a message `:DOWN` changes the state only with the reference of a
  #     monitor of the signal.
  #
  # The signal ignores each other message. The node has no trust boundary
  # between its processes: these rules make the signal robust against a
  # wrong message, not against a process that wants to do harm.
  # ---------------------------------------------------------------------------

  @doc false
  def handle_call(:subscribe, _from, %{aborted: {:aborted, _reason}} = state) do
    {:reply, {:error, :aborted}, state}
  end

  def handle_call(:subscribe, {subscriber, _tag}, %{subscribers: subscribers} = state) do
    # A process can subscribe more than one time. The count shows how many
    # subscriptions it has. The monitor is the token of the subscriptions.
    {monitor_ref, _count} =
      entry =
      case subscribers do
        %{^subscriber => {monitor_ref, count}} -> {monitor_ref, count + 1}
        _ -> {Process.monitor(subscriber), 1}
      end

    reply({:ok, monitor_ref}, %{state | subscribers: Map.put(subscribers, subscriber, entry)})
  end

  # The steps "signal abort", steps 1 to 4: the process that aborts the
  # signal gets the abort algorithms of the signal, and the signals that
  # depend on it, with their algorithms. It runs them, and then the
  # process stops.
  def handle_call({:abort, key, reason}, {aborter, _tag}, state),
    do: handle_call({:abort, key, reason, aborter}, nil, state)

  def handle_call(
        {:abort, key, _reason, _aborter},
        _from,
        %{key: key, aborted: {:aborted, _}} = state
      ) do
    {:reply, :already, state}
  end

  def handle_call({:abort, key, reason, aborter}, _from, %{key: key} = state) do
    {algorithms, state} = mark(state, reason, aborter)

    dependents =
      state.dependents
      |> :gb_trees.values()
      |> Enum.flat_map(fn {dependent, dependent_key} ->
        case mark_dependent(dependent, dependent_key, reason, aborter) do
          {:ok, dependent_algorithms, done} -> [{dependent, dependent_algorithms, done}]
          :already -> []
        end
      end)

    {:reply, {:ok, algorithms, dependents, state.aborter_ref}, state}
  end

  def handle_call(
        {:abort_dependent, key, _reason, _aborter},
        _from,
        %{key: key, aborted: {:aborted, _}} = state
      ) do
    {:reply, :already, state}
  end

  # The process of a lazy signal with more sources gets the reason of the
  # source that aborted first: see "The reason of a lazy signal".
  def handle_call({:abort_dependent, key, reason, aborter}, _from, %{key: key} = state) do
    {algorithms, state} = mark(state, abort_reason(state.sources || [], reason), aborter)
    {:reply, {:ok, algorithms, state.aborter_ref}, state}
  end

  # The listeners: see `Web.Internal.EventTarget.Listeners`.
  def handle_call({:listeners, request}, {client, _tag}, state) do
    {reply, listeners} = Listeners.handle(state.listeners, request, client)
    reply(reply, monitor_owners(%{state | listeners: listeners}, []))
  end

  def handle_call(
        {:add_algorithm, _algorithm, _owner, _token},
        _from,
        %{aborted: {:aborted, _}} = state
      ) do
    {:reply, :aborted, state}
  end

  # The algorithm belongs to `owner`, and only its token removes it: see
  # `__add_algorithm__/4`. A token that the signal has already is refused.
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

    reply(:ok, monitor_owners(state, [owner]))
  end

  # `any/1` adds each new signal one time: the list of its sources has no
  # duplicate. Its signal is made at this time.
  def handle_call({:add_dependent, dependent, key}, from, state),
    do:
      handle_call(
        {:add_dependent, dependent, key, :erlang.unique_integer([:monotonic])},
        from,
        state
      )

  def handle_call(
        {:add_dependent, _dependent, _key, _sequence},
        _from,
        %{aborted: {:aborted, reason}} = state
      ) do
    {:reply, {:aborted, reason}, state}
  end

  # A signal is added one time.
  def handle_call({:add_dependent, %__MODULE__{pid: pid}, _key, _sequence}, _from, state)
      when is_map_key(state.dependent_keys, pid),
      do: reply(:ok, state)

  # The process of a lazy signal adds itself in its start, with the
  # sequence of the time when the lazy signal was made. The list keeps the
  # sequence in which the signals were made, as the Standard specifies.
  def handle_call(
        {:add_dependent, %__MODULE__{pid: pid} = dependent, key, sequence},
        _from,
        state
      )
      when is_pid(pid) and is_reference(key) do
    tree_key = {sequence, pid}

    reply(:ok, %{
      state
      | dependents: :gb_trees.enter(tree_key, {dependent, key}, state.dependents),
        dependent_keys: Map.put(state.dependent_keys, pid, {tree_key, Process.monitor(pid)})
    })
  end

  # A copy of a lazy signal keeps its process for an operation. A process can
  # keep it more than one time: the count shows how many keeps it has. The
  # monitor is the token of the keeps.
  def handle_call({:keep, keeper}, _from, state) when is_pid(keeper) do
    {monitor_ref, _count} =
      entry =
      case state.keepers do
        %{^keeper => {monitor_ref, count}} -> {monitor_ref, count + 1}
        _ -> {Process.monitor(keeper), 1}
      end

    reply({:ok, monitor_ref}, %{state | keepers: Map.put(state.keepers, keeper, entry)})
  end

  # A request with a wrong key, or a request that the signal does not
  # know, changes nothing.
  def handle_call(_request, _from, state), do: reply(:denied, state)

  # The steps "signal abort", step 2: the reason. The subscribers get the
  # abort now. The process that aborts the signal stops it after the
  # listeners.
  defp mark(state, reason, aborter) do
    :ok = Reasons.put(state.ref, reason)

    Enum.each(Map.keys(state.subscribers), fn subscriber ->
      send(subscriber, {:abort, state.ref, reason})
    end)

    algorithms = :gb_trees.values(state.algorithms)
    clients = Map.keys(state.algorithm_owners)

    state = %{
      state
      | aborted: {:aborted, reason},
        algorithms: :gb_trees.empty(),
        algorithm_tokens: %{},
        algorithm_owners: %{},
        aborter_ref: Process.monitor(aborter)
    }

    {algorithms, monitor_owners(state, clients)}
  end

  defp mark_dependent(dependent, key, reason, aborter) do
    case GenServer.call(dependent.pid, {:abort_dependent, key, reason, aborter}, :infinity) do
      {:ok, algorithms, done} -> {:ok, algorithms, done}
      _already -> :already
    end
  catch
    :exit, _reason -> :already
  end

  @doc false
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
  # the algorithm ended: see `__remove_algorithm__/1`. The owner keeps its
  # monitor only for its other algorithms and listeners. A token that the
  # signal does not have changes nothing.
  def handle_cast({:remove_algorithm, token}, state) do
    case Map.pop(state.algorithm_tokens, token) do
      {{number, owner}, tokens} ->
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

      {nil, _tokens} ->
        noreply(state)
    end
  end

  # The operation of a copy of a lazy signal is complete.
  def handle_cast({:release, keeper, token}, state) do
    keepers =
      case state.keepers do
        %{^keeper => {^token, 1}} ->
          Process.demonitor(token, [:flush])
          Map.delete(state.keepers, keeper)

        %{^keeper => {^token, count}} ->
          Map.put(state.keepers, keeper, {token, count - 1})

        _ ->
          state.keepers
      end

    noreply(%{state | keepers: keepers})
  end

  # The process that aborted the signal ran its listeners.
  def handle_cast({:abort_done, ref}, %{aborted: {:aborted, reason}, aborter_ref: ref} = state)
      when is_reference(ref) do
    {:stop, {:shutdown, {:aborted, reason}}, state}
  end

  def handle_cast(_request, state), do: noreply(state)

  # The linger time is complete, and no message came in that time. A
  # message `:timeout` from a different process before that time changes
  # nothing.
  @doc false
  def handle_info(:timeout, state) do
    if unused?(state) and idle?(state), do: stop_unused(state), else: noreply(state)
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    cond do
      ref == Map.get(state, :owner_ref) ->
        noreply(%{state | owner_down?: true})

      ref == Map.get(state, :aborter_ref) ->
        {:aborted, reason} = state.aborted
        {:stop, {:shutdown, {:aborted, reason}}, state}

      match?(%{^pid => {^ref, _count}}, state.subscribers) ->
        noreply(%{state | subscribers: Map.delete(state.subscribers, pid)})

      match?(%{^pid => {^ref, _count}}, Map.get(state, :keepers, %{})) ->
        noreply(%{state | keepers: Map.delete(state.keepers, pid)})

      Map.get(Map.get(state, :monitors, %{}), pid) == ref ->
        {tokens, algorithm_owners} = Map.pop(state.algorithm_owners, pid, MapSet.new())
        {numbers, algorithm_tokens} = Map.split(state.algorithm_tokens, MapSet.to_list(tokens))

        {_owners, listeners} =
          Listeners.take_touched(Listeners.remove_owner(state.listeners, pid))

        noreply(%{
          state
          | listeners: listeners,
            algorithms:
              Enum.reduce(numbers, state.algorithms, fn {_token, {number, _owner}}, tree ->
                :gb_trees.delete(number, tree)
              end),
            algorithm_tokens: algorithm_tokens,
            algorithm_owners: algorithm_owners,
            monitors: Map.delete(state.monitors, pid)
        })

      match?(%{^pid => {_tree_key, ^ref}}, Map.get(state, :dependent_keys, %{})) ->
        {{tree_key, _ref}, dependent_keys} = Map.pop!(state.dependent_keys, pid)

        noreply(%{
          state
          | dependents: :gb_trees.delete(tree_key, state.dependents),
            dependent_keys: dependent_keys
        })

      true ->
        noreply(state)
    end
  end

  def handle_info(_message, state), do: noreply(state)

  # The signal monitors each process that owns a listener or an abort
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

  # A signal with no owner, no subscriber, no listener, and no signal that
  # depends on it has no use. It waits for the linger time, because a
  # different process can have the signal from a message, and then it
  # stops. The signal keeps the time of the last message: a message
  # `:timeout` that comes before the end of the linger time is not the
  # timeout of the process.
  defp reply(reply, state) do
    if unused?(state),
      do: {:reply, reply, idle(state), unused_linger()},
      else: {:reply, reply, state}
  end

  defp noreply(state) do
    if unused?(state), do: {:noreply, idle(state), unused_linger()}, else: {:noreply, state}
  end

  defp idle(state), do: Map.put(state, :idle_at, System.monotonic_time())

  # A signal with no use got the stop of its owner in a message: thus it
  # has the time of a message.
  defp idle?(%{idle_at: idle_at}) do
    linger = System.convert_time_unit(unused_linger(), :millisecond, :native)
    System.monotonic_time() - idle_at >= linger
  end

  defp unused?(state) do
    Map.get(state, :owner_down?, false) and map_size(state.subscribers) == 0 and
      Map.get(state, :monitors, %{}) == %{} and Map.get(state, :dependent_keys, %{}) == %{} and
      Map.get(state, :keepers, %{}) == %{}
  end

  # A read finds a signal aborted when its process stopped (see
  # `read_state/1`). Thus the store gets the default reason before the stop,
  # as at an abort: the order of the row tells when the signal aborted, for
  # the signals of `any/1` that depend on it. The process of a lazy signal
  # puts no reason: the reads of the signal do not use it.
  defp stop_unused(%{aborted: nil, sources: nil} = state) do
    :ok = Reasons.put(state.ref, default_reason())
    {:stop, :normal, state}
  end

  defp stop_unused(state), do: {:stop, :normal, state}

  defp unused_linger do
    case Web.Promise.default_linger() do
      linger when is_integer(linger) -> linger
      _infinity -> @handoff_linger
    end
  end

  defp any_abort_result(%__MODULE__{aborted: true, reason: reason}), do: {:aborted, reason}
  defp any_abort_result(%__MODULE__{lazy: {_sequence, sources}}), do: first_abort(sources)

  defp any_abort_result(%__MODULE__{pid: pid} = signal) when is_pid(pid), do: read_state(signal)
  defp any_abort_result(_signal), do: nil

  # ---------------------------------------------------------------------------
  # The reason of a lazy signal
  #
  # A lazy signal is aborted when one of its sources is aborted. Its reason
  # is the reason of the source that aborted first, as the steps "signal
  # abort" and "create a dependent abort signal" specify: the store of the
  # reasons gives each reason an order (see `Web.AbortSignal.Reasons`). A
  # source whose process stopped with no reason in the store aborted before
  # each source with a reason in the store: its reason went away after the
  # linger time, or it never had one (a process that was killed). Its
  # reason is the default reason. Thus each later read gives the same
  # reason, until the linger time of the first abort ends, as for each
  # other signal.
  #
  # A read looks at the sources one at a time. A source can abort while the
  # read looks at the others: thus a read that finds a source aborted looks
  # at all the sources again. The second look finds each abort that came
  # before the end of the first look, and the abort that came first is one
  # of these. The specification is `tla/LazyAny.tla`.
  # ---------------------------------------------------------------------------

  defp first_abort([]), do: nil
  defp first_abort([source]), do: any_abort_result(source)

  defp first_abort(sources) do
    case earliest(sources, :read) do
      nil -> nil
      _first_look -> earliest(sources, :read)
    end
  end

  @doc false
  # The reason of a lazy signal after an abort of one of its sources, with
  # no call to a different process: the process of the signal and the lock
  # manager use it while a source waits for them. The store of this node has
  # the reason of the source that aborted: thus one look finds each abort
  # before it. A source on a different node has no reason in this store:
  # with no reason of the store, the reason is `given`.
  @spec __abort_reason__(t() | nil, term()) :: term()
  def __abort_reason__(%__MODULE__{lazy: {_sequence, sources}}, given),
    do: abort_reason(sources, given)

  def __abort_reason__(_signal, given), do: given

  defp abort_reason([_first, _second | _] = sources, given) do
    case earliest(sources, :local) do
      {:aborted, reason} -> reason
      nil -> given
    end
  end

  defp abort_reason(_sources, given), do: given

  # `{:aborted, reason}` for the source that aborted first, or `nil`.
  defp earliest(sources, look) do
    sources
    |> Enum.map(&abort_order(&1, look))
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(&elem(&1, 0), fn -> nil end)
    |> case do
      {_order, reason} -> {:aborted, reason}
      nil -> nil
    end
  end

  # The order and the reason of the abort of a source, or `nil` when it did
  # not abort. A source with no reason in the store has the order `{0, 0}`,
  # and a source with a reason has `{1, order}`: thus it comes first. The
  # look at the process comes before the look in the store: a process puts
  # its reason in the store before it stops. A flag has its order.
  defp abort_order(%__MODULE__{lazy: :flag, ref: ref} = source, _look)
       when node(ref) == node() do
    with {order, reason} <- SignalFlag.entry(source), do: {{1, order}, reason}
  end

  defp abort_order(%__MODULE__{ref: ref, pid: pid}, _look) when node(pid) == node() do
    alive? = Process.alive?(pid)

    case Reasons.entry(ref, pid) do
      {order, reason} -> {{1, order}, reason}
      nil -> if alive?, do: nil, else: {{0, 0}, default_reason()}
    end
  end

  # A source on a different node: a read makes a call to its process, and
  # the store of this node has no reason of it.
  defp abort_order(source, :read) do
    case read_state(source) do
      {:aborted, reason} -> {{0, 0}, reason}
      nil -> nil
    end
  end

  defp abort_order(_source, :local), do: nil

  # The state of a signal with a process: `nil`, or `{:aborted, reason}`.
  # The steps "throw if aborted", and the getters `aborted` and `reason`,
  # read the state, and do not wait for a different process. Thus the read
  # makes no call to the process of the signal. The process keeps the
  # reason in `Web.AbortSignal.Reasons` before it is aborted (see `mark/3`),
  # and the row stays while the process is alive. Thus a signal whose
  # process is alive, and that has no row, did not abort. A signal whose
  # process stopped is aborted: no process can abort it now, and its reason
  # is the default reason after the linger time. The specification is the
  # action `Read` of `tla/AbortSignal.tla`. For a source with a flag, the
  # read is the read of the flag.
  defp read_state(%__MODULE__{lazy: :flag, ref: ref} = source) do
    aborted? =
      if node(ref) == node(),
        do: SignalFlag.entry(source) != nil,
        else: SignalFlag.aborted_there?(source)

    if aborted?, do: {:aborted, default_reason()}
  end

  defp read_state(%__MODULE__{ref: ref, pid: pid} = signal) when node(pid) == node() do
    if Reasons.member?(ref, pid) or not Process.alive?(pid),
      do: {:aborted, receive_signal_reason(signal)}
  end

  # The store of the reasons is on the node of the signal: a call to the
  # process of the signal reads the state.
  defp read_state(signal) do
    case subscribe(signal) do
      {:ok, subscription} ->
        :ok = unsubscribe(subscription)
        nil

      {:error, :aborted} ->
        {:aborted, receive_signal_reason(signal)}
    end
  end

  @doc false
  # Tells if the signal aborted, with no message to a process: `true`,
  # `false`, or `:unknown`. The process of an event target reads the signal
  # of a listener with it at the add of the listener (see
  # `Web.Internal.EventTarget.Listeners`): that process never sends a
  # message to a signal and waits for it.
  #
  # For a signal on this node, the read is the read of `read_state/1`: the
  # row of the signal in the store of the reasons (`Reasons.member?/2`, an
  # `:ets.member/2`) and the life of its process (`Process.alive?/1` on a
  # pid of this node). For a source with a flag, it is the read of the flag.
  # None of these sends a message. The read does not get the
  # reason, thus it does not call `receive_signal_reason/1`. It does not
  # call `subscribe/1`, `:erpc`, or `GenServer.call/3`. A lazy signal reads
  # each of its sources in the same way: a source is never a lazy signal.
  # The test "at the add of a listener, sends no message" of
  # `test/security/signals_test.exs` traces the sends of the read.
  #
  # A signal on a different node needs a call: it gives `:unknown`. A lazy
  # signal with a source on a different node gives `:unknown` when no
  # source on this node aborted.
  @spec __aborted_here__(term()) :: boolean() | :unknown
  def __aborted_here__(%__MODULE__{aborted: true}), do: true

  def __aborted_here__(%__MODULE__{lazy: {_sequence, sources}}) do
    reads = Enum.map(sources, &__aborted_here__/1)

    cond do
      true in reads -> true
      :unknown in reads -> :unknown
      true -> false
    end
  end

  def __aborted_here__(%__MODULE__{lazy: :flag, ref: ref} = source) when node(ref) == node(),
    do: SignalFlag.entry(source) != nil

  def __aborted_here__(%__MODULE__{pid: pid, ref: ref}) when is_pid(pid) and node(pid) == node(),
    do: Reasons.member?(ref, pid) or not Process.alive?(pid)

  def __aborted_here__(%__MODULE__{pid: pid}) when is_pid(pid), do: :unknown

  # `nil`, a signal with no process that did not abort, and a value that is
  # not a signal.
  def __aborted_here__(_signal), do: false
end

defimpl Web.EventTarget.Protocol, for: Web.AbortSignal do
  # A listener of a lazy signal starts its process: see "Lazy signals" in
  # `Web.AbortSignal`. A remove and a dispatch use the process
  # only when it exists: with no process, the signal has no listener.
  def add_event_listener(
        %Web.AbortSignal{lazy: {_sequence, _sources}} = signal,
        type,
        callback,
        options
      ) do
    :ok =
      Web.AbortSignal.__with_process__(signal, :ok, fn pid ->
        Web.EventTarget.__add__(pid, type, callback, options)
      end)

    signal
  end

  def add_event_listener(signal, type, callback, options) do
    :ok = Web.EventTarget.__add__(signal.pid, type, callback, options)
    signal
  end

  def remove_event_listener(signal, type, callback, capture) do
    :ok =
      Web.EventTarget.__remove__(
        Web.AbortSignal.__listener_pid__(signal),
        type,
        callback,
        capture
      )

    signal
  end

  def dispatch_event(signal, event) do
    {signal,
     Web.EventTarget.__dispatch__(signal, Web.AbortSignal.__listener_pid__(signal), event)}
  end
end
