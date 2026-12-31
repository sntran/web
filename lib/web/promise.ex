defmodule Web.Promise do
  @moduledoc """
  A promise, as `Promise` of ECMAScript (TC39).

  A promise has one of three states: pending, fulfilled, or rejected. A
  promise settles one time only. A subsequent call to `resolve` or `reject`
  has no effect.

  ECMAScript runs the callbacks in a job queue of one thread. This library
  has no job queue: a pending promise is a process, and the callbacks run
  in processes. `Web.await/1` waits for a promise, as `await` does.

  ## Behavior

    * Any process can await a promise, and can await it more than one time.
    * The executor can call `resolve` or `reject` at a later time, from any
      process.
    * `then/3`, `catch/2`, and `finally/2` return a new promise immediately.
      The callback runs in a different process, with the
      `Web.AsyncContext` values of the caller.
    * A rejection is a state. The value `{:error, reason}` is a usual value.

  ## The place of an exception

  An exception in the executor, or in a callback of `then/3`, `catch/2`,
  `finally/2`, or `try/2`, rejects the promise with the exception. The
  exception is the one that `rescue` gives, also for an error of Erlang: a
  `Map.fetch!/2` that fails gives a `KeyError`, not `{:badkey, key}`. A `throw`
  or an `exit` rejects the promise with its value.

  In ECMAScript, the error keeps its place in its `stack`. An exception of the
  BEAM has no stacktrace, thus the promise keeps it. A rejection that passes
  through a chained promise, a resolve with the promise, `all/1`, or
  `race/1` keeps it also.

  `Web.await/1` exits with the same reason, and with the stacktrace of the
  exception and then the stacktrace of the await, as an async stack trace.
  Thus the report of a crash tells the place of the exception. `catch_exit/1`
  gives the same reason as before. The report of a rejection that no code
  handled has the stacktrace also.

  ## Lifetime

  The BEAM does not collect a process when no one refers to it. Thus each
  pending promise has an owner, which is the process that made the promise.

    * A promise that is settled at creation (`resolve/1`, `reject/1`) is plain
      data. It has no process and no lifetime limit.
    * A pending promise is a small process. It stops when its owner stops.
      The work of its executor stops at the same time.
    * A different process cannot stop a promise with an exit signal that
      the promise can trap: the promise ignores it, also when that process
      linked to the promise. Only the stop of the executor has an effect.
      Each process can stop each other process with the reason `:kill`.
    * After a pending promise settles, it keeps its outcome until its first
      delivery to a `Web.await/1` or to a chained promise. Then it keeps the
      outcome for the linger time, and stops.
    * A `Web.await/1` on a promise that stopped exits with a
      `Web.TypeError`. A promise that is chained to it rejects with that
      error.
    * The function of the executor, with the values that it uses, goes out of
      the memory at the end of the executor. Only the outcome stays.

  The default linger time is 5000 ms. Set `config :web, linger: ms`
  to change it. The value `:infinity` keeps each outcome until the owner
  stops.

  The linger time has a cost for a large outcome, for example the promise of
  `Web.Response.bytes/1` for a body of megabytes. In JavaScript, the garbage
  collector takes such a promise away. Here, no one knows if code will await
  it again. A process that stops after its work, such as a `Task` or the
  process of a request, takes its promises with it at once. For large bodies
  in a process that lives long, do the work in a `Task`, or set a shorter
  linger time.

  The setting `config :web, unawaited_promise_timeout: ms` limits the time
  that a settled promise keeps an outcome that no process got. The default
  is `:infinity`: as in ECMAScript, a promise has no time limit, and a
  settled promise that no process awaits stays until its owner stops. Thus
  fire-and-forget code in a long process, for example
  `Web.fetch(url) |> Web.Promise.then(&log/1)` in a `GenServer`, keeps one
  process for each call. With a time, such a promise stops when that time
  after its settlement is complete, and its executor stops if it did not
  end. A rejection that no code handled has its report at that time, and an
  await after that time exits with `Web.TypeError`. Use a time that is
  longer than the longest wait between a settlement and its first await.

  The promise of a read of a stream reader, for example
  `Web.ReadableStreamDefaultReader.read/1`, has no linger time: it stops at
  its first delivery. A reader often reads many small chunks, and the
  linger time would keep each chunk and its process.

  Keep the awaited value, not the promise, when you need the value later.

  ## A rejection that no code handled

  A promise is handled when a process awaits it, and when code makes a
  chained promise from it: a call of `then/3`, `finally/2`, `all/1`, and so
  on handles the promise at once, as in ECMAScript. A resolve with the
  promise handles it when the new promise takes its outcome. A rejected
  promise that is not handled keeps its outcome
  until its owner stops (or until the time of the setting
  `:unawaited_promise_timeout`), thus code can handle it until that time.
  When the promise stops with a rejection that no code handled, the library
  reports it, as the event `unhandledrejection` of the HTML Standard: see
  `Web.PromiseRejectionEvent`. The report goes to `Logger` at the level
  `:error`, with the stacktrace of an exception: see "The place of an
  exception".

  Thus a rejection that a long process does not handle has its report when
  the process stops. No code can handle the promise after the report, thus
  the library has no event `rejectionhandled`. A promise of `reject/1` is
  data with no process: it has no report. A rejection that comes after the
  stop of the owner, as the rejection of a promise of `detached/1`, has no
  report: no code of the owner can handle it, and the stop is often the
  cause of the rejection.
  """

  alias Web.AggregateError
  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventLoop
  alias Web.Internal.Report
  alias Web.TypeError

  defstruct [:pid, :state, :stack]

  @typedoc "The outcome of a settled promise."
  @type outcome :: {:fulfilled, term()} | {:rejected, term()}

  @typedoc """
  A promise. The fields are private: a settled promise from `resolve/1` or
  `reject/1` has no process.
  """
  @type t :: %__MODULE__{
          pid: pid() | nil,
          state: outcome() | nil,
          stack: Exception.stacktrace() | nil
        }

  @typedoc "A function `resolve` or `reject`: it settles the promise, and returns `:ok`."
  @type resolver :: (term() -> :ok)

  @typedoc "An executor of `new/1`: it gets the functions `resolve` and `reject`."
  @type executor :: (resolver(), resolver() -> term())

  @owner_key {__MODULE__, :owner}
  @default_linger 5_000

  # ---------------------------------------------------------------------------
  # Constructors
  # ---------------------------------------------------------------------------

  @doc """
  Makes a promise and runs `executor` in a new process, as the constructor
  `new Promise(executor)`.

  The executor gets the functions `resolve` and `reject`. If the executor
  raises, throws, or exits before it settles the promise, the promise rejects.

  ## Examples

      iex> promise = Web.Promise.new(fn resolve, _reject -> resolve.(:done) end)
      iex> Web.await(promise)
      :done
      iex> Web.await(promise)
      :done
  """
  @spec new(executor()) :: t()
  def new(executor) when is_function(executor, 2), do: __new__(executor, [])

  @doc false
  # `new/1` with the options of the library:
  #
  #   * `:linger` - the time in milliseconds to keep the outcome after its
  #     first delivery, or `:infinity`. The default is the setting
  #     `config :web, linger: ms`.
  #   * `:unawaited` - the time in milliseconds to keep the outcome when no
  #     process gets it, or `:infinity`. The default is the setting
  #     `config :web, unawaited_promise_timeout: ms`.
  #   * `:detached` - if `true`, the executor continues to its end when the
  #     owner stops. The default is `false`.
  #   * `:handled` - if `true`, a rejection has no report, as a promise of
  #     a specification that is "marked as handled". The default is `false`.
  @spec __new__(executor(), keyword()) :: t()
  def __new__(executor, opts) when is_function(executor, 2) and is_list(opts) do
    {promise, _token} = start_cell(executor, opts)
    promise
  end

  @doc """
  Returns a promise together with the functions that settle it, as
  `Promise.withResolvers()`.

  ## Examples

      iex> {promise, resolve, _reject} = Web.Promise.with_resolvers()
      iex> resolve.(:hello)
      iex> Web.await(promise)
      :hello
  """
  @spec with_resolvers() :: {t(), resolver(), resolver()}
  def with_resolvers, do: __with_resolvers__([])

  @doc false
  # `with_resolvers/0` with the options `:linger` and `:handled` of
  # `__new__/2`.
  @spec __with_resolvers__(keyword()) :: {t(), resolver(), resolver()}
  def __with_resolvers__(opts) when is_list(opts) do
    {%__MODULE__{pid: pid} = promise, token} = start_cell(nil, opts)
    {promise, settle_fun(pid, token, :fulfilled), settle_fun(pid, token, :rejected)}
  end

  @doc """
  Returns a promise that is fulfilled with `value`, as `Promise.resolve()`.

  If `value` is a promise, the function returns it without a change.

  ## Examples

      iex> Web.await(Web.Promise.resolve(:ok))
      :ok
  """
  @spec resolve(term()) :: t()
  def resolve(%__MODULE__{} = promise), do: promise
  def resolve(value), do: %__MODULE__{state: {:fulfilled, value}}

  @doc """
  Returns a promise that is rejected with `reason`, as `Promise.reject()`.

  The promise is data with no process: a rejection that no code handles
  has no report. See "A rejection that no code handled".

  ## Examples

      iex> catch_exit(Web.await(Web.Promise.reject(:not_found)))
      :not_found
  """
  @spec reject(term()) :: t()
  def reject(reason), do: %__MODULE__{state: {:rejected, reason}}

  @doc """
  Calls `fun` with the arguments `args` now, in the calling process, and
  returns a promise of its result, as `Promise.try(callbackfn, ...args)`.

  If `fun` raises, the promise rejects with the exception. If `fun` throws or
  exits, the promise rejects with that value.
  If `fun` returns a promise, the result is that promise.

  ## Examples

      iex> Web.await(Web.Promise.try(fn a, b -> a + b end, [1, 2]))
      3
      iex> catch_exit(Web.await(Web.Promise.try(fn -> throw(:no) end)))
      :no
  """
  @spec unquote(:try)(function(), list()) :: t()
  def unquote(:try)(fun, args \\ []) when is_function(fun, length(args)) do
    resolve(apply(fun, args))
  catch
    kind, reason ->
      stack = __STACKTRACE__
      %__MODULE__{state: {:rejected, Exception.normalize(kind, reason, stack)}, stack: stack}
  end

  # ---------------------------------------------------------------------------
  # Await
  # ---------------------------------------------------------------------------

  @doc false
  # Waits for the promise and returns its value. If the promise rejects, the
  # calling process exits with the reason. A caller of the library uses
  # `Web.await/1`.
  #
  # The stack of a rejection: an exception in an executor, or in a callback
  # of `then/3`, `catch/2`, `finally/2`, or `try/2`, rejects with the
  # exception, and the promise keeps the stacktrace of the exception. The
  # exit has the same reason, with the stacktrace of the exception and then
  # the stacktrace of the await, as an async stack trace of ECMAScript.
  @spec await(t()) :: term()
  def await(%__MODULE__{} = promise) do
    case wait_stack(promise) do
      {{:fulfilled, value}, _stack} -> value
      {{:rejected, reason}, nil} -> exit(reason)
      {{:rejected, reason}, stack} -> :erlang.raise(:exit, reason, stack ++ await_stack())
    end
  end

  # The frames of `await/1` and of its caller.
  defp await_stack do
    {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)

    Enum.drop_while(frames, fn {module, function, _arity, _location} ->
      module == Process or function == :await_stack
    end)
  end

  @doc false
  # Waits for the promise and returns its outcome as data:
  # `{:fulfilled, value}` or `{:rejected, reason}`.
  @spec wait(t()) :: outcome()
  def wait(%__MODULE__{state: {status, _} = outcome}) when status in [:fulfilled, :rejected] do
    outcome
  end

  def wait(%__MODULE__{pid: pid}) when is_pid(pid) do
    ref = subscribe(pid)

    receive do
      {:web_promise, ^ref, outcome} -> outcome
      {:DOWN, ^ref, :process, _pid, _reason} -> {:rejected, released_error()}
    end
  end

  # `wait/1` with the stack of a rejection, or `nil`: `{outcome, stack}`.
  defp wait_stack(%__MODULE__{state: {status, _} = outcome, stack: stack})
       when status in [:fulfilled, :rejected],
       do: {outcome, stack}

  defp wait_stack(%__MODULE__{pid: pid}) when is_pid(pid) do
    ref = subscribe(pid, :stack)

    receive do
      {:web_promise, ^ref, outcome, stack} -> {outcome, stack}
      {:DOWN, ^ref, :process, _pid, _reason} -> {{:rejected, released_error()}, nil}
    end
  end

  @doc false
  # Asks a promise with a process for its outcome, and does not wait. The
  # calling process gets `{:web_promise, ref, outcome}`, or
  # `{:DOWN, ref, :process, pid, reason}` when the promise stopped first:
  # see `wait/1`. A `Web.EventSource` waits so for its fetch, thus it can
  # answer its other messages.
  @spec __subscribe__(t()) :: reference()
  def __subscribe__(%__MODULE__{pid: pid}) when is_pid(pid), do: subscribe(pid)

  @doc false
  # Asks a promise with a process to tell its settlement, and does not wait.
  # The calling process gets `{:web_promise, ref, :settled}`, or
  # `{:DOWN, ref, :process, pid, reason}` when the promise stopped first.
  # The process does not get the outcome, thus it does not handle the
  # promise: a rejection that no code handled has its report. See the step
  # Watch of `tla/Promise.tla`.
  @spec __watch__(t()) :: reference()
  def __watch__(%__MODULE__{pid: pid}) when is_pid(pid) do
    ref = Process.monitor(pid, alias: :reply_demonitor)
    send(pid, {:subscribe, ref, :settled})
    ref
  end

  # ---------------------------------------------------------------------------
  # Chaining
  # ---------------------------------------------------------------------------

  @typedoc "A callback of `then/3`, or `nil` for `undefined`."
  @type reaction :: (term() -> term()) | nil

  @doc """
  Returns a promise for the result of a callback, as
  `then(onFulfilled, onRejected)`.

  `on_fulfilled` gets the value of a fulfilled promise, and `on_rejected`
  gets the reason of a rejected promise. The callback that runs gives the
  value of the new promise. If it returns a promise, the new promise takes
  its outcome. If it raises, the new promise rejects.

  Each callback can be `nil`, as `undefined` in ECMAScript. With no
  `on_fulfilled`, the new promise fulfils with the value of the first
  promise. With no `on_rejected`, it rejects with the same reason.

  ## Examples

      iex> Web.Promise.reject(:bad) |> Web.Promise.then(nil, fn reason -> {:recovered, reason} end) |> Web.await()
      {:recovered, :bad}
  """
  @spec then(t() | term(), reaction(), reaction()) :: t()
  def then(promise, on_fulfilled, on_rejected \\ nil)
      when (is_function(on_fulfilled, 1) or is_nil(on_fulfilled)) and
             (is_function(on_rejected, 1) or is_nil(on_rejected)) do
    case {resolve(promise), on_fulfilled, on_rejected} do
      # A settled promise with no callback for its state: the new promise
      # has the same outcome, and needs no process.
      {%__MODULE__{state: {:rejected, _}} = rejected, _on_fulfilled, nil} ->
        rejected

      {%__MODULE__{state: {:fulfilled, _}} = fulfilled, nil, _on_rejected} ->
        fulfilled

      {upstream, on_fulfilled, on_rejected} ->
        mark_handled([upstream])

        new(fn resolve, reject ->
          upstream |> wait_stack() |> react(on_fulfilled, on_rejected, resolve, reject)
        end)
    end
  end

  # The steps "PerformPromiseThen": a callback that is `undefined` passes
  # the outcome on, with the stack of a rejection.
  defp react({{:fulfilled, value}, _stack}, nil, _on_rejected, resolve, _reject),
    do: resolve.(value)

  defp react({{:fulfilled, value}, _stack}, on_fulfilled, _on_rejected, resolve, _reject),
    do: resolve.(on_fulfilled.(value))

  defp react({{:rejected, _reason}, _stack} = rejected, _on_fulfilled, nil, resolve, reject),
    do: settle_with(rejected, resolve, reject)

  defp react({{:rejected, reason}, _stack}, _on_fulfilled, on_rejected, resolve, _reject),
    do: resolve.(on_rejected.(reason))

  @doc """
  Returns a promise that recovers from a rejection with `on_rejected`, as
  `catch()`. This is `then(promise, nil, on_rejected)`.

  If the first promise is fulfilled, the new promise has the same value.
  `nil` is `undefined`: the new promise has the outcome of the first
  promise.

  ## Examples

      iex> Web.Promise.reject(:bad) |> Web.Promise.catch(fn reason -> {:handled, reason} end) |> Web.await()
      {:handled, :bad}
  """
  @spec unquote(:catch)(t() | term(), reaction()) :: t()
  def unquote(:catch)(promise, on_rejected)
      when is_function(on_rejected, 1) or is_nil(on_rejected) do
    then(promise, nil, on_rejected)
  end

  @doc """
  Runs `on_finally` when the promise settles, and keeps the outcome, as
  `finally()`.

  If the callback raises, or returns a promise that rejects, the new promise
  rejects with that reason. `nil` is `undefined`: the new promise has the
  outcome of the first promise.

  ## Examples

      iex> test = self()
      iex> promise = Web.Promise.resolve(:value) |> Web.Promise.finally(fn -> send(test, :done) end)
      iex> Web.await(promise)
      :value
      iex> receive do
      ...>   :done -> :done
      ...> end
      :done
  """
  @spec finally(t() | term(), (-> term()) | nil) :: t()
  def finally(promise, nil), do: then(promise, nil, nil)

  def finally(promise, on_finally) when is_function(on_finally, 0) do
    upstream = resolve(promise)
    mark_handled([upstream])

    new(fn resolve, reject ->
      outcome = wait_stack(upstream)

      case wait_stack(resolve(on_finally.())) do
        {{:rejected, _reason}, _stack} = rejected -> settle_with(rejected, resolve, reject)
        {{:fulfilled, _}, _stack} -> settle_with(outcome, resolve, reject)
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Combinators
  # ---------------------------------------------------------------------------

  @doc """
  Returns a promise for the list of all values, as `Promise.all()`.

  The values are in the sequence of the input. A value that is not a
  promise is a fulfilled promise. The promise rejects when the first input
  promise rejects.

  ## Examples

      iex> Web.await(Web.Promise.all([Web.Promise.resolve(1), 2]))
      [1, 2]
  """
  @spec all(Enumerable.t()) :: t()
  def all(enumerable) do
    promises = Enum.map(enumerable, &resolve/1)

    combine(promises, &decide_all/1)
  end

  defp decide_all(outcomes) do
    cond do
      rejected = Enum.find(outcomes, &match?({:rejected, _}, &1)) ->
        rejected

      Enum.member?(outcomes, :pending) ->
        :pending

      true ->
        {:fulfilled, Enum.map(outcomes, fn {:fulfilled, value} -> value end)}
    end
  end

  @doc """
  Returns a promise for the list of all outcomes, as `Promise.allSettled()`.
  It does not reject.

  Each outcome is a map: `%{status: "fulfilled", value: value}` or
  `%{status: "rejected", reason: reason}`.

  ## Examples

      iex> Web.await(Web.Promise.all_settled([Web.Promise.resolve(1), Web.Promise.reject(:no)]))
      [%{status: "fulfilled", value: 1}, %{status: "rejected", reason: :no}]
  """
  @spec all_settled(Enumerable.t()) :: t()
  def all_settled(enumerable) do
    promises = Enum.map(enumerable, &resolve/1)

    combine(promises, &decide_all_settled/1)
  end

  defp decide_all_settled(outcomes) do
    if Enum.member?(outcomes, :pending) do
      :pending
    else
      {:fulfilled, Enum.map(outcomes, &outcome_record/1)}
    end
  end

  defp outcome_record({:fulfilled, value}), do: %{status: "fulfilled", value: value}
  defp outcome_record({:rejected, reason}), do: %{status: "rejected", reason: reason}

  @doc """
  Returns a promise for the first value that is fulfilled, as
  `Promise.any()`.

  If all input promises reject, the promise rejects with
  `Web.AggregateError`. Its field `errors` has the reasons, in the sequence
  of the input.

  ## Examples

      iex> Web.await(Web.Promise.any([Web.Promise.reject(:a), Web.Promise.resolve(:b)]))
      :b
      iex> catch_exit(Web.await(Web.Promise.any([Web.Promise.reject(:a), Web.Promise.reject(:b)]))).errors
      [:a, :b]
  """
  @spec any(Enumerable.t()) :: t()
  def any(enumerable) do
    promises = Enum.map(enumerable, &resolve/1)

    combine(promises, &decide_any/1)
  end

  defp decide_any(outcomes) do
    cond do
      fulfilled = Enum.find(outcomes, &match?({:fulfilled, _}, &1)) ->
        fulfilled

      Enum.member?(outcomes, :pending) ->
        :pending

      true ->
        errors = Enum.map(outcomes, fn {:rejected, reason} -> reason end)
        {:rejected, %AggregateError{errors: errors}}
    end
  end

  @doc """
  Returns a promise that takes the outcome of the first input promise that
  settles, as `Promise.race()`.

  The other input promises continue. An empty input gives a promise that
  stays pending.

  ## Examples

      iex> slow = Web.Promise.new(fn _resolve, _reject -> :ok end)
      iex> Web.await(Web.Promise.race([slow, Web.Promise.resolve(:fast)]))
      :fast
  """
  @spec race(Enumerable.t()) :: t()
  def race(enumerable) do
    promises = Enum.map(enumerable, &resolve/1)

    combine(promises, &decide_race/1)
  end

  defp decide_race(outcomes), do: Enum.find(outcomes, :pending, &(&1 != :pending))

  # ---------------------------------------------------------------------------
  # Internal API for the other modules of the library
  # ---------------------------------------------------------------------------

  @doc false
  # Makes a promise for a command to a stream or a socket. The command
  # continues to its end when the owner stops.
  @spec detached(executor()) :: t()
  def detached(executor) when is_function(executor, 2), do: __new__(executor, detached: true)

  @doc false
  # Returns the process that owns the promises and the streams that the
  # calling process makes.
  @spec owner() :: pid()
  def owner, do: Process.get(@owner_key) || self()

  @doc false
  # Makes `owner` the owner of the promises and the streams that the calling
  # process makes. A process that runs callbacks for a different process
  # uses this function.
  @spec put_owner(pid()) :: :ok
  def put_owner(owner) when is_pid(owner) do
    Process.put(@owner_key, owner)
    :ok
  end

  @doc false
  # Runs `fun` with `owner` as the owner of the promises and the streams
  # that it makes, and then restores the owner of the calling process.
  @spec with_owner(pid(), (-> result)) :: result when result: term()
  def with_owner(owner, fun) when is_pid(owner) and is_function(fun, 0) do
    previous = Process.put(@owner_key, owner)

    try do
      fun.()
    after
      if previous, do: Process.put(@owner_key, previous), else: Process.delete(@owner_key)
    end
  end

  @doc false
  # The default time that a settled promise or an ended stream stays
  # available.
  @spec default_linger() :: non_neg_integer() | :infinity
  def default_linger, do: Application.get_env(:web, :linger, @default_linger)

  @doc false
  # Tells a promise that its holder does not need the outcome. A settled
  # promise starts its linger time, as at a delivery, and it is handled. The
  # promise sends the outcome to a reference that is no alias, thus the
  # outcome goes nowhere. A stream uses this function for the promises of a
  # lock that it released: see "The promises of a released lock" in
  # `Web.Stream`. The release rejects a promise that was pending, thus the
  # promise has a process.
  @spec __forget__(t()) :: :ok
  def __forget__(%__MODULE__{pid: pid}) when is_pid(pid) do
    send(pid, {:subscribe, make_ref()})
    :ok
  end

  @doc false
  # Returns the outcome if the promise is settled, or `:pending`.
  @spec peek(t()) :: outcome() | :pending | :released
  def peek(%__MODULE__{state: {status, _} = outcome}) when status in [:fulfilled, :rejected] do
    outcome
  end

  def peek(%__MODULE__{pid: pid}) when is_pid(pid) do
    ref = Process.monitor(pid, alias: :reply_demonitor)
    send(pid, {:peek, ref})

    receive do
      {:web_promise, ^ref, state} -> state
      {:DOWN, ^ref, :process, _pid, _reason} -> :released
    end
  end

  # ---------------------------------------------------------------------------
  # Combinator engine
  # ---------------------------------------------------------------------------

  # `decide` gets the list of outcomes, with `:pending` for each promise that
  # is not settled. It returns the outcome of the combined promise, or
  # `:pending` to continue.
  defp combine(promises, decide) do
    outcomes = Enum.map(promises, &settled_or_pending/1)
    mark_handled(promises)

    case decide.(outcomes) do
      {:fulfilled, value} ->
        resolve(value)

      {:rejected, _reason} = rejected ->
        stack = Enum.find_value(promises, &(&1.state == rejected and &1.stack))
        %__MODULE__{state: rejected, stack: stack}

      :pending when promises == [] ->
        # An empty input to `race/1`: the promise does not settle.
        {promise, _resolve, _reject} = with_resolvers()
        promise

      :pending ->
        new(fn resolve, reject ->
          promises
          |> Enum.zip(outcomes)
          |> subscribe_to_pending()
          |> combine_loop(decide)
          |> settle_with(resolve, reject)
        end)
    end
  end

  # A chained promise and a combinator handle their inputs in the call, as
  # the last step of PerformPromiseThen of ECMAScript. A combinator that
  # knows its outcome at once does not wait for its inputs. The process of a
  # chained promise subscribes later: the owner can stop before that time,
  # and the input must not report a rejection that the code handled. The
  # message comes to the input before the stop of the process that sends it.
  defp mark_handled(promises) do
    for %__MODULE__{pid: pid} when is_pid(pid) <- promises, do: send(pid, :web_promise_handled)
    :ok
  end

  defp settled_or_pending(%__MODULE__{state: {status, _} = outcome})
       when status in [:fulfilled, :rejected],
       do: outcome

  defp settled_or_pending(%__MODULE__{}), do: :pending

  # Returns `{waiting, results}`. `waiting` maps each subscription to the
  # position of its promise. `results` maps each position to an outcome, or to
  # `:pending`.
  defp subscribe_to_pending(promises_and_outcomes) do
    promises_and_outcomes
    |> Enum.with_index()
    |> Enum.reduce({%{}, %{}}, fn
      {{%__MODULE__{pid: pid}, :pending}, index}, {waiting, results} ->
        {Map.put(waiting, subscribe(pid, :stack), index), Map.put(results, index, :pending)}

      {{_promise, outcome}, index}, {waiting, results} ->
        {waiting, Map.put(results, index, outcome)}
    end)
  end

  # Each step adds one outcome. To keep a large input fast, a step calls
  # `decide` with the new outcome only. That is sufficient to find an early
  # end: a rejection for `all/1`, a value for `any/1`, each outcome for
  # `race/1`. The full list goes to `decide` one time, at the end.
  defp combine_loop({waiting, results}, decide) when map_size(waiting) == 0 do
    0..(map_size(results) - 1)//1
    |> Enum.map(&Map.fetch!(results, &1))
    |> decide.()
  end

  # The loop takes only the answers to its subscriptions. A different
  # process can send a message to the executor, but it does not know the
  # references: the loop ignores the message.
  defp combine_loop({waiting, results}, decide) do
    receive do
      {:web_promise, ref, outcome, stack} when is_map_key(waiting, ref) ->
        combine_step({waiting, results}, decide, ref, {outcome, stack})

      {:DOWN, ref, :process, _pid, _reason} when is_map_key(waiting, ref) ->
        combine_step({waiting, results}, decide, ref, {{:rejected, released_error()}, nil})

      _other ->
        combine_loop({waiting, results}, decide)
    end
  end

  # An early end of one step is the outcome of the step: the first
  # rejection of `all/1`, the first fulfilment of `any/1`, and the outcome
  # of `race/1`. It keeps the stack of the outcome.
  defp combine_step({waiting, results}, decide, ref, {outcome, stack}) do
    {index, waiting} = Map.pop!(waiting, ref)

    case decide.([outcome, :pending]) do
      :pending -> combine_loop({waiting, Map.put(results, index, outcome)}, decide)
      ^outcome -> {outcome, stack}
    end
  end

  # ---------------------------------------------------------------------------
  # Cell process
  # ---------------------------------------------------------------------------

  defp start_cell(executor, opts) do
    token = make_ref()
    owner = owner()
    detached? = Keyword.get(opts, :detached, false)
    linger = Keyword.get_lazy(opts, :linger, &default_linger/0)
    unawaited = Keyword.get_lazy(opts, :unawaited, &Web.Application.unawaited_promise_timeout/0)
    # Only an executor runs code in the context of the caller.
    snapshot = if executor, do: Snapshot.new()
    # The global object of the promise gets the report of a rejection that
    # no code handled: see `report_unhandled/1`.
    host = EventLoop.host()

    # A cell has no supervisor: it monitors its owner, and it stops with its
    # rules. A supervisor is one process for all the cells, and each start
    # waits for it.
    pid =
      spawn(fn ->
        cell_init(%{
          token: token,
          owner: owner,
          detached?: detached?,
          linger: linger,
          unawaited: unawaited,
          handled?: Keyword.get(opts, :handled, false),
          host: host,
          executor: executor,
          snapshot: snapshot
        })
      end)

    {%__MODULE__{pid: pid}, token}
  end

  defp cell_init(%{owner: owner, executor: executor} = init) do
    Process.flag(:trap_exit, true)

    cell = %{
      token: init.token,
      linger: init.linger,
      unawaited: init.unawaited,
      detached?: init.detached?,
      owner: owner,
      owner_ref: Process.monitor(owner),
      owner_down?: false,
      executor: nil,
      # The time in the receive before a hibernation. A copy of the function
      # of the executor is in the heap of the cell from its start, with each
      # value that the function uses: it can be megabytes. It is garbage after
      # the end of the executor, and a process that waits collects no garbage.
      # Thus the cell then waits only in hibernation, which collects the
      # garbage, and makes the heap as small as the outcome. A hibernation
      # with a message in the mailbox does nothing: the cell handles its
      # messages first, and it hibernates again after each message.
      idle: :infinity,
      status: :pending,
      # The stacktrace of a rejection from an exception, or `nil`.
      stack: nil,
      adopt_ref: nil,
      waiters: [],
      # The references of `__watch__/1`: they get the settlement, and not
      # the outcome.
      watchers: [],
      # TRUE after the first delivery of the outcome.
      delivered?: false,
      # A delivery of the outcome, or a waiter, handles the promise.
      handled?: init.handled?,
      host: init.host
    }

    cell =
      if executor do
        %{cell | executor: start_executor(executor, init, self())}
      else
        cell
      end

    cell_loop(cell)
  end

  defp start_executor(executor, %{token: token, snapshot: snapshot} = init, cell_pid) do
    spawn_link(fn ->
      # A detached executor can continue after the owner stops. Thus it owns
      # the promises that it makes.
      if not init.detached?, do: put_owner(init.owner)
      # The executor acts for the global object of its caller: the response of a
      # `Web.fetch/2` in it is a task of the same event loop.
      if init.host, do: EventLoop.enter(init.host)
      resolve = settle_fun(cell_pid, token, :fulfilled)
      reject = settle_fun(cell_pid, token, :rejected)

      Snapshot.run(snapshot, fn ->
        try do
          executor.(resolve, reject)
        catch
          kind, reason ->
            stack = __STACKTRACE__
            reason = Exception.normalize(kind, reason, stack)
            send(cell_pid, {:settle, token, {:rejected, reason}, stack})
            :ok
        end
      end)
    end)
  end

  defp settle_fun(pid, token, status) do
    fn value ->
      send(pid, {:settle, token, {status, value}})
      :ok
    end
  end

  defp cell_loop(cell) do
    receive do
      {:settle, token, outcome} when token == cell.token ->
        cell |> handle_settle(outcome, nil) |> cell_loop()

      {:settle, token, outcome, stack} when token == cell.token ->
        cell |> handle_settle(outcome, stack) |> cell_loop()

      {:subscribe, ref} when is_reference(ref) ->
        cell |> handle_subscribe(ref) |> cell_loop()

      {:subscribe, ref, :stack} when is_reference(ref) ->
        cell |> handle_subscribe({:stack, ref}) |> cell_loop()

      {:subscribe, ref, :settled} when is_reference(ref) ->
        cell |> handle_watch(ref) |> cell_loop()

      {:peek, ref} when is_reference(ref) ->
        send(ref, {:web_promise, ref, public_status(cell.status)})
        cell_loop(cell)

      :web_promise_handled ->
        cell_loop(%{cell | handled?: true})

      {:web_promise, ref, outcome, stack} when ref == cell.adopt_ref ->
        cell |> settle(outcome, stack) |> cell_loop()

      {:DOWN, ref, :process, _pid, _reason} when ref == cell.adopt_ref ->
        cell |> settle({:rejected, released_error()}, nil) |> cell_loop()

      {:DOWN, ref, :process, _pid, _reason} when ref == cell.owner_ref ->
        if cell.detached? and is_pid(cell.executor) do
          cell_loop(%{cell | owner_down?: true})
        else
          stop_cell(cell)
        end

      # The function of the executor is now garbage: see `:idle` in
      # `cell_init/1`.
      {:EXIT, pid, reason} when pid == cell.executor ->
        %{cell | idle: 0} |> handle_executor_exit(reason) |> cell_loop()

      {:expire, token} when token == cell.token ->
        stop_cell(cell)

      # The time of the setting `:unawaited_promise_timeout` after the
      # settlement is complete, and no process got the outcome. The timer
      # starts at the settlement. After a delivery, the linger time applies,
      # and the message has no effect. See the step UnawaitedExpire of
      # `tla/Promise.tla`.
      {:unawaited, token}
      when token == cell.token and is_tuple(cell.status) and not cell.delivered? ->
        stop_cell(cell)

      # The cell traps exits only to know the stop of its executor. An exit
      # signal from a different process (a process that linked to the cell,
      # or a call of `Process.exit/2`) and each other message have no
      # effect. See the step StrayExit of `tla/Promise.tla`.
      _other ->
        cell_loop(cell)
    after
      cell.idle ->
        :erlang.hibernate()
        cell_loop(cell)
    end
  end

  # A resolve with a promise: take the outcome of that promise, with its
  # stack.
  defp handle_settle(%{status: :pending} = cell, {:fulfilled, %__MODULE__{} = inner}, _stack) do
    cond do
      inner.pid == self() ->
        error = %TypeError{message: "A promise cannot resolve to itself."}
        settle(cell, {:rejected, error}, nil)

      is_pid(inner.pid) ->
        %{cell | status: :adopting, adopt_ref: subscribe(inner.pid, :stack)}

      true ->
        settle(cell, inner.state, inner.stack)
    end
  end

  defp handle_settle(%{status: :pending} = cell, outcome, stack), do: settle(cell, outcome, stack)
  defp handle_settle(cell, _outcome, _stack), do: cell

  # The first delivery starts the linger time. A settlement with no delivery
  # starts the time of the setting `:unawaited_promise_timeout`. Only a
  # rejection keeps a stack. The look at the owner comes before the messages:
  # a process that gets the settlement can stop the owner at once, for example
  # the keeper of a `Web.ExtendableEvent`.
  defp settle(cell, outcome, stack) do
    stack = if match?({:rejected, _}, outcome), do: stack
    handled? = handled?(cell, outcome)
    Enum.each(cell.waiters, &deliver(&1, outcome, stack))
    Enum.each(cell.watchers, &tell_settled/1)
    settled = %{cell | status: outcome, stack: stack, adopt_ref: nil, waiters: [], watchers: []}
    settled = %{settled | handled?: handled?}

    if cell.waiters == [],
      do: start_unawaited_time(settled),
      else: start_linger_time(settled)
  end

  # A rejection after the stop of the owner has no report: the global
  # object stopped, and the rejection often comes from that stop, as the
  # rejection of the operations of a stream of the owner.
  defp handled?(%{handled?: true}, _outcome), do: true
  defp handled?(cell, {:rejected, _reason}), do: not Process.alive?(cell.owner)
  defp handled?(_cell, _fulfilled), do: false

  defp handle_subscribe(%{status: {_, _} = outcome} = cell, ref) do
    deliver(ref, outcome, cell.stack)
    start_linger_time(%{cell | handled?: true})
  end

  defp handle_subscribe(cell, ref), do: %{cell | waiters: [ref | cell.waiters], handled?: true}

  # A watcher does not handle the promise, and it does not start the linger
  # time.
  defp handle_watch(%{status: {_, _}} = cell, ref) do
    tell_settled(ref)
    cell
  end

  defp handle_watch(cell, ref), do: %{cell | watchers: [ref | cell.watchers]}

  defp tell_settled(ref), do: send(ref, {:web_promise, ref, :settled})

  defp handle_executor_exit(%{owner_down?: true} = cell, _reason) do
    stop_cell(%{cell | executor: nil})
  end

  defp handle_executor_exit(%{status: :pending} = cell, reason) when reason != :normal do
    settle(%{cell | executor: nil}, {:rejected, reason}, nil)
  end

  defp handle_executor_exit(cell, _reason), do: %{cell | executor: nil}

  # A waiter of `{:subscribe, ref, :stack}` gets the stack also.
  defp deliver({:stack, ref}, outcome, stack), do: send(ref, {:web_promise, ref, outcome, stack})
  defp deliver(ref, outcome, _stack), do: send(ref, {:web_promise, ref, outcome})

  defp start_linger_time(%{delivered?: true} = cell), do: cell

  defp start_linger_time(%{linger: linger} = cell) do
    if is_integer(linger), do: Process.send_after(self(), {:expire, cell.token}, linger)
    %{cell | delivered?: true}
  end

  defp start_unawaited_time(%{unawaited: time} = cell) do
    if is_integer(time), do: Process.send_after(self(), {:unawaited, cell.token}, time)
    cell
  end

  defp stop_cell(%{executor: executor} = cell) do
    if is_pid(executor), do: Process.exit(executor, :kill)
    report_unhandled(cell)
    exit(:normal)
  end

  # The steps "notify about rejected promises" of the HTML Standard, at the
  # stop of the promise: after the stop, no code can handle it. A handled
  # promise has no other step, and a promise with no rejection also. See
  # `tla/Promise.tla`.
  defp report_unhandled(%{status: {:rejected, reason}, handled?: false} = cell),
    do: Report.rejection(%__MODULE__{pid: self()}, reason, cell.host, cell.stack || [])

  defp report_unhandled(_cell), do: :ok

  defp public_status({_, _} = outcome), do: outcome
  defp public_status(_pending_or_adopting), do: :pending

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp subscribe(pid) do
    ref = Process.monitor(pid, alias: :reply_demonitor)
    send(pid, {:subscribe, ref})
    ref
  end

  # A subscription that gets the stack of a rejection also: the answer is
  # `{:web_promise, ref, outcome, stack}`. The stack is `nil` for an outcome
  # that has none.
  defp subscribe(pid, :stack) do
    ref = Process.monitor(pid, alias: :reply_demonitor)
    send(pid, {:subscribe, ref, :stack})
    ref
  end

  # In an executor: settles with an outcome, or with `{outcome, stack}`. A
  # rejection with a stack raises the reason again with the stack, thus the
  # catch of the executor keeps the stack.
  defp settle_with({{:rejected, reason}, stack}, _resolve, _reject) when is_list(stack),
    do: :erlang.raise(:throw, reason, stack)

  defp settle_with({outcome, _no_stack}, resolve, reject) when is_tuple(outcome),
    do: settle_with(outcome, resolve, reject)

  defp settle_with({:fulfilled, value}, resolve, _reject), do: resolve.(value)
  defp settle_with({:rejected, reason}, _resolve, reject), do: reject.(reason)

  defp released_error do
    %TypeError{
      message:
        "The promise is not available. Its owner stopped, or it released its outcome. " <>
          "Keep the awaited value, or set a longer time in `config :web, linger: ms`."
    }
  end
end

defimpl Inspect, for: Web.Promise do
  import Inspect.Algebra

  def inspect(%Web.Promise{} = promise, opts) do
    case Web.Promise.peek(promise) do
      {:fulfilled, value} -> concat(["#Web.Promise<resolved: ", to_doc(value, opts), ">"])
      {:rejected, reason} -> concat(["#Web.Promise<rejected: ", to_doc(reason, opts), ">"])
      :pending -> "#Web.Promise<pending>"
      :released -> "#Web.Promise<released>"
    end
  end
end
