defmodule Web.Request do
  @moduledoc """
  An HTTP request, as `Request` of the Fetch Standard.

  A request has a URL, a method, headers, and an optional body.
  `Web.fetch/2` sends it.

  ## The attributes

  The fields of the struct are the attributes of the `Request` class of the
  Fetch Standard, in snake case: `method`, `headers`, `destination`,
  `referrer`, `referrer_policy`, `mode`, `credentials`, `cache`, `redirect`,
  `integrity`, `keepalive`, `is_reload_navigation`, `is_history_navigation`,
  `signal`, and `duplex`. The attribute `url` is a string: `url/1` gives
  it. The field `url` is the parsed `Web.URL`. The other fields are
  internal.

  A server runtime has no page and no CORS, as Node.js and Deno. Thus the
  values of `mode`, `credentials`, and `keepalive` do not change what
  `Web.fetch/2` sends. The constructor examines them as the Standard
  specifies. `cache` is the cache mode of the request for the HTTP cache of the
  setting `:http_cache`: see [The HTTP cache](http-cache.md). With no HTTP cache,
  the default, it can only add the headers `Pragma` and `Cache-Control`.
  `referrer` and
  `referrer_policy` give the header `Referer`: see "The referrer" in
  `Web.fetch/2`. `integrity` is the integrity
  metadata: `Web.fetch/2` reads the full body of the response, and gives a
  network error when the body does not match it. See "Integrity" in
  `Web.fetch/2`.

  ## The priority

  The option `:priority` is the member `priority` of `RequestInit`:
  `"high"`, `"low"`, or `"auto"`, which is the default. The `Request` class
  of the Standard has no attribute for the priority, thus the struct has no
  field for it. The Standard says that a user agent uses the priority "in
  an implementation-defined manner". `Web.fetch/2` of an `http:` or
  `https:` URL sends it as the header field `priority` of RFC 9218, on
  HTTP/1.1 and on HTTP/2:

  | Priority | Header field |
  | --- | --- |
  | `"high"` | `priority: u=1` |
  | `"low"` | `priority: u=5` |
  | `"auto"` | No field: a request with no field has the urgency 3. |

  A header `priority` of the request stays as it is: `Web.fetch/2` adds no
  second field. A request that is made from a request keeps the priority
  of that request, unless the options give a priority. A redirect keeps the
  priority. A fetch of a URL with a different scheme sends no header
  fields: the priority has no effect there.

  The function `body_used?/1` is the attribute `bodyUsed`.

  ## The signal

  The field `signal` is the attribute `signal`: each request has its own
  `Web.AbortSignal`. The constructor and `clone/1` make it as the Fetch
  Standard specifies: a new signal that depends on the signal of the option
  `:signal`, or else on the signal of the input request. Thus an abort of
  that signal aborts the signal of the request. A request with no such
  signal gets a signal that no abort can reach.

  The option `signal: nil` is the member `signal: null` of `RequestInit`:
  the new request does not follow the signal of the input request. An
  option `:signal` that is not given keeps that signal.

  The signal of a request has a process only while something waits for its
  abort, such as a listener: see "The lifetime" in `Web.AbortSignal`.

      iex> controller = Web.AbortController.new()
      iex> request = Web.Request.new("https://example.com", signal: controller.signal)
      iex> {copy, clone} = Web.Request.clone(request)
      iex> {copy.signal == request.signal, clone.signal == request.signal}
      {true, false}
      iex> Web.AbortController.abort(controller, :stop)
      iex> Web.AbortSignal.reason(clone.signal)
      :stop

  ## Inspect

  The `inspect` output of a request shows `"[REDACTED]"` in the place of
  the password of its referrer, in the field `referrer` and in the option
  `:referrer`: a log or a crash report does not show it. The URL and the
  headers of the request show no password: see `Web.URL` and
  `Web.Headers`. The field `referrer` keeps the password, as the Standard
  specifies.

      iex> request = Web.Request.new("https://example.com/", referrer: "https://user:secret@example.com/")
      iex> request.referrer
      "https://user:secret@example.com/"
      iex> inspect(request) =~ "secret"
      false

  ## The body

  The methods of the body mixin of the Fetch Standard read the body, as
  for a `Web.Response`: `text/1`, `json/1`, `array_buffer/1`, `bytes/1`,
  `blob/1`, `form_data/1`, and `text_stream/1`.

      iex> request = Web.Request.new("https://example.com", method: "POST", body: "payload")
      iex> array_buffer = Web.await(Web.Request.array_buffer(request))
      iex> {array_buffer.byte_length, array_buffer.data}
      {7, "payload"}
  """
  use Web.Body

  alias Web.AsyncContext
  alias Web.Internal.Referrer
  alias Web.Internal.Secret

  defstruct [
    :url,
    :method,
    :body,
    :body_source,
    :dispatcher,
    :redirect,
    :signal,
    :snapshot,
    :options,
    :blob_url_entry,
    # For a request of the plug `Web`: the exchange, the HTTP version, the
    # process of the handler, and the options of the plug for the WebSockets.
    # See `Web.Internal.WebSocket.Accept`.
    :upgrade,
    headers: Web.Headers.new(),
    destination: "",
    referrer: "about:client",
    referrer_policy: "",
    mode: "cors",
    credentials: "same-origin",
    cache: "default",
    integrity: "",
    keepalive: false,
    is_reload_navigation: false,
    is_history_navigation: false,
    duplex: "half"
  ]

  @typedoc "A request. See \"The attributes\" for the fields."
  @type t :: %__MODULE__{
          url: Web.URL.t(),
          method: String.t(),
          headers: Web.Headers.t(),
          body: any(),
          body_source: term(),
          dispatcher: module() | nil,
          redirect: String.t(),
          signal: Web.AbortSignal.t() | nil,
          snapshot: AsyncContext.Snapshot.t() | nil,
          options: keyword(),
          blob_url_entry: {Web.URL.t(), Web.Blob.t() | Web.File.t()} | nil,
          upgrade: {reference(), atom(), pid(), keyword()} | nil,
          destination: String.t(),
          referrer: String.t(),
          referrer_policy: String.t(),
          mode: String.t(),
          credentials: String.t(),
          cache: String.t(),
          integrity: String.t(),
          keepalive: boolean(),
          is_reload_navigation: boolean(),
          is_history_navigation: boolean(),
          duplex: String.t()
        }

  @doc """
  Makes a request, as the `Request` constructor of the Fetch Standard.

  The input is a `Web.Request`, a `Web.URL`, or the text of an absolute URL.
  The members of `init` replace the values of an input request.

  ## Options

  The options are the members of `RequestInit`, in snake case: `:method`,
  `:headers`, `:body`, `:referrer`, `:referrer_policy`, `:mode`,
  `:credentials`, `:cache`, `:redirect`, `:integrity`, `:keepalive`,
  `:signal`, `:duplex`, `:priority`, and `:window`. A value that is a
  string can also be an atom. The constructor ignores each other key, as
  WebIDL specifies for a dictionary.

  The function raises `Web.TypeError` for input that the Fetch Standard
  refuses:

    * a URL that is not valid, or that includes credentials;
    * an option `:window` that is not `nil`;
    * an option `:signal` that is not a `Web.AbortSignal` or `nil`, as the
      type `AbortSignal?` of the member `signal` specifies;
    * a referrer that is not a valid URL. The BEAM has no base URL, thus
      the referrer must be an absolute URL, `"about:client"`, or `""`;
    * a value that is not in the enumeration of its option, for example the
      mode `"websocket"`;
    * the mode `"navigate"`;
    * the cache mode `"only-if-cached"` with a mode that is not
      `"same-origin"`;
    * a method that is not an HTTP token, or that is `CONNECT`, `TRACE`, or
      `TRACK`;
    * the mode `"no-cors"` with a method that is not `GET`, `HEAD`, or
      `POST`;
    * a header name or a header value that is not valid;
    * a body together with the method `GET` or `HEAD`. A body of the input
      request also counts;
    * a body that is a stream, together with the option `keepalive: true`,
      with no option `duplex: "half"`, or with a mode that is not
      `"same-origin"` or `"cors"`. A stream is a `Web.ReadableStream`, or an
      enumerable that is not a list;
    * a body that is a `Web.ReadableStream` that a process read from, or that
      has a reader;
    * an input request whose body a process read from, or that has a reader.

  A new request from a request with a body takes that body, as the Standard
  specifies: the body of the input request is then disturbed and locked.
  Give the option `:body` for a different body.

  The methods `DELETE`, `GET`, `HEAD`, `OPTIONS`, `POST`, and `PUT` are
  changed to uppercase. Each other method keeps its case, thus `"patch"`
  stays `"patch"`. A method that is an atom is always changed to uppercase.

  The new request gets a new signal that depends on the signal of the
  option `:signal`, or else on the signal of the input request: see "The
  signal". The option `signal: nil` removes the signal of the input
  request, as `signal: null` does.

  ## Examples

      iex> req = Web.Request.new("http://example.com")
      iex> copy = Web.Request.new(req, [])
      iex> {copy.url == req.url, copy.signal == req.signal}
      {true, false}
      iex> {req.mode, req.credentials, req.cache, req.referrer, req.duplex}
      {"cors", "same-origin", "default", "about:client", "half"}

      iex> controller = Web.AbortController.new()
      iex> req = Web.Request.new("http://example.com", redirect: :manual, signal: controller.signal)
      iex> {req.redirect, match?(%Web.AbortSignal{}, req.signal)}
      {"manual", true}
      iex> Web.AbortController.abort(controller)
      :ok

      iex> Web.Request.new("http://example.com", mode: "no-cors", method: "PUT")
      ** (Web.TypeError) The mode "no-cors" permits only the methods GET, HEAD, and POST.
  """
  def new(input, init \\ [])

  # A request with no body and no init: the new request has the same values,
  # and a new signal.
  def new(%__MODULE__{body: nil} = request, []),
    do: put_signal(request, Web.AbortSignal.__dependent__(request.signal))

  def new(%__MODULE__{} = request, init) when is_list(init) do
    construct(request, init, request, nil)
  end

  def new(%Web.URL{} = input, init) when is_list(init) do
    input
    |> validate_url()
    |> url_request()
    |> construct(init, nil, "cors")
  end

  def new(input, init) when is_binary(input) and is_list(init) do
    input
    |> parse_url()
    |> validate_url()
    |> url_request()
    |> construct(init, nil, "cors")
  end

  # The messages show the type of the input, not the input: a URL of a
  # different type, or the headers of the init, can have a secret. See
  # `Web.Internal.Secret`.
  def new(input, init) when is_list(init) do
    raise Web.TypeError,
          "Request input must be a Web.Request struct, a Web.URL struct, or a URL string, " <>
            "got: #{Secret.shown(input)}"
  end

  def new(_input, init) do
    raise Web.TypeError, "Request init must be a keyword list, got: #{Secret.shown(init)}"
  end

  @doc """
  Returns the URL of the request as a string, as the attribute `url` of the
  Fetch Standard: the serialized URL, with its fragment.

  ## Examples

      iex> Web.Request.url(Web.Request.new("HTTP://Example.com/a b#top"))
      "http://example.com/a%20b#top"
  """
  @spec url(t()) :: String.t()
  def url(%__MODULE__{url: url}), do: Web.URL.href(url)

  @doc false
  # A body that is read, or that has a reader, cannot be sent. The Fetch
  # Standard refuses such a request.
  @spec ensure_body_usable!(t()) :: :ok
  def ensure_body_usable!(%__MODULE__{body: nil}), do: :ok

  def ensure_body_usable!(%__MODULE__{body: body}) do
    cond do
      Web.ReadableStream.disturbed?(body) ->
        raise Web.TypeError, "Request body is already used"

      Web.ReadableStream.__locked__(body) ->
        raise Web.TypeError, "Request body is locked"

      true ->
        :ok
    end
  end

  # The BEAM has no base URL. Thus the input must be an absolute URL. The
  # message has no password: see `Web.Internal.Secret`.
  defp parse_url(input) do
    Web.URL.new(input)
  rescue
    Web.TypeError ->
      reraise Web.TypeError,
              [message: "Invalid URL: #{inspect(Secret.text(input))}"],
              __STACKTRACE__
  end

  defp validate_url(%Web.URL{username: username, password: password} = url) do
    if username in [nil, ""] and password in [nil, ""] do
      url
    else
      # The message does not show the URL, because the URL has a secret.
      raise Web.TypeError, "Request cannot be constructed from a URL that includes credentials"
    end
  end

  # A new request of the Fetch Standard for a URL: the struct has the
  # default values of a request.
  defp url_request(url) do
    %__MODULE__{
      url: url,
      method: "GET",
      redirect: "follow",
      body: nil,
      options: [],
      blob_url_entry: blob_url_entry(url)
    }
  end

  # The URL parser of the URL Standard resolves the blob URL entry of a
  # `blob:` URL, and the request keeps it with its URL. Thus a revoke of the
  # URL after the constructor does not change the fetch: see
  # `Web.Dispatcher.Blob`. A request that is made from a request, and a
  # clone, keep the entry of the input.
  defp blob_url_entry(url) do
    case Web.URL.__blob_url_entry__(url) do
      nil -> nil
      blob -> {url, blob}
    end
  end

  # ---------------------------------------------------------------------------
  # The steps of the constructor
  # ---------------------------------------------------------------------------

  # The enumerations of WebIDL for the members of `RequestInit`. For
  # `ReferrerPolicy`, see `Web.Internal.Referrer.policies/0`.
  @modes ["navigate", "same-origin", "no-cors", "cors"]
  @credentials_modes ["omit", "same-origin", "include"]
  @cache_modes ["default", "no-store", "reload", "no-cache", "force-cache", "only-if-cached"]
  @redirect_modes ["follow", "error", "manual"]
  @priorities ["high", "low", "auto"]

  # The steps of the `Request` constructor of the Fetch Standard after the
  # parse of the input. `input` is the input request or `nil`, and
  # `fallback_mode` is the mode for a URL input. The steps that can throw
  # come first, thus a request that the constructor refuses does not change
  # the body of its input.
  defp construct(request, init, input, fallback_mode) do
    :ok = validate_window!(init)
    :ok = validate_signal!(init)

    request =
      request
      |> reset_for_init(init)
      |> put_referrer(init)
      |> put_option(init, :referrer_policy, ["" | Referrer.policies()])
      |> put_mode(init, fallback_mode)
      |> put_option(init, :credentials, @credentials_modes)
      |> put_cache(init)
      |> put_redirect(init)
      |> put_integrity(init)
      |> put_keepalive(init)
      |> put_method(init)

    init = put_priority!(init)
    :ok = validate_no_cors_method!(request)

    headers =
      case Keyword.fetch(init, :headers) do
        {:ok, headers} when not is_nil(headers) -> Web.Headers.new(headers)
        _no_headers -> Web.Headers.__copy__(request.headers)
      end

    input_body = input && input.body
    init_body = Keyword.get(init, :body)

    if request.method in ["GET", "HEAD"] and not (is_nil(init_body) and is_nil(input_body)) do
      raise Web.TypeError, "Request with GET/HEAD method cannot have body"
    end

    {request, headers} = put_init_body(request, headers, init, init_body)
    :ok = validate_duplex!(init)
    :ok = validate_stream_body!(request, init, init_body, input)

    # A body of the input request is the last step: a step that throws must
    # not change that body.
    request = if is_nil(init_body), do: take_input_body(request, input), else: request

    finish(request, headers, init)
  end

  # The Fetch Standard: "If init["window"] exists and is non-null, then
  # throw a TypeError." `nil` is null in Elixir.
  defp validate_window!(init) do
    case Keyword.get(init, :window) do
      nil -> :ok
      window -> raise Web.TypeError, "The option window must be nil, got: #{inspect(window)}"
    end
  end

  # The member `signal` of `RequestInit` has the type `AbortSignal?`: the
  # conversion of Web IDL raises `TypeError` for each other value. `nil` is
  # the value `null`.
  defp validate_signal!(init) do
    case Keyword.get(init, :signal) do
      nil ->
        :ok

      signal ->
        _signal = Web.AbortSignal.__convert__(signal)
        :ok
    end
  end

  # "If init is not empty": a new request from a request with init is not a
  # navigation, and has the default referrer.
  defp reset_for_init(request, []), do: request

  defp reset_for_init(request, _init) do
    mode = if request.mode == "navigate", do: "same-origin", else: request.mode

    %{
      request
      | mode: mode,
        is_reload_navigation: false,
        is_history_navigation: false,
        referrer: "about:client",
        referrer_policy: ""
    }
  end

  # The field has the value of the getter `referrer`: `""` for
  # "no-referrer", `"about:client"` for "client", or the URL as a string. A
  # server runtime has no origin, as in Node.js: thus the step for a URL
  # that is not same origin has no effect.
  defp put_referrer(request, init) do
    case Keyword.get(init, :referrer) do
      nil -> request
      "" -> %{request | referrer: ""}
      referrer when is_binary(referrer) -> %{request | referrer: parse_referrer(referrer)}
      other -> raise Web.TypeError, "#{Secret.shown(other)} is not a valid referrer"
    end
  end

  defp parse_referrer(referrer) do
    case Web.URL.parse(referrer) do
      %Web.URL{protocol: "about:", pathname: "client"} -> "about:client"
      %Web.URL{} = url -> Web.URL.href(url)
      nil -> raise Web.TypeError, "Invalid referrer URL: #{inspect(Secret.text(referrer))}"
    end
  end

  # A member of an enumeration of WebIDL. A value that is not in the
  # enumeration throws a `TypeError`.
  defp put_option(request, init, key, values) do
    case Keyword.get(init, key) do
      nil -> request
      value -> Map.put(request, key, enum!(value, key, values))
    end
  end

  defp enum!(value, key, values) when is_binary(value) or is_atom(value) do
    text = to_string(value)

    if text in values do
      text
    else
      raise Web.TypeError,
            "#{inspect(value)} is not a valid #{enum_name(key)}. " <>
              "Use one of: #{Enum.map_join(values, ", ", &inspect/1)}"
    end
  end

  defp enum!(value, key, _values) do
    raise Web.TypeError, "#{inspect(value)} is not a valid #{enum_name(key)}"
  end

  defp enum_name(:referrer_policy), do: "referrer policy"
  defp enum_name(:credentials), do: "credentials mode"
  defp enum_name(key) when key in [:mode, :cache, :redirect], do: "#{key} mode"
  defp enum_name(:priority), do: "priority"

  # "Let mode be init["mode"] if it exists, and fallbackMode otherwise. If
  # mode is "navigate", then throw a TypeError."
  defp put_mode(request, init, fallback_mode) do
    mode =
      case Keyword.get(init, :mode) do
        nil -> fallback_mode
        value -> enum!(value, :mode, @modes)
      end

    case mode do
      nil -> request
      "navigate" -> raise Web.TypeError, "The mode \"navigate\" is not valid for a new request"
      mode -> %{request | mode: mode}
    end
  end

  defp put_cache(request, init) do
    request = put_option(request, init, :cache, @cache_modes)

    if request.cache == "only-if-cached" and request.mode != "same-origin" do
      raise Web.TypeError,
            "The cache mode \"only-if-cached\" permits only the mode \"same-origin\""
    end

    request
  end

  defp put_redirect(request, init) do
    case Keyword.get(init, :redirect) do
      nil -> request
      value -> %{request | redirect: enum!(value, :redirect, @redirect_modes)}
    end
  end

  defp put_integrity(request, init) do
    case Keyword.get(init, :integrity) do
      nil -> request
      integrity when is_binary(integrity) -> %{request | integrity: integrity}
      other -> raise Web.TypeError, "#{inspect(other)} is not a valid integrity value"
    end
  end

  defp put_keepalive(request, init) do
    case Keyword.get(init, :keepalive) do
      nil -> request
      keepalive when is_boolean(keepalive) -> %{request | keepalive: keepalive}
      other -> raise Web.TypeError, "#{inspect(other)} is not a valid keepalive value"
    end
  end

  defp put_method(request, init) do
    case Keyword.get(init, :method) do
      nil -> request
      method -> %{request | method: normalize_method(method)}
    end
  end

  # The priority of a request has no field: the `Request` class of the
  # Standard does not show it. The request keeps the value as text with
  # its options: see `finish/3`. The HTTP client reads it there.
  #
  # The value is the "internal priority" of the Standard, which is
  # implementation-defined. The constructor gives the internal priority of
  # an input request to the new request, and the step "If init["priority"]
  # exists" changes it. A value of `nil` is a member that does not exist,
  # as for each other option: the priority of the input request stays.
  defp put_priority!(init) do
    case Keyword.fetch(init, :priority) do
      :error -> init
      {:ok, nil} -> Keyword.delete(init, :priority)
      {:ok, value} -> Keyword.put(init, :priority, enum!(value, :priority, @priorities))
    end
  end

  # The CORS-safelisted methods.
  @no_cors_methods ["GET", "HEAD", "POST"]

  defp validate_no_cors_method!(%{mode: "no-cors", method: method})
       when method not in @no_cors_methods do
    raise Web.TypeError, "The mode \"no-cors\" permits only the methods GET, HEAD, and POST."
  end

  defp validate_no_cors_method!(_request), do: :ok

  # The methods that the Fetch Standard changes to uppercase. Each other
  # method keeps its case.
  @normalized_methods ~w(DELETE GET HEAD OPTIONS POST PUT)
  @forbidden_methods ~w(CONNECT TRACE TRACK)

  # An atom has no equivalent in the Fetch Standard. It is always changed to
  # uppercase, thus `:patch` gives "PATCH".
  defp normalize_method(method) when is_atom(method) and not is_nil(method) do
    method |> Atom.to_string() |> String.upcase(:ascii) |> normalize_method()
  end

  # The usual case: a method that is in its normalized form already.
  defp normalize_method(method) when method in @normalized_methods, do: method

  defp normalize_method(method) when is_binary(method) do
    upper = String.upcase(method, :ascii)

    cond do
      not Web.Headers.token?(method) ->
        raise Web.TypeError, "#{inspect(method)} is not a valid HTTP method"

      upper in @forbidden_methods ->
        raise Web.TypeError, "#{inspect(method)} HTTP method is unsupported"

      upper in @normalized_methods ->
        upper

      true ->
        method
    end
  end

  defp normalize_method(method) do
    raise Web.TypeError, "#{inspect(method)} is not a valid HTTP method"
  end

  # The Fetch Standard has one duplex mode: `"half"`, the request is sent in
  # full before the response is read. No other value is valid.
  defp validate_duplex!(init) do
    case Keyword.get(init, :duplex) do
      nil -> :ok
      duplex when duplex in ["half", :half] -> :ok
      duplex -> raise Web.TypeError, "#{inspect(duplex)} is not a valid duplex mode"
    end
  end

  # The step "extract a body" for the init body: a stream must be usable,
  # and `keepalive` refuses a stream.
  defp put_init_body(request, headers, _init, nil), do: {request, headers}

  defp put_init_body(request, headers, _init, raw_body) do
    if request.keepalive and stream_body?(raw_body) do
      raise Web.TypeError, "A request with keepalive cannot have a body that is a stream"
    end

    body = Web.Body.extract!(raw_body)
    headers = Web.Body.put_inferred_content_type(headers, raw_body)
    {%{request | body: body, body_source: body_source(raw_body)}, headers}
  end

  # A body with no source is a stream: it can be read only one time. It
  # needs the option `duplex: "half"`, and the mode "same-origin" or "cors".
  defp validate_stream_body!(request, init, init_body, input) do
    stream? =
      if is_nil(init_body),
        do: not is_nil(input) and not is_nil(input.body) and is_nil(input.body_source),
        else: stream_body?(init_body)

    cond do
      not stream? ->
        :ok

      not is_nil(init_body) and is_nil(Keyword.get(init, :duplex)) ->
        raise Web.TypeError,
              "The option `duplex: \"half\"` is necessary for a body that is a stream"

      request.mode not in ["same-origin", "cors"] ->
        raise Web.TypeError,
              "A body that is a stream needs the mode \"same-origin\" or \"cors\""

      true ->
        :ok
    end
  end

  # "If initBody is null and inputBody is non-null": the body of the input
  # must be usable, and the new request gets a proxy of it.
  defp take_input_body(request, %__MODULE__{body: body} = input) when not is_nil(body) do
    :ok = ensure_body_usable!(input)
    %{request | body: Web.Body.__proxy__(body), body_source: input.body_source}
  end

  defp take_input_body(request, _input), do: request

  # The steps of the signal: "If init["signal"] exists, then set signal to
  # it", and "Set this's signal to the result of creating a dependent abort
  # signal from signals". A member `signal` that exists replaces the signal
  # of the input request, also when it is `nil` (`null`): the new signal
  # then depends on no signal. The signal of a URL input is the ambient
  # signal, for example the signal of the `fetch` that makes the request.
  defp finish(request, headers, init) do
    snapshot = request.snapshot || AsyncContext.Snapshot.new()

    followed =
      case Keyword.fetch(init, :signal) do
        {:ok, signal} -> signal
        :error -> request.signal || snapshot.ambient_signal
      end

    signal = Web.AbortSignal.__dependent__(followed)

    options =
      request.options
      |> Keyword.merge(Keyword.drop(init, [:method, :headers, :body]))
      |> Keyword.put(:redirect, request.redirect)

    put_signal(%{request | headers: headers, snapshot: snapshot, options: options}, signal)
  end

  # The field `signal`, and the option of the request for a redirect.
  defp put_signal(request, signal) do
    %{request | signal: signal, options: Keyword.put(request.options || [], :signal, signal)}
  end

  # A body that is a stream has no source: it can be read only one time.
  defp stream_body?(%Web.FormData{}), do: false
  defp stream_body?(body), do: is_nil(body_source(body))

  # The source of a body is its data, when the data is in memory. A request
  # with such a body can be sent again after a redirect. A body from a stream
  # has no source.
  defp body_source(body) when is_binary(body) or is_list(body), do: body

  defp body_source(%module{} = body)
       when module in [Web.URLSearchParams, Web.Blob, Web.ArrayBuffer, Web.Uint8Array],
       do: body

  # A form with all its data in memory can be encoded again.
  defp body_source(%Web.FormData{} = form), do: if(Web.FormData.static?(form), do: form)

  defp body_source(_body), do: nil
end

defimpl Inspect, for: Web.Request do
  # The referrer of the request can have a password. The output has the
  # fixed text `[REDACTED]` in its place: see `Web.Internal.Secret`. The
  # field `referrer` keeps the password.
  def inspect(request, opts),
    do: Inspect.Any.inspect(Web.Internal.Secret.request(request), opts)
end
