defmodule Web.PerformanceResourceTiming do
  @moduledoc """
  The times and the sizes of one fetch, as `PerformanceResourceTiming` of
  the Resource Timing Standard.

  Each `Web.fetch/2` of an `http:` or `https:` URL adds an entry to the
  timeline of its global object at the end of the body of the response, or
  at its network error: see "Resource Timing" in `Web.Performance`.

      Web.Performance.clear_resource_timings()
      response = Web.await(Web.fetch("https://example.com/"))
      _text = Web.await(Web.Response.text(response))
      [entry] = Web.Performance.get_entries_by_type("resource")
      entry.response_end - entry.request_start
      #=> 87.123 (the time changes for each fetch)

  The fields are the attributes of the Standard, in snake_case. The times
  are milliseconds from the time origin of `Web.Performance.now/0`, and 0
  is a time that the fetch did not have:

    * `name` - the URL of the request, before the redirects;
    * `entry_type` - `"resource"`;
    * `start_time` - the start of the fetch;
    * `duration` - `response_end` minus `start_time`;
    * `initiator_type` - `"fetch"`, or `"other"` for a fetch of a
      `Web.EventSource`;
    * `delivery_type` - `"cache"` for a response of the HTTP cache (the setting
      `:http_cache`), also after a validation, or `""`;
    * `next_hop_protocol` - the ALPN protocol of the connection:
      `"http/1.1"`, `"h2"`, or `"h2c"` (HTTP/2 with no TLS);
    * `worker_start` - the time before the handler of the setting
      `:service_worker` got the request, or 0 when the response came from the
      network;
    * `redirect_start` and `redirect_end` - the start of the fetch and the
      start of the request after the last redirect, or 0 with no redirect;
    * `fetch_start` - the start of the last request: after the redirects;
    * `domain_lookup_start` and `domain_lookup_end` - the look-up of the
      addresses of the host. A host that is an IP address has no look-up.
      The connect does the look-up when the transport options of the
      connection have `:ip`, `:ifaddr`, `:tcp_module`, or `:inet_backend`,
      or when `:kernel` uses a different TCP module or backend. In these
      cases, the two times are `connect_start`;
    * `connect_start` and `connect_end` - the connect, with the TLS
      handshake;
    * `secure_connection_start` - `connect_start` with TLS, or 0 with no
      TLS: `:ssl.connect/4` does the TCP connect and the TLS handshake in
      one call;
    * `request_start` - the send of the request;
    * `first_interim_response_start` - the first byte of the first
      interim response (1xx), or 0;
    * `final_response_headers_start` - the first byte of the final
      response;
    * `response_start` - `first_interim_response_start` when it is not 0,
      else `final_response_headers_start`;
    * `response_end` - the end of the body;
    * `worker_router_evaluation_start`, `worker_cache_lookup_start` - 0, and
      `worker_matched_router_source`, `worker_final_router_source` - `""`:
      the service worker has no static routes;
    * `transfer_size` - `encoded_body_size` plus 300. For a response of the HTTP
      cache, it is 0, or 300 after a validation;
    * `encoded_body_size` - the bytes of the body, before the content
      decoding;
    * `decoded_body_size` - the bytes of the body, after the content
      decoding;
    * `response_status` - the status of the response, or 0;
    * `render_blocking_status` - `"non-blocking"`;
    * `content_type` - the minimized MIME type of the response:
      `"text/javascript"`, `"application/json"`, `"image/svg+xml"`,
      `"application/xml"`, or `""`;
    * `content_encoding` - the content coding of the response: for example
      `"gzip"`, `"multiple"`, `"@unknown"`, or `""`;
    * `server_timing` - the metrics of the header `Server-Timing`: a list of
      `Web.PerformanceServerTiming`.

  A connection that an earlier request opened gives no times of its own:
  the times of the look-up and of the connect are `fetch_start`, as the
  steps "clamp and coarsen connection timing info" of the Fetch Standard
  specify.

  A network error gives an entry with only `start_time`, `fetch_start`,
  `response_end`, and `duration`: each other time and size is 0. The
  strings other than `name`, `entry_type`, `initiator_type`, and
  `render_blocking_status` are empty, and `server_timing` is `[]`.
  """

  # The fields are the 33 attributes of the Standard: the map of the
  # struct has more than 32 keys.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct name: "",
            entry_type: "resource",
            start_time: 0.0,
            duration: 0.0,
            initiator_type: "fetch",
            delivery_type: "",
            next_hop_protocol: "",
            worker_start: 0.0,
            redirect_start: 0.0,
            redirect_end: 0.0,
            fetch_start: 0.0,
            domain_lookup_start: 0.0,
            domain_lookup_end: 0.0,
            connect_start: 0.0,
            connect_end: 0.0,
            secure_connection_start: 0.0,
            request_start: 0.0,
            final_response_headers_start: 0.0,
            first_interim_response_start: 0.0,
            response_start: 0.0,
            response_end: 0.0,
            worker_router_evaluation_start: 0.0,
            worker_cache_lookup_start: 0.0,
            worker_matched_router_source: "",
            worker_final_router_source: "",
            transfer_size: 0,
            encoded_body_size: 0,
            decoded_body_size: 0,
            response_status: 0,
            render_blocking_status: "non-blocking",
            content_type: "",
            content_encoding: "",
            server_timing: []

  @typedoc "An entry of Resource Timing. The fields are the attributes: see above."
  @type t :: %__MODULE__{
          name: String.t(),
          entry_type: String.t(),
          start_time: float(),
          duration: float(),
          initiator_type: String.t(),
          delivery_type: String.t(),
          next_hop_protocol: String.t(),
          worker_start: float(),
          redirect_start: float(),
          redirect_end: float(),
          fetch_start: float(),
          domain_lookup_start: float(),
          domain_lookup_end: float(),
          connect_start: float(),
          connect_end: float(),
          secure_connection_start: float(),
          request_start: float(),
          final_response_headers_start: float(),
          first_interim_response_start: float(),
          response_start: float(),
          response_end: float(),
          worker_router_evaluation_start: float(),
          worker_cache_lookup_start: float(),
          worker_matched_router_source: String.t(),
          worker_final_router_source: String.t(),
          transfer_size: non_neg_integer(),
          encoded_body_size: non_neg_integer(),
          decoded_body_size: non_neg_integer(),
          response_status: non_neg_integer(),
          render_blocking_status: String.t(),
          content_type: String.t(),
          content_encoding: String.t(),
          server_timing: [Web.PerformanceServerTiming.t()]
        }

  # The attributes of `toJSON()`, in the sequence of the interface.
  @json [
    initiator_type: "initiatorType",
    delivery_type: "deliveryType",
    next_hop_protocol: "nextHopProtocol",
    worker_start: "workerStart",
    redirect_start: "redirectStart",
    redirect_end: "redirectEnd",
    fetch_start: "fetchStart",
    domain_lookup_start: "domainLookupStart",
    domain_lookup_end: "domainLookupEnd",
    connect_start: "connectStart",
    connect_end: "connectEnd",
    secure_connection_start: "secureConnectionStart",
    request_start: "requestStart",
    final_response_headers_start: "finalResponseHeadersStart",
    first_interim_response_start: "firstInterimResponseStart",
    response_start: "responseStart",
    response_end: "responseEnd",
    worker_router_evaluation_start: "workerRouterEvaluationStart",
    worker_cache_lookup_start: "workerCacheLookupStart",
    worker_matched_router_source: "workerMatchedRouterSource",
    worker_final_router_source: "workerFinalRouterSource",
    transfer_size: "transferSize",
    encoded_body_size: "encodedBodySize",
    decoded_body_size: "decodedBodySize",
    response_status: "responseStatus",
    render_blocking_status: "renderBlockingStatus",
    content_type: "contentType",
    content_encoding: "contentEncoding"
  ]

  @doc """
  Returns the data of `toJSON()`: a map with the attributes of
  `PerformanceEntry` and of this interface. The attribute `serverTiming`
  is a list of the data of `Web.PerformanceServerTiming.to_json/1`.

  ## Examples

      iex> entry = %Web.PerformanceResourceTiming{name: "https://example.com/", response_status: 200}
      iex> json = Web.PerformanceResourceTiming.to_json(entry)
      iex> {json["name"], json["entryType"], json["initiatorType"], json["responseStatus"]}
      {"https://example.com/", "resource", "fetch", 200}
      iex> json["serverTiming"]
      []
  """
  @spec to_json(t()) :: %{String.t() => term()}
  def to_json(%__MODULE__{} = entry) do
    json =
      for {field, key} <- @json,
          into: Web.Performance.__entry_json__(entry),
          do: {key, Map.fetch!(entry, field)}

    metrics = Enum.map(entry.server_timing, &Web.PerformanceServerTiming.to_json/1)
    Map.put(json, "serverTiming", metrics)
  end
end
