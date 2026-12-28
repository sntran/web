defmodule Web.Test.Caches do
  @moduledoc false

  # The caches of the node, for the tests that need an empty store. All the
  # processes of the node share the store: such a test is not `async`.

  alias Web.Internal.CacheStore

  @doc "Removes each cache, with its items and its timer."
  def reset do
    for {name, _id} <- CacheStore.names(), do: CacheStore.delete(name)

    # A delete of all the items: a cache with no items and no name goes away.
    for {id, _cache} <- state().caches do
      call = {:batch, id, [{:delete, nil, %{}}], :infinity, :infinity}
      {:ok, true} = GenServer.call(CacheStore, call)
    end

    true = state() == %{caches: %{}, names: [], used: 0}
    :ok
  end

  @doc """
  The end of the time of the cache `id`, which has no name: the store gets the
  message of its timer. The function returns when the store has done it.
  """
  def expire(id) do
    case state().caches do
      %{^id => %{timer: timer}} -> send(CacheStore, {:timeout, timer, {:expire, id}})
      _no_items -> :ok
    end

    state()
    :ok
  end

  @doc "The state of the store."
  def state, do: :sys.get_state(CacheStore)
end
