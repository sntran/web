defmodule Web.Application do
  @moduledoc false

  use Application

  alias Web.Internal.Ascii
  alias Web.Internal.Crypto.Algorithm
  alias Web.Internal.LazyStream

  @impl true
  def start(_type, _args) do
    Web.Performance.put_time_origin()
    put_user_agent()
    # The algorithms of the Web Cryptography API that `:crypto` of this
    # node has, for example ML-KEM only with OpenSSL 3.5 or later, and the
    # functions that only some versions of `:crypto` have.
    Algorithm.put_registry()

    children = [
      # The groups of the broadcast channels. The scope has its own name,
      # thus it does not conflict with a `:pg` scope of the application.
      Web.BroadcastChannel.Adapter.PG,
      # The servers of the message ports, the broadcast channels, and the
      # sockets.
      {DynamicSupervisor, name: Web.HandleSupervisor, strategy: :one_for_one},
      # The blob URL store of `Web.URL.create_object_url/1`.
      Web.Internal.BlobURLStore,
      # The processes of the objects that started with no process: the
      # streams, the abort signals, and the governors. See
      # `Web.Internal.LazyStream`, `Web.Internal.SignalProcess`, and
      # `Web.CountingGovernor`.
      {Registry,
       keys: :unique, name: LazyStream.registry(), partitions: System.schedulers_online()},
      # The aborts of the signals. It uses the registry.
      Web.Internal.AbortStore,
      Web.URLPattern.Cache,
      # The caches of `Web.CacheStorage`: see `Web.Internal.CacheStore`.
      Web.Internal.CacheStore,
      # The responses of the HTTP cache of `Web.fetch/2`: see
      # `Web.Internal.HTTPCache.Store`. It is empty with no `:http_cache`.
      Web.Internal.HTTPCache.Store,
      # The lock manager of the Web Locks API, one for the node. A request
      # sends one message to its name: see `Web.Internal.LockManager`.
      Web.Internal.LockManager,
      # The pools of the HTTP connections. The function reads the setting
      # `:http_protocols` each time the pools start.
      %{id: Web.Dispatcher.HTTP, start: {__MODULE__, :start_http, []}, type: :supervisor}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Web.Supervisor)
  end

  @default_connect_timeout 10_000
  @default_send_timeout 30_000
  @default_headers_timeout 300_000
  @default_unread_body_timeout 300_000
  @default_max_content_codings 5
  @default_max_array_buffer_length 4_294_967_296
  @default_max_brotli_windows 33_554_432
  @default_cache_quota 67_108_864
  @default_http_cache_quota 67_108_864
  @default_http_protocols [:http1]

  # The defaults of `web_socket/2`.
  @web_socket_defaults %{
    web_socket_idle_timeout: 60_000,
    web_socket_max_message_size: 67_108_864,
    web_socket_origins: []
  }

  @http_protocols_key {__MODULE__, :http_protocols}

  @doc false
  # Starts the pools of the HTTP connections with the setting
  # `:http_protocols`. Each origin gets its pool, or its HTTP/2 connection,
  # at its first request: see `Web.Dispatcher.HTTP.Pool` and
  # `Web.Dispatcher.HTTP.Multiplex`. A new connection reads the settings
  # `:connect_timeout`, `:tls_options`, and `:proxy`.
  def start_http do
    protocols = configured_http_protocols()
    :persistent_term.put(@http_protocols_key, protocols)

    children = [
      {Registry, keys: :unique, name: Web.Dispatcher.HTTP.Registry},
      {DynamicSupervisor, name: Web.Dispatcher.HTTP.Connections, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_all)
  end

  @doc false
  # The TLS options of `Web.fetch/2` and `Web.connect/2`, from the setting
  # `:tls_options`: a keyword list of options of the application `:ssl` of
  # Erlang. For example, `cacertfile: path` names a file of certificate
  # authorities. Without the setting, the trust store of the operating
  # system is used.
  @spec tls_options() :: keyword()
  def tls_options, do: configured_tls_options()

  defp configured_tls_options do
    options = Application.get_env(:web, :tls_options, [])

    if Keyword.keyword?(options) do
      options
    else
      raise ArgumentError,
            "The setting :tls_options of :web must be a keyword list, got: #{inspect(options)}"
    end
  end

  @doc false
  # The HTTP versions that the pools use, from the setting `:http_protocols`:
  # `[:http1]` (the default), `[:http2]`, or `[:http1, :http2]`. With the two
  # versions, a TLS connection uses the version that the server selects.
  # The pools read the setting when they start.
  @spec http_protocols() :: [:http1 | :http2]
  def http_protocols, do: :persistent_term.get(@http_protocols_key, @default_http_protocols)

  defp configured_http_protocols do
    protocols = Application.get_env(:web, :http_protocols, @default_http_protocols)
    sorted = protocols |> List.wrap() |> Enum.uniq() |> Enum.sort()

    if sorted in [[:http1], [:http2], [:http1, :http2]] do
      sorted
    else
      raise ArgumentError,
            "The setting :http_protocols of :web must be [:http1], [:http2], or " <>
              "[:http1, :http2], got: #{inspect(protocols)}"
    end
  end

  @user_agent_key {__MODULE__, :user_agent}

  @doc false
  # Reads the setting `:user_agent`, and keeps the value for
  # `user_agent/0`. The application calls this function at its start.
  # Raises `ArgumentError` for a value that does not follow the grammar of
  # the header `User-Agent` (RFC 9110, section 10.1.5): the Minimum Common
  # API of WinterTC requires that grammar for `navigator.userAgent`.
  @spec put_user_agent() :: :ok
  def put_user_agent, do: :persistent_term.put(@user_agent_key, configured_user_agent())

  @doc false
  # The default `User-Agent` value of `Web.fetch/2`, and the value of
  # `navigator.userAgent`: the setting `:user_agent`, or the name and the
  # version of the package, for example "web/0.5.0". The value does not
  # tell the versions of Elixir and Erlang/OTP: a request to a server on
  # the Internet must not give them to an attacker. A read of
  # `:persistent_term` does not copy the value. Before the start of the
  # application, the value is that of the configuration at that time.
  @spec user_agent() :: String.t()
  def user_agent, do: :persistent_term.get(@user_agent_key, nil) || configured_user_agent()

  defp configured_user_agent do
    # The settings and the version need a loaded application. This has no
    # effect after the start.
    _ = Application.load(:web)

    case Application.get_env(:web, :user_agent) do
      nil ->
        "web/#{Application.spec(:web, :vsn)}"

      value ->
        if Ascii.user_agent?(value) do
          value
        else
          raise ArgumentError,
                "The setting :user_agent of :web must be a User-Agent value of RFC 9110, " <>
                  "such as \"MyApp/1.0\", got: #{inspect(value)}"
        end
    end
  end

  @doc false
  # The time that the body of a `Web.fetch/2` response stays when no process
  # starts to read it. After that time the body releases its connection.
  @spec unread_body_timeout() :: non_neg_integer() | :infinity
  def unread_body_timeout do
    Application.get_env(:web, :unread_body_timeout, @default_unread_body_timeout)
  end

  @doc false
  # The largest number of content codings of a `Web.fetch/2` response, from
  # the setting `:max_content_codings`: 5 by default, as in curl
  # (CVE-2023-23916). A response with more codings is a network error. Each
  # coding has a decoder, and each decoder takes memory. Raises
  # `ArgumentError` for a value that is not a positive integer.
  @spec max_content_codings() :: pos_integer()
  def max_content_codings do
    case Application.get_env(:web, :max_content_codings, @default_max_content_codings) do
      limit when is_integer(limit) and limit > 0 ->
        limit

      limit ->
        raise ArgumentError,
              "The setting :max_content_codings of :web must be a positive integer, " <>
                "got: #{inspect(limit)}"
    end
  end

  @doc false
  # The largest byte length of a `Web.ArrayBuffer` that the library
  # allocates for a length argument, from the setting
  # `:max_array_buffer_length`: 4 GiB (4294967296) by default. The step
  # CreateByteDataBlock of ECMAScript throws a `RangeError` when it cannot
  # allocate the bytes. The VM cannot tell that before the allocation, and
  # a failed allocation stops the node: thus a larger length raises
  # `Web.RangeError`. Raises `ArgumentError` for a value that is not an
  # integer from 0 to 2^53 - 1.
  @spec max_array_buffer_length() :: non_neg_integer()
  def max_array_buffer_length do
    case Application.get_env(:web, :max_array_buffer_length, @default_max_array_buffer_length) do
      length when is_integer(length) and length in 0..9_007_199_254_740_991 ->
        length

      length ->
        raise ArgumentError,
              "The setting :max_array_buffer_length of :web must be an integer from 0 to " <>
                "2^53 - 1, got: #{inspect(length)}"
    end
  end

  @doc false
  # The largest sum, in bytes, of the windows of the `br` codings of a
  # `Web.fetch/2` response, from the setting `:max_brotli_windows`: 32 MiB
  # by default, thus two windows of the largest size of RFC 7932 (16 MiB).
  # The first byte of a brotli stream gives the size of its window. A
  # response with a larger sum is a network error. The brotli decoder in
  # Elixir keeps 1.25 windows at most for each coding. A
  # `Web.DecompressionStream` has no such limit. Raises `ArgumentError` for
  # a value that is not a positive integer or `:infinity`.
  @spec max_brotli_windows() :: pos_integer() | :infinity
  def max_brotli_windows do
    case Application.get_env(:web, :max_brotli_windows, @default_max_brotli_windows) do
      size when (is_integer(size) and size > 0) or size == :infinity ->
        size

      size ->
        raise ArgumentError,
              "The setting :max_brotli_windows of :web must be a positive integer or " <>
                ":infinity, got: #{inspect(size)}"
    end
  end

  @doc false
  # The largest body in bytes that a read of all the bytes takes, after the
  # content decoding, from the setting `:max_body_size`: `:infinity` (no
  # limit) by default. The reads are the methods of the body mixin, such as
  # `Web.Response.text/1`. A larger body rejects the read with
  # `Web.TypeError`. A read of the stream of the body has no limit: it has
  # backpressure. Raises `ArgumentError` for a value that is not a positive
  # integer or `:infinity`.
  @spec max_body_size() :: pos_integer() | :infinity
  def max_body_size do
    case Application.get_env(:web, :max_body_size, :infinity) do
      size when (is_integer(size) and size > 0) or size == :infinity ->
        size

      size ->
        raise ArgumentError,
              "The setting :max_body_size of :web must be a positive integer or " <>
                ":infinity, got: #{inspect(size)}"
    end
  end

  @doc false
  # A setting of the WebSockets, for a socket with the options `options` of the
  # plug `Web`: an option has the name of its setting, and has precedence. A
  # socket of a client has no options.
  #
  #   * `:web_socket_idle_timeout`: the time with no bytes from the client that
  #     closes a WebSocket of a handler, in ms, or `:infinity`. See
  #     `Web.Internal.WebSocket.Server`;
  #   * `:web_socket_max_message_size`: the largest message in bytes, or
  #     `:infinity`. See `Web.Internal.WebSocket`;
  #   * `:web_socket_origins`: the origins, other than the origin of the server,
  #     whose pages can open a WebSocket of a handler: a list of serialized
  #     origins, or `:all`. See `Web.Internal.WebSocket.Accept`.
  #
  # Raises `ArgumentError` for a different value. An entry such as
  # `"https://example.com/"` is not an origin, and permits nothing.
  @spec web_socket(atom(), keyword()) :: pos_integer() | :infinity | [String.t()] | :all
  def web_socket(key, options) do
    case Keyword.fetch(options, key) do
      {:ok, value} ->
        web_socket!(key, value, "option #{inspect(key)} of the plug Web")

      :error ->
        value = Application.get_env(:web, key, @web_socket_defaults[key])
        web_socket!(key, value, "setting #{inspect(key)} of :web")
    end
  end

  defp web_socket!(:web_socket_origins, :all, _place), do: :all

  defp web_socket!(:web_socket_origins, origins, place) do
    if is_list(origins) and Enum.all?(origins, &origin?/1) do
      origins
    else
      raise ArgumentError,
            "The #{place} must be :all, or a list of origins such as " <>
              "\"https://example.com\", got: #{inspect(origins)}"
    end
  end

  defp web_socket!(_key, value, _place)
       when (is_integer(value) and value > 0) or value == :infinity,
       do: value

  defp web_socket!(_key, value, place) do
    raise ArgumentError,
          "The #{place} must be a positive integer or :infinity, got: #{inspect(value)}"
  end

  defp origin?("null"), do: true

  defp origin?(origin) when is_binary(origin) do
    case Web.URL.parse(origin) do
      nil -> false
      url -> Web.URL.origin(url) == origin
    end
  end

  defp origin?(_origin), do: false

  @doc false
  # The handler between `Web.fetch/2` and the network, from the setting
  # `:service_worker`: a module with the callback `c:Web.fetch/2`, a function
  # with the same arguments, or `nil` (the default). See
  # `Web.Dispatcher.HTTP.ServiceWorker`. Raises `ArgumentError` for a
  # different value.
  @spec service_worker() :: module() | function() | nil
  def service_worker do
    case Application.get_env(:web, :service_worker) do
      handler when is_function(handler, 2) or (is_atom(handler) and not is_boolean(handler)) ->
        handler

      handler ->
        raise ArgumentError,
              "The setting :service_worker of :web must be a module, or a function with " <>
                "2 arguments, got: #{inspect(handler)}"
    end
  end

  @doc false
  # The largest size in bytes of all the caches of `Web.CacheStorage`, from the
  # setting `:cache_quota`: 64 MiB by default, or `:infinity` (no limit). See
  # `Web.Internal.CacheStore`. Raises `ArgumentError` for a value that is not
  # a positive integer or `:infinity`.
  @spec cache_quota() :: pos_integer() | :infinity
  def cache_quota do
    case Application.get_env(:web, :cache_quota, @default_cache_quota) do
      size when (is_integer(size) and size > 0) or size == :infinity ->
        size

      size ->
        raise ArgumentError,
              "The setting :cache_quota of :web must be a positive integer or " <>
                ":infinity, got: #{inspect(size)}"
    end
  end

  @doc false
  # The kind of the HTTP cache of `Web.fetch/2`, from the setting `:http_cache`:
  # `:shared` or `:private`, the two kinds of RFC 9111, or `false` for no cache
  # (the default). See `Web.Dispatcher.HTTP.Cache`. Raises `ArgumentError` for a
  # different value.
  @spec http_cache() :: :shared | :private | false
  def http_cache do
    case Application.get_env(:web, :http_cache, false) do
      kind when kind in [false, :shared, :private] ->
        kind

      kind ->
        raise ArgumentError,
              "The setting :http_cache of :web must be :shared, :private, or false, " <>
                "got: #{inspect(kind)}"
    end
  end

  @doc false
  # The largest size in bytes of the HTTP cache of `Web.fetch/2`, from the
  # setting `:http_cache_quota`: 64 MiB by default, or `:infinity` (no limit).
  # See `Web.Internal.HTTPCache.Store`. Raises `ArgumentError` for a value that
  # is not a positive integer or `:infinity`.
  @spec http_cache_quota() :: pos_integer() | :infinity
  def http_cache_quota do
    case Application.get_env(:web, :http_cache_quota, @default_http_cache_quota) do
      size when (is_integer(size) and size > 0) or size == :infinity ->
        size

      size ->
        raise ArgumentError,
              "The setting :http_cache_quota of :web must be a positive integer or " <>
                ":infinity, got: #{inspect(size)}"
    end
  end

  @doc false
  # The time in milliseconds that a settled `Web.Promise` keeps its outcome
  # when no process gets it, from the setting `:unawaited_promise_timeout`:
  # `:infinity` by default, as in ECMAScript, where a promise has no time
  # limit. With a time, a settled promise that no `Web.await/1` or chained
  # promise took in that time stops. A rejection that no code handled then
  # has its report, and a later await exits with `Web.TypeError`. See
  # "Lifetime" in `Web.Promise`, and `tla/Promise.tla`. Raises
  # `ArgumentError` for a value that is not a positive integer or
  # `:infinity`.
  @spec unawaited_promise_timeout() :: pos_integer() | :infinity
  def unawaited_promise_timeout do
    case Application.get_env(:web, :unawaited_promise_timeout, :infinity) do
      time when (is_integer(time) and time > 0) or time == :infinity ->
        time

      time ->
        raise ArgumentError,
              "The setting :unawaited_promise_timeout of :web must be a positive integer " <>
                "or :infinity, got: #{inspect(time)}"
    end
  end

  @doc false
  # The time that `Web.fetch/2` and `Web.connect/2` wait for a connection.
  @spec connect_timeout() :: non_neg_integer() | :infinity
  def connect_timeout do
    Application.get_env(:web, :connect_timeout, @default_connect_timeout)
  end

  @default_pool_idle_timeout 4_000

  @doc false
  # The idle time of the HTTP client in milliseconds, from the setting
  # `:pool_idle_timeout`: 4000 ms by default, as `keepAliveTimeout` of
  # undici. After this time, an idle connection of a pool closes, a pool
  # with no connection in use stops, and a shared HTTP/2 connection with
  # no stream closes and stops. `:infinity` gives no limit. See
  # `Web.Dispatcher.HTTP.Pool` and `Web.Dispatcher.HTTP.Multiplex`. Raises
  # `ArgumentError` for a value that is not a non-negative integer or
  # `:infinity`.
  @spec pool_idle_timeout() :: non_neg_integer() | :infinity
  def pool_idle_timeout do
    case Application.get_env(:web, :pool_idle_timeout, @default_pool_idle_timeout) do
      time when (is_integer(time) and time >= 0) or time == :infinity ->
        time

      time ->
        raise ArgumentError,
              "The setting :pool_idle_timeout of :web must be a non-negative integer or " <>
                ":infinity, got: #{inspect(time)}"
    end
  end

  @default_pool_timeout 300_000

  @doc false
  # The time that a request of `Web.fetch/2` waits for a connection of the
  # pool of its origin, in milliseconds, from the setting `:pool_timeout`:
  # 300000 ms by default, the same as `:headers_timeout`, or `:infinity`
  # for no limit. The wait occurs when the 25 connections of the origin are
  # in use. At the limit, the request stops its wait, and the fetch rejects
  # with the cause `:pool_timeout`. See `Web.Dispatcher.HTTP.Exchange` and
  # `tla/ConnectionPool.tla`. Raises `ArgumentError` for a value that is not
  # a positive integer or `:infinity`.
  @spec pool_timeout() :: pos_integer() | :infinity
  def pool_timeout do
    case Application.get_env(:web, :pool_timeout, @default_pool_timeout) do
      time when (is_integer(time) and time > 0) or time == :infinity ->
        time

      time ->
        raise ArgumentError,
              "The setting :pool_timeout of :web must be a positive integer or " <>
                ":infinity, got: #{inspect(time)}"
    end
  end

  @doc false
  # The time limit of the response head of a request, in milliseconds,
  # from the setting `:headers_timeout`: 300000 ms by default, as
  # `headersTimeout` of undici, or `:infinity` for no limit. The time
  # starts when the request is on the network, and ends when the final
  # head is complete. An interim response (1xx) or a part of the head does
  # not start it again, also when the peer sends with no gap: see
  # `Web.Dispatcher.HTTP.Exchange`. The opening handshake of a WebSocket
  # and the answer of a proxy to `CONNECT` have the same limit. Raises
  # `ArgumentError` for a value that is not a positive integer or
  # `:infinity`.
  @spec headers_timeout() :: pos_integer() | :infinity
  def headers_timeout do
    case Application.get_env(:web, :headers_timeout, @default_headers_timeout) do
      time when (is_integer(time) and time > 0) or time == :infinity ->
        time

      time ->
        raise ArgumentError,
              "The setting :headers_timeout of :web must be a positive integer or " <>
                ":infinity, got: #{inspect(time)}"
    end
  end

  @doc false
  # The time that a send on a connection of the HTTP client waits for the
  # peer to take the bytes: `Web.fetch/2`, `Web.EventSource`,
  # `Web.WebSocket`, and `Web.WebSocketStream`. After that time, the send
  # fails with `:timeout`, and the connection closes. A socket of
  # `Web.connect/2` has no such limit.
  @spec send_timeout() :: non_neg_integer() | :infinity
  def send_timeout do
    Application.get_env(:web, :send_timeout, @default_send_timeout)
  end

  @default_event_source_min_reconnection_time 500
  @default_event_source_max_backoff 60_000

  @doc false
  # The shortest wait of `Web.EventSource` before a new connection, in
  # milliseconds: a field `retry` with a smaller value gives this wait.
  # Raises `ArgumentError` for a value that is not a non-negative integer.
  @spec event_source_min_reconnection_time() :: non_neg_integer()
  def event_source_min_reconnection_time do
    time_setting!(
      :event_source_min_reconnection_time,
      @default_event_source_min_reconnection_time
    )
  end

  @doc false
  # The longest wait of the backoff of `Web.EventSource` after failed
  # attempts in a row, in milliseconds. The backoff never makes a wait
  # shorter than the reconnection time. Raises `ArgumentError` for a value
  # that is not a non-negative integer.
  @spec event_source_max_backoff() :: non_neg_integer()
  def event_source_max_backoff do
    time_setting!(:event_source_max_backoff, @default_event_source_max_backoff)
  end

  defp time_setting!(key, default) do
    case Application.get_env(:web, key, default) do
      time when is_integer(time) and time >= 0 ->
        time

      time ->
        raise ArgumentError,
              "The setting #{inspect(key)} of :web must be a non-negative integer, " <>
                "got: #{inspect(time)}"
    end
  end

  # The largest size of a line and of the data of one event of
  # `Web.EventSource`: 64 MiB, the default of the largest message of a
  # WebSocket.
  @default_event_source_max_event_size 67_108_864

  @doc false
  # The largest size of a line and of the data of one event of
  # `Web.EventSource`, in bytes: a positive integer, or `:infinity` for no
  # limit. The default is 67108864 (64 MiB). Raises `ArgumentError` for a
  # different value.
  @spec event_source_max_event_size() :: pos_integer() | :infinity
  def event_source_max_event_size do
    case Application.get_env(
           :web,
           :event_source_max_event_size,
           @default_event_source_max_event_size
         ) do
      size when (is_integer(size) and size > 0) or size == :infinity ->
        size

      size ->
        raise ArgumentError,
              "The setting :event_source_max_event_size of :web must be a positive " <>
                "integer or :infinity, got: #{inspect(size)}"
    end
  end
end
