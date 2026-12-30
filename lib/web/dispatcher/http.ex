defmodule Web.Dispatcher.HTTP do
  @moduledoc false

  # HTTP dispatcher with its own connections of HTTP/1.1 and HTTP/2, its
  # own connection pools, and zero-buffer streaming.
  @behaviour Web.Dispatcher

  # ## The process of a request
  #
  # The promise of `fetch` is a small process: the process of the request.
  # It follows the redirects, owns the socket of its connection while the
  # response comes, and holds the body. See `Web.Dispatcher.RequestProcess`
  # for the process and the body, and `Web.Dispatcher.HTTP.Exchange` for the
  # network side.
  #
  # ## Resource Timing
  #
  # The fetch starts in the process that calls `Web.fetch/2`: the start
  # time, and the timeline of its global object. The process of the request
  # records the redirects, and gives the entry of the fetch to the timeline
  # at the end of the body, before the reader gets the end, or at a network
  # error, before the promise rejects. See `Web.Internal.ResourceTiming`.
  #
  # ## The service worker
  #
  # With the setting `:service_worker`, a request goes first to the handler of
  # the setting: see `Web.Dispatcher.HTTP.ServiceWorker`, which then has the
  # place of `Exchange` in the context. The context has `:worker`, the handler
  # of the fetch, or `nil`.
  #
  # ## The HTTP cache
  #
  # With the setting `:http_cache`, a request to the network goes first to the
  # HTTP cache: see `Web.Dispatcher.HTTP.Cache`. The context has `:cache`, the
  # settings of the cache at the start of the fetch, or `nil`.

  alias Web.AsyncContext.Snapshot
  alias Web.Dispatcher.HTTP.Cache
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Dispatcher.HTTP.ServiceWorker
  alias Web.Dispatcher.RequestProcess
  alias Web.Headers
  alias Web.Internal.PromiseCell
  alias Web.Internal.Referrer
  alias Web.Internal.ResourceTiming

  @max_redirects 20
  # The header fields that a redirect to a different origin removes: the
  # credentials of the first origin, and its `Host`. See
  # `redirect_headers/2`.
  @origin_headers ["authorization", "cookie", "host", "proxy-authorization"]
  @request_body_headers [
    "content-encoding",
    "content-language",
    "content-length",
    "content-location",
    "content-type"
  ]
  @status_texts %{
    100 => "Continue",
    101 => "Switching Protocols",
    102 => "Processing",
    103 => "Early Hints",
    200 => "OK",
    201 => "Created",
    202 => "Accepted",
    203 => "Non-Authoritative Information",
    204 => "No Content",
    205 => "Reset Content",
    206 => "Partial Content",
    207 => "Multi-Status",
    208 => "Already Reported",
    226 => "IM Used",
    300 => "Multiple Choices",
    301 => "Moved Permanently",
    302 => "Found",
    303 => "See Other",
    304 => "Not Modified",
    305 => "Use Proxy",
    307 => "Temporary Redirect",
    308 => "Permanent Redirect",
    400 => "Bad Request",
    401 => "Unauthorized",
    402 => "Payment Required",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    406 => "Not Acceptable",
    407 => "Proxy Authentication Required",
    408 => "Request Timeout",
    409 => "Conflict",
    410 => "Gone",
    411 => "Length Required",
    412 => "Precondition Failed",
    413 => "Content Too Large",
    414 => "URI Too Long",
    415 => "Unsupported Media Type",
    416 => "Range Not Satisfiable",
    417 => "Expectation Failed",
    418 => "I'm a teapot",
    421 => "Misdirected Request",
    422 => "Unprocessable Content",
    423 => "Locked",
    424 => "Failed Dependency",
    425 => "Too Early",
    426 => "Upgrade Required",
    428 => "Precondition Required",
    429 => "Too Many Requests",
    431 => "Request Header Fields Too Large",
    451 => "Unavailable For Legal Reasons",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    502 => "Bad Gateway",
    503 => "Service Unavailable",
    504 => "Gateway Timeout",
    505 => "HTTP Version Not Supported",
    506 => "Variant Also Negotiates",
    507 => "Insufficient Storage",
    508 => "Loop Detected",
    510 => "Not Extended",
    511 => "Network Authentication Required"
  }

  # The bad ports of the Fetch Standard ("port blocking"), as the URL
  # parser writes a port.
  @bad_ports ~w(
    0 1 7 9 11 13 15 17 19 20 21 22 23 25 37 42 43 53 69 77 79 87 95 101 102
    103 104 109 110 111 113 115 117 119 123 135 137 139 143 161 179 389 427
    465 512 513 514 515 526 530 531 532 540 548 554 556 563 587 601 636 989
    990 993 995 1719 1720 1723 2049 3659 4045 4190 5060 5061 6000 6566 6665
    6666 6667 6668 6669 6679 6697 10080
  )

  @doc false
  # The default `User-Agent` value of the library: see
  # `Web.Application.user_agent/0`.
  @spec user_agent() :: String.t()
  def user_agent, do: Web.Application.user_agent()

  @impl true
  @spec fetch(Web.Request.t()) :: {:ok, Web.Response.t()} | {:error, any()}
  def fetch(%Web.Request{} = request) do
    case request |> __start__(& &1) |> Web.Promise.wait() do
      {:fulfilled, response} -> {:ok, response}
      {:rejected, reason} -> {:error, reason}
    end
  end

  @doc false
  # Starts the process of a request, and returns its promise: the process is
  # the promise. It settles with the response, or with `rejection.(reason)`
  # for a failure. `Web.fetch/2` gives its rules of rejection.
  @spec __start__(Web.Request.t(), (term() -> term())) :: Web.Promise.t()
  def __start__(%Web.Request{} = request, rejection) when is_function(rejection, 1) do
    timing = ResourceTiming.start(request)
    settings = %{worker: ServiceWorker.worker(), cache: Cache.settings()}

    RequestProcess.start(request, Exchange, rejection, fn request, context ->
      :ok = ResourceTiming.put(timing)
      run_request(request, 0, Map.merge(context, settings))
    end)
  end

  # ---------------------------------------------------------------------------
  # The process of the request
  # ---------------------------------------------------------------------------

  # Step 7 of "main fetch" of the Fetch Standard: a request to a bad port is
  # a network error. The check is for each URL of the request, thus also
  # for the URL of a redirect. A later step determines the referrer, also
  # for each URL.
  defp run_request(request, redirect_count, context) do
    if bad_port?(request.url),
      do: reject(context, :bad_port),
      else: request |> Referrer.determine() |> http_fetch(redirect_count, context)
  end

  # The steps "HTTP fetch". The handler of the service worker gives the
  # response, or no response: the request then goes to the network. The
  # redirects of the network do not go to the handler, and the redirects of
  # the handler do.
  defp http_fetch(request, redirect_count, %{worker: nil} = context),
    do: send_request(request, redirect_count, context)

  defp http_fetch(request, redirect_count, context) do
    request = ServiceWorker.start(request, context.worker)
    context = %{context | network: ServiceWorker}

    case await_head(context) do
      :next ->
        send_request(request, redirect_count, %{context | worker: nil})

      head ->
        :ok = ServiceWorker.cancel_body(request)
        handle_head(head, request, redirect_count, context)
    end
  end

  # The steps "HTTP-network-or-cache fetch": a response of the HTTP cache, or a
  # request on the network with the header fields that the cache gives.
  defp send_request(request, redirect_count, context) do
    case Cache.select(request, context.cache) do
      :stored ->
        stored_response(request, redirect_count, context)

      {:network, headers} ->
        context = %{context | network: Exchange}
        network_request(request, redirect_count, context, headers, false)

      {:error, reason} ->
        reject(context, reason)
    end
  end

  defp stored_response(request, redirect_count, context) do
    context = %{context | network: Cache.Stored}
    context |> await_head() |> handle_head(request, redirect_count, context)
  end

  # `new_connection?` is the "isNewConnectionFetch" of the Fetch Standard. After
  # the status 421 (Misdirected Request), the request goes again one time, on a
  # new connection. A body from a stream cannot go again: then the caller gets
  # the response 421. See `tla/Misdirected.tla`.
  defp network_request(request, redirect_count, context, headers, new_connection?) do
    case Exchange.start(request, new_connection?, headers) do
      :ok ->
        head = await_head(context)

        if not new_connection? and misdirected?(head) and repeatable?(request) do
          :ok = Exchange.close()
          request |> same_request() |> network_request(redirect_count, context, headers, true)
        else
          network_response(head, request, redirect_count, context)
        end

      {:error, reason} ->
        reject(context, reason)
    end
  end

  # The HTTP cache gets the head first: see `Web.Dispatcher.HTTP.Cache`.
  defp network_response(head, request, redirect_count, context) do
    case Cache.response(head) do
      :forward ->
        handle_head(head, request, redirect_count, context)

      :record ->
        handle_head(head, request, redirect_count, %{context | network: Cache.Recorder})

      :validated ->
        validated_response(request, redirect_count, context)
    end
  end

  # The server gave the answer 304 for a stored response.
  defp validated_response(request, redirect_count, context) do
    case await_end(context) do
      :ok ->
        :stored = Cache.validated()
        stored_response(request, redirect_count, context)

      {:error, reason} ->
        reject(context, reason)

      :aborted ->
        abort_request(context)
    end
  end

  defp misdirected?({:head, _kind, 421, _headers, _location, _protocol}), do: true
  defp misdirected?(_head), do: false

  # "request's body is null, or request's body's source is non-null".
  defp repeatable?(request), do: is_nil(request.body) or not is_nil(request.body_source)

  @doc false
  # "Should request be blocked due to a bad port": the URL of the request
  # has an HTTP(S) scheme, and its port is in the list of bad ports. A URL
  # with the default port of its scheme has no port. The opening handshake
  # of a WebSocket is a fetch also: `Web.Internal.WebSocket.Connection`
  # uses the same check for a `ws:` or `wss:` URL.
  @spec bad_port?(Web.URL.t() | term()) :: boolean()
  def bad_port?(%Web.URL{port: port}), do: port in @bad_ports
  # A request that is not correct fails in `Exchange.start/1`.
  def bad_port?(_url), do: false

  # A network error: the entry of the fetch has the opaque timing info.
  defp reject(context, reason) do
    :ok = ResourceTiming.report_error()
    RequestProcess.reject(context, reason)
  end

  defp resolve(context, response), do: RequestProcess.resolve(context, response)
  defp next_event(context, timeout), do: RequestProcess.next_event(context, timeout)

  # ---------------------------------------------------------------------------
  # The head of the response
  # ---------------------------------------------------------------------------

  defp await_head(context) do
    case next_event(context, :infinity) do
      {:head, _kind, _status, _headers, _location, _protocol} = head -> head
      :next -> :next
      {:error, reason} -> {:error, reason}
      {:aborted, _reason} -> :aborted
      {:owner_down, _reason} -> :owner_down
      _promise_network_or_other_message -> await_head(context)
    end
  end

  # "If response's status is 407": a fetch of the library has no
  # traversable for user prompts, thus the response is a network error, as
  # the Fetch Standard specifies. The connection of the response closes. This
  # is a step of "HTTP-network-or-cache fetch": it does not apply to a
  # response of the service worker.
  defp handle_head({:head, _kind, 407, _headers, _location, protocol}, _request, _count, context)
       when is_atom(protocol) do
    :ok = Exchange.close()
    reject(context, {:proxy, {:status, 407}})
  end

  # The end of the body gives the entry of the fetch: see `report/2`.
  defp handle_head({:head, :body, status, headers, _location, protocol}, request, count, context) do
    head = {request, count, status, headers, protocol}
    context = Map.put(context, :report, fn -> report(status, headers, context) end)
    RequestProcess.hold_body(context, request, &response(head, &1))
  end

  defp handle_head({:head, :null, status, headers, _location, protocol}, request, count, context) do
    case await_end(context) do
      :ok ->
        :ok = report(status, headers, context)
        resolve(context, response({request, count, status, headers, protocol}, nil))

      {:error, reason} ->
        reject(context, RequestProcess.body_error(reason))

      :aborted ->
        abort_request(context)
    end
  end

  defp handle_head({:head, :discard, status, headers, location, _p}, request, count, context) do
    case await_end(context) do
      :aborted ->
        abort_request(context)

      # The end of the body of the redirect, or the connection closed for a
      # large body: the redirect continues.
      _done_or_error ->
        case follow_redirect(request, status, location, count) do
          {:ok, next_request} ->
            :ok = ResourceTiming.redirect()
            policy = Referrer.policy_on_redirect(headers, request.referrer_policy)
            run_request(%{next_request | referrer_policy: policy}, count + 1, context)

          {:error, reason} ->
            reject(context, reason)
        end
    end
  end

  # The connection closed at the head already.
  defp handle_head({:head, :redirect_error, _status, _headers, _location, _p}, _r, _c, context),
    do: reject(context, :redirect_error)

  # The promise keeps the place of an exception of the service worker.
  defp handle_head({:error, {:service_worker, {reason, stack}}}, _request, _count, context)
       when is_list(stack) do
    :ok = PromiseCell.put_stack(stack)
    reject(context, {:service_worker, reason})
  end

  defp handle_head({:error, reason}, _request, _count, context), do: reject(context, reason)
  defp handle_head(:aborted, _request, _count, context), do: abort_request(context)

  # A pending promise stops when its owner stops, and its work stops.
  defp handle_head(:owner_down, _request, _count, context),
    do: RequestProcess.stop_request(context)

  # An abort before the response: the fetch gives a network error, and its
  # entry, as the Fetch Standard specifies.
  defp abort_request(context) do
    :ok = ResourceTiming.report_error()
    RequestProcess.abort_request(context)
  end

  # The steps "processResponseEndOfBody" and the report timing steps, with
  # the status and the headers of the final response.
  defp report(status, headers, context),
    do: ResourceTiming.report(status, headers, context.network.timing())

  # The end of a body that the process does not give: a response with no
  # body, or the body of a redirect.
  defp await_end(context) do
    case next_event(context, :infinity) do
      :done -> finish(context)
      {:error, reason} -> {:error, reason}
      {:aborted, _reason} -> :aborted
      {:owner_down, _reason} -> RequestProcess.stop_request(context)
      _promise_network_or_other_message -> await_end(context)
    end
  end

  defp finish(context) do
    _ok = context.network.finish()
    :ok
  end

  # A response of the service worker. A response that the handler made has no
  # URL: it gets the URL of the request. The other steps of "main fetch" make
  # a response of the type "basic" from it, as for the network.
  defp response({request, redirect_count, _status, _headers, %Web.Response{} = response}, body) do
    made? = response.url == ""

    Web.Response.__network__(
      status: response.status,
      status_text: response.status_text,
      headers: response.headers,
      body: body,
      url: if(made?, do: url_without_fragment(request.url), else: response.url),
      redirected: if(made?, do: redirect_count > 0, else: response.redirected),
      snapshot: Snapshot.new()
    )
  end

  defp response({request, redirect_count, status, headers, protocol}, body) do
    Web.Response.__network__(
      status: status,
      status_text: status_text(status, protocol),
      headers: Headers.__network__(headers),
      body: body,
      url: url_without_fragment(request.url),
      redirected: redirect_count > 0,
      snapshot: Snapshot.new()
    )
  end

  # The getter `url` of a response gives its URL with no fragment.
  defp url_without_fragment(url), do: url |> Web.URL.hash("") |> Web.URL.href()

  @doc false
  # The status text of a response. The HTTP client does not give the reason
  # phrase of an HTTP/1.1 response, thus the text comes from a table of the
  # usual phrases. An HTTP/2 response has no reason phrase, and its status
  # text is the empty string, as the Fetch Standard specifies.
  @spec status_text(non_neg_integer(), :http1 | :http2) :: String.t()
  def status_text(status, :http1), do: Map.get(@status_texts, status, "")
  def status_text(_status, :http2), do: ""

  # ---------------------------------------------------------------------------
  # Redirects: the "HTTP-redirect fetch" procedure of the Fetch Standard
  # ---------------------------------------------------------------------------

  # Step 5 of "HTTP-redirect fetch": two `Location` fields give the
  # location URL failure, and failure is a network error.
  defp follow_redirect(_request, _status, :failure, _redirect_count),
    do: {:error, :redirect_invalid_location}

  defp follow_redirect(_request, _status, _location, redirect_count)
       when redirect_count >= @max_redirects do
    {:error, :too_many_redirects}
  end

  defp follow_redirect(request, status, location, _redirect_count) do
    with {:ok, next_url} <- redirect_url(request.url, location) do
      redirect_request(request, status, next_url)
    end
  end

  # The location is relative to the URL of the request. In the Standard, a
  # location with no fragment gets the fragment of the request. That step has
  # no effect here: a request sends no fragment, and the URL of a response has
  # no fragment.
  #
  # A location with credentials (a user name or a password) is a network
  # error. The Fetch Standard gives this error for a request with the mode
  # "cors" to a different origin. The library has no such mode, and a
  # `Web.Request` cannot have a URL with credentials. Thus the error applies
  # to each redirect, as for a request of `Web.fetch/2`.
  defp redirect_url(request_url, location) do
    next_url = Web.URL.new(location_text(location), Web.URL.href(request_url))

    cond do
      Web.URL.protocol(next_url) not in ["http:", "https:"] ->
        {:error, :redirect_unsupported_scheme}

      next_url.username != "" or next_url.password != "" ->
        {:error, :redirect_credentials}

      true ->
        {:ok, next_url}
    end
  rescue
    Web.TypeError -> {:error, :redirect_invalid_location}
  end

  # The Fetch Standard does not tell how to decode a location that is not
  # UTF-8 (whatwg/fetch#883). Here each byte that is not ASCII gets its
  # percent-encoding, as in the browsers and in a tentative test of WPT. The
  # URL parser gives a location in UTF-8 the same percent-encoding.
  defp location_text(location) do
    if String.valid?(location),
      do: location,
      else: for(<<byte <- location>>, into: "", do: escape(byte))
  end

  defp escape(byte) when byte < 0x80, do: <<byte>>
  defp escape(byte), do: "%" <> Base.encode16(<<byte>>)

  defp redirect_request(request, status, next_url) do
    headers = redirect_headers(request, next_url)

    cond do
      # Step 11 of "HTTP-redirect fetch" comes before step 12: a body from a
      # stream cannot be sent a second time, thus a redirect that is not 303
      # is a network error, also when the method becomes GET (301 and 302
      # for POST).
      status != 303 and not repeatable?(request) ->
        {:error, :redirect_stream_body}

      method_becomes_get?(status, request.method) ->
        {:ok, next_request(request, next_url, "GET", drop_body_headers(headers), nil)}

      is_nil(request.body) ->
        {:ok, next_request(request, next_url, request.method, headers, nil)}

      true ->
        {:ok, next_request(request, next_url, request.method, headers, request.body_source)}
    end
  end

  defp method_becomes_get?(status, "POST") when status in [301, 302], do: true
  defp method_becomes_get?(303, method), do: method not in ["GET", "HEAD"]
  defp method_becomes_get?(_status, _method), do: false

  # A redirect to a different origin must not get the credentials of the
  # first origin. A `Host` of the caller is for the first origin also: the
  # request to the new origin gets the host of its URL, as in undici.
  defp redirect_headers(request, next_url) do
    if Web.URL.origin(request.url) == Web.URL.origin(next_url) do
      request.headers
    else
      Enum.reduce(@origin_headers, request.headers, &Web.Headers.delete(&2, &1))
    end
  end

  defp drop_body_headers(headers) do
    Enum.reduce(@request_body_headers, headers, &Web.Headers.delete(&2, &1))
  end

  # The first attempt read the body: the body comes from its source again.
  defp same_request(%{body: nil} = request), do: request

  defp same_request(request),
    do: next_request(request, request.url, request.method, request.headers, request.body_source)

  defp next_request(request, next_url, method, headers, body) do
    next =
      Web.Request.new(
        next_url,
        request.options
        |> Keyword.put(:method, method)
        |> Keyword.put(:body, body)
        |> Keyword.put(:referrer, request.referrer)
      )

    # The header list of the request stays, with the names in their case.
    # The policy can come from a redirect.
    %{
      next
      | headers: headers,
        dispatcher: request.dispatcher,
        referrer_policy: request.referrer_policy
    }
  end
end
