defmodule Web.Internal.Lifetime do
  @moduledoc false

  # The lifetime promises of a `Web.ExtendableEvent`, and their keeper.
  #
  # The keeper is a process that has the promises of
  # `Web.ExtendableEvent.wait_until/2`. The owner of the promises is the
  # process of the handler: the promises stop with it. Thus the owner calls
  # `finish/1` at its end, and waits there until each promise settled.
  #
  # The keeper runs no code of the user, thus it answers each call at once,
  # also while the code of the handler runs in the owner. Its messages:
  #
  #   * `{tag, :add, reply, promise}`: the call of `wait_until/2`. The answer
  #     is `{reply, active?}`;
  #   * `{tag, :idle}`: the owner did all its work;
  #   * `{tag, :stop}`, to the owner: the event is not active any more. A
  #     keeper can stop with no message: the owner sees its stop.
  #
  # `Web.Internal.Listener.Connection` uses the keeper of `start/0`: see
  # `tla/ServerListener.tla`. `Web.Internal.PlugExchange` has a process that
  # is the keeper, and that also does other work for the exchange.

  alias Web.Promise

  @typedoc "The process of the keeper, and the reference of its messages."
  @type keeper :: {pid(), reference()}

  @typedoc "The references of the promises that did not settle, as the keys."
  @type promises :: %{optional(reference()) => true}

  @doc """
  Starts a keeper for the calling process, which is the owner of the
  promises. The keeper stops when the owner stops, or when the owner is in
  `finish/1` and each promise settled.
  """
  @spec start() :: keeper()
  def start do
    owner = self()
    tag = make_ref()
    {spawn(fn -> keep(tag, Process.monitor(owner), %{}, false) end), tag}
  end

  defp keep(_tag, _owner, promises, true) when promises == %{}, do: :ok

  defp keep(tag, owner, promises, idle?) do
    receive do
      {^tag, :add, reply, promise} ->
        keep(tag, owner, add(promises, reply, promise), idle?)

      {^tag, :idle} ->
        keep(tag, owner, promises, true)

      {:web_promise, ref, :settled} ->
        keep(tag, owner, Map.delete(promises, ref), idle?)

      {:DOWN, ^owner, :process, _pid, _reason} ->
        :ok

      # A promise stopped, for example with its owner.
      {:DOWN, ref, :process, _pid, _reason} ->
        keep(tag, owner, Map.delete(promises, ref), idle?)
    end
  end

  @doc """
  The owner did all its work. Returns when the event is not active any
  more, or when the keeper stopped.
  """
  @spec finish(keeper()) :: :ok
  def finish({pid, tag}) do
    monitor = Process.monitor(pid)
    send(pid, {tag, :idle})

    receive do
      {^tag, :stop} -> :ok
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    end
  end

  @doc """
  The steps "add lifetime promise to event", in the keeper. The keeper then
  gets `{:web_promise, ref, :settled}`, or the stop of the promise. A promise
  with no process is settled.
  """
  @spec add(promises(), reference(), Promise.t()) :: promises()
  def add(promises, reply, promise) do
    send(reply, {reply, true})

    case promise do
      %Promise{pid: nil} -> promises
      promise -> Map.put(promises, Promise.__watch__(promise), true)
    end
  end

  @doc """
  Refuses a promise, in the keeper: the event is not active.
  """
  @spec refuse(reference()) :: :ok
  def refuse(reply) do
    send(reply, {reply, false})
    :ok
  end
end
