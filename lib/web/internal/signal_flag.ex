defmodule Web.Internal.SignalFlag do
  @moduledoc false

  # The source of the signal of a request that the plug `Web` serves: a flag,
  # and a signal with a process only for a use that needs one. Most handlers
  # do not use the signal of the request: thus their requests start no
  # process for it.
  #
  # The owner is a process that knows when the abort comes: the process W of
  # `Web.Internal.PlugExchange`. It has the state of `new/1`:
  #
  #   * the flag is an `:atomics` array of one number. `abort/1` sets it one
  #     time. Each process can read it, also after the stop of the owner.
  #     The array goes away with its last reference;
  #   * the controller of the signal with a process. The owner makes it for
  #     the first question of a user (see `answer/3`).
  #
  # The source is a `Web.AbortSignal` with the owner in the field `pid`, the
  # flag in the field `ref`, and `lazy: :flag`. Only the list of the sources
  # of a lazy signal has it. `Web.AbortSignal` reads the flag for each read
  # of the signal. For a subscription, or for the process of the lazy
  # signal, it asks the owner with `signal/1`.
  #
  # The specification is `tla/SignalFlag.tla`.

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.DOMException

  @enforce_keys [:flag]
  defstruct [:flag, :controller]

  @typedoc "The state of the owner."
  @type t :: %__MODULE__{flag: :atomics.atomics_ref(), controller: AbortController.t() | nil}

  # ---------------------------------------------------------------------------
  # The owner
  # ---------------------------------------------------------------------------

  @doc "A new flag, with no abort."
  @spec new() :: :atomics.atomics_ref()
  def new, do: :atomics.new(1, signed: true)

  @doc "The state of the owner of the flag."
  @spec owner(:atomics.atomics_ref()) :: t()
  def owner(flag), do: %__MODULE__{flag: flag}

  @doc "The signal of the flag, for the process `owner`."
  @spec source(pid(), :atomics.atomics_ref()) :: AbortSignal.t()
  def source(owner, flag), do: %AbortSignal{pid: owner, ref: flag, lazy: :flag}

  @doc """
  The answer to the question `{flag, :signal, reply}` of `signal/1`. With
  `open?`, an abort can come: the user gets the signal with a process.
  """
  @spec answer(t(), reference(), boolean()) :: t()
  def answer(state, reply, false) do
    send(reply, {reply, nil})
    state
  end

  # The process of the signal stops after its owner, which is this process,
  # when it has no use.
  def answer(%{controller: nil} = state, reply, true),
    do: answer(%{state | controller: AbortController.new()}, reply, true)

  def answer(%{controller: controller} = state, reply, true) do
    send(reply, {reply, controller.signal})
    state
  end

  @doc """
  Sets the flag. The owner then aborts the controller, if there is one: thus
  code that sees the abort also reads the flag.

  The value of the flag is the order of the abort, as in the store
  `Web.AbortSignal.Reasons`. An open flag has the value 0. The numbers of
  the runtime start at approximately -2^59: they never get to 0.
  """
  @spec set(t()) :: :ok
  def set(%{flag: flag}), do: :atomics.put(flag, 1, :erlang.unique_integer([:monotonic]))

  # ---------------------------------------------------------------------------
  # The users
  # ---------------------------------------------------------------------------

  @doc """
  The order and the reason of the abort of a source of this node, or `nil`.
  The reason is the reason of `AbortController.abort()`.
  """
  @spec entry(AbortSignal.t()) :: {integer(), DOMException.t()} | nil
  def entry(%AbortSignal{ref: flag}) do
    case :atomics.get(flag, 1) do
      0 -> nil
      order -> {order, DOMException.abort_error()}
    end
  end

  @doc """
  Tells if a source of a different node aborted. When that node is not
  available, or when no process on it has the flag, nothing knows the state:
  the source is aborted, as each signal whose process stopped.
  """
  @spec aborted_there?(AbortSignal.t()) :: boolean()
  def aborted_there?(%AbortSignal{ref: flag} = source) do
    :erpc.call(node(flag), __MODULE__, :entry, [source]) != nil
  catch
    :error, {:erpc, _reason} -> true
    :error, {:exception, :badarg, _stacktrace} -> true
  end

  @doc """
  Asks the owner for the signal with a process. `nil` tells that no abort
  can come after this time, or that the abort came: the caller then reads
  the flag.

  The owner answers at once: it runs no code of the user, and it waits for
  no process.
  """
  @spec signal(AbortSignal.t()) :: AbortSignal.t() | nil
  def signal(%AbortSignal{pid: owner, ref: flag}) do
    reply = Process.monitor(owner, alias: :reply_demonitor)
    send(owner, {flag, :signal, reply})

    receive do
      {^reply, signal} -> signal
      {:DOWN, ^reply, :process, _pid, _reason} -> nil
    end
  end
end
