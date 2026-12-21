defmodule Web.EventSource do
  @moduledoc ~S"""
  A client of server-sent events, as `EventSource` of the HTML Standard.

  The event source fetches its URL with `Web.fetch/2`, and reads the body
  of the response as an event stream (`text/event-stream`). Each event of
  the stream arrives as an event of the event source. When the connection
  closes, the event source connects again after a wait.

      source = Web.EventSource.new("https://example.com/updates")

      Web.EventSource.onmessage(source, fn event ->
        IO.puts("#{event.last_event_id}: #{event.data}")
      end)

      Web.EventSource.add_event_listener(source, "price", fn event ->
        IO.puts("price: #{event.data}")
      end)

      # Later:
      Web.EventSource.close(source)

  ## The connection

  `new/2` starts the connection at once. The request has the method
  `GET`, the header `Accept: text/event-stream`, the cache mode
  `"no-store"`, and the mode `"cors"`. Its credentials mode is `"include"`
  with `with_credentials: true`, else `"same-origin"`. A server runtime has
  no CORS: see `Web.Request`. The entry of Resource Timing of each fetch
  goes to the global object of the holder, with the initiator type
  `"other"`.

  The response decides what occurs:

    * the status 200 with the MIME type `text/event-stream` (parameters,
      such as `charset`, have no effect) opens the connection: the ready
      state becomes `open/0`, and the event `open` fires. The body is an
      event stream, always in UTF-8;
    * a different status or MIME type fails the connection: the ready
      state becomes `closed/0`, the event `error` fires, and the event
      source does not connect again. A redirect is followed first;
    * a network error, the end of the body, and a network error in the
      body reestablish the connection: the ready state becomes
      `connecting/0`, the event `error` fires, and the event source
      connects again after a wait. The request of a new connection has the
      header `Last-Event-ID` when the last event ID is not empty;
    * a network error for a URL whose scheme is not `http:` or `https:`, or
      for a URL with a bad port, fails the connection: each new connection
      would give the same error;
    * a line or the data of one event that is larger than the setting
      `event_source_max_event_size` fails the connection. The default
      limit is 64 MiB.

  ## The wait before a new connection

  The reconnection time is 3000 ms. The field `retry` of the stream
  changes it. A value larger than 4294967295 ms (about 49 days) gives that
  time. The HTML Standard permits a user agent to wait more, and an
  exponential backoff after a failed attempt:

    * the wait is never shorter than the setting
      `event_source_min_reconnection_time` (500 ms by default). Thus a
      stream with `retry: 0` that ends at once does not make a new
      connection with no wait;
    * a failed attempt is a network error before the response. The first
      failed attempt waits the reconnection time. Each next failed attempt
      in a row doubles the wait, up to the setting
      `event_source_max_backoff` (60000 ms by default), but never to a
      wait shorter than the reconnection time. A response that opens the
      connection starts the count again.

  ## Events

    * `open` - a `Web.Event`, when the connection opens;
    * `message` - a `Web.MessageEvent` for each event of the stream with
      no field `event`. An event of the stream with a field `event` has the
      type of that field, for example `price`. `data` is the text of the
      fields `data`, `origin` is the origin of the URL of the response
      (after the redirects), and `last_event_id` is the last event ID;
    * `error` - a `Web.Event`, when the connection closes or fails.

  The events of the event source have `is_trusted: true`.

  ## Listeners

  The event source fires its events in its process, one event at a time,
  in the sequence of the HTML Standard. The same process reads the body,
  and it reads the next bytes only after the listeners of the earlier
  events returned. Thus a slow listener slows the stream, and the server
  waits for it. A function of this module that a different process calls
  during a slow listener, such as `add_event_listener/4`, waits for that
  listener too. Only `ready_state/1`, `url/1`, `with_credentials?/1`, and
  `close/1` do not wait. A listener can call each function of this module,
  also on its event source. A value that a listener throws goes to the
  log, and the event source continues.

  The listener steps are those of the DOM Standard: see
  `Web.EventTarget`. `dispatch_event/2` runs the listeners in the calling
  process, before it returns.

  `new/2` starts the connection at once: add the listeners just after it.
  An event that fires before a listener is added does not go to that
  listener. In a browser, the events come in later tasks, after the script
  that made the event source. A fetch that fails at once, for example of
  a URL whose scheme is not `http:` or `https:`, can fire its event `error`
  before the caller adds a listener: `ready_state/1` then gives
  `closed/0`.

  ## Lifetime

  The VM cannot tell when an event source has no more references. An event
  source stays until one of these occurs:

    * a process calls `close/1` with the event source. The process of the
      event source ignores a close of a process that has only its pid;
    * its holder stops. The holder is the process that made the event
      source.

  A failed connection does not stop the event source: its listeners stay
  until one of these occurs. Then the fetch stops, its connection closes,
  the wait stops, and the process of the event source stops. Close an
  event source when the work is complete, or use `Web.using/2`. A function
  on an event source that is closed has no effect and gives no error, as
  in a browser.

  ## Settings

    * `config :web, receive_timeout: ms` - the time limit of each read of
      `Web.fetch/2`. A stream that gives no bytes for this time is a
      network error: the event source connects again. A server that sends
      a comment line (`:`) more often keeps the connection.
    * `config :web, headers_timeout: ms` - the time limit of the response
      head of each fetch, from the send of the request to the end of the
      final head. An interim response (1xx) does not start it again, also
      when the server sends with no gap. At the limit, the event source
      connects again. The stream after the head has no such limit.
    * `config :web, event_source_min_reconnection_time: ms` - the shortest
      wait before a new connection, 500 ms by default. `0` gives the
      reconnection time of the stream with no minimum.
    * `config :web, event_source_max_backoff: ms` - the longest wait of the
      backoff after failed attempts in a row, 60000 ms by default. `0`
      gives no backoff: each wait is the reconnection time.
    * `config :web, event_source_max_event_size: bytes` - the largest size
      of a line of the stream and of the data of one event, in bytes,
      before "UTF-8 decode". A larger one fails the connection: the ready
      state becomes `closed/0`, the event `error` fires, the connection
      closes, and the event source keeps none of its bytes. The default
      is 67108864 (64 MiB), as the default of the largest message of a
      `Web.WebSocket`. `:infinity` gives no limit: a server can then send
      a line that fills the memory.

  The event source reads the settings when `new/2` makes it. A value that
  is not valid raises `ArgumentError` in `new/2`.
  """

  alias Web.EventTarget
  alias Web.Internal.EventSource, as: Engine
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.Secret

  @enforce_keys [:address, :url, :with_credentials, :ready]
  defstruct [:address, :url, :with_credentials, :ready]

  @typedoc "A callback for an event of the event source."
  @type callback :: (Web.MessageEvent.t() | Web.Event.t() -> any()) | (-> any())

  @typedoc """
  A handle to one event source. The fields are private: use `url/1`,
  `with_credentials?/1`, and `ready_state/1`.
  """
  @type t :: %__MODULE__{
          address: pid(),
          url: String.t(),
          with_credentials: boolean(),
          ready: :atomics.atomics_ref()
        }

  @doc """
  Makes an event source for the URL, and starts the connection, as the
  constructor `new EventSource(url, eventSourceInitDict)`.

  The URL is a string or a `Web.URL`. The library has no document, thus no
  base URL: the URL must be absolute. The process that calls this function
  is the holder of the event source.

  ## Options

  The member of `EventSourceInit`, as a keyword list or a map:

    * `:with_credentials` - `true` gives the credentials mode `"include"`.
      The default is `false`.

  Raises `Web.DOMException` with the name `SyntaxError` for a URL that is
  not valid, and `Web.TypeError` for an option that is not a boolean.

  ## Examples

      iex> source = Web.EventSource.new("ftp://example.com/updates", with_credentials: true)
      iex> {Web.EventSource.url(source), Web.EventSource.with_credentials?(source)}
      {"ftp://example.com/updates", true}
      iex> Web.EventSource.close(source)
      :ok
      iex> Web.EventSource.ready_state(source) == Web.EventSource.closed()
      true

      iex> Web.EventSource.new("/updates")
      ** (Web.DOMException) The URL is not valid: "/updates"
  """
  @spec new(String.t() | Web.URL.t(), keyword() | map()) :: t()
  def new(url, init \\ []) do
    with_credentials = with_credentials!(init)
    Engine.new(parse_url!(url), with_credentials, self())
  end

  # The steps "encoding-parsing a URL" with no base URL. A failure throws a
  # `SyntaxError`.
  defp parse_url!(%Web.URL{} = url), do: url
  defp parse_url!(url), do: url |> url_string() |> parse_string!()

  defp url_string(nil), do: "null"
  defp url_string(url), do: to_string(url)

  # The message has no password: see `Web.Internal.Secret`.
  defp parse_string!(url) do
    Web.URL.new(url)
  rescue
    Web.TypeError ->
      message = "The URL is not valid: #{inspect(Secret.text(url))}"
      reraise Web.DOMException, [name: "SyntaxError", message: message], __STACKTRACE__
  end

  # The member `withCredentials` of the dictionary `EventSourceInit`.
  defp with_credentials!(init) when is_list(init),
    do: boolean!(List.keyfind(init, :with_credentials, 0))

  defp with_credentials!(init) when is_map(init), do: boolean!(Map.get(init, :with_credentials))

  defp with_credentials!(init) do
    raise Web.TypeError, "The options must be a keyword list or a map, got: #{inspect(init)}"
  end

  defp boolean!({:with_credentials, value}), do: boolean!(value)
  defp boolean!(nil), do: false
  defp boolean!(value) when is_boolean(value), do: value

  defp boolean!(value) do
    raise Web.TypeError, "The option with_credentials must be a boolean, got: #{inspect(value)}"
  end

  @doc """
  Returns the URL of the event source, as the attribute `url`: the
  serialization of the parsed URL.
  """
  @spec url(t()) :: String.t()
  def url(%__MODULE__{url: url}), do: url

  @doc """
  Returns `true` when the credentials mode of the requests is `"include"`,
  as the attribute `withCredentials`.
  """
  @spec with_credentials?(t()) :: boolean()
  def with_credentials?(%__MODULE__{with_credentials: with_credentials}), do: with_credentials

  @doc """
  Returns the state of the connection, as the attribute `readyState`:
  `connecting/0`, `open/0`, or `closed/0`. The function sends no message.
  """
  @spec ready_state(t()) :: 0 | 1 | 2
  def ready_state(%__MODULE__{} = source), do: Engine.ready_state(source)

  @doc "The ready state `CONNECTING`: the event source connects, or waits to connect again."
  @spec connecting() :: 0
  def connecting, do: 0

  @doc "The ready state `OPEN`: the connection is open, and the events arrive."
  @spec open() :: 1
  def open, do: 1

  @doc "The ready state `CLOSED`: the connection failed, or `close/1` closed it."
  @spec closed() :: 2
  def closed, do: 2

  @doc "Returns the callback of the event `open`, as the attribute `onopen`, or `nil`."
  @spec onopen(t()) :: callback() | nil
  def onopen(%__MODULE__{} = source), do: get_handler(source, "open")

  @doc "Sets the callback of the event `open`. `nil` removes it. Returns the event source."
  @spec onopen(t(), callback() | nil) :: t()
  def onopen(%__MODULE__{} = source, callback), do: set_handler(source, "open", callback)

  @doc "Returns the callback of the event `message`, as the attribute `onmessage`, or `nil`."
  @spec onmessage(t()) :: callback() | nil
  def onmessage(%__MODULE__{} = source), do: get_handler(source, "message")

  @doc "Sets the callback of the event `message`. `nil` removes it. Returns the event source."
  @spec onmessage(t(), callback() | nil) :: t()
  def onmessage(%__MODULE__{} = source, callback), do: set_handler(source, "message", callback)

  @doc "Returns the callback of the event `error`, as the attribute `onerror`, or `nil`."
  @spec onerror(t()) :: callback() | nil
  def onerror(%__MODULE__{} = source), do: get_handler(source, "error")

  @doc "Sets the callback of the event `error`. `nil` removes it. Returns the event source."
  @spec onerror(t(), callback() | nil) :: t()
  def onerror(%__MODULE__{} = source, callback), do: set_handler(source, "error", callback)

  defp get_handler(source, type), do: Store.request(source.address, {:get_handler, type}, nil)

  defp set_handler(source, type, callback)
       when is_nil(callback) or is_function(callback, 0) or is_function(callback, 1) do
    _ok = Store.request(source.address, {:set_handler, type, callback}, :ok)
    source
  end

  defp set_handler(_source, _type, callback) do
    raise Web.TypeError,
          "The callback must be a function with 0 or 1 arguments, or nil, got: " <>
            inspect(callback)
  end

  @doc """
  Adds a listener for an event of the event source, as
  `addEventListener()`. Returns the event source.

  The options are those of `Web.EventTarget.add_event_listener/4`:
  `:capture`, `:passive`, `:once`, and `:signal`.
  """
  @spec add_event_listener(t(), String.t() | atom(), callback(), keyword() | map() | boolean()) ::
          t()
  def add_event_listener(%__MODULE__{} = source, type, callback, options \\ %{})
      when is_function(callback, 0) or is_function(callback, 1) do
    EventTarget.add_event_listener(source, type, callback, options)
  end

  @doc """
  Removes the listener with the type, the callback, and the capture of the
  options, as `removeEventListener()`. Returns the event source.
  """
  @spec remove_event_listener(
          t(),
          String.t() | atom(),
          callback(),
          keyword() | map() | boolean()
        ) :: t()
  def remove_event_listener(%__MODULE__{} = source, type, callback, options \\ %{})
      when is_function(callback, 0) or is_function(callback, 1) do
    EventTarget.remove_event_listener(source, type, callback, options)
  end

  @doc """
  Dispatches an event to the event source, as `dispatchEvent()`. Returns
  `{source, result}`: the result is `false` when a listener canceled the
  event, and `true` in each other case.

  The listeners run in the calling process, before the function returns.
  See `Web.EventTarget.dispatch_event/2`.
  """
  @spec dispatch_event(t(), Web.Event.event()) :: {t(), boolean()}
  def dispatch_event(%__MODULE__{} = source, event) when is_map(event) do
    EventTarget.dispatch_event(source, event)
  end

  @doc """
  Closes the event source, as `close()`: the fetch stops, and the ready
  state becomes `closed/0`.

  The function does not wait for the process of the event source. The
  event source starts no event after this function returns: a listener
  that runs now completes, and the listeners of its event that did not
  run yet run, as the DOM Standard specifies. Then the connection closes,
  and the process stops. A second call has no effect.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{} = source), do: Engine.close(source)

  defimpl Web.EventTarget.Protocol do
    def add_event_listener(source, type, callback, options) do
      :ok = Web.EventTarget.__add__(source.address, type, callback, options)
      source
    end

    def remove_event_listener(source, type, callback, capture) do
      :ok = Web.EventTarget.__remove__(source.address, type, callback, capture)
      source
    end

    def dispatch_event(source, event) do
      {source, Web.EventTarget.__dispatch__(source, source.address, event)}
    end
  end
end

defimpl Inspect, for: Web.EventSource do
  # The URL of the event source can have a password. The output has the fixed text
  # `[REDACTED]` in its place: see `Web.Internal.Secret`. `url/1` keeps the
  # password.
  def inspect(source, opts), do: Inspect.Any.inspect(Web.Internal.Secret.term(source), opts)
end
