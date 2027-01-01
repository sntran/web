defmodule Web.Dispatcher.HTTP.ServiceWorker do
  @moduledoc false

  # The handler of the setting `:service_worker`, between a request of
  # `Web.fetch/2` and the network: step 3 of "HTTP fetch" of the Fetch
  # Standard, and "Handle Fetch" of the Service Workers Standard.
  #
  # The module takes the place of `Web.Dispatcher.HTTP.Exchange` in the process
  # of the request: it has the same callbacks and the same events of the
  # response. The process of the request is the process C of
  # `Web.Internal.FetchEvent`, which runs the handler. See
  # `tla/ServerExchange.tla`.
  #
  # The events are `{:head, kind, status, headers, location, response}`, with
  # the response of the handler (with no body) in the place of the protocol,
  # `{:data, piece}`, `:done`, and `{:error, reason}`. When the handler gives
  # `nil`, the event is `:next`: the request goes to the network.
  #
  # The process reads the next chunk of the body only while it has fewer than
  # 64 KiB that no reader took. This is the backpressure: see `credit/1`.
  #
  # ## The requests of the handler
  #
  # A `Web.fetch/2` of the code of the handler goes to the network: the
  # Standard gives a request of a service worker the service-workers mode
  # "none". The list `$callers` tells that code: the list of the handler
  # process has the supervisor of the library. A `Task`, a promise, a stream,
  # and an event source of that code have the same list. Thus the check needs no
  # process that is alive, and no message.

  @behaviour Web.Dispatcher.RequestProcess

  alias Web.AbortSignal
  alias Web.DOMException
  alias Web.Headers
  alias Web.Internal.FetchEvent
  alias Web.Internal.ResourceTiming
  alias Web.ReadableStream

  @state {__MODULE__, :state}

  @redirect_statuses [301, 302, 303, 307, 308]
  @null_body_statuses [101, 103, 204, 205, 304]

  # The bytes that the process keeps for a reader that does not read.
  @high_water_mark 65_536

  # The body of the response does not come from the network: the connection
  # timing info is null, and the sizes are 0.
  @timing %{
    connection: nil,
    request_start: 0.0,
    first_interim_start: 0.0,
    final_response_start: 0.0,
    encoded_size: 0,
    decoded_size: 0,
    codings: []
  }

  @typedoc "The handler, and the list `$callers` of the process that called `fetch`."
  @type worker :: {module() | function(), [pid()]}

  @doc """
  The handler for a request of the calling process, or `nil`: the application
  has no setting, or the code of the handler makes the request.
  """
  @spec worker() :: worker() | nil
  def worker do
    if handler = Web.Application.service_worker() do
      callers = FetchEvent.callers()
      if not FetchEvent.worker?(callers), do: {handler, callers}
    end
  end

  @doc """
  Gives the request to the handler. Returns the request for the network: the
  handler gets a clone. The function runs in the process of the request.
  """
  @spec start(Web.Request.t(), worker()) :: Web.Request.t()
  def start(%Web.Request{} = request, {handler, callers}) do
    {request, clone} = clone(request)
    time = ResourceTiming.now()

    event =
      FetchEvent.start(%{
        handler: handler,
        request: fn signal, _keeper -> worker_request(clone, signal) end,
        info: %{client_id: client(callers)},
        head: &%{&1 | body: nil},
        # A service worker has its own agent: it does not see the variables of
        # `Web.AsyncContext` of its client.
        context: FetchEvent.worker_context({callers, Logger.metadata(), %{}})
      })

    Process.put(@state, %{
      # `nil` after the end of the exchange.
      event: event,
      request: request,
      time: time,
      # The events that the process did not take.
      events: [],
      # The bytes of the body that did not leave the process.
      inflight: 0,
      # TRUE when the process used a chunk, and did not read the next one.
      waiting?: false
    })

    request
  end

  # The client of the request: the first process of the list of callers. The
  # other ones do its work, for example a `Task` or a promise.
  defp client(callers), do: List.last(callers)

  # A clone of a stream body has a process. Its owner is the process of the
  # request, not the owner of the promise: a handler that does not read the
  # body leaves no process in a caller that lives long.
  defp clone(request) do
    owner = Web.Promise.owner()
    Web.Promise.put_owner(self())
    result = Web.Request.clone(request)
    Web.Promise.put_owner(owner)
    result
  end

  # The request for the handler, with the header `Accept` of the steps
  # "fetch": see `Web.Dispatcher.HTTP.Exchange`. The network adds the other
  # headers. The signal of the request is the signal of the event.
  defp worker_request(request, signal) do
    headers = request.headers |> Headers.__put_new__("Accept", "*/*") |> Headers.__immutable__()

    %{
      request
      | headers: headers,
        signal: signal,
        options: Keyword.put(request.options, :signal, signal),
        snapshot: nil
    }
  end

  @doc """
  The request did not go to the network: the steps "cancel request's body's
  stream".
  """
  @spec cancel_body(Web.Request.t()) :: :ok
  def cancel_body(%Web.Request{body: nil}), do: :ok

  def cancel_body(%Web.Request{body: body}) do
    case ReadableStream.cancel(body) do
      %Web.Promise{pid: nil} -> :ok
      promise -> Web.Promise.__forget__(promise)
    end
  end

  @doc "The parts of the fetch timing info: see `Web.Internal.ResourceTiming`."
  @spec timing() :: ResourceTiming.network()
  def timing, do: @timing

  # ---------------------------------------------------------------------------
  # The callbacks of `Web.Dispatcher.RequestProcess`
  # ---------------------------------------------------------------------------

  @impl true
  def next do
    case Process.get(@state) do
      %{events: [event | events]} = s ->
        Process.put(@state, %{s | events: events})
        {:ok, event}

      _no_event ->
        :none
    end
  end

  @impl true
  def handle(message) do
    case Process.get(@state) do
      %{event: %{} = event} = s -> take(message, event, s)
      _ended -> :unknown
    end
  end

  # A handler has no time limit, as in the Standard: use
  # `Web.AbortSignal.timeout/1`.
  @impl true
  def wait_time, do: :infinity

  @impl true
  def credit(bytes) do
    s = Process.get(@state)
    read_body(%{s | inflight: s.inflight - bytes})
  end

  @impl true
  def read, do: :ok

  # The exchange ended before the event `:done`.
  @impl true
  def finish, do: :ok

  # The signal of the handler aborts with the reason of the fetch: "abort the
  # fetch() call", or the reader stopped before the end of the body.
  @impl true
  def close do
    s = Process.get(@state)
    signal = s.request.signal

    reason =
      if AbortSignal.aborted?(signal),
        do: AbortSignal.reason(signal),
        else: DOMException.abort_error()

    end_exchange(s, {:abort, reason}, [])
  end

  # ---------------------------------------------------------------------------
  # The messages of the handler
  # ---------------------------------------------------------------------------

  defp take(message, %{exchange: exchange, h_monitor: h_monitor, read: read} = event, s) do
    case message do
      {[:alias | ^read], reply} -> event |> FetchEvent.chunk(reply) |> take_body(s)
      {^exchange, :head, response, body} -> take_head(s, response, body)
      {^exchange, :next} -> end_exchange(s, nil, [:next])
      {^exchange, :failure, kind, reason, stack} -> fail(s, failure(kind, reason, stack))
      {:DOWN, ^h_monitor, :process, _pid, reason} -> fail(s, reason)
      {:DOWN, ^read, :process, _pid, reason} -> fail(s, FetchEvent.body_stopped(reason))
      _other -> :unknown
    end
  end

  # A handler that fails before the response: the reason is a pair of the
  # exception that `rescue` gives, or the value of a throw or an exit, and the
  # stacktrace. The body of a response is a stream: its error is an exception
  # already.
  defp failure(kind, reason, stack), do: {Exception.normalize(kind, reason, stack), stack}

  defp fail(s, reason), do: end_exchange(s, abort(), [{:error, {:service_worker, reason}}])

  defp abort, do: {:abort, DOMException.abort_error()}

  # The end of the exchange, with the last events. The process of the handler
  # stays for the promises of the event.
  defp end_exchange(%{event: nil} = s, _abort, events), do: put_events(s, events)

  defp end_exchange(s, abort, events) do
    :ok = FetchEvent.stop(s.event, abort)
    put_events(%{s | event: nil}, events)
  end

  defp put_events(s, events) do
    Process.put(@state, %{s | events: s.events ++ events})
    :handled
  end

  defp take_body(result, s) do
    case result do
      {:chunk, data, event} -> take_chunk(%{s | event: event}, IO.iodata_to_binary(data))
      {:end, event} -> end_exchange(%{s | event: event}, nil, [:done])
      {:error, reason, event} -> fail(%{s | event: event}, reason)
    end
  end

  defp take_chunk(s, piece) do
    read_body(%{
      s
      | events: s.events ++ [{:data, piece}],
        inflight: s.inflight + byte_size(piece),
        waiting?: true
    })
  end

  # The next chunk, only when the process has room for it.
  defp read_body(%{waiting?: true, event: %{} = event, inflight: inflight} = s)
       when inflight < @high_water_mark do
    Process.put(@state, %{s | event: FetchEvent.read_next(event), waiting?: false})
    :handled
  end

  defp read_body(s) do
    Process.put(@state, s)
    :handled
  end

  # The steps of "HTTP fetch" for the response of a service worker.
  defp take_head(%{request: request} = s, response, body) do
    :ok = ResourceTiming.worker_start(s.time)
    location = location(response)
    kind = kind(request, response, body, location)
    head = {:head, kind, response.status, Headers.to_list(response.headers), location, response}

    case {kind, body} do
      # "request's redirect mode is not "follow" and response's URL list has
      # more than one item": a network error.
      {:redirected, _body} ->
        end_exchange(s, abort(), [{:error, :service_worker_redirected}])

      {:body, {:stream, reader}} ->
        put_events(%{s | event: FetchEvent.read_body(s.event, reader)}, [head])

      {:body, {:bytes, bytes}} when bytes != "" ->
        end_exchange(s, nil, [head, {:data, bytes}, :done])

      # A body that no process gets: the handler cancels its stream.
      _no_bytes ->
        end_exchange(s, nil, [head, :done])
    end
  end

  # The kinds of `Web.Dispatcher.HTTP.Exchange`, and `:redirected`.
  defp kind(%{redirect: redirect}, %{redirected: true}, _body, _location)
       when redirect != "follow",
       do: :redirected

  defp kind(%{redirect: "error"}, %{status: status}, _body, _location)
       when status in @redirect_statuses,
       do: :redirect_error

  defp kind(%{redirect: "follow"}, %{status: status}, _body, location)
       when status in @redirect_statuses and location != nil,
       do: :discard

  defp kind(%{method: method}, %{status: status}, body, _location)
       when method == "HEAD" or status in @null_body_statuses or body == {:bytes, nil},
       do: :null

  defp kind(_request, _response, _body, _location), do: :body

  # The steps "location URL": the base URL is the URL of the response. A
  # response that the handler made has no URL, thus its location must be an
  # absolute URL, as `Web.Response.redirect/2` gives.
  defp location(response) do
    with location when is_binary(location) <- Headers.get(response.headers, "location") do
      base = if response.url != "", do: response.url

      case Web.URL.parse(location, base) do
        nil -> :failure
        url -> Web.URL.href(url)
      end
    end
  end
end
