defmodule Web.Internal.HTTPCache.StoreTest do
  # The store of the HTTP cache, with no network. The store is one process of
  # the application: each test has its own URLs. See
  # `test/tla/http_cache_conformance_test.exs` for the sequences of the steps.
  use ExUnit.Case, async: true

  alias Web.Internal.HTTPCache.Store
  alias Web.Test.Poll

  @quota 1_000_000_000

  defp url, do: "http://store.test/#{System.unique_integer([:positive])}"
  defp key(url \\ url()), do: {url, {:private, ""}}
  defp now, do: System.monotonic_time()

  # An item of the rules module: the store reads only these keys.
  defp item(changes \\ []) do
    time = now()

    Map.merge(
      %{
        status: 200,
        headers: [],
        protocol: :http1,
        body: "body",
        encoded_size: 4,
        vary: {[], ""},
        date: 0,
        requested: time,
        received: time,
        age: 0,
        lifetime: 10,
        grace: 0,
        validate?: false,
        strict?: false
      },
      Map.new(changes)
    )
  end

  defp find(key, digest \\ fn _names -> "" end) do
    with {_id, item} <- Store.find(key, digest), do: item.body
  end

  defp id(key), do: key |> Store.find(fn _names -> "" end) |> elem(0)

  describe "find/2 and put/3" do
    test "give the item of the key" do
      key = key()
      assert find(key) == nil
      assert Store.put(key, item(), @quota) == :ok
      assert find(key) == "body"
      assert find({elem(key, 0), {:shared, ""}}) == nil
    end

    test "a new item replaces the item with the same values of Vary" do
      key = key()
      Store.put(key, item(body: "1"), @quota)
      Store.put(key, item(body: "2"), @quota)
      assert find(key) == "2"
      assert [{^key, [_one]}] = :ets.lookup(Store, key)
    end

    test "each value of the fields in Vary has its item" do
      key = key()

      for value <- ["en", "fr"],
          do: Store.put(key, item(body: value, vary: {["a"], value}), @quota)

      digest = fn value -> fn ["a"] -> value end end
      assert find(key, digest.("en")) == "en"
      assert find(key, digest.("fr")) == "fr"
      assert find(key, digest.("de")) == nil
    end

    # RFC 9111, section 4: "a cache MUST use the most recent one (as determined
    # by the Date header field)".
    test "the last one of the responses that match answers" do
      key = key()
      Store.put(key, item(body: "old", vary: {["a"], ""}, date: 2), @quota)
      Store.put(key, item(body: "new", vary: {["b"], ""}, date: 3), @quota)
      Store.put(key, item(body: "first", vary: {["c"], ""}, date: 1), @quota)
      assert find(key) == "new"
    end

    test "a key has at most 100 items" do
      key = key()
      for n <- 1..101, do: Store.put(key, item(body: "#{n}", vary: {["a"], "#{n}"}), @quota)
      assert find(key, fn _names -> "1" end) == nil
      assert find(key, fn _names -> "2" end) == "2"
      assert find(key, fn _names -> "101" end) == "101"
    end

    test "an item that goes away between the two reads is a miss" do
      key = key()
      Store.put(key, item(), @quota)

      digest = fn _names ->
        Store.invalidate([elem(key, 0)])
        ""
      end

      assert Store.find(key, digest) == nil
    end
  end

  describe "the sequence of the responses" do
    test "a response to an older request with an older date does not replace the item" do
      key = key()
      old = item(body: "old", date: 1)
      Store.put(key, item(body: "new", date: 2), @quota)
      Store.put(key, old, @quota)
      assert find(key) == "new"
      Store.put(key, %{old | date: 2, body: "same date"}, @quota)
      assert find(key) == "same date"
    end

    test "a response to a new request replaces an item with a later date" do
      key = key()
      Store.put(key, item(body: "1", date: 9), @quota)
      Store.put(key, item(body: "2", date: 1), @quota)
      assert find(key) == "2"
    end

    test "a response to a request from before an unsafe request does not go in the store" do
      key = {url, _identity} = key()
      old = item(body: "old")
      assert Store.invalidate([url]) == :ok
      Store.put(key, old, @quota)
      assert find(key) == nil
      Store.put(key, item(body: "new"), @quota)
      assert find(key) == "new"
    end

    test "a response to a request from before an item that went away does not go in the store" do
      key = key()
      old = item(body: "old")
      Store.put(key, item(body: "new"), @quota)
      # A larger item in a store with a small quota.
      Store.put(key(), item(body: String.duplicate("a", 1_000)), 1)
      assert find(key) == nil
      Store.put(key, old, @quota)
      assert find(key) == nil
    end
  end

  describe "invalidate/1" do
    test "removes the items of each identity and of each variant" do
      url = url()
      keys = for identity <- [{:shared, "a"}, {:shared, "b"}, {:private, ""}], do: {url, identity}
      other = key()

      for key <- [other | keys],
          value <- ["1", "2"],
          do: Store.put(key, item(vary: {["a"], value}), @quota)

      assert Store.invalidate([url, url()]) == :ok
      for key <- keys, value <- ["1", "2"], do: assert(find(key, fn _names -> value end) == nil)
      assert find(other, fn _names -> "1" end) == "body"
      assert :ets.lookup(Store, hd(keys)) == []
      refute Map.has_key?(:sys.get_state(Store).urls, url)
    end
  end

  describe "update/3" do
    test "replaces an item, and does not make one that went away" do
      key = {url, _identity} = key()
      Store.put(key, item(), @quota)
      id = id(key)
      assert Store.update(id, item(body: "fresh"), @quota) == :ok
      assert find(key) == "fresh"
      assert Store.update(id, item(body: "again"), @quota) == :ok
      assert find(key) == "fresh"

      id = id(key)
      Store.invalidate([url])
      assert Store.update(id, item(), @quota) == :ok
      assert find(key) == nil
    end
  end

  describe "claim/1" do
    test "is for one process at a time, and ends with it" do
      key = key()
      Store.put(key, item(), @quota)
      id = id(key)
      pid = start_supervised!({Agent, fn -> nil end})
      claim = fn -> Agent.get(pid, fn _state -> Store.claim(id) end) end

      assert claim.()
      refute claim.()
      refute Store.claim(id)
      stop_supervised!(Agent)
      assert Poll.eventually(fn -> Store.claim(id) end)

      # The new item has no claim.
      Store.update(id, item(), @quota)
      refute Store.claim(id)
      assert Store.claim(id(key))
    end

    test "an item that is not in the store has no claim" do
      refute Store.claim(make_ref())
    end
  end

  describe "the store" do
    test "answers a call that it does not know, and ignores a message" do
      assert GenServer.call(Store, :unknown) == {:error, :unknown_call}
      assert GenServer.cast(Store, :unknown) == :ok
      send(Store, :unknown)
      assert is_map(:sys.get_state(Store))
    end

    test "gives no URL and no response in a report" do
      key = {url, _identity} = key()
      Store.put(key, item(body: "secret"), @quota)
      {:status, _pid, _module, status} = :sys.get_status(Store)
      text = inspect(status, limit: :infinity, printable_limit: :infinity)
      refute text =~ url
      refute text =~ "secret"

      status = %{
        state: :sys.get_state(Store),
        message: {:put, "secret"},
        log: ["secret"],
        reason: "x"
      }

      assert %{state: %{urls: urls, size: size}, message: :hidden, log: []} =
               Store.format_status(status)

      assert is_integer(urls) and is_integer(size)
    end
  end
end
