defmodule Web.EventLoopTest do
  # The tasks of `Web.WebSocket`, of `Web.EventSource`, and of the response
  # of `Web.fetch/2` with the event loop of a global object (see
  # `Web.Internal.EventLoop`). The test process acts for the global object,
  # and it is the event loop: it gets each message 1, and it runs each task
  # with `EventLoop.run/1`.
  use ExUnit.Case, async: true

  alias Web.EventSource
  alias Web.Internal.AbortStore
  alias Web.Internal.EventLoop
  alias Web.Test.EventStreamServer
  alias Web.Test.Poll
  alias Web.Test.Signals
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocket
  alias Web.WebSocketStream

  @stream [{"content-type", "text/event-stream"}]

  setup do
    :ok = EventLoop.enter(self())
    server = Server.start()
    %{url: server.url <> "/chat"}
  end

  # Adds a listener for each type: it sends the event, and the ready state
  # in the listener, to the test process.
  defp listen(target, module, types) do
    test = self()

    Enum.reduce(types, target, fn type, target ->
      module.add_event_listener(target, type, fn event ->
        send(test, {:event, event.type, event, module.ready_state(event.target)})
      end)
    end)
  end

  defp listen(%WebSocket{} = socket), do: listen(socket, WebSocket, ~w(open message error close))
  defp listen(%EventSource{} = source), do: listen(source, EventSource, ~w(open message error))

  # Message 1 of the engine.
  defp queued(pid), do: assert_receive({:web_task, ^pid})

  # Runs the next task of the engine, and gives the number of the tasks
  # that the task queued.
  defp run(pid) do
    ref = EventLoop.run(pid)
    assert_receive {:web_task_done, ^ref, count}
    Process.demonitor(ref, [:flush])
    count
  end

  defp connect(url, protocols \\ []) do
    socket = url |> WebSocket.new(protocols) |> listen()
    assert_receive {:web_socket_request, conn, head}
    {socket, conn, head}
  end

  # A socket whose task `open` ran.
  defp open(url) do
    {socket, conn, head} = connect(url)
    :ok = Server.send_bytes(conn, Server.response(head))
    queued(socket.address)
    assert run(socket.address) == 0
    assert_received {:event, "open", _event, 1}
    {socket, conn}
  end

  # A process that acts for the global object of the test, and holds the
  # object that `make` gives. It stops at the message `:stop`. The test adds
  # the listeners: they send the events to the test process.
  defp holder(make) do
    test = self()

    pid =
      spawn(fn ->
        :ok = EventLoop.enter(test)
        send(test, {:object, make.()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:object, object}
    {pid, object}
  end

  describe "a WebSocket" do
    test "fires the events of a bad port in one task, after the caller added its listeners" do
      socket = listen(WebSocket.new("ws://127.0.0.1:1/"))
      queued(socket.address)
      refute_received {:event, _type, _event, _state}
      assert WebSocket.ready_state(socket) == WebSocket.connecting()

      ref = Signals.monitor(socket.address)
      assert run(socket.address) == 0
      assert_received {:event, "error", error, 3}
      assert_received {:event, "close", close, 3}
      assert error.is_trusted and error.target == socket
      assert {close.was_clean, close.code, close.reason} == {false, 1006, ""}
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    end

    test "is CONNECTING until the task open runs", %{url: url} do
      {socket, conn, head} = connect(url, ["chat"])
      :ok = Server.send_bytes(conn, Server.response(head, [{"sec-websocket-protocol", "chat"}]))
      queued(socket.address)

      assert WebSocket.ready_state(socket) == WebSocket.connecting()
      assert WebSocket.protocol(socket) == ""

      assert_raise Web.DOMException, ~r/CONNECTING/, fn -> WebSocket.send(socket, "x") end
      refute_received {:event, "open", _event, _state}

      assert run(socket.address) == 0
      assert_received {:event, "open", _event, 1}
      assert WebSocket.protocol(socket) == "chat"
    end

    test "runs one task at a time, in the sequence of the frames", %{url: url} do
      {socket, conn, head} = connect(url)

      :ok =
        Server.send_bytes(conn, [
          Server.response(head),
          Server.frame(0x1, "a"),
          Server.frame(0x1, "b")
        ])

      queued(socket.address)
      # Each task queues the task of the next frame: these have no message 1.
      assert run(socket.address) == 1
      assert_received {:event, "open", _event, 1}
      assert run(socket.address) == 1
      assert_received {:event, "message", %{data: "a"}, 1}
      assert run(socket.address) == 0
      assert_received {:event, "message", %{data: "b"}, 1}
      refute_received {:web_task, _pid}
    end

    test "reads the binary type when the task runs", %{url: url} do
      {socket, conn} = open(url)
      :ok = Server.send_bytes(conn, Server.frame(0x2, <<1, 2>>))
      queued(socket.address)

      WebSocket.binary_type(socket, "arraybuffer")
      assert run(socket.address) == 0
      assert_received {:event, "message", %{data: %Web.ArrayBuffer{} = buffer}, 1}
      assert Web.ArrayBuffer.data(buffer) == <<1, 2>>
    end

    test "a close while the task open waits fails the connection", %{url: url} do
      {socket, conn, head} = connect(url)
      :ok = Server.send_bytes(conn, Server.response(head))
      queued(socket.address)

      :ok = WebSocket.close(socket)
      assert WebSocket.ready_state(socket) == WebSocket.closing()
      queued(socket.address)
      assert_receive {:client_closed, ^conn}

      ref = Signals.monitor(socket.address)
      assert run(socket.address) == 0
      refute_received {:event, _type, _event, _state}
      assert run(socket.address) == 0
      assert_received {:event, "error", _error, 3}
      assert_received {:event, "close", close, 3}
      assert {close.was_clean, close.code} == {false, 1006}
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    end

    test "a message after the close started fires no event", %{url: url} do
      {socket, conn} = open(url)
      :ok = Server.send_bytes(conn, Server.frame(0x1, "late"))
      queued(socket.address)

      :ok = WebSocket.close(socket, 1000)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
      assert run(socket.address) == 0
      refute_received {:event, "message", _event, _state}

      :ok = Server.send_bytes(conn, Server.frame(0x8, <<1000::16>>))
      :ok = Server.close_conn(conn)
      queued(socket.address)
      # A different message waits with the task of the close.
      send(socket.address, :other)
      assert run(socket.address) == 0
      assert_received {:event, "close", %{was_clean: true, code: 1000}, 3}
    end

    test "the stop of the holder: the tasks that wait run with no event", %{url: url} do
      {holder, socket} = holder(fn -> WebSocket.new(url) end)
      listen(socket)
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      queued(socket.address)

      ref = Signals.monitor(socket.address)
      send(holder, :stop)
      # The task open ran with no event, then the closing handshake started.
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      assert WebSocket.ready_state(socket) == WebSocket.closing()
      assert run(socket.address) == 0

      :ok = Server.send_bytes(conn, Server.frame(0x8, ""))
      :ok = Server.close_conn(conn)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      refute_received {:event, _type, _event, _state}
      refute_received {:web_task, _pid}
    end

    test "the stop of the holder stops an engine whose task of the close waits" do
      {holder, socket} = holder(fn -> WebSocket.new("ws://127.0.0.1:1/") end)
      listen(socket)
      queued(socket.address)

      ref = Signals.monitor(socket.address)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      assert WebSocket.ready_state(socket) == WebSocket.closed()

      # The task ended with the engine.
      run = EventLoop.run(socket.address)
      assert_receive {:DOWN, ^run, :process, _pid, :noproc}
      refute_received {:event, _type, _event, _state}
    end

    test "the stop of the event loop: the engine acts as for the stop of the holder", %{url: url} do
      test = self()

      # An event loop that runs no task: it tells the test of message 1.
      loop =
        spawn(fn ->
          receive do
            {:web_task, engine} -> send(test, {:loop_task, engine})
          end

          receive do
            :stop -> :ok
          end
        end)

      :ok = EventLoop.enter(loop)
      {socket, conn, head} = connect(url)
      :ok = Server.send_bytes(conn, Server.response(head))
      assert_receive {:loop_task, _engine}

      send(loop, :stop)
      assert_receive {:client_frame, ^conn, %{opcode: 0x8, payload: ""}}
      refute_received {:event, _type, _event, _state}

      ref = Signals.monitor(socket.address)
      :ok = Server.send_bytes(conn, Server.frame(0x8, ""))
      :ok = Server.close_conn(conn)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      refute_received {:event, _type, _event, _state}
    end

    test "an object that a listener makes has the same event loop", %{url: url} do
      test = self()
      {socket, conn, head} = connect(url)
      WebSocket.onopen(socket, fn -> send(test, {:loop, EventLoop.current()}) end)
      :ok = Server.send_bytes(conn, Server.response(head))
      queued(socket.address)
      assert run(socket.address) == 0
      assert_received {:loop, ^test}
    end

    test "a WebSocketStream uses no event loop", %{url: url} do
      stream = WebSocketStream.new(url)
      assert_receive {:web_socket_request, conn, head}
      :ok = Server.send_bytes(conn, Server.response(head))
      assert {:fulfilled, _info} = Web.Promise.wait(stream.opened)
      refute_received {:web_task, _pid}
    end
  end

  describe "an EventSource" do
    setup do
      port = EventStreamServer.start(self())
      %{stream_url: "http://127.0.0.1:#{port}/stream"}
    end

    defp state(source), do: :sys.get_state(source.address)

    # The task of the response of the fetch of the event source: the step
    # "processResponse" of the Fetch Standard is a task of the event loop.
    # The tasks of the event source come after it.
    defp response_task(source) do
      {:fetching, request, _ref} = state(source).conn
      queued(request)
      assert run(request) == 0
    end

    test "fires the error of a URL that is not HTTP(S) in a task" do
      source = listen(EventSource.new("ftp://example.not/"))
      queued(source.address)
      refute_received {:event, _type, _event, _state}
      assert EventSource.ready_state(source) == EventSource.connecting()

      assert run(source.address) == 0
      assert_received {:event, "error", error, 2}
      assert error.is_trusted and error.target == source
    end

    test "fires open, the messages, and error in their sequence", %{stream_url: url} do
      source = listen(EventSource.new(url))
      assert_receive {:event_stream_request, conn, _request}
      :ok = EventStreamServer.respond(conn, 200, @stream)
      :ok = EventStreamServer.chunk(conn, "data: a\n\nid: 7\ndata: b\n\n")
      :ok = EventStreamServer.finish(conn)
      response_task(source)
      for _task <- 1..4, do: queued(source.address)
      assert EventSource.ready_state(source) == EventSource.connecting()
      assert state(source).conn == :none

      assert run(source.address) == 0
      assert_received {:event, "open", _event, 1}
      assert run(source.address) == 0
      assert_received {:event, "message", %{data: "a", last_event_id: ""}, 1}
      assert run(source.address) == 0
      assert_received {:event, "message", %{data: "b", last_event_id: "7"}, 1}
      # The wait starts when the task error ran.
      assert run(source.address) == 0
      assert_received {:event, "error", _event, 0}
      assert {:waiting, _timer} = state(source).conn
    end

    test "gives the bytes back when no task waits", %{stream_url: url} do
      source = listen(EventSource.new(url))
      assert_receive {:event_stream_request, conn, _request}
      :ok = EventStreamServer.respond(conn, 200, @stream)
      data = String.duplicate("x", 40_000)
      :ok = EventStreamServer.chunk(conn, "data: #{data}\n\n")
      response_task(source)
      queued(source.address)
      queued(source.address)

      assert {:reading, %{unread: 40_008}} = state(source).conn
      assert run(source.address) == 0
      assert {:reading, %{unread: 40_008}} = state(source).conn
      assert run(source.address) == 0
      assert_received {:event, "message", %{data: ^data}, 1}
      assert {:reading, %{unread: 0}} = state(source).conn
    end

    test "a close while a task waits: the task ends with no event", %{stream_url: url} do
      source = listen(EventSource.new(url))
      assert_receive {:event_stream_request, conn, _request}
      :ok = EventStreamServer.respond(conn, 200, @stream)
      response_task(source)
      queued(source.address)

      ref = Signals.monitor(source.address)
      :ok = EventSource.close(source)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      run = EventLoop.run(source.address)
      assert_receive {:DOWN, ^run, :process, _pid, :noproc}
      refute_received {:event, _type, _event, _state}
    end

    test "the stop of the event loop closes the event source", %{stream_url: url} do
      loop =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      :ok = EventLoop.enter(loop)
      source = listen(EventSource.new(url))
      assert_receive {:event_stream_request, _conn, _request}
      ref = Signals.monitor(source.address)
      send(loop, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      assert EventSource.ready_state(source) == EventSource.closed()
    end
  end

  describe "a fetch" do
    # The server gives each response when the test tells it: see
    # `Web.Test.EventStreamServer`.
    setup do
      port = EventStreamServer.start(self())
      %{fetch_url: "http://127.0.0.1:#{port}/data"}
    end

    # A fetch whose request came to the server. The process of the request
    # is the promise.
    defp start_fetch(url, options \\ []) do
      promise = Web.fetch(url, options)
      assert_receive {:event_stream_request, conn, _request}
      {promise, conn}
    end

    # A fetch in a process that acts for the global object of the test, and
    # owns the promise: see `holder/1`.
    defp held_fetch(url, options \\ []) do
      {holder, promise} = holder(fn -> Web.fetch(url, options) end)
      assert_receive {:event_stream_request, conn, _request}
      {holder, promise, conn}
    end

    # The head of a response and a part of its body, with no end: the
    # process of the request holds the body.
    defp start_body(conn) do
      :ok = EventStreamServer.respond(conn, 200, [])
      :ok = EventStreamServer.chunk(conn, "part")
    end

    # The outcome of the promise. It comes as a message, thus a promise that
    # stays pending fails the test at the time limit of `assert_receive`.
    defp outcome(promise) do
      ref = Web.Promise.__subscribe__(promise)
      assert_receive {:web_promise, ^ref, outcome}
      Process.demonitor(ref, [:flush])
      outcome
    end

    # The state of the network side of the process of a request.
    defp exchange(request) do
      {:dictionary, dictionary} = Process.info(request, :dictionary)
      :proplists.get_value({Web.Dispatcher.HTTP.Exchange, :state}, dictionary, nil)
    end

    defp mailbox(pid) do
      {:messages, messages} = Process.info(pid, :messages)
      messages
    end

    # The socket of the process of a request sends its next message to it.
    defp listens?(request) do
      {:links, links} = Process.info(request, :links)

      case Enum.find(links, &is_port/1) do
        nil -> false
        socket -> :inet.getopts(socket, [:active]) == {:ok, [active: :once]}
      end
    end

    test "fulfils the promise in a task of the event loop", %{fetch_url: url} do
      {promise, conn} = start_fetch(url)
      :ok = EventStreamServer.reply(conn, 200, [], "data")
      queued(promise.pid)
      # The response came: the promise waits for its task.
      assert inspect(promise) == "#Web.Promise<pending>"

      assert run(promise.pid) == 0
      assert {:fulfilled, %Web.Response{status: 200} = response} = outcome(promise)
      assert Web.await(Web.Response.text(response)) == "data"
    end

    test "rejects for a network error in a task of the event loop" do
      promise = Web.fetch("http://127.0.0.1:1/")
      queued(promise.pid)
      assert inspect(promise) == "#Web.Promise<pending>"

      assert run(promise.pid) == 0
      assert {:rejected, %Web.TypeError{cause: :bad_port}} = outcome(promise)
    end

    test "an abort before the request starts rejects with the reason, with no task" do
      # A signal with no abort for the check of `Web.fetch/2`, and with an
      # abort when the process of the request subscribes.
      %{signal: signal, key: key} = Web.AbortController.new()

      _pid =
        Signals.fake_process(signal, fn :subscribe ->
          {:ok, _process} = AbortStore.abort(signal.ref, key, :stop, self())
          {:error, :aborted}
        end)

      promise = Web.fetch("http://127.0.0.1:1/", signal: signal)
      assert outcome(promise) == {:rejected, :stop}
      refute_received {:web_task, _engine}
    end

    test "an abort before the task rejects with the reason, and the task does nothing",
         %{fetch_url: url} do
      controller = Web.AbortController.new()
      {holder, promise, conn} = held_fetch(url, signal: controller.signal)
      request = promise.pid
      :ok = EventStreamServer.reply(conn, 200, [], "data")
      queued(request)

      :ok = Web.AbortController.abort(controller, :stop)
      assert outcome(promise) == {:rejected, :stop}
      # The body was complete: its connection went back to the pool.
      assert %{phase: :done, conn: nil} = exchange(request)

      assert run(request) == 0
      assert outcome(promise) == {:rejected, :stop}
      refute_received {:event_stream_closed, ^conn}

      # No process keeps the response: the process stops with its owner.
      ref = Signals.monitor(request)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    end

    test "an abort while the body comes and the task waits rejects, and closes the connection",
         %{fetch_url: url} do
      controller = Web.AbortController.new()
      {promise, conn} = start_fetch(url, signal: controller.signal)
      start_body(conn)
      queued(promise.pid)

      :ok = Web.AbortController.abort(controller, :stop)
      assert outcome(promise) == {:rejected, :stop}
      assert_receive {:event_stream_closed, ^conn}

      assert run(promise.pid) == 0
      assert outcome(promise) == {:rejected, :stop}
    end

    test "an abort after the head, before the task is queued, rejects", %{fetch_url: url} do
      controller = Web.AbortController.new()
      {promise, conn} = start_fetch(url, signal: controller.signal)
      request = promise.pid

      # The process gets the head of the response, and then the abort, in
      # this sequence: the abort comes while the process waits for the end
      # of the body. Each state of the polls stays until the next step of
      # the test: the server sends nothing before the head, and the process
      # is suspended.
      Poll.eventually(fn -> listens?(request) end)
      :erlang.suspend_process(request)
      :ok = EventStreamServer.respond(conn, 200, [])
      Poll.eventually(fn -> Enum.any?(mailbox(request), &match?({:tcp, _socket, _data}, &1)) end)
      :ok = Web.AbortController.abort(controller, :stop)
      Poll.eventually(fn -> Enum.any?(mailbox(request), &match?({:abort, _ref, :stop}, &1)) end)
      :erlang.resume_process(request)

      assert outcome(promise) == {:rejected, :stop}
      assert_receive {:event_stream_closed, ^conn}
      refute_received {:web_task, ^request}
    end

    test "an abort that comes with the task, after it, errors the body", %{fetch_url: url} do
      controller = Web.AbortController.new()
      {promise, conn} = start_fetch(url, signal: controller.signal)
      request = promise.pid
      start_body(conn)
      queued(request)

      # Message 2 and the abort wait in the mailbox, in this sequence. A part
      # of the body can come at each time.
      :erlang.suspend_process(request)
      ref = EventLoop.run(request)
      :ok = Web.AbortController.abort(controller, :stop)
      steps = fn -> Enum.filter(mailbox(request), &(elem(&1, 0) in [:web_run_task, :abort])) end
      Poll.eventually(fn -> length(steps.()) == 2 end)
      assert [{:web_run_task, ^ref}, {:abort, _signal, :stop}] = steps.()
      :erlang.resume_process(request)

      assert_receive {:web_task_done, ^ref, 0}
      Process.demonitor(ref, [:flush])
      assert {:fulfilled, response} = outcome(promise)
      assert catch_exit(Web.await(Web.Response.text(response))) == :stop
      assert_receive {:event_stream_closed, ^conn}
    end

    test "an abort after the task errors the body", %{fetch_url: url} do
      controller = Web.AbortController.new()
      {promise, conn} = start_fetch(url, signal: controller.signal)
      start_body(conn)
      queued(promise.pid)

      assert run(promise.pid) == 0
      assert {:fulfilled, response} = outcome(promise)
      :ok = Web.AbortController.abort(controller, :stop)
      assert catch_exit(Web.await(Web.Response.text(response))) == :stop
      assert_receive {:event_stream_closed, ^conn}
    end

    test "a fetch in a promise is a task of the same event loop", %{fetch_url: url} do
      cache = Web.await(Web.CacheStorage.open("event loop"))
      controller = Web.AbortController.new()
      request = Web.Request.new(url, signal: controller.signal)

      promise = Web.Cache.add(cache, request)
      assert_receive {:event_stream_request, conn, _request}
      :ok = EventStreamServer.reply(conn, 200, [], "data")
      assert_receive {:web_task, fetch}
      # The response came, and its task waits: an abort comes first.
      :ok = Web.AbortController.abort(controller)
      assert {:rejected, %Web.DOMException{name: "AbortError"}} = outcome(promise)
      assert run(fetch) == 0
      assert Web.await(Web.Cache.keys(cache)) == []

      promise = Web.Cache.add(cache, url)
      assert_receive {:event_stream_request, conn, _request}
      :ok = EventStreamServer.reply(conn, 200, [], "data")
      assert_receive {:web_task, fetch}
      assert inspect(promise) == "#Web.Promise<pending>"
      assert run(fetch) == 0
      assert outcome(promise) == {:fulfilled, nil}
      assert [%Web.Request{}] = Web.await(Web.Cache.keys(cache))
    end

    test "the stop of the owner while the task waits stops the request", %{fetch_url: url} do
      {holder, promise, conn} = held_fetch(url)
      request = promise.pid
      :ok = EventStreamServer.reply(conn, 200, [], "data")
      queued(request)

      ref = Signals.monitor(request)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}

      # The task ended with the process.
      run = EventLoop.run(request)
      assert_receive {:DOWN, ^run, :process, _pid, :noproc}
    end

    test "the stop of the event loop while the task waits stops the request",
         %{fetch_url: url} do
      test = self()

      # An event loop that runs no task: it tells the test of message 1.
      loop =
        spawn(fn ->
          receive do
            {:web_task, engine} -> send(test, {:loop_task, engine})
          end

          receive do
            :stop -> :ok
          end
        end)

      :ok = EventLoop.enter(loop)
      {promise, conn} = start_fetch(url)
      request = promise.pid
      start_body(conn)
      assert_receive {:loop_task, ^request}

      ref = Signals.monitor(request)
      send(loop, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      assert_receive {:event_stream_closed, ^conn}
    end
  end
end
