defmodule Web.Internal.HTTPCache.Store do
  @moduledoc false

  # The responses of the HTTP cache of `Web.fetch/2`: see
  # `Web.Internal.HTTPCache.Rules` for the rules of RFC 9111. The specification
  # is `tla/HTTPCache.tla`.
  #
  # ## The table
  #
  # The store is one process of the application, with a table (ETS) that each
  # process can read. The rows:
  #
  #   * `{key, [{id, vary}]}`: the index row of a key, which is a URL and the
  #     identity of a request. `vary` has the names in the header `Vary`, and
  #     the digest of their values in the request;
  #   * `{id, item, used, size, key}`: a stored response. `used` is the time of
  #     its last use.
  #
  # A request reads the index row and the rows of the items with no message to
  # the store. An item that goes away between the two reads is a miss, and a
  # miss is always correct: the request goes to the network. The only write of a
  # request is the time `used` of a row that exists.
  #
  # ## The sequence of the responses
  #
  # Requests of one URL can be on the network at the same time, and the oldest
  # response can come last. Three rules keep it out of the store:
  #
  #   * An unsafe request, such as POST, removes the responses of its URL. A
  #     response to a request that started before that time can have the old
  #     state: the store refuses it. Thus a process that changed a resource
  #     never gets the old one from the cache.
  #   * The quota can remove an item at each time. A response to a request that
  #     started before the receipt of that item can be older than the item: the
  #     store refuses it too.
  #   * RFC 9111 (section 4): with more than one response, the cache uses the
  #     one with the last `Date`. When the request of a new response started
  #     before the receipt of the stored one, the store thus compares the two
  #     dates. When it started after that time, the new response replaces the
  #     stored one: a clock of a server that went back has no effect.
  #
  # The first two rules are one time for a URL: the barrier. The store keeps it
  # for a group of URLs, thus the memory for the barriers has a limit. A URL of
  # the same group only loses the store of a response one time.
  #
  # ## The refresh
  #
  # With `stale-while-revalidate`, a process in the background validates a
  # response that other requests use at the same time. Only one process does so
  # for an item: it claims the item, and the store monitors it.
  #
  # ## The quota
  #
  # The items have a limit for their total size: the setting
  # `:http_cache_quota`. A new item removes the items whose last use is the
  # oldest. No item is larger than an eighth of the limit: see `item_limit/1`.

  use GenServer

  alias Web.Internal.HTTPCache.Rules
  alias Web.Internal.Secret

  @table __MODULE__

  # The responses of one key with different values of the fields in `Vary`.
  @max_variants 100

  # The groups of URLs for the barriers.
  @groups 1_024

  @typedoc "The URL with no fragment, and the identity of a request."
  @type key :: {String.t(), Rules.identity()}

  @typedoc "The identifier of a stored response."
  @type id :: reference()

  @doc false
  def start_link(_init), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # ---------------------------------------------------------------------------
  # The functions of the requests
  # ---------------------------------------------------------------------------

  @doc """
  The stored response of `key` that matches a request, or `nil`: the last one,
  if there are more. `digest.(names)` gives the digest of the header fields
  `names` of the request.
  """
  @spec find(key(), ([String.t()] -> binary())) :: {id(), Rules.item()} | nil
  def find(key, digest) do
    index = lookup(key)
    names = index |> Enum.map(fn {_id, {names, _digest}} -> names end) |> Enum.uniq()
    digests = Map.new(names, &{&1, digest.(&1)})

    case for {id, {names, value}} <- index, digests[names] == value, item = item(id), do: item do
      [] -> nil
      items -> Enum.max_by(items, fn {_id, item} -> {item.date, item.received} end)
    end
  end

  defp lookup(key) do
    case rows(key) do
      [{^key, index}] -> index
      [] -> []
    end
  end

  defp item(id) do
    case rows(id) do
      [{^id, item, _used, _size, _key}] -> {id, item}
      [] -> nil
    end
  end

  # With no store, for example before the application starts, each request goes
  # to the network.
  defp rows(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> []
  end

  @doc "A request used the item: it is the last one that goes away."
  @spec used(id()) :: :ok
  def used(id) do
    _exists? = :ets.update_element(@table, id, {3, now()})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Puts a response in the store. See "The sequence of the responses" for a
  response that the store refuses.
  """
  @spec put(key(), Rules.item(), pos_integer() | :infinity) :: :ok
  def put(key, item, quota), do: call({:put, key, item, size(key, item), quota})

  @doc """
  Replaces the item `id` after its validation. An item that is not in the store
  any more stays out of it.
  """
  @spec update(id(), Rules.item(), pos_integer() | :infinity) :: :ok
  def update(id, item, quota), do: call({:update, id, item, quota})

  @doc """
  The resources of the URLs changed, for example after an unsafe request: their
  items go away.
  """
  @spec invalidate([String.t()]) :: :ok
  def invalidate(urls), do: call({:invalidate, urls})

  @doc """
  The calling process refreshes the item `id`. Returns `false` if a different
  process does so, or if the item is not in the store. The claim ends with the
  process, or with the item.
  """
  @spec claim(id()) :: boolean()
  def claim(id), do: call({:claim, id}) == true

  @doc """
  The largest size of the body of an item, for a quota: a browser also uses an
  eighth of its cache.
  """
  @spec item_limit(pos_integer() | :infinity) :: pos_integer() | :infinity
  def item_limit(:infinity), do: :infinity
  def item_limit(quota), do: max(div(quota, 8), 1)

  # The cache is not necessary for a correct answer: with no store, the fetch
  # continues.
  defp call(request) do
    GenServer.call(__MODULE__, request, :infinity)
  catch
    :exit, _reason -> :ok
  end

  # The body is a binary that the processes share: it counts in full.
  defp size(key, item), do: :erlang.external_size({key, item})

  defp now, do: System.monotonic_time()

  # ---------------------------------------------------------------------------
  # The store
  # ---------------------------------------------------------------------------

  # `urls` maps each URL to the set of the identities that have an index row.
  # `size` is the size of all the items. `barriers` maps a group of URLs to
  # the time of its barrier. `claims` maps an item to the process that
  # refreshes it, and the monitor of that process.
  @impl true
  def init(nil) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{urls: %{}, size: 0, barriers: %{}, claims: %{}}}
  end

  @impl true
  def handle_call({:put, {url, _identity} = key, item, size, quota}, _from, state) do
    same = for {id, vary} <- lookup(key), vary == item.vary, do: id

    if before_barrier?(state, url, item) or Enum.any?(same, &newer?(&1, item)) do
      {:reply, :ok, state}
    else
      state = Enum.reduce(same, state, &delete/2)
      {:reply, :ok, state |> insert(key, item, size) |> evict(quota)}
    end
  end

  def handle_call({:update, id, item, quota}, _from, state) do
    case rows(id) do
      [{^id, _item, _used, _size, key}] ->
        state = delete(id, state)
        {:reply, :ok, state |> insert(key, item, size(key, item)) |> evict(quota)}

      [] ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:invalidate, urls}, _from, state) do
    time = now()

    state =
      Enum.reduce(urls, state, fn url, state ->
        ids =
          for identity <- Map.get(state.urls, url, []),
              {id, _vary} <- lookup({url, identity}),
              do: id

        Enum.reduce(ids, barrier(state, url, time), &delete/2)
      end)

    {:reply, :ok, state}
  end

  def handle_call({:claim, id}, {pid, _tag}, state) do
    if Map.has_key?(state.claims, id) or rows(id) == [] do
      {:reply, false, state}
    else
      {:reply, true, put_in(state.claims[id], {pid, Process.monitor(pid)})}
    end
  end

  # An answer for a call that the store does not know: with no answer, a caller
  # with no time limit waits with no end.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_call}, state}

  @impl true
  def handle_cast(_request, state), do: {:noreply, state}

  # The end of a process that refreshed an item.
  @impl true
  def handle_info({:DOWN, monitor, :process, pid, _reason}, state) do
    claims = Map.reject(state.claims, fn {_id, claim} -> claim == {pid, monitor} end)
    {:noreply, %{state | claims: claims}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The state has the URLs, and a message has a response: they can have
  # secrets. A report has only the counts.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %{urls: urls, size: size}} -> {:state, %{urls: map_size(urls), size: size}}
      {:message, _message} -> {:message, :hidden}
      {:log, _log} -> {:log, []}
      {key, value} -> {key, Secret.term(value)}
    end)
  end

  defp group(url), do: :erlang.phash2(url, @groups)

  # The barrier never goes back.
  defp barrier(state, url, time) do
    barriers = Map.update(state.barriers, group(url), time, &max(&1, time))
    %{state | barriers: barriers}
  end

  # The request started before the barrier of its URL.
  defp before_barrier?(state, url, item) do
    case state.barriers[group(url)] do
      nil -> false
      time -> item.requested <= time
    end
  end

  # The stored response came after the start of the request of the new one: the
  # dates give the sequence.
  defp newer?(id, new) do
    [{^id, stored, _used, _size, _key}] = rows(id)
    new.requested <= stored.received and new.date < stored.date
  end

  # The row of the item comes before the index row: a request that reads the
  # index row finds the item.
  defp insert(state, {url, identity} = key, item, size) do
    id = make_ref()
    index = [{id, item.vary} | lookup(key)]
    :ets.insert(@table, [{id, item, now(), size, key}, {key, index}])

    identities = state.urls |> Map.get(url, MapSet.new()) |> MapSet.put(identity)
    state = %{state | urls: Map.put(state.urls, url, identities), size: state.size + size}

    case Enum.drop(index, @max_variants) do
      [] -> state
      [{last, _vary}] -> remove_with_barrier(last, state)
    end
  end

  # The item goes away with no newer item in its place: see "The sequence of the
  # responses".
  defp remove_with_barrier(id, state) do
    [{^id, item, _used, _size, {url, _identity}}] = rows(id)
    delete(id, barrier(state, url, item.received))
  end

  defp delete(id, state) do
    [{^id, _item, _used, size, key}] = :ets.take(@table, id)
    delete_index(%{state | size: state.size - size, claims: release(state.claims, id)}, id, key)
  end

  defp delete_index(state, id, {url, identity} = key) do
    case List.keydelete(lookup(key), id, 0) do
      [] ->
        :ets.delete(@table, key)
        identities = MapSet.delete(state.urls[url], identity)

        if MapSet.size(identities) == 0,
          do: %{state | urls: Map.delete(state.urls, url)},
          else: put_in(state.urls[url], identities)

      index ->
        :ets.insert(@table, {key, index})
        state
    end
  end

  defp release(claims, id) do
    case Map.pop(claims, id) do
      {nil, claims} ->
        claims

      {{_pid, monitor}, claims} ->
        Process.demonitor(monitor, [:flush])
        claims
    end
  end

  # The items whose last use is the oldest go away. The store then has an eighth
  # of the quota for the next items: the sort of the items costs more than the
  # other work.
  defp evict(%{size: size} = state, quota) when size <= quota, do: state

  defp evict(state, quota) do
    @table
    |> :ets.select([{{:"$1", :_, :"$2", :_, :_}, [], [{{:"$2", :"$1"}}]}])
    |> Enum.sort()
    |> Enum.reduce_while(state, fn {_used, id}, state ->
      if state.size > quota - div(quota, 8),
        do: {:cont, remove_with_barrier(id, state)},
        else: {:halt, state}
    end)
  end
end
