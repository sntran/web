defmodule Web.Internal.EventTarget.Runner do
  @moduledoc false

  # The listener process of a message port or a broadcast channel: it fires
  # the events of the port or the channel, one at a time, in the sequence of
  # their tasks. The listeners are in a store (see
  # `Web.Internal.EventTarget.Store`), and each event goes through the steps
  # "dispatch" of the DOM Standard (see `Web.Internal.EventTarget.Dispatch`).
  #
  # A value that a listener throws does not stop the process: the dispatch
  # writes it to the log and continues, as a browser reports an exception
  # of a listener and continues.
  #
  # ## The gate
  #
  # The option `:gate` is an `:atomics` array with two slots. When the slot 1
  # is not 0, the process drops each event that it did not start. The owner
  # of a target closes the gate to stop the events immediately, also when
  # the mailbox of this process has events. The slot 2 is the counter of the
  # changes of the listeners: see "The copy of the owner" in
  # `Web.Internal.EventTarget.Store`.
  #
  # The gate is also the key of the process: a task and a stop must have
  # it. Only the owner of the target has the gate, thus a different process
  # cannot fire a trusted event, or stop the events of the target. The
  # process ignores each other message.

  use GenServer

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.Report

  @typedoc """
  A task makes its event in this process, immediately before the dispatch.
  `build` is a module, a function, and its arguments. The function returns
  the event, or `nil` for no event. `target` gets the event, and `store`
  has its listeners. A task that gives no event can have no store.
  `reply_to` gets `{:event_done, tag}` after the dispatch, or
  `{:event_returned, tag}` when the gate was closed.
  """
  @type task :: %{
          required(:build) => {module(), atom(), list()},
          required(:snapshot) => Snapshot.t(),
          required(:target) => term(),
          required(:store) => pid() | nil,
          optional(:reply_to) => {pid(), term()}
        }

  @spec start_link(:atomics.atomics_ref()) :: GenServer.on_start()
  def start_link(gate), do: GenServer.start_link(__MODULE__, gate)

  @doc "Adds a task to the events of the target. `gate` is the key. Does not wait."
  @spec run_task(pid(), :atomics.atomics_ref(), task()) :: :ok
  def run_task(pid, gate, %{build: {_module, _function, _args}} = task) when is_pid(pid) do
    GenServer.cast(pid, {:task, gate, task})
  end

  @doc """
  Stops the process after the event that it does now. `gate` is the key.
  Does not wait.
  """
  @spec stop(pid(), :atomics.atomics_ref()) :: :ok
  def stop(pid, gate) when is_pid(pid), do: GenServer.cast(pid, {:stop, gate})

  @impl true
  def init(gate) do
    Process.flag(:message_queue_data, :off_heap)
    {:ok, gate}
  end

  @impl true
  def handle_cast({:task, gate, task}, gate) do
    if :atomics.get(gate, 1) == 0 do
      if task.store, do: :ok = Store.keep_copy(task.store, gate)
      Snapshot.run(task.snapshot, fn -> fire(task) end)
      reply(task, :event_done)
    else
      reply(task, :event_returned)
    end

    {:noreply, gate}
  end

  def handle_cast({:stop, gate}, gate), do: {:stop, :normal, gate}

  # A task or a stop with no key.
  def handle_cast(_request, gate), do: {:noreply, gate}

  # A listener can send a message to this process. No code takes it.
  @impl true
  def handle_info(_message, gate), do: {:noreply, gate}

  # The steps "fire an event": the event is trusted. A task that gives no
  # event, or that fails, has no event.
  defp fire(%{build: {module, function, args}} = task) do
    case apply(module, function, args) do
      %{type: _type} = event -> Dispatch.dispatch(task.target, event, task.store, trusted: true)
      nil -> false
    end
  catch
    kind, reason -> Report.exception(kind, reason, __STACKTRACE__, "The task of an event failed.")
  end

  defp reply(%{reply_to: {pid, tag}}, result), do: send(pid, {result, tag})
  defp reply(_task, _result), do: :ok
end
