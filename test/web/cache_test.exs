defmodule Web.CacheTest do
  # `Web.Cache` and `Web.CacheStorage` as the Service Workers Standard
  # specifies them, section 5. The tests of WPT are in
  # `test/wpt/quickjs/cache_storage_test.exs`.
  #
  # The processes of the node share the caches: each test opens a cache with a
  # name of its own. The tests of the settings are in
  # `test/web/cache_quota_test.exs`.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Internal.CacheStore
  alias Web.Test.Poll
  alias Web.Test.RequestServer

  doctest Web.Cache
  doctest Web.CacheStorage

  setup %{test: test} do
    name = "#{inspect(__MODULE__)} #{test}"
    cache = await(CacheStorage.open(name))
    on_exit(fn -> CacheStore.delete(name) end)
    %{cache: cache, name: name}
  end

  defp put(cache, request, body, init \\ []),
    do: assert(await(Cache.put(cache, request, Response.new(body, init))) == nil)

  defp texts(promise), do: promise |> await() |> Enum.map(&await(Response.text(&1)))
  defp text(promise), do: promise |> await() |> Response.text() |> await()
  defp urls(promise), do: promise |> await() |> Enum.map(&Request.url/1)
  defp rejection(promise), do: catch_exit(await(promise))

  describe "match/3 and match_all/3" do
    test "give a response with all its attributes", %{cache: cache} do
      response =
        Response.new("text",
          status: 404,
          status_text: "Not here",
          headers: [{"a", "1"}, {"a", "2"}, {"set-cookie", "b"}, {"set-cookie", "c"}]
        )

      headers = Enum.to_list(response.headers)
      await(Cache.put(cache, "http://a/", response))
      found = await(Cache.match(cache, "http://a/"))

      assert {found.status, found.ok, found.status_text} == {404, false, "Not here"}
      assert {found.type, found.url, found.redirected} == {"default", "", false}
      assert Enum.to_list(found.headers) == headers
      assert await(Response.text(found)) == "text"
      assert_raise TypeError, fn -> Headers.set(found.headers, "a", "3") end
    end

    test "give a new response at each call", %{cache: cache} do
      put(cache, "http://a/", "text")
      first = await(Cache.match(cache, "http://a/"))
      assert await(Response.text(first)) == "text"
      assert Response.body_used?(first)
      assert text(Cache.match(cache, "http://a/")) == "text"
    end

    test "keep a body that is null, and an empty body", %{cache: cache} do
      put(cache, "http://a/null", nil, status: 204)
      put(cache, "http://a/empty", "")
      assert await(Cache.match(cache, "http://a/null")).body == nil
      assert %ReadableStream{} = await(Cache.match(cache, "http://a/empty")).body
      assert text(Cache.match(cache, "http://a/empty")) == ""
    end

    test "take a string, a URL, and a request", %{cache: cache} do
      put(cache, "http://a/b", "text")

      for request <- ["http://a/b", URL.new("http://a/b"), Request.new("http://a/b")] do
        assert text(Cache.match(cache, request)) == "text"
        assert texts(Cache.match_all(cache, request)) == ["text"]
      end
    end

    test "compare the URL with its query and with no fragment", %{cache: cache} do
      put(cache, "http://a/b?c=1#d", "text")
      assert text(Cache.match(cache, "http://a/b?c=1")) == "text"
      assert text(Cache.match(cache, "http://a/b?c=1#e")) == "text"

      for url <- ["http://a/b", "http://a/b?c=2", "http://a/B?c=1", "https://a/b?c=1"] do
        assert await(Cache.match(cache, url)) == nil
        assert await(Cache.match_all(cache, url)) == []
      end
    end

    test "ignore the query with ignore_search", %{cache: cache} do
      put(cache, "http://a/b", "none")
      put(cache, "http://a/b?", "empty")
      put(cache, "http://a/b?c=1", "one")
      put(cache, "http://a/bc", "other")

      for url <- ["http://a/b", "http://a/b?x", "http://a/b?c=1#d"],
          options <- [[ignore_search: true], %{ignore_search: true}] do
        assert texts(Cache.match_all(cache, url, options)) == ["none", "empty", "one"]
        assert text(Cache.match(cache, url, options)) == "none"
      end

      assert texts(Cache.match_all(cache, "http://a/b?c=1", ignore_search: false)) == ["one"]
      assert texts(Cache.match_all(cache, "http://a/b?c=1", ignore_search: nil)) == ["one"]
    end

    test "find no item for a method that is not GET, but with ignore_method", %{cache: cache} do
      put(cache, "http://a/", "text")

      for method <- ["HEAD", "POST"] do
        request = Request.new("http://a/", method: method)
        assert await(Cache.match(cache, request)) == nil
        assert await(Cache.match_all(cache, request)) == []
        assert await(Cache.keys(cache, request)) == []
        assert await(Cache.delete(cache, request)) == false
        assert text(Cache.match(cache, request, ignore_method: true)) == "text"
        assert texts(Cache.match_all(cache, request, ignore_method: true)) == ["text"]
        assert urls(Cache.keys(cache, request, ignore_method: true)) == ["http://a/"]
      end

      assert await(
               Cache.delete(cache, Request.new("http://a/", method: "HEAD"), ignore_method: true)
             )

      assert await(Cache.keys(cache)) == []
    end

    test "give all the responses with no request", %{cache: cache} do
      assert await(Cache.match_all(cache)) == []
      put(cache, "http://a/1", "1")
      put(cache, "http://b/2", "2")
      assert texts(Cache.match_all(cache)) == ["1", "2"]
      assert texts(Cache.match_all(cache, nil, ignore_search: true)) == ["1", "2"]
      # A write that replaces an item puts the new item at the end.
      put(cache, "http://a/1#f", "3")
      assert texts(Cache.match_all(cache)) == ["2", "3"]
      assert urls(Cache.keys(cache)) == ["http://b/2", "http://a/1#f"]
    end
  end

  describe "the header Vary" do
    defp request(headers), do: Request.new("http://a/", headers: headers)

    test "compares the headers of the two requests", %{cache: cache} do
      vary = [headers: %{"vary" => "Accept-Language, X-A"}]
      put(cache, request(%{"accept-language" => "en", "x-a" => "1"}), "en 1", vary)
      put(cache, request(%{"accept-language" => "vi", "x-a" => "1"}), "vi 1", vary)
      put(cache, request(%{"accept-language" => "vi"}), "vi", vary)

      assert text(Cache.match(cache, request(%{"Accept-Language" => "vi", "x-a" => "1"}))) ==
               "vi 1"

      assert text(Cache.match(cache, request(%{"accept-language" => "vi", "b" => "2"}))) == "vi"
      assert await(Cache.match(cache, request(%{"accept-language" => "en"}))) == nil
      assert await(Cache.match(cache, "http://a/")) == nil
      assert texts(Cache.match_all(cache)) == ["en 1", "vi 1", "vi"]

      assert texts(Cache.match_all(cache, "http://a/", ignore_vary: true)) == [
               "en 1",
               "vi 1",
               "vi"
             ]

      assert text(Cache.match(cache, "http://a/", ignore_vary: true)) == "en 1"
      assert await(Cache.delete(cache, "http://a/")) == false
      assert await(Cache.delete(cache, request(%{"accept-language" => "vi"}))) == true
      assert texts(Cache.match_all(cache)) == ["en 1", "vi 1"]
      assert await(Cache.delete(cache, "http://a/", ignore_vary: true)) == true
      assert await(Cache.match_all(cache)) == []
    end

    test "combines the values of a name", %{cache: cache} do
      vary = [headers: %{"vary" => "x"}]
      put(cache, request([{"x", "1"}, {"x", "2"}]), "text", vary)
      assert text(Cache.match(cache, request(%{"x" => "1, 2"}))) == "text"
      assert await(Cache.match(cache, request(%{"x" => "1"}))) == nil
    end

    # The names have no sequence, and a name can come two times.
    test "is a list of names", %{cache: cache} do
      headers = Headers.new([{"vary", "b,,A , a"}, {"vary", "C"}])
      assert CacheStore.vary(headers) == ["a", "b", "c"]
      assert CacheStore.vary(Headers.new()) == []
      put(cache, request(%{"a" => "1", "b" => "2"}), "first", headers: %{"vary" => "b,,A , a"})
      put(cache, request(%{"a" => "1", "b" => "2"}), "second", headers: %{"vary" => "a, b"})
      assert texts(Cache.match_all(cache)) == ["second"]
      put(cache, request(%{"a" => "2"}), "third", headers: %{"vary" => ", ,"})
      assert texts(Cache.match_all(cache)) == ["second", "third"]
      assert text(Cache.match(cache, request(%{"a" => "1", "b" => "2"}))) == "second"
      assert text(Cache.match(cache, request(%{"a" => "1"}))) == "third"
    end

    # A server controls the header: a name that is not a token is the name of no
    # header.
    test "can have a name that is not valid", %{cache: cache} do
      put(cache, "http://a/", "text", headers: %{"vary" => "a b, (x), é"})
      assert text(Cache.match(cache, "http://a/")) == "text"
    end
  end

  describe "put/3" do
    test "refuses a request with a different scheme or method", %{cache: cache} do
      for url <- ["file:///a", "data:,a", "ws://a/", "about:blank"] do
        error = rejection(Cache.put(cache, url, Response.new("")))
        assert %TypeError{message: "A cache takes only a request with a URL" <> _} = error
      end

      for method <- ["POST", "HEAD", "PUT"] do
        request = Request.new("http://a/", method: method)

        assert %TypeError{message: "A cache takes only a request with the method GET."} =
                 rejection(Cache.put(cache, request, Response.new("")))
      end

      for input <- ["not a URL", nil, 1, "http://user:password@a/"] do
        error = rejection(Cache.put(cache, input, Response.new("")))
        assert %TypeError{} = error
        refute error.message =~ "password@"
      end

      assert await(Cache.keys(cache)) == []
    end

    test "refuses a response that a cache cannot have", %{cache: cache} do
      for response <- [
            nil,
            "text",
            Request.new("http://a/"),
            Response.new("", status: 206),
            Response.new("", headers: %{"vary" => "*"}),
            Response.new("", headers: [{"vary", "a"}, {"vary", "b, *"}])
          ] do
        assert %TypeError{} = rejection(Cache.put(cache, "http://a/", response))
      end

      assert await(Cache.keys(cache)) == []
    end

    test "refuses a body that is used or locked", %{cache: cache} do
      used = Response.new("text")
      await(Response.text(used))
      locked = Response.new("text")
      _reader = ReadableStream.get_reader(locked.body)

      for response <- [used, locked] do
        assert %TypeError{} = rejection(Cache.put(cache, "http://a/", response))
      end

      assert await(Cache.keys(cache)) == []
    end

    test "uses the body of the response, and reads a stream to its end", %{cache: cache} do
      {readable, writer} =
        with %{readable: readable, writable: writable} <- TransformStream.new(),
             do: {readable, WritableStream.get_writer(writable)}

      response = Response.new(readable)
      promise = Cache.put(cache, "http://a/", response)
      assert ReadableStream.locked?(response.body)
      # The put is not complete: the cache does not have the item.
      assert await(Cache.keys(cache)) == []
      WritableStreamDefaultWriter.write(writer, "te")
      WritableStreamDefaultWriter.write(writer, "xt")
      assert await(Cache.keys(cache)) == []
      WritableStreamDefaultWriter.close(writer)
      assert await(promise) == nil
      assert Response.body_used?(response)
      assert text(Cache.match(cache, "http://a/")) == "text"

      put(cache, "http://a/", Stream.map(1..3, &Integer.to_string/1))
      assert text(Cache.match(cache, "http://a/")) == "123"
    end

    test "rejects with the error of the body, and keeps the old item", %{cache: cache} do
      put(cache, "http://a/", "old")
      stream = ReadableStream.new(%{start: &ReadableStreamDefaultController.error(&1, :failed)})
      assert rejection(Cache.put(cache, "http://a/", Response.new(stream))) == :failed
      assert text(Cache.match(cache, "http://a/")) == "old"
    end

    test "takes a response of each other status and an error response", %{cache: cache} do
      for status <- [200, 304, 404, 500] do
        put(cache, "http://a/#{status}", nil, status: status)
        assert await(Cache.match(cache, "http://a/#{status}")).status == status
      end

      await(Cache.put(cache, "http://a/error", Response.error()))
      assert %{type: "error", status: 0, body: nil} = await(Cache.match(cache, "http://a/error"))
    end

    # A header or a body can be a part of the buffer of a connection. The URL
    # with no fragment is a part of the URL.
    test "keeps no part of a larger binary", %{cache: cache} do
      buffer = String.duplicate("a", 100_000)
      body = binary_part(buffer, 10, 1_000)
      value = binary_part(buffer, 2_000, 1_000)
      request = Request.new("http://a/" <> value <> "#" <> value, headers: %{"x" => value})
      put(cache, request, body, headers: %{"y" => value, "vary" => "x"})
      %Cache{id: id} = cache

      assert [{{^id, url, ["x"], [^value]}, _order, kept, %{body: ^body}} = item, index] =
               Enum.filter(
                 :ets.tab2list(CacheStore),
                 &match?({key, _, _, _} when elem(key, 0) == id, &1)
               ) ++
                 Enum.filter(:ets.tab2list(CacheStore), &match?({{^id, _url}, _, _}, &1))

      assert url == "http://a/" <> value
      assert Headers.get(kept.headers, "x") == value

      for binary <- binaries(item) ++ binaries(index) do
        assert :binary.referenced_byte_size(binary) == byte_size(binary)
      end
    end

    defp binaries(binary) when is_binary(binary), do: [binary]
    defp binaries(map) when is_map(map), do: map |> :maps.to_list() |> binaries()
    defp binaries(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> binaries()
    defp binaries(list) when is_list(list), do: Enum.flat_map(list, &binaries/1)
    defp binaries(_term), do: []
  end

  describe "keys/3" do
    test "gives new requests with the attributes of the items", %{cache: cache} do
      controller = AbortController.new()

      request =
        Request.new("http://a/b?c#d",
          headers: %{"x" => "1"},
          mode: "same-origin",
          credentials: "omit",
          cache: "no-store",
          redirect: "manual",
          referrer: "",
          referrer_policy: "origin",
          integrity: "sha256-abc",
          signal: controller.signal
        )

      put(cache, request, "text")
      AbortController.abort(controller)
      assert [key] = await(Cache.keys(cache, "http://a/b?c"))

      for field <- [
            :mode,
            :credentials,
            :cache,
            :redirect,
            :referrer,
            :referrer_policy,
            :integrity,
            :method,
            :destination,
            :duplex
          ] do
        assert Map.fetch!(key, field) == Map.fetch!(request, field)
      end

      assert Request.url(key) == "http://a/b?c#d"
      assert Enum.to_list(key.headers) == [{"x", "1"}]
      assert_raise TypeError, fn -> Headers.set(key.headers, "x", "2") end
      refute AbortSignal.aborted?(key.signal)
      assert key.options[:redirect] == "manual"
      assert key.options[:signal] == key.signal
    end

    test "has the options of a query", %{cache: cache} do
      for url <- ["http://a/?1", "http://a/?2", "http://b/"], do: put(cache, url, "")
      assert urls(Cache.keys(cache)) == ["http://a/?1", "http://a/?2", "http://b/"]
      assert urls(Cache.keys(cache, "http://a/?2")) == ["http://a/?2"]

      assert urls(Cache.keys(cache, "http://a/", ignore_search: true)) == [
               "http://a/?1",
               "http://a/?2"
             ]

      assert await(Cache.keys(cache, "http://a/")) == []
    end
  end

  describe "delete/3" do
    test "removes the items that match", %{cache: cache} do
      for url <- ["http://a/?1", "http://a/?2", "http://b/"], do: put(cache, url, "")
      assert await(Cache.delete(cache, "http://a/")) == false
      assert await(Cache.delete(cache, "http://a/?1")) == true
      assert await(Cache.delete(cache, "http://a/?1")) == false
      put(cache, "http://a/", "")
      assert await(Cache.delete(cache, "http://a/", ignore_search: true)) == true
      assert urls(Cache.keys(cache)) == ["http://b/"]
    end
  end

  describe "add/2 and add_all/2" do
    # The answers of the server for each target.
    defp answer("/404"), do: "HTTP/1.1 404 Not Found\r\ncontent-length: 1\r\n\r\nx"
    defp answer("/206"), do: "HTTP/1.1 206 Partial\r\ncontent-length: 1\r\n\r\nx"
    defp answer("/star"), do: "HTTP/1.1 200 OK\r\nvary: a, *\r\ncontent-length: 1\r\n\r\nx"
    defp answer("/vary" <> _), do: "HTTP/1.1 200 OK\r\nvary: x\r\ncontent-length: 1\r\n\r\nx"
    # A body that does not come to its end, and a response that does not come.
    defp answer("/hang"), do: "HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nx"
    defp answer("/silent"), do: ""

    defp answer("/short"),
      do: "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\nnot a size\r\n"

    defp answer(target) do
      ["HTTP/1.1 200 OK\r\nx: ", target, "\r\ncontent-length: "] ++
        [Integer.to_string(byte_size(target)), "\r\n\r\n", target]
    end

    defp origin, do: "http://127.0.0.1:#{RequestServer.start(&answer/1)}"

    test "put the responses in the cache in the sequence of the requests", %{cache: cache} do
      origin = origin()
      assert await(Cache.add(cache, origin <> "/a#b")) == nil
      assert urls(Cache.keys(cache)) == [origin <> "/a#b"]
      found = await(Cache.match(cache, origin <> "/a"))
      assert {found.status, found.type, found.url} == {200, "basic", origin <> "/a"}
      assert Headers.get(found.headers, "x") == "/a"
      assert await(Response.text(found)) == "/a"

      requests = [Request.new(origin <> "/c"), URL.new(origin <> "/b"), origin <> "/a"]
      assert await(Cache.add_all(cache, requests)) == nil
      assert texts(Cache.match_all(cache)) == ["/c", "/b", "/a"]
      assert await(Cache.add_all(cache, [])) == nil
      assert_received {:request, _number, %{target: "/a", fields: _}}
    end

    test "refuse each request before a fetch", %{cache: cache} do
      origin = origin()

      for bad <- [
            "ws://a/",
            "data:,a",
            "not a URL",
            nil,
            Request.new("data:,a"),
            Request.new(origin <> "/a", method: "HEAD")
          ] do
        assert %TypeError{} = rejection(Cache.add_all(cache, [origin <> "/ok", bad]))
        assert %TypeError{} = rejection(Cache.add(cache, bad))
      end

      for bad <- ["http://a/", nil, %{}],
          do: assert(%TypeError{} = rejection(Cache.add_all(cache, bad)))

      refute_received {:accepted, _number}
      assert await(Cache.keys(cache)) == []
    end

    test "change nothing when a response is not good", %{cache: cache} do
      origin = origin()
      put(cache, origin <> "/a", "old")

      for {target, message} <- [
            {"/404", "The response of a request for a cache has the status 404."},
            {"/206", "The response of a request for a cache has the status 206."},
            {"/star", "The response of a request for a cache has the header Vary: *."}
          ] do
        error =
          rejection(Cache.add_all(cache, [origin <> "/a", origin <> target, origin <> "/b"]))

        assert %TypeError{message: ^message, cause: {:cache, url}} = error
        assert url == origin <> target
        assert texts(Cache.match_all(cache)) == ["old"]
      end

      # An error of the network, and a body that fails.
      for url <- ["http://nxdomain.invalid/", origin <> "/short"] do
        assert %TypeError{} = rejection(Cache.add_all(cache, [origin <> "/a", url]))
        assert texts(Cache.match_all(cache)) == ["old"]
      end
    end

    test "abort the other requests at the first error", %{cache: cache} do
      test = self()

      # The error comes after the two other requests are at the server. An
      # earlier error can abort a request before the client sends it.
      hold = fn
        "/404" ->
          send(test, {:held, self()})
          receive do: (:answer -> answer("/404"))

        target ->
          answer(target)
      end

      origin = "http://127.0.0.1:#{RequestServer.start(hold)}"
      promise = Cache.add_all(cache, [origin <> "/hang", origin <> "/silent", origin <> "/404"])
      assert_receive {:request, hang, %{target: "/hang"}}, 5_000
      assert_receive {:request, silent, %{target: "/silent"}}, 5_000
      assert_receive {:held, server}, 5_000
      send(server, :answer)

      assert %TypeError{message: message} = rejection(promise)
      assert message =~ "404"
      assert_receive {:closed, ^hang}, 5_000
      assert_receive {:closed, ^silent}, 5_000
    end

    test "reject with the reason of a signal", %{cache: cache} do
      origin = origin()

      for target <- ["/hang", "/silent"] do
        controller = AbortController.new()
        request = Request.new(origin <> target, signal: controller.signal)
        promise = Cache.add_all(cache, [origin <> "/a", request])
        assert_receive {:request, number, %{target: ^target}}, 5_000
        AbortController.abort(controller, :stopped)
        assert rejection(promise) == :stopped
        assert_receive {:closed, ^number}, 5_000

        # A signal that is aborted before the call.
        assert %DOMException{name: "AbortError"} =
                 rejection(Cache.add(cache, Request.new(origin, signal: AbortSignal.abort())))
      end

      assert await(Cache.keys(cache)) == []
    end

    test "refuse two requests that match the same item", %{cache: cache} do
      origin = origin()
      put(cache, origin <> "/b", "old")
      a = origin <> "/a"

      vary = fn value -> Request.new(origin <> "/vary", headers: %{"x" => value}) end

      for requests <- [[a, a], [origin <> "/b", a <> "#1", a <> "#2"], [vary.("1"), vary.("1")]] do
        assert %DOMException{name: "InvalidStateError"} =
                 rejection(Cache.add_all(cache, requests))

        assert texts(Cache.match_all(cache)) == ["old"]
      end

      assert await(Cache.add_all(cache, [vary.("1"), vary.("2")])) == nil
      assert length(await(Cache.keys(cache))) == 3
    end
  end

  describe "the options" do
    test "are a keyword list or a map", %{cache: cache} do
      for options <- [nil, 1, [1], [{"ignore_search", true}], "a"],
          call <- [
            &Cache.match(cache, "http://a/", &1),
            &Cache.match_all(cache, "http://a/", &1),
            &Cache.match_all(cache, nil, &1),
            &Cache.keys(cache, "http://a/", &1),
            &Cache.delete(cache, "http://a/", &1),
            &CacheStorage.match("http://a/", &1)
          ] do
        assert %TypeError{message: "The options must be" <> _} = rejection(call.(options))
      end

      assert await(Cache.match(cache, "http://a/", other: 1)) == nil
    end
  end

  describe "Web.CacheStorage" do
    test "open gives the same cache for the same name", %{cache: cache, name: name} do
      again = await(CacheStorage.open(name))
      put(cache, "http://a/", "text")
      assert text(Cache.match(again, "http://a/")) == "text"
      assert await(CacheStorage.has(name))
      refute await(CacheStorage.has(name <> " "))
      refute await(CacheStorage.has(String.upcase(name)))
      assert name in await(CacheStorage.keys())
    end

    test "opens one cache for processes that open it at the same time", %{name: name} do
      for round <- 1..50 do
        name = "#{name} #{round}"
        tasks = for _task <- 1..4, do: Task.async(fn -> await(CacheStorage.open(name)) end)
        assert [_cache] = tasks |> Task.await_many() |> Enum.uniq()
        assert await(CacheStorage.delete(name))
      end
    end

    test "keys has the sequence of the creation", %{name: name} do
      names = for index <- [2, 1, 3], do: "#{name} #{index}"
      for name <- names, do: await(CacheStorage.open(name))
      assert Enum.filter(await(CacheStorage.keys()), &(&1 in names)) == names
      # A new cache of a deleted name goes to the end.
      assert await(CacheStorage.delete(hd(names)))
      await(CacheStorage.open(hd(names)))
      [first | rest] = names
      assert Enum.filter(await(CacheStorage.keys()), &(&1 in names)) == rest ++ [first]
      for name <- names, do: assert(await(CacheStorage.delete(name)))
      assert Enum.filter(await(CacheStorage.keys()), &(&1 in names)) == []
    end

    test "delete keeps the objects of the cache", %{cache: cache, name: name} do
      put(cache, "http://a/", "old")
      assert await(CacheStorage.delete(name)) == true
      assert await(CacheStorage.delete(name)) == false
      refute await(CacheStorage.has(name))
      assert text(Cache.match(cache, "http://a/")) == "old"

      new = await(CacheStorage.open(name))
      assert await(Cache.match(new, "http://a/")) == nil
      put(cache, "http://a/", "old 2")
      put(new, "http://a/", "new")
      assert text(Cache.match(cache, "http://a/")) == "old 2"
      assert text(Cache.match(new, "http://a/")) == "new"
      assert await(Cache.delete(cache, "http://a/")) == true
      assert await(Cache.match(cache, "http://a/")) == nil
      assert text(Cache.match(new, "http://a/")) == "new"
    end

    test "match searches the caches in the sequence of their creation", %{name: name} do
      url = "http://a/#{:erlang.phash2(name)}"
      names = for index <- [2, 1, 3], do: "#{name} #{index}"
      [first, second, third] = for name <- names, do: await(CacheStorage.open(name))
      assert await(CacheStorage.match(url)) == nil
      put(third, url, "third")
      put(second, url <> "?a", "second")
      put(first, "http://b/", "first")
      assert text(CacheStorage.match(url)) == "third"
      assert text(CacheStorage.match(url, ignore_search: true)) == "second"
      assert text(CacheStorage.match(url, cache_name: Enum.at(names, 2))) == "third"
      assert text(CacheStorage.match(url, %{cache_name: nil})) == "third"
      assert await(CacheStorage.match(url, cache_name: Enum.at(names, 1))) == nil
      assert await(CacheStorage.match(url, cache_name: "#{name} 4")) == nil
      assert await(CacheStorage.match(Request.new(url, method: "HEAD"))) == nil

      assert text(CacheStorage.match(Request.new(url, method: "HEAD"), ignore_method: true)) ==
               "third"

      assert %TypeError{} = rejection(CacheStorage.match("not a URL"))
      assert %TypeError{} = rejection(CacheStorage.match("not a URL", cache_name: "#{name} 4"))
      for name <- names, do: await(CacheStorage.delete(name))
    end

    test "converts a name to a string", %{name: name} do
      atom = String.to_atom("cache_test_#{:erlang.phash2(name)}")
      assert %Cache{} = await(CacheStorage.open(atom))
      assert await(CacheStorage.has(Atom.to_string(atom)))
      assert await(CacheStorage.delete(atom))
      refute await(CacheStorage.has(nil))
      assert %Cache{} = await(CacheStorage.open(nil))
      assert await(CacheStorage.has("null"))
      assert await(CacheStorage.delete("null"))
      assert %Cache{} = await(CacheStorage.open(""))
      assert await(CacheStorage.delete(""))

      for call <- [&CacheStorage.open/1, &CacheStorage.has/1, &CacheStorage.delete/1] do
        assert %TypeError{message: "The name of a cache is not a string: {1}."} =
                 rejection(call.({1}))
      end
    end
  end

  # The handler of the document of `Web.Cache`: the second request does not go to
  # the server.
  defmodule Handler do
    use Web

    def fetch(request, event) do
      cache = await(CacheStorage.open("Web.CacheTest.Handler"))

      case await(Cache.match(cache, request)) do
        nil ->
          response = await(Web.fetch(request))
          {response, copy} = Response.clone(response)
          ExtendableEvent.wait_until(event, Cache.put(cache, request, copy))
          response

        response ->
          response
      end
    end
  end

  test "a handler gives the response of the cache, or gets it and keeps it" do
    port = RequestServer.start()
    on_exit(fn -> CacheStore.delete("Web.CacheTest.Handler") end)
    options = Web.init(Handler)

    for _request <- 1..3 do
      conn = Plug.Test.conn(:get, "http://127.0.0.1:#{port}/page")
      assert %{status: 200, resp_body: "/page"} = Web.call(conn, options)
      # The response does not wait for the write.
      cache = await(CacheStorage.open("Web.CacheTest.Handler"))
      Poll.eventually(fn -> await(Cache.keys(cache)) != [] end)
    end

    assert_received {:request, 1, %{target: "/page"}}
    refute_received {:request, _number, _request}
  end

  test "a cache is not serializable", %{cache: cache} do
    assert_raise DOMException, ~r/^A Web.Cache cannot be cloned/, fn ->
      structured_clone(cache)
    end
  end

  # ---------------------------------------------------------------------------
  # The algorithms of the Standard, on a list
  # ---------------------------------------------------------------------------

  @urls for host <- ["a", "b"],
            path <- ["", "x"],
            search <- ["", "?", "?1"],
            hash <- ["", "#h"],
            do: "http://#{host}/#{path}#{search}#{hash}"

  defp request_data do
    gen all(
          url <- member_of(@urls),
          x <- member_of([nil, "1", "2"]),
          y <- member_of([nil, "1"]),
          method <- frequency([{5, constant("GET")}, {1, constant("HEAD")}])
        ) do
      %{
        url: url,
        method: method,
        headers: for({name, value} <- [x: x, y: y], value, do: {to_string(name), value})
      }
    end
  end

  defp options_data do
    fixed_map(%{ignore_search: boolean(), ignore_method: boolean(), ignore_vary: boolean()})
  end

  defp vary_data, do: member_of([nil, "x", "X, y", "y", "z"])
  defp put_data, do: tuple({map(request_data(), &%{&1 | method: "GET"}), vary_data()})

  defp command do
    frequency([
      {5, tuple({constant(:put), put_data()})},
      {2, tuple({constant(:put_all), list_of(put_data(), min_length: 2, max_length: 3)})},
      {2, tuple({constant(:delete), request_data(), options_data()})},
      {4, tuple({constant(:query), request_data(), options_data()})}
    ])
  end

  property "each operation gives the result of the algorithms of the Standard", %{name: name} do
    check all(commands <- list_of(command(), max_length: 25), max_runs: 150) do
      cache = await(CacheStorage.open(name))

      Enum.reduce(commands, {[], 0}, fn command, {list, number} ->
        list = run(command, cache, list, number)
        assert texts(Cache.match_all(cache)) == Enum.map(list, & &1.body)
        assert urls(Cache.keys(cache)) == Enum.map(list, & &1.request.url)
        {list, number + 3}
      end)

      assert await(CacheStorage.delete(name))
    end
  end

  defp run({:put, {data, vary}}, cache, list, number) do
    assert await(Cache.put(cache, new_request(data), new_response(vary, number))) == nil
    {:ok, list} = batch_put(list, [{data, vary, number}])
    list
  end

  # A batch of more than one put, as `add_all/2` does after its fetches.
  defp run({:put_all, puts}, %Cache{id: id}, list, number) do
    puts = for {{data, vary}, index} <- Enum.with_index(puts), do: {data, vary, number + index}

    operations =
      for {data, vary, number} <- puts do
        response = %{new_response(vary, number) | body: Integer.to_string(number)}
        CacheStore.put(new_request(data), response)
      end

    case batch_put(list, puts) do
      {:ok, new} ->
        assert {:ok, _removed?} = CacheStore.batch(id, operations)
        new

      :invalid_state ->
        assert {:error, %DOMException{name: "InvalidStateError"}} =
                 CacheStore.batch(id, operations)

        list
    end
  end

  defp run({:delete, data, options}, cache, list, _number) do
    found = query(list, data, options)
    assert await(Cache.delete(cache, new_request(data), options)) == (found != [])
    list -- found
  end

  defp run({:query, data, options}, cache, list, _number) do
    found = query(list, data, options)
    request = new_request(data)
    assert texts(Cache.match_all(cache, request, options)) == Enum.map(found, & &1.body)
    assert urls(Cache.keys(cache, request, options)) == Enum.map(found, & &1.request.url)
    first = await(Cache.match(cache, request, options))
    assert (first && await(Response.text(first))) == List.first(Enum.map(found, & &1.body))
    list
  end

  defp new_request(data), do: Request.new(data.url, method: data.method, headers: data.headers)

  defp new_response(vary, number) do
    headers = if vary, do: %{"vary" => vary}, else: %{}
    Response.new(Integer.to_string(number), headers: headers)
  end

  # The algorithm "Batch Cache Operations".
  defp batch_put(list, puts) do
    options = %{ignore_search: false, ignore_method: false, ignore_vary: false}

    Enum.reduce_while(puts, {:ok, list, []}, fn {data, vary, number}, {:ok, list, added} ->
      if query(added, data, options) != [] do
        {:halt, :invalid_state}
      else
        item = %{request: data, vary: vary, body: Integer.to_string(number)}
        {:cont, {:ok, (list -- query(list, data, options)) ++ [item], added ++ [item]}}
      end
    end)
    |> case do
      {:ok, list, _added} -> {:ok, list}
      :invalid_state -> :invalid_state
    end
  end

  # The algorithms "Query Cache" and "Request Matches Cached Item", and the
  # check of the method that comes before them.
  defp query(list, data, options) do
    if data.method == "GET" or options.ignore_method,
      do: Enum.filter(list, &matches?(data, &1, options)),
      else: []
  end

  defp matches?(data, item, options) do
    part = fn url ->
      [url | _hash] = String.split(url, "#")
      if options.ignore_search, do: hd(String.split(url, "?")), else: url
    end

    part.(data.url) == part.(item.request.url) and
      (options.ignore_vary or item.vary == nil or
         item.vary
         |> String.downcase()
         |> String.split(", ")
         |> Enum.all?(&(header(data, &1) == header(item.request, &1))))
  end

  defp header(data, name), do: List.keyfind(data.headers, name, 0)
end
