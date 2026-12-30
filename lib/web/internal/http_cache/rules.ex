defmodule Web.Internal.HTTPCache.Rules do
  @moduledoc false

  # The rules of "HTTP Caching" (RFC 9111) for the HTTP cache of `Web.fetch/2`,
  # as functions with no process and no clock. `Web.Internal.HTTPCache.Store`
  # keeps the responses, and `Web.Dispatcher.HTTP.Cache` does the steps of the
  # Fetch Standard with these rules.
  #
  # ## The two kinds of cache
  #
  # RFC 9111 has two kinds of cache, and the setting `:http_cache` selects one:
  #
  #   * `:private` is the cache of a browser, for one user.
  #   * `:shared` is for more than one user. It does not store a response with
  #     the directive `private`, nor a response to a request with
  #     `Authorization` that the server does not permit (section 3.5).
  #
  # The RFC has no rule for the other ways to identify a user, for example
  # `Cookie` or `X-Api-Key`: a server must send `Vary` or `private`. A server
  # that does not do so would give the response of one user to a different user.
  # Thus a shared cache of the library has two more rules, which the RFC permits
  # (section 2: "caches can add more material" to the cache key; section 3:
  # caching is optional):
  #
  #   * a stored response is only for a request with the same header fields of
  #     the caller: see `identity/2`;
  #   * a response with `Set-Cookie` is not stored.
  #
  # Also, a shared cache does not calculate a heuristic freshness: a server
  # that gives no freshness gets a validation request for each use.
  #
  # ## The times
  #
  # A time of this node is a monotonic time in the native unit: a change of the
  # system clock does not change the age of a response. A date of a server is a
  # Unix time in seconds.

  alias Web.Headers
  alias Web.Internal.Bytes
  alias Web.Internal.HTTPDate

  # The largest time of a directive in seconds: RFC 9111, section 1.2.2.
  @max_seconds 2_147_483_648

  # The status codes that are "heuristically cacheable" in RFC 9110, section
  # 15.1, and that a cache with no partial responses understands. RFC 7538 and
  # RFC 8470 add 308 and 421, but a 421 is about the connection.
  @heuristic_statuses [200, 203, 204, 300, 301, 308, 404, 405, 410, 414, 501]

  # A partial response, an answer to a validation request, a problem of the
  # proxy, and a problem of the connection.
  @refused_statuses [206, 304, 407, 421]

  # The largest heuristic freshness lifetime: one day.
  @max_heuristic 86_400

  # The header fields of a request that tell nothing about the user or the
  # target: they are not a part of the identity of a request. A server that
  # uses one of them sends `Vary`.
  @neutral_fields [
    "accept",
    "accept-charset",
    "accept-encoding",
    "accept-language",
    "cache-control",
    "pragma",
    "priority",
    "referer",
    "traceparent",
    "tracestate",
    "user-agent"
  ]

  # The fields of one connection (RFC 9110, section 7.6.1), and those of a
  # proxy (RFC 9111, section 3.1).
  @unstored_fields [
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authentication-info",
    "proxy-authorization",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade"
  ]

  # The fields that a 304 does not change: the stored body has no content
  # coding more, and these fields tell about its bytes (section 3.2).
  @body_fields ["content-encoding", "content-length", "content-range"]

  @typedoc "The kind of the cache."
  @type kind :: :shared | :private

  @typedoc "The identity of a request in the cache key: see `identity/2`."
  @type identity :: {kind(), binary()}

  @typedoc "The directives of `Cache-Control`: the arguments of each name."
  @type directives :: %{String.t() => [String.t() | nil]}

  @typedoc "The header list of the network: the names are in lower case."
  @type fields :: [{String.t(), String.t()}]

  @typedoc """
  The times of an exchange with the server: the start of the request and the
  receipt of the head, as monotonic times, and the Unix time of the receipt.
  """
  @type times :: %{requested: integer(), received: integer(), clock: integer()}

  @typedoc """
  A stored response. `body` is `:unknown` for a redirect whose body the fetch
  did not keep.
  """
  @type item :: %{
          status: 200..599,
          headers: fields(),
          protocol: :http1 | :http2,
          body: binary() | :unknown,
          encoded_size: non_neg_integer(),
          vary: {[String.t()], binary()},
          date: integer(),
          requested: integer(),
          received: integer(),
          age: non_neg_integer(),
          lifetime: non_neg_integer(),
          grace: non_neg_integer(),
          validate?: boolean(),
          strict?: boolean()
        }

  # ---------------------------------------------------------------------------
  # Cache-Control
  # ---------------------------------------------------------------------------

  @doc """
  The directives of a request. RFC 9111 (section 5.4): `Pragma: no-cache` is the
  `no-cache` of a client that sends no `Cache-Control`.
  """
  @spec request_directives(Headers.t()) :: directives()
  def request_directives(headers) do
    case Headers.__get_lower__(headers, "cache-control") do
      nil -> headers |> Headers.__get_lower__("pragma") |> directives() |> Map.take(["no-cache"])
      value -> directives(value)
    end
  end

  @doc """
  The directives of a value of `Cache-Control`: `token [ "=" ( token /
  quoted-string ) ]`. A name has no case. A directive that has not this syntax
  has no effect on the next one.
  """
  @spec directives(String.t() | nil) :: directives()
  def directives(nil), do: %{}

  def directives(value) do
    value
    |> split()
    |> Enum.reduce(%{}, fn {name, argument}, directives ->
      Map.update(directives, String.downcase(name, :ascii), [argument], &[argument | &1])
    end)
  end

  defp split(value) do
    ~r/([^\s,="]+)(?:\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^\s,"]*)))?/
    |> Regex.scan(value, capture: :all_but_first)
    |> Enum.map(fn
      [name] -> {name, nil}
      [name, quoted] -> {name, quoted}
      [name, "", token] -> {name, token}
    end)
  end

  # The value of a directive in seconds, or `nil`. RFC 9111 (section 4.2.1)
  # encourages a cache to use the most restrictive value of a directive that is
  # present more than one time, and to consider a response with a value that is
  # not an integer to be stale.
  defp seconds(directives, name) do
    case directives do
      %{^name => arguments} -> arguments |> Enum.map(&delta_seconds/1) |> Enum.min()
      _not_present -> nil
    end
  end

  defp delta_seconds(argument) do
    if argument != nil and argument =~ ~r/\A\d+\z/,
      do: min(String.to_integer(argument), @max_seconds),
      else: 0
  end

  # ---------------------------------------------------------------------------
  # The key
  # ---------------------------------------------------------------------------

  @doc """
  The part of the cache key for the header fields that the caller gave. It is a
  digest: the store does not keep a credential.

  In a shared cache, it has each field that can identify the user, thus all the
  fields that are not in the list of the neutral fields. In a private cache, it
  has the two fields with the credentials of HTTP, because one user can have more
  than one account. In each cache, it has `Host`: this field changes the target
  of the request.

  It has the kind of the cache also: after a change of the setting, a shared
  cache must not give a response of the private one.
  """
  @spec identity(kind(), Headers.t()) :: identity()
  def identity(:private, headers),
    do: {:private, digest(["authorization", "cookie", "host"], headers)}

  def identity(:shared, headers) do
    names = for {name, _value} <- Headers.to_list(headers), do: String.downcase(name, :ascii)
    {:shared, digest(Enum.uniq(names) -- @neutral_fields, headers)}
  end

  @doc """
  The names in the header `Vary`: in lower case, sorted, each one time. `nil` for
  a value with the member `*`, which matches no request (section 4.1).
  """
  @spec vary(fields()) :: [String.t()] | nil
  def vary(fields) do
    names = fields |> values("vary") |> Enum.flat_map(&members/1) |> Enum.uniq() |> Enum.sort()
    if "*" not in names, do: names
  end

  defp members(value) do
    for member <- String.split(value, ","),
        name = member |> String.trim() |> String.downcase(:ascii),
        name != "",
        do: name
  end

  @doc """
  The digest of the values of the header fields `names` of a request. A field
  that is not present is different from an empty field.
  """
  @spec digest([String.t()], Headers.t()) :: binary()
  def digest(names, headers) do
    pairs =
      for name <- Enum.sort(names),
          value = Headers.__get_lower__(headers, name),
          do: {name, value}

    if pairs == [], do: "", else: :crypto.hash(:sha256, :erlang.term_to_binary(pairs))
  end

  # ---------------------------------------------------------------------------
  # Storing responses (section 3)
  # ---------------------------------------------------------------------------

  @doc """
  The stored response of a response to a GET request, or `nil` if the cache must
  not store it. `caller` has the header fields that the caller gave, and `sent`
  has all the fields of the request. The body comes later.
  """
  @spec store(kind(), Headers.t(), Headers.t(), {integer(), fields(), atom()}, times()) ::
          item() | nil
  def store(kind, caller, sent, {status, fields, protocol}, times) do
    directives = response_directives(fields)
    names = vary(fields)

    if names != nil and storable?(kind, caller, status, fields, directives) do
      fields = stored_fields(fields)
      validate? = Map.has_key?(directives, "no-cache")

      item =
        Map.merge(age(fields, times), %{
          status: status,
          headers: fields,
          protocol: protocol,
          body: "",
          encoded_size: 0,
          vary: {names, digest(names, sent)},
          requested: times.requested,
          received: times.received,
          lifetime: lifetime(kind, status, fields, directives, times),
          grace: seconds(directives, "stale-while-revalidate") || 0,
          validate?: validate?,
          strict?: validate? or strict?(kind, directives)
        })

      if useful?(item), do: item
    end
  end

  defp response_directives(fields),
    do: fields |> values("cache-control") |> Enum.join(",") |> directives()

  defp storable?(kind, caller, status, fields, directives) do
    status not in @refused_statuses and
      not (Map.has_key?(directives, "no-store") and not understood?(status, directives)) and
      (kind == :private or shared?(caller, fields, directives)) and
      cacheable?(kind, status, fields, directives)
  end

  # Section 5.2.2.3: a cache that knows the status code ignores `no-store`.
  defp understood?(status, directives),
    do: Map.has_key?(directives, "must-understand") and status in @heuristic_statuses

  defp shared?(caller, fields, directives) do
    not Map.has_key?(directives, "private") and
      values(fields, "set-cookie") == [] and
      (not Headers.__has_lower__(caller, "authorization") or
         any?(directives, ["must-revalidate", "public", "s-maxage"]))
  end

  defp cacheable?(kind, status, fields, directives) do
    status in @heuristic_statuses or
      any?(directives, ["public", "max-age", if(kind == :shared, do: "s-maxage", else: "private")]) or
      values(fields, "expires") != []
  end

  defp any?(directives, names), do: Enum.any?(names, &Map.has_key?(directives, &1))

  # A response with no freshness and no validator has no use. A response whose
  # age is larger than its lifetime at the receipt has a use: a request can accept
  # a stale response, with `max-stale` or the cache mode "force-cache".
  defp useful?(item), do: item.lifetime > 0 or item.grace > 0 or validators(item) != []

  # The fields that go in the store (section 3.1). A value from the network can
  # be a part of a larger binary, thus the store gets a copy.
  defp stored_fields(fields) do
    removed = fields |> values("connection") |> Enum.flat_map(&members/1)
    unstored = @unstored_fields ++ removed
    for {name, value} <- fields, name not in unstored, do: {Bytes.own(name), Bytes.own(value)}
  end

  # ---------------------------------------------------------------------------
  # Freshness (section 4.2)
  # ---------------------------------------------------------------------------

  # Section 4.2.1. An `Expires` that is not a date is a time in the past, and a
  # server with no `Date` gave the response at its receipt.
  defp lifetime(kind, status, fields, directives, times) do
    shared = if kind == :shared, do: seconds(directives, "s-maxage")

    case {shared || seconds(directives, "max-age"), values(fields, "expires")} do
      {nil, []} -> heuristic(kind, status, fields, directives, times)
      {nil, expires} -> max(expires(expires, times) - date(fields, times), 0)
      {seconds, _expires} -> seconds
    end
  end

  defp expires([value], times), do: HTTPDate.parse(value, times.clock) || 0
  defp expires(_values, _times), do: 0

  # Section 4.2.2: 10 % of the time since the last modification.
  defp heuristic(:shared, _status, _fields, _directives, _times), do: 0

  defp heuristic(:private, status, fields, directives, times) do
    with true <- status in @heuristic_statuses or Map.has_key?(directives, "public"),
         [value] <- values(fields, "last-modified"),
         modified when modified != nil <- HTTPDate.parse(value, times.clock) do
      (date(fields, times) - modified) |> div(10) |> max(0) |> min(@max_heuristic)
    else
      _no_heuristic -> 0
    end
  end

  # RFC 9110 (section 6.6.1): the date of a response with no `Date` is the time
  # of its receipt.
  defp date(fields, times) do
    with [value | _values] <- values(fields, "date"),
         date when date != nil <- HTTPDate.parse(value, times.clock) do
      date
    else
      _no_date -> times.clock
    end
  end

  # Section 4.2.3: the corrected initial age, in milliseconds. A value of `Age`
  # that is not valid has no effect (section 5.1).
  defp age(fields, times) do
    age_value =
      with [value | _values] <- values(fields, "age"),
           [_all, digits] <- Regex.run(~r/\A\s*(\d+)\s*(?:,|\z)/, value) do
        min(String.to_integer(digits), @max_seconds)
      else
        _no_age -> 0
      end

    date = date(fields, times)
    apparent_age = max(times.clock - date, 0) * 1_000
    corrected_age = age_value * 1_000 + milliseconds(times.received - times.requested)
    %{date: date, age: max(apparent_age, corrected_age)}
  end

  @doc "The current age of a stored response in milliseconds, at the monotonic time `now`."
  @spec current_age(item(), integer()) :: non_neg_integer()
  def current_age(item, now), do: item.age + milliseconds(now - item.received)

  defp milliseconds(time), do: System.convert_time_unit(time, :native, :millisecond)

  # Section 4.2.4: these directives of the response prohibit its use after its
  # freshness lifetime.
  defp strict?(kind, directives) do
    names = [
      "must-revalidate" | if(kind == :shared, do: ["proxy-revalidate", "s-maxage"], else: [])
    ]

    any?(directives, names)
  end

  @doc """
  The use of a stored response for a request with the directives `directives`,
  at the monotonic time `now` (sections 4 and 5.2.1):

    * `:use`: the response answers the request;
    * `:refresh`: the response answers the request, and a request in the
      background validates it: `stale-while-revalidate` of RFC 5861;
    * `:validate`: the server must validate the response first.
  """
  @spec decide(item(), directives(), integer()) :: :use | :refresh | :validate
  def decide(item, directives, now) do
    age = current_age(item, now)
    left = item.lifetime * 1_000 - age

    cond do
      item.validate? or Map.has_key?(directives, "no-cache") -> :validate
      too_old?(age, seconds(directives, "max-age")) -> :validate
      left > (seconds(directives, "min-fresh") || 0) * 1_000 -> :use
      item.strict? or Map.has_key?(directives, "min-fresh") -> :validate
      true -> decide_stale(item, directives, -left)
    end
  end

  defp too_old?(_age, nil), do: false
  defp too_old?(_age, 0), do: true
  defp too_old?(age, max_age), do: age > max_age * 1_000

  # `staleness` is the time in milliseconds after the freshness lifetime.
  defp decide_stale(item, directives, staleness) do
    cond do
      staleness <= max_stale(directives) -> :use
      Map.has_key?(directives, "max-age") -> :validate
      staleness < item.grace * 1_000 -> :refresh
      true -> :validate
    end
  end

  # `max-stale` with no argument permits each age. `:infinity` is more than each
  # integer in the term order, and -1 permits no stale response.
  defp max_stale(%{"max-stale" => [nil | _arguments]}), do: :infinity

  defp max_stale(directives) do
    case seconds(directives, "max-stale") do
      nil -> -1
      seconds -> seconds * 1_000
    end
  end

  @doc """
  The header fields of a response from the cache with no validation: the field
  `Age` has the current age (section 4).
  """
  @spec aged_fields(item(), integer()) :: fields()
  def aged_fields(item, now) do
    age = item |> current_age(now) |> div(1_000) |> min(@max_seconds)
    List.keydelete(item.headers, "age", 0) ++ [{"age", Integer.to_string(age)}]
  end

  # ---------------------------------------------------------------------------
  # Validation (section 4.3)
  # ---------------------------------------------------------------------------

  @doc """
  The conditional header fields of a validation request, as the Fetch Standard
  specifies: `If-None-Match` with the `ETag`, and `If-Modified-Since` with the
  `Last-Modified` of the stored response.
  """
  @spec validators(item()) :: [{String.t(), String.t()}]
  def validators(item) do
    for {name, field} <- [{"If-None-Match", "etag"}, {"If-Modified-Since", "last-modified"}],
        [value | _values] <- [values(item.headers, field)],
        do: {name, value}
  end

  @doc """
  The stored response after an answer 304 to a validation request, or after a
  response to a HEAD request: "Freshening Stored Responses upon Validation"
  (section 4.3.4). Returns `{:keep, item}`, or `{:drop, item}` when the cache
  must not store the response any more.
  """
  @spec freshen(item(), kind(), Headers.t(), Headers.t(), fields(), times()) ::
          {:keep | :drop, item()}
  def freshen(item, kind, caller, sent, fields, times) do
    fresh = %{item | headers: update_fields(item.headers, fields)}

    with true <- same_tag?(item.headers, fields),
         %{} = stored <-
           store(kind, caller, sent, {item.status, fresh.headers, item.protocol}, times) do
      {:keep, %{stored | body: item.body, encoded_size: item.encoded_size}}
    else
      _not_storable -> {:drop, fresh}
    end
  end

  # A strong entity tag in the answer must be the one of the stored response:
  # else "the cache MUST NOT use the new response to update any stored
  # responses". Some servers send a weak form of a strong tag. A
  # `Last-Modified` is a weak validator, and the request had the one of the
  # stored response.
  defp same_tag?(stored, fields) do
    case {values(fields, "etag"), values(stored, "etag")} do
      {[], _stored} -> true
      {tags, tags} -> true
      {["W/" <> tag], [stored]} -> String.trim_leading(stored, "W/") == tag
      _other_tag -> false
    end
  end

  # Section 3.2. The fields `Age` and `Date` are those of the new answer: the
  # stored ones are about the first response.
  defp update_fields(stored, fields) do
    new = for {name, _value} = field <- stored_fields(fields), name not in @body_fields, do: field
    names = ["age", "date" | Enum.map(new, &elem(&1, 0))]
    Enum.reject(stored, fn {name, _value} -> name in names end) ++ new
  end

  @doc """
  "Freshening Responses with HEAD" (section 4.3.5): TRUE if the header fields of
  the response to a HEAD request are those of the same representation.
  """
  @spec same_representation?(item(), fields()) :: boolean()
  def same_representation?(item, fields) do
    Enum.all?(["etag", "last-modified", "content-length"], fn name ->
      values(fields, name) in [[], values(item.headers, name)]
    end)
  end

  # ---------------------------------------------------------------------------
  # The header fields
  # ---------------------------------------------------------------------------

  @doc "The values of the field `name` in a header list of the network."
  @spec values(fields(), String.t()) :: [String.t()]
  def values(fields, name), do: for({^name, value} <- fields, do: value)
end
