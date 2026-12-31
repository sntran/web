defmodule Web.AsyncContext do
  @moduledoc """
  The asynchronous context of the TC39 proposal "AsyncContext".

  The API is in two modules:

    * `Web.AsyncContext.Variable` - a variable with a value for a callback,
      and for the work that the callback starts, as
      `AsyncContext.Variable`;
    * `Web.AsyncContext.Snapshot` - the values of all the variables at one
      time, as `AsyncContext.Snapshot`.

  Each Erlang process has its own context. A `Web.Promise`, a stream, a
  timer, and each other function of the library that runs a callback in a
  different process take a snapshot: the callback then runs with the
  values of the caller. The listeners of a `Web.MessagePort` and of a
  `Web.BroadcastChannel` are different: they run in the empty context, as
  the proposal specifies for their events, with the metadata of `Logger`
  of the receiver. The plug `Web` gives its handler the values of the process
  that calls it. The listeners of the signal of the request, of a
  `Web.WebSocket`, and the handler of the setting `:service_worker` for a
  `Web.fetch/2` run in the empty context: the code of the caller does not
  cause their events directly.

  The library adds to a snapshot the parts of the context that Elixir and
  Erlang have: the metadata of `Logger`, the list `$callers`, and the
  abort signal of the request of `Web.fetch/2`. The proposal has no such
  parts.

  ## Examples

      iex> request_id = Web.AsyncContext.Variable.new(name: "request_id")
      iex> Web.AsyncContext.Variable.run(request_id, "req-42", fn ->
      ...>   Web.Promise.new(fn resolve, _reject ->
      ...>     resolve.(Web.AsyncContext.Variable.get(request_id))
      ...>   end)
      ...> end)
      ...> |> Web.await()
      "req-42"
  """

  @ambient_signal_key {__MODULE__, :ambient_signal}

  @doc false
  # With `nil`, the function runs with no ambient signal.
  @spec with_signal(Web.AbortSignal.t() | nil, (-> result)) :: result when result: var
  def with_signal(signal, fun)
      when (is_nil(signal) or is_struct(signal, Web.AbortSignal)) and is_function(fun, 0) do
    previous = Process.get(@ambient_signal_key)

    if signal,
      do: Process.put(@ambient_signal_key, signal),
      else: Process.delete(@ambient_signal_key)

    try do
      fun.()
    after
      case previous do
        nil -> Process.delete(@ambient_signal_key)
        prev -> Process.put(@ambient_signal_key, prev)
      end
    end
  end

  @doc false
  @spec ambient_signal_key() :: term()
  def ambient_signal_key, do: @ambient_signal_key
end
