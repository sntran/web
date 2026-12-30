defmodule Web.Cache do
  @moduledoc """
  A list of requests and their responses that your code fills and reads, as
  the interface `Cache` of the Service Workers Standard. `Web.CacheStorage`
  gives the caches by their names.

      iex> cache = Web.await(Web.CacheStorage.open("doc"))
      iex> Web.await(Web.Cache.put(cache, "https://example.com/a", Web.Response.new("text")))
      nil
      iex> response = Web.await(Web.Cache.match(cache, "https://example.com/a"))
      iex> {response.status, Web.await(Web.Response.text(response))}
      {200, "text"}
      iex> Web.await(Web.Cache.match(cache, "https://example.com/b"))
      nil

  A handler can give the response of the cache, or get it and keep it:

      def fetch(request, event) do
        cache = await(CacheStorage.open("pages"))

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

  ## The items

  A cache is not the HTTP cache of `Web.fetch/2` (the setting `:http_cache`). As
  the Standard specifies:

    * the items do not expire, and `Cache-Control` has no effect. An item stays
      until a `put/3` or an `add/2` of the same request replaces it, or until
      `delete/3`;
    * `Web.fetch/2` does not read a cache, and does not write to it;
    * a cache has only requests with the method `GET` and a URL of the scheme
      `http` or `https`.

  Thus your code selects the responses. A response for one user, for example a
  response with `Cache-Control: private`, must not go in a cache that the
  requests of other users read.

  A request matches an item when the URLs are the same, but not the fragments,
  and when the headers of the two requests are the same for each name in the
  header `Vary` of the response of the item. Thus a cache can have more than
  one item of a URL, for example one for each `Accept-Language`.

  The response of an item is new at each call: its headers have the guard
  `"immutable"`, and its body is not used. `put/3` reads the body of its
  response: use `Web.Response.clone/1` first when you also need the body.

  ## The options of a query

  `match/3`, `match_all/3`, `delete/3`, and `keys/3` have the options of the
  dictionary `CacheQueryOptions`, in a keyword list or a map. The default of
  each option is `false`:

    * `:ignore_search` - the query of the URL (`?a=1`) has no effect;
    * `:ignore_method` - the method of the request has no effect. With `false`,
      a request with a method that is not `GET` matches no item;
    * `:ignore_vary` - the header `Vary` has no effect.

  ## The memory

  The caches are in the memory of the node: the processes of the node have the
  same caches, and a new start of the node starts with no cache. The setting
  `config :web, cache_quota: bytes` is the limit of the size of all the caches
  of the node, with the requests and the headers. The default is 67,108,864
  bytes (64 MiB), and `:infinity` is no limit. A larger `put/3`, `add/2`, or
  `add_all/2` rejects with `Web.QuotaExceededError`, and changes nothing.

  A `match/3` with no `:ignore_search` and no `:ignore_vary` reads the table of
  the caches in the calling process, and copies no body of more than 64 bytes.
  One process of the application does the writes and the other queries, one
  after the other. Each write is atomic: a different process never sees a part
  of an `add_all/2`.

  ## Errors

  Each function returns a promise. The promise rejects with `Web.TypeError` for
  a request that `Web.Request.new/2` refuses, and in the conditions that the
  Standard gives for each function.
  """

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.CacheStore

  @enforce_keys [:id]
  defstruct [:id]

  @typedoc "A cache of `Web.CacheStorage.open/1`."
  @type t :: %__MODULE__{id: reference()}

  @typedoc "A request, or its URL."
  @type request_info :: Web.Request.t() | Web.URL.t() | String.t()

  @typedoc """
  The options of a query: `:ignore_search`, `:ignore_method`, and
  `:ignore_vary`.
  """
  @type options ::
          keyword()
          | %{
              optional(:ignore_search) => boolean(),
              optional(:ignore_method) => boolean(),
              optional(:ignore_vary) => boolean()
            }

  @doc """
  Gives a promise of the first response that matches `request`, or `nil`, as
  `match(request, options)`.
  """
  @spec match(t(), request_info(), options()) :: Web.Promise.t()
  def match(%__MODULE__{id: id}, request, options \\ []) do
    promise(fn -> first([id], request, options) end)
  end

  @doc """
  Gives a promise of the list of all the responses that match `request`, as
  `matchAll(request, options)`. With no request, or with `nil`, the list has
  the response of each item.

  The list has the sequence of the writes: a write that replaces an item puts
  the new item at the end.

  ## Examples

      iex> cache = Web.await(Web.CacheStorage.open("doc match_all"))
      iex> Web.await(Web.Cache.put(cache, "https://example.com/?q=1", Web.Response.new("1")))
      iex> Web.await(Web.Cache.put(cache, "https://example.com/?q=2", Web.Response.new("2")))
      iex> found = Web.await(Web.Cache.match_all(cache, "https://example.com/", ignore_search: true))
      iex> Enum.map(found, &Web.await(Web.Response.text(&1)))
      ["1", "2"]
  """
  @spec match_all(t(), request_info() | nil, options()) :: Web.Promise.t()
  def match_all(%__MODULE__{id: id}, request \\ nil, options \\ []) do
    promise(fn ->
      for {_request, response} <- items(id, request, options), do: new_response(response)
    end)
  end

  @doc """
  Gets the response of `request` with `Web.fetch/2`, and puts it in the cache,
  as `add(request)`. Gives a promise of `nil`. See `add_all/2` for the errors.
  """
  @spec add(t(), request_info()) :: Web.Promise.t()
  def add(%__MODULE__{} = cache, request), do: add_all(cache, [request])

  @doc """
  Gets the response of each request with `Web.fetch/2`, and puts all of them in
  the cache in one step, as `addAll(requests)`. Gives a promise of `nil`.

  The cache changes only when each response is complete with its body. The
  promise rejects, and the cache does not change:

    * with `Web.TypeError` for a request with a method that is not `GET` or a
      scheme that is not `http` or `https`, for a network error, and for a
      response with a status that is not 200 to 299, with the status 206, or
      with the header `Vary: *`. The field `cause` of the error has the URL of
      the request;
    * with the reason of the signal of a request that aborts;
    * with a `Web.DOMException` `"InvalidStateError"` for two requests that
      match the same item;
    * with `Web.QuotaExceededError` when the caches have no space for the
      responses.

  The first error aborts the other requests.
  """
  @spec add_all(t(), [request_info()]) :: Web.Promise.t()
  def add_all(%__MODULE__{id: id}, requests) do
    promise(fn ->
      requests = download_requests!(requests)
      quota = Web.Application.cache_quota()
      Web.Promise.new(&download_all(id, requests, quota, &1, &2))
    end)
  end

  @doc """
  Puts `request` and `response` in the cache, as `put(request, response)`. The
  new item replaces each item that the request matches. Gives a promise of
  `nil`.

  The function reads the body of the response to its end, and the body is then
  used. A response of each status can be in a cache, but not 206. The promise
  rejects, and the cache does not change:

    * with `Web.TypeError` for a request with a method that is not `GET` or a
      scheme that is not `http` or `https`, for a value that is not a
      `Web.Response`, and for a response with the status 206, with the header
      `Vary: *`, or with a body that is used or locked;
    * with the error of the body when its stream fails;
    * with `Web.QuotaExceededError` when the caches have no space for the
      response. The read of the body stops when the body is larger than the
      quota.

  ## Examples

      iex> cache = Web.await(Web.CacheStorage.open("doc put"))
      iex> response = Web.Response.new("text", status: 404)
      iex> Web.await(Web.Cache.put(cache, "https://example.com/", response))
      nil
      iex> Web.Response.body_used?(response)
      true
      iex> Web.await(Web.Cache.match(cache, "https://example.com/")).status
      404
  """
  @spec put(t(), request_info(), Web.Response.t()) :: Web.Promise.t()
  def put(%__MODULE__{id: id}, request, response) do
    promise(fn ->
      request = request |> request!() |> cacheable!()
      :ok = validate_response!(response)

      read_body(response, Web.Application.cache_quota(), &store(id, request, &1))
    end)
  end

  defp store(id, request, response) do
    with {:ok, _removed?} <- CacheStore.batch(id, [CacheStore.put(request, response)]),
         do: {:ok, nil}
  end

  @doc """
  Removes each item that matches `request`, as `delete(request, options)`.
  Gives a promise of `true`, or of `false` if no item matches.

  ## Examples

      iex> cache = Web.await(Web.CacheStorage.open("doc delete"))
      iex> Web.await(Web.Cache.put(cache, "https://example.com/", Web.Response.new("text")))
      iex> Web.await(Web.Cache.delete(cache, "https://example.com/"))
      true
      iex> Web.await(Web.Cache.delete(cache, "https://example.com/"))
      false
  """
  @spec delete(t(), request_info(), options()) :: Web.Promise.t()
  def delete(%__MODULE__{id: id}, request, options \\ []) do
    promise(fn ->
      options = __options__(options)
      request = request!(request)

      if request.method == "GET" or options.ignore_method do
        {:ok, removed?} = CacheStore.batch(id, [{:delete, CacheStore.query(request), options}])
        removed?
      else
        false
      end
    end)
  end

  @doc """
  Gives a promise of the list of the requests that match `request`, as
  `keys(request, options)`. With no request, or with `nil`, the list has the
  request of each item. The list has the sequence of the writes.

  Each `Web.Request` is new: its headers have the guard `"immutable"`, and its
  signal does not abort.

  ## Examples

      iex> cache = Web.await(Web.CacheStorage.open("doc keys"))
      iex> Web.await(Web.Cache.put(cache, "https://example.com/a", Web.Response.new("a")))
      iex> Web.await(Web.Cache.put(cache, "https://example.com/b", Web.Response.new("b")))
      iex> Enum.map(Web.await(Web.Cache.keys(cache)), &Web.Request.url/1)
      ["https://example.com/a", "https://example.com/b"]
  """
  @spec keys(t(), request_info() | nil, options()) :: Web.Promise.t()
  def keys(%__MODULE__{id: id}, request \\ nil, options \\ []) do
    promise(fn ->
      for {request, _response} <- items(id, request, options), do: new_request(request)
    end)
  end

  @doc false
  # The first response of the caches `ids` that matches, or `nil`. See
  # `Web.CacheStorage.match/2`.
  @spec first([CacheStore.id()], request_info(), options()) :: Web.Response.t() | nil
  def first(ids, request, options) do
    options = __options__(options)
    request = request!(request)

    Enum.find_value(ids, fn id ->
      case query(id, request, options) do
        [{_request, response} | _items] -> new_response(response)
        [] -> nil
      end
    end)
  end

  @doc false
  # The conversion of the dictionary `CacheQueryOptions` of Web IDL.
  @spec __options__(term()) :: map()
  def __options__(options) do
    if not (is_map(options) or Keyword.keyword?(options)) do
      raise Web.TypeError,
            "The options must be a keyword list or a map, got: #{inspect(options)}"
    end

    Map.new([:ignore_search, :ignore_method, :ignore_vary], fn name ->
      {name, __member__(options, name) not in [nil, false]}
    end)
  end

  @doc false
  @spec __member__(options(), atom()) :: term()
  def __member__(options, name) when is_map(options), do: Map.get(options, name)
  def __member__(options, name), do: Keyword.get(options, name)

  @doc false
  # The result of a promise operation of Web IDL: an exception is a rejection.
  @spec promise((-> term())) :: Web.Promise.t()
  def promise(fun) do
    case fun.() do
      %Web.Promise{} = promise -> promise
      value -> Web.Promise.resolve(value)
    end
  rescue
    error -> Web.Promise.reject(error)
  end

  # ---------------------------------------------------------------------------
  # The requests and the queries
  # ---------------------------------------------------------------------------

  # A request of the caller stays as it is. Each other input goes through the
  # `Request` constructor.
  defp request!(%Web.Request{} = request), do: request
  defp request!(input), do: Web.Request.new(input)

  defp cacheable!(%Web.Request{method: "GET", url: %Web.URL{protocol: protocol}} = request)
       when protocol in ["http:", "https:"],
       do: request

  defp cacheable!(%Web.Request{method: "GET"}) do
    raise Web.TypeError, "A cache takes only a request with a URL of the scheme http or https."
  end

  defp cacheable!(%Web.Request{}) do
    raise Web.TypeError, "A cache takes only a request with the method GET."
  end

  defp items(id, nil, options), do: CacheStore.items(id, nil, __options__(options))
  defp items(id, request, options), do: query(id, request!(request), __options__(options))

  defp query(id, request, options) do
    if request.method == "GET" or options.ignore_method,
      do: CacheStore.items(id, CacheStore.query(request), options),
      else: []
  end

  # ---------------------------------------------------------------------------
  # The new objects of an item
  # ---------------------------------------------------------------------------

  defp new_request(request) do
    %{
      Web.Request.new(request)
      | headers: Web.Headers.__immutable__(request.headers),
        snapshot: Snapshot.new()
    }
  end

  defp new_response(response) do
    %{
      response
      | headers: Web.Headers.__immutable__(response.headers),
        body: response.body && Web.Body.stream(response.body),
        snapshot: Snapshot.new()
    }
  end

  # ---------------------------------------------------------------------------
  # The responses
  # ---------------------------------------------------------------------------

  defp validate_response!(%Web.Response{status: 206}) do
    raise Web.TypeError, "A cache does not take a response with the status 206."
  end

  defp validate_response!(%Web.Response{headers: headers}) do
    if "*" in CacheStore.vary(headers),
      do: raise(Web.TypeError, "A cache does not take a response with the header Vary: *."),
      else: :ok
  end

  defp validate_response!(_value) do
    raise Web.TypeError, "The value to put in a cache must be a Web.Response."
  end

  # Reads the body of a response, and then calls `next` with the response that
  # has its bytes. A body of more bytes than the quota stops the read: the
  # store has no space for it.
  defp read_body(%Web.Response{body: nil} = response, _quota, next) do
    case next.(response) do
      {:ok, value} -> value
      {:error, error} -> Web.Promise.reject(error)
    end
  end

  defp read_body(response, quota, next) do
    Web.Body.__read_all_bytes__(
      response.body,
      fn bytes -> next.(%{response | body: bytes}) end,
      {quota, &CacheStore.quota_error(&1, &1 + 1)}
    )
  end

  # ---------------------------------------------------------------------------
  # The downloads of add_all/2
  # ---------------------------------------------------------------------------

  # The checks come before the first fetch: no request goes to the network when
  # one of them is not valid.
  defp download_requests!(requests) do
    if not is_list(requests),
      do: raise(Web.TypeError, "The requests of a cache must be a list.")

    for %Web.Request{} = request <- requests, do: cacheable!(request)
    Enum.map(requests, &(&1 |> Web.Request.new() |> cacheable!()))
  end

  # The first error aborts the other requests.
  defp download_all(id, requests, quota, resolve, reject) do
    controller = Web.AbortController.new()
    downloads = Enum.map(requests, &download(&1, controller.signal, quota))

    with {:fulfilled, operations} <- Web.Promise.wait(Web.Promise.all(downloads)),
         {:ok, _removed?} <- CacheStore.batch(id, operations) do
      resolve.(nil)
    else
      {_rejected_or_error, reason} ->
        Web.AbortController.abort(controller)
        reject.(reason)
    end
  end

  # The operation "put" of a request, when its response is complete.
  defp download(request, signal, quota) do
    signal = Web.AbortSignal.any([request.signal, signal])

    request
    |> Web.fetch(signal: signal)
    |> Web.Promise.then(fn response ->
      case refusal(response) do
        nil ->
          read_body(response, quota, &{:ok, CacheStore.put(request, &1)})

        text ->
          Web.Promise.reject(
            Web.TypeError.exception(message: text, cause: {:cache, Web.Request.url(request)})
          )
      end
    end)
  end

  defp refusal(%Web.Response{status: status}) when status not in 200..299 or status == 206,
    do: "The response of a request for a cache has the status #{status}."

  defp refusal(%Web.Response{headers: headers}) do
    if "*" in CacheStore.vary(headers),
      do: "The response of a request for a cache has the header Vary: *."
  end
end
