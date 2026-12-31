defmodule Web.AsyncContext.Variable do
  @moduledoc """
  A variable of the asynchronous context, as `AsyncContext.Variable` of the
  TC39 proposal "AsyncContext".

  A variable has a value only in the callback of `run/4`, and in the work
  that a `Web.AsyncContext.Snapshot` of that callback runs. A promise and a
  stream of this library take a snapshot, thus their callbacks see the
  value in a different process.

  ## Examples

      iex> var = Web.AsyncContext.Variable.new(name: "trace")
      iex> Web.AsyncContext.Variable.run(var, "abc-123", fn ->
      ...>   Web.AsyncContext.Variable.get(var)
      ...> end)
      "abc-123"

  With no value, `get/1` gives the default value:

      iex> var = Web.AsyncContext.Variable.new(name: "color", default_value: :blue)
      iex> Web.AsyncContext.Variable.get(var)
      :blue

  `Web.AsyncContext.Snapshot.new/0` keeps the values of all the variables,
  and `Web.AsyncContext.Snapshot.run/3` uses them again.

  ## A variable for an application

  Make a variable one time, in an attribute of a module, and give it with a
  function. All the processes can then use it:

      defmodule MyApp.Context do
        @user Web.AsyncContext.Variable.new(name: "user")

        def run(user, fun), do: Web.AsyncContext.Variable.run(@user, user, fun)
        def user, do: Web.AsyncContext.Variable.get(@user)
      end
  """

  # The `[[AsyncContextMapping]]` of the proposal: a map from the key of each
  # variable that has a value to this value, in the process dictionary. An empty
  # map has no entry. `run/4` and `Web.AsyncContext.Snapshot.run/3` swap the full
  # map, thus a process has no data of a variable after the function.
  @mapping {__MODULE__, :mapping}

  defstruct name: "", key: nil, default_value: nil

  @typedoc "A variable. The field `key` is private."
  @type t :: %__MODULE__{name: String.t(), key: binary(), default_value: term()}

  @typedoc false
  @type mapping :: %{optional(binary()) => term()}

  @doc """
  Makes a variable, as the constructor `new AsyncContext.Variable(options)`.

  ## Options

    * `:name` - the name of the variable, for a person that reads it. The
      value becomes a string. The default is `""`;
    * `:default_value` - the value of `get/1` when the variable has no
      value. The default is `nil`.

  ## Examples

      iex> var = Web.AsyncContext.Variable.new(name: "request_id")
      iex> var.name
      "request_id"
  """
  @spec new(keyword()) :: t()
  def new(options \\ []) when is_list(options) do
    %__MODULE__{
      name: options |> Keyword.get(:name, "") |> to_string(),
      # Not a reference: an attribute of a module cannot have a reference.
      key: :crypto.strong_rand_bytes(16),
      default_value: Keyword.get(options, :default_value)
    }
  end

  @doc """
  Returns the value of the variable, or its default value when it has no
  value, as `get()`.

  ## Examples

      iex> var = Web.AsyncContext.Variable.new(default_value: 42)
      iex> Web.AsyncContext.Variable.get(var)
      42
  """
  @spec get(t()) :: term()
  def get(%__MODULE__{key: key, default_value: default_value}) do
    Map.get(__mapping__(), key, default_value)
  end

  @doc """
  Runs `fun` with `value` as the value of the variable, as
  `run(value, fn, ...args)`. `fun` gets the arguments of the list `args`.
  Returns the result of `fun`.

  After `fun`, the variable has its value from before again, also when
  `fun` raises.

  ## Examples

      iex> var = Web.AsyncContext.Variable.new(name: "level")
      iex> Web.AsyncContext.Variable.run(var, 1, fn ->
      ...>   Web.AsyncContext.Variable.run(var, 2, fn ->
      ...>     Web.AsyncContext.Variable.get(var)
      ...>   end)
      ...> end)
      2
  """
  @spec run(t(), term(), function(), list()) :: term()
  def run(%__MODULE__{key: key} = _var, value, fun, args \\ [])
      when is_function(fun, length(args)) do
    previous = __mapping__()
    __swap__(Map.put(previous, key, value))

    try do
      apply(fun, args)
    after
      __swap__(previous)
    end
  end

  @doc false
  # The values of all the variables of the process, as `AsyncContextSnapshot` of
  # the proposal.
  @spec __mapping__() :: mapping()
  def __mapping__, do: Process.get(@mapping, %{})

  @doc false
  # Sets the values of all the variables of the process, as `AsyncContextSwap` of
  # the proposal.
  @spec __swap__(mapping()) :: :ok
  def __swap__(mapping) do
    if mapping == %{}, do: Process.delete(@mapping), else: Process.put(@mapping, mapping)
    :ok
  end
end
