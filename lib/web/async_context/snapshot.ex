defmodule Web.AsyncContext.Snapshot do
  @moduledoc """
  The values of the asynchronous context at one time, as
  `AsyncContext.Snapshot` of the TC39 proposal "AsyncContext".

  A snapshot keeps:

    * the value of each `Web.AsyncContext.Variable` of the process;
    * the metadata of `Logger` (`:logger`) of the process, for example a
      request ID or a trace ID;
    * the list `$callers` for the work of the process, as a `Task` gets it: the
      process, and then its own callers;
    * the abort signal of the request of `Web.fetch/2`.

  The proposal has only the variables. The library adds the other parts:
  see `Web.AsyncContext`. A `Web.Promise` and a stream take a snapshot,
  and run their callbacks in it, in a different process.

  A snapshot keeps the values of the variables that the calling process
  made, and, in the callback of `run/3`, of the variables of that
  snapshot. A variable that a different process made has no value in a
  snapshot of the calling process.

  ## Examples

      iex> :logger.update_process_metadata(%{request_id: "abc"})
      :ok
      iex> snapshot = Web.AsyncContext.Snapshot.new()
      iex> task = Task.async(fn ->
      ...>   Web.AsyncContext.Snapshot.run(snapshot, fn -> Logger.metadata()[:request_id] end)
      ...> end)
      iex> Task.await(task)
      "abc"

  `run/3` puts the values of the snapshot in the process for its callback
  only. After the callback, the process has its values from before again:

      iex> step = Web.AsyncContext.Variable.new(name: "step")
      iex> snapshot = Web.AsyncContext.Variable.run(step, :inside, fn ->
      ...>   Web.AsyncContext.Snapshot.new()
      ...> end)
      iex> Web.AsyncContext.Snapshot.run(snapshot, fn -> Web.AsyncContext.Variable.get(step) end)
      :inside
      iex> Web.AsyncContext.Variable.get(step)
      nil

  ## Cost

  A snapshot reads only the variables of the process, not all the process
  dictionary. Thus the cost of a snapshot grows with the number of the
  variables, not with the size of the process dictionary.
  """

  alias Web.AsyncContext
  alias Web.AsyncContext.Variable
  alias Web.Internal.Arity

  defstruct variables: %{},
            variable_registry: MapSet.new(),
            logger_metadata: %{},
            callers: [],
            ambient_signal: nil

  @typedoc "A snapshot. The fields are private."
  @type t :: %__MODULE__{
          variables: %{optional(term()) => term()},
          variable_registry: MapSet.t(),
          logger_metadata: map(),
          callers: [pid()],
          ambient_signal: Web.AbortSignal.t() | nil
        }

  @doc """
  Takes the current asynchronous context, as the constructor
  `new AsyncContext.Snapshot()`.

  The snapshot keeps the values of the variables of the process, the
  metadata of `Logger`, the list `$callers`, and the abort signal of the
  request of `Web.fetch/2`.

  ## Examples

      iex> snap = Web.AsyncContext.Snapshot.new()
      iex> is_struct(snap, Web.AsyncContext.Snapshot)
      true
  """
  @spec new() :: t()
  def new do
    registry_key = Variable.registry_key()
    registry = Process.get(registry_key, MapSet.new())

    %__MODULE__{
      variables: capture_variables(registry),
      variable_registry: registry,
      logger_metadata: capture_logger_metadata(),
      callers: capture_callers(),
      ambient_signal: Process.get(AsyncContext.ambient_signal_key())
    }
  end

  @doc """
  Runs `fun` in the context of the snapshot, as `snapshot.run(fn,
  ...args)`. `fun` gets the arguments of the list `args`. Returns the
  result of `fun`.

  While `fun` runs, the process has the values of the snapshot: the
  variables, the metadata of `Logger`, the list `$callers`, and the abort
  signal. A variable that has no value in the snapshot has no value in
  `fun`. After `fun`, the process has its values from before again, also
  when `fun` raises.

  ## Examples

      iex> var = Web.AsyncContext.Variable.new(name: "color")
      iex> snap = Web.AsyncContext.Variable.run(var, :blue, fn ->
      ...>   Web.AsyncContext.Snapshot.new()
      ...> end)
      iex> Web.AsyncContext.Snapshot.run(snap, fn ->
      ...>   Web.AsyncContext.Variable.get(var)
      ...> end)
      :blue
  """
  @spec run(t(), function(), list()) :: term()
  def run(%__MODULE__{} = snapshot, fun, args \\ []) when is_function(fun, length(args)) do
    state = capture_run_state(snapshot)

    install_snapshot_for_run(snapshot, state.managed_registry)

    try do
      apply(fun, args)
    after
      restore_run_state(state)
    end
  end

  @doc """
  Takes the current context, and returns a function that runs `fun` in it,
  as the static method `AsyncContext.Snapshot.wrap(fn)`.

  The new function has the arity of `fun`, from 0 to 20 arguments. Each
  call runs `fun` with its arguments, as `run/3` with a snapshot of the
  time of `wrap/1`, and returns the result of `fun`.

  ## Examples

      iex> var = Web.AsyncContext.Variable.new(name: "user")
      iex> greet = Web.AsyncContext.Variable.run(var, "ada", fn ->
      ...>   Web.AsyncContext.Snapshot.wrap(fn greeting ->
      ...>     greeting <> ", " <> Web.AsyncContext.Variable.get(var)
      ...>   end)
      ...> end)
      iex> greet.("hello")
      "hello, ada"
  """
  @spec wrap(function()) :: function()
  def wrap(fun) when is_function(fun) do
    snapshot = new()
    Arity.wrap(fun, &run(snapshot, fun, &1))
  end

  @doc false
  @spec restore(t()) :: :ok
  def restore(%__MODULE__{} = snapshot) do
    restore_variables(snapshot.variables)
    restore_variable_registry(snapshot.variable_registry)
    restore_logger_metadata(snapshot.logger_metadata)
    restore_callers(snapshot.callers)
    restore_ambient_signal(snapshot.ambient_signal)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Variable capture/restore — O(k) where k = registered variable count
  # ---------------------------------------------------------------------------

  defp capture_variables(registry) do
    Enum.reduce(registry, %{}, fn key, acc ->
      case Process.get(key, :__async_context_unset__) do
        :__async_context_unset__ -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  defp restore_variables(variables) do
    Enum.each(variables, fn {key, value} ->
      Process.put(key, value)
    end)
  end

  defp restore_variable_registry(registry) do
    registry_key = Variable.registry_key()
    existing = Process.get(registry_key, MapSet.new())
    Process.put(registry_key, MapSet.union(existing, registry))
  end

  # ---------------------------------------------------------------------------
  # Logger metadata
  # ---------------------------------------------------------------------------

  defp capture_logger_metadata do
    case :logger.get_process_metadata() do
      :undefined -> %{}
      metadata -> metadata
    end
  end

  defp restore_logger_metadata(metadata) when map_size(metadata) == 0, do: :ok

  defp restore_logger_metadata(metadata) do
    :logger.update_process_metadata(metadata)
  end

  # ---------------------------------------------------------------------------
  # $callers (Elixir supervision ancestry)
  # ---------------------------------------------------------------------------

  # The process that did the call of `new/0`, and its callers. A process that runs
  # a callback of a promise acts for the owner of the promise: the owner is in
  # the list, and that process is not. Thus the list does not grow with the
  # length of a chain of promises.
  defp capture_callers do
    owner = Web.Promise.owner()
    callers = Process.get(:"$callers", [])
    if owner in callers, do: callers, else: [owner | callers]
  end

  defp restore_callers(callers), do: apply_callers(callers)

  # A process is not its own caller: a snapshot can run in the process that
  # made it.
  defp apply_callers(callers) do
    case List.delete(callers, self()) do
      [] -> Process.delete(:"$callers")
      callers -> Process.put(:"$callers", callers)
    end
  end

  # ---------------------------------------------------------------------------
  # Ambient signal
  # ---------------------------------------------------------------------------

  defp restore_ambient_signal(nil), do: :ok

  defp restore_ambient_signal(signal) do
    Process.put(AsyncContext.ambient_signal_key(), signal)
  end

  # ---------------------------------------------------------------------------
  # Scoped run/3 helpers
  # ---------------------------------------------------------------------------

  defp capture_run_state(%__MODULE__{} = snapshot) do
    registry_key = Variable.registry_key()
    previous_registry = Process.get(registry_key, MapSet.new())
    managed_registry = MapSet.union(previous_registry, snapshot.variable_registry)

    %{
      registry_key: registry_key,
      previous_registry: previous_registry,
      managed_registry: managed_registry,
      previous_values: capture_variable_states(managed_registry),
      previous_logger_metadata: capture_raw_logger_metadata(),
      previous_callers: capture_process_value(:"$callers"),
      previous_ambient_signal: capture_process_value(AsyncContext.ambient_signal_key())
    }
  end

  defp install_snapshot_for_run(%__MODULE__{} = snapshot, managed_registry) do
    Process.put(Variable.registry_key(), managed_registry)
    apply_variable_states(managed_registry, snapshot.variables)
    apply_logger_metadata(snapshot.logger_metadata)
    apply_callers(snapshot.callers)
    apply_process_value(AsyncContext.ambient_signal_key(), snapshot.ambient_signal)
  end

  defp restore_run_state(state) do
    restore_variable_states(state.previous_values)

    restore_registry_after_run(
      state.registry_key,
      state.previous_registry,
      state.managed_registry
    )

    restore_raw_logger_metadata(state.previous_logger_metadata)
    restore_process_value(:"$callers", state.previous_callers)
    restore_process_value(AsyncContext.ambient_signal_key(), state.previous_ambient_signal)
  end

  defp capture_variable_states(registry) do
    Enum.into(registry, %{}, fn key ->
      {key, Process.get(key, :__async_context_unset__)}
    end)
  end

  defp apply_variable_states(registry, variables) do
    Enum.each(registry, fn key ->
      case Map.fetch(variables, key) do
        {:ok, value} -> Process.put(key, value)
        :error -> Process.delete(key)
      end
    end)
  end

  defp restore_variable_states(previous_values) do
    Enum.each(previous_values, fn
      {key, :__async_context_unset__} -> Process.delete(key)
      {key, value} -> Process.put(key, value)
    end)
  end

  defp restore_registry_after_run(registry_key, previous_registry, managed_registry) do
    current_registry = Process.get(registry_key, MapSet.new())
    new_keys = MapSet.difference(current_registry, managed_registry)
    Process.put(registry_key, MapSet.union(previous_registry, new_keys))
  end

  defp capture_raw_logger_metadata do
    case :logger.get_process_metadata() do
      :undefined -> :undefined
      metadata -> metadata
    end
  end

  defp apply_logger_metadata(metadata) when map_size(metadata) == 0 do
    :logger.unset_process_metadata()
  end

  defp apply_logger_metadata(metadata) do
    :logger.set_process_metadata(metadata)
  end

  defp restore_raw_logger_metadata(:undefined), do: :logger.unset_process_metadata()
  defp restore_raw_logger_metadata(metadata), do: :logger.set_process_metadata(metadata)

  defp capture_process_value(key) do
    Process.get(key, :__async_context_unset__)
  end

  defp apply_process_value(key, nil), do: Process.delete(key)
  defp apply_process_value(key, value), do: Process.put(key, value)

  defp restore_process_value(key, :__async_context_unset__), do: Process.delete(key)
  defp restore_process_value(key, value), do: Process.put(key, value)
end
