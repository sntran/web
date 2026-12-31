defmodule Web.Dispatcher.HTTP.Cache do
  @moduledoc false

  # The HTTP cache of the steps "HTTP-network-or-cache fetch" of the Fetch
  # Standard, with the setting `:http_cache`. The rules of RFC 9111 are in
  # `Web.Internal.HTTPCache.Rules`, and the responses are in
  # `Web.Internal.HTTPCache.Store`.
  #
  # The functions run in the process of the request:
  #
  #   * `select/2` finds a stored response, and tells if it answers the request.
  #     Then `Web.Dispatcher.HTTP.Cache.Stored` has the place of
  #     `Web.Dispatcher.HTTP.Exchange` in the context: it has the same callbacks
  #     and the same events;
  #   * else the request goes to the network, with the header fields that
  #     `select/2` gives: a stored response adds its validators;
  #   * `response/1` gets the head of the response of the network. For a
  #     response that the cache stores, `Web.Dispatcher.HTTP.Cache.Recorder` has
  #     the place of the exchange: it keeps the body. After an answer 304,
  #     `validated/0` gives the stored response.
  #
  # The state is a plan in the process dictionary: `nil` when the cache has no
  # part in the request, `{:unsafe, url}` for a request such as POST, or a map:
  # see `plan/3`.
  #
  # ## What the cache does not do
  #
  # The cache has only full responses of GET requests. A request with `Range`
  # goes to the network, and its response goes to the caller only. HTTP permits
  # it: a cache is optional. With the mode "only-if-cached", such a request has
  # no stored response, and does not go to the network.
  #
  # ## The refresh
  #
  # A response that is in the time of `stale-while-revalidate` answers the
  # request, and a process in the background validates it. This process has no
  # owner: the fetch that started it ends before.

  alias Web.Dispatcher.HTTP.Cache.Recorder
  alias Web.Dispatcher.HTTP.Cache.Stored
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Headers
  alias Web.Internal.HTTPCache.Rules
  alias Web.Internal.HTTPCache.Store
  alias Web.Internal.ResourceTiming
  alias Web.URL

  @plan {__MODULE__, :plan}

  @conditional_headers ~w(if-modified-since if-none-match if-unmodified-since if-match if-range)

  # The safe methods of RFC 9110, section 9.2.1. `fetch` refuses TRACE.
  @safe_methods ["GET", "HEAD", "OPTIONS"]

  # The time in milliseconds after which a refresh stops, and the message of its
  # timer: a server can send a body with no end, and no process can abort the
  # refresh.
  @refresh_limit 300_000
  @limit {__MODULE__, :limit}

  @typedoc "The kind of the cache, and its quota."
  @type settings :: {Rules.kind(), pos_integer() | :infinity}

  @doc "The settings of the cache, or `nil` with no cache."
  @spec settings() :: settings() | nil
  def settings do
    if kind = Web.Application.http_cache(), do: {kind, Web.Application.http_cache_quota()}
  end

  # ---------------------------------------------------------------------------
  # The request
  # ---------------------------------------------------------------------------

  @doc """
  The steps "HTTP-network-or-cache fetch" up to the request on the network:

    * `:stored`: a stored response answers the request;
    * `{:network, headers}`: the request goes to the network with `headers`.
      `nil` is for the header fields of `Web.Dispatcher.HTTP.Exchange`;
    * `{:error, reason}`: a network error.
  """
  @spec select(Web.Request.t(), settings() | nil) ::
          :stored | {:network, Headers.t() | nil} | {:error, term()}
  def select(%{url: %URL{}} = request, {_kind, _quota} = settings) do
    mode = mode(request)

    cond do
      request.method in ["GET", "HEAD"] and mode != "no-store" and
          not Headers.__has_lower__(request.headers, "range") ->
        directives = Rules.request_directives(request.headers)
        plan = plan(request, settings, directives)
        found = if reads?(plan, mode), do: find(plan)
        found |> use(mode, directives) |> answer(found, plan)

      mode == "only-if-cached" ->
        {:error, :not_cached}

      true ->
        network(if(request.method not in @safe_methods, do: {:unsafe, request.url}), nil)
    end
  end

  # With no cache, there is no stored response: "If httpRequest's cache mode is
  # "only-if-cached", then return a network error". The Standard changes the mode
  # to "no-store" only for a request with no partition key, which is not the
  # case here.
  def select(%{cache: "only-if-cached"}, _settings), do: {:error, :not_cached}

  # A request with no URL fails in the exchange.
  def select(_request, _settings), do: network(nil, nil)

  defp network(plan, headers) do
    Process.put(@plan, plan)
    {:network, headers}
  end

  # "If httpRequest's cache mode is "default" and httpRequest's header list
  # contains `If-Modified-Since`, ..., then set httpRequest's cache mode to
  # "no-store"."
  defp mode(%{cache: "default"} = request),
    do: if(conditional?(request), do: "no-store", else: "default")

  defp mode(request), do: request.cache

  defp conditional?(request),
    do: Enum.any?(@conditional_headers, &Headers.__has_lower__(request.headers, &1))

  # The time of the request is before the look-up: see "The sequence of the
  # responses" in `Web.Internal.HTTPCache.Store`.
  defp plan(request, {kind, quota}, directives) do
    %{
      request: request,
      kind: kind,
      quota: quota,
      requested: System.monotonic_time(),
      url: URL.href(URL.hash(request.url, "")),
      identity: Rules.identity(kind, request.headers),
      # All the header fields of the request, for `Vary`.
      sent: Exchange.request_headers(request, nil),
      # The caller permits the store of the response.
      store?: not Map.has_key?(directives, "no-store"),
      # The stored response that the request validates, with its identifier.
      found: nil,
      # The header fields and the times of the answer 304.
      answer: nil
    }
  end

  defp key(plan), do: {plan.url, plan.identity}

  # The modes that take each stored response, also a stale one, and those that
  # do not read the cache. With `no-cache`, the validators of the caller are for
  # a response that the caller has: the answer 304 goes to the caller.
  defp reads?(_plan, mode) when mode in ["force-cache", "only-if-cached"], do: true
  defp reads?(_plan, "reload"), do: false
  defp reads?(plan, "no-cache"), do: plan.store? and not conditional?(plan.request)
  defp reads?(plan, "default"), do: plan.store?

  # A redirect whose body the cache does not have is no answer for a caller that
  # gets the redirect itself.
  defp find(%{request: request} = plan) do
    case Store.find(key(plan), &Rules.digest(&1, plan.sent)) do
      {_id, %{body: :unknown}} when request.redirect == "manual" -> nil
      found -> found
    end
  end

  # The use of the stored response, or of no stored response, for the mode.
  defp use(nil, "only-if-cached", _directives), do: {:error, :not_cached}
  defp use(nil, _mode, %{"only-if-cached" => _argument}), do: :gateway_timeout
  defp use(nil, _mode, _directives), do: :network
  defp use(_found, mode, _directives) when mode in ["force-cache", "only-if-cached"], do: :use
  defp use(_found, "no-cache", _directives), do: :validate

  defp use({_id, item}, "default", directives) do
    case Rules.decide(item, directives, System.monotonic_time()) do
      :validate when is_map_key(directives, "only-if-cached") -> :gateway_timeout
      use -> use
    end
  end

  defp answer(:network, _found, plan), do: network(plan, plan.sent)

  defp answer(:use, {id, item}, plan) do
    now = System.monotonic_time()
    :ok = Store.used(id)
    Stored.start(plan.request, item, Rules.aged_fields(item, now), timing(item, "local"))
  end

  defp answer(:refresh, found, plan) do
    _pid = spawn(fn -> refresh(found, plan) end)
    answer(:use, found, plan)
  end

  # The response to a HEAD request has no body, and a stored one can go away
  # before the answer: the request has no validators.
  defp answer(:validate, _found, %{request: %{method: "HEAD"}} = plan),
    do: network(plan, plan.sent)

  defp answer(:validate, {_id, item} = found, plan) do
    validators = Rules.validators(item)

    headers =
      Enum.reduce(validators, plan.sent, fn {name, value}, headers ->
        Headers.__put_new__(headers, name, value)
      end)

    network(%{plan | found: if(validators != [], do: found)}, headers)
  end

  # RFC 9111, section 5.2.1.7: "respond with a 504 (Gateway Timeout) status
  # code". It is for the directive of `Cache-Control`; for the cache mode, the
  # Fetch Standard specifies a network error.
  defp answer(:gateway_timeout, _found, plan) do
    item = %{status: 504, protocol: :http1, body: "", encoded_size: 0, headers: []}
    Stored.start(plan.request, item, [], timing(item, "local"))
  end

  defp answer({:error, reason}, _found, _plan), do: {:error, reason}

  # ---------------------------------------------------------------------------
  # The response of the network
  # ---------------------------------------------------------------------------

  @doc """
  The head of the response of the network. Tells the next step:

    * `:forward`: the caller gets the response of the exchange;
    * `:record`: the caller gets the response of the recorder;
    * `:validated`: the server gave the answer 304. After its end, `validated/0`
      gives the stored response.
  """
  @spec response(term()) :: :forward | :record | :validated
  def response({:head, kind, status, fields, _location, protocol}),
    do: respond(Process.get(@plan), kind, {status, fields, protocol})

  def response(_no_response), do: :forward

  # Section 4.4: a response that is not an error, to an unsafe request. The
  # stored responses go away before the caller gets the response.
  defp respond({:unsafe, url}, _kind, {status, fields, _protocol}) when status in 200..399 do
    :ok = Store.invalidate([URL.href(URL.hash(url, "")) | changed_urls(url, fields)])
    :forward
  end

  defp respond(%{found: {_id, _item}} = plan, _kind, {304, fields, _protocol}) do
    Process.put(@plan, %{plan | answer: {fields, times(plan)}})
    :validated
  end

  # The directive `no-store` of the caller prohibits the store.
  defp respond(%{store?: true} = plan, kind, response) do
    if plan.request.method == "HEAD",
      do: head_response(plan, response),
      else: get_response(plan, kind, response)
  end

  defp respond(_plan, _kind, _response), do: :forward

  defp get_response(plan, kind, response) do
    case Rules.store(plan.kind, plan.request.headers, plan.sent, response, times(plan)) do
      nil ->
        outdate(plan, find_stored(plan), response)
        :forward

      # The exchange does not give the body of the redirect.
      item when kind == :discard ->
        :ok = Store.put(key(plan), %{item | body: :unknown}, plan.quota)
        :forward

      item ->
        :ok = Recorder.start(key(plan), item, plan.quota)
        :record
    end
  end

  # Section 4.3.5: "Freshening Responses with HEAD".
  defp head_response(plan, {status, fields, _protocol} = response) do
    with {id, item} <- find_stored(plan),
         {:same, true} <- {:same, status == 200 and Rules.same_representation?(item, fields)},
         {:later, true} <- {:later, plan.requested > item.received} do
      freshen(plan, id, item, fields, times(plan))
    else
      {:same, false} -> outdate(plan, :found, response)
      _nothing_to_do -> :ok
    end

    :forward
  end

  defp find_stored(plan), do: Store.find(key(plan), &Rules.digest(&1, plan.sent))

  # The resource has a new state that the cache does not store: the old one must
  # not come after it. An error of the server or of the client tells nothing
  # about the resource, other than 404 and 410. An answer 304 for a validator of
  # the caller tells of no new state.
  defp outdate(plan, found, {status, _fields, _protocol})
       when found != nil and status != 304 and (status in 200..399 or status in [404, 410]),
       do: Store.invalidate([plan.url])

  defp outdate(_plan, _found, _response), do: :ok

  # The URLs in `Location` and `Content-Location` of the same origin. A
  # different origin must not remove the responses of this one.
  defp changed_urls(url, fields) do
    for name <- ["location", "content-location"],
        value <- Rules.values(fields, name),
        changed = String.valid?(value) && URL.parse(value, URL.href(url)),
        URL.origin(changed) == URL.origin(url),
        do: URL.href(URL.hash(changed, ""))
  end

  defp times(plan) do
    %{
      requested: plan.requested,
      received: System.monotonic_time(),
      clock: System.os_time(:second)
    }
  end

  @doc """
  After the end of the answer 304: the stored response, with the new header
  fields, answers the request.
  """
  @spec validated() :: :stored
  def validated do
    %{found: {id, item}, answer: {fields, times}} = plan = Process.get(@plan)
    item = freshen(plan, id, item, fields, times)
    timing = Map.merge(Exchange.timing(), body_info(item, "validated"))
    Stored.start(plan.request, item, item.headers, timing)
  end

  defp freshen(plan, id, item, fields, times) do
    case Rules.freshen(item, plan.kind, plan.request.headers, plan.sent, fields, times) do
      {:keep, item} ->
        :ok = Store.update(id, item, plan.quota)
        item

      {:drop, item} ->
        :ok = Store.invalidate([plan.url])
        item
    end
  end

  # ---------------------------------------------------------------------------
  # Resource Timing
  # ---------------------------------------------------------------------------

  # A response with no request on the network has no connection timing info.
  @spec timing(map(), String.t()) :: ResourceTiming.network()
  defp timing(item, state) do
    Map.merge(
      %{
        connection: nil,
        request_start: 0.0,
        first_interim_start: 0.0,
        final_response_start: 0.0
      },
      body_info(item, state)
    )
  end

  # The response body info is a part of the stored response.
  defp body_info(item, state) do
    %{
      encoded_size: item.encoded_size,
      decoded_size: if(item.body == :unknown, do: 0, else: byte_size(item.body)),
      codings: Rules.values(item.headers, "content-encoding"),
      cache: state
    }
  end

  # ---------------------------------------------------------------------------
  # The refresh
  # ---------------------------------------------------------------------------

  # "Let revalidateRequest be a clone of request. Set revalidateRequest's cache
  # mode to "no-cache"." A redirect is a response as each other one here. The
  # process ends with no message to a different process.
  defp refresh({id, _item} = found, plan) do
    if Store.claim(id) do
      request = %{
        plan.request
        | method: "GET",
          redirect: "manual",
          options: Keyword.put(plan.request.options, :redirect, "manual")
      }

      plan = %{plan | request: request, requested: System.monotonic_time()}
      {:network, headers} = answer(:validate, found, plan)
      _timer = Process.send_after(self(), @limit, @refresh_limit)
      with :ok <- Exchange.start(request, false, headers), do: refreshed(next_event(Exchange))
    end
  end

  defp refreshed({:head, _kind, _status, _fields, _location, _protocol} = head) do
    case response(head) do
      :record ->
        drain(Recorder)

      :validated ->
        if drain(Exchange) == :done, do: validated()

      :forward ->
        Exchange.close()
    end
  end

  defp refreshed({:error, _reason}), do: :ok
  defp refreshed(:limit), do: Exchange.close()

  # The refresh uses each piece at once. It stops when the body is too large for
  # the store. The result is `:done` after a complete response only.
  defp drain(network) do
    :ok = network.read()

    case next_event(network) do
      {:data, piece} ->
        network.credit(byte_size(piece))
        if Recorder.active?(), do: drain(network), else: network.close()

      :done ->
        :ok = network.finish()
        :done

      {:error, _reason} = error ->
        error

      :limit ->
        network.close()
    end
  end

  # The next event of the network, or `:limit`. As in
  # `Web.Dispatcher.RequestProcess`, the process examines the time limits before
  # each wait.
  defp next_event(network) do
    case network.next() do
      {:ok, event} -> event
      :none -> wait(network, network.wait_time())
    end
  end

  defp wait(network, 0) do
    network.expire()
    next_event(network)
  end

  defp wait(network, time) do
    receive do
      @limit ->
        :limit

      message ->
        network.handle(message)
        next_event(network)
    after
      time -> next_event(network)
    end
  end
end
