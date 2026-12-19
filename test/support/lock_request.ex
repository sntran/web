defmodule Web.Test.LockRequest do
  @moduledoc false

  # A lock request for the callbacks of `Web.Internal.LockManager`, for a
  # test that runs the steps of the lock manager in its own process. Thus
  # the test controls the state, and counts the work of each step.

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.LockManager

  @doc """
  A request of `owner` for the lock `name`. Its callback holds the lock
  until `owner` stops, and its promise functions do nothing. `options`
  replaces fields of the request, for example `mode: "shared"`, `client:`,
  `signal:`, or `reject:`.
  """
  @spec new(String.t(), pid(), keyword()) :: map()
  def new(name, owner, options \\ []) do
    Map.merge(
      %{
        ref: make_ref(),
        name: name,
        mode: "exclusive",
        if_available: false,
        steal: false,
        signal: nil,
        subscription: nil,
        callback: fn _lock ->
          monitor = Process.monitor(owner)

          receive do
            {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
          end
        end,
        owner: owner,
        group_leader: Process.group_leader(),
        loop: nil,
        client: owner,
        snapshot: Snapshot.new(),
        resolve: fn _value -> :ok end,
        reject: fn _reason -> :ok end,
        pid: nil,
        monitor: nil,
        seq: 0
      },
      Map.new(options)
    )
  end

  @doc "The state of the lock manager after the message `message`."
  @spec handle(map(), term()) :: map()
  def handle(state, message) do
    {:noreply, state} = LockManager.handle_info(message, state)
    state
  end
end
