defmodule Web.EventSourceTest do
  # The tests of `Web.EventSource` with a test server: the test gives each
  # part of each response. See `Web.Test.EventStreamServer`.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.EventSource
  alias Web.Test.EventStreamServer, as: Server
  alias Web.Test.Signals

  doctest Web.EventSource

  @stream [{"content-type", "text/event-stream"}]
  @closing [{"connection", "close"} | @stream]

  setup do
    port = Server.start(self())
    %{port: port, url: "http://127.0.0.1:#{port}/stream"}
  end

  # Adds a listener for each type: it sends the event, and the ready state
  # in the listener, to the test process.
  defp listen(source, types \\ ["open", "message", "error"]) do
    test = self()

    Enum.reduce(types, source, fn type, source ->
      EventSource.add_event_listener(source, type, fn event ->
        send(test, {:event, event.type, event, EventSource.ready_state(event.target)})
      end)
    end)
  end

  # Makes an event source with listeners, and gives its first request.
  defp connect(url, init \\ []) do
    source = url |> EventSource.new(init) |> listen()
    assert_receive {:event_stream_request, conn, request}
    {source, conn, request}
  end

  # Makes an event source whose connection is open. The stream sets the
  # reconnection time to 0 ms: a test does not wait.
  defp open(url, init \\ []) do
    {source, conn, _request} = connect(url, init)
    :ok = Server.respond(conn, 200, @stream)
    :ok = Server.chunk(conn, "retry: 0\n")
    assert_receive {:event, "open", _event, 1}
    await_retry(source)
    {source, conn}
  end

  # The event source reads the field `retry` after the open event. A test
  # that stops the connection before that waits for the default time.
  defp await_retry(source) do
    case state(source) do
      %{reconnection_time: 0} -> :ok
      _other -> await_retry(source)
    end
  end

  # The state of the process: a call that it answers after its earlier
  # messages.
  defp state(source), do: :sys.get_state(source.address)

  # The rest of the time of the wait, in milliseconds.
  defp wait_of(source) do
    assert {:waiting, timer} = state(source).conn
    :erlang.read_timer(timer)
  end

  # Ends the wait with the message of the timer, and gives the connection
  # of the next request. A timer that came already is in the mailbox.
  defp end_wait(source) do
    assert {:waiting, timer} = state(source).conn
    if :erlang.cancel_timer(timer), do: send(source.address, {:timeout, timer, :reconnect})
    assert_receive {:event_stream_request, conn, _request}
    conn
  end

  # The process has the monitor when this returns: see `Web.Test.Signals`.
  defp monitor(source), do: Web.Test.Signals.monitor(source.address)

  defp stopped(ref) do
    assert_receive {:DOWN, ^ref, :process, _pid, reason}
    reason
  end

  # Closes the event source, and gives the exit reason of its process.
  defp close_and_wait(source) do
    ref = monitor(source)
    assert EventSource.close(source) == :ok
    stopped(ref)
  end

  # ---------------------------------------------------------------------------
  # The constructor and the attributes
  # ---------------------------------------------------------------------------

  describe "new/2" do
    test "the URL is the serialization of the parsed URL", %{port: port} do
      source = EventSource.new("HTTP://127.0.0.1:#{port}/a/../stream?x#top")
      assert EventSource.url(source) == "http://127.0.0.1:#{port}/stream?x#top"
      assert EventSource.ready_state(source) == EventSource.connecting()
      assert EventSource.close(source) == :ok
    end

    test "a Web.URL is a URL", %{url: url} do
      source = EventSource.new(Web.URL.new(url))
      assert EventSource.url(source) == url
      EventSource.close(source)
    end

    test "a URL that is not absolute throws SyntaxError" do
      for url <- ["/stream", "", "http://[", nil, :stream] do
        error = assert_raise Web.DOMException, fn -> EventSource.new(url) end
        assert error.name == "SyntaxError"
        assert error.message =~ "The URL is not valid"
      end
    end

    test "with_credentials is false by default", %{url: url} do
      source = EventSource.new(url)
      refute EventSource.with_credentials?(source)
      assert state(source).request.credentials == "same-origin"
      EventSource.close(source)
    end

    test "with_credentials comes from a keyword list or a map", %{url: url} do
      for init <- [[with_credentials: true], %{with_credentials: true}] do
        source = EventSource.new(url, init)
        assert EventSource.with_credentials?(source)
        assert state(source).request.credentials == "include"
        EventSource.close(source)
      end

      for init <- [[with_credentials: false], %{with_credentials: nil}, %{}, [other: 1]] do
        source = EventSource.new(url, init)
        refute EventSource.with_credentials?(source)
        EventSource.close(source)
      end
    end

    test "an option that is not a boolean throws TypeError", %{url: url} do
      assert_raise Web.TypeError, ~r/with_credentials must be a boolean/, fn ->
        EventSource.new(url, with_credentials: "yes")
      end

      assert_raise Web.TypeError, ~r/must be a keyword list or a map/, fn ->
        EventSource.new(url, dynamic(true))
      end
    end

    test "the constants" do
      assert {EventSource.connecting(), EventSource.open(), EventSource.closed()} == {0, 1, 2}
    end

    # A crash report or a log can have the inspect output of the handle.
    test "the inspect output has [REDACTED] in the place of the password", %{url: url} do
      url = String.replace(url, "http://", "http://user:s3cret@")
      source = EventSource.new(url)

      assert inspect(source) =~ ~s(url: "http://user:[REDACTED]@)
      refute inspect(source) =~ "s3cret"
      assert EventSource.url(source) == url
      EventSource.close(source)
    end

    test "the request has the method GET and the headers of the Standard", %{url: url} do
      {source, _conn, request} = connect(url)
      assert request.method == "GET"
      assert request.target == "/stream"
      assert request.headers["accept"] == "text/event-stream"
      assert request.headers["cache-control"] == "no-cache"
      refute Map.has_key?(request.headers, "last-event-id")
      assert state(source).request.mode == "cors"
      assert state(source).request.cache == "no-store"
      EventSource.close(source)
    end

    test "the constructor starts the connection at once", %{url: url} do
      source = EventSource.new(url)
      assert_receive {:event_stream_request, _conn, _request}
      EventSource.close(source)
    end
  end

  # ---------------------------------------------------------------------------
  # The events
  # ---------------------------------------------------------------------------

  describe "the events" do
    test "open is an Event, and the ready state is open", %{url: url} do
      {source, conn, _request} = connect(url)
      :ok = Server.respond(conn, 200, @stream)
      assert_receive {:event, "open", event, 1}
      assert %Web.Event{type: "open", is_trusted: true} = event
      assert event.target == source
      assert EventSource.ready_state(source) == EventSource.open()
      EventSource.close(source)
    end

    test "message is a MessageEvent with data, origin, and last_event_id", %{url: url, port: port} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "id: 7\ndata: a\ndata: b\n\n")
      assert_receive {:event, "message", event, 1}

      assert %Web.MessageEvent{
               type: "message",
               data: "a\nb",
               origin: origin,
               last_event_id: "7",
               is_trusted: true
             } = event

      assert origin == "http://127.0.0.1:#{port}"
      assert event.target == source
      EventSource.close(source)
    end

    test "an event with a type fires with that type", %{url: url} do
      {source, conn} = open(url)
      source = listen(source, ["price"])
      :ok = Server.chunk(conn, "event: price\ndata: 10\n\ndata: 11\n\n")
      assert_receive {:event, "price", %Web.MessageEvent{data: "10"}, 1}
      assert_receive {:event, "message", %Web.MessageEvent{data: "11"}, 1}
      EventSource.close(source)
    end

    test "the events of a chunk in many parts come in sequence", %{url: url} do
      {source, conn} = open(url)

      for part <- ["da", "ta: 1\r", "\n\r", "\ndata: 2\n", "\n"] do
        :ok = Server.chunk(conn, part)
      end

      assert_receive {:event, "message", %{data: "1"}, 1}
      assert_receive {:event, "message", %{data: "2"}, 1}
      EventSource.close(source)
    end

    test "the origin is the origin of the URL after the redirects", %{url: url} do
      second = Server.start(self())
      {source, conn, _request} = connect(url)
      :ok = Server.reply(conn, 302, [{"location", "http://127.0.0.1:#{second}/final"}])
      assert_receive {:event_stream_request, conn, %{target: "/final"}}
      :ok = Server.respond(conn, 200, @stream)
      :ok = Server.chunk(conn, "data: x\n\n")
      assert_receive {:event, "message", %{origin: origin}, 1}
      assert origin == "http://127.0.0.1:#{second}"
      EventSource.close(source)
    end

    test "the event handlers", %{url: url} do
      test = self()
      source = EventSource.new(url)

      for {get, set} <- [
            {&EventSource.onopen/1, &EventSource.onopen/2},
            {&EventSource.onmessage/1, &EventSource.onmessage/2},
            {&EventSource.onerror/1, &EventSource.onerror/2}
          ] do
        assert get.(source) == nil
        callback = fn event -> send(test, {:handler, event.type}) end
        assert set.(source, callback) == source
        assert get.(source) == callback
      end

      assert_receive {:event_stream_request, conn, _request}
      :ok = Server.respond(conn, 200, @stream)
      assert_receive {:handler, "open"}
      :ok = Server.chunk(conn, "retry: 0\ndata: x\n\n")
      assert_receive {:handler, "message"}
      :ok = Server.finish(conn)
      assert_receive {:handler, "error"}

      EventSource.onmessage(source, nil)
      assert EventSource.onmessage(source) == nil
      EventSource.close(source)
    end

    test "a handler that is not a function throws TypeError", %{url: url} do
      source = EventSource.new(url)

      assert_raise Web.TypeError, ~r/must be a function/, fn ->
        EventSource.onmessage(source, dynamic(:not_a_function))
      end

      EventSource.close(source)
    end

    test "remove_event_listener removes a listener", %{url: url} do
      test = self()
      listener = fn event -> send(test, {:removed, event.data}) end
      {source, conn} = open(url)
      EventSource.add_event_listener(source, "message", listener)
      :ok = Server.chunk(conn, "data: 1\n\n")
      assert_receive {:removed, "1"}

      assert EventSource.remove_event_listener(source, "message", listener) == source
      :ok = Server.chunk(conn, "data: 2\n\n")
      assert_receive {:event, "message", %{data: "2"}, 1}
      refute_received {:removed, "2"}
      EventSource.close(source)
    end

    test "the abort of the signal of a listener removes it", %{url: url} do
      test = self()
      controller = Web.AbortController.new()
      {source, conn} = open(url)

      EventSource.add_event_listener(source, "message", &send(test, {:signal, &1.data}),
        signal: controller.signal
      )

      :ok = Server.chunk(conn, "data: 1\n\n")
      assert_receive {:signal, "1"}
      :ok = Web.AbortController.abort(controller)
      :ok = Server.chunk(conn, "data: 2\n\n")
      assert_receive {:event, "message", %{data: "2"}, 1}
      refute_received {:signal, "2"}
      EventSource.close(source)
    end

    test "dispatch_event runs the listeners in the calling process", %{url: url} do
      test = self()
      source = EventSource.new(url)

      EventSource.add_event_listener(source, "custom", fn event ->
        send(test, {:custom, self(), event.is_trusted})
      end)

      event = Web.CustomEvent.new("custom", detail: 1)
      assert {^source, true} = EventSource.dispatch_event(source, event)
      assert_received {:custom, pid, false}
      assert pid == self()
      EventSource.close(source)
    end

    test "a listener runs in the process of the event source, and can use it", %{url: url} do
      test = self()
      source = EventSource.new(url)

      EventSource.onopen(source, fn event ->
        source = event.target
        send(test, {:listener_process, self()})

        # A listener that this listener adds gets the next event.
        EventSource.onmessage(source, fn event -> send(test, {:added, event.data}) end)
        send(test, {:handler, EventSource.onmessage(source) != nil})
      end)

      assert_receive {:event_stream_request, conn, _request}
      :ok = Server.respond(conn, 200, @stream)
      assert_receive {:listener_process, pid}
      assert pid == source.address
      assert_receive {:handler, true}
      :ok = Server.chunk(conn, "data: next\n\n")
      assert_receive {:added, "next"}
      EventSource.close(source)
    end

    test "a listener that raises goes to the log, and the event source continues", %{url: url} do
      {source, conn} = open(url)

      test = self()

      EventSource.onmessage(source, fn event ->
        if event.data == "bad", do: raise("the listener failed")
      end)

      EventSource.add_event_listener(source, "message", fn event ->
        send(test, {:after, event.data})
      end)

      log =
        capture_log(fn ->
          :ok = Server.chunk(conn, "data: bad\n\n")
          assert_receive {:after, "bad"}
        end)

      assert log =~ ~s(A listener of the event "message" failed.)
      assert log =~ "the listener failed"

      :ok = Server.chunk(conn, "data: good\n\n")
      assert_receive {:event, "message", %{data: "good"}, 1}
      EventSource.close(source)
    end

    test "a body larger than 64 KiB comes in full: the event source gives the bytes back",
         %{url: url} do
      {source, conn} = open(url)
      line = "data: " <> String.duplicate("x", 1000) <> "\n\n"

      for _index <- 1..200 do
        :ok = Server.chunk(conn, line)
      end

      for _index <- 1..200 do
        assert_receive {:event, "message", %{data: data}, 1}
        assert byte_size(data) == 1000
      end

      EventSource.close(source)
    end
  end

  # ---------------------------------------------------------------------------
  # Fail the connection
  # ---------------------------------------------------------------------------

  describe "fail the connection" do
    test "a status that is not 200 fails the connection", %{url: url} do
      for status <- [204, 404, 500] do
        {source, conn, _request} = connect(url)
        :ok = Server.reply(conn, status, @stream)
        assert_receive {:event, "error", %Web.Event{type: "error", is_trusted: true}, 2}
        assert EventSource.ready_state(source) == EventSource.closed()
        assert state(source).conn == :none
        refute_received {:event_stream_request, _conn, _request}
        EventSource.close(source)
      end
    end

    test "a MIME type that is not text/event-stream fails the connection", %{url: url} do
      for headers <- [
            [{"content-type", "text/plain"}],
            [],
            [{"content-type", "text/event-streams"}]
          ] do
        {source, conn, _request} = connect(url)
        :ok = Server.respond(conn, 200, headers)
        assert_receive {:event, "error", _event, 2}
        refute_received {:event, "open", _event, _state}
        EventSource.close(source)
      end
    end

    test "the parameters of the MIME type have no effect", %{url: url} do
      for type <- [
            "text/event-stream; charset=utf-8",
            "TEXT/Event-Stream;",
            "text/event-stream;x=y"
          ] do
        {source, conn, _request} = connect(url)
        :ok = Server.respond(conn, 200, [{"content-type", type}])
        assert_receive {:event, "open", _event, 1}
        EventSource.close(source)
      end
    end

    test "a URL that is not HTTP(S) fails the connection at once" do
      for url <- ["ftp://example.com/", "mailto:someone@example.com", "about:blank"] do
        source = EventSource.new(url)
        assert state(source).conn == :none
        assert EventSource.ready_state(source) == EventSource.closed()
        EventSource.close(source)
      end
    end

    test "a bad port fails the connection at once" do
      source = EventSource.new("http://127.0.0.1:25/")

      # The process of the fetch rejects. The event source gets the outcome
      # before the test.
      with %{conn: {:fetching, pid, _ref}} <- state(source) do
        assert {:rejected, %Web.TypeError{cause: :bad_port}} =
                 Web.Promise.wait(%Web.Promise{pid: pid})
      end

      assert state(source).conn == :none
      assert EventSource.ready_state(source) == EventSource.closed()
      EventSource.close(source)
    end

    test "a URL with credentials fails the connection at once", %{port: port} do
      source = EventSource.new("http://user:secret@127.0.0.1:#{port}/stream")
      assert state(source).conn == :none
      assert EventSource.ready_state(source) == EventSource.closed()
      refute_received {:event_stream_request, _conn, _request}
      EventSource.close(source)
    end

    test "a data: URL with an other MIME type fails the connection" do
      source = EventSource.new("data:text/plain,data:%20x%0A%0A")
      assert state(source).conn == :none
      assert EventSource.ready_state(source) == EventSource.closed()
      EventSource.close(source)
    end
  end

  # ---------------------------------------------------------------------------
  # Reestablish the connection
  # ---------------------------------------------------------------------------

  describe "reestablish the connection" do
    test "the end of the body reestablishes the connection", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "data: 1\n\n")
      assert_receive {:event, "message", %{data: "1"}, 1}
      :ok = Server.finish(conn)
      assert_receive {:event, "error", %Web.Event{}, 0}
      assert_receive {:event_stream_request, conn, request}
      refute Map.has_key?(request.headers, "last-event-id")
      :ok = Server.respond(conn, 200, @stream)
      assert_receive {:event, "open", _event, 1}
      EventSource.close(source)
    end

    test "an event that is not complete at the end of the body does not fire", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "data: 1\n\ndata: 2\n")
      :ok = Server.finish(conn)
      assert_receive {:event, "message", %{data: "1"}, 1}
      assert_receive {:event, "error", _event, 0}
      refute_received {:event, "message", _event, _state}
      EventSource.close(source)
    end

    test "a network error in the body reestablishes the connection", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.drop(conn)
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event_stream_request, _conn, _request}
      EventSource.close(source)
    end

    test "a network error before the response reestablishes the connection", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.drop(conn)
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event_stream_request, conn, _request}

      # The ready state stays connecting: the error event fires, and the
      # event source connects again.
      :ok = Server.drop(conn)
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event_stream_request, conn, _request}
      :ok = Server.respond(conn, 200, @stream)
      assert_receive {:event, "open", _event, 1}
      EventSource.close(source)
    end

    test "the request has Last-Event-ID with the last event ID", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "id: 1\ndata: a\n\nid: 2\n\n")
      assert_receive {:event, "message", %{last_event_id: "1"}, 1}
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event_stream_request, conn, request}
      assert request.headers["last-event-id"] == "2"

      # The events of the new connection have the last event ID until a
      # field id changes it.
      :ok = Server.respond(conn, 200, @stream)
      :ok = Server.chunk(conn, "data: b\n\n")
      assert_receive {:event, "message", %{data: "b", last_event_id: "2"}, 1}
      EventSource.close(source)
    end

    test "Last-Event-ID is UTF-8", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "id: …\n\n")
      :ok = Server.finish(conn)
      assert_receive {:event_stream_request, _conn, request}
      assert request.headers["last-event-id"] == "…"
      EventSource.close(source)
    end

    test "the header stays in the request when the ID becomes empty", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "id: 1\n\n")
      :ok = Server.finish(conn)
      assert_receive {:event_stream_request, conn, %{headers: %{"last-event-id" => "1"}}}
      :ok = Server.respond(conn, 200, @stream)
      :ok = Server.chunk(conn, "id\n\n")
      :ok = Server.finish(conn)
      assert_receive {:event_stream_request, _conn, %{headers: %{"last-event-id" => "1"}}}
      EventSource.close(source)
    end

    test "retry changes the reconnection time", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "retry: 60000\n")
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert {:waiting, timer} = state(source).conn
      assert :erlang.read_timer(timer) in 59_000..60_000
      assert close_and_wait(source) == :normal
      assert :erlang.read_timer(timer) == false
    end

    test "a reconnection time above the limit of a timer is that limit", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "retry: 99999999999999\n")
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert {:waiting, timer} = state(source).conn
      assert :erlang.read_timer(timer) in 4_294_960_000..4_294_967_295
      EventSource.close(source)
    end

    test "the reconnection time is 3000 ms by default", %{url: url} do
      {source, conn, _request} = connect(url)
      :ok = Server.drop(conn)
      assert_receive {:event, "error", _event, 0}
      assert %{conn: {:waiting, timer}, reconnection_time: 3_000} = state(source)
      assert :erlang.read_timer(timer) in 2_000..3_000
      EventSource.close(source)
    end

    # The HTML Standard permits more wait after a failed attempt: see "The
    # wait before a new connection" in `Web.Internal.EventSource`. The
    # longest wait of the backoff is 60000 ms by default.
    #
    # Each response has `connection: close`: a network error on a connection
    # that the client used before would be a new attempt of the fetch layer.
    test "each failed attempt in a row doubles the wait, up to 60000 ms", %{url: url} do
      {source, conn, _request} = connect(url)
      :ok = Server.respond(conn, 200, @closing)
      assert_receive {:event, "open", _event, 1}
      :ok = Server.chunk(conn, "retry: 10000\n")
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert wait_of(source) in 9_000..10_000

      for expected <- [10_000, 20_000, 40_000, 60_000, 60_000] do
        conn = end_wait(source)
        :ok = Server.drop(conn)
        assert_receive {:event, "error", _event, 0}
        assert wait_of(source) in (expected - 1_000)..expected
      end

      # A response that opens the connection starts the count again.
      conn = end_wait(source)
      :ok = Server.respond(conn, 200, @closing)
      assert_receive {:event, "open", _event, 1}
      assert state(source).failures == 0
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert wait_of(source) in 9_000..10_000

      conn = end_wait(source)
      :ok = Server.drop(conn)
      assert_receive {:event, "error", _event, 0}
      assert wait_of(source) in 9_000..10_000
      EventSource.close(source)
    end

    test "the backoff does not make a wait shorter than the reconnection time", %{url: url} do
      {source, conn, _request} = connect(url)
      :ok = Server.respond(conn, 200, @closing)
      assert_receive {:event, "open", _event, 1}
      :ok = Server.chunk(conn, "retry: 100000\n")
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      conn = end_wait(source)
      :ok = Server.drop(conn)
      assert_receive {:event, "error", _event, 0}
      conn = end_wait(source)
      :ok = Server.drop(conn)
      assert_receive {:event, "error", _event, 0}
      assert %{failures: 2, conn: {:waiting, timer}} = state(source)
      assert :erlang.read_timer(timer) in 99_000..100_000
      EventSource.close(source)
    end

    test "after the wait, the event source does not connect when the ready state is closed",
         %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "retry: 60000\n")
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert {:waiting, timer} = state(source).conn

      # `close/1` writes the ready state, and then sends its message: the
      # timer can come between the two.
      :ok = :sys.suspend(source.address)
      :atomics.put(source.ready, 1, EventSource.closed())
      send(source.address, {:timeout, timer, :reconnect})
      :ok = :sys.resume(source.address)
      assert state(source).conn == :none
      assert close_and_wait(source) == :normal
      refute_received {:event_stream_request, _conn, _request}
    end

    test "a data: URL is an event stream, and the origin is null" do
      source = EventSource.new("data:text/event-stream,retry:0%0A%0Adata:%20x%0A%0A")
      listen(source)
      assert_receive {:event, "message", %Web.MessageEvent{data: "x", origin: "null"}, 1}
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event, "open", _event, 1}
      EventSource.close(source)
    end

    test "a blob: URL is an event stream" do
      blob = Web.Blob.new(["retry: 0\n\ndata: blob\n\n"], type: "text/event-stream")
      url = Web.URL.create_object_url(blob)
      source = url |> EventSource.new() |> listen(["message"])
      assert_receive {:event, "message", %Web.MessageEvent{data: "blob"}, 1}
      EventSource.close(source)
      Web.URL.revoke_object_url(url)
    end
  end

  # ---------------------------------------------------------------------------
  # close/1 and the lifetime
  # ---------------------------------------------------------------------------

  describe "close/1" do
    test "a close while the fetch runs stops the fetch", %{url: url} do
      {source, conn, _request} = connect(url)
      assert close_and_wait(source) == :normal
      assert EventSource.ready_state(source) == EventSource.closed()
      assert_receive {:event_stream_closed, ^conn}
      refute_received {:event, _type, _event, _state}
    end

    test "a close while the body comes closes the connection", %{url: url} do
      {source, conn} = open(url)
      assert close_and_wait(source) == :normal
      assert_receive {:event_stream_closed, ^conn}
      refute_received {:event, "error", _event, _state}
    end

    test "a close in the wait stops the timer", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.chunk(conn, "retry: 60000\n")
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert {:waiting, timer} = state(source).conn
      assert close_and_wait(source) == :normal
      assert :erlang.read_timer(timer) == false
    end

    test "a close after a failure stops the process", %{url: url} do
      {source, conn, _request} = connect(url)
      :ok = Server.reply(conn, 404, [])
      assert_receive {:event, "error", _event, 2}
      assert close_and_wait(source) == :normal
    end

    test "a second close has no effect", %{url: url} do
      source = EventSource.new(url)
      assert close_and_wait(source) == :normal
      assert EventSource.close(source) == :ok
      assert EventSource.ready_state(source) == EventSource.closed()
    end

    test "a function on a closed event source has no effect", %{url: url} do
      source = EventSource.new(url)
      assert close_and_wait(source) == :normal
      assert EventSource.onmessage(source, fn -> :ok end) == source
      assert EventSource.onmessage(source) == nil
      assert EventSource.add_event_listener(source, "message", fn -> :ok end) == source
      assert EventSource.remove_event_listener(source, "message", fn -> :ok end) == source
    end

    test "no event fires after close/1 returns", %{url: url} do
      {source, conn} = open(url)
      %{conn: {:reading, read}} = state(source)

      # The bytes of an event are in the queue of the process when the close
      # comes.
      ref = monitor(source)
      :ok = :sys.suspend(source.address)
      send(source.address, {read.tag, {:data, "data: late\n\n"}})
      send(source.address, {read.tag, :done})
      assert EventSource.close(source) == :ok
      :ok = :sys.resume(source.address)
      assert stopped(ref) == :normal
      refute_received {:event, _type, _event, _state}
      assert_receive {:event_stream_closed, ^conn}
    end

    test "a close in a listener stops the next events", %{url: url} do
      {source, conn} = open(url)

      EventSource.add_event_listener(source, "message", fn event ->
        if event.data == "1", do: EventSource.close(event.target)
      end)

      ref = monitor(source)
      :ok = Server.chunk(conn, "data: 1\n\ndata: 2\n\n")
      assert_receive {:event, "message", %{data: "1"}, 1}
      assert stopped(ref) == :normal
      refute_received {:event, "message", %{data: "2"}, _state}
    end

    test "a close in the error listener stops the reconnection", %{url: url} do
      {source, conn} = open(url)
      EventSource.onerror(source, fn event -> EventSource.close(event.target) end)
      ref = monitor(source)
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert stopped(ref) == :normal
      refute_received {:event_stream_request, _conn, _request}
    end

    test "a close in the open listener stops the read of the body", %{url: url} do
      {source, conn, _request} = connect(url)
      EventSource.onopen(source, fn event -> EventSource.close(event.target) end)
      ref = monitor(source)
      :ok = Server.respond(conn, 200, @stream)
      :ok = Server.chunk(conn, "data: x\n\n")
      assert_receive {:event, "open", _event, 1}
      assert stopped(ref) == :normal
      assert_receive {:event_stream_closed, ^conn}
      refute_received {:event, "message", _event, _state}
    end

    test "the event source closes when its holder stops", %{url: url} do
      test = self()

      holder =
        spawn(fn ->
          send(test, {:source, EventSource.new(url)})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:source, source}
      assert_receive {:event_stream_request, conn, _request}
      ref = Signals.monitor(source.address)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      assert EventSource.ready_state(source) == EventSource.closed()
      assert_receive {:event_stream_closed, ^conn}
    end

    test "Web.using/2 closes the event source", %{url: url} do
      require Web

      source =
        Web.using source <- EventSource.new(url) do
          send(self(), {:monitor, monitor(source)})
          source
        end

      assert_received {:monitor, ref}
      assert EventSource.ready_state(source) == EventSource.closed()
      assert stopped(ref) == :normal
      assert Web.Symbol.Protocol.symbol(source, :iterator, []) == :unsupported
    end

    test "a stop of the process of the request is a network error", %{url: url} do
      {source, _conn} = open(url)
      %{conn: {:reading, read}} = state(source)
      Process.exit(read.holder, :kill)
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event_stream_request, _conn, _request}
      EventSource.close(source)
    end

    test "a stop of the promise of the fetch is a network error", %{url: url} do
      {source, conn} = open(url)
      :ok = Server.finish(conn)
      assert_receive {:event_stream_request, _conn, _request}
      %{conn: {:fetching, pid, _ref}} = state(source)
      Process.exit(pid, :kill)
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event, "error", _event, 0}
      EventSource.close(source)
    end
  end

  describe "the process" do
    test "a message with no use has no effect", %{url: url} do
      {source, conn} = open(url)
      send(source.address, {make_ref(), :done})
      send(source.address, {:timeout, make_ref(), :reconnect})
      :ok = Server.chunk(conn, "data: after\n\n")
      assert_receive {:event, "message", %{data: "after"}, 1}
      EventSource.close(source)
    end

    # L-18: each process that had the pid of the event source (from the
    # children of `Web.HandleSupervisor`) could close it, and the message 2
    # of an event loop stopped it with a failure.
    test "a request of a process with no handle has no effect", %{url: url} do
      {source, conn} = open(url)
      ref = monitor(source)
      GenServer.cast(source.address, :close)
      GenServer.cast(source.address, {:close, :atomics.new(1, signed: false)})
      send(source.address, {:web_run_task, make_ref()})
      assert {:timeout, _call} = catch_exit(GenServer.call(source.address, :hello, 0))

      :ok = Server.chunk(conn, "data: after\n\n")
      assert_receive {:event, "message", %{data: "after"}, 1}
      assert EventSource.ready_state(source) == 1
      refute_received {:DOWN, ^ref, :process, _pid, _reason}
      EventSource.close(source)
      assert stopped(ref) == :normal
    end
  end

  describe "the ready state" do
    test "ready_state/1 does not wait for the listener that runs", %{url: url} do
      test = self()
      {source, conn} = open(url)

      EventSource.onmessage(source, fn _event ->
        send(test, :in_listener)

        receive do
          :continue -> :ok
        end
      end)

      :ok = Server.chunk(conn, "data: x\n\n")
      assert_receive :in_listener
      ref = monitor(source)
      assert EventSource.ready_state(source) == EventSource.open()
      assert EventSource.url(source) == url
      assert EventSource.close(source) == :ok
      assert EventSource.ready_state(source) == EventSource.closed()
      send(source.address, :continue)
      assert stopped(ref) == :normal
    end
  end

  describe "the resource timing" do
    test "the entry of each fetch goes to the holder, with the initiator type other",
         %{url: url} do
      {source, conn} = open(url)
      :ok = Server.finish(conn)
      assert_receive {:event, "error", _event, 0}
      assert_receive {:event_stream_request, _conn, _request}
      assert close_and_wait(source) == :normal

      entries =
        for entry <- Web.Performance.get_entries_by_type("resource"), entry.name == url, do: entry

      assert [%{initiator_type: "other"} | _rest] = entries
    end
  end
end
