defmodule Web do
  @moduledoc """
  The APIs of the Web platform on the BEAM: the functions of the global
  object, and the macro `use Web`.

  This module has the functions of the global object of the Standards:

    * `fetch/2` of the Fetch Standard, and `connect/2` of the Sockets API
      of WinterTC;
    * `structured_clone/2`, `report_error/2`, `atob/1`, `btoa/1`, and the
      timers `set_timeout/3`, `set_interval/3`, `clear_timeout/1`, and
      `clear_interval/1` of the HTML Standard;
    * `await/1` and `using/2`, for `await` and the declaration `using` of
      ECMAScript;
    * `encode_uri_component/1`, `decode_uri_component/1`, `encode_uri/1`, and
      `decode_uri/1` of ECMAScript.

  The other APIs are in the modules of the library, for example
  `Web.Request`, `Web.ReadableStream`, and `Web.SubtleCrypto`. Each
  object with a state is a process, or a set of processes.

  ## `use Web`

  `use Web` imports the functions of this module, and adds an alias for
  each module of the API, for example `Request` for `Web.Request`.
  `Web.SyntaxError` and `Web.Node` have no alias: the aliases would hide the
  `SyntaxError` and the `Node` of Elixir. In the body of a module, `use Web`
  also makes the module a handler: see "Handlers". `use Web` also works in a
  function, in IEx, and at the top of a script.

  The alias `File` hides the `File` of Elixir. The options `:only` and
  `:except` select the names, as those of `import/2`. Each item of the list
  is the name of a module, or the name and the arity of a function:

      # Each name, but `File` is the module of Elixir.
      use Web, except: [File]

      # Only these names.
      use Web, only: [Request, Response, fetch: 1, await: 1]

  A name that `use Web` does not have is an `ArgumentError`. The options do
  not change the behaviour.

      defmodule MyApp.Status do
        use Web

        def status(url) do
          response = await(fetch(url, headers: Headers.new([{"accept", "text/html"}])))
          response.status
        end
      end

  ## Before the start of the application

  The library is the application `:web`, and its processes start with that
  application. Before that time, for example in a module attribute that the
  compiler calculates, these APIs work: `Web.URL`, `Web.URLPattern`,
  `Web.Headers`, `Web.SubtleCrypto`, `Web.TextDecoder`, a `Web.Request` and
  a `Web.Response` with a body in memory, and the functions of this module
  that need no network. An operation that needs a process of the
  application fails.

      defmodule MyApp.Asset do
        @source "body { margin: 0 }"
        @hash Web.await(Web.SubtleCrypto.digest("SHA-256", @source))
        @integrity "sha256-" <> Web.Uint8Array.to_base64(Web.Uint8Array.new(@hash))

        def integrity, do: @integrity
      end

  ## Handlers

  A handler is a module with the behaviour `Web`, as the default export of
  a module of a WinterTC runtime. Its callbacks are optional:

    * `c:fetch/2` gets each HTTP request, and gives a `Web.Response`, or
      `nil` to send the request to the next plug;
    * `c:connect/2` gets each TCP connection, as a `Web.Socket`.

  The second argument has the `SocketInfo` of the connection: the keys
  `:remote_address`, `:local_address`, and `:alpn`, as `opened` of
  `Web.Socket`. For HTTP, `:remote_address` is `conn.remote_ip`: a plug
  before `Web` can set it from the header of a proxy. When that address is
  not the address of the peer, it has no port.

  The second argument is a `Web.ExtendableEvent`. The promises of a handler
  stop after the response, or after the close of the socket. For work that
  must continue, give its promise to `Web.ExtendableEvent.wait_until/2`: see
  "The lifetime of the work" in `Web.ExtendableEvent`.

      defmodule MyApp do
        use Web

        @hello URLPattern.new(%{pathname: "/hello/:name"})

        @impl Web
        def fetch(request, _event) do
          case URLPattern.exec(@hello, Request.url(request)) do
            nil -> Response.new("Not Found", status: 404)
            match -> Response.json(%{hello: match.pathname.groups["name"]})
          end
        end
      end

  `use Web` imports `fetch/2` of this module. A module that has its own
  `fetch/2` calls the function of this module as `Web.fetch/2`. The
  functions `fetch/1` and `connect/1` stay imported.

  ### HTTP

  `Web` is a `Plug` when the application has the package `plug`: the
  options of the plug are the handler. Thus a Phoenix application, or a
  server of Plug such as Bandit, can send its requests to a handler:

      # A Phoenix router, in a scope with no alias.
      scope "/" do
        forward "/api", Web, MyApp
      end

      # Bandit, with no Phoenix.
      children = [{Bandit, plug: {Web, MyApp}, port: 4000}]

  A scope of Phoenix with an alias, such as `scope "/", MyAppWeb`, puts the
  alias before the name of each plug: `Web` is then `MyAppWeb.Web`, and the
  request fails with an `UndefinedFunctionError`. Use a scope with no alias,
  or the option `alias: false`:

      scope "/", MyAppWeb do
        forward "/api", Web, MyApp, alias: false
      end

  The URL of the request keeps the path of the `forward`: the pattern for
  `/api/hello/Ann` is `/api/hello/:name`.

  The options of the plug can also be a keyword list:

    * `:handler` - the handler. The default is the handler of the setting
      `:service_worker`;
    * `:max_body_size` - the largest number of bytes of the body of a request
      that the handler can read. The default is `:infinity`. See "The size of
      a body";
    * `:web_socket_idle_timeout`, `:web_socket_max_message_size`, and
      `:web_socket_origins` - the values for the WebSockets of this handler.
      The default is the setting of `:web` with the same name: see
      `Web.WebSocket`.

  For example:

      forward "/api", Web, handler: MyApp, max_body_size: 8_000_000

  With no handler in the options, the handler of the setting `:service_worker`
  gets the requests: `plug Web`, `forward "/api", Web`, or
  `{Bandit, plug: Web, port: 4000}`. That handler also gets the requests of
  `fetch/2`: see "The service worker" in `fetch/2`.

  A handler can also be a function with the arguments of `c:fetch/2`. Thus a
  controller of Phoenix can send a `Web.Response`:

      def show(conn, _params) do
        Web.call(conn, fn _request, _event -> Web.Response.new("Hello") end)
      end

  Each request runs in a new process. The request has:

    * the URL of `Plug.Conn.request_url/1`, also under `forward`;
    * the headers of the conn, with the guard "immutable". The fields
      `Cookie` are one field, with "; " between the values, as in HTTP/2;
    * a body that is a byte stream, or `nil` for a request with no body. An
      HTTP/1 request with no `Content-Length` and no `Transfer-Encoding`
      has a body only when the conn has bytes, as the conn of `Plug.Test`.
      A read of the stream reads the conn, with the options of
      `Plug.Conn.read_body/2` of the setting `:read_body_options` (the
      default is `[length: 65_536, read_length: 65_536]`). The stream has
      no process until a stream read needs one: a body function, such as
      `Web.Request.text/1`, reads the conn in the process of its promise.
      A reader, a pipe, and `Web.ReadableStream.tee/1` start the process.
      After `Plug.Parsers`, the handler cannot read the body of some
      requests: see "After Plug.Parsers";
    * a signal that aborts when the response is not complete: the client
      went away, the handler failed, or the process of the conn stopped.
      Plug tells the plug that the client went away only at a read or a
      write of the conn.

  `c:fetch/2` gives a `Web.Response`, or a `Web.Promise` of it. A body of
  known bytes goes with the head. A stream body goes in chunks, one chunk
  after the other: the next read of the stream comes after the write of
  the chunk.

  The process of the request stops after the response, and the promises of
  the handler stop with it. When the client goes away before the response,
  the process stays until the promise that `c:fetch/2` gave settles, as the
  promise of `respondWith()` in a Service Worker, and then cancels the body
  of the late response. Use `request.signal` to stop such work. For work
  that must continue, give its promise to `Web.ExtendableEvent.wait_until/2`,
  as `event.waitUntil(promise)` of a Service Worker and
  `ctx.waitUntil(promise)` of Cloudflare Workers:

      defmodule MyApp.Visits do
        use Web

        @impl Web
        def fetch(request, event) do
          visit = Web.fetch("https://log.example/", method: "POST", body: Request.url(request))
          ExtendableEvent.wait_until(event, visit)
          Response.new("Hello")
        end
      end

  The response does not wait for the promise. The work continues also when
  the client goes away: see "The lifetime of the work" in
  `Web.ExtendableEvent`. A read of the body of the request fails after the
  end of the response, thus the work must read it before.

  When `c:fetch/2` gives `nil`, or a promise of `nil`, the plug sends
  nothing, and the conn goes to the next plug. This is the `fetch` event of a
  Service Worker with no call of `respondWith()`: the request goes on to its
  default handling. Thus a handler can take only some requests of a path:

      defmodule MyApp.Hello do
        use Web

        @impl Web
        def fetch(request, _event) do
          if Headers.get(request.headers, "accept") == "text/plain",
            do: Response.new("Hello")
        end
      end

      # In a Phoenix endpoint, before the router.
      plug Web, MyApp.Hello
      plug MyAppWeb.Router

  #### After Plug.Parsers

  A body can be read one time. `Plug.Parsers` reads the body of each content
  type of its parsers, and puts the fields in `conn.body_params`. The
  endpoint of a new Phoenix application has this plug with the parsers
  `:urlencoded`, `:multipart`, and `:json`, before the router. A read of
  such a body in the handler rejects with a `Web.TypeError` that names
  `Plug.Parsers`. There are two solutions:

    * put the plug `Web` before `Plug.Parsers` in the endpoint. The handler
      gives `nil` for the requests of the router;
    * take the parsers that your handlers need out of the list, for example
      `:json`. The controllers of Phoenix then get no parameters from JSON.

  #### The size of a body

  With no limit, a client can send a body of each size. A handler that reads
  the stream of the body keeps only a part of it in memory. A function that
  reads all the bytes, such as `Web.Request.text/1`, keeps the full body: one
  request can then use all the memory. Give the option `:max_body_size` to
  the plug for such a handler.

  A read of more bytes rejects with a `Web.TypeError`, and the handler can
  send its own response. When the handler does not handle that error, the plug
  raises a `Plug.Parsers.RequestTooLargeError`, and the server sends the
  status 413. A request whose `Content-Length` is larger than the limit fails
  at the first read, before the conn gives bytes. Each use of the plug has
  its own limit, thus two paths can have different limits. The setting
  `config :web, max_body_size: bytes` is a different limit: it also applies
  to each response of `fetch/2`, and only to the functions that read all the
  bytes.

  #### The parts of the path

  The groups of a `Web.URLPattern` stay percent-encoded, as the URL Pattern
  Standard specifies. The parameters of a route of Phoenix are decoded. Decode
  a group with `decode_uri_component/1`. It raises a `Web.URIError` for a text
  that is not correct, such as `%zz`: the client is at fault, thus give the
  status 400. A pattern is also more strict than a router: `/station/:id`
  does not match `/station/a/` or `/station//a`. `{/}?` permits a slash at the
  end.

      defmodule MyApp.Station do
        use Web

        @station URLPattern.new(%{pathname: "/station/:id{/}?"})

        @impl Web
        def fetch(request, _event) do
          with %{pathname: %{groups: groups}} <- URLPattern.exec(@station, Request.url(request)),
               {:ok, id} <- decode(groups["id"]) do
            Response.json(%{id: id})
          else
            nil -> Response.new("Not Found", status: 404)
            :error -> Response.new("Bad Request", status: 400)
          end
        end

        defp decode(text) do
          {:ok, decode_uri_component(text)}
        rescue
          URIError -> :error
        end
      end

  #### The next plug

  Read the body only for a request that the handler takes. The next plug
  cannot read the bytes that the handler read: a `nil` after a read of bytes
  is a failure of the handler.

  A handler is not a guard for the next plug. The URL Standard and Plug read
  some paths in a different way: for `/%61dmin`, `//admin`, and `/admin/`,
  the path of the URL has the same text, and a router of Plug finds the
  route `/admin`. Put a check of the access in the pipeline of the router.

  When there is no next plug, for example under `forward` or with
  `{Bandit, plug: {Web, MyApp}}`, no plug sends a response: the server raises
  `Plug.Conn.NotSentError`.

  Some requests get a response with no call of the handler, no call of the
  next plug, and no entry in the log:

    * The forbidden methods of the Fetch Standard, `CONNECT`, `TRACE`, and
      `TRACK`, get the status 501. A status 405 must name the methods of
      the resource, and only the handler knows them.
    * A request with no host (HTTP/1.0 permits it), or with a host that
      changes the URL or that the URL parser refuses, such as `1.2.3.999`,
      gets the status 400. The client is at fault.
    * A request with a path or a query that the URL parser changes gets the
      status 400: `/x/../admin` or `/x/%2e%2e/admin`, for which the parser
      gives `/admin`, and a path with a `\\` or a `#`. Plug keeps these
      paths. Thus a plug before the handler, for example a check of
      `/admin`, and the next plug never see a different path. The usual
      clients resolve such a path before they send it.

  A response with a status that Plug does not know, such as 522 of
  Cloudflare, needs its text in the setting `:statuses` of `:plug`: HTTP/1.1
  sends the text. Without it, the exchange fails with the error of
  `Plug.Conn.Status`, which tells the setting.

  A failure of the handler is a failure of the plug: the plug raises the
  error, and the server sends a response of status 500, or
  `Plug.ErrorHandler` sends its response. An error of the kind `:error`
  comes in a `Plug.Conn.WrapperError`, as in `Plug.Router`. After the head,
  a failure also raises: the server must not end the body, thus the client
  does not get a body that looks complete. For example, Bandit closes the
  HTTP/1.1 connection.

  #### WebSockets

  A handler accepts a WebSocket with its request in the place of the URL, and
  gives the socket as its response:

      def fetch(request, _event) do
        socket = WebSocket.new(request)
        WebSocket.onmessage(socket, &WebSocket.send(socket, &1.data))
        socket
      end

  The server must be Bandit or Cowboy, with HTTP/1.1. A page of a different
  origin gets the status 403: see "The server side" in `Web.WebSocket`.

  ### TCP

  `{Web, options}` is a child spec of a TCP or TLS listener for
  `c:connect/2`. The listener uses only `:gen_tcp` and `:ssl` of
  Erlang/OTP:

      children = [{Web, handler: MyApp, port: 9000}]

  Each connection runs in a new process, and is a `Web.Socket`, as the
  socket of `Web.connect/2`. The process calls `c:connect/2` after `opened`
  fulfils: for TLS, after the handshake. When the handshake fails, the
  handler gets no call. The connection stays until the socket closes: the
  handler closes it, or the peer closes it (with no option
  `:allow_half_open`).

      defmodule Echo do
        use Web

        @impl Web
        def connect(socket, _event) do
          ReadableStream.pipe_to(socket.readable, socket.writable)
        end
      end

  A failure of `c:connect/2`, or a rejection of the promise that it gives,
  goes to the report of an exception (see `report_error/1`), and closes the
  socket, as `Web.Socket.close/2` with no reason. A failure after the close
  of the socket has no report.

  The process of the connection stops after the close of the socket, and the
  promises of the handler stop with it. The work of a promise of
  `Web.ExtendableEvent.wait_until/2` continues. The stop of the listener
  closes each connection, and stops this work.

  The options:

    * `:handler` - the module with `c:connect/2`. This option is necessary;
    * `:port` - the TCP port. This option is necessary. The port 0 gets a
      free port;
    * `:hostname` - the address of the listener: an IP address, or a name.
      For a name, the listener uses its first IPv4 address, or else its
      first IPv6 address. The default is `"0.0.0.0"`: each IPv4 address of
      the host;
    * `:tls` - options of `:ssl` for a TLS listener, for example
      `:certfile`, `:keyfile`, and `:alpn_preferred_protocols`. The `alpn`
      of the `SocketInfo` is the protocol that the handshake selected. The
      handshake has the time of the setting `:connect_timeout`;
    * `:allow_half_open` - the option of `Web.connect/2`. With `true`, a
      close of the connection by the peer closes only the readable side.
      The default is `false`;
    * `:acceptors` - the number of processes that accept the connections.
      The default is 10;
    * `:name` - the name of the supervisor of the listener.

  `Deno.serve` and `Bun.serve` have the options `hostname` and `port`, and
  `Bun.serve` has the option `tls`.

  ## Examples

      iex> response = Web.await(Web.fetch("data:text/plain,hello"))
      iex> {response.status, Web.await(Web.Response.text(response))}
      {200, "hello"}

      iex> catch_exit(Web.await(Web.Promise.reject(:boom)))
      :boom
  """

  alias Web.Dispatcher.HTTP
  alias Web.Internal.Integrity
  alias Web.Internal.LazyStream
  alias Web.Internal.Listener
  alias Web.Internal.Names
  alias Web.Internal.NetworkError
  alias Web.Internal.Report
  alias Web.Internal.StructuredData
  alias Web.Internal.Timer
  alias Web.Internal.URICoding
  alias Web.TypeError

  @doc """
  Gives the response to an HTTP request, as the handler `fetch` of a
  WinterTC runtime. With `nil`, the request goes to the next plug. A
  `Web.WebSocket` or a `Web.WebSocketStream` of the request is the response
  to the opening handshake of a WebSocket. The event
  has the `SocketInfo` of the connection, and
  `Web.ExtendableEvent.wait_until/2` keeps it active for work after the
  response. See "Handlers".
  """
  @callback fetch(request :: Web.Request.t(), event :: Web.ExtendableEvent.t()) ::
              Web.Response.t()
              | Web.WebSocket.t()
              | Web.WebSocketStream.t()
              | nil
              | Web.Promise.t()

  @doc """
  Gets a TCP connection, as the handler `connect` of a WinterTC runtime. The
  event has the `SocketInfo` of the connection, and
  `Web.ExtendableEvent.wait_until/2` keeps it active for work after the close
  of the socket. See "Handlers".
  """
  @callback connect(socket :: Web.Socket.t(), event :: Web.ExtendableEvent.t()) :: term()

  @optional_callbacks fetch: 2, connect: 2

  defmacro __using__(options) do
    {modules, functions} = Names.select!(options)

    # Only the body of a module can have a behaviour: `use Web` also works
    # in a function, in IEx, and at the top of a script.
    behaviour =
      if __CALLER__.module != nil and __CALLER__.function == nil,
        do: quote(do: @behaviour(Web))

    imports =
      for {module, functions} <- functions,
          do: quote(do: import(unquote(module), only: unquote(functions)))

    aliases = for module <- modules, do: quote(do: alias(unquote(module)))

    quote do
      unquote(behaviour)
      unquote_splicing(imports)
      unquote_splicing(aliases)
      :ok
    end
  end

  if Code.ensure_loaded?(Plug.Conn) do
    @behaviour Plug

    # The alias is in this block: with no Plug, it has no use.
    alias Web.Internal.PlugExchange

    @typedoc """
    A handler of HTTP requests: a module with the callback `c:fetch/2`, or a
    function with the same arguments.
    """
    @type handler ::
            module()
            | (Web.Request.t(), Web.ExtendableEvent.t() ->
                 Web.Response.t() | nil | Web.Promise.t())

    @doc """
    Returns the options of the plug, as `c:Plug.init/1`. The options are a
    handler, or a keyword list with the option `:handler` and the other options
    in "Handlers". With no handler, the handler of the setting `:service_worker`
    gets the requests. Raises `ArgumentError` for an option that is not valid.
    """
    @spec init(handler() | keyword()) :: handler() | keyword()
    def init(options) do
      {_handler, %{web_socket: web_socket}} = plug_options!(options)
      for {key, _value} <- web_socket, do: Web.Application.web_socket(key, web_socket)
      options
    end

    @doc """
    Sends the request of `conn` to the callback `c:fetch/2` of the handler,
    or to the function, and sends its response, as `c:Plug.call/2`. Returns
    the conn, halted. When the handler gives `nil`, sends nothing, and
    returns the conn for the next plug. The options are the options of
    `init/1`. See "Handlers". Raises `ArgumentError` when the options and the
    setting `:service_worker` give no handler.
    """
    @spec call(Plug.Conn.t(), handler() | keyword()) :: Plug.Conn.t()
    def call(%Plug.Conn{} = conn, options) do
      {handler, options} = plug_options!(options)
      PlugExchange.run(conn, handler, options)
    end

    @web_socket_options [
      :web_socket_idle_timeout,
      :web_socket_max_message_size,
      :web_socket_origins
    ]

    # The options with no list of options.
    @plug_options %{max_body_size: :infinity, web_socket: []}

    # The handler, or `nil` when the options have none, and the options of
    # `Web.Internal.PlugExchange.run/3`.
    defp plug_options!(options) when is_list(options) do
      known = [:handler, {:max_body_size, :infinity} | @web_socket_options]
      options = Keyword.validate!(options, known)
      limit = options[:max_body_size]

      {handler, %{max_body_size: :infinity, web_socket: []}} =
        if Keyword.has_key?(options, :handler),
          do: plug_options!(options[:handler]),
          else: {nil, @plug_options}

      if limit == :infinity or (is_integer(limit) and limit > 0) do
        {handler, %{max_body_size: limit, web_socket: Keyword.take(options, @web_socket_options)}}
      else
        raise ArgumentError,
              "The option :max_body_size of the plug Web must be a positive integer or " <>
                ":infinity, got: #{inspect(limit)}"
      end
    end

    defp plug_options!(handler)
         when (is_atom(handler) and handler not in [nil, true, false]) or is_function(handler, 2),
         do: {handler, @plug_options}

    defp plug_options!(handler) do
      raise ArgumentError,
            "The handler of the plug Web must be a module, or a function with 2 arguments, " <>
              "got: #{inspect(handler)}"
    end
  end

  @doc """
  Returns the child spec of a TCP or TLS listener for the callback
  `c:connect/2` of a handler. See "Handlers". Raises `ArgumentError` for
  an option that is not valid.

      children = [{Web, handler: MyApp, port: 9000}]
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options) do
    options = Listener.options!(options)

    %{
      id: {__MODULE__, options.name || {options.hostname, options.port}},
      start: {Listener, :start_link, [options]},
      type: :supervisor
    }
  end

  @doc """
  Waits for a `Web.Promise` and returns its value, as `await` of ECMAScript.

  If the promise rejects, the calling process exits with the reason. A
  value that is not a promise is returned with no change, as in ECMAScript.

  When an exception in an executor or in a callback rejected the promise,
  the exit has the stacktrace of the exception, and then the stacktrace of
  the await: see "The place of an exception" in `Web.Promise`. The reason
  is the same.

  To get the outcome as a value, with no exit, give two callbacks to
  `Web.Promise.then/3`: the first one gets the value, and the second one gets
  the reason of the rejection. `Web.Promise.all_settled/1` does this for a
  list of promises.

      outcome = await(Promise.then(promise, &{:ok, &1}, &{:error, &1}))

  ## Examples

      iex> promise = Web.Promise.reject(:not_found)
      iex> Web.await(Web.Promise.then(promise, &{:ok, &1}, &{:error, &1}))
      {:error, :not_found}

      iex> Web.await(Web.Promise.resolve("success"))
      "success"

      iex> catch_exit(Web.await(Web.Promise.reject(:not_found)))
      :not_found

      iex> Web.await(:not_a_promise)
      :not_a_promise
  """
  @spec await(term()) :: term()
  def await(%Web.Promise{} = promise), do: Web.Promise.await(promise)
  def await(value), do: value

  @doc """
  Runs a block with a resource, and releases the resource at the end of the
  block, as the `using` declaration of ECMAScript.

  The three forms are:

      using resource <- expression do ... end
      using resource = expression do ... end
      using expression do ... end

  The macro returns the value of the block.

  ## Rules

    * The value of the expression must be disposable, or `nil`. See
      `Web.Symbol` for the disposable values. For each other value, the
      macro raises `Web.TypeError` and does not run the block.
    * A `nil` value has no disposal: the block runs.
    * The resource is released also when the block raises, throws, or
      exits. The value that the block threw is thrown again after the
      disposal.
    * When the disposal fails, its error is raised. When the block failed
      too, the macro raises `Web.SuppressedError` with the two errors.
    * A disposal that returns a `Web.Promise` is awaited.

  For more than one resource, put one `using` in a different one. The
  resources are then released in the opposite sequence.

  ## Examples

      iex> use Web
      iex> channel =
      ...>   using channel <- BroadcastChannel.new("example") do
      ...>     BroadcastChannel.post_message(channel, %{status: "started"})
      ...>     channel
      ...>   end
      iex> BroadcastChannel.post_message(channel, "after the block")
      ** (Web.DOMException) The BroadcastChannel is closed.

      iex> use Web
      iex> using value <- 5 do
      ...>   value
      ...> end
      ** (Web.TypeError) The value is not disposable: 5
  """
  defmacro using(binding, do: block) do
    build_using(binding, block, __CALLER__)
  end

  @doc """
  Decodes a string of Base64, as `atob(data)` of the HTML Standard.

  The steps "forgiving-base64 decode" of the Infra Standard apply: the
  function removes ASCII whitespace, and the padding `=` is optional. Each
  byte of the result becomes one code point from U+0000 to U+00FF. Thus
  the result is a UTF-8 string, as a JavaScript string with one code unit
  for each byte.

  Raises a `Web.DOMException` with the name `"InvalidCharacterError"` for
  a string that is not valid Base64, as the HTML Standard specifies.

  ## Examples

      iex> Web.atob("aGVsbG8=")
      "hello"

      iex> Web.atob(" aGk ")
      "hi"

      iex> Web.atob("/w==")
      "ÿ"
  """
  @spec atob(String.t()) :: String.t()
  def atob(string) when is_binary(string) do
    with {:ok, normalized} <- normalize_base64(string),
         {:ok, decoded} <- Base.decode64(normalized) do
      decoded
      |> :binary.bin_to_list()
      |> List.to_string()
    else
      _error ->
        raise Web.DOMException.new(
                "Failed to execute atob: malformed base64 input",
                "InvalidCharacterError"
              )
    end
  end

  @doc """
  Encodes a part of a URI, as `encodeURIComponent(uriComponent)` of
  ECMAScript.

  The function writes each byte of the UTF-8 text as an escape, for example
  `%2F`. The ASCII letters, the digits, and the characters `- _ . ! ~ * ' (
  )` stay. Use it for a value that goes into a path or into a query:

      iex> "/files/" <> Web.encode_uri_component("a/b c.txt")
      "/files/a%2Fb%20c.txt"

  The value can have each type that `to_string/1` accepts. `nil` gives
  `"null"`, as `null` in ECMAScript. Raises `Web.URIError` for a binary that
  is not valid UTF-8, as ECMAScript does for a surrogate with no pair.

  ## Examples

      iex> Web.encode_uri_component("café & crème")
      "caf%C3%A9%20%26%20cr%C3%A8me"
  """
  @spec encode_uri_component(String.Chars.t()) :: String.t()
  def encode_uri_component(value), do: value |> uri_text() |> URICoding.encode(:none)

  @doc """
  Encodes a complete URI, as `encodeURI(uri)` of ECMAScript.

  As `encode_uri_component/1`, but the characters `; / ? : @ & = + $ , #`,
  which separate the parts of a URI, also stay.

  ## Examples

      iex> Web.encode_uri("https://example.com/a b?q=é#top")
      "https://example.com/a%20b?q=%C3%A9#top"
  """
  @spec encode_uri(String.Chars.t()) :: String.t()
  def encode_uri(value), do: value |> uri_text() |> URICoding.encode(:reserved)

  @doc """
  Decodes a part of a URI, as `decodeURIComponent(encodedURIComponent)` of
  ECMAScript.

  Each escape becomes its byte, and each other character stays: a "+" does
  not become a space. Raises `Web.URIError` when a "%" has no two hex digits
  after it, and when the bytes of the escapes are not valid UTF-8.

  ## Examples

      iex> Web.decode_uri_component("a%2Fb%20caf%C3%A9+1")
      "a/b café+1"

      iex> Web.decode_uri_component("100%")
      ** (Web.URIError) The text has an escape that is not valid percent-encoded UTF-8.
  """
  @spec decode_uri_component(String.Chars.t()) :: String.t()
  def decode_uri_component(value), do: value |> uri_text() |> URICoding.decode(:none)

  @doc """
  Decodes a complete URI, as `decodeURI(encodedURI)` of ECMAScript.

  As `decode_uri_component/1`, but the escapes of the characters `; / ? : @
  & = + $ , #` stay: they do not separate the parts of the URI.

  ## Examples

      iex> Web.decode_uri("https://example.com/a%20b%2Fc")
      "https://example.com/a b%2Fc"
  """
  @spec decode_uri(String.Chars.t()) :: String.t()
  def decode_uri(value), do: value |> uri_text() |> URICoding.decode(:reserved)

  # ToString of ECMAScript.
  defp uri_text(nil), do: "null"
  defp uri_text(value), do: to_string(value)

  @doc """
  Encodes a string as Base64, as `btoa(data)` of the HTML Standard.

  Each code point of `string` must be from U+0000 to U+00FF: the function
  encodes one byte for each code point. Raises a `Web.DOMException` with
  the name `"InvalidCharacterError"` for a code point above U+00FF, as the
  HTML Standard specifies.

  ## Examples

      iex> Web.btoa("hello")
      "aGVsbG8="

      iex> Web.btoa("ÿ")
      "/w=="
  """
  @spec btoa(String.t()) :: String.t()
  def btoa(string) when is_binary(string) do
    string
    |> byte_string_to_binary!()
    |> Base.encode64()
  end

  @doc """
  Returns a structured clone of `value`, as `structuredClone()` of the HTML
  Standard.

  A `Web.MessagePort` and a `Web.BroadcastChannel` use the same algorithm
  for each message.

  ## The values that can be cloned

  All data can be cloned: numbers, atoms, binaries, lists, tuples, maps, and
  structs that have only data. An Elixir term cannot change, thus the clone
  of such data is the same term.

  A value that has an identity gets a new identity:

    * a `Web.ArrayBuffer` and a `Web.Uint8Array`. A change of the clone,
      such as a detach, does not change the source;
    * a `Web.Blob` and a `Web.File`.

  Two references to one of these values are two references to one new
  value in the clone. A `Regex` is compiled again.

  ## The values that cannot be cloned

  The function raises `Web.DOMException` with the name `DataCloneError` for
  a value that refers to something that runs: a pid, a port, a reference,
  or a function. A `Web.Promise`, a `Web.AbortSignal`, a
  `Web.AbortController`, a `Web.Request`, and a `Web.Response` cannot be
  cloned in each of their states. A `Web.MessagePort`, a
  `Web.ReadableStream`, a `Web.WritableStream`, and a `Web.TransformStream`
  can only be transferred.

  A struct of an interface that the Standards do not make serializable
  cannot be cloned, as in a browser: a `Web.Headers`, a `Web.FormData`, a
  `Web.TextDecoder`, a `Web.TextEncoder`, a `Web.URL`, a `Web.URLPattern`,
  a `Web.URLSearchParams`, `Web.Performance` and its entries, and a
  `Web.PerformanceObserverEntryList`.

  ## Options

    * `:transfer` - a list of `Web.ArrayBuffer`, `Web.MessagePort`,
      `Web.ReadableStream`, `Web.WritableStream`, and `Web.TransformStream`
      values to move, not to copy. The function detaches each buffer and
      each port: the clone has the bytes of a buffer, and a new handle to a
      port. The clone has a new stream for each stream, and the stream of
      the list is locked: see "Transfer" in `Web.ReadableStream`. A stream
      that is locked cannot be transferred.

  The function changes nothing when it raises.

  ## Examples

      iex> Web.structured_clone(%{status: :ok, items: [1, 2, {3, "four"}]})
      %{status: :ok, items: [1, 2, {3, "four"}]}

      iex> buffer = Web.ArrayBuffer.new("hello")
      iex> clone = Web.structured_clone(buffer, transfer: [buffer])
      iex> {to_string(clone), Web.ArrayBuffer.detached?(buffer)}
      {"hello", true}

      iex> stream = Web.ReadableStream.from(["a", "b"])
      iex> clone = Web.structured_clone(stream, transfer: [stream])
      iex> {Enum.to_list(clone), Web.ReadableStream.locked?(stream)}
      {["a", "b"], true}

      iex> Web.structured_clone(self())
      ** (Web.DOMException) A pid cannot be cloned.
  """
  @spec structured_clone(term(), keyword()) :: term()
  def structured_clone(value, options \\ []) do
    StructuredData.clone(value, options)
  end

  @doc """
  Reports `error` as an exception that no code caught, as `reportError(e)`
  of the HTML Standard. `error` can be each term, as JavaScript can throw
  each value. Returns `:ok`.

  An `Error` of JavaScript has its own stack: the report shows the place where
  the error occurred. An exception of Elixir has none. Give the stacktrace as
  the second argument:

      try do
        MyApp.work()
      rescue
        error -> Web.report_error(error, __STACKTRACE__)
      end

  Without the stacktrace, or with `nil`, the report shows the place of the
  call. The Standard does not have this argument.

  A stacktrace of Erlang can have the arguments of the function that failed,
  for example for a `FunctionClauseError`, and the report shows them.

  The steps "report an exception" make a `Web.ErrorEvent` with the type
  `"error"`. Its `error` is `error`, and its `filename` and `lineno` are
  the first place of the stacktrace that has a file. The library uses the same
  steps for a listener of an event that raises, throws, or exits, and for a
  callback of a timer that fails.

  A process is a global object, but not an `EventTarget`: the library has
  no event `error` on the global object, and no `onerror` property. Thus
  the report goes to `Logger`, at the level `:error`, with the metadata
  `event` (the `Web.ErrorEvent`) and `crash_reason`: see `Web.ErrorEvent`.
  A host that runs a script language on the library, and whose global
  object is an `EventTarget`, gets the report instead: the host fires the
  event `error` at its global object before the function returns, as the
  Standard specifies.

  ## Examples

      iex> log = ExUnit.CaptureLog.capture_log(fn -> Web.report_error(%RuntimeError{message: "boom"}) end)
      iex> log =~ "(RuntimeError) boom"
      true
  """
  @spec report_error(term(), Exception.stacktrace() | nil) :: :ok
  def report_error(error, stacktrace \\ nil) when is_list(stacktrace) or is_nil(stacktrace),
    do: Report.error(error, stacktrace)

  @typedoc """
  The handle of a timer of `set_timeout/3` or `set_interval/3`.

  The HTML Standard gives a positive integer. The handle of the library is
  an opaque term. `clear_timeout/1` and `clear_interval/1` accept the
  handle of each of the two functions.
  """
  @opaque timer :: Timer.handle()

  @doc """
  Runs `callback` with `arguments` after `timeout` milliseconds, as
  `setTimeout(handler, timeout, ...arguments)` of the HTML Standard.
  Returns the handle of the timer, for `clear_timeout/1`.

  `callback` is a function of the arity `length(arguments)`. The library
  does not run a string of code: it raises `Web.TypeError` for each other
  value. `timeout` becomes a `long` as Web IDL specifies (the integer
  part, modulo 2^32, as a signed number), and a timeout below 0 is 0.

  The timer is a thin wrapper of an Erlang timer:

    * The callback runs in a new short process at the time of the timer.
      It has the `Web.AsyncContext` values of the call, and acts for the
      global object of the caller: for example, its promises and its
      streams have the owner of the promises of the caller, and a timer
      that it sets is a timer of the caller.
    * With no event loop, one process for each caller, the host, keeps the
      Erlang timers of the caller. The host stops when the caller stops,
      and when it has no timer: the timers of a caller that stopped go
      away, and do not run their callbacks.
    * An exception of the callback is reported with the steps of
      `report_error/1`, with no crash report of the process.
    * The callbacks of two timers can run at the same time, in different
      processes. A host that runs a script language on the library runs
      each callback as a task of its event loop instead, one at a time,
      in the sequence of the HTML Standard.
    * A timer that a callback of a timer sets has the timer nesting level
      of that callback plus 1, as the Standard specifies. A timeout of less
      than 4 ms at a nesting level of more than 5 is 4 ms: thus an interval
      of 0 ms waits 4 ms from its sixth callback.

  ## Examples

      iex> test = self()
      iex> _timer = Web.set_timeout(fn message -> send(test, message) end, 10, [:done])
      iex> receive do
      ...>   message -> message
      ...> end
      :done
  """
  @spec set_timeout(function(), number(), list()) :: timer()
  def set_timeout(callback, timeout \\ 0, arguments \\ []),
    do: Timer.start(callback, timeout, arguments, false)

  @doc """
  Runs `callback` with `arguments` each `timeout` milliseconds, until a
  clear, as `setInterval(handler, timeout, ...arguments)` of the HTML
  Standard. Returns the handle of the timer, for `clear_interval/1`.

  The rules of `set_timeout/3` apply. The next timeout starts at the end of
  the callback: two callbacks of one interval never run at the same time.

  ## Examples

      iex> test = self()
      iex> timer = Web.set_interval(fn -> send(test, :tick) end, 5)
      iex> receive do
      ...>   :tick -> Web.clear_interval(timer)
      ...> end
      :ok
  """
  @spec set_interval(function(), number(), list()) :: timer()
  def set_interval(callback, timeout \\ 0, arguments \\ []),
    do: Timer.start(callback, timeout, arguments, true)

  @doc """
  Stops the timer of `handle`, as `clearTimeout(id)` of the HTML Standard:
  its callback does not run, also when its time came and its callback
  waits for its turn. Returns `:ok`.

  The handle of a timer of `set_interval/3` is also correct. A handle of a
  timer that is not active, and `nil`, change nothing. A callback that
  runs now runs to its end.

  ## Examples

      iex> timer = Web.set_timeout(fn -> raise "not called" end, 60_000)
      iex> Web.clear_timeout(timer)
      :ok
      iex> Web.clear_timeout(nil)
      :ok
  """
  @spec clear_timeout(timer() | nil) :: :ok
  def clear_timeout(handle), do: Timer.clear(handle)

  @doc """
  Stops the timer of `handle`, as `clearInterval(id)` of the HTML
  Standard. This is `clear_timeout/1`.
  """
  @spec clear_interval(timer() | nil) :: :ok
  def clear_interval(handle), do: Timer.clear(handle)

  @doc """
  Opens a TCP or TLS socket, as `connect(address, options)` of the Sockets
  API of WinterTC.

  `address` is a string `"host:port"`, or a `SocketAddress`: a map or a
  keyword list with `:hostname` and `:port`. The host parser of the URL
  Standard parses the host: a domain, an IPv4 address, or an IPv6 address
  (with brackets in the string). The socket connects to the host that the
  parser gives, for example `"example.com"` for `"Example.COM"`. The
  options are the members
  of `SocketOptions`: `:secure_transport` (`"off"`, the default, `"on"`,
  or `"starttls"`), `:allow_half_open`, `:sni`, and `:alpn`. See
  `Web.Socket` for each member and for the settings of the application. A
  dictionary of Web IDL ignores each other member.

  Raises a `SocketError` (a `Web.TypeError`) for an address or an option
  that is not valid, for example a host that the URL parser refuses, such
  as a host with a space, CR, or LF. The socket connects after the call:
  see the promise `opened`.

  The Sockets API of WinterTC has no limit of ports or addresses, and this
  function has none: it connects to a loopback address, to a private
  address, and to each port. The socket looks up a name when it connects,
  thus a check of the addresses of the name before the call does not stop
  DNS rebinding. An application that connects to an address from an
  untrusted source must do its own check.
  """
  @spec connect(String.t() | map() | keyword(), map() | keyword()) :: Web.Socket.t()
  def connect(address, options \\ %{}) do
    # `Web.Socket` raises the `SocketError` for options that are not a
    # dictionary.
    options = if is_list(options) or is_map(options), do: socket_options(options), else: options
    Web.Socket.start_socket(self(), address, options)
  end

  # The members of `SocketOptions` that the library has.
  defp socket_options(options),
    do: options |> Map.new() |> Map.take([:secure_transport, :allow_half_open, :sni, :alpn])

  @doc """
  Starts a fetch, as `fetch(input, init)` of the Fetch Standard.

  ## Arguments

    - `input` - a URL as a string, a `Web.URL`, or a `Web.Request`.
    - `init` - a keyword list with the members of `RequestInit`: see
      `Web.Request.new/2`. Each option replaces the value of an input
      request. For example:
      - `:method` - the HTTP method, a string or an atom. The default is
        `"GET"`.
      - `:headers` - a `Web.Headers`, a map, or a list of pairs.
      - `:body` - the body of the request: see `Web.Request.new/2`.
      - `:redirect` - `"follow"` (the default), `"error"`, or `"manual"`.
      - `:cache` - the cache mode for the HTTP cache of the setting
        `:http_cache`: see "Settings".
      - `:referrer` and `:referrer_policy` - see "The referrer".
      - `:integrity` - the integrity metadata: see "Integrity".
      - `:signal` - a `Web.AbortSignal`. `nil` is `null`: the fetch does
        not follow the signal of an input request. Each other value gives a
        rejection with `Web.TypeError`.

  ## The schemes

  The steps "scheme fetch" of the Fetch Standard:

    - `http:` and `https:` - an HTTP request on a pool of connections.
    - `blob:` - the blob of a URL from `Web.URL.create_object_url/1`. A
      `Range` header of one range gives the status 206 and the bytes of the
      range. The steps of the Standard apply also to a suffix length that
      is larger than the blob: `bytes=-15` of 10 bytes gives the last 5
      bytes and `Content-Range: bytes -5-9/10`.
    - `data:` - the steps "data: URL processor" give the body and the header
      `Content-Type`: the MIME type of the URL, or
      `text/plain;charset=US-ASCII`. The body is percent-decoded, and a
      MIME type that ends with `;base64` gives the forgiving-base64 decode
      of the body. A URL with no `,` or with a body that is not valid
      base64 gives a network error. The method `HEAD` gives a response with
      no body.
    - `about:`, `file:`, and each other scheme, for example `tcp:` - a
      network error. The fetch makes no connection. The Standard has a
      response for `about:blank`, but only for a navigation. For a TCP
      connection with no HTTP, use `connect/2`.

  ## The header fields

  A request of an `http:` or `https:` URL with no `Accept` gets the value
  `*/*`, and a `POST` or a `PUT` with no body gets `Content-Length: 0`, as
  the Fetch Standard specifies.

  On HTTP/1.1, each name goes in the case of the header list, for example
  `X-Name` for `headers: %{"X-Name" => "1"}`: see `Web.Headers`. HTTP/2
  permits only names in lower case. The values of one name go in one field,
  with `", "` between them, and with `"; "` for `Cookie`.

  A server runtime has no guard for the forbidden request-header names of
  the Fetch Standard, as Node.js and Deno. But a header field that changes
  the framing of the request can make the server read a part of the body
  as a second request (request smuggling). Thus `fetch` of an `http:` or
  `https:` URL applies the rules of undici, the `fetch` of Node.js, before
  it makes a connection. A request that does not obey them rejects with
  `Web.TypeError`:

    - `Content-Length` - a decimal number, and each value the same. A body
      of a known length must have that length, and the request has one
      field. A request with no body can have only `0`. A body from a stream
      goes with no chunked coding: when the stream gives more or fewer
      bytes, the request fails and its connection closes.
    - `Transfer-Encoding`, `Keep-Alive`, `Upgrade`, and `Expect` - refused.
    - `Connection` - only `close` or `keep-alive`. With `close`, the
      connection closes at the end of the response.
    - `Host` - one field at most, with a host and an optional port, as
      RFC 9112 (section 3.2) and RFC 9110 (section 7.2) specify: for
      example `example.com:8080` or `[::1]`. undici does not have this
      rule. The field stays for the origin of the URL. A redirect to a
      different origin removes it, with `Authorization`, `Cookie`, and
      `Proxy-Authorization`.

  ## The referrer

  The option `:referrer` is the URL of the page or of the document that
  caused the request. `fetch` sends it in the header `Referer`, as Referrer
  Policy (W3C) specifies. A library has no document, thus the default value,
  `"about:client"`, sends no header.

  The option `:referrer_policy` tells how much of the URL goes to the
  server. The default is `"strict-origin-when-cross-origin"`:

  | Policy | Same origin | Different origin | From `https:` to `http:` |
  | ------ | ----------- | ---------------- | ------------------------ |
  | `"no-referrer"` | - | - | - |
  | `"no-referrer-when-downgrade"` | URL | URL | - |
  | `"same-origin"` | URL | - | - |
  | `"origin"` | origin | origin | origin |
  | `"strict-origin"` | origin | origin | - |
  | `"origin-when-cross-origin"` | URL | origin | origin |
  | `"strict-origin-when-cross-origin"` | URL | origin | - |
  | `"unsafe-url"` | URL | URL | URL |

      # Sends "Referer: https://example.com/page?id=1".
      Web.fetch("https://example.com/image", referrer: "https://example.com/page?id=1#top")

      # Sends "Referer: https://example.com/".
      Web.fetch("https://cdn.example/image", referrer: "https://example.com/page?id=1#top")

  The header never has the user name, the password, or the fragment of the
  URL. A URL of more than 4096 bytes gives its origin. Only an `http:` or
  `https:` URL is a referrer. The policy applies again to each URL of a
  redirect, and the header `Referrer-Policy` of a redirect sets the policy
  of the next request.

  The Fetch Standard forbids `Referer` in the option `:headers`. A server
  runtime permits it: that value goes to the server as it is, also after a
  redirect, and the two options then have no effect.

  ## The status 421

  A server gives the status 421 (Misdirected Request) when it cannot answer
  a request of this connection. `fetch` then sends the request again one
  time, on a new connection, as the Fetch Standard specifies. A second 421
  goes to the caller. A body from a stream cannot go a second time, thus
  the caller gets the first 421.

  ## Redirects

  With `redirect: "follow"`, `fetch` follows a redirect (the status 301,
  302, 303, 307, or 308 with a `Location`) 20 times at most, as the steps
  "HTTP-redirect fetch" of the Fetch Standard specify:

    - 303 changes each method but `GET` and `HEAD` to `GET`, and 301 and
      302 change `POST` to `GET`. The next request then has no body. 307
      and 308 keep the method and the body.
    - A body from a stream cannot go a second time. Thus a redirect that
      is not 303 is a network error with the cause
      `:redirect_stream_body` for such a body, also a 301 or a 302 for
      `POST`: the Standard checks the body before it changes the method.
    - The field `Location` has one value. A response with two `Location`
      fields or more is a network error with the cause
      `:redirect_invalid_location`, also when the fields have the same
      value.
    - A location that is not UTF-8 gets the percent-encoding of each byte
      that is not ASCII, as in the browsers. The Standard does not specify
      this case.
    - A redirect to a different origin removes `Authorization`, `Cookie`,
      `Host`, and `Proxy-Authorization`. It keeps the other header fields
      of the caller, for example a key in `X-API-Key`, and the body of a
      307 or a 308, also to an `http:` URL, as the Standard and undici do.
      To send such a field or a body to one origin only, use
      `redirect: "manual"` and check each redirect.

  With `redirect: "manual"`, the promise fulfils with the redirect response
  as it comes from the network: its status, its `Location`, its other
  header fields (for example `Set-Cookie`), and its body. The Fetch
  Standard gives an opaque-redirect response with no such data. undici
  gives the response as it comes, as the library does. With
  `redirect: "error"`, a response with a redirect status (301, 302, 303,
  307, or 308) is a network error with the cause `:redirect_error`, also
  when it has no `Location`, as the Standard specifies.

  ## Untrusted URLs

  `fetch` has no guard against server-side request forgery (SSRF). It
  connects to each address of a URL: a loopback address, a private
  address, a link-local address such as `169.254.169.254`, and each port
  that is not a bad port of the Fetch Standard. It looks up a name when it
  connects, also for each redirect. Thus a check of the addresses of a
  name before the fetch does not stop DNS rebinding: the name can give a
  different address for the connection. An application that fetches a URL
  from an untrusted source must do its own check, for example with a proxy
  that refuses the private addresses, and with `redirect: "manual"` for
  each redirect.

  The proxy of the setting `:proxy` is not such a check with the value
  `:system`: a connection to a loopback host (`localhost`, a name that
  ends in `.localhost`, 127.0.0.0/8, or `::1`) never uses the proxy. A
  proxy URL or a keyword list in the setting sends each connection through
  the proxy, also to a loopback host, except the hosts of `:no_proxy`.

  ## Integrity

  The option `:integrity` is the integrity metadata of the Fetch Standard,
  for example `"sha256-" <> Base.encode64(:crypto.hash(:sha256, body))`.
  When it is not `""`, the fetch reads the full body, and the promise
  fulfils only when the body matches a digest of the strongest algorithm
  of the metadata (`sha256`, `sha384`, or `sha512`), as W3C Subresource
  Integrity specifies. The response then has the bytes as its body. A
  body that does not match, and a response with no body, give a network
  error. A digest can be base64 or base64url, and options after `?` have
  no effect. Metadata with no known algorithm gives no check.

  ## The service worker

  The setting `config :web, service_worker: handler` names the handler of the
  event `fetch` of the application, as a Service Worker: "HTTP fetch" of the
  Fetch Standard, and "Handle Fetch" of the Service Workers Standard. The
  handler is a module with the callback `c:fetch/2`, or a function with the same
  arguments. The default is `nil`: no handler. The handler gets:

    - each request of this function for an `http:` or `https:` URL, before the
      network;
    - each request from outside that comes to the plug `Web` with no handler in
      its options: see "HTTP" in "Handlers".

  The field `client_id` of the event tells the two apart, as `clientId` of a
  `FetchEvent`. It is the process that made the request, and `nil` for a request
  from outside:

      defmodule MyApp do
        use Web

        @impl Web
        def fetch(request, %{client_id: nil}), do: MyApp.Router.route(request)
        def fetch(request, _event), do: MyApp.Mirror.response(request)
      end

  Read `client_id` before the host of the URL. A client selects the header
  `Host`: a request from outside can have the URL of a different server.

  For a request of this function:

    - The handler gets a clone of the request, and an event with no address.
      The signal of that request aborts with the fetch.
    - A `Web.Response`, or a promise of it, is the response of the fetch. It
      goes through the same steps as a response of the network: the
      redirects, the integrity metadata, and the backpressure of the body. A
      redirect of the handler to a different URL goes to the handler again.
    - `nil`, or a promise of `nil`, sends the request to the network. The
      redirects of the network do not go to the handler.
    - A failure rejects the promise: see "Result".
    - The work of `Web.ExtendableEvent.wait_until/2` continues after the
      response.

  A `fetch` of this handler goes to the network, also from a promise, a `Task`,
  a stream, or a `Web.EventSource` of the handler, and also for a request from
  outside. A process of a raw `spawn/1` does not belong to the handler: its
  requests go to the handler.

  `Web.Cache.add/2`, `Web.Cache.add_all/2`, and `Web.EventSource` also use the
  handler. The URL of a response that the handler made is the URL of the
  request. Its header `Location` must have a complete URL, as
  `Web.Response.redirect/2` gives it.

  A test can name a handler that gives its responses: see
  [Tests with no network](testing.md).

  ## Result

  A `Web.Promise` that fulfils with a `Web.Response`. The function does
  not raise. Each failure is a rejection of the promise:

    - `Web.TypeError` for input that `Web.Request.new/2` refuses. The
      function then makes no connection.
    - The reason of the signal, when the signal aborts the request.
    - `Web.TypeError` with the failure in the field `cause`, for each
      network failure. The message tells the failure also, for example
      `"fetch failed: the host refused the connection"`, or `"fetch
      failed: the certificate of the server is not from a trusted
      certificate authority"`. An error of the socket has the reason of
      Erlang/OTP: for example `:econnrefused`, `:timeout`, `:closed`, or
      `{:tls_alert, {alert, text}}`. The end of the time limit of the
      response head is `:headers_timeout`, and the end of the wait for a
      connection of the pool is `:pool_timeout` (see "Settings"). An error of
      the HTTP protocol is `{:http1, reason}` or `{:http2, reason}`. A failure of the proxy
      of the setting `:proxy` before its tunnel is open is
      `{:proxy, reason}`: for example `{:proxy, :econnrefused}`, or
      `{:proxy, {:status, 407}}` for an answer that is not 2xx. A
      response with the status 407 is also `{:proxy, {:status, 407}}`:
      the Fetch Standard makes it a network error when no user can
      give the credentials of the proxy.
    - `Web.TypeError` with the cause `{:invalid_request_header, name}` or
      `:content_length_mismatch` for a header field that `fetch` refuses
      (see "The header fields"), `:redirect_credentials` for a redirect to
      a URL with a user name or a password, `:integrity_mismatch` for a
      body that does not match the integrity metadata, and `:not_cached` for
      the cache mode `"only-if-cached"` with no stored response.
    - `Web.TypeError` with the cause `{:service_worker, reason}` for a failure
      of the handler of the setting `:service_worker` (see "The service
      worker"): an exception, a rejection, a stop of its process, a value that
      is not a `Web.Response` or `nil`, a response with a body that a read
      used, or the response of `Web.Response.error/0`. For a `Web.TypeError`,
      the promise rejects with that error, for example the error of a `fetch`
      of the handler. A redirected response for a request whose option
      `:redirect` is not `"follow"` gives the cause `:service_worker_redirected`.

  ## Settings

  The Fetch Standard has no time limit for a request. Use
  `Web.AbortSignal.timeout/1` for a limit. These settings limit the wait
  for the network. A request that waits longer rejects with
  `Web.TypeError`, and the value `:infinity` removes a limit:

    - `config :web, connect_timeout: ms` - the time to open a connection:
      the look-up, the connects, and TLS. The default is 10000 ms. The
      cause is `:timeout`.
    - `config :web, headers_timeout: ms` - the time from the send of the
      request (with its body) to the end of the final response head, as
      `headersTimeout` of undici. The default is 300000 ms. An interim
      response (1xx), a part of the head, and a new attempt of the request
      do not start the time again. The limit holds also when the server
      sends with no gap, and the client keeps nothing for an interim
      response. Each request of a redirect has its own time. The cause is
      `:headers_timeout`. The connection closes, or the stream of a shared
      HTTP/2 connection gets `RST_STREAM`. The body has no such limit.
    - `config :web, pool_timeout: ms` - the time that a request waits for
      a connection of the pool of its origin, when the 25 connections of
      the origin are in use. The default is 300000 ms. The cause is
      `:pool_timeout`. A request on a shared HTTP/2 connection does not
      use the pool.
    - `config :web, receive_timeout: ms` - the time to wait for the next
      message of the network: a part of the response head or of the body.
      Each message starts the time again. The default is 300000 ms. The
      cause is `:timeout`.

  These settings are for the HTTP cache of the Fetch Standard: see [The HTTP
  cache](http-cache.md):

    - `config :web, http_cache: kind` - `false` (the default) for no cache,
      `:private` for a program with one user, or `:shared` for a server that
      does requests for more than one user.
    - `config :web, http_cache_quota: bytes` - the largest size of the stored
      responses. The default is 64 MiB, and `:infinity` gives no limit.

  These settings limit the memory of a response body:

    - `config :web, max_content_codings: count` - the largest number of
      content codings in the headers `Content-Encoding` of a response,
      also codings that the library does not know. The default is 5, as
      in curl. A response with more codings rejects with the cause
      `:too_many_content_codings`: each coding has a decoder, and each
      decoder takes memory.
    - `config :web, max_brotli_windows: bytes` - the largest sum of the
      windows of the `br` codings of a response. The default is 32 MiB:
      two codings with the largest window of RFC 7932 (16 MiB). A larger
      sum rejects a read of the body with `Web.TypeError`. The brotli
      decoder in Elixir keeps 1.25 times each window at most. `:infinity`
      gives no limit.
    - `config :web, max_body_size: bytes` - the largest body, after the
      content decoding, that a read of all the bytes takes: for example
      `Web.Response.text/1`. The default is `:infinity` (no limit). A
      larger body rejects the read with `Web.TypeError`, and the read
      cancels the body: the connection closes, and the decoder stops. A
      read of the stream of the body has no limit, because it has
      backpressure.

  A `zstd` body with a window larger than 8 MiB is not valid, as RFC 9659
  specifies for HTTP: a read of the body rejects with `Web.TypeError`.

  The setting `config :web, proxy: proxy` selects an HTTP proxy. The
  default `:system` reads the environment variables of the proxy: see
  [Proxy](proxy.md). The other settings of the HTTP client are in
  [Settings](settings.md).

  The setting `config :web, service_worker: handler` puts a handler before the
  network: see "The service worker".

  ## Examples

      iex> promise = Web.fetch("http://localhost_nxdomain")
      iex> is_struct(promise, Web.Promise)
      true

      iex> req = Web.Request.new("http://localhost_nxdomain")
      iex> is_struct(Web.fetch(req), Web.Promise)
      true
  """
  @spec fetch(String.t() | Web.URL.t() | Web.Request.t(), keyword()) ::
          Web.Promise.t()
  def fetch(input, init \\ []) do
    request = Web.Request.new(input, init)
    :ok = Web.Request.ensure_body_usable!(request)

    try do
      Web.AbortSignal.check!(request.signal)
    catch
      :throw, {:abort, reason} -> abort_fetch(request, reason)
    else
      :ok -> request |> fetch_request() |> check_integrity(request)
    end
  rescue
    # Input that the `Request` constructor refuses gives a rejection, as the
    # Fetch Standard specifies. The function makes no connection.
    error in [TypeError] -> Web.Promise.reject(error)
  end

  # The steps "abort the fetch() call" for a signal that is aborted before
  # the fetch starts: the promise rejects with the abort reason, and a body
  # of the request that is a stream gets a cancel with the same reason.
  defp abort_fetch(%Web.Request{body: %Web.ReadableStream{} = body}, reason) do
    promise = Web.Promise.reject(reason)
    _cancel = Web.ReadableStream.cancel(body, reason)
    promise
  end

  defp abort_fetch(_request, reason), do: Web.Promise.reject(reason)

  # The process of an HTTP request is the promise of `fetch`: see
  # `Web.Dispatcher.RequestProcess`.
  defp fetch_request(%Web.Request{dispatcher: dispatcher} = request)
       when dispatcher in [nil, HTTP] do
    module = dispatcher || Web.Resolver.resolve(request.url)
    module.__start__(request, &fetch_error(&1, request))
  end

  defp fetch_request(request), do: fetch_with_executor(request)

  # The step of "main fetch" of the Fetch Standard for a request with
  # integrity metadata: the fetch reads the full body, and the promise
  # fulfils only when the bytes match the metadata (W3C Subresource
  # Integrity, see `Web.Internal.Integrity`). A response with no body, or
  # with bytes that do not match, is a network error. The response gets the
  # bytes as its body. A failure of the body, or an abort, rejects the
  # promise as the read of the body rejects.
  defp check_integrity(promise, %Web.Request{integrity: ""}), do: promise

  defp check_integrity(promise, request),
    do: Web.Promise.then(promise, &integrity_response(&1, request))

  defp integrity_response(%Web.Response{body: nil}, request),
    do: Web.Promise.reject(fetch_error(:integrity_mismatch, request))

  defp integrity_response(response, request) do
    Web.Body.__read_all_bytes__(response.body, fn bytes ->
      if Integrity.bytes_match?(bytes, request.integrity) do
        lazy = LazyStream.new({:bytes, bytes}, request.signal)
        {:ok, %{response | body: %Web.ReadableStream{lazy: lazy}}}
      else
        {:error, fetch_error(:integrity_mismatch, request)}
      end
    end)
  end

  defp fetch_with_executor(request) do
    Web.Promise.new(fn resolve, reject ->
      try do
        case do_fetch_with_signal(request) do
          {:ok, response} -> resolve.(response)
          {:error, reason} -> reject.(fetch_error(reason, request))
        end
      catch
        # A dispatcher throws this when the signal aborts the request.
        :throw, {:abort, reason} -> reject.(reason)
      end
    end)
  end

  # The Fetch Standard has two forms of rejection: the abort reason of the
  # signal, and `TypeError` for each other failure. The field `cause` of the
  # `TypeError` has the failure of the dispatcher.
  # The signal of a request is a `Web.AbortSignal`: see `Web.Request.new/2`.
  defp fetch_error(:aborted, %Web.Request{signal: signal}) do
    Web.AbortSignal.__end_reason__(signal)
  end

  defp fetch_error(%Web.DOMException{} = error, _request), do: error
  defp fetch_error(%Web.WebSocketError{} = error, _request), do: error
  defp fetch_error(%TypeError{} = error, _request), do: error

  # A handler of the setting `:service_worker` that gives the promise of its
  # own `fetch` changes nothing: the error is the error of that `fetch`.
  defp fetch_error({:service_worker, %TypeError{} = error}, _request), do: error

  defp fetch_error(reason, _request) do
    TypeError.exception(message: "fetch failed" <> fetch_error_detail(reason), cause: reason)
  end

  defp fetch_error_detail(:redirect_error), do: ": the redirect mode is \"error\""
  defp fetch_error_detail(:too_many_redirects), do: ": too many redirects"

  defp fetch_error_detail(:redirect_stream_body),
    do: ": a redirect cannot send a stream body again"

  defp fetch_error_detail(:redirect_unsupported_scheme),
    do: ": the redirect URL must be HTTP or HTTPS"

  defp fetch_error_detail(:redirect_invalid_location), do: ": the redirect URL is not valid"

  defp fetch_error_detail(:redirect_credentials),
    do: ": the redirect URL includes credentials"

  defp fetch_error_detail({:invalid_request_header, name}),
    do: ": fetch does not send the request header #{inspect(name)} with this value"

  defp fetch_error_detail(:content_length_mismatch),
    do: ": the length of the request body is not its Content-Length"

  defp fetch_error_detail(:integrity_mismatch),
    do: ": the response body does not match the integrity metadata"

  defp fetch_error_detail({:scheme_not_supported, scheme}),
    do: ": the library cannot fetch a URL with the scheme #{inspect(scheme)}"

  defp fetch_error_detail({:service_worker, reason}) when is_exception(reason),
    do: ": the service worker failed: #{Exception.message(reason)}"

  defp fetch_error_detail({:service_worker, _reason}), do: ": the service worker failed"

  defp fetch_error_detail(:not_cached),
    do: ": the cache mode is \"only-if-cached\", and the HTTP cache has no response"

  defp fetch_error_detail(:service_worker_redirected),
    do: ": the service worker gave a redirected response, and the redirect mode is not \"follow\""

  defp fetch_error_detail(:bad_port), do: ": the port of the URL is a bad port"
  defp fetch_error_detail(:data_url_not_valid), do: ": the data: URL is not valid"

  defp fetch_error_detail(:timeout), do: ": the server did not answer in time"
  defp fetch_error_detail(:headers_timeout), do: ": the response head did not come in time"

  defp fetch_error_detail(:pool_timeout),
    do: ": no connection of the pool of the origin was free in time"

  defp fetch_error_detail(:too_many_content_codings),
    do: ": the response has more content codings than the setting max_content_codings"

  # A reason of the network: see `Web.Internal.NetworkError`.
  defp fetch_error_detail(reason) do
    case NetworkError.text(reason) do
      nil -> ""
      text -> ": " <> text
    end
  end

  # The streams that the dispatcher makes get the source of the signal of the
  # request as their ambient signal: an abort puts them in the errored
  # state. A signal that no abort can reach changes nothing.
  defp do_fetch_with_signal(%Web.Request{signal: signal} = request) do
    case Web.AbortSignal.__source__(signal) do
      nil -> do_fetch(request)
      source -> Web.AsyncContext.with_signal(source, fn -> do_fetch(request) end)
    end
  end

  # A different dispatcher in the internal field `dispatcher` of the
  # request. The field is not a part of the public API: the tests set it.
  defp do_fetch(%Web.Request{dispatcher: dispatcher} = request) do
    Web.AbortSignal.check!(request.signal)
    dispatcher.fetch(request)
  end

  defp build_using({operator, _meta, [pattern, resource]}, block, caller)
       when operator in [:<-, :=] do
    using_ast(pattern, resource, block, caller)
  end

  defp build_using(resource, block, caller) do
    using_ast(quote(do: _), resource, block, caller)
  end

  # The match of the pattern is in the function: the resource is released
  # also when the match fails.
  defp using_ast(pattern, resource, block, caller) do
    resource_var = Macro.unique_var(:using_resource, caller.module || __MODULE__)

    quote do
      unquote(resource_var) = unquote(resource)
      :ok = Web.Symbol.check_disposable!(unquote(resource_var))

      Web.Symbol.run_using(unquote(resource_var), fn ->
        unquote(pattern) = unquote(resource_var)
        unquote(block)
      end)
    end
  end

  defp byte_string_to_binary!(string) do
    string
    |> String.to_charlist()
    |> Enum.reduce([], fn
      codepoint, acc when codepoint in 0..255 ->
        [codepoint | acc]

      _codepoint, _acc ->
        raise Web.DOMException.new(
                "Failed to execute btoa: input contains characters outside the Latin1 range",
                "InvalidCharacterError"
              )
    end)
    |> Enum.reverse()
    |> :erlang.list_to_binary()
  end

  defp base64_text?(<<char, rest::binary>>)
       when char in ?A..?Z or char in ?a..?z or char in ?0..?9 or char in [?+, ?/, ?=],
       do: base64_text?(rest)

  defp base64_text?(<<>>), do: true
  defp base64_text?(_text), do: false

  # A "=", one character or more, and then a character that is not "=".
  defp data_after_padding?(text) do
    case :binary.match(text, "=") do
      :nomatch ->
        false

      {index, 1} ->
        tail_start = index + 2

        tail_start < byte_size(text) and
          binary_part(text, tail_start, byte_size(text) - tail_start) |> String.replace("=", "") !=
            ""
    end
  end

  defp normalize_base64(string) do
    trimmed = :binary.replace(string, ["\t", "\n", "\f", "\r", " "], "", [:global])

    cond do
      trimmed == "" ->
        {:ok, ""}

      not base64_text?(trimmed) ->
        {:error, :invalid}

      data_after_padding?(trimmed) ->
        {:error, :invalid}

      true ->
        stripped = String.trim_trailing(trimmed, "=")
        padding_size = byte_size(trimmed) - byte_size(stripped)

        cond do
          padding_size > 2 ->
            {:error, :invalid}

          rem(byte_size(stripped), 4) == 1 ->
            {:error, :invalid}

          true ->
            required_padding = rem(4 - rem(byte_size(stripped), 4), 4)
            {:ok, stripped <> String.duplicate("=", required_padding)}
        end
    end
  end
end
