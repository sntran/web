defmodule Web.FetchServiceWorkerTest do
  # The setting `:service_worker`: a handler between `Web.fetch/2` and the
  # network, as step 3 of "HTTP fetch" of the Fetch Standard. See
  # `Web.Dispatcher.HTTP.ServiceWorker` and `tla/ServerExchange.tla`.
  #
  # The tests set the setting for the application. Thus they cannot run at
  # the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  import Web.Test.Poll, only: [eventually: 1]

  alias Web.Dispatcher.HTTP.ServiceWorker
  alias Web.Test.BanditServer
  alias Web.Test.Processes

  @url "https://api.test/items?q=1"
  @linger 100

  # The network of the tests: it tells each request in the path of its
  # response.
  defmodule Network do
    use Web

    @impl Web
    def fetch(request, _event) do
      url = URL.new(Request.url(request))

      case URL.pathname(url) do
        "/redirect" ->
          Response.new(nil, status: 302, headers: %{"location" => "/plain"})

        "/stream" ->
          events = "data: 1\n\ndata: 2\n\n"
          Response.new(events, headers: %{"content-type" => "text/event-stream"})

        path ->
          Response.new("network #{request.method} #{path} #{await(Request.text(request))}")
      end
    end
  end

  setup_all do
    options = [plug: {Web, Network}, port: 0, startup_log: false, scheme: :http]
    {:ok, server} = BanditServer.start_link(options)
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{base: "http://localhost:#{port}"}
  end

  setup do
    linger = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)

    on_exit(fn ->
      Application.delete_env(:web, :service_worker)

      if linger == nil,
        do: Application.delete_env(:web, :linger),
        else: Application.put_env(:web, :linger, linger)
    end)

    %{tracked: Processes.track()}
  end

  defp put_worker(handler), do: Application.put_env(:web, :service_worker, handler)

  defp outcome(promise), do: await(Promise.then(promise, &{:ok, &1}, &{:error, &1}))
  defp text(response), do: await(Response.text(response))

  # A reader of a body, and its next chunk as a binary, or `:done`.
  defp reader(response), do: ReadableStream.get_reader(response.body)

  defp read(reader) do
    case await(ReadableStreamDefaultReader.read(reader)) do
      %{done: true} -> :done
      %{value: value} -> Uint8Array.to_binary(value)
    end
  end

  defmodule Worker do
    use Web

    @impl Web
    def fetch(_request, _event), do: Response.json(%{ok: true})
  end

  describe "the response of the handler" do
    test "a module or a function gives it, with no network", %{tracked: tracked} do
      for handler <- [
            Worker,
            &Worker.fetch/2,
            fn _r, _e -> Promise.resolve(Worker.fetch(1, 2)) end
          ] do
        put_worker(handler)
        assert await(Response.json(await(Web.fetch(@url)))) == %{"ok" => true}
      end

      Processes.assert_stopped(tracked)
    end

    test "it has the attributes of the Standard" do
      put_worker(fn _request, _event ->
        Response.new("a", status: 201, status_text: "Made", headers: %{"x-a" => "b"})
      end)

      response = await(Web.fetch(@url <> "#part"))
      assert %{status: 201, ok: true, status_text: "Made", type: "basic"} = response
      assert %{url: @url, redirected: false} = response
      assert Headers.get(response.headers, "x-a") == "b"
      assert Headers.get(response.headers, "content-type") == "text/plain;charset=UTF-8"
      assert_raise TypeError, fn -> Headers.set(response.headers, "x-a", "c") end
      assert text(response) == "a"
    end

    test "each kind of body", %{tracked: tracked} do
      for {make, method, body} <- [
            {fn -> Response.new(nil) end, "GET", nil},
            {fn -> Response.new("") end, "GET", ""},
            {fn -> Response.new(nil, status: 204) end, "GET", nil},
            {fn -> Response.new("a") end, "HEAD", nil},
            {fn -> Response.new(ReadableStream.from(["a", "", "b"])) end, "GET", "ab"},
            {fn -> Response.new(ReadableStream.from([])) end, "GET", ""}
          ] do
        put_worker(fn _request, _event -> make.() end)
        response = await(Web.fetch(@url, method: method))
        assert is_nil(response.body) == is_nil(body)
        assert text(response) == (body || "")
      end

      Processes.assert_stopped(tracked)
    end

    test "a request with the method HEAD cancels a stream body", %{tracked: tracked} do
      test = self()

      put_worker(fn _request, _event ->
        Response.new(ReadableStream.new(%{cancel: fn _reason -> send(test, :canceled) end}))
      end)

      assert await(Web.fetch(@url, method: "HEAD")).body == nil
      assert_receive :canceled, 5_000
      Processes.assert_stopped(tracked)
    end

    # These are steps of "HTTP-network-or-cache fetch".
    test "the statuses 407 and 421 are statuses as the others" do
      test = self()

      for status <- [407, 421] do
        put_worker(fn _request, _event ->
          send(test, {:call, status})
          Response.new("a", status: status)
        end)

        assert await(Web.fetch(@url)).status == status
        assert_received {:call, ^status}
        refute_received {:call, _status}
      end
    end

    test "the integrity metadata applies to it" do
      put_worker(fn _request, _event -> Response.new("a") end)
      digest = "sha256-" <> Base.encode64(:crypto.hash(:sha256, "a"))
      assert text(await(Web.fetch(@url, integrity: digest))) == "a"

      put_worker(fn _request, _event -> Response.new("b") end)
      assert {:error, error} = outcome(Web.fetch(@url, integrity: digest))
      assert error.cause == :integrity_mismatch
    end

    test "the entry of Resource Timing has the start time of the service worker", %{base: base} do
      put_worker(fn request, _event ->
        if Request.url(request) == @url, do: Response.new("abc")
      end)

      now = Performance.now()
      assert text(await(Web.fetch(@url))) == "abc"
      assert "network" <> _ = text(await(Web.fetch(base <> "/a")))

      entry = fn url ->
        eventually(fn -> List.first(Performance.get_entries_by_name(url)) end)
      end

      assert %{response_status: 200, encoded_body_size: 0, next_hop_protocol: ""} = entry.(@url)
      assert entry.(@url).worker_start >= now
      assert %{worker_start: +0.0, next_hop_protocol: "http/1.1"} = entry.(base <> "/a")
    end
  end

  describe "the request for the handler" do
    test "it is a clone of the request of the fetch" do
      test = self()

      put_worker(fn request, event ->
        send(test, {:request, request, event, await(Request.text(request))})
        Response.new("")
      end)

      init = [
        method: "PUT",
        body: "abc",
        headers: %{"x-a" => "b"},
        referrer: "https://api.test/r"
      ]

      await(Web.fetch(@url <> "#part", init))
      assert_receive {:request, request, event, "abc"}
      assert %{method: "PUT", referrer: "https://api.test/r"} = request
      assert Request.url(request) == @url <> "#part"
      # The network adds the other headers, for example `User-Agent`.
      assert Headers.to_list(request.headers) == [
               {"accept", "*/*"},
               {"content-type", "text/plain;charset=UTF-8"},
               {"x-a", "b"}
             ]

      assert_raise TypeError, fn -> Headers.set(request.headers, "x-a", "c") end
      assert %ExtendableEvent{type: "fetch", is_trusted: true, remote_address: nil} = event
    end

    test "a header Accept of the caller stays" do
      put_worker(fn request, _event -> Response.new(Headers.get(request.headers, "accept")) end)
      response = await(Web.fetch(@url, headers: %{"accept" => "text/css"}))
      assert text(response) == "text/css"
    end

    test "a stream body goes to the handler, and its rest is canceled", %{tracked: tracked} do
      test = self()

      body = fn ->
        ReadableStream.new(%{
          pull: &ReadableStreamDefaultController.enqueue(&1, "ab"),
          cancel: fn _reason -> send(test, :canceled) end
        })
      end

      put_worker(fn request, _event ->
        reader = ReadableStream.get_reader(request.body)
        chunk = await(ReadableStreamDefaultReader.read(reader)).value
        # The promise waits for the cancel of the other branch of the clone,
        # which comes after the response.
        _promise = ReadableStreamDefaultReader.cancel(reader)
        Response.new(chunk)
      end)

      assert text(await(Web.fetch(@url, method: "POST", body: body.(), duplex: "half"))) == "ab"
      assert_receive :canceled, 5_000

      # A handler that does not read the body leaves no process of the clone.
      put_worker(fn _request, _event -> Response.new("a") end)
      stream = body.()
      assert text(await(Web.fetch(@url, method: "POST", body: stream, duplex: "half"))) == "a"
      assert_receive :canceled, 5_000
      Processes.assert_stopped(tracked)
    end

    # The handler has a clone of the body: its source stops when the handler
    # and the fetch canceled their streams. The cancel of the fetch does not
    # wait for the end of the processes of the request.
    test "the response cancels the stream body of the fetch at once" do
      Application.put_env(:web, :linger, 20_000)
      test = self()

      put_worker(fn request, _event ->
        _promise = ReadableStream.cancel(request.body)
        Response.new("a")
      end)

      body = ReadableStream.new(%{cancel: fn _reason -> send(test, :canceled) end})
      assert text(await(Web.fetch(@url, method: "POST", body: body, duplex: "half"))) == "a"
      assert_receive :canceled, 5_000
    end
  end

  describe "a handler that gives nil" do
    test "the request goes to the network with its body", %{base: base, tracked: tracked} do
      for handler <- [
            fn _request, _event -> nil end,
            fn _request, _event -> Promise.resolve(nil) end,
            # The handler gets a clone: the network gets all the bytes.
            fn request, _event ->
              "abc" = await(Request.text(request))
              nil
            end
          ],
          init <- [[body: "abc"], [body: ReadableStream.from(["ab", "c"]), duplex: "half"]] do
        put_worker(handler)
        response = await(Web.fetch(base <> "/a", [method: "POST"] ++ init))
        assert text(response) == "network POST /a abc"
      end

      Processes.assert_stopped(tracked)
    end

    test "a redirect of the network does not go to the handler", %{base: base} do
      test = self()

      put_worker(fn request, _event ->
        send(test, {:url, Request.url(request)})
        nil
      end)

      response = await(Web.fetch(base <> "/redirect"))
      assert text(response) == "network GET /plain "
      assert response.redirected
      assert_received {:url, _first}
      refute_received {:url, _second}
    end
  end

  describe "a redirect of the handler" do
    defp redirects(location) do
      fn request, _event ->
        case URL.pathname(URL.new(Request.url(request))) do
          "/items" -> Response.redirect(location, 307)
          "/next" -> Response.new("next #{request.method} #{await(Request.text(request))}")
          _path -> nil
        end
      end
    end

    test "it goes to the handler again, or to the network", %{base: base} do
      put_worker(redirects("https://api.test/next"))
      response = await(Web.fetch(@url, method: "POST", body: "abc"))
      assert %{url: "https://api.test/next", redirected: true} = response
      assert text(response) == "next POST abc"

      put_worker(redirects(base <> "/a"))
      response = await(Web.fetch(@url))
      assert %{redirected: true} = response
      assert text(response) == "network GET /a "
    end

    test "the other redirect modes" do
      put_worker(redirects("https://api.test/next"))
      response = await(Web.fetch(@url, redirect: "manual"))
      assert %{status: 307, redirected: false, url: @url} = response
      assert Headers.get(response.headers, "location") == "https://api.test/next"

      assert {:error, %TypeError{cause: :redirect_error}} =
               outcome(Web.fetch(@url, redirect: "error"))
    end

    test "the count of the redirects has a limit" do
      put_worker(fn _request, _event -> Response.redirect(@url) end)
      assert {:error, %TypeError{cause: :too_many_redirects}} = outcome(Web.fetch(@url))
    end

    # The base URL of a location is the URL of the response. A response that
    # the handler made has none.
    test "a relative location needs a response with a URL", %{base: base} do
      relative = Response.new(nil, status: 302, headers: %{"location" => "/next"})
      put_worker(fn _request, _event -> relative end)
      assert {:error, %TypeError{cause: :redirect_invalid_location}} = outcome(Web.fetch(@url))

      put_worker(fn request, _event ->
        if URL.pathname(URL.new(Request.url(request))) == "/items",
          do: Web.fetch(base <> "/redirect", redirect: "manual")
      end)

      assert text(await(Web.fetch(@url))) == "network GET /plain "
    end

    # "request's redirect mode is not "follow" and response's URL list has
    # more than one item".
    test "a redirected response is an error for the other redirect modes", %{base: base} do
      put_worker(fn _request, _event -> Web.fetch(base <> "/redirect") end)
      response = await(Web.fetch(@url))
      assert %{redirected: true, url: url} = response
      assert url == base <> "/plain"

      for mode <- ["manual", "error"] do
        assert {:error, %TypeError{message: message} = error} =
                 outcome(Web.fetch(@url, redirect: mode))

        assert error.cause == :service_worker_redirected
        assert message =~ "the service worker gave a redirected response"
      end
    end
  end

  describe "a failure of the handler" do
    test "the fetch rejects with a TypeError", %{tracked: tracked} do
      used = fn ->
        response = Response.new(ReadableStream.from(["a"]))
        await(Response.text(response))
        response
      end

      for {fun, message} <- [
            {fn -> raise "no answer" end, ": the service worker failed: no answer"},
            {fn -> throw(:secret) end, ": the service worker failed"},
            {fn -> exit(:secret) end, ": the service worker failed"},
            {fn -> Promise.reject(:secret) end, ": the service worker failed"},
            {fn -> Promise.reject(%RuntimeError{message: "b"}) end,
             ": the service worker failed: b"},
            {fn -> hd(Process.get(make_ref(), [])) end,
             ": the service worker failed: errors were found at the given arguments:\n\n" <>
               "  * 1st argument: not a nonempty list\n"},
            {&kill/0, ": the service worker failed"}
          ] do
        put_worker(fn _request, _event -> fun.() end)
        assert {:error, %TypeError{} = error} = outcome(Web.fetch(@url))
        assert error.message == "fetch failed" <> message
        assert {:service_worker, _reason} = error.cause
      end

      for {fun, message} <- [
            {fn -> Response.error() end, "The handler gave a network error."},
            {fn -> "text" end,
             "The handler must give a Web.Response, a WebSocket of the request, or nil, got: "},
            {used, "The body of the response is already used."}
          ] do
        put_worker(fn _request, _event -> fun.() end)
        assert {:error, %TypeError{} = error} = outcome(Web.fetch(@url))
        assert error.message =~ message
      end

      Processes.assert_stopped(tracked)
    end

    # The signal can come after the return of `Process.exit/2`.
    defp kill do
      Process.exit(self(), :kill)
      receive do: (:never -> :ok)
    end

    # A handler that gives the promise of its own fetch changes nothing.
    test "the error of a fetch of the handler stays as it is" do
      put_worker(fn _request, _event -> Web.fetch("http://localhost:1/") end)
      assert {:error, %TypeError{cause: :bad_port}} = outcome(Web.fetch(@url))
    end

    test "the exit of an await has the place of the exception" do
      put_worker(fn _request, _event -> raise "no answer" end)

      try do
        await(Web.fetch(@url))
      catch
        :exit, %TypeError{} ->
          assert [{__MODULE__, _function, _arity, location} | _rest] = __STACKTRACE__
          assert to_string(location[:file]) =~ "fetch_service_worker_test.exs"
      end
    end

    test "an error of the stream body rejects the read", %{tracked: tracked} do
      test = self()

      for stop <- [
            fn controller, _handler ->
              ReadableStreamDefaultController.error(controller, %RuntimeError{message: "source"})
            end,
            fn controller, _handler ->
              ReadableStreamDefaultController.enqueue(controller, %{no: :bytes})
            end,
            fn _controller, handler -> Process.exit(handler, :kill) end
          ] do
        # A second pull can come before the cancel of the stream.
        ref = make_ref()

        put_worker(fn _request, _event ->
          handler = self()

          Response.new(
            ReadableStream.new(%{
              start: &ReadableStreamDefaultController.enqueue(&1, "ab"),
              pull: fn controller ->
                send(test, {ref, self()})
                receive do: (:continue -> stop.(controller, handler))
              end
            })
          )
        end)

        reader = reader(await(Web.fetch(@url)))
        assert read(reader) == "ab"
        assert_receive {^ref, worker}, 5_000
        send(worker, :continue)
        assert %TypeError{cause: {:service_worker, _reason}} = catch_exit(read(reader))
      end

      Processes.assert_stopped(tracked)
    end
  end

  describe "the requests of the handler" do
    # The Standard: a request of a service worker has the service-workers
    # mode "none".
    test "each fetch of the code of the handler goes to the network", %{base: base} do
      test = self()

      for own <- [
            fn -> text(await(Web.fetch(base <> "/own"))) end,
            fn -> await(Promise.then(Promise.resolve(1), fn _ -> own_text(base) end)) end,
            fn -> Task.await(Task.async(fn -> own_text(base) end)) end,
            fn ->
              Task.await(Task.async(fn -> Task.await(Task.async(fn -> own_text(base) end)) end))
            end,
            fn ->
              stream = ReadableStream.from(Stream.map([1], fn _ -> own_text(base) end))
              await(ReadableStreamDefaultReader.read(ReadableStream.get_reader(stream))).value
            end
          ] do
        put_worker(fn request, _event ->
          send(test, {:url, Request.url(request)})
          Response.new(own.())
        end)

        assert text(await(Web.fetch(@url))) == "network GET /own "
        assert_received {:url, @url}
        refute_received {:url, _url}
      end
    end

    defp own_text(base), do: text(await(Web.fetch(base <> "/own")))

    test "Cache.add and an EventSource use the handler, and not in the handler", %{base: base} do
      name = "service worker #{System.unique_integer()}"
      test = self()

      put_worker(fn request, _event ->
        send(test, {:url, Request.url(request)})

        case Request.url(request) do
          @url ->
            Response.new("worker")

          "https://api.test/events" ->
            Response.new("data: a\n\n", headers: %{"content-type" => "text/event-stream"})

          "https://api.test/own" ->
            source = EventSource.new(base <> "/stream")

            data =
              await(
                Promise.new(fn resolve, _reject ->
                  EventSource.onmessage(source, &resolve.(&1.data))
                end)
              )

            EventSource.close(source)
            Response.new(data)
        end
      end)

      cache = await(CacheStorage.open(name))
      await(Cache.add(cache, @url))
      assert text(await(Cache.match(cache, @url))) == "worker"
      await(CacheStorage.delete(name))

      source = EventSource.new("https://api.test/events")
      EventSource.onmessage(source, &send(test, {:data, &1.data}))
      assert_receive {:data, "a"}, 5_000
      EventSource.close(source)

      assert text(await(Web.fetch("https://api.test/own"))) in ["1", "2"]
      refute_received {:url, "http://localhost" <> _path}
    end

    test "only an HTTP request goes to the handler" do
      put_worker(fn _request, _event -> raise "a request" end)
      blob_url = URL.create_object_url(Blob.new(["blob"]))
      assert text(await(Web.fetch("data:,data"))) == "data"
      assert text(await(Web.fetch(blob_url))) == "blob"
      URL.revoke_object_url(blob_url)
      assert {:error, %TypeError{cause: :bad_port}} = outcome(Web.fetch("https://api.test:25/"))
    end

    # `clientId` of a `FetchEvent`: the process that started the work.
    test "the event has the client of the request", %{tracked: tracked} do
      test = self()

      put_worker(fn _request, event ->
        send(test, {:client, event.client_id, event.remote_address})
        Response.new("data: a\n\n", headers: %{"content-type" => "text/event-stream"})
      end)

      assert await(Web.fetch(@url)).status == 200
      assert_receive {:client, ^test, nil}
      # A different process is a different client.
      spawn(fn -> send(test, {:other, self(), await(Web.fetch(@url)).status}) end)
      assert_receive {:other, other, 200}, 5_000
      assert_receive {:client, ^other, nil}
      # An event source and a cache make their requests for the client.
      source = EventSource.new(@url)
      assert_receive {:client, ^test, nil}, 5_000
      EventSource.close(source)
      cache = await(CacheStorage.open("client"))
      await(Cache.add(cache, @url))
      assert_receive {:client, ^test, nil}
      await(CacheStorage.delete("client"))
      Processes.assert_stopped(tracked)
    end

    # The work of a process: a `Task`, a promise, a callback of `then`, a stream,
    # and a timer, one in the other.
    @works [:task, :promise, :then, :stream, :timer]

    property "the client is the same for each work of a process" do
      check all(
              works <- list_of(member_of(@works), max_length: 5),
              inner <- list_of(member_of(@works), max_length: 3),
              max_runs: 40
            ) do
        test = self()

        put_worker(fn request, event ->
          send(test, {:client, event.client_id})
          # The request of the handler goes to the network, thus it fails.
          assert {:error, %TypeError{}} =
                   work(inner, fn -> outcome(Web.fetch("http://localhost:1/")) end)

          Response.new(Request.url(request))
        end)

        assert work(works, fn -> text(await(Web.fetch(@url))) end) == @url
        assert_receive {:client, ^test}
        refute_received {:client, _client}
      end
    end

    defp work([], fun), do: fun.()
    defp work([:task | rest], fun), do: Task.await(Task.async(fn -> work(rest, fun) end))

    defp work([:promise | rest], fun),
      do: await(Promise.new(fn resolve, _reject -> resolve.(work(rest, fun)) end))

    defp work([:then | rest], fun),
      do: await(Promise.then(Promise.resolve(1), fn _value -> work(rest, fun) end))

    defp work([:stream | rest], fun) do
      pull = fn controller ->
        ReadableStreamDefaultController.enqueue(controller, {:value, work(rest, fun)})
        ReadableStreamDefaultController.close(controller)
      end

      [{:value, value}] = Enum.to_list(ReadableStream.new(%{pull: pull}))
      value
    end

    defp work([:timer | rest], fun) do
      executor = fn resolve, _reject ->
        _timer = Web.set_timeout(fn -> resolve.(work(rest, fun)) end, 0)
        :ok
      end

      await(Promise.new(executor))
    end

    # The list `$callers` of a `Task`: thus Mox finds the test of a request.
    test "the handler has the list of the callers and the metadata of the fetch" do
      test = self()
      :logger.update_process_metadata(%{worker_trace: "r1"})

      put_worker(fn _request, _event ->
        send(test, {:callers, Process.get(:"$callers"), Logger.metadata()[:worker_trace]})
        Response.new("data: a\n\n", headers: %{"content-type" => "text/event-stream"})
      end)

      # A `Task` does not get the metadata of its caller.
      for {run, id} <- [
            {fn -> await(Web.fetch(@url)) end, "r1"},
            {fn -> Task.await(Task.async(fn -> await(Web.fetch(@url)) end)) end, nil},
            {fn -> await(Promise.new(fn resolve, _ -> resolve.(Web.fetch(@url)) end)) end, "r1"}
          ] do
        run.()
        assert_receive {:callers, callers, ^id}
        assert test in callers
        assert callers == Enum.uniq(callers)
      end

      source = EventSource.new(@url)
      assert_receive {:callers, callers, _metadata}, 5_000
      EventSource.close(source)
      assert test in callers
    after
      :logger.unset_process_metadata()
    end

    # A service worker has its own agent.
    test "the handler has no value of a variable of the client" do
      user = AsyncContext.Variable.new(default_value: "a guest")
      put_worker(fn _request, _event -> Response.new(AsyncContext.Variable.get(user)) end)

      AsyncContext.Variable.run(user, "Ann", fn ->
        assert text(await(Web.fetch(@url))) == "a guest"
        assert AsyncContext.Variable.get(user) == "Ann"
      end)
    end
  end

  # A service worker also gets the requests from outside. The plug `Web` with
  # no handler gives them to it.
  describe "the plug with no handler" do
    defp call(options, method \\ :get, url \\ "/items", body \\ nil),
      do: Web.call(Plug.Test.conn(method, url, body), Web.init(options))

    test "the handler of the setting gets the requests of the plug and of fetch",
         %{tracked: tracked} do
      put_worker(fn request, event ->
        from = if event.client_id, do: "inside", else: "outside"
        Response.new("#{from} #{URL.pathname(URL.new(Request.url(request)))}", status: 201)
      end)

      conn = call([])
      assert {conn.status, conn.resp_body, conn.halted} == {201, "outside /items", true}
      assert text(await(Web.fetch(@url))) == "inside /items"
      Processes.assert_stopped(tracked)
    end

    test "a server of Plug needs only the name Web" do
      put_worker(fn _request, event -> Response.json([event.client_id == nil, event.alpn]) end)
      {:ok, server} = BanditServer.start_link(plug: Web, port: 0, startup_log: false)
      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      # A `Web.fetch/2` of the test would go to the handler with no network.
      {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nhost: a.test\r\nconnection: close\r\n\r\n")
      assert read_all(socket) =~ "[true,null]"
    end

    defp read_all(socket, text \\ "") do
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, bytes} -> read_all(socket, text <> bytes)
        {:error, :closed} -> text
      end
    end

    # The next plug, and never the network: the server is not a proxy.
    test "nil gives the conn to the next plug", %{tracked: tracked, base: base} do
      put_worker(fn _request, _event -> nil end)
      conn = call([], :get, base <> "/plain")
      assert {conn.state, conn.halted} == {:unset, false}
      Processes.assert_stopped(tracked)
    end

    test "a fetch of the handler goes to the network", %{base: base, tracked: tracked} do
      test = self()

      put_worker(fn
        _request, %{client_id: nil} = event ->
          late = Promise.then(Web.fetch(base <> "/after"), &send(test, {:after, text(&1)}))
          ExtendableEvent.wait_until(event, late)
          works = [:task, :promise, :stream]
          Response.new(work(works, fn -> text(await(Web.fetch(base <> "/plain"))) end))

        _request, _event ->
          Response.new("the handler again")
      end)

      assert call([]).resp_body == "network GET /plain "
      assert_receive {:after, "network GET /after "}, 5_000
      Processes.assert_stopped(tracked)
    end

    # A handler in the options is not the service worker: its requests go to
    # the setting.
    test "a fetch of a handler in the options goes to the setting" do
      test = self()

      put_worker(fn _request, event -> Response.new("worker #{event.client_id == test}") end)

      conn = call(fn _request, _event -> Response.new(text(await(Web.fetch(@url)))) end)
      assert conn.resp_body == "worker true"
    end

    test "the handler of the setting has the variables of the plug" do
      user = AsyncContext.Variable.new()
      put_worker(fn _request, _event -> Response.new(AsyncContext.Variable.get(user)) end)
      conn = AsyncContext.Variable.run(user, "Ann", fn -> call([]) end)
      assert conn.resp_body == "Ann"
    end

    test "the option :max_body_size is for the handler of the setting" do
      put_worker(fn request, _event ->
        case outcome(Request.text(request)) do
          {:ok, text} -> Response.new(text)
          {:error, %TypeError{}} -> Response.new("Content Too Large", status: 413)
        end
      end)

      assert call([max_body_size: 3], :post, "/", "abc").resp_body == "abc"
      assert call([max_body_size: 3], :post, "/", "abcd").status == 413
    end

    test "no handler in the options and in the setting is an error" do
      Application.delete_env(:web, :service_worker)
      options = Web.init([])

      for method <- [:get, :trace] do
        assert_raise ArgumentError, ~r/no handler.*plug Web, MyApp.*:service_worker/, fn ->
          call(options, method)
        end
      end
    end
  end

  describe "the stop of the fetch" do
    defp waits(test) do
      fn request, event ->
        AbortSignal.add_event_listener(request.signal, "abort", fn ->
          send(test, {:aborted, AbortSignal.reason(request.signal), Process.get(:"$callers")})
        end)

        {release, resolve, _reject} = Promise.with_resolvers()

        ExtendableEvent.wait_until(
          event,
          Promise.then(release, fn value -> send(test, {:work, value}) end)
        )

        send(test, {:handler, self(), resolve})
        await(Promise.new(fn _resolve, _reject -> :ok end))
      end
    end

    test "an abort gives its reason to the signal of the handler", %{tracked: tracked} do
      test = self()
      put_worker(waits(test))
      controller = AbortController.new()
      promise = Web.fetch(@url, signal: controller.signal)
      assert_receive {:handler, handler, resolve}, 5_000
      AbortController.abort(controller, :enough)
      assert outcome(promise) == {:error, :enough}
      assert_receive {:aborted, :enough, callers}, 5_000
      assert test in callers

      # The work of the event continues.
      resolve.(:value)
      assert_receive {:work, :value}, 5_000
      Process.exit(handler, :kill)
      Processes.assert_stopped(tracked)
    end

    test "the stop of the owner aborts the signal of the handler", %{tracked: tracked} do
      put_worker(waits(self()))

      owner =
        spawn(fn ->
          Web.fetch(@url)
          Process.sleep(:infinity)
        end)

      assert_receive {:handler, handler, _resolve}, 5_000
      Process.exit(owner, :kill)
      assert_receive {:aborted, %DOMException{name: "AbortError"}, _callers}, 5_000
      Process.exit(handler, :kill)
      Processes.assert_stopped(tracked)
    end

    test "a cancel of the body cancels the stream of the handler", %{tracked: tracked} do
      test = self()

      put_worker(fn request, _event ->
        AbortSignal.onabort(request.signal, fn -> send(test, :aborted) end)

        Response.new(
          ReadableStream.new(%{
            pull: &ReadableStreamDefaultController.enqueue(&1, String.duplicate("a", 1_000)),
            cancel: fn _reason -> send(test, :canceled) end
          })
        )
      end)

      reader = reader(await(Web.fetch(@url)))
      assert is_binary(read(reader))
      await(ReadableStreamDefaultReader.cancel(reader, :enough))
      assert_receive :canceled, 5_000
      assert_receive :aborted, 5_000
      Processes.assert_stopped(tracked)
    end

    test "the work of wait_until/2 continues after the response", %{tracked: tracked} do
      test = self()

      put_worker(fn request, event ->
        {release, resolve, _reject} = Promise.with_resolvers()

        work =
          Promise.then(release, fn _ ->
            send(test, {:work, AbortSignal.aborted?(request.signal)})
          end)

        ExtendableEvent.wait_until(event, work)
        send(test, {:resolve, resolve})
        Response.new("a")
      end)

      assert text(await(Web.fetch(@url))) == "a"
      assert_received {:resolve, resolve}
      refute_received {:work, _aborted?}
      resolve.(1)
      assert_receive {:work, false}, 5_000
      Processes.assert_stopped(tracked)
    end
  end

  describe "the stream body of the handler" do
    test "a chunk with no bytes gives no chunk to the reader", %{tracked: tracked} do
      chunks = :counters.new(1, [])

      put_worker(fn _request, _event ->
        pull = fn controller ->
          :counters.add(chunks, 1, 1)

          case :counters.get(chunks, 1) do
            count when count < 3 -> ReadableStreamDefaultController.enqueue(controller, "")
            3 -> ReadableStreamDefaultController.enqueue(controller, "b")
            _last -> ReadableStreamDefaultController.close(controller)
          end
        end

        Response.new(ReadableStream.new(%{pull: pull}, %{high_water_mark: 0}))
      end)

      reader = reader(await(Web.fetch(@url)))
      assert read(reader) == "b"
      assert read(reader) == :done
      Processes.assert_stopped(tracked)
    end

    test "a stream that stops errors the body", %{tracked: tracked} do
      test = self()

      put_worker(fn _request, _event ->
        pull = fn _controller ->
          send(test, :pull)
          Promise.new(fn _resolve, _reject -> :ok end)
        end

        stream = ReadableStream.new(%{pull: pull}, %{high_water_mark: 0})
        send(test, {:stream, stream})
        Response.new(stream)
      end)

      response = await(Web.fetch(@url))
      assert_receive {:stream, stream}, 5_000
      assert_receive :pull, 5_000
      Process.exit(stream.controller_pid, :kill)
      assert %TypeError{cause: {:service_worker, cause}} = catch_exit(text(response))
      assert %TypeError{message: "The body of the response stopped: :killed"} = cause
      Processes.assert_stopped(tracked)
    end
  end

  describe "the backpressure" do
    # The process of the request reads the next chunk of the handler only while
    # it has fewer than 64 KiB that no reader took.
    test "the handler waits for a reader that does not read", %{tracked: tracked} do
      count = :counters.new(1, [])
      size = 10_000

      put_worker(fn _request, _event ->
        Response.new(
          ReadableStream.new(
            %{
              pull: fn controller ->
                :counters.add(count, 1, 1)

                if :counters.get(count, 1) <= 100,
                  do:
                    ReadableStreamDefaultController.enqueue(controller, :binary.copy("a", size)),
                  else: ReadableStreamDefaultController.close(controller)
              end
            },
            %{high_water_mark: 0}
          )
        )
      end)

      response = await(Web.fetch(@url))

      # The process of the request takes 7 chunks, and does not read the next one:
      # the source does not run again.
      eventually(fn -> match?(%{inflight: 70_000, waiting?: true}, request_state(tracked)) end)
      assert :counters.get(count, 1) == 7

      assert byte_size(text(response)) == 100 * size
      Processes.assert_stopped(tracked)
    end

    # The process of the request keeps the body after the end of the exchange.
    test "a reader gets a body that ended before its read", %{tracked: tracked} do
      assert text(await(ended_fetch([]))) == "ab"
      Processes.assert_stopped(tracked)
    end

    test "an abort after the end of the exchange errors the body", %{tracked: tracked} do
      # The process of the body stays for its owner.
      fn ->
        controller = AbortController.new()
        response = await(ended_fetch(signal: controller.signal))
        AbortController.abort(controller, :enough)
        assert catch_exit(text(response)) == :enough
      end
      |> Task.async()
      |> Task.await()

      Processes.assert_stopped(tracked)
    end

    # A fetch with a body that ended after the settlement of the promise.
    defp ended_fetch(init) do
      test = self()

      put_worker(fn _request, _event ->
        send(test, {:handler, self()})

        pull = fn controller ->
          send(test, {:pull, self()})
          receive do: (:continue -> :ok)
          ReadableStreamDefaultController.enqueue(controller, "ab")
          ReadableStreamDefaultController.close(controller)
        end

        Response.new(ReadableStream.new(%{pull: pull}))
      end)

      promise = Web.fetch(@url, init)
      assert await(promise).status == 200
      assert_receive {:pull, worker}, 5_000
      assert_receive {:handler, handler}, 5_000
      monitor = Process.monitor(handler)
      send(worker, :continue)
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, 5_000
      promise
    end

    # The state of the process of the request.
    defp request_state(tracked) do
      Enum.find_value(Processes.list(tracked), fn pid ->
        case Process.info(pid, {:dictionary, {ServiceWorker, :state}}) do
          {_key, %{} = state} -> state
          _other_process -> nil
        end
      end)
    end
  end

  # The result of a fetch and of each action of the reader, from the outcome
  # of the handler.
  property "a fetch gives what the handler gives", %{base: base} do
    tracked = Processes.track()

    check all(
            chunks <- list_of(string(:alphanumeric, max_length: 20), max_length: 5),
            form <- member_of([:bytes, :list, :source, :promise]),
            method <- member_of(["GET", "HEAD", "POST"]),
            status <- member_of([200, 204, 301, 404, 500]),
            outcome <- frequency([{6, :response}, {1, nil}, {1, :raise}]),
            action <- one_of([:text, :none, {:reads, integer(0..6)}]),
            max_runs: 150
          ) do
      put_worker(fn _request, _event ->
        body = if status == 204, do: nil, else: worker_body(form, chunks)

        case outcome do
          :response when form == :promise -> Promise.resolve(Response.new(body, status: status))
          :response -> Response.new(body, status: status)
          nil -> nil
          :raise -> raise "no answer"
        end
      end)

      bytes = Enum.join(chunks)
      null? = method == "HEAD" or status == 204

      # A body that no process reads stays while the owner of the fetch is
      # alive, up to its time limit. Thus each fetch has its own owner.
      fn ->
        case {outcome, outcome(Web.fetch(base <> "/a", method: method))} do
          {:response, {:ok, response}} ->
            assert response.status == status
            assert is_nil(response.body) == null?
            assert act(action, response) in expected(action, if(null?, do: "", else: bytes))

          {nil, {:ok, response}} ->
            assert text(response) == if(method == "HEAD", do: "", else: "network #{method} /a ")

          {:raise, {:error, error}} ->
            assert {:service_worker, %RuntimeError{message: "no answer"}} = error.cause
        end
      end
      |> Task.async()
      |> Task.await()
    end

    Processes.assert_stopped(tracked)
  end

  defp worker_body(:bytes, chunks), do: Enum.join(chunks)
  defp worker_body(:source, chunks), do: ReadableStream.from(Stream.map(chunks, & &1))
  defp worker_body(_list_or_promise, chunks), do: ReadableStream.from(chunks)

  defp act(:text, response), do: text(response)
  defp act(:none, _response), do: :none
  defp act({:reads, _count}, %{body: nil}), do: {"", true}

  defp act({:reads, count}, response) do
    reader = reader(response)
    result = read_times(reader, count, "")
    await(ReadableStreamDefaultReader.cancel(reader))
    result
  end

  # The bytes, and `true` at the end of the body.
  defp read_times(_reader, 0, bytes), do: {bytes, false}

  defp read_times(reader, count, bytes) do
    case read(reader) do
      :done -> {bytes, true}
      chunk -> read_times(reader, count - 1, bytes <> chunk)
    end
  end

  defp expected(:text, bytes), do: [bytes]
  defp expected(:none, _bytes), do: [:none]

  # The library can join chunks: a count of reads gives the first bytes.
  defp expected({:reads, 0}, ""), do: [{"", false}, {"", true}]

  defp expected({:reads, _count}, bytes) do
    prefixes = for size <- 0..byte_size(bytes), do: {binary_part(bytes, 0, size), false}
    [{bytes, true} | prefixes]
  end

  test "the setting must be a module or a function" do
    for value <- [true, "Handler", fn _request -> nil end] do
      put_worker(value)

      assert_raise ArgumentError, ~r/:service_worker of :web must be a module/, fn ->
        Web.fetch(@url)
      end
    end
  end
end
