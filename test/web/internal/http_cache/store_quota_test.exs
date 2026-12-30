defmodule Web.Internal.HTTPCache.StoreQuotaTest do
  # The quota of the store of the HTTP cache, and a store that is not there. The
  # tests need the full store: they do not run at the same time as the others.
  use ExUnit.Case, async: false

  alias Web.Internal.HTTPCache.Store

  @body String.duplicate("a", 10_000)

  setup do
    restart()
    on_exit(&restart/0)
  end

  # The function also starts a store that a test stopped.
  defp restart do
    :ok = Supervisor.terminate_child(Web.Supervisor, Store)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Store)
    :ok
  end

  defp key(n), do: {"http://quota.test/#{n}", {:private, ""}}

  defp item(body \\ @body) do
    time = System.monotonic_time()
    %{body: body, vary: {[], ""}, date: 0, requested: time, received: time}
  end

  defp find(n), do: Store.find(key(n), fn _names -> "" end)
  defp size, do: :sys.get_state(Store).size

  test "the items whose last use is the oldest go away" do
    for n <- 1..8, do: Store.put(key(n), item(), 100_000)
    assert size() in 80_000..90_000
    {id, _item} = find(1)
    assert Store.used(id) == :ok

    # The ninth and the tenth are more than the quota: 7/8 of it stays.
    for n <- 9..10, do: Store.put(key(n), item(), 100_000)
    assert size() <= 87_500
    assert find(1)
    refute find(2)
    refute find(3)
    for n <- 4..10, do: assert(find(n))
  end

  test "an update obeys the quota" do
    for n <- 1..2, do: Store.put(key(n), item(), 100_000)
    {id, _item} = find(2)
    Store.update(id, item(), 15_000)
    refute find(1)
    assert find(2)
  end

  test "the size is 0 when each item is away" do
    for n <- 1..3, do: Store.put(key(n), item(), :infinity)
    assert size() > 30_000
    Store.invalidate(for n <- 1..3, do: elem(key(n), 0))
    assert %{size: 0, urls: urls, claims: claims} = :sys.get_state(Store)
    assert {urls, claims} == {%{}, %{}}
    assert :ets.info(Store, :size) == 0
  end

  test "the largest item is an eighth of the quota" do
    assert Store.item_limit(:infinity) == :infinity
    assert Store.item_limit(800) == 100
    assert Store.item_limit(1) == 1
  end

  test "with no store, each look-up is a miss, and no function fails" do
    :ok = Supervisor.terminate_child(Web.Supervisor, Store)
    assert find(1) == nil
    assert Store.used(make_ref()) == :ok
    assert Store.put(key(1), item(), 100_000) == :ok
    assert Store.update(make_ref(), item(), 100_000) == :ok
    assert Store.invalidate(["http://quota.test/1"]) == :ok
    refute Store.claim(make_ref())
  end
end
