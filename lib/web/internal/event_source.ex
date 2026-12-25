defmodule Web.Internal.EventSource do
  @moduledoc false

  # The process of one `Web.EventSource`: the steps "Processing model" and
  # "Interpreting an event stream" of the HTML Standard (section 9.2). The
  # specification is `tla/EventSource.tla`.
  #
  # One process does all the work of an event source: it owns the fetch,
  # reads the body, keeps the timer of the reconnection, and fires the
  # events. It is also the store of its listeners: they stay in its process
  # dictionary (see `Web.Internal.EventTarget.Store.start_local/0`). Thus a
  # listener that runs in the process can use the event source, and a
  # different process asks with a call.
  #
  # ## The tasks of the Standard
  #
  # The Standard queues a task for each step that fires an event, and each
  # task examines the ready state first: "announce the connection", "fail
  # the connection", the first task of "reestablish the connection", and
  # "dispatch the event". The steps of each task are in `run_task/2`. With
  # no event loop, the process does each task when it gets the message of
  # the network that queues it, in the sequence of the messages: the open
  # event, then the events of the body, then the error event. With the
  # event loop of a global object, the task waits until the event loop runs
  # it, in the same sequence: see `Web.Internal.EventLoop`. The ready state
  # changes in the task, and the process examines it when the task runs.
  #
  # The wait of "reestablish the connection" starts when its first task
  # ran. The second task, the fetch after the wait, fires no event: the
  # process does it at the end of the wait, after it examined the ready
  # state, with no event loop.
  #
  # ## The ready state
  #
  # The ready state is an `:atomics` cell of the handle: each process reads
  # it with no message. Only two writers change it. The process of the event
  # source does each change with a compare-exchange from the value that it
  # wrote last. `close/1` writes CLOSED in the calling process before it
  # sends the stop. Thus a compare-exchange that fails found CLOSED, and the
  # process fires no event after `close/1` returns: an event starts only
  # after its examination of the cell.
  #
  # ## The body
  #
  # The fetch of the library holds the body in the process of the request.
  # The event source reads it with no stream process: the process of the
  # request sends each piece in one message, and the event source gives the
  # bytes back in steps of `@credit_step` (see
  # `Web.Dispatcher.RequestProcess.push_body/1`). A piece of the body thus
  # costs one message, and a credit costs one message for each 32 KiB. The
  # process of the request reads its socket while the event source has less
  # than 64 KiB that it did not give back: a slow listener slows the
  # server. With an event loop, the event source gives the bytes back when
  # no task waits: the tasks that wait have the events of 64 KiB at most. A
  # body that was complete when the response came (a short response, a
  # `data:` URL, or a blob) is one read of all its bytes.
  #
  # ## The connections
  #
  # The field `conn` of the state:
  #
  #   * `{:fetching, pid, ref}` - the fetch runs: `pid` is its promise, and
  #     `ref` the subscription to its outcome;
  #   * `{:reading, read}` - the body of the response comes;
  #   * `{:waiting, timer}` - the wait before the next fetch;
  #   * `:none` - a connection that failed, or that the close ended.
  #
  # At each time one fetch at most is active.
  #
  # ## The wait before a new connection
  #
  # The steps "reestablish the connection" wait the reconnection time
  # (3000 ms, or the value of the field `retry`). The Standard permits more:
  # "Optionally, wait some more. In particular, if the previous attempt
  # failed, then user agents might introduce an exponential backoff delay".
  # Thus:
  #
  #   * the wait is at least the setting
  #     `event_source_min_reconnection_time` (500 ms by default, as
  #     `MIN_RECONNECTION_TIME_VALUE` of Firefox). A server that sends
  #     `retry: 0` and then closes each connection thus cannot make the
  #     event source connect again with no wait;
  #   * an attempt fails when its fetch gives a network error before a
  #     response. After the first failed attempt, the wait is the
  #     reconnection time. Each next failed attempt in a row doubles the
  #     wait, up to the setting `event_source_max_backoff` (60000 ms by
  #     default). A wait is never shorter than the reconnection time. A
  #     response that opens the connection starts the count again;
  #   * a wait longer than `@max_wait` is `@max_wait`.
  #
  # The process reads the settings when the event source is made.
  #
  # ## The size of an event
  #
  # The Standard has no limit for a line or for the data of an event. The
  # setting `event_source_max_event_size` (64 MiB by default) is the
  # largest size of a line and of the data of one event, in bytes. A larger
  # one fails the connection: see `too_large/2`.
  #
  # ## The requests
  #
  # The message of `close/1` has the cell of the ready state, as the handle
  # has it. A process that has only the pid of the event source (for
  # example from the children of `Web.HandleSupervisor`) does not have it.
  # The process ignores a close with a different cell, the message 2 of an
  # event loop when it has no event loop, and a call or a cast that it does
  # not know.

  use GenServer, restart: :temporary

  alias Web.Dispatcher.RequestProcess
  alias Web.Internal.EventLoop
  alias Web.Internal.EventStream
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.FetchEvent
  alias Web.Internal.LazyStream
  alias Web.Internal.MessageTarget
  alias Web.Internal.PerformanceTimeline
  alias Web.Internal.ResourceTiming
  alias Web.Internal.Secret

  @connecting 0
  @open 1
  @closed 2

  # The reconnection time of a new event source, in milliseconds.
  @reconnection_time 3_000

  # The longest time of a timer of Erlang/OTP.
  @max_wait 4_294_967_295

  # The event source gives the bytes of the body back in steps of this
  # size: half of the 64 KiB that the process of the request keeps.
  @credit_step 32_768

  # The largest count of failed attempts in a row. The wait of the backoff
  # is the reconnection time times 2^(count - 1): from this count, it is
  # longer than `@max_wait` for each reconnection time that is not 0.
  @max_failures 33

  # ---------------------------------------------------------------------------
  # Functions for the process that has a handle
  # ---------------------------------------------------------------------------

  @doc """
  Makes an event source for a parsed URL, and starts its connection.
  `holder` keeps it alive. The events go to the event loop of the global
  object of the calling process, when it has one: see
  `Web.Internal.EventLoop`.
  """
  @spec new(Web.URL.t(), boolean(), pid()) :: Web.EventSource.t()
  def new(%Web.URL{} = url, with_credentials, holder) do
    ready = :atomics.new(1, signed: false)

    # The fetch acts for the global object of the holder: its resource
    # timing buffer gets the entry of each fetch. Only an HTTP(S) fetch has
    # an entry.
    global = if url.protocol in ["http:", "https:"], do: PerformanceTimeline.resources(true)
    # The list `$callers`, as in a `Task`: a fetch of the event source is a
    # fetch of the code that made it. See `Web.Dispatcher.HTTP.ServiceWorker`.
    settings = Map.put(settings(), :callers, FetchEvent.callers())
    argument = {url, with_credentials, ready, holder, global, EventLoop.host(), settings}
    pid = MessageTarget.start_server(__MODULE__, argument)
    handle(pid, url, with_credentials, ready)
  end

  # The settings, in the calling process: a value that is not valid raises
  # `ArgumentError` there. See "The wait before a new connection" and "The
  # size of an event" above.
  defp settings do
    %{
      min_wait: Web.Application.event_source_min_reconnection_time(),
      max_backoff: Web.Application.event_source_max_backoff(),
      max_event_size: Web.Application.event_source_max_event_size()
    }
  end

  defp handle(pid, url, with_credentials, ready) do
    %Web.EventSource{
      address: pid,
      url: Web.URL.href(url),
      with_credentials: with_credentials,
      ready: ready
    }
  end

  @doc "The ready state, with no message."
  @spec ready_state(Web.EventSource.t()) :: 0 | 1 | 2
  def ready_state(%Web.EventSource{ready: ready}), do: :atomics.get(ready, 1)

  @doc """
  The steps of `close()`: the ready state is CLOSED at once, and the
  process stops the fetch and the wait, then stops. The function does not
  wait for the process.
  """
  @spec close(Web.EventSource.t()) :: :ok
  def close(%Web.EventSource{address: pid, ready: ready}) do
    :atomics.put(ready, 1, @closed)
    GenServer.cast(pid, {:close, ready})
  end

  # ---------------------------------------------------------------------------
  # The server
  # ---------------------------------------------------------------------------

  def start_link(argument), do: GenServer.start_link(__MODULE__, argument)

  @impl true
  def init({url, with_credentials, ready, holder, global, loop, settings}) do
    Process.flag(:message_queue_data, :off_heap)
    Process.put(:"$callers", settings.callers)
    if global, do: ResourceTiming.act_for(global, "other")
    :ok = Store.start_local()

    state = %{
      handle: handle(self(), url, with_credentials, ready),
      url: url,
      with_credentials: with_credentials,
      ready: ready,
      holder_monitor: Process.monitor(holder),
      request: nil,
      reconnection_time: @reconnection_time,
      # The count of failed attempts in a row.
      failures: 0,
      min_wait: settings.min_wait,
      max_backoff: settings.max_backoff,
      max_event_size: settings.max_event_size,
      last_event_id: "",
      conn: :none,
      # The event loop of the global object of the holder, or `nil`.
      loop: EventLoop.start(loop)
    }

    {:ok, state, {:continue, :connect}}
  end

  # The constructor fetches the request at once. A request that the
  # `Request` constructor of the library refuses (a URL with credentials)
  # fails at each attempt: the connection fails.
  @impl true
  def handle_continue(:connect, state) do
    case request(state) do
      {:ok, request} -> {:noreply, fetch(%{state | request: request})}
      :error -> {:noreply, fail(state, @connecting)}
    end
  end

  # The steps "create a potential-CORS request", and the steps of the
  # constructor on the request.
  defp request(state) do
    {:ok,
     Web.Request.new(state.url,
       headers: [{"Accept", "text/event-stream"}],
       mode: "cors",
       credentials: if(state.with_credentials, do: "include", else: "same-origin"),
       cache: "no-store"
     )}
  rescue
    Web.TypeError -> :error
  end

  # The listeners are in this process: a different process asks for them
  # with a call.
  @impl true
  def handle_call({:listeners, request}, {client, _tag}, state) do
    {:reply, Store.local(request, client, nil), state}
  end

  # A call that the process does not know: see "The requests" above.
  def handle_call(_request, _from, state), do: {:noreply, state}

  @impl true
  def handle_cast({:close, ready}, %{ready: ready} = state), do: {:stop, :normal, state}
  def handle_cast(_request, state), do: {:noreply, state}

  # The outcome of the fetch: the steps "processResponse". With an event
  # loop, the outcome comes in a task of the event loop, as the Fetch
  # Standard specifies: see "The task of the response" in
  # `Web.Dispatcher.RequestProcess`.
  @impl true
  def handle_info({:web_promise, ref, outcome}, %{conn: {:fetching, _pid, ref}} = state) do
    {:noreply, process_response(state, outcome)}
  end

  # The promise stopped before its outcome: a network error.
  def handle_info({:DOWN, ref, :process, _down, reason}, %{conn: {:fetching, _pid, ref}} = state) do
    {:noreply, process_response(state, {:rejected, reason})}
  end

  # The body: see `Web.Dispatcher.RequestProcess.push_body/1`.
  def handle_info({tag, {:data, bytes}}, %{conn: {:reading, %{tag: tag} = read}} = state) do
    {:noreply, read_bytes(state, read, bytes)}
  end

  # The end of the body, a network error in the body, or a process of the
  # request that stopped: the connection is reestablished.
  def handle_info({tag, _end}, %{conn: {:reading, %{tag: tag}}} = state) do
    Process.demonitor(tag, [:flush])
    {:noreply, reestablish(state, @open)}
  end

  def handle_info({:DOWN, tag, :process, _pid, _reason}, %{conn: {:reading, %{tag: tag}}} = state) do
    {:noreply, reestablish(state, @open)}
  end

  # The end of the wait.
  def handle_info({:timeout, timer, :reconnect}, %{conn: {:waiting, timer}} = state) do
    {:noreply, reconnect(state)}
  end

  # The event loop runs the next task: see `Web.Internal.EventLoop`. When
  # no task waits after it, the bytes of the body go back. With no event
  # loop, the message does not come from an event loop.
  def handle_info({:web_run_task, _ref}, %{loop: nil} = state), do: {:noreply, state}

  def handle_info({:web_run_task, ref}, state) do
    {task, loop} = EventLoop.take(state.loop, ref)
    state = %{state | loop: loop}
    state = if task, do: state |> run_task(task) |> credit(), else: state
    {:noreply, %{state | loop: EventLoop.done(state.loop)}}
  end

  # The holder stopped, or the event loop stopped (no task can run): the
  # event source closes. Its tasks that wait go away.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{holder_monitor: ref} = state) do
    :atomics.put(state.ready, 1, @closed)
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{loop: %{monitor: ref}} = state) do
    :atomics.put(state.ready, 1, @closed)
    {:stop, :normal, state}
  end

  # A message of a listener, or of a connection that ended.
  def handle_info(_message, state), do: {:noreply, state}

  # The close stops the fetch (its process holds the connection) and the
  # wait.
  @impl true
  def terminate(_reason, state) do
    case state.conn do
      {:fetching, pid, _ref} -> Process.exit(pid, :kill)
      {:reading, read} -> Process.exit(read.holder, :kill)
      {:waiting, timer} -> :erlang.cancel_timer(timer)
      :none -> :ok
    end

    :ok
  end

  # A report of the process, and `:sys.get_status/1`, show no password of
  # the URL: see `Web.Internal.Secret`.
  @impl true
  def format_status(status), do: Secret.format_status(status)

  # ---------------------------------------------------------------------------
  # The fetch
  # ---------------------------------------------------------------------------

  # The process of a fetch of the library is its promise. A fetch of a
  # different scheme, such as `data:`, can be settled already.
  defp fetch(state) do
    case Web.fetch(state.request) do
      %Web.Promise{state: {_status, _value} = outcome} ->
        process_response(state, outcome)

      %Web.Promise{pid: pid} = promise ->
        %{state | conn: {:fetching, pid, Web.Promise.__subscribe__(promise)}}
    end
  end

  # The steps "processResponse" of the constructor. The fetch of an event
  # source has no signal: only `close/1` aborts it, and the process then
  # stops. Thus no aborted network error comes here.
  # A network error before the response is a failed attempt: see "The
  # wait before a new connection" above.
  defp process_response(state, {:rejected, reason}) do
    if futile?(state.url, reason),
      do: fail(state, @connecting),
      else: reestablish(%{state | failures: min(state.failures + 1, @max_failures)}, @connecting)
  end

  defp process_response(state, {:fulfilled, response}) do
    if response.status == 200 and event_stream?(response.headers),
      do: %{state | failures: 0} |> announce() |> read_body(response),
      else: fail(state, @connecting)
  end

  # "Reestablish the connection, unless the user agent knows that to be
  # futile": the network error of a URL whose scheme is not an HTTP(S)
  # scheme, or of a bad port, comes again at each attempt.
  defp futile?(url, reason) do
    url.protocol not in ["http:", "https:"] or match?(%Web.TypeError{cause: :bad_port}, reason)
  end

  # The essence of the MIME type of the header `Content-Type`, as "extract a
  # MIME type" of the Fetch Standard.
  defp event_stream?(headers) do
    values = List.wrap(Web.Headers.get(headers, "content-type"))

    ResourceTiming.extract_mime_type(for value <- values, do: {"content-type", value}) ==
      "text/event-stream"
  end

  # ---------------------------------------------------------------------------
  # The body
  # ---------------------------------------------------------------------------

  # The steps "interpret res's body line by line". The origin of the events
  # is the origin of the final URL of the response.
  defp read_body(state, response) do
    read = %{
      parser: EventStream.new(state.last_event_id, state.max_event_size),
      origin: response.url |> Web.URL.new() |> Web.URL.origin(),
      unread: 0
    }

    case response.body do
      %Web.ReadableStream{lazy: %LazyStream{source: {:held, holder}} = lazy} ->
        :held = LazyStream.take(lazy)
        tag = RequestProcess.push_body(lazy)
        %{state | conn: {:reading, Map.merge(read, %{lazy: lazy, holder: holder, tag: tag})}}

      # A body with all its bytes: the body of a short response, or of a
      # fetch with no network, such as `data:` or `blob:`. The bytes are in
      # memory, thus the read does not fail.
      _complete ->
        {:fulfilled, bytes} = Web.Promise.wait(Web.Response.bytes(response))

        case parse(%{state | conn: :none}, read, Web.Uint8Array.to_binary(bytes)) do
          {state, :too_large} -> fail(state, @open)
          {state, _read} -> reestablish(state, @open)
        end
    end
  end

  # The bytes of a piece. The process gives them back after the listeners
  # of their events returned.
  defp read_bytes(state, read, bytes) do
    case parse(state, read, bytes) do
      {state, :too_large} ->
        too_large(state, read)

      {state, read} ->
        credit(%{state | conn: {:reading, %{read | unread: read.unread + byte_size(bytes)}}})
    end
  end

  # A line or the data of an event that is larger than the setting
  # `event_source_max_event_size`: the steps "fail the connection", not
  # "reestablish the connection". A new connection would give the same
  # stream, and the Standard lets a user agent fail the connection when it
  # knows that a new attempt is futile ("unless the user agent knows that to
  # be futile"). The process of the request stops: its connection closes,
  # and no byte of the body stays.
  defp too_large(state, read) do
    Process.demonitor(read.tag, [:flush])
    Process.exit(read.holder, :kill)
    fail(state, @open)
  end

  # The bytes go back in steps of `@credit_step`, when no task waits.
  defp credit(%{conn: {:reading, %{unread: unread} = read}} = state)
       when unread >= @credit_step do
    if EventLoop.empty?(state.loop) do
      :ok = RequestProcess.credit_body(read.lazy, unread)
      %{state | conn: {:reading, %{read | unread: 0}}}
    else
      state
    end
  end

  defp credit(state), do: state

  # The actions of the bytes. After the action `:too_large`, the last one,
  # the result has no parser.
  defp parse(state, read, bytes) do
    {actions, parser} = EventStream.parse(read.parser, bytes)

    Enum.reduce(actions, {state, %{read | parser: parser}}, fn
      :too_large, {state, _read} -> {state, :too_large}
      action, {state, read} -> {act(state, read.origin, action), read}
    end)
  end

  # The field `retry` sets the reconnection time.
  defp act(state, _origin, {:retry, time}), do: %{state | reconnection_time: time}

  # The steps "dispatch the event": the last event ID string changes first,
  # also for an event with no data. The event is a task.
  defp act(state, _origin, {:dispatch, id, nil, nil}), do: %{state | last_event_id: id}

  defp act(state, origin, {:dispatch, id, type, data}) do
    queue_task(%{state | last_event_id: id}, {:message, type, data, origin, id})
  end

  # ---------------------------------------------------------------------------
  # The steps of the processing model
  # ---------------------------------------------------------------------------

  # The steps "announce the connection".
  defp announce(state), do: queue_task(state, :open)

  # The steps "reestablish the connection". `from` is the ready state that
  # this process wrote last when the task runs. The wait starts after the
  # task that fires the event `error`. A ready state of CLOSED stops the two
  # tasks: the process stops after it.
  defp reestablish(state, from), do: queue_task(%{state | conn: :none}, {:reestablish, from})

  # The steps "queue a task": see "The tasks of the Standard" above. With no
  # event loop, the task runs at once.
  defp queue_task(%{loop: nil} = state, task), do: run_task(state, task)
  defp queue_task(state, task), do: %{state | loop: EventLoop.queue(state.loop, task)}

  # The task of "announce the connection".
  defp run_task(state, :open) do
    if transition(state, @connecting, @open) == :ok,
      do: fire(state, Web.Event.__create__("open", target: state.handle))

    state
  end

  # The task of "dispatch the event": no event when the ready state is
  # CLOSED.
  defp run_task(state, {:message, type, data, origin, id}) do
    if :atomics.get(state.ready, 1) != @closed do
      fire(
        state,
        Web.MessageEvent.__create__(type,
          data: data,
          origin: origin,
          last_event_id: id,
          target: state.handle
        )
      )
    end

    state
  end

  # The first task of "reestablish the connection", then the wait.
  defp run_task(state, {:reestablish, from}) do
    if transition(state, from, @connecting) == :ok do
      fire(state, Web.Event.__create__("error", target: state.handle))
      %{state | conn: {:waiting, :erlang.start_timer(wait(state), self(), :reconnect)}}
    else
      state
    end
  end

  # The task of "fail the connection". `from` is the ready state that this
  # process wrote last when the task runs.
  defp run_task(state, {:fail, from}) do
    if transition(state, from, @closed) == :ok,
      do: fire(state, Web.Event.__create__("error", target: state.handle))

    state
  end

  # The time of the wait: see "The wait before a new connection" above.
  defp wait(state) do
    base = max(state.reconnection_time, state.min_wait)
    backoff = base * Integer.pow(2, max(state.failures - 1, 0))
    backoff |> min(state.max_backoff) |> max(base) |> min(@max_wait)
  end

  # The task after the wait: a fetch of the request, with the header
  # `Last-Event-ID` when the last event ID string is not empty. The header
  # stays in the request of the event source, as the Standard sets it.
  defp reconnect(state) do
    if :atomics.get(state.ready, 1) == @connecting do
      state |> put_last_event_id() |> fetch()
    else
      %{state | conn: :none}
    end
  end

  defp put_last_event_id(%{last_event_id: ""} = state), do: state

  defp put_last_event_id(%{request: request, last_event_id: id} = state) do
    %{
      state
      | request: %{request | headers: Web.Headers.set(request.headers, "Last-Event-ID", id)}
    }
  end

  # The steps "fail the connection" from the ready state `from`. The event
  # source does not connect again.
  defp fail(state, from), do: queue_task(%{state | conn: :none}, {:fail, from})

  # A change of the ready state, unless it is CLOSED. `close/1` is the only
  # other writer, and it writes CLOSED.
  defp transition(state, from, to) do
    case :atomics.compare_exchange(state.ready, 1, from, to) do
      :ok -> :ok
      @closed -> :closed
    end
  end

  # The steps "fire an event" at the event source: the listeners run in
  # this process, and their requests go to its local listeners.
  defp fire(state, event) do
    _not_canceled = Dispatch.dispatch(state.handle, event, self(), trusted: true)
    :ok
  end
end
