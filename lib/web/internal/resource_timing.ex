defmodule Web.Internal.ResourceTiming do
  @moduledoc false

  # The fetch timing info of the Fetch Standard for a fetch of the HTTP
  # client, and the steps that make its `Web.PerformanceResourceTiming`
  # entry: "fetch response handover", "report timing", and "mark resource
  # timing" of the Resource Timing Standard.
  #
  # Each time is the value of `Web.Performance.now/0` at the step that the
  # Fetch Standard names: thus the times have the clock, the time origin,
  # and the resolution of `now/0`, and the steps "coarsen time" and
  # "convert fetch timestamp" change no value. A time that the fetch did
  # not have is 0.
  #
  # The fetch starts in the process that calls `Web.fetch/2`: `start/1`
  # takes the start time, and the global object of that process. The other
  # steps run in the process of the request: the timing info is in its
  # process dictionary. The entry goes to the resource timing buffer of the
  # global object with no message and no wait: see
  # `Web.Internal.ResourceTimingBuffer`.
  #
  # The process of the request does only the steps that need the time of
  # the end: it keeps the timing info, the status, and the values of the
  # headers that the entry reads, in a record. `entry/1` does the other
  # steps when a process reads the entry: the serialization of the URL,
  # the parse of the headers, the filtered coding, and the attributes. Thus
  # the end of a body does little work before the reader gets the end. The
  # record keeps a copy of each value of a header: a value of the HTTP
  # client can be a part of a larger binary.
  #
  # The library has no page: the response tainting is "basic", thus the
  # TAO check passes and the timing allow passed flag is set. The cache state
  # is the empty string, other than for a response of the HTTP cache: "local",
  # or "validated" after an answer 304.

  alias Web.Internal.Ascii
  alias Web.Internal.PerformanceTimeline
  alias Web.Internal.ResourceTimingBuffer
  alias Web.PerformanceResourceTiming
  alias Web.PerformanceServerTiming

  @key {__MODULE__, :info}

  # The global object and the initiator type of the fetches of a process
  # that fetches for a different global object: see `act_for/2`.
  @initiator {__MODULE__, :initiator}

  # The codings that are in the HTTP Content Coding Registry, and that the
  # content decoder of the library supports. The Registry has "identity",
  # but a response must not have it: it is not here.
  @codings ["br", "deflate", "gzip", "x-gzip", "zstd"]

  # The essences of a JavaScript MIME type, of the MIME Sniffing Standard.
  @javascript [
    "application/ecmascript",
    "application/javascript",
    "application/x-ecmascript",
    "application/x-javascript",
    "text/ecmascript",
    "text/javascript",
    "text/javascript1.0",
    "text/javascript1.1",
    "text/javascript1.2",
    "text/javascript1.3",
    "text/javascript1.4",
    "text/javascript1.5",
    "text/jscript",
    "text/livescript",
    "text/x-ecmascript",
    "text/x-javascript"
  ]

  @typedoc """
  The connection timing info of a connection: the times of the look-up of
  the name, of the connect, and of the start of the TLS handshake, and the
  ALPN negotiated protocol.
  """
  @type connection :: %{
          domain_lookup_start: float(),
          domain_lookup_end: float(),
          connection_start: float(),
          connection_end: float(),
          secure_connection_start: float(),
          alpn: String.t()
        }

  @typedoc """
  The parts of the timing info that the last request on the network gives:
  see `Web.Dispatcher.HTTP.Exchange.timing/0`. A response of the HTTP cache has
  its cache state in `:cache`.
  """
  @type network :: %{
          optional(:cache) => String.t(),
          connection: connection() | nil,
          request_start: float(),
          first_interim_start: float(),
          final_response_start: float(),
          encoded_size: non_neg_integer(),
          decoded_size: non_neg_integer(),
          codings: [String.t()]
        }

  @typedoc """
  The fetch timing info of a fetch, in the process of its request: the
  resource timing buffer of the global object, and the times and the URL
  of the timing info.
  """
  @type timing :: {ResourceTimingBuffer.t(), map()}

  @doc "The unsafe shared current time, as a time of `Web.Performance.now/0`."
  @spec now() :: float()
  def now, do: Web.Performance.now()

  @doc """
  The steps "fetch", in the process that calls `Web.fetch/2`: a new fetch
  timing info whose start time and post-redirect start time are now. The
  global object of the fetch is the global object of the process: its
  resource timing buffer gets the entry. The global object gets its
  buffer at its first fetch.

  The report timing steps return for a URL whose scheme is not an HTTP(S)
  scheme: a request with such a URL, or with no URL, has no timing info
  (`nil`), thus no entry.
  """
  @spec start(Web.Request.t()) :: timing() | nil
  def start(%Web.Request{url: %Web.URL{protocol: protocol} = url})
      when protocol in ["http:", "https:"] do
    start = now()

    {buffer, initiator_type} =
      case Process.get(@initiator) do
        nil -> {PerformanceTimeline.resources(true), "fetch"}
        initiator -> initiator
      end

    {buffer,
     %{
       # The request's URL: the first URL of the URL list. The entry
       # serializes it.
       url: url,
       initiator_type: initiator_type,
       start_time: start,
       redirect_start: 0.0,
       redirect_end: 0.0,
       post_redirect_start: start
     }}
  end

  def start(%Web.Request{}), do: nil

  @doc """
  The fetches of the calling process act for the global object of the
  resource timing buffer `buffer`, with the request's initiator type
  `initiator_type`: the process of a `Web.EventSource` fetches for the
  global object of its holder, with the initiator type "other".
  """
  @spec act_for(ResourceTimingBuffer.t(), String.t()) :: :ok
  def act_for(buffer, initiator_type) when is_binary(initiator_type) do
    _previous = Process.put(@initiator, {buffer, initiator_type})
    :ok
  end

  @doc "The timing info goes to the process of the request."
  @spec put(timing() | nil) :: :ok
  def put(nil), do: :ok

  def put(timing) do
    _previous = Process.put(@key, timing)
    :ok
  end

  @doc """
  The steps "HTTP-redirect fetch": the redirect end time and the
  post-redirect start time are now. The redirect start time is the start
  time at the first redirect.
  """
  @spec redirect() :: :ok
  def redirect do
    case Process.get(@key) do
      nil ->
        :ok

      {buffer, info} ->
        time = now()
        start = if info.redirect_start == 0.0, do: info.start_time, else: info.redirect_start

        put(
          {buffer, %{info | redirect_start: start, redirect_end: time, post_redirect_start: time}}
        )
    end
  end

  @doc """
  The service worker gave the response: the final service worker start time.
  """
  @spec worker_start(float()) :: :ok
  def worker_start(time) do
    case Process.get(@key) do
      nil -> :ok
      {buffer, info} -> put({buffer, Map.put(info, :worker_start, time)})
    end
  end

  @doc """
  The end of the body of the response, or the end of a response with no
  body: the steps "processResponseEndOfBody" of "fetch response handover",
  and the report timing steps with the global object of the fetch. The
  status and the headers are those of the final response.
  """
  @spec report(non_neg_integer(), [{String.t(), String.t()}], network()) :: :ok
  def report(status, headers, network) do
    end_time = now()

    with_info(fn info ->
      {:response, info, end_time, status, values(headers, "content-type"),
       values(headers, "server-timing"), network}
    end)
  end

  @typedoc """
  The data of an entry: the record that the process of the request keeps
  in the resource timing buffer.
  """
  @type entry_data ::
          {:response, map(), float(), non_neg_integer(), [String.t()], [String.t()], network()}
          | {:error, map(), float()}

  @doc """
  The entry of a record: the attributes of the Standard, and the parse of
  the headers `Content-Type` and `Server-Timing`.
  """
  @spec entry(entry_data()) :: PerformanceResourceTiming.t()
  def entry({:response, info, end_time, status, content_types, server_timings, network}) do
    connection = clamp(network.connection, info.post_redirect_start)
    first_interim = network.first_interim_start
    final_response = network.final_response_start
    cache = Map.get(network, :cache, "")

    %PerformanceResourceTiming{
      name: Web.URL.href(info.url),
      start_time: info.start_time,
      duration: end_time - info.start_time,
      initiator_type: Map.get(info, :initiator_type, "fetch"),
      next_hop_protocol: connection.alpn,
      worker_start: Map.get(info, :worker_start, 0.0),
      redirect_start: info.redirect_start,
      redirect_end: info.redirect_end,
      fetch_start: info.post_redirect_start,
      domain_lookup_start: connection.domain_lookup_start,
      domain_lookup_end: connection.domain_lookup_end,
      connect_start: connection.connection_start,
      connect_end: connection.connection_end,
      secure_connection_start: connection.secure_connection_start,
      request_start: network.request_start,
      final_response_headers_start: final_response,
      first_interim_response_start: first_interim,
      # The getter of `responseStart`.
      response_start: if(first_interim != 0.0, do: first_interim, else: final_response),
      response_end: end_time,
      delivery_type: if(cache == "", do: "", else: "cache"),
      transfer_size: transfer_size(cache, network.encoded_size),
      encoded_body_size: network.encoded_size,
      decoded_body_size: network.decoded_size,
      response_status: status,
      content_type: content_type(content_types),
      content_encoding: content_encoding(network.codings),
      # The server-timing headers of the timing info, and the getter of
      # `serverTiming`.
      server_timing: PerformanceServerTiming.__parse__(decode_split(server_timings) || [])
    }
  end

  # A network error: see `report_error/0`.
  def entry({:error, info, end_time}) do
    %PerformanceResourceTiming{
      name: Web.URL.href(info.url),
      initiator_type: Map.get(info, :initiator_type, "fetch"),
      start_time: info.start_time,
      duration: end_time - info.start_time,
      fetch_start: info.start_time,
      response_end: end_time
    }
  end

  # The getter of `transferSize`: the size of a header list is 300. An answer
  # 304 has only a header list.
  defp transfer_size("local", _encoded_size), do: 0
  defp transfer_size("validated", _encoded_size), do: 300
  defp transfer_size("", encoded_size), do: encoded_size + 300

  @doc """
  The values of the header `name` in a header list of names in lowercase,
  as copies: a value of the HTTP client can be a part of a larger binary.
  """
  @spec values([{String.t(), String.t()}], String.t()) :: [String.t()]
  def values(headers, name), do: for({^name, value} <- headers, do: :binary.copy(value))

  @doc """
  A network error: the steps "fetch response handover" with a response
  that is a network error. Its timing allow passed flag is not set: the
  entry has the opaque timing info, with only the start time and the end
  time, and the response status 0.

  The getter of `transferSize` of the Standard gives 300 for this entry:
  the cache mode is the empty string. The tests of WPT
  (`resource-timing/entries-for-network-errors.sub.https.html`) and the
  browsers give 0, as the section "Cross-origin Resources" says for a
  masked entry. The entry has 0.
  """
  @spec report_error() :: :ok
  def report_error do
    end_time = now()
    with_info(fn info -> {:error, info, end_time} end)
  end

  # The steps "mark resource timing": the record of the entry goes to the
  # resource timing buffer of the global object of the fetch. The request's
  # initiator type is "fetch", or the type of `act_for/2`.
  defp with_info(record) do
    case Process.get(@key) do
      nil -> :ok
      {buffer, info} -> ResourceTimingBuffer.add(buffer, record.(info))
    end
  end

  # ---------------------------------------------------------------------------
  # The connection timing info
  # ---------------------------------------------------------------------------

  @doc """
  The ALPN negotiated protocol of a connection: the ALPN protocol ID of its
  version of HTTP. HTTP/2 with no TLS has no ALPN: the Fetch Standard then
  permits a different descriptive string, and the ID of the registry for
  HTTP/2 over TCP is "h2c".
  """
  @spec alpn(:http | :https, :http1 | :http2) :: String.t()
  def alpn(_scheme, :http1), do: "http/1.1"
  def alpn(:https, :http2), do: "h2"
  def alpn(:http, :http2), do: "h2c"

  @doc """
  The steps "clamp and coarsen connection timing info". A connection that
  started before the post-redirect start time is a connection of an
  earlier request: each time is the post-redirect start time.

  The text of the Standard gives the secure connection start time the
  value of the connection end time in the second step, and the
  post-redirect start time in the first step, also for a connection with
  no TLS. The tests of WPT (`resource-timing/connection-reuse.html` and
  the invariants of `resources/entry-invariants.js`) and the browsers give
  0 for a connection with no TLS, and the time of the start of the
  handshake else. This function does that.
  """
  @spec clamp(connection() | nil, float()) :: connection()
  def clamp(nil, _default_start), do: clamp(connection(0.0, 0.0, 0.0, 0.0, 0.0, ""), 0.0)

  def clamp(%{connection_start: start} = connection, default_start) when start < default_start do
    secure = if connection.secure_connection_start == 0.0, do: 0.0, else: default_start

    connection(
      default_start,
      default_start,
      default_start,
      default_start,
      secure,
      connection.alpn
    )
  end

  def clamp(connection, _default_start), do: connection

  @doc "A connection timing info."
  @spec connection(float(), float(), float(), float(), float(), String.t()) :: connection()
  def connection(lookup_start, lookup_end, connect_start, connect_end, secure_start, alpn) do
    %{
      domain_lookup_start: lookup_start,
      domain_lookup_end: lookup_end,
      connection_start: connect_start,
      connection_end: connect_end,
      secure_connection_start: secure_start,
      alpn: alpn
    }
  end

  # ---------------------------------------------------------------------------
  # The response body info
  # ---------------------------------------------------------------------------

  @doc """
  The filtered coding of the steps "HTTP-network fetch": the content
  encoding of the response body info. `values` are the values of the
  header `Content-Encoding` of the response.
  """
  @spec content_encoding([String.t()]) :: String.t()
  def content_encoding(values) do
    case decode_split(values) do
      nil -> ""
      [coding] -> filter_coding(coding)
      _codings -> "multiple"
    end
  end

  defp filter_coding(coding) do
    coding = Ascii.downcase(coding)
    if coding == "" or coding in @codings, do: coding, else: "@unknown"
  end

  # The steps "extract a MIME type", then "minimize a supported MIME type"
  # of the MIME Sniffing Standard. The library has no MIME type that it
  # supports, as a browser supports images and style sheets: each other
  # type gives the empty string.
  defp content_type(values) do
    case essence(values) do
      nil -> ""
      essence -> minimize(essence)
    end
  end

  @doc """
  The essence of the MIME type of "extract a MIME type", or `nil` for a
  failure: the last value of the header `Content-Type` that is a MIME
  type, and that is not `*/*`.
  """
  @spec extract_mime_type([{String.t(), String.t()}]) :: String.t() | nil
  def extract_mime_type(headers), do: headers |> values("content-type") |> essence()

  # The values of the headers `Content-Type`.
  defp essence(values) do
    for value <- decode_split(values) || [],
        essence = Web.MIME.essence(value),
        essence not in [nil, "*/*"],
        reduce: nil,
        do: (_previous -> essence)
  end

  @doc "The steps \"minimize a supported MIME type\", for an essence."
  @spec minimize(String.t()) :: String.t()
  def minimize(essence) when essence in @javascript, do: "text/javascript"

  def minimize(essence) do
    [_type, subtype] = String.split(essence, "/", parts: 2)

    cond do
      String.ends_with?(subtype, "+json") or essence in ["application/json", "text/json"] ->
        "application/json"

      essence == "image/svg+xml" ->
        "image/svg+xml"

      String.ends_with?(subtype, "+xml") or essence in ["text/xml", "application/xml"] ->
        "application/xml"

      true ->
        ""
    end
  end

  @doc """
  The steps "get, decode, and split" of the Fetch Standard: the values of
  the header `name` in `headers`, a list of names in lowercase and values,
  or `nil` when the list has no such header. A comma in a quoted string
  does not split.
  """
  @spec get_decode_split([{String.t(), String.t()}], String.t()) :: [String.t()] | nil
  def get_decode_split(headers, name), do: headers |> values(name) |> decode_split()

  defp decode_split([]), do: nil
  defp decode_split(values), do: values |> Enum.join(", ") |> isomorphic_decode() |> split("", [])

  # The header value is bytes: each byte is one code point.
  defp isomorphic_decode(value), do: :unicode.characters_to_binary(value, :latin1)

  defp split("", value, values), do: Enum.reverse([trim(value) | values])
  defp split("," <> rest, value, values), do: split(rest, "", [trim(value) | values])

  defp split("\"" <> rest, value, values) do
    {quoted, rest} = quoted(rest, "\"")
    split(rest, value <> quoted, values)
  end

  defp split(<<char::utf8, rest::binary>>, value, values),
    do: split(rest, value <> <<char::utf8>>, values)

  # The steps "collect an HTTP quoted string", with no extract of the
  # value: the quotes and the backslashes stay.
  defp quoted("\"" <> rest, acc), do: {acc <> "\"", rest}

  defp quoted("\\" <> <<char::utf8, rest::binary>>, acc),
    do: quoted(rest, acc <> "\\" <> <<char::utf8>>)

  defp quoted("\\", acc), do: {acc <> "\\", ""}
  defp quoted(<<char::utf8, rest::binary>>, acc), do: quoted(rest, acc <> <<char::utf8>>)
  defp quoted("", acc), do: {acc, ""}

  # Removes each HTTP tab or space at the start and at the end.
  defp trim(value), do: :string.trim(value, :both, ~c" \t")
end
