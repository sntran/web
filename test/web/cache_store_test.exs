defmodule Web.CacheStoreTest do
  # The settings of the caches, and the process that has them: the quota, the
  # time of a cache with no name, and the stop of the process. The tests change
  # the settings and the state of the node: they run alone.
  use ExUnit.Case, async: false
  use Web

  import ExUnit.CaptureLog

  alias Web.Internal.CacheStore
  alias Web.Test.Caches
  alias Web.Test.Poll
  alias Web.Test.RequestServer

  setup do
    Caches.reset()

    settings =
      for name <- [:cache_quota, :linger], do: {name, Application.fetch_env(:web, name)}

    on_exit(fn ->
      for {name, previous} <- settings do
        case previous do
          {:ok, value} -> Application.put_env(:web, name, value)
          :error -> Application.delete_env(:web, name)
        end
      end

      Caches.reset()
    end)
  end

  defp set(name, value), do: Application.put_env(:web, name, value)
  defp open(name), do: await(CacheStorage.open(name))
  defp put(cache, url, body), do: await(Cache.put(cache, url, Response.new(body)))
  defp rejection(promise), do: catch_exit(await(promise))
  defp count(cache), do: length(await(Cache.keys(cache)))

  defp quota_error(promise, quota) do
    assert %QuotaExceededError{quota: ^quota, requested: requested} = error = rejection(promise)
    assert requested > quota
    assert error.message == "The caches need more than the setting cache_quota (#{quota} bytes)."
    requested
  end

  # A body of `size` bytes, and with it an item of a few more bytes.
  defp body(size), do: String.duplicate("a", size)

  describe "the setting :cache_quota" do
    test "limits the size of all the caches" do
      set(:cache_quota, 20_000)
      cache = open("a")
      other = open("b")
      put(cache, "http://a/1", body(8_000))
      put(other, "http://a/1", body(8_000))
      quota_error(Cache.put(cache, "http://a/2", Response.new(body(8_000))), 20_000)
      assert {count(cache), count(other)} == {1, 1}

      # The new item needs only the space that the old item does not have.
      put(cache, "http://a/1", body(8_001))
      quota_error(Cache.put(cache, "http://a/1", Response.new(body(15_000))), 20_000)
      assert byte_size(await(Response.text(await(Cache.match(cache, "http://a/1"))))) == 8_001

      # A delete gives the space back.
      assert await(Cache.delete(other, "http://a/1"))
      put(cache, "http://a/2", body(8_000))
      assert Caches.state().used in 16_000..20_000
    end

    test "can become smaller than the caches" do
      cache = open("a")
      for index <- 1..3, do: put(cache, "http://a/#{index}", body(2_000))
      set(:cache_quota, 5_000)
      quota_error(Cache.put(cache, "http://a/4", Response.new()), 5_000)
      # A write that needs no new space works.
      put(cache, "http://a/1", body(1_000))
      assert await(Cache.delete(cache, "http://a/2"))
      assert count(cache) == 2
    end

    test "is 64 MiB by default" do
      Application.delete_env(:web, :cache_quota)
      cache = open("a")
      put(cache, "http://a/", body(66_000_000))
      quota_error(Cache.put(cache, "http://b/", Response.new(body(1_200_000))), 67_108_864)
    end

    test "can have no limit" do
      set(:cache_quota, 5_000)
      cache = open("a")
      quota_error(Cache.put(cache, "http://a/", Response.new(body(5_000))), 5_000)
      set(:cache_quota, :infinity)
      put(cache, "http://a/", body(5_000))
      put(cache, "http://b/", Stream.map(1..5, fn _index -> body(1_000) end))
      assert count(cache) == 2
    end

    test "counts the names of the caches" do
      set(:cache_quota, 1_000)
      open("a")
      quota_error(CacheStorage.open(body(1_000)), 1_000)
      assert await(CacheStorage.keys()) == ["a"]
      name = body(900)
      open(name)
      assert await(CacheStorage.delete(name))
      open(body(901))
    end

    test "must be a positive integer or :infinity" do
      cache = open("a")

      for value <- [0, -1, 1.0, "1", nil] do
        set(:cache_quota, value)

        for promise <- [
              Cache.put(cache, "http://a/", Response.new("a")),
              Cache.add(cache, "http://127.0.0.1:1/"),
              Cache.delete(cache, "http://a/"),
              CacheStorage.open("b")
            ] do
          assert %ArgumentError{message: "The setting :cache_quota of :web must be" <> _} =
                   rejection(promise)
        end

        # An open of a cache that exists, and a read, do not need it.
        assert open("a") == cache
        assert count(cache) == 0
      end
    end

    # Each form of a body: the read of a body that has no end stops at the
    # quota.
    test "stops the read of a body" do
      set(:cache_quota, 5_000)
      cache = open("a")
      test = self()

      pulls = :counters.new(1, [])

      pull = fn controller ->
        :counters.add(pulls, 1, 1)
        ReadableStreamDefaultController.enqueue(controller, body(1_000))
      end

      stream =
        ReadableStream.new(%{
          pull: pull,
          cancel: &send(test, {:cancelled, &1})
        })

      quota_error(Cache.put(cache, "http://a/", Response.new(stream)), 5_000)
      assert_receive {:cancelled, %QuotaExceededError{quota: 5_000}}, 5_000
      assert :counters.get(pulls, 1) in 6..20

      enumerable =
        Stream.resource(
          fn -> 0 end,
          fn index -> {[body(1_000)], index + 1} end,
          &send(test, {:enumerated, &1})
        )

      quota_error(Cache.put(cache, "http://a/", Response.new(enumerable)), 5_000)
      assert_receive {:enumerated, count} when count in 5..10, 5_000
      quota_error(Cache.put(cache, "http://a/", Response.new(body(5_001))), 5_000)
      assert count(cache) == 0

      # An item with no body also has a size.
      set(:cache_quota, 500)
      quota_error(Cache.put(cache, "http://a/", Response.new()), 500)
    end

    test "stops a download" do
      set(:cache_quota, 5_000)
      cache = open("a")

      port =
        RequestServer.start(fn
          # A length of 100 MB: the server sends only the start.
          "/large" -> ["HTTP/1.1 200 OK\r\ncontent-length: 100000000\r\n\r\n", body(6_000)]
          "/small" -> ["HTTP/1.1 200 OK\r\ncontent-length: 3000\r\n\r\n", body(3_000)]
        end)

      origin = "http://127.0.0.1:#{port}"
      quota_error(Cache.add(cache, origin <> "/large"), 5_000)
      assert_receive {:closed, _number}, 5_000

      response = await(fetch(origin <> "/large"))
      quota_error(Cache.put(cache, origin, response), 5_000)
      assert_receive {:closed, _number}, 5_000

      # Two responses that together are larger than the quota.
      requests = [origin <> "/small", origin <> "/small?"]
      port_error = Cache.add_all(cache, [hd(requests), URL.new(hd(requests) <> "#a")])
      assert %DOMException{name: "InvalidStateError"} = rejection(port_error)
      assert count(cache) == 0
      assert await(Cache.add(cache, hd(requests))) == nil
      assert count(cache) == 1
    end

    # The sizes of the process and of its table, for the smallest items.
    test "limits the memory of the store" do
      set(:cache_quota, 1_000_000)
      cache = open("a")
      %Cache{id: id} = cache

      full =
        Enum.find(Stream.iterate(1, &(&1 + 1)), fn index ->
          operation = CacheStore.put(Request.new("http://a/#{index}"), Response.new())
          match?({:error, %QuotaExceededError{}}, CacheStore.batch(id, [operation]))
        end)

      assert full > 500
      :erlang.garbage_collect(Process.whereis(CacheStore))
      {:memory, process} = Process.info(Process.whereis(CacheStore), :memory)
      table = :ets.info(CacheStore, :memory) * :erlang.system_info(:wordsize)
      assert process + table < 3_000_000
    end
  end

  describe "a cache with no name" do
    test "keeps its items for the linger time after the delete" do
      set(:linger, 3_600_000)
      cache = open("a")
      put(cache, "http://a/", "a")
      assert Caches.state().caches[cache.id].timer == nil
      assert await(CacheStorage.delete("a"))
      timer = Caches.state().caches[cache.id].timer
      assert Process.read_timer(timer) in 3_500_000..3_600_000
      assert count(cache) == 1

      # A write starts the time again, and the message of the old timer has no
      # effect.
      put(cache, "http://b/", "b")
      new = Caches.state().caches[cache.id].timer
      assert new != timer
      send(CacheStore, {:timeout, timer, {:expire, cache.id}})
      assert count(cache) == 2

      # A delete of the last item stops the timer.
      for url <- ["http://a/", "http://b/"], do: assert(await(Cache.delete(cache, url)))
      assert Caches.state() == %{caches: %{}, names: [], used: 0}
      assert Process.read_timer(new) == false

      # The object works also after that.
      put(cache, "http://a/", "a")
      assert count(cache) == 1
      Caches.expire(cache.id)
      assert count(cache) == 0
      assert await(Cache.match(cache, "http://a/")) == nil
      assert :ets.tab2list(CacheStore) == [{:names, []}]
    end

    test "goes away at the end of its time" do
      set(:linger, 0)
      cache = open("a")
      put(cache, "http://a/", "a")
      put(open("b"), "http://a/", "b")
      assert count(cache) == 1
      assert await(CacheStorage.delete("a"))
      Poll.eventually(fn -> map_size(Caches.state().caches) == 1 end)
      assert count(cache) == 0
      assert await(Response.text(await(CacheStorage.match("http://a/")))) == "b"
    end

    test "with no items goes away at once" do
      cache = open("a")
      assert await(CacheStorage.delete("a"))
      assert Caches.state() == %{caches: %{}, names: [], used: 0}
      assert await(Cache.delete(cache, "http://a/")) == false
      assert Caches.state() == %{caches: %{}, names: [], used: 0}
    end

    test "gives its space to the other caches" do
      set(:linger, :infinity)
      set(:cache_quota, 10_000)
      cache = open("a")
      put(cache, "http://a/", body(6_000))
      assert await(CacheStorage.delete("a"))
      assert Caches.state().caches[cache.id].timer == nil

      # A put that has no space also without the cache does not remove it.
      new = open("a")
      quota_error(Cache.put(new, "http://a/", Response.new(body(9_990))), 10_000)
      assert count(cache) == 1
      put(new, "http://a/", body(1_000))
      assert count(cache) == 1
      put(new, "http://a/", body(5_000))
      assert {count(cache), count(new)} == {0, 1}

      # Its own put does not remove its items.
      assert await(CacheStorage.delete("a"))
      quota_error(Cache.put(new, "http://b/", Response.new(body(6_000))), 10_000)
      assert count(new) == 1
    end

    test "needs a setting :linger that is a time" do
      cache = open("a")

      for value <- [-1, 1.5, "1", nil] do
        set(:linger, value)

        for promise <- [
              CacheStorage.delete("a"),
              Cache.put(cache, "http://a/", Response.new()),
              Cache.delete(cache, "http://a/")
            ] do
          assert %ArgumentError{message: "The setting :linger of :web must be" <> _} =
                   rejection(promise)
        end
      end

      assert await(CacheStorage.keys()) == ["a"]
    end
  end

  describe "the process of the store" do
    test "tells if a batch removed an item" do
      %Cache{id: id} = open("a")
      [first, second] = for url <- ["http://a/1", "http://a/2"], do: Request.new(url)
      put = &CacheStore.put(&1, Response.new())
      assert CacheStore.batch(id, [put.(first)]) == {:ok, false}
      # The first operation removes an item, and the second one does not.
      assert CacheStore.batch(id, [put.(first), put.(second)]) == {:ok, true}
    end

    test "ignores each message that it does not know" do
      cache = open("a")
      put(cache, "http://a/", "a")
      state = Caches.state()
      store = Process.whereis(CacheStore)

      for message <- [
            :message,
            {:timeout, make_ref(), {:expire, cache.id}},
            {:timeout, nil, {:expire, cache.id}},
            {:timeout, make_ref(), {:expire, make_ref()}},
            {make_ref(), :answer}
          ] do
        send(store, message)
      end

      GenServer.cast(store, {:delete, "a"})

      for call <- [:call, {:open, 1, 2}, {:batch, 1, [], 1, 1}, {:delete, nil, 0}] do
        assert GenServer.call(store, call, 5_000) == {:error, :unknown_call}
      end

      assert Caches.state() == state
      assert Process.whereis(CacheStore) == store
    end

    test "shows no item and no name in a report" do
      cache = open("a secret name")
      headers = %{"cookie" => "a secret cookie"}
      request = Request.new("http://a/secret", headers: headers)
      response = Response.new("a secret body", headers: %{"vary" => "cookie"})
      await(Cache.put(cache, request, response))

      status = inspect(:sys.get_status(CacheStore), limit: :infinity, printable_limit: :infinity)
      refute status =~ "secret"
      assert status =~ "caches: 1"

      for message <- [
            {:"$gen_call", {self(), make_ref()}, {:batch, cache.id, ["a secret"], 1, 1}},
            {:"$gen_call", {self(), make_ref()}, :secret_free},
            {:other, "a secret"}
          ] do
        status = %{state: Caches.state(), message: message, reason: :killed, log: ["a secret"]}
        shown = CacheStore.format_status(status)
        refute inspect(shown, limit: :infinity) =~ "a secret"
        assert %{reason: :killed, log: []} = shown
      end
    end

    # The supervisor starts a new store with no caches.
    test "can stop: an operation gets an error, and an old object is an empty cache" do
      cache = open("a")
      put(cache, "http://a/", "a")
      old = Process.whereis(CacheStore)
      :ok = :sys.suspend(old)

      calls = [
        fn -> CacheStorage.open("b") end,
        fn -> CacheStorage.delete("a") end,
        fn -> Cache.keys(cache) end,
        fn -> Cache.put(cache, "http://b/", Response.new("a secret")) end
      ]

      # Each call is in the queue of the store when it stops. A match and a
      # read of the names need no message.
      tasks =
        for call <- calls, do: Task.async(fn -> Web.Promise.wait(call.()) end)

      Poll.eventually(fn -> Process.info(old, :message_queue_len) == {:message_queue_len, 4} end)
      assert await(Response.text(await(Cache.match(cache, "http://a/")))) == "a"
      assert await(CacheStorage.keys()) == ["a"]

      capture_log(fn ->
        Process.exit(old, :kill)

        for result <- Task.await_many(tasks) do
          assert {:rejected, %RuntimeError{message: "The store of the caches stopped."}} = result
        end

        Poll.eventually(fn -> Process.whereis(CacheStore) not in [nil, old] end)
        Caches.state()
      end)

      assert await(CacheStorage.keys()) == []
      assert count(cache) == 0
      set(:linger, 3_600_000)
      put(cache, "http://a/", "new")
      assert count(cache) == 1
      assert is_reference(Caches.state().caches[cache.id].timer)
      new = open("a")
      assert new != cache
      assert count(new) == 0
    end
  end
end
