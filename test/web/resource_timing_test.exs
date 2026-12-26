defmodule Web.ResourceTimingTest do
  # The entries of Resource Timing: each fetch of the HTTP client adds one
  # to the timeline of the global object of the process that called
  # `Web.fetch/2`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]
  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.Internal.PerformanceTimeline
  alias Web.Internal.ResourceTiming
  alias Web.Internal.ResourceTimingBuffer
  alias Web.Performance
  alias Web.PerformanceObserver
  alias Web.PerformanceObserverEntryList
  alias Web.PerformanceResourceTiming
  alias Web.PerformanceServerTiming
  alias Web.Test.BanditServer

  doctest Web.PerformanceResourceTiming

  # The URL of the entries that `add_entries/1` gives.
  @test_url "http://test/"

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    def call(%{request_path: "/text"} = conn, _options) do
      conn |> put_resp_content_type("text/plain") |> send_resp(200, "hello")
    end

    def call(%{request_path: "/json"} = conn, _options) do
      conn
      |> put_resp_header("content-type", "application/json")
      |> put_resp_header("server-timing", ~s(db;dur=53.2;desc="Query", cache;desc=hit))
      |> send_resp(200, ~s({"a":1}))
    end

    def call(%{request_path: "/redirect"} = conn, _options) do
      conn |> put_resp_header("location", "/text") |> send_resp(302, "moved")
    end

    def call(%{request_path: "/redirect-twice"} = conn, _options) do
      conn |> put_resp_header("location", "/redirect") |> send_resp(301, "")
    end

    def call(%{request_path: "/redirect-error"} = conn, _options) do
      conn |> put_resp_header("location", "http://127.0.0.1:1/x") |> send_resp(302, "")
    end

    def call(%{request_path: "/gzip"} = conn, _options) do
      conn
      |> put_resp_header("content-encoding", "gzip")
      |> send_resp(200, :zlib.gzip(String.duplicate("a", 1000)))
    end

    def call(%{request_path: "/no-content"} = conn, _options), do: send_resp(conn, 204, "")

    def call(%{request_path: "/early-hints"} = conn, _options) do
      conn
      |> inform(103, [{"link", "</style.css>; rel=preload"}])
      |> send_resp(200, "hint")
    end

    # The server tells the test, and waits for `:go` before the head.
    def call(%{request_path: "/wait-head"} = conn, _options) do
      send(test_process(conn), {:waiting, self()})

      receive do
        :go -> send_resp(conn, 200, "late")
      end
    end

    # The server gives a part of the body, tells the test, and waits for
    # `:go` before the rest. A test can abort the fetch before `:go`: then
    # the client closed the connection, and the second chunk can fail.
    def call(%{request_path: "/wait-body"} = conn, _options) do
      test = test_process(conn)
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "first")
      send(test, {:waiting, self()})

      receive do
        :go ->
          case chunk(conn, "second") do
            {:ok, conn} -> conn
            {:error, :closed} -> conn
          end
      end
    end

    # The process of the test is in the query of the URL.
    defp test_process(conn) do
      conn.query_string
      |> URI.decode_query()
      |> Map.fetch!("test")
      |> Base.url_decode64!()
      |> :erlang.binary_to_term()
    end
  end

  # One server for all the tests.
  setup_all do
    server = start_supervised!({BanditServer, plug: Server, port: 0, startup_log: false})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{base: "http://localhost:#{port}", port: port}
  end

  # The query that tells the server the process of the test.
  defp test_query, do: "?test=" <> Base.url_encode64(:erlang.term_to_binary(self()))

  defp resources, do: Performance.get_entries_by_type("resource")

  # Fetches the URL and reads the body.
  defp fetch_text(url, init \\ []) do
    response = await(Web.fetch(url, init))
    await(Web.Response.text(response))
  end

  # The times of an entry are in the sequence of the processing model.
  defp assert_in_sequence(%PerformanceResourceTiming{} = entry) do
    times =
      [
        entry.start_time,
        entry.fetch_start,
        entry.domain_lookup_start,
        entry.domain_lookup_end,
        entry.connect_start,
        entry.connect_end,
        entry.request_start,
        entry.response_start,
        entry.final_response_headers_start,
        entry.response_end
      ]

    assert times == Enum.sort(times)
    assert entry.duration == entry.response_end - entry.start_time
    assert entry.start_time > 0.0
  end

  # The timeline server of the global object of the calling process, or
  # `nil`.
  defp server do
    case Process.get({PerformanceTimeline, :server}) do
      {{server, _table, _counter, _resources}, _role} -> server
      nil -> nil
    end
  end

  # The callback process of the global object of the calling process has
  # no task, and no task waits. Returns the state of the resource timing
  # buffer: the size, the size limit, the flag, the dropped entries count,
  # and the size of the secondary buffer.
  defp settle do
    secondary_size =
      case server() do
        nil -> 0
        server -> settle(server).resource.secondary_size
      end

    [{:state, _generation, free, base, limit, pending, dropped, _attached, _server}] =
      :ets.lookup(PerformanceTimeline.resources(true), :state)

    %{
      size: base - max(free, 0),
      limit: limit,
      pending: pending,
      dropped: dropped,
      secondary_size: secondary_size
    }
  end

  defp settle(server) do
    # The callback process starts with the first task.
    case :sys.get_state(server) do
      %{runner: nil} -> :ok
      %{runner: runner} -> :sys.get_state(runner)
    end

    case :sys.get_state(server) do
      %{task_running: false} = state -> state
      _running -> settle(server)
    end
  end

  # A process that plays the process of a request: it gives the entries to
  # the resource timing buffer of the calling process. Then the server of
  # the global object, if there is one, has the messages of the process.
  defp add_entries(names) do
    table = PerformanceTimeline.resources(true)
    server = server()

    Task.async(fn ->
      for name <- names, do: :ok = ResourceTimingBuffer.add(table, record(name))
      if server, do: :sys.get_state(server)
    end)
    |> Task.await()

    :ok
  end

  # The binaries in a term.
  defp binaries(term) when is_binary(term), do: [term]
  defp binaries(term) when is_tuple(term), do: term |> Tuple.to_list() |> binaries()
  defp binaries(term) when is_list(term), do: Enum.flat_map(term, &binaries/1)
  defp binaries(%{} = term), do: term |> Map.to_list() |> binaries()
  defp binaries(_term), do: []

  # The record of the entry of a network error for `http://test/<name>`.
  defp record(name), do: {:error, %{url: Web.URL.new(@test_url <> name), start_time: 0.0}, 0.0}

  # The names of the entries, with no `http://test/` for the entries of
  # `add_entries/1`.
  defp names(entries), do: Enum.map(entries, &String.replace_prefix(&1.name, @test_url, ""))

  # Runs `fun` while the callback process of the global object runs a task
  # of an observer: the tasks that `fun` queues run after it.
  defp hold_callback_process(fun) do
    test = self()

    observer =
      PerformanceObserver.new(fn _list ->
        send(test, {:held, self()})

        receive do
          :continue -> :ok
        end
      end)

    PerformanceObserver.observe(observer, type: "mark")
    Performance.mark("hold")
    assert_receive {:held, callback}, 5_000
    PerformanceObserver.disconnect(observer)
    fun.()
    send(callback, :continue)
  end

  # ---------------------------------------------------------------------------
  # The entry of a fetch
  # ---------------------------------------------------------------------------

  describe "the entry of a fetch" do
    test "has the attributes of the response", %{base: base} do
      url = base <> "/json"
      assert fetch_text(url) == ~s({"a":1})
      assert [entry] = resources()
      assert Performance.get_entries_by_name(url) == [entry]

      assert %PerformanceResourceTiming{
               name: ^url,
               entry_type: "resource",
               initiator_type: "fetch",
               delivery_type: "",
               next_hop_protocol: "http/1.1",
               worker_start: +0.0,
               redirect_start: +0.0,
               redirect_end: +0.0,
               secure_connection_start: +0.0,
               first_interim_response_start: +0.0,
               worker_router_evaluation_start: +0.0,
               worker_cache_lookup_start: +0.0,
               worker_matched_router_source: "",
               worker_final_router_source: "",
               transfer_size: 307,
               encoded_body_size: 7,
               decoded_body_size: 7,
               response_status: 200,
               render_blocking_status: "non-blocking",
               content_type: "application/json",
               content_encoding: ""
             } = entry

      assert entry.server_timing == [
               %PerformanceServerTiming{name: "db", duration: 53.2, description: "Query"},
               %PerformanceServerTiming{name: "cache", duration: 0.0, description: "hit"}
             ]

      assert entry.response_start == entry.final_response_headers_start
      assert entry.start_time == entry.fetch_start
      assert_in_sequence(entry)
    end

    test "has the times of the look-up and of the connect of a new connection" do
      # A server of this test only: its origin has no connection.
      server = start_supervised!({BanditServer, plug: Server, port: 0, startup_log: false})
      {:ok, {_address, port}} = ThousandIsland.listener_info(server)

      assert fetch_text("http://localhost:#{port}/text") == "hello"
      assert [entry] = resources()
      assert entry.domain_lookup_start >= entry.fetch_start
      assert entry.domain_lookup_end > entry.domain_lookup_start
      assert entry.connect_end > entry.connect_start
      assert entry.content_type == ""
      assert_in_sequence(entry)
    end

    test "has the times of the redirects, and the name of the first URL", %{base: base} do
      url = base <> "/redirect-twice"
      assert fetch_text(url) == "hello"
      assert [entry] = resources()
      assert entry.name == url
      assert entry.redirect_start == entry.start_time
      assert entry.redirect_end == entry.fetch_start
      assert entry.fetch_start > entry.start_time
      assert entry.response_status == 200
      assert entry.transfer_size == 305
      assert_in_sequence(entry)

      # The connection of the redirects started before the post-redirect
      # start time: each time of the connection is that time.
      assert {entry.domain_lookup_start, entry.domain_lookup_end, entry.connect_start,
              entry.connect_end} ==
               {entry.fetch_start, entry.fetch_start, entry.fetch_start, entry.fetch_start}
    end

    test "has the sizes and the coding of a compressed body", %{base: base} do
      assert fetch_text(base <> "/gzip") == String.duplicate("a", 1000)
      assert [entry] = resources()
      assert entry.content_encoding == "gzip"
      assert entry.decoded_body_size == 1000
      assert entry.encoded_body_size == byte_size(:zlib.gzip(String.duplicate("a", 1000)))
      assert entry.transfer_size == entry.encoded_body_size + 300
    end

    test "of a response with no body has the size 0", %{base: base} do
      response = await(Web.fetch(base <> "/no-content"))
      assert response.status == 204
      assert [entry] = resources()

      assert {entry.response_status, entry.encoded_body_size, entry.transfer_size} ==
               {204, 0, 300}

      response = await(Web.fetch(base <> "/text", method: "HEAD"))
      assert response.status == 200
      assert [_first, entry] = resources()
      assert {entry.response_status, entry.decoded_body_size} == {200, 0}
      assert_in_sequence(entry)
    end

    test "has the time of an informational response", %{base: base} do
      assert fetch_text(base <> "/early-hints") == "hint"
      assert [entry] = resources()
      assert entry.first_interim_response_start > 0.0
      assert entry.response_start == entry.first_interim_response_start
      assert entry.final_response_headers_start >= entry.first_interim_response_start
      assert entry.request_start <= entry.first_interim_response_start
      assert_in_sequence(entry)
    end

    test "is in the entries before a read of the body returns its end", %{base: base} do
      response = await(Web.fetch(base <> "/wait-body" <> test_query()))
      assert_receive {:waiting, handler}, 5_000
      assert resources() == []

      send(handler, :go)
      assert await(Web.Response.text(response)) == "firstsecond"
      assert [%PerformanceResourceTiming{encoded_body_size: 11}] = resources()
    end

    test "of a network error has only the start and the end" do
      url = "http://127.0.0.1:1/refused"
      assert {:error, _reason} = catch_await(Web.fetch(url))
      assert [entry] = resources()

      assert entry == %PerformanceResourceTiming{
               name: url,
               start_time: entry.start_time,
               duration: entry.duration,
               fetch_start: entry.start_time,
               response_end: entry.start_time + entry.duration
             }

      assert entry.transfer_size == 0
      assert entry.duration > 0.0
    end

    test "of a redirect to a network error has the first URL", %{base: base} do
      url = base <> "/redirect-error"
      assert {:error, _reason} = catch_await(Web.fetch(url))

      assert [
               %PerformanceResourceTiming{
                 name: ^url,
                 response_status: 0,
                 redirect_start: +0.0,
                 redirect_end: +0.0,
                 transfer_size: 0
               } = entry
             ] = resources()

      assert entry.fetch_start == entry.start_time
    end

    test "of an abort before the head is the entry of a network error", %{base: base} do
      controller = Web.AbortController.new()
      promise = Web.fetch(base <> "/wait-head" <> test_query(), signal: controller.signal)
      assert_receive {:waiting, handler}, 5_000

      :ok = Web.AbortController.abort(controller)
      assert {:error, _reason} = catch_await(promise)
      send(handler, :go)

      assert [entry] = resources()

      assert {entry.response_status, entry.transfer_size, entry.fetch_start} ==
               {0, 0, entry.start_time}
    end

    test "of an abort in the body does not come", %{base: base} do
      controller = Web.AbortController.new()
      response = await(Web.fetch(base <> "/wait-body" <> test_query(), signal: controller.signal))
      assert_receive {:waiting, handler}, 5_000

      # The process of the request does the abort before the read gets the
      # error.
      :ok = Web.AbortController.abort(controller)

      assert {:error, %Web.DOMException{name: "AbortError"}} =
               catch_await(Web.Response.text(response))

      send(handler, :go)
      assert resources() == []
    end

    test "does not come for a URL that is not HTTP(S)" do
      assert fetch_text("data:,hello") == "hello"
      blob = Web.Blob.new(["data"])
      url = Web.URL.create_object_url(blob)
      assert fetch_text(url) == "data"
      Web.URL.revoke_object_url(url)
      assert resources() == []

      assert ResourceTiming.start(Web.Request.new("data:,x")) == nil
      assert ResourceTiming.put(nil) == :ok
      assert ResourceTiming.worker_start(1.0) == :ok
    end

    test "goes to the global object of the process that called fetch", %{base: base} do
      url = base <> "/text"

      entries =
        Task.async(fn ->
          assert fetch_text(url) == "hello"
          names(resources())
        end)
        |> Task.await()

      assert entries == [url]
      assert resources() == []
    end

    test "goes away with its global object", %{base: base} do
      task =
        Task.async(fn ->
          assert fetch_text(base <> "/text") == "hello"
          {PerformanceTimeline.resources(false), length(resources())}
        end)

      ref = Process.monitor(task.pid)
      {table, entries} = Task.await(task)
      assert entries == 1
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000

      # The table went away with its owner: the end of a body after the
      # stop gives no entry, and no error.
      assert :ets.info(table) == :undefined
      assert ResourceTimingBuffer.add(table, record("late")) == :ok
      assert ResourceTimingBuffer.entries(table) == []
    end

    test "starts no process for the timeline of the global object", %{base: base} do
      assert fetch_text(base <> "/text") == "hello"
      assert fetch_text(base <> "/text") == "hello"
      assert length(resources()) == 2
      assert server() == nil
      assert {:dictionary, dictionary} = Process.info(self(), :dictionary)
      refute Enum.any?(dictionary, &match?({{PerformanceTimeline, _key}, _value}, &1))
    end

    test "starts no callback process for a global object with no observer", %{base: base} do
      assert fetch_text(base <> "/text") == "hello"
      {server, _table, _counter, _resources} = PerformanceTimeline.share()
      assert %{runner: nil} = :sys.get_state(server)

      _observer = PerformanceObserver.new(fn _list, _observer -> :ok end)
      assert %{runner: runner} = :sys.get_state(server)
      assert is_pid(runner)
    end

    test "of a fetch in the callback of an observer goes to the global object of the observer",
         %{base: base} do
      test = self()
      url = base <> "/text"

      observer =
        PerformanceObserver.new(fn _list, _observer ->
          send(test, {:fetched, self(), fetch_text(url)})
        end)

      PerformanceObserver.observe(observer, type: "mark")
      Performance.mark("go")

      assert_receive {:fetched, callback, "hello"}, 5_000
      assert callback != self()
      assert names(resources()) == [url]
      PerformanceObserver.disconnect(observer)
    end

    test "gives no message to the process that called fetch", %{base: base} do
      messages =
        Task.async(fn ->
          assert fetch_text(base <> "/text") == "hello"
          assert fetch_text(base <> "/redirect") == "hello"
          assert {:error, _reason} = catch_await(Web.fetch("http://127.0.0.1:1/"))
          {:messages, messages} = Process.info(self(), :messages)
          messages
        end)
        |> Task.await()

      assert messages == []
    end

    test "is a JSON object with the attributes", %{base: base} do
      assert fetch_text(base <> "/json") == ~s({"a":1})
      assert [entry] = resources()
      json = PerformanceResourceTiming.to_json(entry)

      assert json["name"] == entry.name
      assert json["entryType"] == "resource"
      assert json["startTime"] == entry.start_time
      assert json["duration"] == entry.duration
      assert json["initiatorType"] == "fetch"
      assert json["nextHopProtocol"] == "http/1.1"
      assert json["responseStart"] == entry.response_start
      assert json["finalResponseHeadersStart"] == entry.final_response_headers_start
      assert json["transferSize"] == 307
      assert json["contentType"] == "application/json"
      assert json["renderBlockingStatus"] == "non-blocking"

      assert json["serverTiming"] == [
               %{"name" => "db", "duration" => 53.2, "description" => "Query"},
               %{"name" => "cache", "duration" => 0.0, "description" => "hit"}
             ]

      assert map_size(json) == 33
    end
  end

  # The process of the request: the first process that the test process
  # started from a function.
  # The result of a promise: `{:ok, value}`, or `{:error, reason}` for a
  # rejection.
  defp catch_await(promise) do
    {:ok, await(promise)}
  catch
    :exit, reason -> {:error, reason}
  end

  # ---------------------------------------------------------------------------
  # Observers
  # ---------------------------------------------------------------------------

  describe "an observer" do
    test "gets the entries of type resource, and the buffered entries", %{base: base} do
      test = self()
      assert fetch_text(base <> "/text") == "hello"

      observer =
        PerformanceObserver.new(fn list, _observer, options ->
          send(test, {:entries, names(PerformanceObserverEntryList.get_entries(list)), options})
        end)

      PerformanceObserver.observe(observer, type: "resource", buffered: true)
      assert_receive {:entries, [first], %{dropped_entries_count: 0}}, 5_000
      assert first == base <> "/text"

      assert fetch_text(base <> "/json") == ~s({"a":1})
      assert_receive {:entries, [second], options}, 5_000
      assert second == base <> "/json"
      assert options == %{}
      PerformanceObserver.disconnect(observer)
    end

    test "gets each entry, also an entry that does not go to the buffer" do
      test = self()
      Performance.set_resource_timing_buffer_size(0)

      observer =
        PerformanceObserver.new(fn list ->
          send(test, {:entries, names(PerformanceObserverEntryList.get_entries(list))})
        end)

      PerformanceObserver.observe(observer, type: "resource")
      hold_callback_process(fn -> :ok = add_entries(["a", "b"]) end)
      assert_receive {:entries, ["a", "b"]}, 5_000
      settle()
      assert resources() == []
    end

    test "does not get an entry that came before the start of the server" do
      test = self()
      :ok = add_entries(["early"])

      first =
        PerformanceObserver.new(fn list ->
          send(test, {:first, names(PerformanceObserverEntryList.get_entries(list))})
        end)

      PerformanceObserver.observe(first, type: "resource")

      second =
        PerformanceObserver.new(fn list ->
          send(test, {:second, names(PerformanceObserverEntryList.get_entries(list))})
        end)

      # The buffered observer gets the entry from the buffer. The other
      # observer was registered after the entry came: it does not get it.
      PerformanceObserver.observe(second, type: "resource", buffered: true)
      assert_receive {:second, ["early"]}, 5_000
      settle()
      refute_received {:first, _names}
      refute_received {:second, _names}
    end

    test "gets the dropped entries count of the resource timing buffer" do
      test = self()
      Performance.set_resource_timing_buffer_size(1)
      :ok = add_entries(["a", "b", "c"])
      settle()
      assert names(resources()) == ["a"]

      observer =
        PerformanceObserver.new(fn list, _observer, options ->
          send(test, {:entries, names(PerformanceObserverEntryList.get_entries(list)), options})
        end)

      PerformanceObserver.observe(observer, type: "resource", buffered: true)
      assert_receive {:entries, ["a"], %{dropped_entries_count: 2}}, 5_000

      # An observer of other types gets 0.
      other = PerformanceObserver.new(fn _list, _observer, options -> send(test, options) end)
      PerformanceObserver.observe(other, entry_types: ["mark"])
      Performance.mark("m")
      assert_receive %{dropped_entries_count: 0}, 5_000
    end
  end

  # ---------------------------------------------------------------------------
  # The resource timing buffer
  # ---------------------------------------------------------------------------

  describe "the resource timing buffer" do
    test "takes 250 entries" do
      names = for number <- 1..251, do: "e#{number}"
      :ok = add_entries(names)
      settle()
      assert names(resources()) == Enum.take(names, 250)
    end

    test "with no server, the process of the request drops an entry of a full buffer" do
      Performance.set_resource_timing_buffer_size(1)
      :ok = add_entries(["a", "b", "c"])
      assert server() == nil
      assert %{size: 1, pending: false, dropped: 2} = settle()
      assert names(resources()) == ["a"]
    end

    test "with no listener and no task, the server drops an entry of a full buffer at once" do
      Performance.set_resource_timing_buffer_size(1)
      {server, _table, _counter, _resources} = PerformanceTimeline.share()
      :ok = add_entries(["a", "b", "c"])
      state = :sys.get_state(server)

      assert state.runner == nil
      assert %{pending: false, secondary_size: 0} = state.resource
      assert %{size: 1, dropped: 2} = settle()
      assert names(resources()) == ["a"]
    end

    test "two processes of requests cannot take the same place" do
      check all(
              limit <- StreamData.integer(0..4),
              writers <- StreamData.integer(1..8),
              max_runs: 25
            ) do
        Task.async(fn ->
          Performance.set_resource_timing_buffer_size(limit)
          table = PerformanceTimeline.resources(false)
          test = self()

          # The processes start, then each adds its entry when the test
          # releases them.
          tasks =
            for writer <- 1..writers do
              Task.async(fn ->
                send(test, :ready)
                receive do: (:go -> :ok)
                ResourceTimingBuffer.add(table, record("w#{writer}"))
              end)
            end

          for _task <- tasks, do: assert_receive(:ready, 5_000)
          for task <- tasks, do: send(task.pid, :go)
          Task.await_many(tasks)

          kept = min(limit, writers)
          assert %{size: ^kept, dropped: dropped} = settle()
          assert length(resources()) == kept
          assert dropped == writers - kept
        end)
        |> Task.await()
      end
    end

    test "the size stays the count of the rows while a process changes the limit" do
      check all(
              changes <- StreamData.list_of(StreamData.integer(-1..3), length: 10),
              writers <- StreamData.integer(1..8),
              max_runs: 25
            ) do
        Task.async(fn ->
          table = PerformanceTimeline.resources(true)
          test = self()

          # -1 is a clear, and another number is a size limit.
          change = fn
            -1 -> ResourceTimingBuffer.clear(table)
            limit -> ResourceTimingBuffer.set_limit(table, limit)
          end

          tasks =
            [fn -> Enum.each(changes, change) end] ++
              for writer <- 1..writers,
                  do: fn -> ResourceTimingBuffer.add(table, record("w#{writer}")) end

          tasks =
            for fun <- tasks do
              Task.async(fn ->
                send(test, :ready)
                receive do: (:go -> :ok)
                fun.()
              end)
            end

          for _task <- tasks, do: assert_receive(:ready, 5_000)
          for task <- tasks, do: send(task.pid, :go)
          Task.await_many(tasks)

          [{:state, _generation, free, _base, limit, false, _dropped, 0, nil}] =
            :ets.lookup(table, :state)

          %{size: size} = settle()
          assert size == length(resources())
          assert max(free, 0) == max(limit - size, 0)
        end)
        |> Task.await()
      end
    end

    test "an entry that the server gets when the buffer has space again goes to the buffer" do
      {server, _table, _counter, table} = PerformanceTimeline.share()
      Performance.set_resource_timing_buffer_size(1)
      :ok = add_entries(["a"])

      # The process of the request finds no place. A clear comes before the
      # server gets the entry.
      assert {:full, 1} = ResourceTimingBuffer.reserve(table)
      :ok = Performance.clear_resource_timings()
      :ok = ResourceTimingBuffer.miss(table, 1, record("b"))
      _state = :sys.get_state(server)

      assert names(resources()) == ["b"]
      assert %{size: 1, pending: false, dropped: 0, secondary_size: 0} = settle()
    end

    test "an entry whose place came before a clear is not in the buffer" do
      table = PerformanceTimeline.resources(true)
      assert {:ok, generation, 0} = ResourceTimingBuffer.reserve(table)
      :ok = Performance.clear_resource_timings()
      :ok = ResourceTimingBuffer.write(table, generation, 0, record("before"))
      :ok = add_entries(["after"])
      assert names(resources()) == ["after"]
      assert %{size: 1} = settle()
    end

    test "each step on the table of a global object that stopped does nothing" do
      task = Task.async(fn -> PerformanceTimeline.resources(true) end)
      ref = Process.monitor(task.pid)
      table = Task.await(task)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000

      assert ResourceTimingBuffer.add(table, record("a")) == :ok
      assert ResourceTimingBuffer.entries(table) == []
      assert ResourceTimingBuffer.clear(table) == :ok
      assert ResourceTimingBuffer.set_limit(table, 1) == :ok
      assert ResourceTimingBuffer.attach(table, self()) == :ok
      assert ResourceTimingBuffer.received(table, 1) == :ok
      assert ResourceTimingBuffer.observe(table) == []
      assert ResourceTimingBuffer.add_server(table, record("a")) == true
      assert ResourceTimingBuffer.copy(table, [record("a")]) == 0
      assert ResourceTimingBuffer.can_add?(table) == false
      assert ResourceTimingBuffer.set_pending(table, true) == :ok
      assert ResourceTimingBuffer.drop(table) == :ok
      assert ResourceTimingBuffer.dropped(table) == 0
    end

    test "the end of a body does not wait for the server", %{base: base} do
      {server, _table, _counter, _resources} = PerformanceTimeline.share()
      :ok = :sys.suspend(server)

      try do
        assert fetch_text(base <> "/text") == "hello"
        assert names(resources()) == [base <> "/text"]
      after
        :sys.resume(server)
      end
    end

    test "an entry of a full buffer waits for the task that runs, which can make space" do
      test = self()
      Performance.set_resource_timing_buffer_size(1)
      :ok = add_entries(["a"])

      observer =
        PerformanceObserver.new(fn _list ->
          send(test, {:held, self()})

          receive do
            :continue -> Performance.clear_resource_timings()
          end
        end)

      PerformanceObserver.observe(observer, type: "mark")
      Performance.mark("hold")
      assert_receive {:held, callback}, 5_000

      # The buffer is full: the entry goes to the secondary buffer, and the
      # buffer full task runs after the task of the observer.
      :ok = add_entries(["b"])
      send(callback, :continue)
      settle()
      assert names(resources()) == ["b"]
    end

    test "clear_resource_timings removes the entries, and makes space" do
      assert Performance.clear_resource_timings() == :ok
      Performance.set_resource_timing_buffer_size(1)
      :ok = add_entries(["a"])
      Performance.mark("m")
      assert Performance.clear_resource_timings() == :ok
      assert resources() == []
      assert names(Performance.get_entries()) == ["m"]

      :ok = add_entries(["b"])
      assert names(resources()) == ["b"]
    end

    test "a smaller size limit removes no entry" do
      :ok = add_entries(["a", "b"])
      Performance.set_resource_timing_buffer_size(1)
      assert names(resources()) == ["a", "b"]
      :ok = add_entries(["c"])
      settle()
      assert names(resources()) == ["a", "b"]
    end

    test "set_resource_timing_buffer_size converts the size as an unsigned long" do
      for {size, limit} <- [{2.9, 2}, {-1, 4_294_967_295}, {4_294_967_297, 1}, {0, 0}] do
        Performance.set_resource_timing_buffer_size(size)
        assert {size, settle().limit} == {size, limit}
      end

      assert_raise Web.TypeError, fn ->
        Performance.set_resource_timing_buffer_size(dynamic("2"))
      end
    end

    test "fires the event resourcetimingbufferfull once, in the callback process" do
      test = self()
      Performance.set_resource_timing_buffer_size(2)

      Performance.add_event_listener("resourcetimingbufferfull", fn event ->
        send(test, {:full, self(), event, names(resources())})

        receive do
          :continue -> :ok
        end
      end)

      :ok = add_entries(["a", "b", "c"])
      assert_receive {:full, callback, event, ["a", "b"]}, 5_000

      # The event is pending: the entry goes to the secondary buffer, and
      # no other event comes.
      :ok = add_entries(["d"])
      send(callback, :continue)
      settle()

      assert callback != self()
      assert event.type == "resourcetimingbufferfull"
      assert event.target == %Performance{}
      assert event.is_trusted
      refute event.bubbles
      refute event.cancelable
      refute_received {:full, _callback, _event, _names}

      # No listener made space: the secondary buffer goes away.
      assert names(resources()) == ["a", "b"]
      assert %{pending: false, secondary_size: 0, dropped: 2} = settle()
    end

    test "gets the entries of the secondary buffer when a listener clears it" do
      Performance.set_resource_timing_buffer_size(2)

      Performance.add_event_listener("resourcetimingbufferfull", fn ->
        Performance.clear_resource_timings()
      end)

      :ok = add_entries(["a", "b", "c", "d"])
      settle()
      assert names(resources()) == ["c", "d"]
    end

    test "gets the entries of the secondary buffer when a listener increases the limit" do
      Performance.set_resource_timing_buffer_size(1)

      Performance.add_event_listener("resourcetimingbufferfull", fn ->
        Performance.set_resource_timing_buffer_size(10)
      end)

      :ok = add_entries(["a", "b", "c"])
      settle()
      assert names(resources()) == ["a", "b", "c"]
    end

    test "fires the event again while a listener makes space for only a part" do
      test = self()
      Performance.set_resource_timing_buffer_size(1)

      # Each event makes space for one entry.
      Performance.add_event_listener("resourcetimingbufferfull", fn ->
        send(test, :full)
        Performance.set_resource_timing_buffer_size(settle_limit() + 1)
      end)

      # The entries come before the task: else the secondary buffer can
      # get an entry after the listener ran, and the task drops it.
      hold_callback_process(fn -> :ok = add_entries(["a", "b", "c", "d"]) end)
      settle()
      assert names(resources()) == ["a", "b", "c", "d"]
      assert_received :full
      assert_received :full
      assert_received :full
      refute_received :full
    end

    test "an entry that comes while the event is pending goes to the secondary buffer" do
      test = self()
      Performance.set_resource_timing_buffer_size(2)

      Performance.add_event_listener("resourcetimingbufferfull", fn ->
        Performance.clear_resource_timings()
        send(test, {:listener, self()})

        receive do
          :continue -> :ok
        end
      end)

      :ok = add_entries(["a", "b", "c"])
      assert_receive {:listener, listener}, 5_000

      # The buffer has space, but the flag is up: the entry goes after the
      # entries of the secondary buffer.
      :ok = add_entries(["d"])
      assert names(resources()) == []
      send(listener, :continue)
      settle()
      assert names(resources()) == ["c", "d"]
    end

    test "the event handler runs, and nil removes it" do
      test = self()
      assert Performance.onresourcetimingbufferfull() == nil
      assert Performance.onresourcetimingbufferfull(nil) == :ok
      handler = fn event -> send(test, {:handler, event.type}) end
      assert Performance.onresourcetimingbufferfull(handler) == :ok
      assert Performance.onresourcetimingbufferfull() == handler

      Performance.set_resource_timing_buffer_size(0)
      :ok = add_entries(["a"])
      assert_receive {:handler, "resourcetimingbufferfull"}, 5_000
      settle()

      assert Performance.onresourcetimingbufferfull(nil) == :ok
      assert Performance.onresourcetimingbufferfull() == nil
      :ok = add_entries(["b"])
      settle()
      refute_received {:handler, _type}
    end
  end

  defp settle_limit, do: Performance.get_entries_by_type("resource") |> length()

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  describe "the events of Performance" do
    test "dispatch_event runs the listeners in the calling process" do
      test = self()
      listener = fn event -> send(test, {:event, self(), event.type, event.target}) end
      assert Performance.add_event_listener("custom", listener) == :ok
      assert Performance.dispatch_event(Web.Event.new("custom")) == true
      assert_received {:event, pid, "custom", %Performance{}}
      assert pid == self()

      assert Performance.remove_event_listener("custom", listener) == :ok
      assert Performance.dispatch_event(Web.Event.new("custom")) == true
      refute_received {:event, _pid, _type, _target}
    end

    test "dispatch_event returns false when a listener cancels the event" do
      Performance.add_event_listener("custom", &Web.Event.prevent_default/1)
      event = Web.Event.new("custom", cancelable: true)
      assert Performance.dispatch_event(event) == false
    end

    test "a global object with no server starts none" do
      result =
        Task.async(fn ->
          assert Performance.dispatch_event(Web.Event.new("custom")) == true
          assert Performance.remove_event_listener("custom", fn -> :ok end) == :ok
          assert Performance.onresourcetimingbufferfull() == nil
          assert Performance.onresourcetimingbufferfull(nil) == :ok
          assert Performance.clear_resource_timings() == :ok
          Process.get({PerformanceTimeline, :server})
        end)
        |> Task.await()

      assert result == nil
    end

    test "the functions of EventTarget accept the Performance object" do
      test = self()
      target = %Performance{}
      listener = fn -> send(test, :called) end
      assert Web.EventTarget.add_event_listener(target, "custom", listener) == target
      assert {^target, true} = Web.EventTarget.dispatch_event(target, Web.Event.new("custom"))
      assert_received :called
      assert Web.EventTarget.remove_event_listener(target, "custom", listener) == target
      assert {^target, true} = Web.EventTarget.dispatch_event(target, Web.Event.new("custom"))
      refute_received :called
    end
  end

  # ---------------------------------------------------------------------------
  # The steps
  # ---------------------------------------------------------------------------

  describe "the steps" do
    test "the filtered coding of the cases of WPT" do
      for {values, coding} <- [
            {nil, ""},
            {[""], ""},
            {["gzip"], "gzip"},
            {["gZip "], "gzip"},
            {["br"], "br"},
            {["deflate"], "deflate"},
            {["zstd"], "zstd"},
            {["x-gzip"], "x-gzip"},
            {["dcb"], "@unknown"},
            {["unrecognizedname"], "@unknown"},
            {["identity"], "@unknown"},
            {["gzip, deflate,Apple"], "multiple"},
            {["gzip, "], "multiple"},
            {["gzip", "br"], "multiple"}
          ] do
        assert {values, ResourceTiming.content_encoding(values || [])} == {values, coding}
      end
    end

    test "extract a MIME type gives the last valid type" do
      for {values, essence} <- [
            {[], nil},
            {["text/html"], "text/html"},
            {["text/html;charset=utf-8"], "text/html"},
            {["TEXT/HTML"], "text/html"},
            {["text/html", "*/*"], "text/html"},
            {["text/html, text/plain"], "text/plain"},
            {["text/html, bogus"], "text/html"},
            {["bogus"], nil},
            {["*/*"], nil}
          ] do
        headers = for value <- values, do: {"content-type", value}
        assert {values, ResourceTiming.extract_mime_type(headers)} == {values, essence}
      end
    end

    test "minimize a supported MIME type" do
      for {essence, minimized} <- [
            {"text/javascript", "text/javascript"},
            {"application/x-javascript", "text/javascript"},
            {"text/jscript", "text/javascript"},
            {"application/json", "application/json"},
            {"text/json", "application/json"},
            {"application/ld+json", "application/json"},
            {"image/svg+xml", "image/svg+xml"},
            {"application/xml", "application/xml"},
            {"text/xml", "application/xml"},
            {"application/atom+xml", "application/xml"},
            {"text/html", ""},
            {"text/plain", ""},
            {"image/png", ""},
            {"application/octet-stream", ""}
          ] do
        assert {essence, ResourceTiming.minimize(essence)} == {essence, minimized}
      end
    end

    test "get, decode, and split keeps the commas of a quoted string" do
      headers = [
        {"a", ~s(text/html;", x/x"; charset=utf-8, b)},
        {"b", "skip"},
        {"a", " \t\"\\\"x\\\"\" ,\"open"},
        {"c", "\xE9"}
      ]

      assert ResourceTiming.get_decode_split(headers, "a") ==
               [~s(text/html;", x/x"; charset=utf-8), "b", ~s("\\"x\\""), ~s("open)]

      assert ResourceTiming.get_decode_split(headers, "c") == ["é"]
      assert ResourceTiming.get_decode_split(headers, "d") == nil

      assert ResourceTiming.get_decode_split([{"a", "x\\"}, {"a", "\"\\"}], "a") == [
               "x\\",
               "\"\\"
             ]
    end

    property "get, decode, and split gives the values that a comma joins" do
      value = string(Enum.concat([?a..?z, [?\s, ?;, ?=]]), max_length: 10)

      check all(values <- list_of(value, min_length: 1)) do
        headers = [{"x", Enum.join(values, ",")}]
        expected = Enum.map(values, &String.trim(&1, " "))
        assert ResourceTiming.get_decode_split(headers, "x") == expected
      end
    end

    test "clamp and coarsen connection timing info" do
      connection = ResourceTiming.connection(1.0, 2.0, 3.0, 4.0, 3.0, "h2")
      assert ResourceTiming.clamp(connection, 1.0) == connection

      assert ResourceTiming.clamp(connection, 3.5) ==
               ResourceTiming.connection(3.5, 3.5, 3.5, 3.5, 3.5, "h2")

      plain = ResourceTiming.connection(1.0, 2.0, 3.0, 4.0, 0.0, "http/1.1")

      assert ResourceTiming.clamp(plain, 5.0) ==
               ResourceTiming.connection(5.0, 5.0, 5.0, 5.0, 0.0, "http/1.1")

      assert ResourceTiming.clamp(nil, 5.0) ==
               ResourceTiming.connection(0.0, 0.0, 0.0, 0.0, 0.0, "")
    end

    test "the ALPN protocol of each version of HTTP" do
      assert ResourceTiming.alpn(:http, :http1) == "http/1.1"
      assert ResourceTiming.alpn(:https, :http1) == "http/1.1"
      assert ResourceTiming.alpn(:https, :http2) == "h2"
      assert ResourceTiming.alpn(:http, :http2) == "h2c"
    end

    test "a timing info that is not in the process gives no entry" do
      assert ResourceTiming.redirect() == :ok
      assert ResourceTiming.report_error() == :ok
      assert resources() == []
    end

    test "the record keeps no part of a larger binary of the HTTP client" do
      # A value of more than 64 bytes can be a part of the larger binary.
      long = :binary.copy(" ", 70)
      values = ["application/json" <> long, "db;dur=1" <> long, "gzip" <> long]
      packet = IO.iodata_to_binary([:binary.copy("x", 10_000) | values])

      [content_type, server_timing, coding] =
        for {value, start} <- Enum.zip(values, [10_000, 10_086, 10_164]),
            do: binary_part(packet, start, byte_size(value))

      headers = [
        {"content-type", content_type},
        {"server-timing", server_timing},
        {"content-encoding", coding}
      ]

      assert :binary.referenced_byte_size(coding) == byte_size(packet)

      network = %{
        connection: nil,
        request_start: 1.0,
        first_interim_start: 0.0,
        final_response_start: 2.0,
        encoded_size: 4,
        decoded_size: 4,
        codings: ResourceTiming.values(headers, "content-encoding")
      }

      :ok = ResourceTiming.put(ResourceTiming.start(Web.Request.new("http://example.test/")))
      :ok = ResourceTiming.report(200, headers, network)

      assert [%PerformanceResourceTiming{content_type: "application/json"} = entry] = resources()
      assert entry.content_encoding == "gzip"
      assert [data] = ResourceTimingBuffer.entries(PerformanceTimeline.resources(false))

      for binary <- binaries(data),
          do: assert(:binary.referenced_byte_size(binary) == byte_size(binary))
    end

    test "responseStart is the first interim response start time, if it is not 0" do
      network = %{
        connection: nil,
        request_start: 1.0,
        first_interim_start: 2.0,
        final_response_start: 3.0,
        encoded_size: 0,
        decoded_size: 0,
        codings: []
      }

      info = ResourceTiming.start(Web.Request.new("http://example.test/"))

      for {first_interim, response_start} <- [{2.0, 2.0}, {0.0, 3.0}] do
        :ok = Performance.clear_resource_timings()
        :ok = ResourceTiming.put(info)
        :ok = ResourceTiming.report(200, [], %{network | first_interim_start: first_interim})

        assert [entry] = resources()
        assert entry.first_interim_response_start == first_interim
        assert entry.final_response_headers_start == 3.0
        assert entry.response_start == response_start
      end
    end
  end
end
