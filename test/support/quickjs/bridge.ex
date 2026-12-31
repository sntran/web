defmodule Web.Test.QuickJS.Bridge do
  @moduledoc false

  # Runs one file of web-platform-tests in QuickJS against the library.
  #
  # QuickJS runs `testharness.js` and the test file with no change. The
  # classes of the interfaces come from the WebIDL files of WPT: see
  # `test/support/wpt/quickjs/webidl_layer.js`. Each method of a class sends
  # a call to this process, in lines of JSON on the standard input and
  # output of QuickJS. The lines have only ASCII characters.
  #
  # ## The processes
  #
  # This process, the bridge, has the port of QuickJS and the handles. It
  # does no call of the library itself:
  #
  #   * An executor process does each call. JavaScript has one thread: a
  #     call waits until its executor gives the result. The library can call
  #     a JavaScript function during a call, for example the function
  #     `start` of a source. The function can call the library again. The
  #     bridge then gives that call to the next executor that is free. The
  #     executors live until the end of the run: the promises and the locks
  #     of the library belong to the process that made them.
  #   * A JavaScript function is an Elixir function. It sends `:invoke` to
  #     the bridge, and waits for the line `return`. A promise that the
  #     JavaScript function returns is a `Web.Promise` of the bridge, which
  #     the line `jsSettled` settles.
  #   * A promise of the library goes to JavaScript as a promise. A watcher
  #     process waits for it, and the bridge sends the line `settle`.
  #   * A process is a global object of the library. For a file that uses
  #     `performance`, one process of the run is the global object of the
  #     page, and each executor acts for it: see `page_timeline/1`.
  #   * For a `.window.js` file, one process of the run is the window: it
  #     fires the events of `postMessage()` of the window. See
  #     `page_window/1`.
  #
  # All these processes, and the processes that the library starts from
  # them, have the same group leader. Thus the bridge can find them: see
  # `release/0`. At the end of the run, it stops them.
  #
  # ## Timers
  #
  # A test of WPT uses a timer to wait until the work of the platform is
  # complete. The work of the library is in other processes. Thus the timer
  # of the runner asks the bridge first (the line `quiesce`). The bridge
  # answers when the processes of the run are at rest, as it does for each
  # call: see "The answers".
  #
  # ## Values
  #
  # The library has immutable structs. A JavaScript object of an interface
  # is a handle: this process keeps the struct of each handle. An operation
  # that returns `undefined` in WebIDL, such as `append` of `Headers`, puts
  # the new struct of the library in the handle. The struct of a stream, a
  # reader, or a controller refers to a process: the same struct gets the
  # same handle, thus the same JavaScript object.
  #
  # Each other JavaScript object goes to the library as a reference, a
  # `Ref`. It comes back as the same object. `undefined` is `nil`, and
  # `null` is the atom `:null`: a stream can have the two as chunks.
  #
  # ## Structured data
  #
  # A value that the steps of an operation serialize, such as the message
  # of `postMessage()` or the value of `structuredClone()`, goes to the
  # library as its parts: a `JSData`. The library clones it with
  # `Web.structured_clone/2`, as it clones each Elixir term. A part that the
  # library has is its struct: a buffer is a `Web.ArrayBuffer` with the
  # identity of the JavaScript buffer, a `Uint8Array` is a
  # `Web.Uint8Array`, and a blob, a file, and a port are their handles. A
  # part that the library does not have, such as an object or a `Date`, is
  # a `JSValue`. See "Structured data" below, and `serialize` in the layer.
  #
  # ## Tasks
  #
  # A port and a channel fire their events in their own processes, at the
  # same time as JavaScript runs. In a browser, each event is a task of the
  # event loop: it runs after the task that runs now. Thus the bridge holds
  # the call of a listener for such an event, and gives it to JavaScript
  # when the processes of the run are at rest, one event at a time. See
  # `hold_task/4`. A timer of the runner does not fire while the bridge
  # holds such a call: the events of the posts before the timer come first.
  # The window gives its events to the event loop of the run, as a socket
  # does: see "The event loop of the run".
  #
  # ## Names
  #
  # The name of a member goes to a function of the library with these rules:
  #
  #   * the constructor is `new`;
  #   * `getSetCookie` is `get_set_cookie`, and a boolean can end with `?`;
  #   * the setter of an attribute is `name/2` or `set_name/2`;
  #   * the getter of an attribute is `name/1`, or a field of the struct;
  #   * the pairs of an iterable come from `entries/1`, or from the
  #     `Enumerable` protocol;
  #   * an optional argument that the test does not give is not given to the
  #     library, or is `nil` when the library has no function without it.
  #
  # Some members of the library have a different form, for example a
  # keyword list for a dictionary of options. `adapt/5` has these members.
  # A member with no function of the library fails with a message that
  # names the missing function.

  alias Web.Internal.AsyncStep
  alias Web.Internal.EventLoop
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Store
  alias Web.Internal.PerformanceTimeline
  alias Web.Internal.StructuredData
  alias Web.Performance.Mark, as: PerformanceMark
  alias Web.Platform.Test, as: WPT
  alias Web.Test.QuickJS
  alias Web.Test.QuickJS.PAC
  alias Web.Test.QuickJS.Server
  alias Web.Test.QuickJS.Server.Substitution

  @runner Path.expand("../wpt/quickjs/runner.js", __DIR__)
  @layer Path.expand("../wpt/quickjs/webidl_layer.js", __DIR__)
  @timeout 60_000

  defmodule Ref do
    @moduledoc false
    # A JavaScript object that the library keeps, such as a chunk or an
    # error.
    defstruct [:id]
  end

  defmodule JSData do
    @moduledoc false
    # A JavaScript value that the steps of an operation serialize: its parts
    # (`value`), and the number of the call that gave it (`seq`). See
    # "Structured data" and "Tasks".
    defstruct [:value, :seq]
  end

  defmodule JSValue do
    @moduledoc false
    # A part of a `JSData` that the library has no struct for, such as an
    # object, an array, or a `Date`. `id` is the number of the object in the
    # value: a part with the type `:ref` refers to the object with its
    # number, thus the value can have the same object two times, and a
    # cycle.
    defstruct [:type, :id, :value]
  end

  defmodule CacheStorageObject do
    @moduledoc false
    # The object `caches` of the global object. The functions of
    # `Web.CacheStorage` have no instance argument: the object has no state.
    defstruct []
  end

  defmodule PerformanceObject do
    @moduledoc false
    # The object `performance` of the global object. The functions of
    # `Web.Performance` act on the timeline of the global object of the
    # calling process: the object has no state.
    defstruct []
  end

  @interfaces %{
    "AbortController" => Web.AbortController,
    "AbortSignal" => Web.AbortSignal,
    "Blob" => Web.Blob,
    "BroadcastChannel" => Web.BroadcastChannel,
    "ByteLengthQueuingStrategy" => Web.ByteLengthQueuingStrategy,
    # `caches` is the module `Web.CacheStorage`: see `adapt/5`.
    "Cache" => Web.Cache,
    "CacheStorage" => Web.CacheStorage,
    "CloseEvent" => Web.CloseEvent,
    "CompressionStream" => Web.CompressionStream,
    "CountQueuingStrategy" => Web.CountQueuingStrategy,
    "CustomEvent" => Web.CustomEvent,
    "DecompressionStream" => Web.DecompressionStream,
    "Event" => Web.Event,
    "EventSource" => Web.EventSource,
    "EventTarget" => Web.EventTarget,
    # The events of the steps "report an exception" and "notify about
    # rejected promises" of the HTML Standard: see "The global object".
    "ErrorEvent" => Web.ErrorEvent,
    "File" => Web.File,
    "FormData" => Web.FormData,
    "Headers" => Web.Headers,
    "Lock" => Web.Lock,
    "LockManager" => Web.LockManager,
    "MessageChannel" => Web.MessageChannel,
    "MessageEvent" => Web.MessageEvent,
    "MessagePort" => Web.MessagePort,
    "Navigator" => Web.Navigator,
    # `performance` is the module `Web.Performance`. An entry is a struct:
    # the attributes of `PerformanceEntry` are its fields.
    "Performance" => Web.Performance,
    "PerformanceEntry" => Web.Performance,
    "PerformanceMark" => Web.Performance.Mark,
    "PerformanceMeasure" => Web.Performance.Measure,
    "PerformanceObserver" => Web.PerformanceObserver,
    "PerformanceObserverEntryList" => Web.PerformanceObserverEntryList,
    "PerformanceResourceTiming" => Web.PerformanceResourceTiming,
    "PerformanceServerTiming" => Web.PerformanceServerTiming,
    "PromiseRejectionEvent" => Web.PromiseRejectionEvent,
    "ReadableByteStreamController" => Web.ReadableByteStreamController,
    "ReadableStream" => Web.ReadableStream,
    "ReadableStreamBYOBReader" => Web.ReadableStreamBYOBReader,
    "ReadableStreamBYOBRequest" => Web.ReadableStreamBYOBRequest,
    "ReadableStreamDefaultController" => Web.ReadableStreamDefaultController,
    "ReadableStreamDefaultReader" => Web.ReadableStreamDefaultReader,
    "Request" => Web.Request,
    "Response" => Web.Response,
    "TextDecoder" => Web.TextDecoder,
    "TextDecoderStream" => Web.TextDecoderStream,
    "TextEncoder" => Web.TextEncoder,
    "TextEncoderStream" => Web.TextEncoderStream,
    "TransformStream" => Web.TransformStream,
    "TransformStreamDefaultController" => Web.TransformStreamDefaultController,
    "URL" => Web.URL,
    "URLPattern" => Web.URLPattern,
    "URLSearchParams" => Web.URLSearchParams,
    "WebSocket" => Web.WebSocket,
    "WebSocketError" => Web.WebSocketError,
    "WebSocketStream" => Web.WebSocketStream,
    "WritableStream" => Web.WritableStream,
    "WritableStreamDefaultController" => Web.WritableStreamDefaultController,
    "WritableStreamDefaultWriter" => Web.WritableStreamDefaultWriter,
    # The Web Cryptography API: `crypto` is the module `Web.Crypto`, and
    # `crypto.subtle` is the module `Web.SubtleCrypto`. See `adapt/5`.
    # `getRandomValues()` throws a `QuotaExceededError` of Web IDL.
    "Crypto" => Web.Crypto,
    "CryptoKey" => Web.CryptoKey,
    "SubtleCrypto" => Web.SubtleCrypto,
    "QuotaExceededError" => Web.QuotaExceededError
  }

  # The operations of the global object that the runner gives to the
  # library: `fetch` of a blob URL, and `structuredClone`. The window of a
  # `.window.js` file is an event target: see `page_window/1`.
  @globals %{"WindowOrWorkerGlobalScope" => Web, "Window" => Web.EventTarget}

  # The objects of the library that have no interface in the WebIDL files,
  # and are not globals: the default asynchronous iterator of WebIDL. Its
  # name is the class string of its prototype.
  @iterators %{"ReadableStream AsyncIterator" => Web.ReadableStreamAsyncIterator}

  @performance_paths ["performance-timeline/", "resource-timing/", "user-timing/"]

  # The global object of a browser has `crypto`. The tests of the Web
  # Cryptography API use it, and one test of compression makes its input
  # with `crypto.getRandomValues()`.
  @crypto_paths ["WebCryptoAPI/", "compression/"]

  @navigator_paths [
    "web-locks/",
    "html/webappapis/system-state-and-capabilities/the-navigator-object/"
  ]

  @cache_paths ["service-workers/cache-storage/", "local/request-tasks"]

  # `testharness.js` makes an `AbortController` for each test when the
  # global has one: two calls of the library for each test. Thus only the
  # tests that use these interfaces get them.
  @scoped %{
    "AbortController" => [
      "streams/",
      "dom/",
      "fetch/api/abort",
      "fetch/api/request",
      "fetch/api/response",
      "websockets/stream/",
      "web-locks/",
      "service-workers/cache-storage/cache-abort",
      "local/request-tasks"
    ],
    "AbortSignal" => [
      "streams/",
      "dom/",
      "fetch/api/abort",
      "fetch/api/request",
      "fetch/api/response",
      "websockets/stream/",
      "web-locks/",
      "service-workers/cache-storage/cache-abort",
      "local/request-tasks"
    ],
    # Server-sent events: the definitions come from `html.idl`, see
    # `extra_idls/1`. The local test of the event loop of the run uses an
    # event source.
    "EventSource" => ["eventsource/", "local/event-loop-tasks"],
    # The WebSockets Standard, and the interfaces of the pull request
    # whatwg/websockets#48: see `extra_idls/1`.
    "CloseEvent" => ["websockets/"],
    "WebSocket" => ["websockets/"],
    "WebSocketError" => ["websockets/"],
    "WebSocketStream" => ["websockets/"],
    # The tests of the Performance Timeline, of Resource Timing, and of
    # User Timing. Their global object has `performance`.
    "Performance" => @performance_paths,
    "PerformanceEntry" => @performance_paths,
    "PerformanceMark" => @performance_paths,
    "PerformanceMeasure" => @performance_paths,
    "PerformanceObserver" => @performance_paths,
    "PerformanceObserverEntryList" => @performance_paths,
    "PerformanceResourceTiming" => @performance_paths,
    "PerformanceServerTiming" => @performance_paths,
    # The global object has `crypto`: see `@crypto_paths`.
    "Crypto" => @crypto_paths,
    "CryptoKey" => @crypto_paths,
    "SubtleCrypto" => @crypto_paths,
    "QuotaExceededError" => @crypto_paths,
    # `navigator`, and the Web Locks API. The definitions come from
    # `html.idl` and `web-locks.idl`: see `extra_idls/1`.
    "Navigator" => @navigator_paths,
    "Lock" => ["web-locks/"],
    "LockManager" => ["web-locks/"],
    # The definitions come from `service-workers.idl`: see `extra_idls/1`.
    "Cache" => @cache_paths,
    "CacheStorage" => @cache_paths
  }

  # The suites whose `fetch` goes to the library, and the suites of
  # `EventSource` and of `WebSocket`: the library connects to the server of
  # WPT of the run. See `server/4`.
  @served [
    "fetch/",
    "FileAPI/",
    "resource-timing/",
    "performance-timeline/",
    "eventsource/",
    "websockets/",
    "service-workers/",
    "local/request-tasks"
  ]

  # The suites whose page loads its scripts with a fetch of the library,
  # which makes their "resource" entries. See `load_page/3`.
  @resource_pages ["resource-timing/", "performance-timeline/"]

  @classes Map.new(Map.merge(@interfaces, @iterators), fn {name, module} -> {module, name} end)

  # The structs that are values: two equal structs are two objects.
  # A blob and a file have an identity of their own (`id`), thus the same
  # struct is the same object: `FormData.get/2` gives the same file.
  @values [
    Web.Cache,
    Web.ByteLengthQueuingStrategy,
    Web.CountQueuingStrategy,
    Web.FormData,
    Web.Headers,
    Web.Lock,
    Web.Request,
    Web.Response,
    Web.TextDecoder,
    Web.TextEncoder,
    Web.URL,
    Web.URLPattern,
    Web.URLSearchParams,
    # A key has no identity of its own: two imports of the same key data
    # are two objects.
    Web.CryptoKey
  ]

  @idls [
    "interfaces/FileAPI.idl",
    "interfaces/compression.idl",
    "interfaces/dom.idl",
    "interfaces/encoding.idl",
    "interfaces/fetch.idl",
    "interfaces/hr-time.idl",
    "interfaces/performance-timeline.idl",
    # The enumeration `ReferrerPolicy` of the member `referrerPolicy` of
    # `RequestInit`.
    "interfaces/referrer-policy.idl",
    "interfaces/resource-timing.idl",
    "interfaces/server-timing.idl",
    "interfaces/streams.idl",
    "interfaces/url.idl",
    "interfaces/urlpattern.idl",
    "interfaces/user-timing.idl",
    "interfaces/xhr.idl"
  ]

  # Definitions of other Standards that the files above use.
  @local_idls [Path.expand("../wpt/quickjs/event_handler.idl", __DIR__)]

  # The interfaces of the pull request whatwg/websockets#48, which WPT
  # `interfaces/websockets.idl` does not have yet.
  @websocket_stream_idl Path.expand("../wpt/quickjs/websocket_stream.idl", __DIR__)

  # An open `EventSource` is work in progress for the watchdog of the
  # runner, for at most the time limit of a file of WPT: see `deliver/1`.
  @event_source_limit 10_000

  # The constructors that connect to the server of the run. The server
  # holds their requests until the task of JavaScript ends: see
  # `start_call/2`.
  @held_constructors ["EventSource", "WebSocket", "WebSocketStream"]

  # The operations that write into a buffer argument. The library has
  # immutable buffers: the function gives `{result, new_buffer}`, and the
  # layer copies the bytes of the new buffer into the argument at the index.
  @out_buffers %{{"TextEncoder", "encodeInto"} => 1}

  # The operations that fill a buffer argument and return that argument,
  # such as `getRandomValues()`: the function of the library gives the view
  # with the new bytes. The layer copies the bytes into the argument at the
  # index, and the result is the argument (`$arg`).
  @filled_buffers %{{"Crypto", "getRandomValues"} => 0}

  @local_tests Path.expand("../../wpt/quickjs/local", __DIR__)

  @state {__MODULE__, :state}
  @page {__MODULE__, :page}
  @window {__MODULE__, :window}
  @timers {__MODULE__, :timers}
  @location {__MODULE__, :location}

  @doc """
  Runs the WPT file at `path`, such as `"url/url-searchparams.any.js"`. A
  variant of the file is its query, such as
  `"websockets/Close-1000.any.js?wss"`: see `variant/1`. A path that
  starts with `local/` is a test of the bridge: see `test_file!/1`. Returns
  `%{status: status, message: message, results: results, log: log}`:
  the status of the harness, and a map from the name of each test to
  `{status, message}`. The field `server_errors` has the errors of the
  handlers of the server.
  """
  def run!(path) do
    :ok = __load_code__()

    # A process of its own for each run: no message of a run, such as the
    # answer of a stopped process, comes to the next run.
    {pid, monitor} = spawn_monitor(fn -> exit({:result, run(path)}) end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {:result, result}} -> result
      {:DOWN, ^monitor, :process, ^pid, reason} -> exit(reason)
    end
  end

  defp run(path) do
    {path, query} = variant(path)
    test = test_file!(path)
    source = File.read!(test)
    group = spawn_group_leader(Process.group_leader())
    scripts = meta_scripts(source, Path.dirname(path))
    server = server(path, source, scripts, group)
    proxy = pac(source, Path.dirname(path), server)
    page = page(path, server) <> query
    window? = String.ends_with?(path, ".window.js")

    start = %{
      harness: WPT.tree_file!("resources/testharness.js"),
      idlParser: WPT.tree_file!("resources/webidl2/lib/webidl2.js"),
      layer: @layer,
      idls:
        Enum.map(@idls, &WPT.tree_file!/1) ++
          @local_idls ++ extra_idls(path) ++ window_definitions(window?),
      exposed: exposed(path) ++ if(window?, do: ["Window"], else: []),
      # WPT serves a file with `.https.` in its name on HTTPS: a secure
      # context. The URL of the page stays the same: see `page/2`.
      secure: String.contains?(path, ".https."),
      scripts: Enum.map(scripts, &script(&1, server)),
      test: test,
      testSource: test_source(path, server),
      dir: Path.dirname(path),
      page: page,
      window: window?,
      title: meta_title(source),
      server: server != nil,
      idlGlobal: "resources/idlharness.js" in scripts,
      # The timers of the page are the timers of the library: see "The
      # global object".
      timers: String.starts_with?(path, "html/webappapis/timers/")
    }

    port =
      Port.open({:spawn_executable, QuickJS.path!()}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        {:line, 65_536},
        # A rejection with no handler is an event in a browser. QuickJS
        # stops by default.
        args: ["--no-unhandled-rejection", @runner]
      ])

    # The port is linked to this process. QuickJS can stop before a write
    # of the bridge: the port then stops with `:epipe`.
    Process.flag(:trap_exit, true)

    Process.put(@state, %{
      started: now(),
      page: page,
      server: server,
      port: port,
      group: group,
      handles: %{},
      interned: %{},
      next_handle: 1,
      functions: %{},
      function_ids: %{},
      children: %{},
      links: %{},
      errors: %{},
      promises: %{},
      next_promise: 1,
      js_promises: %{},
      invokes: %{},
      next_invoke: 1,
      executors: %{},
      calls: %{},
      pending: [],
      snapshot: nil,
      deferred: MapSet.new(),
      settles: %{},
      tasks: [],
      task: nil,
      next_task: 1,
      next_seq: 1,
      servers: servers(start.exposed),
      location: nil,
      timers: :ets.new(__MODULE__, [:public])
    })

    init_buffers()
    put(:timeline, page_timeline(start.exposed))
    start = page_window(start)
    if server, do: load_page(path, scripts, page)

    send_line(start)

    try do
      proxy
      |> PAC.use(fn ->
        loop(%{
          port: port,
          line: "",
          results: %{},
          order: [],
          log: [],
          done: nil,
          error: nil,
          at: now()
        })
      end)
      |> Map.put(:server_errors, if(server, do: Server.errors(server), else: []))
    after
      if server, do: Server.stop(server)
      stop_group(group)
      Process.delete(@state)
      close(port)
    end
  end

  # A path that starts with `local/` is a file of `test/wpt/quickjs/local/`:
  # a test of the bridge and of the layer, not a file of WPT.
  defp test_file!("local/" <> name), do: Path.join(@local_tests, name)
  defp test_file!(path), do: WPT.tree_file!(path)

  # A file with the lines `// META: variant=...` runs one time for each
  # variant: WPT makes a page for each one, with the variant as the query
  # of its URL. The helper scripts read it from `location.search`, for
  # example `websockets/constants.sub.js` for `?wss`.
  defp variant(path) do
    case String.split(path, "?", parts: 2) do
      [file, query] -> {file, "?" <> query}
      [file] -> {file, ""}
    end
  end

  # The server of WPT of a file whose `fetch` goes to the library, or
  # `nil`: a file of the suites of `@served` that calls `fetch`, makes an
  # `EventSource`, calls `add` of a cache, or loads a helper script that the
  # server changes (`.sub.`), or that has a page with "resource" entries
  # (`@resource_pages`). The other files start no server: their `fetch`
  # reads a file of WPT next to the test. The files of `websockets/` that
  # connect load `constants.sub.js`.
  #
  # One server for each run: its processes are processes of the run, thus
  # the rest check sees the server while it answers, and the bridge stops
  # them at the end of the run. The stash of a run does not go to the next
  # run, and two files that run at the same time do not share a server.
  defp server(path, source, scripts, group) do
    texts = [source | Enum.map(scripts, &File.read!(WPT.tree_file!(&1)))]

    serve? =
      Enum.any?(@served, &String.starts_with?(path, &1)) and
        (Enum.any?(@resource_pages, &String.starts_with?(path, &1)) or
           Enum.any?(
             texts,
             &Regex.match?(~r/\bfetch\b|\bEventSource\b|\bcache\.add\b|\.sub\./, &1)
           ))

    if serve? do
      leader = Process.group_leader()
      Process.group_leader(self(), group)

      try do
        Server.start()
      after
        Process.group_leader(self(), leader)
      end
    end
  end

  # A helper script of the test: its file, or, for a script that the server
  # changes (`.sub.` in its name), its text after the substitution, with
  # the URL of the script on the server.
  defp script(path, nil), do: WPT.tree_file!(path)

  defp script(path, server) do
    if String.contains?(path, ".sub.") do
      {:ok, bytes} = server.read.(path)

      context = %{
        config: server.config,
        url: Server.origin(server) <> "/" <> path,
        headers: [],
        file: server.read
      }

      %{name: path, source: Substitution.template(bytes, context, "none")}
    else
      WPT.tree_file!(path)
    end
  end

  # The text of a test file that the server changes, or `nil`.
  defp test_source(path, server) do
    if server != nil and String.contains?(path, ".sub."), do: script(path, server).source
  end

  # The page of a file of `@resource_pages` loads its scripts from the
  # server, as the page that WPT makes for an `.any.js` file does: thus the
  # timeline of the page has a "resource" entry for each script. A process
  # of the run that acts for the page fetches them, one after the other.
  # The initiator type of these entries is "fetch", not "script".
  defp load_page(path, scripts, page) do
    timeline = get(:timeline)

    if timeline && Enum.any?(@resource_pages, &String.starts_with?(path, &1)) do
      bridge = self()
      ref = make_ref()
      urls = ["resources/testharness.js", "resources/testharnessreport.js"] ++ scripts ++ [path]

      spawn_in_group(fn ->
        PerformanceTimeline.enter(timeline)
        Enum.each(urls, &load_script(page, &1))
        send(bridge, ref)
      end)

      receive do
        ^ref -> :ok
      end
    end
  end

  defp load_script(page, url) do
    response = Web.await(Web.fetch(absolute_to(page, "/" <> url)))
    Web.await(Web.Response.bytes(response))
  end

  # The global object of a file that uses `performance`: a process of the
  # run, which keeps the timeline of the page. Each executor acts for it, as
  # the code of one page of JavaScript: see `free_executor/0`.
  defp page_timeline(exposed) do
    if "Performance" in exposed do
      bridge = self()
      ref = make_ref()

      spawn_in_group(fn ->
        send(bridge, {ref, PerformanceTimeline.share()})

        receive do
          :stop -> :ok
        end
      end)

      receive do
        {^ref, server} -> server
      end
    end
  end

  # The window of a `.window.js` file: an event target, and a process of
  # the run that fires the events of `postMessage()` of the window, as the
  # posted message task source of the HTML Standard does. The executors
  # send the messages to this process: see `post_to_window/3`. The page
  # gets the handle of the target (`window` of `start`), and the runner
  # makes the global object the object of this handle.
  #
  # The global object of a different file is also an event target (`global`
  # of `start`), but not a window. A file that loads `idlharness.js` has
  # the global object of a worker: see `idlGlobal` in the runner.
  defp page_window(%{window: false, idlGlobal: true} = start) do
    put(:window, nil)
    put(:global, nil)
    Map.put(start, :global, nil)
  end

  defp page_window(%{window: false} = start) do
    target = Web.EventTarget.new()
    Process.group_leader(target.pid, get(:group))
    put(:window, nil)
    put(:global, target)
    Map.put(start, :global, new_handle(target))
  end

  defp page_window(start) do
    target = Web.EventTarget.new()
    Process.group_leader(target.pid, get(:group))
    origin = Web.URL.origin(Web.URL.parse(start.page))
    bridge = self()
    put(:window, spawn_in_group(fn -> window_loop(target, origin, bridge, :queue.new()) end))
    put(:global, target)
    start |> Map.put(:global, nil) |> Map.put(:window, new_handle(target))
  end

  # ---------------------------------------------------------------------------
  # The global object
  #
  # The global object of the run is an event target: the window, or the
  # target of `page_window/1`. The bridge is the host of the library: the
  # function `fire` of the event loop fires an event at that target (see
  # `Web.Internal.EventLoop`). Thus `reportError()`, and a listener that
  # throws, fire `error` at the global object, before the call returns.
  #
  # The event `error` of `reportError()` has the place of the call in the
  # script: the runner sends it before the call (the line `location`), and
  # the executor of the call keeps it (see `start_call/2`).
  #
  # The timers of the files of `html/webappapis/timers/` are the timers of
  # the library: each callback is a task of the event loop of the run. A
  # timer of the library has a handle that is not a number: the table
  # `timers` gives each handle a number, as the `long` of the HTML
  # Standard. The timers of the other files are the timers of the runner.
  # ---------------------------------------------------------------------------

  # The function `fire` of the host, or `nil` with no global target.
  defp global_fire(nil), do: nil

  defp global_fire(target) do
    fn event ->
      event = located(event, Process.get(@location))
      Dispatch.dispatch(target, event, target.pid, trusted: true)
    end
  end

  defp located(%Web.ErrorEvent{} = event, %{"file" => file, "line" => line, "col" => col}),
    do: %{event | filename: file, lineno: line, colno: col}

  defp located(event, _location), do: event

  defp adapt_timer(set, [handler | rest]) do
    {timeout, arguments} =
      case rest do
        [] -> {0, []}
        [timeout | arguments] -> {timeout || 0, arguments}
      end

    table = Process.get(@timers)
    handle = set.(handler, timeout, arguments)
    id = :ets.update_counter(table, :next, 1, {:next, 0})
    true = :ets.insert(table, {id, handle})
    {:ok, id}
  end

  defp clear_timer(clear, [id | _rest]) when is_integer(id) do
    case :ets.lookup(Process.get(@timers), id) do
      [{^id, handle}] -> {:ok, clear.(handle)}
      [] -> {:ok, :ok}
    end
  end

  defp clear_timer(_clear, _args), do: {:ok, :ok}

  # The steps of the task of the window post message steps, after the check
  # of the target origin. The window queues the task on the event loop of
  # the run (see "The event loop of the run"), and fires the event when the
  # bridge runs the task. Thus a listener that the script adds after
  # `postMessage()` gets the event. Message 1 of the protocol also has the
  # number of the call (`seq` of `JSData`): the task comes in the sequence
  # of the posts, with the events of the ports. The record of a `JSData` is
  # always correct, thus the window fires no event `messageerror`.
  defp window_loop(target, origin, bridge, queue) do
    receive do
      {:message, record, seq} ->
        send(bridge, {:web_task, self(), seq})
        window_loop(target, origin, bridge, :queue.in(record, queue))

      {:web_run_task, ref} ->
        {{:value, record}, queue} = :queue.out(queue)
        {data, ports} = StructuredData.deserialize_with_ports(record)

        event =
          Web.MessageEvent.__create__("message",
            data: data,
            ports: ports,
            origin: origin,
            source: target
          )

        Dispatch.dispatch(target, event, target.pid, trusted: true)
        send(bridge, {:web_task_done, ref, 0})
        window_loop(target, origin, bridge, queue)
    end
  end

  # The definitions of server-sent events, of `MessageEvent`, of the
  # channel messaging, and of `structuredClone()` in `html.idl`. The file is
  # large, thus the runner reads only these definitions. A `WebSocket` gives
  # a `MessageEvent` for each message.
  defp extra_idls("websockets/" <> _rest),
    do:
      html_definitions() ++
        [WPT.tree_file!("interfaces/websockets.idl"), @websocket_stream_idl]

  # The Web Cryptography API, with its Secure Curves and its Modern
  # Algorithms. The file of the Modern Algorithms has the enumerations
  # `KeyFormat` and `KeyUsage` of `SubtleCrypto`. The helpers of the tests
  # make the base64url text of a JSON Web Key with `btoa()` of `html.idl`.
  # `getRandomValues()` throws a `QuotaExceededError`: the runner reads only
  # its interface and its dictionary in `webidl.idl`, because the typedefs
  # of that file change the conversions of the layer.
  defp extra_idls("WebCryptoAPI/" <> _rest), do: crypto_definitions()
  defp extra_idls("compression/" <> _rest), do: crypto_definitions()

  defp extra_idls("web-locks/" <> _rest),
    do:
      html_definitions() ++
        navigator_definitions() ++ [WPT.tree_file!("interfaces/web-locks.idl")]

  defp extra_idls("service-workers/cache-storage/" <> _rest),
    do: html_definitions() ++ cache_definitions()

  defp extra_idls("local/request-tasks" <> _rest), do: html_definitions() ++ cache_definitions()

  defp extra_idls("html/webappapis/system-state-and-capabilities/the-navigator-object/" <> _rest),
    do: html_definitions() ++ navigator_definitions()

  # `http-cache.js` puts the list of the responses in a header with `btoa()`.
  defp extra_idls("fetch/http-cache/" <> _rest), do: [btoa_definition() | html_definitions()]
  defp extra_idls(_path), do: html_definitions()

  defp crypto_definitions do
    files = ["webcrypto", "webcrypto-secure-curves", "webcrypto-modern-algos"]

    [quota] =
      Regex.run(
        ~r/^\[[^\]]*\]\ninterface QuotaExceededError .*?^dictionary QuotaExceededErrorOptions \{.*?^\};$/ms,
        File.read!(WPT.tree_file!("interfaces/webidl.idl"))
      )

    html_definitions() ++
      [
        btoa_definition(),
        %{text: quota} | Enum.map(files, &WPT.tree_file!("interfaces/#{&1}.idl"))
      ]
  end

  defp btoa_definition do
    [btoa] =
      Regex.run(
        ~r/^\s*DOMString btoa\(.*\);$/m,
        File.read!(WPT.tree_file!("interfaces/html.idl"))
      )

    %{text: "partial interface mixin WindowOrWorkerGlobalScope {\n" <> btoa <> "\n};"}
  end

  defp html_definitions do
    text = File.read!(WPT.tree_file!("interfaces/html.idl"))

    [events] =
      Regex.run(
        ~r/\[Exposed=[^\]]*\]\s*interface MessageEvent\b.*?dictionary EventSourceInit \{.*?\};/s,
        text
      )

    [channels] =
      Regex.run(
        ~r/\[Exposed=[^\]]*\]\s*interface MessageChannel\b.*?interface BroadcastChannel\b.*?\};/s,
        text
      )

    # The events of errors, and their dictionaries.
    [errors] =
      Regex.run(
        ~r/\[Exposed=[^\]]*\]\s*interface ErrorEvent\b.*?dictionary PromiseRejectionEventInit\b.*?\};/s,
        text
      )

    # The operations of the mixin `WindowOrWorkerGlobalScope`. The other
    # members of the mixin need a window. The library has no Trusted Types:
    # a handler of a timer is a string or a function.
    operations =
      Regex.scan(
        ~r/^\s*(any structuredClone|undefined reportError|long set(Timeout|Interval)|undefined clear(Timeout|Interval))\(.*\);$/m,
        text
      )

    mixin =
      "typedef (DOMString or Function) TimerHandler;\n" <>
        "partial interface mixin WindowOrWorkerGlobalScope {\n" <>
        Enum.map_join(operations, "\n", &hd/1) <> "\n};"

    [%{text: events}, %{text: channels}, %{text: errors}, %{text: mixin}]
  end

  # The interfaces of the section "Caches" of `service-workers.idl`, with the
  # attribute `caches` of the global object. The other interfaces of the file
  # are the service workers.
  defp cache_definitions do
    [text] =
      Regex.run(
        ~r/partial interface mixin WindowOrWorkerGlobalScope \{\s*\[[^\]]*\] readonly attribute CacheStorage caches;.*?dictionary MultiCacheQueryOptions\b.*?\};/s,
        File.read!(WPT.tree_file!("interfaces/service-workers.idl"))
      )

    [%{text: text}]
  end

  # The interface `Navigator` of `html.idl`, with the member of its mixin
  # `NavigatorID` that the WinterTC Minimum Common API asks for:
  # `userAgent`. The global object has `navigator`, as a window has.
  defp navigator_definitions do
    text = File.read!(WPT.tree_file!("interfaces/html.idl"))
    [navigator] = Regex.run(~r/\[Exposed=Window\]\s*interface Navigator \{.*?\};/s, text)
    [user_agent] = Regex.run(~r/^\s*readonly attribute DOMString userAgent;$/m, text)
    [attribute] = Regex.run(~r/^\s*readonly attribute Navigator navigator;$/m, text)

    [
      %{
        text:
          navigator <>
            "\ninterface mixin NavigatorID {\n" <>
            user_agent <>
            "\n};\nNavigator includes NavigatorID;\n" <>
            "partial interface mixin WindowOrWorkerGlobalScope {\n" <> attribute <> "\n};"
      }
    ]
  end

  # The members of `Window` in `html.idl` that the window of a `.window.js`
  # file has: `postMessage()`, and the event handlers of its events, from
  # the mixin `WindowEventHandlers`. The other members need a document.
  defp window_definitions(false), do: []

  defp window_definitions(true) do
    text = File.read!(WPT.tree_file!("interfaces/html.idl"))

    posts =
      Regex.scan(
        ~r/^\s*undefined postMessage\(any message, (USVString targetOrigin|optional WindowPostMessageOptions)\b.*;$/m,
        text
      )

    [handlers] = Regex.run(~r/interface mixin WindowEventHandlers \{.*?\};/s, text)
    handlers = Regex.scan(~r/^\s*attribute EventHandler onmessage(error)?;$/m, handlers)
    [options] = Regex.run(~r/dictionary WindowPostMessageOptions\b.*?\};/s, text)
    members = Enum.map_join(posts ++ handlers, "\n", &hd/1)

    [
      %{
        text:
          "[Exposed=Window]\ninterface Window : EventTarget {\n" <> members <> "\n};\n" <> options
      }
    ]
  end

  defp exposed(path) do
    for {name, _module} <- @interfaces,
        prefixes = Map.get(@scoped, name, [""]),
        Enum.any?(prefixes, &String.starts_with?(path, &1)),
        do: name
  end

  # The URL of the page that WPT makes for the file. It is the base URL of a
  # relative URL, as the API base URL of a document is. With a server, the
  # page is on the server; with no server, the port is the first HTTP port
  # of WPT.
  defp page(path, server) do
    origin = if server, do: Server.origin(server), else: "http://web-platform.test:8000"
    origin <> "/" <> String.replace_suffix(path, ".js", ".html")
  end

  defp done(%{error: nil}, status, message), do: {status, message}
  defp done(%{error: error}, _status, _message), do: {"ERROR", error}

  # QuickJS can stop at the same time as the close: the port is closed
  # already.
  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  # `// META: title=...` is the title of the page that WPT makes for the
  # file.
  defp meta_title(source) do
    case Regex.run(~r{^// META: title=(.*)$}m, source) do
      [_line, title] -> String.trim(title)
      nil -> ""
    end
  end

  # `// META: script=...` names a helper script: a path from the root of
  # WPT, or a path from the directory of the test. The server of WPT
  # rewrites some paths from the root (`Server.rewrite/1`).
  defp meta_scripts(source, dir) do
    for [_line, script] <- Regex.scan(~r{^// META: script=(\S+)}m, source),
        do: meta_path(script, dir)
  end

  defp meta_path("/" <> path, _dir), do: Server.rewrite(path)

  defp meta_path(path, dir),
    do: dir |> Path.join(path) |> Path.expand("/") |> String.trim_leading("/")

  # `// META: pac=...` names a proxy auto-config file, as `script` names a
  # helper script. The proxy is for the time of the run, and only with the
  # server of the run: see `Web.Test.QuickJS.PAC`.
  defp pac(_source, _dir, nil), do: nil

  defp pac(source, dir, server) do
    case Regex.run(~r{^// META: pac=(\S+)}m, source) do
      [_line, file] ->
        text =
          case script(meta_path(file, dir), server) do
            %{source: text} -> text
            path -> File.read!(path)
          end

        PAC.setting(text, server)

      nil ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # The loop
  # ---------------------------------------------------------------------------

  defp loop(run) do
    receive do
      message ->
        # A message: the processes of the run are not at rest. See
        # `release/0`.
        put(:snapshot, nil)
        handle_message(message, run)
    after
      wait_time(run) ->
        if now() - run.at >= @timeout do
          finish(%{run | done: {"TIMEOUT", "No message in #{@timeout} ms."}})
        else
          release()
          loop(run)
        end
    end
  end

  defp handle_message({port, {:data, {:noeol, chunk}}}, %{port: port} = run),
    do: loop(%{run | line: run.line <> chunk, at: now()})

  defp handle_message({port, {:data, {:eol, chunk}}}, %{port: port} = run) do
    line = run.line <> chunk

    case handle_line(line, %{run | line: "", at: now()}) do
      {:done, run} -> finish(run)
      run -> loop(run)
    end
  end

  defp handle_message({port, {:exit_status, status}}, %{port: port} = run),
    do: finish(%{run | done: run.done || {"CRASH", "QuickJS stopped with the status #{status}."}})

  defp handle_message({:EXIT, port, reason}, %{port: port} = run),
    do: finish(%{run | done: run.done || {"CRASH", "QuickJS stopped: #{inspect(reason)}."}})

  defp handle_message(message, run) do
    case message do
      {:done, executor, ref, outcome} -> call_done(executor, ref, outcome)
      {:invoke, pid, ref, function, args} -> js_invoke(pid, ref, function, args)
      {:settled, id, outcome} -> put(:settles, Map.put(get(:settles), id, outcome))
      {:web_task, engine} -> hold_loop_tasks(engine, 1)
      {:web_task, window, seq} -> hold_window_task(window, seq)
      {:web_task_done, ref, count} -> loop_task_done(ref, count)
      {:DOWN, ref, :process, _pid, _reason} -> loop_task_done(ref, 0)
      _other -> :ok
    end

    loop(run)
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The bridge looks at the processes each millisecond while an answer
  # waits for them.
  defp wait_time(run) do
    if Enum.any?(get(:pending), &(&1.reply != nil)) or get(:settles) != %{} or get(:tasks) != [],
      do: 1,
      else: max(0, @timeout - (now() - run.at))
  end

  defp finish(run) do
    {status, message} = run.done

    %{
      status: status,
      message: message,
      results: run.results,
      order: Enum.reverse(run.order),
      log: run.log |> Enum.reverse() |> Enum.join("\n")
    }
  end

  defp handle_line("{" <> _rest = line, run), do: handle_json(JSON.decode!(line), run)

  # A line that is not JSON is an output of QuickJS, for example an error
  # of a script.
  defp handle_line(line, run), do: %{run | log: [line | run.log]}

  defp handle_json(%{"t" => "call", "id" => id} = message, run) do
    start_call(id, message)
    run
  end

  defp handle_json(%{"t" => "resource", "id" => id, "p" => path}, run) do
    reply(id, resource(path))
    run
  end

  defp handle_json(%{"t" => "quiesce", "id" => id}, run) do
    wait(id, [], :quiesce)
    release()
    run
  end

  # The watchdog of the runner: the answer comes when the processes of the
  # run are at rest, as for `quiesce`, and is true when the server of the
  # run also has no request in progress. A handler that waits, such as
  # `trickle.py`, is at rest, but its response is not complete.
  defp handle_json(%{"t" => "idle", "id" => id}, run) do
    wait(id, [], :idle)
    release()
    run
  end

  # The place of the next call of JavaScript, a call of `reportError()`:
  # see "The global object".
  defp handle_json(%{"t" => "location", "id" => id} = message, run) do
    put(:location, Map.take(message, ["file", "line", "col"]))
    reply(id, {:ok, true})
    run
  end

  # The task of JavaScript that made an `EventSource` ended: the held
  # requests continue. See `start_call/2`.
  defp handle_json(%{"t" => "taskEnd", "id" => id}, run) do
    if server = get(:server), do: Server.release(server)
    wait(id, [], {:answer, {:ok, true}})
    release()
    run
  end

  # A task of the event loop of the run starts in JavaScript: see "The
  # event loop of the run".
  defp handle_json(%{"t" => "task", "id" => id}, run) do
    run_loop_task(id)
    run
  end

  defp handle_json(%{"t" => "return"} = message, run) do
    js_return(message)
    run
  end

  defp handle_json(%{"t" => "deferred", "ref" => ref}, run) do
    put(:deferred, MapSet.put(get(:deferred), ref))
    run
  end

  defp handle_json(%{"t" => "jsSettled", "id" => id} = message, run) do
    js_settled(message)
    wait(id, Map.get(message, "w", []), {:answer, {:ok, true}})
    release()
    run
  end

  defp handle_json(%{"t" => "result", "name" => name, "status" => status} = message, run) do
    %{
      run
      | results: Map.put(run.results, name, {status, message["message"]}),
        order: [name | run.order]
    }
  end

  defp handle_json(%{"t" => "error", "message" => message}, run), do: %{run | error: message}

  defp handle_json(%{"t" => "done", "status" => status, "message" => message}, run),
    do: {:done, %{run | done: done(run, status, message)}}

  # A data file of a test. A path that is not a file, for example a
  # directory, gives a `TypeError` to the `fetch` of the test.
  defp resource(path) do
    case File.read(WPT.tree_file!(path)) do
      {:ok, text} -> {:ok, encode(text)}
      {:error, reason} -> {:error, type_error("No file #{path}: #{reason}")}
    end
  rescue
    error -> {:error, type_error(Exception.message(error))}
  catch
    :exit, reason -> {:error, type_error(inspect(reason))}
  end

  defp type_error(message), do: %{"$err" => %{"name" => "TypeError", "message" => message}}

  defp reply(id, answer, extra \\ %{})

  defp reply(id, {:ok, value}, extra),
    do: send_line(Map.merge(%{"id" => id, "ok" => value}, extra))

  defp reply(id, {:ok, value, out}, extra),
    do: send_line(Map.merge(%{"id" => id, "ok" => value, "out" => out}, extra))

  defp reply(id, {:error, error}, extra),
    do: send_line(Map.merge(%{"id" => id, "error" => error}, extra))

  # The runner reads bytes as Latin-1: each other character is an escape
  # of JSON.
  defp send_line(message) do
    json =
      message
      |> JSON.encode!()
      |> then(&Regex.replace(~r/[^\x00-\x7f]/u, &1, fn character -> escape(character) end))

    Port.command(get(:port), [json, "\n"])
  rescue
    # QuickJS stopped: the loop gets the status.
    ArgumentError -> :ok
  end

  defp escape(<<code_point::utf8>>) when code_point < 0x10000, do: unit(code_point)

  defp escape(<<code_point::utf8>>) do
    value = code_point - 0x10000
    unit(0xD800 + Bitwise.bsr(value, 10)) <> unit(0xDC00 + Bitwise.band(value, 0x3FF))
  end

  defp unit(value) do
    "\\u" <> String.pad_leading(Integer.to_string(value, 16), 4, "0")
  end

  # ---------------------------------------------------------------------------
  # The processes of the run
  # ---------------------------------------------------------------------------

  # The group leader of the processes of the run. It gives each request of
  # input or output to the group leader of the test.
  defp spawn_group_leader(leader) do
    spawn(fn -> group_leader_loop(leader) end)
  end

  defp group_leader_loop(leader) do
    receive do
      :stop ->
        :ok

      message ->
        send(leader, message)
        group_leader_loop(leader)
    end
  end

  defp spawn_in_group(fun) do
    pid =
      spawn(fn ->
        receive do
          :go -> fun.()
        end
      end)

    Process.group_leader(pid, get(:group))
    send(pid, :go)
    pid
  end

  @doc false
  # A process of the run that calls a module that is not loaded waits for
  # the code server, which is not a process of the run. The rest check
  # cannot see this work: `process_info/2` of `:current_function` is a
  # signal that the process handles, thus it changes the reductions of the
  # process, and the run never comes to rest. On a busy machine, a load can
  # take more than the 250 ms of the watchdog of the runner, and a test then
  # times out. Thus each run loads the code of the library and of its
  # applications first. In the tests, the server of WPT (see `server/4`) is
  # a part of the application `web`. A module that is loaded costs one
  # lookup.
  def __load_code__ do
    for app <- [:web | Application.spec(:web, :applications)],
        module <- Application.spec(app, :modules) || [],
        do: Code.ensure_loaded(module)

    :ok
  end

  defp members(group) do
    for pid <- Process.list(), Process.info(pid, :group_leader) == {:group_leader, group}, do: pid
  end

  @at_rest [:group_leader, :status, :message_queue_len, :reductions]

  # The reductions of each process of the run, or `nil` when a process runs
  # or has a message. A process that waits for the return of a JavaScript
  # function (`invoking`) is at rest also with messages: it reads them only
  # after the return. For example, `close()` of an `EventSource` in its own
  # listener sends a message to the process of the event source. While a
  # promise of JavaScript is pending, a process that waits with messages is
  # held (`{:held, reductions}`): see `held_by_javascript?/1`.
  #
  # The lock manager of the node does the work of the locks of a run with
  # `navigator.locks`, and the store of the caches does the work of `caches`
  # (`servers`): each one is a process of the run for the check.
  defp snapshot(group, invoking) do
    servers = get(:servers)
    js_promise? = get(:js_promises) != %{}

    Enum.reduce_while(processes(), %{}, fn pid, snapshot ->
      case Process.info(pid, @at_rest) do
        [group_leader: ^group, status: :waiting, message_queue_len: 0, reductions: reductions] ->
          {:cont, Map.put(snapshot, pid, reductions)}

        [group_leader: _leader, status: :waiting, message_queue_len: 0, reductions: reductions]
        when is_map_key(servers, pid) ->
          {:cont, Map.put(snapshot, pid, reductions)}

        _busy when is_map_key(servers, pid) ->
          {:halt, nil}

        [
          group_leader: ^group,
          status: :waiting,
          message_queue_len: _count,
          reductions: reductions
        ]
        when is_map_key(invoking, pid) ->
          {:cont, Map.put(snapshot, pid, reductions)}

        [
          group_leader: ^group,
          status: :waiting,
          message_queue_len: _count,
          reductions: reductions
        ]
        when js_promise? ->
          {:cont, Map.put(snapshot, pid, {:held, reductions})}

        [{:group_leader, ^group} | _busy] ->
          {:halt, nil}

        _other ->
          {:cont, snapshot}
      end
    end)
  end

  @lister Module.concat(__MODULE__, Lister)

  @doc false
  # The processes of the node, as `Process.list/0` gives them. That
  # function reads the full table of processes (about 0.7 ms), and two
  # calls at the same time wait for each other: with eight runs at the same
  # time, each call takes some tens of milliseconds. Thus one process of
  # the node (the lister) makes the lists for all the runs. It makes one
  # list for all the requests that it has, and it starts the list after it
  # received them: the list of a run is not older than its request, as a
  # call of `Process.list/0` at the time of the request. Public for its
  # test.
  def processes do
    lister = Process.whereis(@lister) || start_lister()
    ref = Process.monitor(lister)
    send(lister, {:list, self(), ref})

    receive do
      {^ref, pids} ->
        Process.demonitor(ref, [:flush])
        pids

      {:DOWN, ^ref, :process, _pid, _reason} ->
        Process.list()
    end
  end

  # The lister is not a process of a run: its group leader is the group
  # leader of the node. Two runs can start it at the same time: the second
  # one stops its own lister, and uses the first one.
  defp start_lister do
    pid = spawn(&list_loop/0)
    Process.group_leader(pid, Process.whereis(:user))

    try do
      Process.register(pid, @lister)
      pid
    rescue
      ArgumentError ->
        Process.exit(pid, :kill)
        Process.whereis(@lister) || start_lister()
    end
  end

  defp list_loop do
    receive do
      {:list, _pid, _ref} = request ->
        requests = more_requests([request])
        pids = Process.list()
        for {:list, pid, ref} <- requests, do: send(pid, {ref, pids})
        list_loop()
    end
  end

  defp more_requests(requests) do
    receive do
      {:list, _pid, _ref} = request -> more_requests([request | requests])
    after
      0 -> requests
    end
  end

  @servers %{
    "LockManager" => Web.Internal.LockManager,
    "CacheStorage" => Web.Internal.CacheStore
  }

  defp servers(exposed) do
    for {interface, name} <- @servers, interface in exposed, into: %{} do
      {Process.whereis(name), name}
    end
  end

  defp stop_group(group) do
    for pid <- members(group), do: Process.exit(pid, :kill)
    send(group, :stop)
  end

  # ---------------------------------------------------------------------------
  # The answers
  #
  # JavaScript does the steps of a Standard at once: for example, `read()`
  # calls the function `pull` of the source before it returns. The library
  # does them in other processes. Thus the answer to a request waits until
  # the work that the request started is complete: each process of the run
  # waits with an empty queue, and JavaScript returned from each function
  # that the library called. The functions in which JavaScript makes the
  # request (`within`) are not complete before the answer. A function that
  # JavaScript runs in a microtask (the line `deferred`) does not hold an
  # answer: see `deferred` in the layer.
  #
  # The requests of JavaScript are a stack: the answers go from the newest.
  # ---------------------------------------------------------------------------

  defp wait(id, within, reply, extra \\ %{}) do
    entry = Map.merge(%{id: id, within: within, reply: reply, lines: false}, extra)
    put(:pending, [entry | get(:pending)])
  end

  # The processes are at rest when two looks at them, with no message to
  # the bridge between them, see the same processes, each one waiting with
  # an empty queue, and with the same number of reductions: no process ran
  # between the two looks. One look is not sufficient: it sees the
  # processes one after the other, and a message can be on its way from a
  # process that it saw to a process that it saw before.
  defp release do
    pending = get(:pending)

    check? =
      Enum.any?(pending, &(&1.reply != nil and not Map.get(&1, :value?, false))) or
        get(:settles) != %{} or get(:tasks) != []

    at_rest? =
      if check? do
        snapshot = snapshot(get(:group), invoking())
        previous = get(:snapshot)
        put(:snapshot, snapshot)
        snapshot == previous and held_by_javascript?(snapshot)
      else
        false
      end

    if at_rest?, do: send_settles()

    pending = if at_rest?, do: send_task(pending), else: pending

    # A call that JavaScript runs in a microtask does not hold an answer.
    invokes = Enum.reject(Map.keys(get(:invokes)), &MapSet.member?(get(:deferred), &1))

    kept =
      for entry <- pending, entry = advance(entry, at_rest?, invokes), entry != :sent, do: entry

    put(:pending, kept)
  end

  # The answers to the timers of the runner tell that a task came: its
  # event comes before the timers.
  defp send_task(pending) do
    if next_task(), do: Enum.map(pending, &%{&1 | lines: true}), else: pending
  end

  # A held process is at rest when it waits for a pending promise of
  # JavaScript: that promise settles only after the answer. For example,
  # the process of a tee waits for the cancel of its source, and the source
  # waits for the promise of its function `cancel`. A process waits for the
  # promise when it monitors the process of the promise, or a process of the
  # run that waits for it: a process of the library monitors the process
  # that it waits for. A held process that waits for an other process is
  # not at rest: that process has work.
  #
  # `process_info/2` of `:monitors` is a signal that the process handles,
  # thus it changes the reductions of the process: the check comes after
  # the two looks.
  defp held_by_javascript?(nil), do: false

  defp held_by_javascript?(snapshot) do
    promises = MapSet.new(Map.values(get(:js_promises)), fn {_resolve, _reject, pid} -> pid end)

    Enum.all?(snapshot, fn
      {pid, {:held, _reductions}} -> waits_for?([pid], promises, snapshot, MapSet.new([pid]))
      _at_rest -> true
    end)
  end

  defp waits_for?([], _promises, _snapshot, _seen), do: false

  defp waits_for?([pid | rest], promises, snapshot, seen) do
    monitored =
      case Process.info(pid, :monitors) do
        {:monitors, monitors} -> for {:process, other} when is_pid(other) <- monitors, do: other
        nil -> []
      end

    if Enum.any?(monitored, &MapSet.member?(promises, &1)) do
      true
    else
      next = Enum.filter(monitored, &(is_map_key(snapshot, &1) and not MapSet.member?(seen, &1)))
      waits_for?(rest ++ next, promises, snapshot, MapSet.union(seen, MapSet.new(next)))
    end
  end

  # The processes that wait for the return of a JavaScript function. A
  # listener process whose call the bridge holds for a task waits too. A
  # task of the event loop has no process that waits.
  defp invoking do
    Map.new(Map.values(get(:invokes)) ++ Enum.reject(get(:tasks), &loop_task?/1), fn
      {pid, _ref} -> {pid, true}
      %{pid: pid} -> {pid, true}
    end)
  end

  defp advance(%{reply: nil} = entry, _at_rest?, _invokes), do: entry

  # A call of a struct that is a value starts no work in other processes.
  defp advance(%{value?: true} = entry, _at_rest?, _invokes), do: deliver(entry)

  defp advance(entry, at_rest?, invokes) do
    if at_rest? and invokes -- entry.within == [], do: deliver(entry), else: entry
  end

  # The answer to a timer is `false` when the bridge sent lines in that
  # time, or holds the call of a listener for a task: the runner then lets
  # their reactions run first, and asks again.
  defp deliver(%{reply: :quiesce} = entry) do
    reply(entry.id, {:ok, not entry.lines and get(:tasks) == []})
    :sent
  end

  # An `EventSource` that is not closed waits for the server, or for the
  # time of its reconnection: the tests that wait for its events do not
  # time out. In a browser, a test that waits longer than the time limit of
  # its file times out: thus this work ends at `@event_source_limit`.
  defp deliver(%{reply: :idle} = entry) do
    server = get(:server)

    idle? =
      not entry.lines and (server == nil or Server.idle?(server)) and
        not open_event_source?()

    reply(entry.id, {:ok, idle?})
    :sent
  end

  defp deliver(%{reply: {:answer, answer}} = entry) do
    reply(entry.id, answer)
    :sent
  end

  defp deliver(%{reply: {:outcome, outcome, kind, message, module}} = entry) do
    answer = outcome(outcome, kind, message, module)
    buffers = detached_buffers(Map.get(entry, :buffer_keys, []))
    reply(entry.id, answer, Map.merge(buffers, Map.get(entry, :answer_extra, %{})))
    :sent
  end

  defp open_event_source? do
    now() - get(:started) < @event_source_limit and
      Enum.any?(Map.values(get(:handles)), fn
        %Web.EventSource{} = source ->
          Web.EventSource.ready_state(source) != Web.EventSource.closed()

        _other ->
          false
      end)
  end

  defp note_line do
    put(:pending, Enum.map(get(:pending), &%{&1 | lines: true}))
  end

  # ---------------------------------------------------------------------------
  # A call of the library
  # ---------------------------------------------------------------------------

  defp start_call(id, %{"i" => interface, "k" => kind} = message) do
    module =
      Map.get(@interfaces, interface) || Map.get(@globals, interface) ||
        Map.fetch!(@iterators, interface)

    sync_buffers(message["bs"])
    args = message |> Map.get("a", []) |> Enum.map(&decode/1) |> refresh_buffers()
    self = with %{"$h" => handle} <- message["self"], do: refresh_buffers(fetch_handle(handle))
    buffer_keys = take_call_buffers()
    count = Map.get(message, "n", length(args))
    member = message["m"]

    # The constructors of `EventSource`, `WebSocket`, and `WebSocketStream`
    # connect to the server. The server holds the request until the task of
    # JavaScript ends (`held` in the answer): the listeners that the task
    # adds get the events.
    held? = interface in @held_constructors and kind == "constructor" and get(:server) != nil
    if held?, do: Server.hold(get(:server))

    executor = target_process(self, Map.get(message, "w", [])) || free_executor()
    ref = make_ref()
    # The place of a call of `reportError()`: see "The global object".
    location = get(:location)
    put(:location, nil)

    send(
      executor,
      {:run, ref,
       fn ->
         located_call(location, fn ->
           invoke(interface, kind, module, member, self, args, count)
         end)
       end}
    )

    put(:calls, Map.put(get(:calls), ref, {kind, message, module}))

    wait(id, Map.get(message, "w", []), nil, %{
      ref: ref,
      value?: module in @values,
      buffer_keys: buffer_keys,
      answer_extra: if(held?, do: %{"held" => true}, else: %{})
    })
  rescue
    error -> reply(id, {:error, encode_error(error)})
  end

  defp located_call(nil, fun), do: fun.()

  defp located_call(location, fun) do
    Process.put(@location, location)

    try do
      fun.()
    after
      Process.delete(@location)
    end
  end

  # A socket runs the listeners of its events in its own process, and that
  # process keeps the listeners: a call of a different process waits until
  # the listener returns. Thus a call of JavaScript on a socket during a
  # listener of that socket, such as `ws.onclose = null` in `ws.onopen`,
  # runs in the process of the socket, which waits for the listener (see
  # `await_js/2`), as a listener of Elixir does.
  defp target_process(%Web.WebSocket{address: pid}, within) do
    running = for id <- within, {invoker, _ref} <- [Map.get(get(:invokes), id)], do: invoker
    if pid in running, do: pid
  end

  defp target_process(_self, _within), do: nil

  defp free_executor do
    executor =
      case Enum.find(get(:executors), fn {_pid, state} -> state == :free end) do
        {pid, :free} ->
          pid

        nil ->
          start_executor()
      end

    put(:executors, Map.put(get(:executors), executor, :busy))
    executor
  end

  defp start_executor do
    bridge = self()
    page = get(:page)
    timeline = get(:timeline)
    window = get(:window)
    timers = get(:timers)
    fire = global_fire(get(:global))

    spawn_in_group(fn ->
      # The adapters run in the executor: see `absolute/1`,
      # `post_to_window/3`, and `adapt_timer/2`.
      Process.put(@page, page)
      Process.put(@window, window)
      Process.put(@timers, timers)
      if timeline, do: PerformanceTimeline.enter(timeline)
      # The bridge is the event loop of the global object of the run: see
      # "The event loop of the run" and "The global object".
      :ok = EventLoop.enter(bridge, fire)
      executor_loop(bridge)
    end)
  end

  defp executor_loop(bridge) do
    receive do
      {:run, ref, fun} ->
        run_call(bridge, ref, fun)
        executor_loop(bridge)
    end
  end

  defp run_call(bridge, ref, fun) do
    outcome =
      try do
        fun.()
      rescue
        error ->
          if System.get_env("WEB_BRIDGE_DEBUG"),
            do: IO.puts(Exception.format(:error, error, __STACKTRACE__))

          {:raised, error}
      catch
        :throw, value -> {:thrown, value}
        kind, reason -> {:raised, %RuntimeError{message: "#{kind}: #{inspect(reason)}"}}
      end

    send(bridge, {:done, self(), ref, outcome})
  end

  defp call_done(executor, ref, outcome) do
    # A socket that runs a call is not an executor: `Map.replace/3` changes
    # only the state of an executor.
    put(:executors, Map.replace(get(:executors), executor, :free))

    {{kind, message, module}, calls} = Map.pop(get(:calls), ref)
    put(:calls, calls)

    put(
      :pending,
      Enum.map(get(:pending), fn
        %{ref: ^ref} = entry -> %{entry | reply: {:outcome, outcome, kind, message, module}}
        entry -> entry
      end)
    )

    release()
  end

  defp outcome({:ok, %Web.Uint8Array{} = view}, _kind, %{"i" => i, "m" => m}, _module)
       when is_map_key(@filled_buffers, {i, m}) do
    index = Map.fetch!(@filled_buffers, {i, m})

    # A detached buffer has no bytes to write.
    if Web.ArrayBuffer.detached?(view.buffer) do
      {:ok, %{"$arg" => index}}
    else
      bytes = Base.encode64(Web.Uint8Array.to_binary(view))
      {:ok, %{"$arg" => index}, [%{"i" => index, "b" => bytes}]}
    end
  end

  defp outcome({:ok, value}, kind, message, module) do
    case {Map.get(@out_buffers, {message["i"], message["m"]}), value} do
      {index, {value, %Web.Uint8Array{} = buffer}} when is_integer(index) ->
        # A detached buffer has no bytes to write.
        if Web.ArrayBuffer.detached?(buffer.buffer) do
          {:ok, encode(value)}
        else
          bytes = Base.encode64(Web.Uint8Array.to_binary(buffer))
          {:ok, encode(value), [%{"i" => index, "b" => bytes}]}
        end

      _other ->
        {:ok, result(kind, message, module, value)}
    end
  end

  defp outcome({:missing, name}, _kind, _message, _module),
    do: {:error, type_error("The library has no #{name}.")}

  # A raised error is the same JavaScript object as the same error in a
  # promise, for example the stored error of a stream: see `encode/1`.
  defp outcome({:raised, error}, _kind, _message, _module), do: {:error, encode(error)}
  defp outcome({:thrown, value}, _kind, _message, _module), do: {:error, encode(value)}

  defp invoke(interface, kind, module, member, self, args, count) do
    case adapt(interface, kind, member, self, args) do
      :default -> invoke(kind, module, member, self, args, count)
      result -> result
    end
  end

  defp invoke("constructor", module, _member, _self, args, count),
    do: apply_first(module, candidates("new", [], args, count))

  defp invoke("operation", module, member, self, args, count) do
    name = snake(member)
    apply_first(module, candidates(name, [self], args, count) ++ [{name <> "?", [self | args]}])
  end

  defp invoke("static", module, member, _self, args, count),
    do: apply_first(module, candidates(snake(member), [], args, count))

  # A static attribute is a function of the module with no argument.
  defp invoke("getter", module, member, nil, [], _count),
    do: apply_first(module, [{snake(member), []}])

  defp invoke("getter", module, member, self, [], _count) do
    name = snake(member)

    case apply_first(module, [{name, [self]}, {name <> "?", [self]}]) do
      {:missing, _} = missing -> field(self, [name, name <> "?"], missing)
      found -> found
    end
  end

  defp invoke("setter", module, member, self, [value], _count) do
    name = snake(member)
    apply_first(module, [{name, [self, value]}, {"set_" <> name, [self, value]}])
  end

  # The pairs of an iterable: `entries/1`, or the `Enumerable` protocol.
  defp invoke("iterate", module, _member, self, [], _count) do
    case apply_first(module, [{"entries", [self]}]) do
      {:missing, _} = missing -> if Enumerable.impl_for(self), do: {:ok, self}, else: missing
      found -> found
    end
  end

  defp invoke("stringify", module, _member, self, [], _count) do
    case apply_first(module, [{"to_string", [self]}, {"href", [self]}]) do
      {:missing, _} = missing ->
        if String.Chars.impl_for(self), do: {:ok, to_string(self)}, else: missing

      found ->
        found
    end
  end

  # The arguments as the test gives them, then with `nil` for each optional
  # argument that it does not give.
  defp candidates(name, first, args, count) do
    for size <- length(args)..max(count, length(args))//1 do
      {name, first ++ args ++ List.duplicate(nil, size - length(args))}
    end
  end

  # The first function that the module exports, with the arity of its
  # arguments.
  defp apply_first(module, candidates) do
    Code.ensure_loaded(module)

    Enum.find_value(candidates, fn {name, args} ->
      atom = String.to_atom(name)
      if function_exported?(module, atom, length(args)), do: {:ok, apply(module, atom, args)}
    end) || {:missing, describe(module, Enum.take(candidates, 1))}
  end

  defp field(%{} = struct, names, missing) do
    Enum.find_value(names, missing, fn name ->
      key = String.to_atom(name)
      if Map.has_key?(struct, key), do: {:ok, Map.fetch!(struct, key)}
    end)
  end

  defp describe(module, candidates) do
    Enum.map_join(candidates, " or ", fn {name, args} ->
      "#{inspect(module)}.#{name}/#{length(args)}"
    end)
  end

  # ---------------------------------------------------------------------------
  # The members with a different form in the library
  # ---------------------------------------------------------------------------

  # The constructors of the streams take the dictionaries of WebIDL. The
  # library takes a map of functions and a keyword list of options. A
  # strategy gives its high water mark and its size function.
  defp adapt("ReadableStream", "constructor", _member, _self, [source | strategy]) do
    {:ok, Web.ReadableStream.new(source, strategy_options(strategy))}
  end

  defp adapt("WritableStream", "constructor", _member, _self, [sink | strategy]) do
    # The function `close` of WebIDL has no argument. The library gives it
    # the controller.
    sink =
      case sink do
        %{close: close} when is_function(close, 0) -> %{sink | close: fn _ctrl -> close.() end}
        _other -> sink
      end

    {:ok, Web.WritableStream.new(sink, strategy_options(strategy))}
  end

  defp adapt("TransformStream", "constructor", _member, _self, [transformer | strategies]) do
    {writable, readable} =
      case strategies do
        [writable, readable] -> {writable, readable}
        [writable] -> {writable, nil}
        [] -> {nil, nil}
      end

    {:ok,
     Web.TransformStream.new(
       transformer,
       strategy_options([writable]),
       strategy_options([readable])
     )}
  end

  # The attribute `size` of a strategy is a field of the struct: each
  # strategy has the same function. The layer calls it with the arguments
  # of the JavaScript call, and an argument that the call does not give is
  # `undefined`.
  defp adapt(interface, "static", "size", _self, args)
       when interface in ["ByteLengthQueuingStrategy", "CountQueuingStrategy"] do
    %{size: size} = struct(Map.fetch!(@interfaces, interface))
    {:ok, size.(List.first(args))}
  end

  # The dictionaries of options are keyword lists in the library.
  defp adapt("ReadableStream", "operation", "getReader", self, [options]),
    do: {:ok, Web.ReadableStream.get_reader(self, Map.to_list(options))}

  defp adapt("ReadableStream", "operation", "pipeTo", self, [destination, options]),
    do: {:ok, Web.ReadableStream.pipe_to(self, destination, Map.to_list(options))}

  defp adapt("ReadableStream", "operation", "pipeThrough", self, [pair, options]),
    do: {:ok, Web.ReadableStream.pipe_through(self, pair, Map.to_list(options))}

  defp adapt("ReadableStreamBYOBReader", "operation", "read", self, [view, %{min: min}]),
    do: {:ok, Web.ReadableStreamBYOBReader.read(self, view, min: min)}

  defp adapt("ReadableStream", "operation", "values", self, [options]),
    do: {:ok, Web.ReadableStream.values(self, Map.to_list(options))}

  # The init dictionaries of the fetch interfaces are keyword lists in the
  # library.
  defp adapt("Request", "constructor", _member, _self, [input | init]),
    do: {:ok, Web.Request.new(absolute(input), options(init))}

  defp adapt("Response", "constructor", _member, _self, [body | init]),
    do: {:ok, Web.Response.new(body, options(init))}

  defp adapt("Response", "constructor", _member, _self, []), do: {:ok, Web.Response.new(nil, [])}

  defp adapt("Response", "static", "redirect", _self, [url | status]),
    do: {:ok, apply(Web.Response, :redirect, [absolute(url) | status])}

  defp adapt("Response", "static", "json", _self, [data | init]),
    do: {:ok, Web.Response.json(data, options(init))}

  # `clone/1` gives the two structs: the original struct changes, as its
  # body is now a branch of a tee.
  defp adapt("Request", "operation", "clone", self, []),
    do: {:ok, {:clone, Web.Request.clone(self)}}

  defp adapt("Response", "operation", "clone", self, []),
    do: {:ok, {:clone, Web.Response.clone(self)}}

  defp adapt("WindowOrWorkerGlobalScope", "static", "fetch", _self, [input | init]),
    do: {:ok, Web.fetch(absolute(input), options(init))}

  # The JSON `null` is `nil` in the library, and the bridge gives `nil` to
  # JavaScript as `undefined`. A JSON value has no `undefined`: thus each
  # `nil` of the value goes to JavaScript as `null`.
  defp adapt("Request", "operation", "json", self, []),
    do: {:ok, Web.Promise.then(Web.Request.json(self), &json_null/1)}

  defp adapt("Response", "operation", "json", self, []),
    do: {:ok, Web.Promise.then(Web.Response.json(self), &json_null/1)}

  # The dictionaries `BlobPropertyBag` and `FilePropertyBag` are keyword
  # lists in the library.
  defp adapt("Blob", "constructor", _member, _self, [parts | rest]),
    do: {:ok, Web.Blob.new(parts || [], options(rest))}

  defp adapt("Blob", "constructor", _member, _self, []), do: {:ok, Web.Blob.new([])}

  defp adapt("File", "constructor", _member, _self, [bits, name | rest]),
    do: {:ok, Web.File.new(bits, name, options(rest))}

  defp adapt("Event", "constructor", _member, _self, [type | init]),
    do: {:ok, Web.Event.new(type, options(init))}

  defp adapt("CustomEvent", "constructor", _member, _self, [type | init]),
    do: {:ok, Web.CustomEvent.new(type, options(init))}

  defp adapt("CloseEvent", "constructor", _member, _self, [type | init]),
    do: {:ok, Web.CloseEvent.new(type, options(init))}

  defp adapt("MessageEvent", "constructor", _member, _self, [type | init]),
    do: {:ok, Web.MessageEvent.new(type, options(init))}

  defp adapt("ErrorEvent", "constructor", _member, _self, [type | init]),
    do: {:ok, Web.ErrorEvent.new(type, options(init))}

  defp adapt("PromiseRejectionEvent", "constructor", _member, _self, [type | init]),
    do: {:ok, Web.PromiseRejectionEvent.new(type, options(init))}

  defp adapt("WindowOrWorkerGlobalScope", "static", "setTimeout", _self, args),
    do: adapt_timer(&Web.set_timeout/3, args)

  defp adapt("WindowOrWorkerGlobalScope", "static", "setInterval", _self, args),
    do: adapt_timer(&Web.set_interval/3, args)

  defp adapt("WindowOrWorkerGlobalScope", "static", "clear" <> _kind, _self, args),
    do: clear_timer(&Web.clear_timeout/1, args)

  # A boolean in place of the options is the option `capture`. A callback
  # that is `null` is `nil` in the library.
  defp adapt("EventTarget", "operation", "addEventListener", self, [type, callback | rest]) do
    {:ok,
     Web.EventTarget.add_event_listener(self, type, nullable(callback), listener_options(rest))}
  end

  defp adapt("EventTarget", "operation", "removeEventListener", self, [type, callback | rest]) do
    {:ok,
     Web.EventTarget.remove_event_listener(self, type, nullable(callback), listener_options(rest))}
  end

  # `dispatch_event/2` gives the target and the boolean of the Standard.
  defp adapt("EventTarget", "operation", "dispatchEvent", self, [event]),
    do: {:ok, elem(Web.EventTarget.dispatch_event(self, event), 1)}

  # A relative URL is relative to the page, and the dictionary
  # `EventSourceInit` is a map of options. The process of the event source
  # is a process of the run: the rest check sees its work, and the bridge
  # stops it at the end of the run. The library starts the process under
  # its supervisor, thus the bridge changes its group leader (a field of the
  # handle gives the process).
  defp adapt("EventSource", "constructor", _member, _self, [url | init]) do
    source = Web.EventSource.new(absolute(url), List.first(init) || [])
    join_run(source.address)
    {:ok, source}
  end

  # The same for the process of a socket. The subprotocols are a string or
  # a sequence. A `WebSocketStream` whose signal aborted before the
  # constructor has no process.
  defp adapt("WebSocket", "constructor", _member, _self, [url | protocols]) do
    socket = Web.WebSocket.new(absolute(url), List.first(protocols) || [])
    join_run(socket.address)
    {:ok, socket}
  end

  defp adapt("WebSocketStream", "constructor", _member, _self, [url | options]) do
    stream = Web.WebSocketStream.new(absolute(url), List.first(options) || [])
    if stream.address, do: join_run(stream.address)
    {:ok, stream}
  end

  # The two ports of a channel, and a broadcast channel: their servers, and
  # the listener process and the store of each one, are processes of the
  # run, as the process of an event source is. The library starts them
  # under its supervisor. A transfer starts a new listener process from the
  # server, thus in the run too.
  defp adapt("MessageChannel", "constructor", _member, _self, []) do
    channel = Web.MessageChannel.new()
    adopt_target(channel.port1.address)
    adopt_target(channel.port2.address)
    {:ok, channel}
  end

  defp adapt("BroadcastChannel", "constructor", _member, _self, [name]) do
    channel = Web.BroadcastChannel.new(name)
    adopt_target(channel.address)
    {:ok, channel}
  end

  # The transfer list is a sequence, or the dictionary
  # `StructuredSerializeOptions`.
  defp adapt("MessagePort", "operation", "postMessage", self, [message | options]),
    do: {:ok, Web.MessagePort.post_message(self, message, transfer_list(options))}

  defp adapt("WindowOrWorkerGlobalScope", "static", "structuredClone", _self, [value | options]),
    do: {:ok, Web.structured_clone(value, transfer: transfer_list(options))}

  # The two forms of `postMessage()` of the window: with the target origin
  # and the transfer list, or with `WindowPostMessageOptions`.
  defp adapt("Window", "operation", "postMessage", _self, [message, %{} = options]),
    do: post_to_window(message, options.target_origin, options.transfer)

  defp adapt("Window", "operation", "postMessage", _self, [message, target_origin, transfer]),
    do: post_to_window(message, target_origin, transfer)

  # The event handlers `onmessage` and `onmessageerror` of the window.
  defp adapt("Window", "getter", "on" <> type, %Web.EventTarget{pid: store}, []),
    do: {:ok, Store.request(store, {:get_handler, type}, nil)}

  defp adapt("Window", "setter", "on" <> type, %Web.EventTarget{pid: store}, [callback]),
    do: {:ok, Store.request(store, {:set_handler, type, callback}, :ok)}

  # `performance` of the global object, and its members: the functions of
  # `Web.Performance` act on the timeline of the global object of the
  # executor. The dictionaries of options are keyword lists in the library.
  defp adapt("WindowOrWorkerGlobalScope", "getter", "performance", _self, []),
    do: {:ok, %PerformanceObject{}}

  defp adapt("Performance", "operation", "mark", _self, [name, options]),
    do: {:ok, Web.Performance.mark(name, Map.to_list(options))}

  defp adapt("Performance", "operation", "measure", _self, [name, %{} = options | end_mark]),
    do: {:ok, apply(Web.Performance, :measure, [name, Map.to_list(options) | end_mark])}

  defp adapt("Performance", kind, member, _self, args) when kind in ["operation", "getter"],
    do: {:ok, apply(Web.Performance, String.to_atom(snake(member)), args)}

  defp adapt("PerformanceEntry", "operation", "toJSON", %module{} = entry, []),
    do: {:ok, module.to_json(entry)}

  defp adapt("PerformanceMark", "constructor", _member, _self, [name | options]),
    do: {:ok, PerformanceMark.new(name, options(options))}

  # The third argument of the callback is the dictionary
  # `PerformanceObserverCallbackOptions`: its members have the names of
  # WebIDL in JavaScript.
  defp adapt("PerformanceObserver", "constructor", _member, _self, [callback])
       when is_function(callback, 3) do
    callback = fn entries, observer, options ->
      callback.(entries, observer, Map.new(options, fn {key, value} -> {camel(key), value} end))
    end

    {:ok, Web.PerformanceObserver.new(callback)}
  end

  defp adapt("PerformanceObserver", "operation", "observe", self, [options]),
    do: {:ok, Web.PerformanceObserver.observe(self, Map.to_list(options))}

  # `crypto` of the global object, and the members of `Crypto` and of
  # `SubtleCrypto`: the functions of `Web.Crypto` and `Web.SubtleCrypto`
  # have no instance argument. The library raises `Web.TypeError` for an
  # argument of a wrong type: the layer converts the arguments first.
  defp adapt("WindowOrWorkerGlobalScope", "getter", "crypto", _self, []),
    do: {:ok, %Web.Crypto{}}

  defp adapt(interface, kind, member, _self, args)
       when interface in ["Crypto", "SubtleCrypto"] and kind in ["operation", "getter"],
       do: apply_first(Map.fetch!(@interfaces, interface), [{snake(member), args}])

  # The attributes `algorithm` and `usages` of a key are objects. The
  # Standard caches each object: the same key gives the same object (see
  # `result/4` for a `JSData`). The members of the algorithm are in
  # camelCase, and a number is a JavaScript number.
  defp adapt("CryptoKey", "getter", member, %Web.CryptoKey{} = key, [])
       when member in ["algorithm", "usages"] do
    {value, _count} = js_object(Map.fetch!(key, String.to_existing_atom(member)), 0)
    {:ok, %JSData{value: value}}
  end

  # `navigator` of the global object is the module `Web.Navigator`, as
  # `performance` is `Web.Performance`. The dictionary `LockOptions` is a
  # keyword list in the library. The callback gets `null` for no lock.
  defp adapt("WindowOrWorkerGlobalScope", "getter", "navigator", _self, []),
    do: {:ok, %Web.Navigator{}}

  defp adapt("Navigator", "getter", member, _self, []),
    do: {:ok, apply(Web.Navigator, String.to_atom(snake(member)), [])}

  defp adapt("LockManager", "operation", "request", _self, [name, callback]),
    do: {:ok, Web.LockManager.request(name, fn lock -> callback.(lock || :null) end)}

  defp adapt("LockManager", "operation", "request", _self, [name, options, callback]) do
    callback = fn lock -> callback.(lock || :null) end
    {:ok, Web.LockManager.request(name, Map.to_list(options), callback)}
  end

  defp adapt("LockManager", "operation", "query", _self, []), do: {:ok, Web.LockManager.query()}

  # `caches` of the global object is the module `Web.CacheStorage`. A URL is
  # relative to the page, and `undefined` for an optional request is `nil`.
  defp adapt("WindowOrWorkerGlobalScope", "getter", "caches", _self, []),
    do: {:ok, %CacheStorageObject{}}

  defp adapt("CacheStorage", "operation", "match", _self, [request | options]),
    do: {:ok, apply(Web.CacheStorage, :match, [absolute(request) | options])}

  defp adapt("CacheStorage", "operation", member, _self, args),
    do: {:ok, apply(Web.CacheStorage, String.to_atom(member), args)}

  defp adapt("Cache", "operation", "addAll", self, [requests]),
    do: {:ok, Web.Cache.add_all(self, Enum.map(requests, &absolute/1))}

  defp adapt("Cache", "operation", member, self, [request | args]),
    do: {:ok, apply(Web.Cache, String.to_atom(snake(member)), [self, absolute(request) | args])}

  defp adapt(_interface, _kind, _member, _self, _args), do: :default

  # A value of the library as the parts of a JavaScript value. Each object
  # has the next number (`count`): the same value gives the same parts.
  defp js_object(%{} = map, count) when not is_struct(map) do
    {pairs, next} =
      map
      |> Enum.reject(fn {_key, value} -> value == nil end)
      |> Enum.map_reduce(count + 1, fn {key, value}, next ->
        {value, next} = js_object(value, next)
        {{camel(key), value}, next}
      end)

    {%JSValue{type: :object, id: count, value: pairs}, next}
  end

  defp js_object(list, count) when is_list(list) do
    {pairs, next} =
      list
      |> Enum.with_index()
      |> Enum.map_reduce(count + 1, fn {value, index}, next ->
        {value, next} = js_object(value, next)
        {{Integer.to_string(index), value}, next}
      end)

    {%JSValue{type: :array, id: count, value: {length(list), pairs}}, next}
  end

  defp js_object(integer, count) when is_integer(integer), do: {integer * 1.0, count}
  defp js_object(value, count), do: {value, count}

  @doc false
  # Makes the process of a constructor a process of the run: it gets the
  # group leader of the calling process. A process that stopped before the
  # constructor returned (for example the socket of a URL with a bad port)
  # has no group leader to change. Public for its test.
  def join_run(pid) do
    Process.group_leader(pid, Process.group_leader())
  rescue
    ArgumentError -> true
  end

  # A relative URL of a test is relative to the page. The library has no
  # page: it takes an absolute URL. A URL that is not valid goes to the
  # library with no change, and the library refuses it.
  defp absolute(input) when is_binary(input), do: absolute_to(Process.get(@page), input)
  defp absolute(input), do: input

  defp absolute_to(page, input) do
    case Web.URL.parse(input, page) do
      %Web.URL{} = url -> Web.URL.href(url)
      nil -> input
    end
  end

  defp options([%{} = init | _rest]), do: Map.to_list(init)
  defp options(_init), do: []

  # The window post message steps of the HTML Standard, up to the task. The
  # serialization is the serialization of `Web.MessagePort.post_message/3`:
  # the window process keeps each port of the message. The origin of the
  # page does not change, thus the steps check the target origin before the
  # message goes to the window: a message for a different origin is lost.
  defp post_to_window(message, target_origin, transfer) do
    origin = Web.URL.origin(Web.URL.parse(Process.get(@page)))
    target_origin = target_origin(target_origin, origin)
    window = Process.get(@window)
    record = StructuredData.serialize(message, transfer: transfer, port_holder: window)
    seq = if is_struct(message, JSData), do: message.seq, else: :none
    if target_origin in ["*", origin], do: send(window, {:message, record, seq})
    {:ok, :ok}
  end

  defp target_origin("/", origin), do: origin
  defp target_origin("*", _origin), do: "*"

  defp target_origin(text, _origin) do
    case Web.URL.parse(text) do
      %Web.URL{} = url ->
        Web.URL.origin(url)

      nil ->
        raise Web.DOMException, name: "SyntaxError", message: "The target origin is not a URL."
    end
  end

  defp transfer_list([list | _rest]) when is_list(list), do: list
  defp transfer_list([%{transfer: list} | _rest]), do: list
  defp transfer_list(_options), do: []

  defp adopt_target(server) do
    %{target: %{listener: listener, store: store}} = :sys.get_state(server)
    for pid <- [server, listener, store], do: Process.group_leader(pid, Process.group_leader())
  end

  defp nullable(:null), do: nil
  defp nullable(value), do: value

  defp json_null(nil), do: :null
  defp json_null(values) when is_list(values), do: Enum.map(values, &json_null/1)

  defp json_null(%{} = object) when not is_struct(object),
    do: Map.new(object, fn {key, value} -> {key, json_null(value)} end)

  defp json_null(value), do: value

  defp listener_options([capture | _rest]) when is_boolean(capture), do: %{capture: capture}
  defp listener_options([%{} = options | _rest]), do: options
  defp listener_options(_options), do: %{}

  defp strategy_options([%{} = strategy | _rest]),
    do: strategy |> Map.take([:high_water_mark, :size]) |> Map.to_list()

  defp strategy_options(_strategy), do: []

  # An operation or a setter that changes the object puts the new struct
  # in its handle.
  defp result("setter", message, module, value), do: update(message, module, value)

  defp result("operation", %{"mut" => true} = message, module, value),
    do: update(message, module, value)

  # A pair is a tuple or a list of two items.
  defp result("iterate", _message, _module, pairs) do
    Enum.map(pairs, fn
      {key, value} -> [encode(key), encode(value)]
      [key, value] -> [encode(key), encode(value)]
    end)
  end

  defp result("operation", %{"self" => %{"$h" => handle}}, _module, {:clone, {original, clone}}) do
    put_struct(handle, original)
    encode(clone)
  end

  # A struct that is a value, from a field of its parent, such as the
  # `headers` of a request: see `put_struct/2`.
  defp result("getter", %{"self" => %{"$h" => parent}, "m" => member}, _module, %child{} = value)
       when child in @values do
    field = String.to_atom(snake(member))
    parent_struct = fetch_handle(parent)

    if is_map(parent_struct) and Map.get(parent_struct, field) == value do
      %{
        "$h" => linked_handle(parent, field, value),
        "$c" => Map.fetch!(@classes, child),
        "$i" => 1
      }
    else
      encode(value)
    end
  end

  # The value of an attribute, such as `data` of an event, is the same
  # JavaScript object at each read: see `structuredValue` in the layer.
  defp result("getter", %{"self" => %{"$h" => handle}, "m" => member}, _module, %JSData{} = data),
    do: Map.put(encode(data), "ck", "#{handle}.#{member}.#{:erlang.phash2(data)}")

  defp result(_kind, _message, _module, value), do: encode(value)

  defp linked_handle(parent, field, value) do
    case Map.fetch(get(:children), {parent, field}) do
      {:ok, handle} ->
        put(:handles, Map.put(get(:handles), handle, value))
        handle

      :error ->
        handle = get(:next_handle)
        put(:next_handle, handle + 1)
        put(:handles, Map.put(get(:handles), handle, value))
        put(:children, Map.put(get(:children), {parent, field}, handle))
        put(:links, Map.put(get(:links), handle, {parent, field}))
        handle
    end
  end

  # In JavaScript, an attribute such as `request.headers` or
  # `url.searchParams` is the same object each time, and a change of it
  # changes its parent. The structs of the library are values: the bridge
  # puts the new struct of the child in the field of the parent, and the new
  # field of a parent in its child.
  defp put_struct(handle, value) do
    put(:handles, Map.put(get(:handles), handle, value))

    with {:ok, {parent, field}} <- Map.fetch(get(:links), handle),
         %{} = parent_struct <- fetch_handle(parent),
         true <- Map.get(parent_struct, field) != value do
      put_struct(parent, Map.put(parent_struct, field, value))
    end

    for {{^handle, field}, child} <- get(:children), is_map(value) do
      put(:handles, Map.put(get(:handles), child, Map.get(value, field)))
    end

    :ok
  end

  defp update(%{"self" => %{"$h" => handle}}, module, %module{} = value) do
    put_struct(handle, value)
    %{"$u" => 1}
  end

  defp update(_message, _module, _value), do: %{"$u" => 1}

  defp snake(name), do: Macro.underscore(name)

  # The name of WebIDL of a member of a dictionary of the library, such as
  # `droppedEntriesCount` for `:dropped_entries_count`.
  defp camel(key) do
    {first, rest} = key |> Atom.to_string() |> Macro.camelize() |> String.split_at(1)
    String.downcase(first) <> rest
  end

  # ---------------------------------------------------------------------------
  # JavaScript functions
  # ---------------------------------------------------------------------------

  # The same JavaScript function is the same Elixir function: for example,
  # `remove_event_listener/3` finds the listener.
  defp js_function(id, arity) do
    case Map.fetch(get(:function_ids), id) do
      {:ok, fun} ->
        fun

      :error ->
        fun = new_js_function(self(), id, arity)
        put(:functions, Map.put(get(:functions), fun, id))
        put(:function_ids, Map.put(get(:function_ids), id, fun))
        fun
    end
  end

  defp new_js_function(bridge, id, 0), do: fn -> call_js(bridge, id, []) end
  defp new_js_function(bridge, id, 1), do: fn a -> call_js(bridge, id, [a]) end
  defp new_js_function(bridge, id, 2), do: fn a, b -> call_js(bridge, id, [a, b]) end
  defp new_js_function(bridge, id, _more), do: fn a, b, c -> call_js(bridge, id, [a, b, c]) end

  # The function returns the value of the JavaScript function, or throws
  # its exception. A promise of JavaScript is a `Web.Promise`.
  defp call_js(bridge, id, args) do
    ref = make_ref()
    send(bridge, {:invoke, self(), ref, id, args})
    await_js(bridge, ref)
  end

  # While the process waits, it runs the calls of JavaScript on its own
  # socket: see `target_process/2`.
  defp await_js(bridge, ref) do
    receive do
      {^ref, {:ok, value}} ->
        value

      {^ref, {:throw, value}} ->
        throw(value)

      {:run, run_ref, fun} when is_function(fun, 0) ->
        run_call(bridge, run_ref, fun)
        await_js(bridge, ref)
    end
  end

  defp send_invoke(pid, ref, function, args, task? \\ false) do
    id = get(:next_invoke)
    put(:next_invoke, id + 1)
    put(:invokes, Map.put(get(:invokes), id, {pid, ref}))
    note_line()
    line = %{"t" => "invoke", "ref" => id, "f" => function, "a" => Enum.map(args, &encode/1)}

    # JavaScript runs a task after the task that runs now: an answer does
    # not wait for it, as for a deferred call.
    line =
      if task? do
        put(:deferred, MapSet.put(get(:deferred), id))
        Map.put(line, "task", 1)
      else
        line
      end

    send_line(line |> Map.merge(current_target(args)) |> Map.merge(detached_buffers([])))
  end

  # ---------------------------------------------------------------------------
  # Async iterators of JavaScript
  #
  # The layer converts a value to the WebIDL type `async_sequence<T>`, such
  # as the argument of `ReadableStream.from()`, and opens the sequence. The
  # library gets a `Web.AsyncIterator` of a process of the run, which does
  # the steps of `Web.Internal.AsyncStep`: a step calls the function `next`
  # or `return` of the layer, see `convertAsyncSequence` in the layer.
  #
  # The process calls the functions in the sequence of the steps. It does
  # not wait for the promise of a step: a new process of the run waits for
  # it, and sends the outcome. Thus a step can start while an earlier step
  # waits, as in JavaScript: for example, `reader.cancel()` in the function
  # `next` of the iterator calls `return`, and `next` waits for it.
  # ---------------------------------------------------------------------------

  defp js_iterator(next, return) do
    next = decode(next)
    return = decode(return)
    %Web.AsyncIterator{pid: spawn_in_group(fn -> js_iterator_loop(next, return) end)}
  end

  defp js_iterator_loop(next, return) do
    receive do
      {:"$web_async_iterator", step, target} ->
        promise =
          case step do
            :next -> next.()
            {:return, reason} -> return.(reason)
          end

        # A process of the run, as this process: its group leader is the
        # group leader of the run.
        spawn(fn -> AsyncStep.reply(target, Web.Promise.wait(promise)) end)
        js_iterator_loop(next, return)
    end
  end

  # ---------------------------------------------------------------------------
  # Tasks
  #
  # The listener process of a port or a channel fires an event at once, but
  # in a browser the event is a task: it runs after the task of JavaScript
  # that runs now, and after the tasks that came before it. Thus the bridge
  # holds the call of a listener for such an event, and gives the held
  # calls to JavaScript when the processes of the run are at rest, one
  # event at a time, as a task (`task` in the line): the layer runs it after
  # the task that runs now.
  #
  # The processes of the ports and the channels run at the same time: the
  # sequence of their calls changes from run to run. The bridge gives the
  # held events in the sequence of the calls that sent their messages
  # (`seq` of `JSData`), then in the sequence of their targets: the
  # sequence in which JavaScript made them. Thus the events of one
  # `postMessage()` of a `BroadcastChannel` come in the sequence of the
  # creation of the channels, as the HTML Standard specifies.
  #
  # The next listeners of the event that runs now (the same listener
  # process and the same event) do not wait: they are a part of the same
  # dispatch.
  # ---------------------------------------------------------------------------

  defp js_invoke(pid, ref, function, args) do
    case {task_event(args), get(:task)} do
      {nil, _task} -> send_invoke(pid, ref, function, args)
      {event, %{pid: ^pid, event: event}} -> send_invoke(pid, ref, function, args, true)
      {_event, _task} -> hold_task(pid, ref, function, args)
    end
  end

  # The flags of an event that a port or a channel fires: the identity of
  # the event. The window gives its events to the event loop of the run.
  # The event `error` of the global object is not a task: it fires before
  # the call returns.
  defp task_event([%Web.MessageEvent{is_trusted: true, target: %module{}, flags: flags} | _rest])
       when module in [Web.MessagePort, Web.BroadcastChannel],
       do: flags

  defp task_event(_args), do: nil

  defp hold_task(pid, ref, function, [event | _rest] = args) do
    seq =
      case event do
        %{data: %JSData{seq: seq}} -> seq
        _other -> :none
      end

    order = get(:next_task)
    put(:next_task, order + 1)
    key = {seq, new_handle(event.target), order}
    task = %{pid: pid, ref: ref, function: function, args: args, key: key}
    put(:tasks, [task | get(:tasks)])
  end

  # At rest: the event that runs now is complete when JavaScript returned
  # from each of its listeners. Then the next held event runs. Returns true
  # when the bridge sent a task.
  defp next_task do
    with %{pid: pid} <- get(:task),
         false <- Enum.any?(Map.values(get(:invokes)), &match?({^pid, _ref}, &1)) do
      put(:task, nil)
    end

    # A task of the event loop is complete when its engine ended it.
    with %{engine: _engine, done: true} <- get(:task), do: put(:task, nil)

    case {get(:task), get(:tasks)} do
      {nil, [_first | _rest] = tasks} ->
        task = Enum.min_by(tasks, & &1.key)
        put(:tasks, List.delete(tasks, task))
        send_held_task(task)
        true

      _other ->
        false
    end
  end

  defp send_held_task(%{engine: engine}) do
    put(:task, %{engine: engine, ref: nil, done: false})
    note_line()
    send_line(%{"t" => "task"})
  end

  defp send_held_task(task) do
    put(:task, %{pid: task.pid, event: task_event(task.args)})
    send_invoke(task.pid, task.ref, task.function, task.args, true)
  end

  # ---------------------------------------------------------------------------
  # The event loop of the run
  #
  # The bridge is the event loop of the global object of the run: each
  # executor acts for that global object (see `Web.Internal.EventLoop`). A
  # socket or an event source that JavaScript makes thus gives each of its
  # events to the bridge as a task (`{:web_task, engine}`), and fires the
  # event only when the bridge runs the task. In a browser, the listeners
  # that the script adds after the constructor thus get the events of a
  # connection that fails at once.
  #
  # The bridge holds the task with the held events of the ports, and gives
  # it to JavaScript at rest, in the sequence of the tasks: the line `task`.
  # The runner runs it as a task, after the task that runs now and its
  # microtasks. The task is a request `task`: the bridge then runs the task
  # of the engine (`Web.Internal.EventLoop.run/1`). The listeners run during
  # the request, and the answer comes when the engine ended the task and the
  # processes are at rest. The tasks that the engine queued during its task
  # come after the tasks that wait.
  #
  # A task of the event loop comes after the held events of the ports in the
  # same time at rest: its key has the atom `:loop` in the place of the
  # handle of the target.
  # ---------------------------------------------------------------------------

  defp hold_loop_tasks(engine, count) do
    for _task <- 1..count//1 do
      order = get(:next_task)
      put(:next_task, order + 1)
      put(:tasks, [%{engine: engine, key: {:none, :loop, order}} | get(:tasks)])
    end
  end

  # A task of the window: its key has the number of the call of
  # `postMessage()`, as the key of an event of a port. See `window_loop/4`.
  defp hold_window_task(window, seq) do
    order = get(:next_task)
    put(:next_task, order + 1)
    put(:tasks, [%{engine: window, key: {seq, :loop, order}} | get(:tasks)])
  end

  defp loop_task?(task), do: Map.has_key?(task, :engine)

  # The request `task` of the runner: the engine runs its task now.
  defp run_loop_task(id) do
    %{engine: engine} = task = get(:task)
    ref = EventLoop.run(engine)
    put(:task, %{task | ref: ref})
    wait(id, [], nil, %{loop_ref: ref})
  end

  # The engine ended its task, or stopped (the monitor of the task).
  defp loop_task_done(ref, count) do
    with %{engine: engine, ref: ^ref} = task <- get(:task) do
      Process.demonitor(ref, [:flush])
      hold_loop_tasks(engine, count)
      put(:task, %{task | done: true})

      put(
        :pending,
        Enum.map(get(:pending), fn
          %{loop_ref: ^ref} = entry -> %{entry | reply: {:answer, {:ok, true}}}
          entry -> entry
        end)
      )
    end
  end

  # The current target of an event, the `this` value of an event listener:
  # see `callback` in the layer.
  defp current_target([%{current_target: %module{} = target} | _rest])
       when is_map_key(@classes, module),
       do: %{"c" => encode(target)}

  defp current_target(_args), do: %{}

  defp js_return(%{"ref" => id} = message) do
    {{pid, ref}, invokes} = Map.pop(get(:invokes), id)
    put(:invokes, invokes)
    put(:deferred, MapSet.delete(get(:deferred), id))
    sync_buffers(message["bs"])

    answer =
      cond do
        Map.has_key?(message, "ok") -> {:ok, decode(message["ok"])}
        Map.has_key?(message, "throw") -> {:throw, decode(message["throw"])}
        true -> {:ok, js_promise(message["jp"])}
      end

    drop_buffers(take_call_buffers())
    send(pid, {ref, answer})
  end

  # The bridge owns the promise: it lives until the end of the run. Its
  # process is a process of the run: see `release/0`.
  defp js_promise(id) do
    {promise, resolve, reject} = Web.Promise.with_resolvers()
    Process.group_leader(promise.pid, get(:group))
    put(:js_promises, Map.put(get(:js_promises), id, {resolve, reject, promise.pid}))
    promise
  end

  defp js_settled(%{"p" => id} = message) do
    {{resolve, reject, _pid}, promises} = Map.pop(get(:js_promises), id)
    put(:js_promises, promises)
    sync_buffers(message["bs"])

    {settle, value} =
      if Map.has_key?(message, "ok"),
        do: {resolve, decode(message["ok"])},
        else: {reject, decode(message["error"])}

    drop_buffers(take_call_buffers())
    settle.(value)
  end

  # ---------------------------------------------------------------------------
  # Promises of the library
  # ---------------------------------------------------------------------------

  # A promise that JavaScript has already is the same JavaScript object,
  # also after it settled.
  defp encode_promise(%Web.Promise{pid: pid} = promise) when is_pid(pid) do
    case Map.fetch(get(:promises), pid) do
      {:ok, id} -> %{"$pr" => id}
      :error -> encode_new_promise(promise)
    end
  end

  defp encode_promise(promise), do: encode_new_promise(promise)

  defp encode_new_promise(%Web.Promise{pid: pid} = promise) do
    case Web.Promise.peek(promise) do
      {:fulfilled, value} -> %{"$pv" => %{"ok" => encode(value)}}
      {:rejected, reason} -> %{"$pv" => %{"error" => encode(reason)}}
      :released -> %{"$pv" => %{"error" => type_error("The promise is not available.")}}
      :pending -> %{"$pr" => watch(pid, promise)}
    end
  end

  # One JavaScript promise for each process of a promise.
  defp watch(pid, promise) do
    case Map.fetch(get(:promises), pid) do
      {:ok, id} ->
        id

      :error ->
        id = get(:next_promise)
        put(:next_promise, id + 1)
        put(:promises, Map.put(get(:promises), pid, id))
        bridge = self()
        spawn_in_group(fn -> send(bridge, {:settled, id, Web.Promise.wait(promise)}) end)
        id
    end
  end

  # The watchers of the promises run at the same time: the sequence of their
  # messages changes from run to run. Thus the bridge sends the lines
  # `settle` when the processes are at rest, in the sequence of the promises
  # in JavaScript, before the answers.
  defp send_settles do
    settles = get(:settles)
    put(:settles, %{})
    for {id, outcome} <- Enum.sort(settles), do: send_settle(id, outcome)
  end

  defp send_settle(id, outcome) do
    note_line()

    line =
      case outcome do
        {:fulfilled, value} -> %{"t" => "settle", "p" => id, "ok" => encode(value)}
        {:rejected, reason} -> %{"t" => "settle", "p" => id, "error" => encode(reason)}
      end

    send_line(Map.merge(line, detached_buffers([])))
  end

  # ---------------------------------------------------------------------------
  # Buffers
  #
  # A buffer is a value in the library, and an object in JavaScript. The
  # layer gives each buffer a key (`k`), and sends all its bytes with the
  # offset and the length of the view (`$ab`). Thus the library gets a view
  # with the bounds of the view of JavaScript. Three rules keep the two
  # sides the same:
  #
  #   * A buffer that JavaScript gives in a call has a struct for the time
  #     of the call. When the library detaches it, for example with a read
  #     into a view, the answer names its key (`det`), and the layer
  #     detaches the JavaScript buffer.
  #   * A buffer that the library gives to JavaScript, and that a struct of
  #     a handle holds (for example the view of a `ReadableStreamBYOBRequest`),
  #     is "watched". It has a key of the bridge, and JavaScript keeps one
  #     object for it. Before each call, the layer sends the bytes that
  #     JavaScript wrote into it, and tells when JavaScript detached it
  #     (`bs`). The bridge puts these bytes into each struct that a call gets
  #     (`refresh_buffers/1`), and detaches the struct for a detach. The
  #     answers name a watched buffer that the library detached.
  #   * Each other buffer of the library is a new JavaScript buffer.
  #
  # The keys of the layer are above 0, and the keys of the bridge below 0.
  # A resizable buffer has its maximum length (`m`), and a view that tracks
  # the length of its buffer has `tr` and no length.
  # ---------------------------------------------------------------------------

  defp init_buffers do
    put(:buffers, %{})
    put(:watched, %{})
    put(:held, MapSet.new())
    put(:views, %{})
    put(:next_buffer_key, -1)
    put(:call_buffers, [])
  end

  # The bytes that JavaScript wrote into the watched buffers, and the
  # watched buffers that JavaScript detached.
  defp sync_buffers(nil), do: :ok

  defp sync_buffers(changes) do
    for [key, change] <- changes, buffer = Map.get(get(:buffers), key) do
      case change do
        "detached" ->
          _detached = Web.ArrayBuffer.detach(buffer)
          forget_buffer(key)

        bytes ->
          put_buffer(key, with_bytes(buffer, bytes))
      end
    end

    :ok
  end

  # The struct with the bytes that JavaScript has (base64 text). A resizable
  # buffer takes their length too.
  defp with_bytes(buffer, bytes) do
    data = Base.decode64!(bytes)

    if Web.ArrayBuffer.resizable?(buffer),
      do: %{Web.ArrayBuffer.resize(buffer, byte_size(data)) | data: data},
      else: %{buffer | data: data}
  end

  defp decode_buffer(%{"k" => key} = entry) do
    buffer =
      case {Map.fetch(get(:buffers), key), entry} do
        {{:ok, known}, %{"d" => 1}} ->
          Web.ArrayBuffer.detach(known)

        {{:ok, known}, %{"b" => bytes}} ->
          known = with_bytes(known, bytes)
          put_buffer(key, known)
          known

        {:error, _entry} ->
          buffer = new_buffer(entry)
          put_buffer(key, buffer)
          put(:call_buffers, [key | get(:call_buffers)])
          buffer
      end

    offset = Map.get(entry, "o", 0)

    length =
      if entry["tr"] == 1,
        do: :auto,
        else: Map.get(entry, "l", Web.ArrayBuffer.byte_length(buffer))

    %Web.Uint8Array{id: make_ref(), buffer: buffer, byte_offset: offset, byte_length: length}
  end

  defp new_buffer(%{"d" => 1}), do: Web.ArrayBuffer.detach(Web.ArrayBuffer.new(0))

  defp new_buffer(%{"b" => bytes, "m" => max}),
    do: Web.ArrayBuffer.new(Base.decode64!(bytes), max_byte_length: max)

  defp new_buffer(%{"b" => bytes}), do: Web.ArrayBuffer.new(Base.decode64!(bytes))

  defp put_buffer(key, buffer), do: put(:buffers, Map.put(get(:buffers), key, buffer))

  defp forget_buffer(key) do
    {buffer, buffers} = Map.pop(get(:buffers), key)
    put(:buffers, buffers)
    if buffer, do: put(:watched, Map.delete(get(:watched), buffer.id))
  end

  # The keys of the buffers that the decode of a call or a return made.
  defp take_call_buffers do
    keys = get(:call_buffers)
    put(:call_buffers, [])
    keys
  end

  defp drop_buffers(keys), do: Enum.each(keys, &forget_buffer/1)

  # A struct that a call gets has the bytes that JavaScript wrote into each
  # watched buffer.
  defp refresh_buffers(value) do
    if get(:watched) == %{}, do: value, else: refresh(value, get(:watched), get(:buffers))
  end

  defp refresh(%Web.ArrayBuffer{id: id} = buffer, watched, buffers) do
    with {:ok, key} <- Map.fetch(watched, id),
         {:ok, latest} <- Map.fetch(buffers, key),
         do: latest,
         else: (_missing -> buffer)
  end

  defp refresh(%Ref{} = ref, _watched, _buffers), do: ref
  defp refresh(%{} = map, w, b), do: :maps.map(fn _key, value -> refresh(value, w, b) end, map)
  defp refresh(list, w, b) when is_list(list), do: Enum.map(list, &refresh(&1, w, b))

  defp refresh(tuple, w, b) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> refresh(w, b) |> List.to_tuple()

  defp refresh(value, _watched, _buffers), do: value

  # The keys of the buffers that the library detached, for the line `det`.
  # The keys of the call (`call_keys`) end with its answer.
  defp detached_buffers(call_keys) do
    detached = for {key, buffer} <- get(:buffers), Web.ArrayBuffer.detached?(buffer), do: key
    drop_buffers(Enum.uniq(detached ++ call_keys))
    if detached == [], do: %{}, else: %{"det" => detached}
  end

  # The buffers in a struct of a handle are watched when they go to
  # JavaScript.
  defp hold_buffers(value) do
    case buffer_ids(value) do
      [] -> :ok
      ids -> put(:held, MapSet.union(get(:held), MapSet.new(ids)))
    end
  end

  defp buffer_ids(%Web.ArrayBuffer{id: id}), do: [id]
  defp buffer_ids(%Ref{}), do: []
  defp buffer_ids(%{} = map), do: map |> Map.values() |> Enum.flat_map(&buffer_ids/1)
  defp buffer_ids(list) when is_list(list), do: Enum.flat_map(list, &buffer_ids/1)
  defp buffer_ids(tuple) when is_tuple(tuple), do: buffer_ids(Tuple.to_list(tuple))
  defp buffer_ids(_value), do: []

  defp encode_buffer(%Web.ArrayBuffer{} = buffer, view) do
    bounds =
      case view do
        nil -> %{"a" => 1}
        %Web.Uint8Array{} -> view_bounds(view)
      end

    buffer |> buffer_fields() |> Map.merge(bounds) |> Map.merge(watch_buffer(buffer, view))
  end

  # The bytes of a buffer (base64 text), and the maximum length of a
  # resizable buffer.
  defp buffer_fields(buffer) do
    cond do
      Web.ArrayBuffer.detached?(buffer) ->
        %{"d" => 1}

      Web.ArrayBuffer.resizable?(buffer) ->
        %{
          "b" => Base.encode64(to_string(buffer)),
          "m" => Web.ArrayBuffer.max_byte_length(buffer)
        }

      true ->
        %{"b" => Base.encode64(buffer.data)}
    end
  end

  defp view_bounds(%Web.Uint8Array{byte_offset: offset, byte_length: :auto}),
    do: %{"o" => offset, "tr" => 1}

  defp view_bounds(%Web.Uint8Array{byte_offset: offset, byte_length: length}),
    do: %{"o" => offset, "l" => length}

  defp watch_buffer(%Web.ArrayBuffer{id: id} = buffer, view) do
    if MapSet.member?(get(:held), id) and not Web.ArrayBuffer.detached?(buffer) do
      key =
        case Map.fetch(get(:watched), id) do
          {:ok, key} ->
            key

          :error ->
            key = next_buffer_key()
            put(:watched, Map.put(get(:watched), id, key))
            put_buffer(key, buffer)
            key
        end

      Map.merge(%{"k" => key}, view_key(view))
    else
      %{}
    end
  end

  # One JavaScript object for each watched view.
  defp view_key(nil), do: %{}

  defp view_key(%Web.Uint8Array{id: id}) do
    case Map.fetch(get(:views), id) do
      {:ok, key} ->
        %{"v" => key}

      :error ->
        key = next_buffer_key()
        put(:views, Map.put(get(:views), id, key))
        %{"v" => key}
    end
  end

  defp next_buffer_key do
    key = get(:next_buffer_key)
    put(:next_buffer_key, key - 1)
    key
  end

  # ---------------------------------------------------------------------------
  # Structured data
  #
  # The layer gives the parts of a value that an operation serializes (see
  # `serialize` in the layer), and the bridge makes Elixir terms of them:
  #
  #   * a number is a float, and a `BigInt` is an integer;
  #   * a string is a binary. A string with a lone surrogate is WTF-8, as
  #     UTF-8 cannot have the surrogate;
  #   * a buffer is a `Web.ArrayBuffer` with the identity of the JavaScript
  #     buffer (see "Buffers"), and a `Uint8Array` is a `Web.Uint8Array`.
  #     Thus a transfer detaches the JavaScript buffer;
  #   * a blob, a file, a port, and each other object of the library is its
  #     handle;
  #   * each other part is a `JSValue`. A `DOMException` is a `JSValue`
  #     with a `Web.DOMException`: the `JSValue` keeps its identity. A value
  #     that the steps refuse, such as a symbol, is a `JSValue` with a
  #     reference: the library cannot clone it, and throws DataCloneError.
  #
  # The library clones this term as it clones each term. The way back makes
  # the parts for the layer again, with the same numbers for the objects
  # that come two times.
  # ---------------------------------------------------------------------------

  # The types of the parts that the library has no struct for.
  @js_types %{
    "o" => :object,
    "a" => :array,
    "B" => :boolean_object,
    "N" => :number_object,
    "I" => :bigint_object,
    "S" => :string_object,
    "d" => :date,
    "r" => :regexp,
    "m" => :map,
    "s" => :set,
    "e" => :error,
    "dx" => :dom_exception
  }

  defp decode_structured(node) do
    seq = get(:next_seq)
    put(:next_seq, seq + 1)
    {value, _memo} = structured(node, %{})
    %JSData{value: value, seq: seq}
  end

  # `memo` has the buffers and the views by their numbers: a buffer or a
  # view that comes two times is the same struct, thus the same value for
  # the library.
  defp structured(node, memo) when is_number(node), do: {node / 1, memo}
  defp structured(node, memo) when is_binary(node) or is_boolean(node), do: {node, memo}
  defp structured(%{"$bi" => digits}, memo), do: {String.to_integer(digits), memo}
  defp structured(%{"$s" => units}, memo), do: {wtf8(units), memo}

  defp structured(%{"$nc" => kind}, memo),
    do: {%JSValue{type: :not_cloneable, value: {kind, make_ref()}}, memo}

  defp structured(%{"$r" => id}, memo),
    do: {Map.get(memo, id, %JSValue{type: :ref, id: id}), memo}

  defp structured(%{"t" => "ab", "i" => id, "v" => %{"$ab" => entry}}, memo) do
    buffer = decode_buffer(entry).buffer
    {buffer, Map.put(memo, id, buffer)}
  end

  defp structured(%{"t" => "v", "i" => id, "y" => type, "v" => %{"$ab" => entry}}, memo) do
    view = decode_buffer(entry)

    value =
      if type == "Uint8Array", do: view, else: %JSValue{type: :view, id: id, value: {type, view}}

    {value, Map.put(memo, id, value)}
  end

  defp structured(%{"t" => type, "i" => id} = node, memo) do
    {value, memo} = structured_value(type, node, memo)
    {%JSValue{type: Map.fetch!(@js_types, type), id: id, value: value}, memo}
  end

  defp structured(node, memo), do: {decode(node), memo}

  defp structured_value("o", %{"p" => properties}, memo), do: structured_pairs(properties, memo)

  defp structured_value("a", %{"n" => length, "p" => properties}, memo) do
    {properties, memo} = structured_pairs(properties, memo)
    {{length, properties}, memo}
  end

  defp structured_value("B", %{"v" => value}, memo), do: {value, memo}
  defp structured_value("I", %{"v" => digits}, memo), do: {String.to_integer(digits), memo}

  defp structured_value(type, %{"v" => value}, memo) when type in ["N", "S", "d"],
    do: structured(value, memo)

  defp structured_value("r", %{"s" => source, "f" => flags}, memo) do
    {source, memo} = structured(source, memo)
    {{source, flags}, memo}
  end

  defp structured_value("m", %{"e" => entries}, memo), do: structured_pairs(entries, memo)

  defp structured_value("s", %{"e" => items}, memo),
    do: Enum.map_reduce(items, memo, &structured/2)

  defp structured_value("dx", %{"n" => name, "m" => message}, memo) do
    {name, memo} = structured(name, memo)
    {message, memo} = structured(message, memo)
    {Web.DOMException.exception(name: name, message: message), memo}
  end

  defp structured_value("e", %{"n" => name} = node, memo) do
    Enum.reduce([{"m", :message}, {"c", :cause}, {"st", :stack}], {%{name: name}, memo}, fn
      {field, key}, {error, memo} when is_map_key(node, field) ->
        {value, memo} = structured(Map.fetch!(node, field), memo)
        {Map.put(error, key, value), memo}

      _missing, acc ->
        acc
    end)
  end

  defp structured_pairs(pairs, memo) do
    Enum.map_reduce(pairs, memo, fn [key, value], memo ->
      {key, memo} = structured(key, memo)
      {value, memo} = structured(value, memo)
      {{key, value}, memo}
    end)
  end

  # The code units of a string with a lone surrogate. A pair of surrogates
  # is one code point.
  defp wtf8(units), do: wtf8(units, [])

  defp wtf8([high, low | rest], acc) when high in 0xD800..0xDBFF and low in 0xDC00..0xDFFF,
    do: wtf8(rest, [<<0x10000 + Bitwise.bsl(high - 0xD800, 10) + (low - 0xDC00)::utf8>> | acc])

  defp wtf8([unit | rest], acc) when unit in 0xD800..0xDFFF do
    bytes = <<0xED, 0x80 + Bitwise.bsr(unit - 0xD000, 6), 0x80 + Bitwise.band(unit, 0x3F)>>
    wtf8(rest, [bytes | acc])
  end

  defp wtf8([unit | rest], acc), do: wtf8(rest, [<<unit::utf8>> | acc])
  defp wtf8([], acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp units(<<0xED, second, third, rest::binary>>) when second >= 0xA0,
    do: [0xD000 + Bitwise.bsl(second - 0x80, 6) + (third - 0x80) | units(rest)]

  defp units(<<code_point::utf8, rest::binary>>) when code_point >= 0x10000 do
    value = code_point - 0x10000
    [0xD800 + Bitwise.bsr(value, 10), 0xDC00 + Bitwise.band(value, 0x3FF) | units(rest)]
  end

  defp units(<<code_point::utf8, rest::binary>>), do: [code_point | units(rest)]
  defp units(<<>>), do: []

  defp encode_structured(%JSData{value: value}) do
    {node, _ids} = to_node(value, %{})
    %{"$sd" => node}
  end

  # `ids` gives a number to each object, buffer, and view: one that comes
  # again is a reference to its number (`$r`).
  defp to_node(value, ids) when is_integer(value), do: {%{"$bi" => Integer.to_string(value)}, ids}

  defp to_node(value, ids) when is_binary(value) do
    if String.valid?(value), do: {value, ids}, else: {%{"$s" => units(value)}, ids}
  end

  defp to_node(%JSValue{type: :ref, id: id}, ids),
    do: {%{"$r" => Map.fetch!(ids, {:js, id})}, ids}

  defp to_node(%JSValue{id: id} = part, ids) when id != nil do
    {i, ids} = new_id(ids, {:js, id})
    {fields, ids} = node_fields(part.type, part.value, ids)
    {Map.merge(%{"i" => i}, fields), ids}
  end

  defp to_node(%Web.ArrayBuffer{} = buffer, ids) do
    case Map.fetch(ids, {:buffer, Web.ArrayBuffer.identity(buffer)}) do
      {:ok, i} ->
        {%{"$r" => i}, ids}

      :error ->
        {i, ids} = new_id(ids, {:buffer, Web.ArrayBuffer.identity(buffer)})
        {Map.merge(%{"t" => "ab", "i" => i}, buffer_fields(buffer)), ids}
    end
  end

  defp to_node(%Web.Uint8Array{} = view, ids) do
    case Map.fetch(ids, {:view, Web.Uint8Array.identity(view)}) do
      {:ok, i} ->
        {%{"$r" => i}, ids}

      :error ->
        {i, ids} = new_id(ids, {:view, Web.Uint8Array.identity(view)})
        {fields, ids} = node_fields(:view, {"Uint8Array", view}, ids)
        {Map.put(fields, "i", i), ids}
    end
  end

  defp to_node(value, ids), do: {encode(value), ids}

  defp new_id(ids, key) do
    i = map_size(ids)
    {i, Map.put(ids, key, i)}
  end

  defp node_fields(:object, properties, ids) do
    {properties, ids} = pair_nodes(properties, ids)
    {%{"t" => "o", "p" => properties}, ids}
  end

  defp node_fields(:array, {length, properties}, ids) do
    {properties, ids} = pair_nodes(properties, ids)
    {%{"t" => "a", "n" => length, "p" => properties}, ids}
  end

  defp node_fields(:boolean_object, value, ids), do: {%{"t" => "B", "v" => value}, ids}

  defp node_fields(:bigint_object, value, ids),
    do: {%{"t" => "I", "v" => Integer.to_string(value)}, ids}

  defp node_fields(type, value, ids) when type in [:number_object, :string_object, :date] do
    {value, ids} = to_node(value, ids)

    {%{
       "t" => Map.fetch!(%{number_object: "N", string_object: "S", date: "d"}, type),
       "v" => value
     }, ids}
  end

  defp node_fields(:regexp, {source, flags}, ids) do
    {source, ids} = to_node(source, ids)
    {%{"t" => "r", "s" => source, "f" => flags}, ids}
  end

  defp node_fields(:map, entries, ids) do
    {entries, ids} = pair_nodes(entries, ids)
    {%{"t" => "m", "e" => entries}, ids}
  end

  defp node_fields(:set, items, ids) do
    {items, ids} = Enum.map_reduce(items, ids, &to_node/2)
    {%{"t" => "s", "e" => items}, ids}
  end

  defp node_fields(:error, error, ids) do
    Enum.reduce(
      [message: "m", cause: "c", stack: "st"],
      {%{"t" => "e", "n" => error.name}, ids},
      fn
        {key, field}, {node, ids} when is_map_key(error, key) ->
          {value, ids} = to_node(Map.fetch!(error, key), ids)
          {Map.put(node, field, value), ids}

        _missing, acc ->
          acc
      end
    )
  end

  defp node_fields(:dom_exception, %Web.DOMException{name: name, message: message}, ids) do
    {name, ids} = to_node(name, ids)
    {message, ids} = to_node(message, ids)
    {%{"t" => "dx", "n" => name, "m" => message}, ids}
  end

  defp node_fields(:view, {type, view}, ids) do
    {buffer, ids} = to_node(view.buffer, ids)
    {Map.merge(%{"t" => "v", "y" => type, "ab" => buffer}, view_bounds(view)), ids}
  end

  defp pair_nodes(pairs, ids) do
    Enum.map_reduce(pairs, ids, fn {key, value}, ids ->
      {key, ids} = to_node(key, ids)
      {value, ids} = to_node(value, ids)
      {[key, value], ids}
    end)
  end

  # ---------------------------------------------------------------------------
  # The values
  # ---------------------------------------------------------------------------

  defp get(key), do: Map.fetch!(Process.get(@state), key)
  defp put(key, value), do: Process.put(@state, Map.put(Process.get(@state), key, value))

  defp fetch_handle(handle), do: Map.fetch!(get(:handles), handle)

  defp new_handle(%module{} = value) do
    interned = get(:interned)
    key = intern_key(value)

    case Map.fetch(interned, key) do
      {:ok, handle} ->
        # An event gets the fields of a dispatch, such as its target: the
        # handle has the newest struct.
        if key != value, do: put(:handles, Map.put(get(:handles), handle, value))
        handle

      :error ->
        handle = get(:next_handle)
        put(:next_handle, handle + 1)
        put(:handles, Map.put(get(:handles), handle, value))
        if module not in @values, do: put(:interned, Map.put(interned, key, handle))
        hold_buffers(value)
        handle
    end
  end

  # An event has an identity of its own, its flags: the event that a
  # listener gets is the event of the dispatch, with a target.
  defp intern_key(%module{flags: flags})
       when module in [Web.Event, Web.CustomEvent, Web.MessageEvent, Web.CloseEvent] and
              flags != nil,
       do: {:event, flags}

  defp intern_key(value), do: value

  defp decode(%{"$h" => handle}), do: fetch_handle(handle)
  defp decode(%{"$sd" => node}), do: decode_structured(node)
  defp decode(%{"$tb" => %{"$ab" => entry}}), do: decode_buffer(entry).buffer
  defp decode(%{"$ab" => entry}), do: decode_buffer(entry)
  defp decode(%{"$bs" => bytes}), do: :erlang.list_to_binary(bytes)
  defp decode(%{"$u" => _}), do: nil
  defp decode(%{"$null" => _}), do: :null
  defp decode(%{"$js" => id}), do: %Ref{id: id}
  defp decode(%{"$f" => id, "n" => arity}), do: js_function(id, arity)
  defp decode(%{"$as" => %{"n" => next, "r" => return}}), do: js_iterator(next, return)
  defp decode(%{"$n" => "-0"}), do: -0.0
  defp decode(%{"$n" => "NaN"}), do: :nan
  defp decode(%{"$n" => "Infinity"}), do: :infinity
  defp decode(%{"$n" => "-Infinity"}), do: :neg_infinity

  # A sequence of sequences: each inner list of two items is a pair. A list
  # of a different length stays a list, and the library refuses it.
  defp decode(%{"$p" => items}) do
    Enum.map(items, fn
      [first, second] -> {decode(first), decode(second)}
      other -> decode(other)
    end)
  end

  defp decode(%{"$r" => pairs}), do: Enum.map(pairs, fn [k, v] -> {decode(k), decode(v)} end)

  # A dictionary: the options of the library are maps with snake_case keys.
  defp decode(%{"$d" => members}),
    do: Map.new(members, fn {k, v} -> {String.to_atom(snake(k)), decode(v)} end)

  defp decode(%{"$o" => members}), do: Map.new(members, fn {k, v} -> {k, decode(v)} end)
  defp decode(list) when is_list(list), do: Enum.map(list, &decode/1)
  defp decode(value), do: value

  defp encode(nil), do: nil
  defp encode(:null), do: %{"$null" => 1}
  defp encode(value) when is_boolean(value) or is_number(value), do: value
  defp encode(:nan), do: %{"$n" => "NaN"}
  defp encode(:infinity), do: %{"$n" => "Infinity"}
  defp encode(:neg_infinity), do: %{"$n" => "-Infinity"}
  defp encode(value) when is_atom(value), do: Atom.to_string(value)

  defp encode(value) when is_binary(value) do
    if String.valid?(value), do: value, else: %{"$b" => Base.encode64(value)}
  end

  defp encode(list) when is_list(list), do: Enum.map(list, &encode/1)
  defp encode(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> encode()
  defp encode(%Ref{id: id}), do: %{"$js" => id}
  defp encode(%Web.Promise{} = promise), do: encode_promise(promise)

  defp encode(%JSData{} = data), do: encode_structured(data)
  defp encode(%Web.Uint8Array{} = view), do: %{"$ab" => encode_buffer(view.buffer, view)}
  defp encode(%Web.ArrayBuffer{} = buffer), do: %{"$ab" => encode_buffer(buffer, nil)}

  defp encode(%CacheStorageObject{} = caches),
    do: %{"$h" => new_handle(caches), "$c" => "CacheStorage", "$i" => 1}

  defp encode(%PerformanceObject{} = performance),
    do: %{"$h" => new_handle(performance), "$c" => "Performance", "$i" => 1}

  # The same error of the library is the same JavaScript object, for example
  # the stored error of a stream in each promise that rejects with it. An
  # error with an interface of its own, such as `WebSocketError`, is also an
  # error: see `encode_error/1`.
  defp encode(error) when is_exception(error) do
    %{"$err" => fields} = encode_error(error)
    %{"$err" => Map.put(fields, "id", error_id(error))}
  end

  # A struct that refers to a process comes back with the same handle: the
  # layer keeps its object (`$i`).
  defp encode(%module{} = struct) when is_map_key(@classes, module) and module in @values,
    do: %{"$h" => new_handle(struct), "$c" => Map.fetch!(@classes, module)}

  defp encode(%module{} = struct) when is_map_key(@classes, module),
    do: %{"$h" => new_handle(struct), "$c" => Map.fetch!(@classes, module), "$i" => 1}

  defp encode(%_{} = struct), do: struct |> Map.from_struct() |> encode()

  defp encode(%{} = map),
    do: %{"$o" => Map.new(map, fn {k, v} -> {text(to_string(k)), encode(v)} end)}

  defp encode(fun) when is_function(fun) do
    case Map.fetch(get(:functions), fun) do
      {:ok, id} -> %{"$f" => id}
      :error -> inspect(fun)
    end
  end

  defp encode(other), do: inspect(other)

  # An error of the library goes to JavaScript with the name of its kind.
  # An error that is not an error of a Standard, such as `ArgumentError`,
  # keeps its own name: the test then shows that the library raises a
  # different error than the Standard.
  defp encode_error(%Web.TypeError{message: message}),
    do: %{"$err" => %{"name" => "TypeError", "message" => text(message)}}

  defp encode_error(%Web.RangeError{message: message}),
    do: %{"$err" => %{"name" => "RangeError", "message" => text(message)}}

  defp encode_error(%Web.SyntaxError{message: message}),
    do: %{"$err" => %{"name" => "SyntaxError", "message" => text(message)}}

  # A `WebSocketError` and a `QuotaExceededError` are a `DOMException` and
  # an object of their interface: the handle (`h`) gives the struct to the
  # getters of the interface (`closeCode` and `reason`, `quota` and
  # `requested`), and to the library when JavaScript gives the error back.
  defp encode_error(%module{} = error)
       when module in [Web.WebSocketError, Web.QuotaExceededError] do
    %{
      "$err" => %{
        "name" => "DOMException",
        "domName" => error.name,
        "message" => text(error.message),
        "h" => new_handle(error),
        "c" => Map.fetch!(@classes, module)
      }
    }
  end

  defp encode_error(%Web.DOMException{} = error) do
    %{
      "$err" => %{
        "name" => "DOMException",
        "domName" => error.name,
        "message" => text(error.message)
      }
    }
  end

  defp encode_error(error) do
    %{
      "$err" => %{
        "name" => "Error",
        "message" => text("#{inspect(error.__struct__)}: #{Exception.message(error)}")
      }
    }
  end

  defp error_id(error) do
    case Map.fetch(get(:errors), error) do
      {:ok, id} ->
        id

      :error ->
        id = map_size(get(:errors)) + 1
        put(:errors, Map.put(get(:errors), error, id))
        id
    end
  end

  # A message or a key can have bytes that are not UTF-8: JSON has only text.
  defp text(value) when is_binary(value), do: String.replace_invalid(value)
  defp text(value), do: inspect(value)
end
