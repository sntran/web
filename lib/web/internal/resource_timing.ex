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
  # takes the start time, and the timeline of the global object of that
  # process. The other steps run in the process of the request: the timing
  # info is in its process dictionary.
  #
  # The library has no page: the response tainting is "basic", thus the
  # TAO check passes and the timing allow passed flag is set. The library
  # has no HTTP cache: the cache state is the empty string.

  alias Web.Internal.Ascii
  alias Web.Internal.PerformanceTimeline
  alias Web.PerformanceResourceTiming
  alias Web.PerformanceServerTiming

  @key {__MODULE__, :info}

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
  see `Web.Dispatcher.HTTP.Exchange.timing/0`.
  """
  @type network :: %{
          connection: connection() | nil,
          request_start: float(),
          first_interim_start: float(),
          final_response_start: float(),
          encoded_size: non_neg_integer(),
          decoded_size: non_neg_integer(),
          content_encoding: String.t()
        }

  @doc "The unsafe shared current time, as a time of `Web.Performance.now/0`."
  @spec now() :: float()
  def now, do: Web.Performance.now()

  @doc """
  The steps "fetch", in the process that calls `Web.fetch/2`: a new fetch
  timing info whose start time and post-redirect start time are now. The
  global object of the fetch is the global object of the process: its
  timeline gets the entry.

  The report timing steps return for a URL whose scheme is not an HTTP(S)
  scheme: a request with such a URL, or with no URL, has no timing info
  (`nil`), thus no entry.
  """
  @spec start(Web.Request.t()) :: map() | nil
  def start(%Web.Request{url: %Web.URL{protocol: protocol} = url})
      when protocol in ["http:", "https:"] do
    start = now()

    %{
      timeline: PerformanceTimeline.share(),
      # The request's URL: the first URL of the URL list.
      url: Web.URL.href(url),
      start_time: start,
      redirect_start: 0.0,
      redirect_end: 0.0,
      post_redirect_start: start
    }
  end

  def start(%Web.Request{}), do: nil

  @doc "The timing info goes to the process of the request."
  @spec put(map() | nil) :: :ok
  def put(nil), do: :ok

  def put(info) do
    _previous = Process.put(@key, info)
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

      info ->
        time = now()
        start = if info.redirect_start == 0.0, do: info.start_time, else: info.redirect_start
        put(%{info | redirect_start: start, redirect_end: time, post_redirect_start: time})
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
      connection = clamp(network.connection, info.post_redirect_start)
      first_interim = network.first_interim_start
      final_response = network.final_response_start

      %PerformanceResourceTiming{
        name: info.url,
        start_time: info.start_time,
        duration: end_time - info.start_time,
        next_hop_protocol: connection.alpn,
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
        # The getter of `transferSize`: the cache mode is the empty string.
        transfer_size: network.encoded_size + 300,
        encoded_body_size: network.encoded_size,
        decoded_body_size: network.decoded_size,
        response_status: status,
        content_type: content_type(headers),
        content_encoding: network.content_encoding,
        # The server-timing headers of the timing info, and the getter of
        # `serverTiming`.
        server_timing:
          PerformanceServerTiming.__parse__(get_decode_split(headers, "server-timing") || [])
      }
    end)
  end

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

    with_info(fn info ->
      %PerformanceResourceTiming{
        name: info.url,
        start_time: info.start_time,
        duration: end_time - info.start_time,
        fetch_start: info.start_time,
        response_end: end_time
      }
    end)
  end

  # The steps "mark resource timing": the entry goes to the timeline of the
  # global object of the fetch. The request's initiator type is "fetch".
  defp with_info(entry) do
    case Process.get(@key) do
      nil -> :ok
      info -> PerformanceTimeline.add_resource(info.timeline, entry.(info))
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
  encoding of the response body info. `headers` is the header list of the
  response.
  """
  @spec content_encoding([{String.t(), String.t()}]) :: String.t()
  def content_encoding(headers) do
    case get_decode_split(headers, "content-encoding") do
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
  defp content_type(headers) do
    case extract_mime_type(headers) do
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
  def extract_mime_type(headers) do
    for value <- get_decode_split(headers, "content-type") || [],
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
  def get_decode_split(headers, name) do
    case for({^name, value} <- headers, do: value) do
      [] -> nil
      values -> values |> Enum.join(", ") |> isomorphic_decode() |> split("", [])
    end
  end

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
