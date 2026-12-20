defmodule Web.BlobURLTest do
  # The blob URLs of the File API, and their fetch.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.Blob
  alias Web.Internal.BlobURLStore
  alias Web.URL

  @uuid ~r/^blob:null\/[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

  defp fetch(url, init \\ []), do: Web.Promise.wait(Web.fetch(url, init))

  defp text(response), do: Web.await(Web.Response.text(response))

  test "create_object_url/1 gives a unique blob URL with a UUID of version 4" do
    blob = Blob.new(["a"])
    urls = for _ <- 1..200, do: URL.create_object_url(blob)

    assert Enum.all?(urls, &Regex.match?(@uuid, &1))
    assert length(Enum.uniq(urls)) == 200
    assert URL.origin(URL.new(hd(urls))) == "null"

    assert_raise Web.TypeError, fn -> URL.create_object_url(dynamic("text")) end

    # Audit L-26: the message showed the object, with its secrets.
    error =
      assert_raise Web.TypeError, fn -> URL.create_object_url(dynamic(%{token: "s3cr3t"})) end

    assert error.message == "The object of a blob URL must be a Blob, got: a map"
  end

  test "a fetch of a blob URL gives the bytes, the size, and the type of the blob" do
    blob = Blob.new(["hello"], type: "text/plain")
    url = URL.create_object_url(blob)

    for target <- [url, url <> "#fragment", Web.Request.new(url)] do
      assert {:fulfilled, response} = fetch(target)
      assert {response.status, response.status_text, response.url} == {200, "OK", url}
      assert Web.Headers.get(response.headers, "content-length") == "5"
      assert Web.Headers.get(response.headers, "content-type") == "text/plain"
      assert text(response) == "hello"
    end

    file = Web.File.new(["bits"], "a.txt")
    assert {:fulfilled, response} = fetch(URL.create_object_url(file))
    assert Web.Headers.get(response.headers, "content-type") == ""
    assert text(response) == "bits"
  end

  test "a fetch of a URL that is not in the store, or with a method other than GET, fails" do
    url = URL.create_object_url(Blob.new(["a"]))

    for {target, init} <- [
          {url <> "?query", []},
          {url <> "/path", []},
          {"blob:null/00000000-0000-4000-8000-000000000000", []},
          {url, [method: "POST"]},
          {url, [method: "HEAD"]}
        ] do
      assert {:rejected, %Web.TypeError{}} = fetch(target, init)
    end
  end

  test "revoke_object_url/1 revokes only the exact URL" do
    url = URL.create_object_url(Blob.new(["a"]))

    assert URL.revoke_object_url(url <> "#fragment") == :ok
    assert URL.revoke_object_url("https://example.com/") == :ok
    assert URL.revoke_object_url("not a URL") == :ok
    assert URL.revoke_object_url("blob:null/unknown") == :ok
    assert {:fulfilled, _response} = fetch(url)

    # A fetch reads the store when it starts: a revoke after it has no
    # effect on it.
    promise = Web.fetch(url)
    assert URL.revoke_object_url(url) == :ok
    assert {:fulfilled, response} = Web.Promise.wait(promise)
    assert text(response) == "a"

    assert {:rejected, %Web.TypeError{}} = fetch(url)
  end

  test "the dispatcher gives the response with fetch/1 of Web.Dispatcher" do
    url = URL.create_object_url(Blob.new(["abc"]))

    assert {:ok, %Web.Response{status: 200}} =
             Web.Dispatcher.Blob.fetch(Web.Request.new(url))

    assert {:error, :blob_url_method_not_get} =
             Web.Dispatcher.Blob.fetch(Web.Request.new(url, method: "PUT"))

    request = %{Web.Request.new(url) | dispatcher: Web.Dispatcher.Blob}
    assert {:fulfilled, %Web.Response{}} = fetch(request)

    assert {:error, :blob_url_not_found} =
             Web.Dispatcher.Blob.fetch(Web.Request.new("https://example.com/"))
  end

  describe "the blob URL entry of a request" do
    # The URL parser of the URL Standard resolves the blob URL entry of a
    # `blob:` URL, and the constructor of `Request` parses its input. The
    # steps "scheme fetch" of the Fetch Standard then use the entry of the
    # URL of the request. Thus a revoke after the constructor has no effect
    # on the fetch of the request.
    test "a request keeps the blob after a revoke of its URL" do
      url = URL.create_object_url(Blob.new(["kept"], type: "text/plain"))
      request = Web.Request.new(url)
      with_fragment = Web.Request.new(url <> "#part")
      assert URL.revoke_object_url(url) == :ok

      for target <- [request, with_fragment] do
        assert {:fulfilled, response} = fetch(target)
        assert {response.status, response.url} == {200, url}
        assert Web.Headers.get(response.headers, "content-type") == "text/plain"
        assert text(response) == "kept"
      end

      # The URL has no entry now: a new request and the URL fail.
      assert {:rejected, %Web.TypeError{}} = fetch(Web.Request.new(url))
      assert {:rejected, %Web.TypeError{}} = fetch(url)
    end

    test "a clone, and a request made from the request, keep the entry" do
      url = URL.create_object_url(Blob.new(["kept"]))
      request = Web.Request.new(url)
      assert URL.revoke_object_url(url) == :ok

      {request, clone} = Web.Request.clone(request)
      same = Web.Request.new(request)
      copy = Web.Request.new(request, headers: [{"x-copy", "1"}])

      for target <- [request, clone, same, copy] do
        assert {:fulfilled, response} = fetch(target)
        assert text(response) == "kept"
      end

      # The method is a step of "scheme fetch": the entry does not change it.
      assert {:rejected, %Web.TypeError{}} = fetch(Web.Request.new(request, method: "POST"))
    end

    # The Standard converts a `URL` object to a string, and the constructor
    # parses the string: the entry is the entry at the time of the
    # constructor, not at the time of the parse of the `Web.URL`.
    test "a request for a URL struct resolves the entry at the constructor" do
      url = URL.create_object_url(Blob.new(["a"]))
      record = URL.new(url)
      before_revoke = Web.Request.new(record)
      assert URL.revoke_object_url(url) == :ok

      assert {:fulfilled, response} = fetch(before_revoke)
      assert text(response) == "a"
      assert {:rejected, %Web.TypeError{}} = fetch(Web.Request.new(record))
    end

    # The File API removes the entries of a global when the global goes
    # away. A request that has the entry keeps the blob.
    test "a request keeps the blob after the stop of the process of the URL" do
      store = Process.whereis(BlobURLStore)
      test = self()

      {maker, monitor} =
        spawn_monitor(fn ->
          send(test, {:url, URL.create_object_url(Blob.new(["owned"]))})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:url, url}
      request = Web.Request.new(url)

      # The trace gives the stop message of the store: a call after it
      # comes after the removal of the entries of the process.
      session = :trace.session_create(:blob_url_owner, self(), [])

      try do
        1 = :trace.process(session, store, true, [:receive])
        send(maker, :stop)
        assert_receive {:DOWN, ^monitor, :process, ^maker, :normal}
        assert_receive {:trace, ^store, :receive, {:DOWN, _ref, :process, ^maker, :normal}}
      after
        :trace.session_destroy(session)
      end

      _state = :sys.get_state(store)
      assert BlobURLStore.resolve(url) == nil

      assert {:fulfilled, response} = fetch(request)
      assert text(response) == "owned"
      assert {:rejected, %Web.TypeError{}} = fetch(url)
    end

    # The entry goes with the URL of the constructor. A struct with a
    # different URL, such as a struct that the caller changed, resolves its
    # URL at the fetch.
    test "a request struct with a different URL resolves its URL at the fetch" do
      first = URL.create_object_url(Blob.new(["first"]))
      second = URL.create_object_url(Blob.new(["second"]))
      request = Web.Request.new(first)
      assert URL.revoke_object_url(first) == :ok

      changed = %{request | url: URL.new(second)}
      assert {:fulfilled, response} = fetch(changed)
      assert text(response) == "second"

      assert URL.revoke_object_url(second) == :ok
      assert {:rejected, %Web.TypeError{}} = fetch(changed)

      assert {:fulfilled, response} = fetch(%{changed | url: request.url})
      assert text(response) == "first"
    end

    # The model: each request has the bytes of the entry of its URL at the
    # constructor, or no entry. A clone has the entry of its request.
    property "a fetch of a request gives the entry of its URL at the constructor" do
      check all(operations <- list_of(entry_operation(), max_length: 24), max_runs: 60) do
        model = Enum.reduce(operations, %{urls: %{}, requests: [], count: 0}, &entry_step/2)

        for {request, expected} <- model.requests do
          assert_entry_fetch(request, expected)
        end

        for {url, _bytes} <- Map.values(model.urls), do: URL.revoke_object_url(url)
      end
    end
  end

  defp entry_operation do
    one_of([
      tuple({constant(:create), integer(0..2)}),
      tuple({constant(:request), integer(0..2), member_of([:string, :struct, :fragment])}),
      tuple({constant(:revoke), integer(0..2)}),
      tuple({constant(:clone), integer(0..7)}),
      tuple({constant(:fetch), integer(0..7)})
    ])
  end

  defp entry_step({:create, slot}, model) do
    bytes = "blob #{model.count}"
    url = URL.create_object_url(Blob.new([bytes]))
    %{model | urls: Map.put(model.urls, slot, {url, bytes}), count: model.count + 1}
  end

  defp entry_step({:request, slot, form}, model) do
    case Map.fetch(model.urls, slot) do
      {:ok, {url, bytes}} ->
        input =
          case form do
            :string -> url
            :struct -> URL.new(url)
            :fragment -> url <> "#fragment"
          end

        expected = if BlobURLStore.resolve(url), do: bytes, else: :network_error
        %{model | requests: [{Web.Request.new(input), expected} | model.requests]}

      :error ->
        model
    end
  end

  defp entry_step({:revoke, slot}, model) do
    with {:ok, {url, _bytes}} <- Map.fetch(model.urls, slot), do: URL.revoke_object_url(url)
    model
  end

  defp entry_step({:clone, _index}, %{requests: []} = model), do: model

  defp entry_step({:clone, index}, model) do
    index = rem(index, length(model.requests))
    {request, expected} = Enum.at(model.requests, index)
    {request, clone} = Web.Request.clone(request)
    requests = List.replace_at(model.requests, index, {request, expected})
    %{model | requests: [{clone, expected} | requests]}
  end

  defp entry_step({:fetch, _index}, %{requests: []} = model), do: model

  defp entry_step({:fetch, index}, model) do
    {request, expected} = Enum.at(model.requests, rem(index, length(model.requests)))
    assert_entry_fetch(request, expected)
    model
  end

  defp assert_entry_fetch(request, :network_error),
    do: assert({:rejected, %Web.TypeError{}} = fetch(request))

  defp assert_entry_fetch(request, bytes) do
    assert {:fulfilled, response} = fetch(request)
    assert text(response) == bytes
  end

  describe "the lifetime of a blob URL" do
    # The store does the requests one at a time. The test suspends it, and
    # puts the add of a process and the stop of that process in its mailbox
    # in a known sequence.
    test "a process that stops while its add waits gets no URL" do
      store = Process.whereis(BlobURLStore)
      test = self()

      # The process has a URL: the store monitors it.
      {maker, monitor} =
        spawn_monitor(fn ->
          send(test, {:first, URL.create_object_url(Blob.new(["a"]))})
          send(test, {:second_url, "blob:null/" <> Base.encode16(:crypto.strong_rand_bytes(4))})

          receive do
            {:add, url} -> BlobURLStore.add(url, Blob.new(["b"]))
          end
        end)

      assert_receive {:first, first}
      assert_receive {:second_url, second}

      true = :erlang.suspend_process(store)

      try do
        send(maker, {:add, second})
        await_add(store, maker)
        Process.exit(maker, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^maker, :killed}
      after
        :erlang.resume_process(store)
      end

      # The store did the add: the call of the test comes after it.
      _state = :sys.get_state(store)

      eventually(fn ->
        BlobURLStore.resolve(first) == nil and
          BlobURLStore.resolve(second) == nil
      end)
    end

    test "a process with no URL that stops while its add waits gets no URL" do
      store = Process.whereis(BlobURLStore)
      url = "blob:null/" <> Base.encode16(:crypto.strong_rand_bytes(4))
      true = :erlang.suspend_process(store)

      try do
        {maker, monitor} =
          spawn_monitor(fn -> BlobURLStore.add(url, Blob.new(["a"])) end)

        await_add(store, maker)
        Process.exit(maker, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^maker, :killed}
      after
        :erlang.resume_process(store)
      end

      # The store did the add: the call of the test comes after it.
      _state = :sys.get_state(store)

      eventually(fn -> BlobURLStore.resolve(url) == nil end)
    end
  end

  # The store keeps the URLs of each process in a second table. An add of
  # a URL by another process, and a revoke, remove the URL from the keys of
  # its old process: the stop of that process does not remove the new
  # entry.
  describe "the URLs of a process" do
    test "an add of a URL by another process replaces the entry and its process" do
      url = "blob:null/" <> Base.encode16(:crypto.strong_rand_bytes(8))
      {first, second} = {owner(), owner()}
      blob = Blob.new(["second"])
      command(first, {:add, url, Blob.new(["first"])})
      command(second, {:add, url, blob})

      stop_owner(first)
      assert BlobURLStore.resolve(url) == blob
      stop_owner(second)
      assert BlobURLStore.resolve(url) == nil
    end

    test "a URL that a process revoked and another process added stays at the stop of the first" do
      url = "blob:null/" <> Base.encode16(:crypto.strong_rand_bytes(8))
      {first, second} = {owner(), owner()}
      blob = Blob.new(["second"])
      command(first, {:add, url, Blob.new(["first"])})
      command(first, {:remove, url})
      assert BlobURLStore.resolve(url) == nil
      command(second, {:add, url, blob})

      stop_owner(first)
      assert BlobURLStore.resolve(url) == blob
      stop_owner(second)
      assert BlobURLStore.resolve(url) == nil
    end
  end

  # A `:DOWN` message of a process that is not the store revoked the URLs
  # of the process of the message, and a message with no clause stopped the
  # store: each blob URL of the node went away.
  describe "the messages of other processes" do
    test "a :DOWN message of a monitor that the store did not make has no effect" do
      store = Process.whereis(BlobURLStore)
      url = "blob:null/" <> Base.encode16(:crypto.strong_rand_bytes(8))
      blob = Blob.new(["kept"])
      owner = owner()
      command(owner, {:add, url, blob})

      send(store, {:DOWN, make_ref(), :process, owner, :killed})
      send(store, :hello)
      GenServer.cast(store, :hello)
      assert {:timeout, _call} = catch_exit(GenServer.call(store, :hello, 0))

      for {wrong, object, process} <- [
            {"blob:null/not-a-blob", :not_a_blob, self()},
            {"blob:null/not-a-pid", Blob.new(["x"]), :not_a_pid},
            {:not_a_string, Blob.new(["x"]), self()}
          ] do
        add = {:add, wrong, object, process}
        assert {:timeout, _call} = catch_exit(GenServer.call(store, add, 0))
      end

      _state = :sys.get_state(store)
      assert Process.whereis(BlobURLStore) == store
      assert BlobURLStore.resolve(url) == blob
      assert BlobURLStore.resolve("blob:null/not-a-blob") == nil
      assert BlobURLStore.resolve("blob:null/not-a-pid") == nil

      stop_owner(owner)
      assert BlobURLStore.resolve(url) == nil
    end
  end

  # A process that adds and removes URLs for the test.
  defp owner do
    test = self()
    spawn(fn -> owner_loop(test) end)
  end

  defp owner_loop(test) do
    receive do
      {:add, url, blob} ->
        :ok = BlobURLStore.add(url, blob)
        send(test, {:done, self()})
        owner_loop(test)

      {:remove, url} ->
        :ok = BlobURLStore.remove(url)
        send(test, {:done, self()})
        owner_loop(test)

      :stop ->
        :ok
    end
  end

  defp command(owner, command) do
    send(owner, command)
    assert_receive {:done, ^owner}
  end

  # Stops the process, and waits until the store removed its entries. The
  # trace gives the stop message of the store: a call after it comes after
  # the removal.
  defp stop_owner(owner) do
    store = Process.whereis(BlobURLStore)
    monitor = Process.monitor(owner)
    session = :trace.session_create(:blob_url_owner, self(), [])

    try do
      1 = :trace.process(session, store, true, [:receive])
      send(owner, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}
      assert_receive {:trace, ^store, :receive, {:DOWN, _ref, :process, ^owner, :normal}}
    after
      :trace.session_destroy(session)
    end

    _state = :sys.get_state(store)
    :ok
  end

  # Waits until the mailbox of the store has the add of the process. Other
  # tests can use the store at the same time.
  defp await_add(store, maker, attempts \\ 200) do
    {:messages, messages} = Process.info(store, :messages)

    cond do
      Enum.any?(
        messages,
        &match?({:"$gen_call", {^maker, _tag}, {:add, _url, _blob, _owner}}, &1)
      ) ->
        :ok

      attempts == 0 ->
        flunk("the mailbox of the store does not have the add")

      true ->
        Process.sleep(5) && await_add(store, maker, attempts - 1)
    end
  end

  defp eventually(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("the condition did not become true")
      true -> Process.sleep(5) && eventually(fun, attempts - 1)
    end
  end

  describe "a request with a Range header" do
    setup do
      %{url: URL.create_object_url(Blob.new(["0123456789"], type: "text/plain"))}
    end

    defp range(url, value) do
      case fetch(url, headers: [{"range", value}]) do
        {:fulfilled, response} ->
          {response.status, response.status_text,
           Web.Headers.get(response.headers, "content-range"),
           Web.Headers.get(response.headers, "content-length"),
           Web.Headers.get(response.headers, "content-type"), text(response)}

        {:rejected, %Web.TypeError{}} ->
          :network_error
      end
    end

    test "gives the status 206 and the bytes of one range", %{url: url} do
      assert range(url, "bytes=2-4") ==
               {206, "Partial Content", "bytes 2-4/10", "3", "text/plain", "234"}

      assert range(url, "bytes = 7 -") ==
               {206, "Partial Content", "bytes 7-9/10", "3", "text/plain", "789"}

      assert range(url, "bytes=-3") ==
               {206, "Partial Content", "bytes 7-9/10", "3", "text/plain", "789"}

      assert range(url, "bytes=8-100") ==
               {206, "Partial Content", "bytes 8-9/10", "2", "text/plain", "89"}
    end

    test "gives a network error for a range that is not valid", %{url: url} do
      for value <-
            ["bytes=10-", "bytes=4-2", "bytes=-", "bytes=a-b", "bits=0-1", "bytes0-1"] ++
              ["bytes=0-1,3-4", "bytes=+1-2", "bytes=1-+2"] do
        assert range(url, value) == :network_error, value
      end
    end

    property "the bytes of a range are the bytes of the slice of the range" do
      check all(first <- integer(0..9), length <- integer(1..12)) do
        url = URL.create_object_url(Blob.new(["0123456789"]))
        last = first + length - 1
        expected = binary_part("0123456789", first, min(length, 10 - first))

        assert {206, _, _, _, _, ^expected} = range(url, "bytes=#{first}-#{last}")
      end
    end

    # The steps of the Fetch Standard: a suffix length larger than the size
    # gives a negative start, and "slice blob" counts a negative start from
    # the end. WPT (`fetch/range/blob.any.js`) has no test of these ranges.
    test "a suffix longer than the blob, and a suffix of 0, give the result of the Standard",
         %{url: url} do
      assert range(url, "bytes=-15") ==
               {206, "Partial Content", "bytes -5-9/10", "5", "text/plain", "56789"}

      assert range(url, "bytes=-0") ==
               {206, "Partial Content", "bytes 10-9/10", "0", "text/plain", ""}

      assert range(url, "bytes=-10") ==
               {206, "Partial Content", "bytes 0-9/10", "10", "text/plain", "0123456789"}
    end

    # Audit L-23: 2.1 million digits raised `SystemLimitError` out of
    # `Web.fetch/2`.
    test "a value with many digits is larger than the blob, and raises nothing", %{url: url} do
      many = String.duplicate("9", 2_100_000)

      assert range(url, "bytes=#{many}-") == :network_error
      assert range(url, "bytes=#{many}-#{many}") == :network_error
      assert {206, _, "bytes 3-9/10", "7", _, "3456789"} = range(url, "bytes=3-#{many}")

      # The leading zeros do not count.
      zeros = String.duplicate("0", 100_000)
      assert {206, _, "bytes 3-4/10", "2", _, "34"} = range(url, "bytes=#{zeros}3-#{zeros}4")

      # A suffix length of more than 19 digits counts as 10^19.
      assert range(url, "bytes=-#{many}") ==
               {206, "Partial Content", "bytes -9999999999999999990-9/10", "10", "text/plain",
                "0123456789"}
    end

    property "each range gives the result of the steps of the Standard with exact numbers" do
      value =
        one_of([
          constant(""),
          map(integer(0..15), &Integer.to_string/1),
          map(integer(19..40), &String.duplicate("9", &1))
        ])

      check all(
              first <- value,
              last <- value,
              zeros <- list_of(member_of(["", "0", "0000000000000000000000"]), length: 2)
            ) do
        url = URL.create_object_url(Blob.new(["0123456789"]))

        [first_text, last_text] =
          for {zeros, value} <- Enum.zip(zeros, [first, last]),
              do: if(value == "", do: "", else: zeros <> value)

        header = "bytes=#{first_text}-#{last_text}"

        assert range(url, header) |> without_suffix_text(first, last) ==
                 standard(first, last, 10) |> without_suffix_text(first, last),
               header
      end
    end
  end

  # The steps "scheme fetch" for a blob of `size` bytes `0123456789`, with
  # the numbers of Elixir, which have no limit.
  defp standard(first, last, size), do: standard_range(position(first), position(last), size)

  defp position(""), do: nil
  defp position(text), do: String.to_integer(text)

  defp standard_range(nil, nil, _size), do: :network_error
  defp standard_range(nil, stop, size), do: partial(size - stop, size - 1, size)
  defp standard_range(start, stop, _size) when stop != nil and start > stop, do: :network_error
  defp standard_range(start, _stop, size) when start >= size, do: :network_error

  defp standard_range(start, stop, size) when stop == nil or stop >= size,
    do: partial(start, size - 1, size)

  defp standard_range(start, stop, size), do: partial(start, stop, size)

  # "Slice blob": a negative start counts from the end.
  defp partial(start, stop, size) do
    from = if start < 0, do: max(size + start, 0), else: start
    bytes = binary_part("0123456789", from, max(stop + 1 - from, 0))

    {206, "Partial Content", "bytes #{start}-#{stop}/#{size}",
     Integer.to_string(byte_size(bytes)), "", bytes}
  end

  # The text of `Content-Range` for a suffix length of more than 19
  # digits has 10^19 in the place of the length: see
  # `Web.Dispatcher.Blob`.
  defp without_suffix_text({206, text, _range, length, _type, bytes}, "", last)
       when byte_size(last) > 19,
       do: {206, text, length, bytes}

  defp without_suffix_text({206, text, range, length, _type, bytes}, _first, _last),
    do: {206, text, range, length, bytes}

  defp without_suffix_text(other, _first, _last), do: other

  describe "a file of a live form" do
    # A multipart body with one file of `bytes`.
    defp live_file(bytes) do
      body =
        ~s(--B\r\ncontent-disposition: form-data; name="f"; filename="a.bin"\r\n\r\n) <>
          bytes <> "\r\n--B--\r\n"

      headers = [{"content-type", "multipart/form-data; boundary=B"}]
      response = Web.Response.new(body, headers: headers)
      file = Web.FormData.get(Web.await(Web.Response.form_data(response)), "f")
      assert %Web.File{stream: %Web.ReadableStream{}, size: nil} = file
      file
    end

    defp head(response) do
      bytes = response |> Web.Response.bytes() |> Web.await() |> to_string()

      {response.status, Web.Headers.get(response.headers, "content-length"),
       Web.Headers.get(response.headers, "content-range"), bytes}
    end

    # Audit L-22: the first fetch gave `content-length: 0` with 300,000
    # bytes, and the second fetch gave no bytes.
    test "gives the same bytes to each fetch, with their size in Content-Length" do
      bytes = :binary.copy("A", 300_000)
      url = URL.create_object_url(live_file(bytes))

      for _fetch <- 1..2 do
        assert {:fulfilled, response} = fetch(url)
        assert head(response) == {200, "300000", nil, bytes}
      end

      assert {:fulfilled, response} = fetch(url, headers: [{"range", "bytes=0-9"}])
      assert head(response) == {206, "10", "bytes 0-9/300000", "AAAAAAAAAA"}
    end

    test "raises Web.TypeError for a file whose stream was read" do
      file = live_file("abc")
      assert URL.create_object_url(file) =~ @uuid

      assert_raise Web.TypeError, ~r/live form/, fn -> URL.create_object_url(file) end
    end

    property "the size of the bytes is the Content-Length of each fetch" do
      check all(bytes <- binary(max_length: 200)) do
        url = URL.create_object_url(live_file(bytes))

        for _fetch <- 1..2 do
          assert {:fulfilled, response} = fetch(url)
          size = Integer.to_string(byte_size(bytes))
          assert head(response) == {200, size, nil, bytes}
        end
      end
    end
  end
end
