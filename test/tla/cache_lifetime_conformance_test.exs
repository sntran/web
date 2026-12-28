defmodule Web.TLA.CacheLifetimeConformanceTest do
  # Compares the real store of the caches with `tla/CacheLifetime.tla`: the
  # time of a cache with no name, and the quota.
  #
  # The test makes a random list of operations. It does each operation on the
  # real store and on the specification, and compares the items of each cache,
  # the timers, and the size that the store counts.
  #
  # Each item has the same size. The quota has the space of two items and of the
  # name, but not of three items. The timers of the test do not end: the test
  # sends the message of a timer to the store. Thus the message of a timer that
  # the store canceled can come, as in the specification.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.Internal.CacheStore
  alias Web.Request
  alias Web.Response
  alias Web.Test.Caches
  alias Web.Test.SpecModel

  @name "n"
  @linger 3_600_000

  setup do
    Caches.reset()
    on_exit(&Caches.reset/0)
  end

  defp command do
    frequency([
      {2, constant(:open)},
      {2, constant(:delete_name)},
      {6, tuple({constant(:put), integer(1..3)})},
      {2, tuple({constant(:delete_item), integer(1..3)})},
      {3, tuple({constant(:end_of_timer), integer(0..9)})}
    ])
  end

  property "the store does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 24), max_runs: 200) do
      Caches.reset()

      model =
        SpecModel.start("CacheLifetime", [
          {"MaxCaches = 2", "MaxCaches = 3"},
          {"MaxWrites = 4", "MaxWrites = 1000"}
        ])

      # `ids` has the identifier of each cache of the specification, and
      # `timers` the reference of each token.
      system = %{model: model, ids: %{}, timers: %{}, number: 0}
      Enum.reduce(commands, system, &run/2)
    end
  end

  defp run(:open, system) do
    if SpecModel.enabled?(system.model, "Open") do
      {:ok, id} = GenServer.call(CacheStore, {:open, @name, quota()})
      model = SpecModel.step!(system.model, "Open")
      ids = Map.put(system.ids, SpecModel.get(model, "name"), id)
      compare(%{system | model: model, ids: ids})
    else
      system
    end
  end

  defp run(:delete_name, system) do
    exists? = SpecModel.enabled?(system.model, "DeleteName")
    assert GenServer.call(CacheStore, {:delete, @name, @linger}) == exists?

    if exists?,
      do: compare(%{system | model: SpecModel.step!(system.model, "DeleteName")}),
      else: system
  end

  # Each item has a URL of its own. The specification does not change the items
  # of a cache when the put fails.
  defp run({:put, cache}, system) do
    if SpecModel.enabled?(system.model, "Put", [cache]) do
      before = SpecModel.get(system.model, "items")
      model = SpecModel.step!(system.model, "Put", [cache])
      result = batch(system.ids[cache], [put(system.number)])

      if SpecModel.get(model, "items") == before do
        assert {:error, %Web.QuotaExceededError{} = error} = result
        assert error.quota == quota()
        assert error.requested > error.quota
      else
        assert result == {:ok, false}
      end

      compare(%{system | model: model, number: system.number + 1})
    else
      system
    end
  end

  defp run({:delete_item, cache}, system) do
    if SpecModel.enabled?(system.model, "DeleteItem", [cache]) do
      id = system.ids[cache]
      [{request, _response} | _items] = items(id)
      options = %{ignore_search: false, ignore_vary: false}
      assert batch(id, [{:delete, CacheStore.query(request), options}]) == {:ok, true}
      compare(%{system | model: SpecModel.step!(system.model, "DeleteItem", [cache])})
    else
      system
    end
  end

  # The message of one of the timers of the test, also of a timer that a later
  # write replaced. The specification sends the message of a timer only one
  # time, and only when it ends before its cancel. A message of the test that
  # the specification does not have must have no effect.
  defp run({:end_of_timer, index}, system) do
    timers = Enum.sort(system.timers)

    case Enum.at(timers, index) do
      nil ->
        system

      {{cache, token}, timer} ->
        send(CacheStore, {:timeout, timer, {:expire, system.ids[cache]}})
        running = SpecModel.get(system.model, "running")

        model =
          if [cache, token] in to_lists(running) do
            pair = {cache, token}

            system.model
            |> SpecModel.step!("Ends", [pair])
            |> SpecModel.step!("Expire", [pair])
          else
            system.model
          end

        compare(%{system | model: model, timers: Map.delete(system.timers, {cache, token})})
    end
  end

  defp to_lists(pairs),
    do: Enum.map(pairs, fn pair -> if is_tuple(pair), do: Tuple.to_list(pair), else: pair end)

  defp compare(system) do
    state = Caches.state()
    items = SpecModel.get(system.model, "items")
    timer = SpecModel.get(system.model, "timer")
    name = SpecModel.get(system.model, "name")

    timers =
      for {cache, id} <- system.ids, reduce: system.timers do
        timers ->
          assert length(items(id)) == count(items, cache)
          real = state.caches[id][:timer]

          # A cache with no items needs no timer: the real store then forgets
          # the cache. The specification keeps the timer, which has no effect.
          if cache == name or count(items, cache) == 0 do
            assert real == nil
            timers
          else
            assert is_reference(real)
            Map.put(timers, {cache, count(timer, cache)}, real)
          end
      end

    names = if name == 0, do: [], else: [{@name, system.ids[name]}]
    assert CacheStore.names() == names
    assert CacheStore.whereis(@name) == system.ids[name]

    name_size = if name == 0, do: 0, else: :erlang.external_size(@name)
    assert state.used == SpecModel.get(system.model, "used") * item_size() + name_size
    %{system | timers: timers}
  end

  # A function of the specification with the domain 1..n is a sequence.
  defp count(function, cache) when is_list(function), do: Enum.at(function, cache - 1)
  defp count(function, cache) when is_map(function), do: Map.fetch!(function, cache)

  defp batch(id, operations),
    do: GenServer.call(CacheStore, {:batch, id, operations, quota(), @linger})

  defp items(id), do: CacheStore.items(id, nil, %{ignore_search: false, ignore_vary: false})

  defp quota, do: 2 * item_size() + div(item_size(), 2)
  defp item_size, do: elem(put(0), 5)

  defp put(number) do
    url = "http://a/" <> String.pad_leading(Integer.to_string(number), 4, "0")
    CacheStore.put(Request.new(url), Response.new())
  end
end
