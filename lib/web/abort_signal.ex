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
  the current state. As the attributes of the Standard, `aborted?/1`,
  `reason/1`, and `throw_if_aborted/1` read a state and wait for no process.
  For a signal of a different node, they make one call to that node.

  ## The lifetime

  A signal is a value, and belongs to no process. The stop of the process
  that made a signal does not abort it, and does not stop its timeout.

  A signal has a process only while something waits for its abort: a
  request of `Web.fetch/2`, a listener, an event handler, a listener with
  the option `:signal`, a pipe, a request of a lock, or a signal of `any/1`
  or of a request that itself has a process. The first of these uses starts
  the process, which stops after the last one, and after the abort. All the
  copies of a signal, in each process, use the same one.

  Thus a process that lives for a long time, such as a `GenServer` or a
  LiveView, can make a controller, a signal of `timeout/1`, or a signal of
  `any/1` for each piece of work: after the work, no process and no memory
  stay for the signal.

  A reason that you give to `Web.AbortController.abort/2` stays available
  while the steps of the abort run, and then for the linger time
  (`config :web, linger: ms`, 5000 ms by default, and also 5000 ms with the
  linger time `:infinity`). After that time, `reason/1` gives the default
  reason, a `Web.DOMException` with the name `AbortError`. The signal stays
  aborted, and the reasons of an abort with no argument and of `timeout/1`
  always stay. Keep a reason that you need later.

  The state of a signal is on the node that made it. Only a process that has
  the controller can change it.

      iex> controller = Web.AbortController.new()
      iex> signal = controller.signal
      iex> {:ok, _} = Task.await(Task.async(fn -> {:ok, Web.AbortController.abort(controller, :stop)} end))
      iex> {Web.AbortSignal.aborted?(signal), Web.AbortSignal.reason(signal)}
      {true, :stop}

  ## Events

  A signal is an event target, as `AbortSignal : EventTarget` of the DOM
  Standard. When the signal aborts, it fires the event `abort`.
  `add_event_listener/4` adds a listener, and `onabort/2` sets the event
  handler of that event. The functions of `Web.EventTarget` also accept a
  signal.

  The process that aborts the signal runs the listeners, before
  `Web.AbortController.abort/2` returns, as the steps "signal abort"
  specify. The signals of `any/1` that depend on the signal are aborted
  before the first listener runs, and their listeners run after the
  listeners of the signal. A new process runs the listeners of a signal of
  `timeout/1`. The signals of `timeout/1` that one process made, with the
  same or a shorter time, abort in the sequence in which the process made
  them.

  ## The signals of a request and of `any/1`

  `Web.Request.new/2` and `Web.Request.clone/1` give each request a new
  signal that depends on the signal of the option `:signal`, or on the
  signal of the input request, as the steps "create a dependent abort
  signal" of the DOM Standard specify. `any/1` also gives a signal of these
  steps. Such a signal depends on its sources: the signals of controllers
  and of `timeout/1` from which these steps made it. A read of the signal
  reads the sources: the signal is aborted when a source is aborted, with
  the reason of the source that aborted first.

      iex> controller = Web.AbortController.new()
      iex> request = Web.Request.new("https://example.com", signal: controller.signal)
      iex> request.signal == controller.signal
      false
      iex> Web.AbortController.abort(controller, :stop)
      iex> {Web.AbortSignal.aborted?(request.signal), Web.AbortSignal.reason(request.signal)}
      {true, :stop}

  ## The option `:signal` of a listener

  The option `:signal` of a listener adds an abort algorithm to the
  signal. The algorithm stays only while the listener is on a target that
  is alive. Each remove of the listener removes the algorithm: a call of
  `Web.EventTarget.remove_event_listener/4`, the call of a listener with
  the option `:once`, and the stop of the processes that added it (see
  "The lifetime" in `Web.EventTarget`). The stop of the target also
  removes it. Thus a signal that lives for a long time has an algorithm
  only for each listener that is on a target now. In the same way, the
  option `:signal` of `Web.WebSocketStream.new/2` adds an algorithm only
  until the end of the opening handshake.

  The target reads the signal when it adds the listener, with no message
  to the process of the signal. A signal that aborted takes no listener.
  The state of the signal changes before an abort algorithm runs. Thus the
  abort removes each listener of a signal on the node of the target, also
  when the signal aborts while a process adds the listener and that
  process stops. For a signal that depends on a different node, the
  process that adds the listener reads the signal after the add: see "The
  lifetime" in `Web.EventTarget`.

  ## The specifications

    * `tla/AbortSignal.tla`: the state of a signal, its process, and its
      abort;
    * `tla/LazySignal.tla` and `tla/LazyAny.tla`: the process of a signal
      of a request and of `any/1`;
    * `tla/AbortOrder.tla`: the reason of the first abort;
    * `tla/AbortSteps.tla`: the steps of an abort;
    * `tla/AbortTimeouts.tla`: the sequence of the timeouts;
    * `tla/ListenerSignal.tla`: the abort algorithm of a listener.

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

  alias Web.DOMException
  alias Web.EventTarget
  alias Web.Internal.AbortStore
  alias Web.Internal.AbortTimeouts
  alias Web.Internal.EventLoop
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.SignalProcess

  # The largest safe integer of ECMAScript, and the largest time of a
  # timer here: the timers of Erlang/OTP refuse a time near 2^43 ms.
  @max_safe_integer 9_007_199_254_740_991
  @max_timer 4_398_046_511_104

  # The field `kind` tells where the state of the signal is:
  #
  #   * `:flag`, a signal of a controller: `ref` is the flag of
  #     `Web.Internal.AbortStore`;
  #   * `{:timeout, end_time, number, maker}`, a signal of `timeout/1`: it is
  #     aborted when its time ended. See `Web.Internal.AbortTimeouts`;
  #   * `{:any, sequence, sources}`, a signal of `any/1` or of a request: it
  #     is aborted when a source is aborted. A source is a signal of the two
  #     kinds above. The sequence tells the time when the signal was made. A
  #     signal that no abort can reach has no source;
  #   * `nil`, a signal that was made as aborted.
  #
  # For all the kinds, `ref` is the identity of the signal, on the node that
  # made it.
  defstruct aborted: false, reason: nil, ref: nil, kind: nil

  @typedoc """
  A signal. The fields `ref` and `kind` are private. Use `aborted?/1` and
  `reason/1` to read the state.
  """
  @type t :: %__MODULE__{
          aborted: boolean(),
          reason: any(),
          ref: reference() | nil,
          kind:
            nil
            | :flag
            | {:timeout, integer(), integer(), pid()}
            | {:any, integer(), [t()]}
        }

  @typedoc false
  # The process of the signal and the token of an abort algorithm.
  @type algorithm_handle :: SignalProcess.algorithm_handle()

  @typedoc false
  @type subscription ::
          nil
          | %{
              type: :abort_signal,
              pid: pid(),
              ref: reference(),
              monitor_ref: reference(),
              token: reference()
            }
          | %{type: :pid, pid: pid(), monitor_ref: reference()}
          | %{type: :token, token: term()}

  @doc """
  Returns a new signal that is already aborted, as the static method
  `AbortSignal.abort(reason)`. The signal has no process.

  ## Examples

      iex> signal = Web.AbortSignal.abort(:timeout)
      iex> {signal.aborted, signal.reason}
      {true, :timeout}

  With no reason, or with `nil` (`undefined`), the reason is an
  `AbortError`:

      iex> Web.AbortSignal.abort().reason.name
      "AbortError"
  """
  def abort(reason \\ nil)
  def abort(nil), do: abort(DOMException.abort_error())
  def abort(reason), do: %__MODULE__{aborted: true, reason: reason, ref: make_ref()}

  @doc """
  Returns a signal that aborts after `ms` milliseconds, as the static
  method `AbortSignal.timeout(milliseconds)`. Its reason is then a
  `Web.DOMException` with the name `"TimeoutError"`.

  The signal is a value with its end time. A read after that time finds it
  aborted. The time also continues after the stop of the process that made
  the signal.

  A new process runs the listeners of the event `abort`. The listeners of
  the signals that one process made run in the sequence of the end times,
  one signal at a time, as the tasks of one event loop. Thus the listeners
  of a signal run after the listeners of each signal that the process made
  before it with the same or a shorter time, as the HTML Standard
  specifies. A listener that does not return delays the later timeouts of
  that process. Each timeout costs the same time and memory: the cost does
  not grow with the number of timeouts that wait.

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
    if ms <= @max_timer, do: timeout(ms, EventLoop.host()), else: dependent([])
  end

  defp timeout(ms, nil) do
    number = :erlang.unique_integer([:monotonic])
    kind = {:timeout, AbortTimeouts.end_time(ms), number, self()}
    %__MODULE__{ref: make_ref(), kind: kind}
  end

  # The global object has an event loop: the abort is a task of the event
  # loop, in the sequence of the steps "run steps after a timeout". See
  # `Web.Internal.EventLoop.task_after/3`.
  defp timeout(ms, {loop, _fire} = host) do
    controller = Web.AbortController.new()
    arguments = [controller, DOMException.timeout_error(), host, Process.group_leader()]
    _timer = EventLoop.task_after(loop, ms, {__MODULE__, :__timeout_task__, arguments})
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
  signal depends on each source one time.

  The new signal has the reason of the first abort, as the steps "signal
  abort" specify: a later abort of a different source does not change it.

  `any/1` starts no process. The signal has a process only while something
  waits for its abort: see "The lifetime" above.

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

    case Enum.find_value(signals, &__read__/1) do
      {:aborted, reason} -> abort(reason)
      nil -> signals |> Enum.flat_map(&sources_of/1) |> dependent()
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

  # A new signal that depends on the sources. Each source is in the list one
  # time.
  defp dependent([]), do: %__MODULE__{ref: make_ref(), kind: {:any, 0, []}}

  defp dependent(sources) do
    sources = Enum.uniq_by(sources, & &1.ref)
    %__MODULE__{ref: make_ref(), kind: {:any, :erlang.unique_integer([:monotonic]), sources}}
  end

  # A new signal depends on the sources of a dependent signal, not on the
  # dependent signal, as the steps "create a dependent abort signal" specify.
  defp sources_of(%__MODULE__{kind: {:any, _sequence, sources}}), do: sources
  defp sources_of(%__MODULE__{} = signal), do: [signal]

  @doc false
  # The steps "create a dependent abort signal" for one signal: the signal
  # of a `Web.Request`. `nil` gives a signal that no abort can reach. A
  # signal that was made as aborted gives a new aborted signal with the same
  # reason, as step 2 of the steps specifies. For each other signal, the
  # reads of the new signal read the sources.
  @spec __dependent__(t() | nil) :: t()
  def __dependent__(%__MODULE__{aborted: true, reason: reason}), do: abort(reason)
  def __dependent__(%__MODULE__{} = signal), do: signal |> sources_of() |> dependent()
  def __dependent__(_no_source), do: dependent([])

  @doc false
  # The signal whose abort aborts this signal: the source of a dependent
  # signal with one source, or the signal itself. `nil` when no abort can
  # reach the signal.
  @spec __source__(t() | nil) :: t() | nil
  def __source__(%__MODULE__{kind: {:any, _sequence, []}}), do: nil
  def __source__(%__MODULE__{kind: {:any, _sequence, [source]}}), do: source
  def __source__(signal), do: signal

  @doc false
  # The signals that can abort the signal: its sources, or the signal
  # itself.
  @spec __sources__(t() | nil) :: [t()]
  def __sources__(%__MODULE__{} = signal), do: sources_of(signal)
  def __sources__(nil), do: []

  @doc """
  Returns the event handler of the event `abort`, as the attribute
  `onabort`, or `nil`.
  """
  @spec onabort(t()) :: EventTarget.callback() | nil
  def onabort(%__MODULE__{} = signal) do
    case SignalProcess.whereis(signal.ref) do
      nil -> nil
      pid -> Store.request(pid, {:get_handler, "abort"}, nil)
    end
  end

  @doc """
  Sets the event handler of the event `abort`, as the setter of the
  attribute `onabort`. The value `nil` removes it. A signal that aborted
  fires no event again.
  """
  @spec onabort(t(), EventTarget.callback() | nil) :: t()
  def onabort(%__MODULE__{aborted: false} = signal, callback)
      when is_function(callback, 0) or is_function(callback, 1) do
    _ok = SignalProcess.with_process(signal, :ok, &set_handler(&1, callback))
    signal
  end

  def onabort(%__MODULE__{} = signal, callback)
      when is_nil(callback) or is_function(callback, 0) or is_function(callback, 1) do
    pid = SignalProcess.whereis(signal.ref)
    if pid, do: set_handler(pid, callback)
    signal
  end

  defp set_handler(pid, callback), do: Store.request(pid, {:set_handler, "abort", callback}, :ok)

  @doc """
  Adds a listener for an event of the signal, as `addEventListener()`.
  Returns the signal.

  The options are those of `Web.EventTarget.add_event_listener/4`:
  `:capture`, `:passive`, `:once`, and `:signal`. A signal that aborted
  fires no event again: it takes no listener. Thus read `aborted?/1` also.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> test = self()
      iex> Web.AbortSignal.add_event_listener(controller.signal, "abort", fn event ->
      ...>   send(test, {:stopped, Web.AbortSignal.reason(event.target)})
      ...> end)
      iex> Web.AbortController.abort(controller, :enough)
      iex> receive do: (message -> message)
      {:stopped, :enough}
  """
  @spec add_event_listener(
          t(),
          String.t() | atom(),
          EventTarget.callback(),
          keyword() | map() | boolean()
        ) :: t()
  def add_event_listener(%__MODULE__{} = signal, type, callback, options \\ %{})
      when is_function(callback, 0) or is_function(callback, 1) do
    EventTarget.add_event_listener(signal, type, callback, options)
  end

  @doc """
  Removes the listener with the type, the callback, and the capture of the
  options, as `removeEventListener()`. Returns the signal.
  """
  @spec remove_event_listener(
          t(),
          String.t() | atom(),
          EventTarget.callback(),
          keyword() | map() | boolean()
        ) :: t()
  def remove_event_listener(%__MODULE__{} = signal, type, callback, options \\ %{})
      when is_function(callback, 0) or is_function(callback, 1) do
    EventTarget.remove_event_listener(signal, type, callback, options)
  end

  @doc """
  Dispatches an event to the signal, as `dispatchEvent()`. Returns
  `{signal, result}`: the result is `false` when a listener canceled the
  event, and `true` in each other case.

  An event `abort` of this function does not abort the signal, as in the
  DOM Standard: use `Web.AbortController.abort/2`.
  """
  @spec dispatch_event(t(), Web.Event.event()) :: {t(), boolean()}
  def dispatch_event(%__MODULE__{} = signal, event) when is_map(event) do
    EventTarget.dispatch_event(signal, event)
  end

  @doc false
  # The steps "add an algorithm": the abort of the signal calls `apply/3`
  # with the module, the function, and the arguments. Returns `:aborted`
  # for a signal that aborted: the algorithm does not run. The signal has a
  # process until the algorithm goes.
  #
  # The algorithm belongs to `owner`, the process of the operation that the
  # algorithm stops, for example the process of the target of a listener:
  # the signal removes the algorithm when that process stops. `token` is a
  # new reference of the caller. The result `{:ok, handle}` has the pid of
  # the process of the signal and the token: only the handle removes the
  # algorithm (see `__remove_algorithm__/1`).
  @spec __add_algorithm__(t(), {module(), atom(), list()}, pid(), reference()) ::
          {:ok, algorithm_handle()} | :aborted
  def __add_algorithm__(%__MODULE__{aborted: true}, _algorithm, _owner, _token), do: :aborted

  def __add_algorithm__(%__MODULE__{} = signal, algorithm, owner, token),
    do: SignalProcess.add_algorithm(signal, algorithm, owner, token)

  @doc false
  # Removes the abort algorithm of the handle of `__add_algorithm__/4`, with
  # no wait: a cast to the process of the signal. Thus the process of a
  # target can remove the algorithm of a listener also when the process of
  # the signal does not answer, or is on a different node. A signal that
  # aborted, or that stopped, ignores the message.
  @spec __remove_algorithm__(algorithm_handle()) :: :ok
  def __remove_algorithm__(handle), do: SignalProcess.remove_algorithm(handle)

  @doc false
  # The steps "signal abort", in the calling process: the signal and the
  # signals that depend on it are aborted, then the abort algorithms and the
  # listeners of each one run, before this function returns. The controller
  # has the key of the signal: see `Web.Internal.AbortStore`.
  @spec __signal_abort__(Web.AbortController.t(), term()) :: :ok
  def __signal_abort__(%Web.AbortController{signal: %__MODULE__{ref: flag}, key: key}, reason) do
    case AbortStore.abort(flag, key, reason, self()) do
      {:ok, pid} when is_pid(pid) -> SignalProcess.run_abort(pid)
      # Nothing waits for the abort, or the signal aborted before.
      _no_steps -> :ok
    end
  end

  @doc false
  # The steps "signal abort" for a process that must answer other processes
  # while the listeners run, such as the process of a stream: the signals
  # are aborted before this function returns, and a new process runs `setup`,
  # the abort algorithms, and the listeners. Returns a monitor of the new
  # process.
  @spec __signal_abort_later__(Web.AbortController.t(), term(), (-> term())) :: reference()
  def __signal_abort_later__(%Web.AbortController{} = controller, reason, setup \\ fn -> :ok end) do
    %{signal: %__MODULE__{ref: flag}, key: key} = controller
    parent = self()
    marked = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result = AbortStore.abort(flag, key, reason, self())
        send(parent, {marked, self()})

        with {:ok, pid} when is_pid(pid) <- result do
          setup.()
          SignalProcess.run_abort(pid)
        end
      end)

    receive do
      {^marked, ^pid} -> monitor
    end
  end

  @doc false
  def subscribe(nil), do: {:ok, nil}

  def subscribe(%__MODULE__{aborted: true}), do: {:error, :aborted}

  # A dependent signal with one source gets its abort from its source. A
  # signal that no abort can reach gives a subscription that never gets an
  # abort. The subscription keeps the process of the signal.
  def subscribe(%__MODULE__{kind: {:any, _sequence, []}, ref: ref}),
    do: {:ok, %{type: :token, token: ref}}

  def subscribe(%__MODULE__{} = signal), do: signal |> __source__() |> SignalProcess.subscribe()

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

  def unsubscribe(%{type: :abort_signal} = subscription),
    do: SignalProcess.unsubscribe(subscription)

  def unsubscribe(%{monitor_ref: monitor_ref}) do
    Process.demonitor(monitor_ref, [:flush])
    :ok
  end

  def unsubscribe(%{type: :token}), do: :ok

  @doc false
  # Throws `{:abort, reason}` for a signal that aborted.
  def check!(nil), do: :ok

  def check!(%__MODULE__{} = signal) do
    with {:aborted, reason} <- __read__(signal), do: throw({:abort, reason})
    :ok
  end

  # A pid, or a token: see `subscribe/1`.
  def check!(signal) do
    with {:ok, subscription} <- subscribe(signal),
         result = receive_abort(subscription, 0, true),
         :ok = unsubscribe(subscription),
         :ok <- result do
      :ok
    else
      {:error, :aborted} -> throw({:abort, default_reason()})
      {:error, :aborted, reason} -> throw({:abort, reason})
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
  def aborted?(%__MODULE__{} = signal), do: __read__(signal) != nil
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
  def reason(%__MODULE__{} = signal) do
    case __read__(signal) do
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

  def throw_if_aborted(%__MODULE__{} = signal) do
    case __read__(signal) do
      {:aborted, reason} -> :erlang.error(reason)
      nil -> :ok
    end
  end

  @doc false
  # The reason of an operation that a signal ended: the reason of the abort,
  # or the default reason for a signal that did not abort, whose process
  # stopped.
  @spec __end_reason__(t()) :: term()
  def __end_reason__(%__MODULE__{} = signal) do
    case __read__(signal) do
      {:aborted, reason} -> reason
      nil -> default_reason()
    end
  end

  @doc false
  # The reason of a signal that gave no reason: the process of the signal
  # stopped, or a token signal sent no reason.
  @spec default_reason() :: DOMException.t()
  def default_reason, do: DOMException.abort_error()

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
  # The state
  #
  # The steps "throw if aborted", and the getters `aborted` and `reason`,
  # read the state, and do not wait for a different process. The state of a
  # signal of a controller is its flag, and the state of a signal of
  # `timeout/1` is its end time.
  #
  # A dependent signal is aborted when one of its sources is aborted. Its
  # reason is the reason of the source that aborted first, as the steps
  # "signal abort" and "create a dependent abort signal" specify. Each abort
  # has an order, a time of `System.monotonic_time/0`: the order of
  # `Web.Internal.AbortStore` for a flag, and the end time for a timeout.
  # With the same time, a timeout goes first. Thus each later read gives the
  # same reason, until the linger time of the reason ends.
  #
  # A read looks at the sources one at a time, and a source can abort while
  # the read looks at the others. Thus:
  #
  #   1. A read that finds a flag claimed waits for the store: the order of
  #      that abort can be before the end time of a timeout that ended.
  #   2. A read that finds a source aborted looks at all the sources again.
  #      The second look finds each abort that came before the end of the
  #      first look, and the abort that came first is one of these.
  #   3. A timeout whose end time is before the order of a flag that the
  #      read found is also aborted: after many aborts at one time, an order
  #      can be later than the time now.
  #
  # The specification is `tla/AbortOrder.tla`.
  # ---------------------------------------------------------------------------

  @doc false
  # The state of the signal: `nil`, or `{:aborted, reason}`.
  @spec __read__(t()) :: nil | {:aborted, term()}
  def __read__(%__MODULE__{aborted: true, reason: reason}), do: {:aborted, reason}
  def __read__(%__MODULE__{kind: {:any, _sequence, []}}), do: nil
  def __read__(%__MODULE__{kind: {:any, _sequence, [source]}}), do: __read__(source)

  def __read__(%__MODULE__{kind: {:any, _sequence, sources}}) do
    with {:aborted, _first_look} <- earliest(sources, :read), do: earliest(sources, :read)
  end

  def __read__(%__MODULE__{ref: ref, kind: :flag}) when node(ref) == node() do
    with {_order, reason} <- AbortStore.entry(ref), do: {:aborted, reason}
  end

  def __read__(%__MODULE__{ref: ref, kind: {:timeout, end_time, _number, _maker}})
      when node(ref) == node() do
    if System.monotonic_time(:millisecond) >= end_time,
      do: {:aborted, DOMException.timeout_error()}
  end

  # The state is on the node of the signal. With no such node, nothing can
  # abort the signal any more: the signal is aborted, with the default
  # reason.
  def __read__(%__MODULE__{ref: ref} = signal) do
    :erpc.call(node(ref), __MODULE__, :__read__, [signal])
  catch
    :error, {:erpc, _reason} -> {:aborted, default_reason()}
  end

  @doc false
  # The reason of a signal after the abort of one of its sources, with no
  # call to a different node: the process of the signal and the lock manager
  # use it while a source waits for them. One look finds each abort before
  # the abort of that source. When no source of this node aborted, the
  # reason is `given`.
  @spec __abort_reason__(t(), term()) :: term()
  def __abort_reason__(
        %__MODULE__{kind: {:any, _sequence, [_first, _second | _] = sources}},
        given
      ) do
    case earliest(sources, :local) do
      {:aborted, reason} -> reason
      nil -> given
    end
  end

  def __abort_reason__(%__MODULE__{}, given), do: given

  @doc false
  # Tells if the signal aborted, with no message to a different node: `true`,
  # `false`, or `:unknown`. The process of an event target reads the signal
  # of a listener with it at the add of the listener (see
  # `Web.Internal.EventTarget.Listeners`): that process never waits for the
  # process of a signal. The read of a flag can wait for the store
  # `Web.Internal.AbortStore`, which waits for no process.
  #
  # A signal on a different node gives `:unknown`, and a dependent signal
  # with a source on a different node gives `:unknown` when no source on
  # this node aborted. A value that is not a signal gives `false`.
  @spec __aborted_here__(term()) :: boolean() | :unknown
  def __aborted_here__(%__MODULE__{aborted: true}), do: true

  def __aborted_here__(%__MODULE__{} = signal) do
    sources = sources_of(signal)

    cond do
      earliest(sources, :local) != nil -> true
      Enum.all?(sources, &(node(&1.ref) == node())) -> false
      true -> :unknown
    end
  end

  def __aborted_here__(_signal), do: false

  # `{:aborted, reason}` for the source that aborted first, or `nil`. With
  # `:local`, the look has no source of a different node.
  #
  # The key of an abort is `{1, time, 0, number}` for a timeout and `{1,
  # order, 1, 0}` for a flag. A source on a different node has a different
  # clock: its abort has the place 0, and goes first.
  defp earliest(sources, look) do
    now = System.monotonic_time()
    {timeouts, flags} = Enum.split_with(sources, &match?(%{kind: {:timeout, _, _, _}}, &1))
    aborts = Enum.flat_map(flags, &flag_abort(&1, now, look))
    limit = Enum.reduce(aborts, now, fn {{_, order, _, _}, _}, limit -> max(order, limit) end)

    case aborts ++ Enum.flat_map(timeouts, &timeout_abort(&1, limit, look)) do
      [] -> nil
      aborts -> {:aborted, aborts |> Enum.min_by(&elem(&1, 0)) |> elem(1)}
    end
  end

  defp flag_abort(%__MODULE__{ref: ref}, _now, _look) when node(ref) == node() do
    case AbortStore.entry(ref) do
      {order, reason} -> [{{1, order, 1, 0}, reason}]
      nil -> []
    end
  end

  defp flag_abort(source, now, look), do: remote_abort(source, now, look)

  defp timeout_abort(%__MODULE__{ref: ref, kind: kind}, limit, _look) when node(ref) == node() do
    {:timeout, end_time, number, _maker} = kind
    time = System.convert_time_unit(end_time, :millisecond, :native)
    if time <= limit, do: [{{1, time, 0, number}, DOMException.timeout_error()}], else: []
  end

  defp timeout_abort(source, limit, look), do: remote_abort(source, limit, look)

  defp remote_abort(source, now, :read) do
    case __read__(source) do
      {:aborted, reason} -> [{{0, now, 0, 0}, reason}]
      nil -> []
    end
  end

  defp remote_abort(_source, _now, :local), do: []
end

defimpl Web.EventTarget.Protocol, for: Web.AbortSignal do
  alias Web.Internal.SignalProcess

  # A listener needs the process of the signal. A signal that aborted fires
  # no event again: it takes no listener. A remove and a dispatch use the
  # process only when it exists: with no process, the signal has no
  # listener.
  def add_event_listener(%Web.AbortSignal{aborted: true} = signal, _type, _callback, _options),
    do: signal

  def add_event_listener(signal, type, callback, options) do
    :ok =
      SignalProcess.with_process(
        signal,
        :ok,
        &Web.EventTarget.__add__(&1, type, callback, options)
      )

    signal
  end

  def remove_event_listener(signal, type, callback, capture) do
    :ok =
      Web.EventTarget.__remove__(SignalProcess.whereis(signal.ref), type, callback, capture)

    signal
  end

  def dispatch_event(signal, event) do
    {signal, Web.EventTarget.__dispatch__(signal, SignalProcess.whereis(signal.ref), event)}
  end
end
