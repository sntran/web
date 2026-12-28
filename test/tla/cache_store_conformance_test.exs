defmodule Web.TLA.CacheStoreConformanceTest do
  # Compares the real store of the caches with `tla/CacheStore.tla`.
  #
  # A match reads its rows with the function `read` of
  # `Web.Internal.CacheStore.find/4`. The function of this test runs batches of
  # the real store between two reads of the match, and does the same steps on
  # the specification. Thus each batch comes at a moment that the test selects.
  #
  # The items of the specification are numbers. The body of the response of an
  # item is its number.
  #
  # The second part does the batches and the matches at the same time.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.CacheStore
  alias Web.Request
  alias Web.Response
  alias Web.Test.SpecModel

  @no_options %{ignore_search: false, ignore_vary: false}

  # ---------------------------------------------------------------------------
  # The steps of the specification
  # ---------------------------------------------------------------------------

  defp batch do
    frequency([
      {4, tuple({constant(:put), member_of(["a", "b"]), member_of(["plain", "vary"])})},
      {2, tuple({constant(:two), member_of(["plain", "vary"]), member_of(["plain", "vary"])})},
      {2, tuple({constant(:delete), member_of(["a", "b"])})},
      {1, constant(:fails)},
      {1, constant(:drop)}
    ])
  end

  defp match do
    fixed_map(%{
      url: member_of(["u1", "u2"]),
      value: member_of(["a", "b"]),
      # The batches before each read of the match, and before the answer of the
      # store.
      batches: list_of(list_of(batch(), max_length: 2), length: 9)
    })
  end

  property "a match gives the items that the specification gives, with batches between its reads" do
    check all(matches <- list_of(match(), min_length: 1, max_length: 4), max_runs: 120) do
      id = make_ref()
      # The first two items of the specification.
      {:ok, false} = batch(id, [put("u1", "b", "vary", 1)])
      {:ok, false} = batch(id, [put("u1", "a", "plain", 2)])

      model =
        SpecModel.start("CacheStore", [{"MaxBatches = 2", "MaxBatches = 1000"}])

      Enum.reduce(matches, model, &do_match(&1, &2, id))
      expire(id)
    end
  end

  # The model of the specification is in the dictionary of the process while
  # the match reads the rows.
  defp do_match(match, model, id) do
    query = %{"url" => match.url, "value" => match.value}
    Process.put(:model, SpecModel.step!(model, "Start", [query]))
    Process.put(:batches, match.batches)

    found = CacheStore.find(id, query(match.url, match.value), &read(&1, id), 2)

    result =
      if found == :ask do
        run_batches(id)
        step("Ask", [])
        CacheStore.items(id, query(match.url, match.value), @no_options)
      else
        if spec("rpc") == "items", do: step("CheckIndex", [])
        found
      end

    assert spec("rpc") == "done"
    assert spec("result") == number(result)
    assert MapSet.member?(MapSet.new(spec("valid")), number(result))
    assert_same_rows(id)
    step("Return", [])
    Process.delete(:batches)
    Process.delete(:model)
  end

  # A read of the match: first the batches of the test, then the step of the
  # specification. The match reads the index row at the start of a try, and
  # after the rows of the items.
  defp read(key, id) do
    run_batches(id)

    case key do
      {^id, _url} ->
        step(if(spec("rpc") == "index", do: "ReadIndex", else: "CheckIndex"), [])

      {^id, _url, shape, _values} ->
        step("ReadItem", [if(shape == [], do: "plain", else: "vary")])
    end

    :ets.lookup(CacheStore, key)
  end

  defp run_batches(id) do
    [batches | rest] = Process.get(:batches) ++ [[]]
    Process.put(:batches, rest)
    Enum.each(batches, &run_batch(&1, id))
  end

  # The store does a batch, with the delete of the rows, before it answers:
  # the two steps of the specification are one step here.
  defp run_batch({:put, value, shape}, id) do
    number = spec("clock") + 1
    {:ok, _removed?} = batch(id, [put("u1", value, shape, number)])
    step("BatchPut", ["u1", value, shape])
    clean()
  end

  defp run_batch({:two, shape1, shape2}, id) do
    number = spec("clock") + 1
    operations = [put("u1", "a", shape1, number), put("u2", "a", shape2, number + 1)]
    {:ok, _removed?} = batch(id, operations)
    step("BatchTwo", [shape1, shape2])
    clean()
  end

  defp run_batch({:delete, value}, id) do
    removed? = Enum.any?(["plain", value], &(spec("truth")["u1"][&1] != 0))
    assert batch(id, [delete("u1", value, false)]) == {:ok, removed?}
    step("BatchDelete", ["u1", value])
    clean()
  end

  defp run_batch(:fails, id) do
    operations = [put("u1", "a", "plain", 0), put("u1", "b", "vary", 0)]
    assert {:error, %Web.DOMException{name: "InvalidStateError"}} = batch(id, operations)
    step("BatchFails", ["u1"])
  end

  # The end of the time of the cache: the items of the two URLs go away. The
  # specification has the step for "u1", thus the test does it only when "u2"
  # has no items.
  defp run_batch(:drop, id) do
    if spec("index")["u1"]["shapes"] != MapSet.new() and
         Enum.all?(spec("truth")["u2"], fn {_slot, number} -> number == 0 end) do
      expire(id)
      step("Drop", ["u1"])
      clean()
    end
  end

  defp clean, do: step("Clean", [])

  defp step(action, args),
    do: Process.put(:model, SpecModel.step!(Process.get(:model), action, args))

  defp spec(name), do: SpecModel.get(Process.get(:model), name)

  # The rows of the real table are the rows of the specification: an item for
  # each number, an index row for each URL with items, and no other row.
  defp assert_same_rows(id) do
    items =
      for {{^id, url, shape, values}, _order, _request, response} <- :ets.tab2list(CacheStore),
          into: %{},
          do: {{url, slot(shape, values)}, String.to_integer(response.body)}

    expected =
      for {url, slots} <- spec("truth"), {slot, number} <- slots, number != 0, into: %{} do
        {{"http://a/" <> url, slot}, number}
      end

    assert items == expected
    assert :ets.match(CacheStore, {{id, :_, :_, :_}, :removed}) == []

    shapes =
      for {{^id, url}, _version, shapes} <- :ets.tab2list(CacheStore),
          into: %{},
          do: {url, shapes |> Enum.map(&if(&1 == [], do: "plain", else: "vary")) |> MapSet.new()}

    assert shapes ==
             for(
               {url, %{"shapes" => shapes}} <- spec("index"),
               shapes != MapSet.new(),
               into: %{},
               do: {"http://a/" <> url, MapSet.new(shapes)}
             )
  end

  # A cache with no name, with a timer that does not end in the test.
  defp batch(id, operations),
    do: GenServer.call(CacheStore, {:batch, id, operations, :infinity, 3_600_000})

  # The end of the timer of the cache, if it has items.
  defp expire(id) do
    case :sys.get_state(CacheStore).caches do
      %{^id => %{timer: timer}} -> send(CacheStore, {:timeout, timer, {:expire, id}})
      _no_items -> :ok
    end

    :sys.get_state(CacheStore)
  end

  defp slot([], []), do: "plain"
  defp slot(["x"], [value]), do: value

  defp request(url, value), do: Request.new("http://a/" <> url, headers: %{"x" => value})
  defp query(url, value), do: CacheStore.query(request(url, value))

  defp put(url, value, shape, number) do
    headers = if shape == "vary", do: %{"vary" => "X"}, else: %{}
    response = %{Response.new(nil, headers: headers) | body: Integer.to_string(number)}
    CacheStore.put(request(url, value), response)
  end

  defp delete(url, value, all?),
    do: {:delete, query(url, value), %{ignore_search: false, ignore_vary: all?}}

  defp number([]), do: 0
  defp number([{_request, response} | _items]), do: String.to_integer(response.body)

  # ---------------------------------------------------------------------------
  # Batches and matches at the same time
  # ---------------------------------------------------------------------------

  # Each batch has a put for each of the two URLs, with the same number. The
  # shape of the item of "u1" changes at each batch, and an item with the
  # value "b" keeps the shape "vary" in its index row. A reader takes the
  # number of "u2", then the number of "u1". The batches are atomic, thus each
  # match finds an item, and the number of "u1" is not less than the number of
  # "u2" before it.
  test "a reader sees all of a batch or nothing" do
    id = make_ref()
    {:ok, false} = batch(id, [put("u1", "b", "vary", 0)])
    {:ok, false} = batch(id, [put("u1", "a", "plain", 1), put("u2", "a", "plain", 1)])
    test = self()

    readers =
      for _reader <- 1..3 do
        spawn_link(fn -> send(test, {:reads, self(), read_all(id, 0)}) end)
      end

    for number <- 2..6_001 do
      shape = if rem(number, 2) == 0, do: "vary", else: "plain"
      {:ok, true} = batch(id, [put("u1", "a", shape, number), put("u2", "a", "plain", number)])
    end

    {:ok, true} = batch(id, [put("u2", "a", "plain", -1)])

    for reader <- readers do
      assert_receive {:reads, ^reader, reads}, 30_000
      assert reads > 0
    end

    expire(id)
  end

  defp read_all(id, reads) do
    case number(CacheStore.items(id, query("u2", "a"), @no_options)) do
      -1 ->
        reads

      second ->
        first = number(CacheStore.items(id, query("u1", "a"), @no_options))
        assert first >= second
        read_all(id, reads + 1)
    end
  end
end
