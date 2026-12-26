defmodule Web.Internal.CacheStore do
  @moduledoc false

  # The store of the `Web.Cache` objects of the node: the "name to cache map"
  # and the "request response lists" of the Service Workers Standard. The
  # specifications are `tla/CacheStore.tla` (the table and its readers) and
  # `tla/CacheLifetime.tla` (the time of a cache with no name, and the quota).
  #
  # ## The table
  #
  # The store is one process of the application, with a table (ETS) that each
  # process can read. Only the store writes: it does the algorithm "Batch
  # Cache Operations" for one batch after the other. The rows:
  #
  #   * `{:names, [{name, id}]}`: the caches in the sequence of their
  #     creation;
  #   * `{{:name, name}, id}`: the cache of a name;
  #   * `{{id, url}, version, shapes}`: the index row of a URL with no
  #     fragment. The shape of an item is the sorted list of the names in the
  #     header `Vary` of its response;
  #   * `{{id, url, shape, values}, order, request, response}`: an item.
  #     `values` are the values of the names of the shape in the headers of
  #     the request of the item. The numbers `order` give the sequence of the
  #     items in the list.
  #
  # Two items of a cache cannot have the same key: the second put removes the
  # first item, because its request matches it. Thus a match of a URL, the
  # usual operation, reads the index row and one row for each shape, also when
  # a client can make many items of one URL with its request headers. It sends
  # no message to the store.
  #
  # A batch is one insert of all its rows, which ETS does as one atomic step.
  # A row that goes away gets a mark in that insert, and the store deletes it
  # after the insert. `find/3` reads the index row two times: a different
  # version starts the read again. Thus a match never sees a part of a batch.
  #
  # The other queries (all the items, `ignore_search`, and `ignore_vary`) go to
  # the store. Its state has the keys of all the items, but not the requests
  # and the responses.
  #
  # ## A cache with no name
  #
  # "The existing DOM objects should remain functional" after
  # `CacheStorage.delete()`. A `Web.Cache` is a value: the store cannot know
  # when the last copy goes away. Thus a cache with no name keeps its items
  # for the linger time (the setting `:linger`) after the delete or after its
  # last write. Then the store removes them, and the object is an empty cache.
  # An object of a store that stopped is also a cache with no name.
  #
  # ## The quota
  #
  # The size of an item is the size of its request and its response with the
  # body, in the external term format. The size of all the items and the names
  # has the limit of the setting `:cache_quota`. The caller reads the settings:
  # a setting with a wrong value does not stop the store.

  use GenServer

  alias Web.Internal.LazyStream
  alias Web.Internal.Secret

  @table __MODULE__
  @max_tries 3
  @no_cache %{name: nil, timer: nil, size: 0, items: %{}}

  @typedoc "The identifier of a cache."
  @type id :: reference()

  @typedoc "A request that a query compares: the URL with no query, the URL, and the headers."
  @type query :: {String.t(), String.t(), Web.Headers.t()}

  @typedoc "The options of a query. The method is the work of the caller."
  @type options :: %{ignore_search: boolean(), ignore_vary: boolean()}

  @typedoc "An operation of a batch."
  @type operation ::
          {:put, query(), {[String.t()], [String.t() | nil]}, Web.Request.t(), Web.Response.t(),
           pos_integer()}
          | {:delete, query(), options()}

  @doc false
  def start_link(_init), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # ---------------------------------------------------------------------------
  # The functions of the callers
  # ---------------------------------------------------------------------------

  @doc "The names and the caches, in the sequence of their creation."
  @spec names() :: [{String.t(), id()}]
  def names do
    [{:names, names}] = lookup(:names)
    names
  end

  @doc "The cache of `name`, or `nil`."
  @spec whereis(String.t()) :: id() | nil
  def whereis(name) do
    case lookup({:name, name}) do
      [{_key, id}] -> id
      [] -> nil
    end
  end

  @doc "The cache of `name`. The store makes it if it does not exist."
  @spec open(String.t()) :: {:ok, id()} | {:error, Exception.t()}
  def open(name) do
    case whereis(name) do
      nil -> call({:open, name, Web.Application.cache_quota()})
      id -> {:ok, id}
    end
  end

  @doc "Removes the name of a cache. Returns `false` if it does not exist."
  @spec delete(String.t()) :: boolean()
  def delete(name), do: call({:delete, name, linger()})

  @doc """
  The request of a query, as the algorithm "Request Matches Cached Item"
  compares it. A URL has a `?` only at the start of its query, and a `#` only
  at the start of its fragment.
  """
  @spec query(Web.Request.t()) :: query()
  def query(%Web.Request{url: url, headers: headers}) do
    [url | _fragment] = url |> Web.URL.href() |> :binary.split("#")
    [base | _query] = :binary.split(url, "?")
    {base, url, headers}
  end

  @doc """
  The items of the cache `id` that match `query`, in the sequence of the list:
  the algorithm "Query Cache". `nil` gives all the items.
  """
  @spec items(id(), query() | nil, options()) :: [{Web.Request.t(), Web.Response.t()}]
  def items(id, query, options) do
    found =
      if query == nil or options.ignore_search or options.ignore_vary,
        do: :ask,
        else: find(id, query, &lookup/1)

    if found == :ask, do: call({:items, id, query, options}), else: found
  end

  @doc """
  The items that match with no option, from the table. `read` gives the rows of
  a key. Returns `:ask` when the store changed the URL at each try: the store
  then gives the answer. See `tla/CacheStore.tla`.
  """
  @spec find(id(), query(), (term() -> [tuple()]), pos_integer()) ::
          [{Web.Request.t(), Web.Response.t()}] | :ask
  def find(id, {_base, url, headers} = query, read, tries \\ @max_tries) do
    case read.({id, url}) do
      [{_key, version, [_ | _] = shapes}] ->
        rows = Enum.flat_map(shapes, &read.({id, url, &1, values(&1, headers)}))

        case read.({id, url}) do
          [{_key, ^version, _shapes}] -> in_sequence(rows)
          _changed when tries > 1 -> find(id, query, read, tries - 1)
          _changed -> :ask
        end

      # No index row, or an index row with no shapes that the store deletes.
      _no_items ->
        []
    end
  end

  @doc """
  The operation "put" of a request and a response. The body of the response is
  `nil` or a binary. The store keeps no part of a larger binary: a copy
  replaces each binary that refers to one, for example to the buffer of a
  connection.
  """
  @spec put(Web.Request.t(), Web.Response.t()) :: operation()
  def put(%Web.Request{} = request, %Web.Response{} = response) do
    query = own(query(request))
    shape = vary(response.headers)

    request =
      own(%{
        request
        | signal: nil,
          snapshot: nil,
          dispatcher: nil,
          options: [redirect: request.redirect]
      })

    response = own(%{response | snapshot: nil})
    item = {shape, values(shape, request.headers)}

    {:put, query, item, request, response,
     :erlang.external_size({query, item, request, response})}
  end

  @doc "The names in the header `Vary`: in lower case, sorted, each one time."
  @spec vary(Web.Headers.t()) :: [String.t()]
  def vary(headers) do
    case Web.Headers.__get_lower__(headers, "vary") do
      nil ->
        []

      value ->
        value
        |> String.split(",")
        |> Enum.map(&(&1 |> String.trim() |> String.downcase(:ascii)))
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> Enum.sort()
    end
  end

  @doc """
  The algorithm "Batch Cache Operations": all the operations, or none of them.
  Returns `{:ok, true}` when an operation "delete" removed an item.
  """
  @spec batch(id(), [operation()]) :: {:ok, boolean()} | {:error, Exception.t()}
  def batch(id, operations),
    do: call({:batch, id, operations, Web.Application.cache_quota(), linger()})

  defp linger do
    case Web.Promise.default_linger() do
      time when (is_integer(time) and time >= 0) or time == :infinity ->
        time

      time ->
        raise ArgumentError,
              "The setting :linger of :web must be an integer that is not negative, or " <>
                ":infinity, got: #{inspect(time)}"
    end
  end

  defp lookup(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> LazyStream.not_started!()
  end

  # The exit of a call has the call with its requests and responses: the error
  # does not have it.
  defp call(request) do
    GenServer.call(__MODULE__, request, :infinity)
  catch
    :exit, {:noproc, _call} -> LazyStream.not_started!()
    :exit, {_reason, _call} -> raise "The store of the caches stopped."
  end

  defp values(shape, headers), do: Enum.map(shape, &Web.Headers.__get_lower__(headers, &1))

  # A row with a mark has no request.
  defp in_sequence(rows) do
    items = for {_key, order, request, response} <- rows, do: {order, request, response}

    items
    |> List.keysort(0)
    |> Enum.map(fn {_order, request, response} -> {request, response} end)
  end

  defp own(binary) when is_binary(binary) do
    if :binary.referenced_byte_size(binary) > byte_size(binary),
      do: :binary.copy(binary),
      else: binary
  end

  defp own(map) when is_map(map),
    do: map |> :maps.to_list() |> own() |> :maps.from_list()

  defp own(list) when is_list(list), do: Enum.map(list, &own/1)
  defp own(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> own() |> List.to_tuple()
  defp own(term), do: term

  # ---------------------------------------------------------------------------
  # The store
  # ---------------------------------------------------------------------------

  # `caches` maps each identifier to a cache: its name (`nil` after a delete),
  # its timer, the size of its items, and the items. The items are maps in
  # maps: the URL with no query, the URL, the shape, the values, and then
  # `{order, size}`. `names` is the row of the names, and `used` is the size of
  # all the items and the names.
  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    :ets.insert(@table, {:names, []})
    {:ok, %{caches: %{}, names: [], used: 0}}
  end

  @impl true
  def handle_call({:open, name, quota}, _from, state) when is_binary(name) do
    case List.keyfind(state.names, name, 0) do
      {_name, id} ->
        {:reply, {:ok, id}, state}

      nil ->
        id = make_ref()

        case reserve(state, id, name_size(name), quota) do
          {:ok, state} ->
            names = state.names ++ [{name, id}]
            :ets.insert(@table, [{:names, names}, {{:name, name}, id}])
            caches = Map.put(state.caches, id, %{@no_cache | name: name})
            {:reply, {:ok, id}, %{state | caches: caches, names: names}}

          {:error, error} ->
            {:reply, {:error, error}, state}
        end
    end
  end

  def handle_call({:delete, name, linger}, _from, state) when is_binary(name) do
    case List.keytake(state.names, name, 0) do
      {{_name, id}, names} ->
        :ets.insert(@table, [{:names, names}, {{:name, name}, nil}])
        :ets.delete(@table, {:name, name})
        cache = %{Map.fetch!(state.caches, id) | name: nil}
        state = %{state | names: names, used: state.used - name_size(name)}
        {:reply, true, put_cache(state, id, cache, linger)}

      nil ->
        {:reply, false, state}
    end
  end

  def handle_call({:items, id, query, options}, _from, state) do
    keys =
      case state.caches do
        %{^id => cache} -> cache |> matches(query, options) |> Enum.map(&key(id, &1))
        _no_cache -> []
      end

    {:reply, keys |> Enum.flat_map(&:ets.lookup(@table, &1)) |> in_sequence(), state}
  end

  def handle_call({:batch, id, operations, quota, linger}, _from, state)
      when is_reference(id) and is_list(operations) do
    old = Map.get(state.caches, id, @no_cache)

    with {:ok, cache, changes, removed?} <- run(operations, old),
         {:ok, state} <- reserve(state, id, cache.size - old.size, quota) do
      write(id, cache, changes)
      {:reply, {:ok, removed?}, put_cache(state, id, cache, linger)}
    else
      {:error, error} -> {:reply, {:error, error}, state}
    end
  end

  # An answer for a call that the store does not know: with no answer, a caller
  # with no time limit waits with no end.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_call}, state}

  @impl true
  def handle_cast(_request, state), do: {:noreply, state}

  # The end of the time of a cache with no name. A message of a timer that is
  # not the last one of the cache has no effect.
  @impl true
  def handle_info({:timeout, timer, {:expire, id}}, state) when is_reference(timer) do
    case state.caches do
      %{^id => %{timer: ^timer}} -> {:noreply, remove(state, id)}
      _not_the_timer -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The state has header values of the requests, for example with the header
  # `Vary: Cookie`, and a message has requests and responses. A report has
  # only the counts.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %{caches: caches, used: used}} -> {:state, %{caches: map_size(caches), used: used}}
      {:message, _message} -> {:message, :hidden}
      {:log, _log} -> {:log, []}
      {key, value} -> {key, Secret.term(value)}
    end)
  end

  # ---------------------------------------------------------------------------
  # A batch
  # ---------------------------------------------------------------------------

  # The steps of the batch on the values of the state: a batch that fails has
  # no effect, which is the roll back of the Standard. An item whose order is
  # more than `first` is in the list `addedItems` of the Standard. Returns the
  # new cache, and the changes: a map from the key with no identifier to
  # `{order, request, response}` or `:removed`.
  defp run(operations, cache), do: run(operations, {:ok, cache, %{}, false}, unique())

  defp run([], result, _first), do: result

  defp run([operation | operations], {:ok, cache, _changes, _removed?} = result, first) do
    found = matches(cache, elem(operation, 1), options(operation))

    if Enum.any?(found, fn {_path, {order, _size}} -> order > first end),
      do: {:error, conflict()},
      else: run(operations, run_one(operation, found, result), first)
  end

  defp run_one(operation, found, {:ok, cache, changes, removed?}) do
    cache = Enum.reduce(found, cache, &remove_item/2)
    removed = Map.new(found, fn {path, _item} -> {path, :removed} end)
    {cache, changes} = add_item(operation, cache, Map.merge(changes, removed))
    {:ok, cache, changes, removed? or found != []}
  end

  defp options({:put, _query, _item, _request, _response, _size}),
    do: %{ignore_search: false, ignore_vary: false}

  defp options({:delete, _query, options}), do: options

  defp conflict do
    Web.DOMException.new(
      "Two requests of the operation match the same item of the cache.",
      "InvalidStateError"
    )
  end

  # The items of a cache that match a query, as pairs of the path of the item
  # and `{order, size}`.
  defp matches(cache, nil, _options) do
    for {base, urls} <- cache.items, item <- items_of(urls, base), do: item
  end

  defp matches(cache, {base, url, headers}, options) do
    urls = Map.get(cache.items, base, %{})
    urls = if options.ignore_search, do: urls, else: Map.take(urls, [url])

    if options.ignore_vary do
      items_of(urls, base)
    else
      for {url, shapes} <- urls,
          {shape, items} <- shapes,
          values = values(shape, headers),
          item = items[values],
          do: {[base, url, shape, values], item}
    end
  end

  defp items_of(urls, base) do
    for {url, shapes} <- urls, {shape, items} <- shapes, {values, item} <- items do
      {[base, url, shape, values], item}
    end
  end

  defp key(id, {[_base, url, shape, values], _item}), do: {id, url, shape, values}

  defp remove_item({path, {_order, size}}, cache),
    do: %{cache | items: delete_path(cache.items, path), size: cache.size - size}

  # A map with no items goes away.
  defp delete_path(map, [key]), do: Map.delete(map, key)

  defp delete_path(map, [key | keys]) do
    case map |> Map.fetch!(key) |> delete_path(keys) do
      empty when empty == %{} -> Map.delete(map, key)
      rest -> Map.put(map, key, rest)
    end
  end

  defp add_item({:delete, _query, _options}, cache, changes), do: {cache, changes}

  defp add_item(
         {:put, {base, url, _headers}, {shape, values}, request, response, size},
         cache,
         changes
       ) do
    path = [base, url, shape, values]
    order = unique()
    items = put_in(cache.items, Enum.map(path, &Access.key(&1, %{})), {order, size})

    {%{cache | items: items, size: cache.size + size},
     Map.put(changes, path, {order, request, response})}
  end

  # One insert has all the rows of the batch. Then the rows with a mark, and
  # the index rows with no shapes, go away.
  defp write(id, cache, changes) do
    version = unique()

    items =
      for {[_base, url, shape, values], change} <- changes do
        key = {id, url, shape, values}

        case change do
          :removed -> {key, :removed}
          {order, request, response} -> {key, order, request, response}
        end
      end

    indexes =
      for [base, url] <- changes |> Map.keys() |> Enum.map(&Enum.take(&1, 2)) |> Enum.uniq() do
        shapes = cache.items |> Map.get(base, %{}) |> Map.get(url, %{})
        {{id, url}, version, Map.keys(shapes)}
      end

    :ets.insert(@table, items ++ indexes)
    for {key, :removed} <- items, do: :ets.delete(@table, key)
    for {key, _version, []} <- indexes, do: :ets.delete(@table, key)
  end

  # A number that is more than each number before it, also after a new start of
  # the store.
  defp unique, do: System.unique_integer([:monotonic, :positive])

  # ---------------------------------------------------------------------------
  # The time and the quota
  # ---------------------------------------------------------------------------

  # Keeps a cache after a write. A cache with no name gets a new timer, and
  # goes away at once if it has no items.
  defp put_cache(state, id, %{name: nil} = cache, linger) do
    cancel(cache.timer)

    if cache.items == %{} do
      %{state | caches: Map.delete(state.caches, id)}
    else
      timer = if linger != :infinity, do: :erlang.start_timer(linger, self(), {:expire, id})
      %{state | caches: Map.put(state.caches, id, %{cache | timer: timer})}
    end
  end

  defp put_cache(state, id, cache, _linger),
    do: %{state | caches: Map.put(state.caches, id, cache)}

  defp cancel(nil), do: :ok
  defp cancel(timer), do: :erlang.cancel_timer(timer, async: true, info: false)

  # The size `more` for the cache `id`. When the quota has no space for it, the
  # other caches with no name go away first.
  defp reserve(state, id, more, quota) do
    needed = state.used + more

    if more <= 0 or needed <= quota,
      do: {:ok, %{state | used: needed}},
      else: evict(state, id, needed, quota)
  end

  defp evict(state, id, needed, quota) do
    unnamed = for {other, %{name: nil} = cache} <- state.caches, other != id, do: {other, cache}
    needed = needed - Enum.sum(for {_id, cache} <- unnamed, do: cache.size)

    if needed <= quota do
      state = Enum.reduce(unnamed, state, fn {other, _cache}, state -> remove(state, other) end)
      {:ok, %{state | used: needed}}
    else
      {:error, quota_error(quota, needed)}
    end
  end

  @doc false
  @spec quota_error(pos_integer(), pos_integer()) :: Web.QuotaExceededError.t()
  def quota_error(quota, needed) do
    Web.QuotaExceededError.new(
      "The caches need more than the setting cache_quota (#{quota} bytes).",
      quota: quota,
      requested: needed
    )
  end

  defp name_size(name), do: :erlang.external_size(name)

  # Removes a cache with no name. The index row of a URL goes away first: a
  # match then sees all the items of the URL, or none.
  defp remove(state, id) do
    {cache, caches} = Map.pop!(state.caches, id)
    cancel(cache.timer)

    for {_base, urls} <- cache.items, {url, _shapes} <- urls, do: :ets.delete(@table, {id, url})
    for item <- matches(cache, nil, nil), do: :ets.delete(@table, key(id, item))

    %{state | caches: caches, used: state.used - cache.size}
  end
end
