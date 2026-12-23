defmodule Web.LockManager do
  @moduledoc """
  The lock manager of the Web Locks API, as `LockManager`, the object
  `navigator.locks`: a process asks for a lock on a resource by its name,
  and runs a callback while it holds the lock.

      result =
        Web.await(
          Web.LockManager.request("my cache", fn _lock ->
            update_cache()
          end)
        )

  The functions of this module act on the lock manager of the node:
  `Web.Navigator.locks/0` gives the empty struct of the `LockManager`
  object.

  ## The locks

  A lock has a name, and a mode: `"exclusive"` (the default) or
  `"shared"`. An exclusive lock has one holder. A shared lock can have
  more than one holder, and no exclusive holder at the same time. The
  requests of a name are in a queue: a request gets its lock when all the
  requests before it got their locks, or went away. Thus a shared request
  after an exclusive request waits, also when the held locks are shared.

  The callback gets a `Web.Lock`. The lock stays held until the result of
  the callback settles: a value, or a `Web.Promise`. Then the lock is
  released, and the promise of `request/3` settles with the result of the
  callback. An exception of the callback is a rejection.

  ## The scope

  In a browser, the locks are for one origin: all the tabs and the workers
  of the origin share them. In the library, all the processes of the node
  share one lock manager.

  A process is a client of the Standard (a global object). The client of a
  request is the owner of the promises of the calling process: a callback
  that makes a request makes it for the same client. When a client stops,
  its requests that wait go away, the callbacks of its requests stop, and
  its locks are released. When the process of a callback stops, its lock
  is released. `query/0` gives each lock and each request with the client
  id of its client: a string that is fixed for each process.

  ## The callback

  The callback runs in a new process, which the lock manager starts when
  it grants the lock. The callback has the `Web.AsyncContext` values of
  the caller, and the promises and the streams that it makes belong to the
  owner of the caller. The process has the group leader of the caller:
  the output of the callback goes to the output of the caller. A request
  that waits has no process. A request costs two messages: the request,
  and the release. A grant, a release, an abort by a signal, and the stop
  of a client cost constant time for each request that they change: they
  do not read the other locks, also when many processes hold a shared
  lock.

  A runtime of a host, for example a runtime of JavaScript, can give a
  global object an event loop. Then the callback runs in a task of that
  event loop, after the script that made the request, as the Standard
  specifies. Plain Elixir has no event loop: the callback runs as soon as
  the lock is granted.

  ## The process of the lock manager

  The lock manager is one process of the node. It does not wait for a
  different process: it sends the subscription to the signal of a request,
  and gets the answer later. Thus a signal process that does not answer
  stops only its own request. The lock manager ignores a message that it
  does not expect: a `:DOWN` message of a monitor that it did not make, an
  abort message that the signal did not send, a call or a cast that it
  does not know, and a message with a wrong form.

  The supervisor of the library starts the lock manager again when it
  stops. Each callback process has a link to the lock manager: when the
  lock manager stops, a callback process that does not trap exits stops
  too. The new lock manager grants no lock until each callback of the old
  lock manager released its lock or stopped. Thus two callbacks never hold
  the same exclusive lock. The promise of a callback that stopped rejects
  with a `Web.DOMException` `"AbortError"`. A request that waited in the
  old lock manager stays pending.

  ## Errors

  The promise of `request/3` rejects, and no request is made:

    * with `Web.TypeError` for a name that `to_string/1` cannot convert,
      options that are not a list, a callback that is not a function with 0
      or 1 arguments, a mode that is not `"exclusive"` or `"shared"`, or a
      signal that is not a `Web.AbortSignal`;
    * with a `Web.DOMException` `"NotSupportedError"` for a name that
      starts with `"-"`, the options `steal` and `if_available` together,
      the option `steal` with the mode `"shared"`, and the option `signal`
      with `steal` or `if_available`;
    * with the reason of the signal, for a signal that is aborted. The
      calling process does this check, as the Standard specifies.

  ## Examples

      iex> Web.await(Web.LockManager.request("doc resource", fn lock -> lock.mode end))
      "exclusive"
      iex> Web.await(Web.LockManager.request("doc resource", [mode: "shared"], fn lock -> lock.mode end))
      "shared"

      iex> catch_exit(Web.await(Web.LockManager.request("-doc", fn _lock -> :ok end))).name
      "NotSupportedError"
  """

  alias Web.Internal.LockManager, as: Manager

  # The `LockManager` object of the node: the target of the functions of
  # this module.
  defstruct []

  @typedoc "The `LockManager` object of the node."
  @type t :: %__MODULE__{}

  @typedoc ~s(The mode of a lock: `"exclusive"` or `"shared"`.)
  @type mode :: String.t()

  @typedoc """
  The callback of a request: it gets the `Web.Lock`, or `nil` when the
  option `if_available` is true and the lock is not available. A function
  with no argument is also a callback.
  """
  @type callback :: (Web.Lock.t() | nil -> term()) | (-> term())

  @typedoc """
  The options of a request, as the dictionary `LockOptions`:

    * `:mode` - `"exclusive"` (the default) or `"shared"`;
    * `:if_available` - if `true`, the request does not wait: the callback
      gets `nil` when the lock is not available now. The default is
      `false`;
    * `:steal` - if `true`, the held locks of the name are released, and
      the request gets the lock at once. The promises of the released locks
      reject with a `Web.DOMException` `"AbortError"`, and their callbacks
      continue. The default is `false`;
    * `:signal` - a `Web.AbortSignal`. When it aborts before the callback
      starts, the request goes away, and the promise rejects with the
      reason of the signal.
  """
  @type options :: [
          mode: mode(),
          if_available: boolean(),
          steal: boolean(),
          signal: Web.AbortSignal.t()
        ]

  @typedoc """
  The information about one held lock or one request, as the dictionary
  `LockInfo`.
  """
  @type info :: %{name: String.t(), mode: mode(), client_id: String.t()}

  @doc """
  Asks for a lock on the resource `name`, and runs `callback` when the lock
  is granted, as `request(name, options, callback)`. Returns a promise of
  the result of the callback. See "Errors" for the promises that reject at
  once.

  The name becomes a string with `to_string/1`, as the Standard converts
  the name to a `DOMString`: `nil` becomes `"null"`, as `null` does.

  ## Examples

      iex> Web.await(Web.LockManager.request("doc queue", [if_available: true], fn lock -> lock != nil end))
      true

      iex> {held, release, _reject} = Web.Promise.with_resolvers()
      iex> first = Web.LockManager.request("doc held", fn _lock -> held end)
      iex> Web.await(Web.LockManager.query()).held |> Enum.map(& &1.name) |> Enum.member?("doc held")
      true
      iex> Web.await(Web.LockManager.request("doc held", [if_available: true], fn lock -> lock end))
      nil
      iex> release.(:done)
      iex> Web.await(first)
      :done
  """
  @spec request(String.t(), options(), callback()) :: Web.Promise.t()
  def request(name, options \\ [], callback) do
    name = convert_name(name)
    {mode, if_available, steal, signal} = convert_options(options)
    callback = convert_callback(callback)
    signal = check!(name, mode, if_available, steal, signal)
    Manager.request(name, mode, if_available, steal, signal, callback)
  catch
    {:rejected, reason} -> Web.Promise.reject(reason)
  end

  @doc """
  Gives a promise of the state of the lock manager, as `query()`: a map
  with `held`, the held locks, and `pending`, the requests that wait. Each
  one is a map with `name`, `mode`, and `client_id`, as the dictionary
  `LockInfo`.

  `held` has the locks in the sequence of their grants. `pending` has the
  requests of each name in the sequence of its queue.

  ## Examples

      iex> %{held: held, pending: pending} = Web.await(Web.LockManager.query())
      iex> {is_list(held), is_list(pending)}
      {true, true}
  """
  @spec query() :: Web.Promise.t()
  def query, do: Web.Promise.resolve(Manager.query())

  defp convert_name(name) when is_binary(name), do: name
  defp convert_name(nil), do: "null"

  defp convert_name(name) do
    to_string(name)
  rescue
    Protocol.UndefinedError ->
      throw({:rejected, Web.TypeError.exception("The name is not a string: #{inspect(name)}.")})
  end

  # The conversion of the dictionary `LockOptions` of WebIDL.
  defp convert_options(options) when is_list(options) do
    mode = Keyword.get(options, :mode, "exclusive")

    if mode not in ["exclusive", "shared"] do
      throw({:rejected, Web.TypeError.exception("The mode is not a LockMode: #{inspect(mode)}.")})
    end

    signal =
      case Keyword.get(options, :signal) do
        nil -> nil
        value -> convert_signal(value)
      end

    {mode, truthy?(Keyword.get(options, :if_available)), truthy?(Keyword.get(options, :steal)),
     signal}
  end

  defp convert_options(options) do
    throw(
      {:rejected,
       Web.TypeError.exception("The options are not a keyword list: #{inspect(options)}.")}
    )
  end

  defp convert_signal(value) do
    Web.AbortSignal.__convert__(value)
  rescue
    error in Web.TypeError -> throw({:rejected, error})
  end

  defp truthy?(value), do: value not in [nil, false]

  defp convert_callback(callback) when is_function(callback, 1) or is_function(callback, 0),
    do: callback

  defp convert_callback(callback) do
    throw(
      {:rejected,
       Web.TypeError.exception("The callback is not a function: #{inspect(callback)}.")}
    )
  end

  # The checks of the method `request()`, then the check of an aborted
  # signal. The calling process does the check of the signal, thus the lock
  # manager does not wait for the process of a signal. For the same reason,
  # it gets the process of each source of the signal. Returns the signal
  # for the lock manager.
  defp check!(name, mode, if_available, steal, signal) do
    if String.starts_with?(name, "-"),
      do: not_supported("A name that starts with \"-\" is reserved."),
      else: check_options!(mode, if_available, steal, signal)

    check_signal!(signal)
  end

  defp check_signal!(signal) do
    signal = Web.AbortSignal.__with_processes__(signal)
    :ok = Web.AbortSignal.throw_if_aborted(signal)
    signal
  catch
    :error, reason -> throw({:rejected, reason})
  end

  defp check_options!(mode, if_available, steal, signal) do
    cond do
      steal and if_available ->
        not_supported("The options steal and ifAvailable cannot be used together.")

      steal and mode != "exclusive" ->
        not_supported("The option steal needs the mode \"exclusive\".")

      signal != nil and (steal or if_available) ->
        not_supported("The option signal cannot be used with steal or ifAvailable.")

      true ->
        :ok
    end
  end

  defp not_supported(message),
    do: throw({:rejected, Web.DOMException.new(message, "NotSupportedError")})
end
