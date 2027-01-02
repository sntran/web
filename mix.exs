defmodule Web.MixProject do
  use Mix.Project

  @version "0.5.0"
  @repo_url "https://github.com/sntran/web"
  @description "The APIs of the WHATWG, W3C, WinterTC, and TC39 Standards for Elixir: " <>
                 "fetch, streams, URL, WebSocket, the Web Cryptography API, and more."

  def project do
    [
      app: :web,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),

      # Hex Metadata
      description: @description,
      package: package(),

      # Docs
      name: "Web",
      source_url: @repo_url,
      docs: docs(),
      test_coverage: [tool: ExCoveralls],
      aliases: aliases()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :ssl],
      mod: {Web.Application, []}
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE CHANGELOG.md),
      requirements: %{
        "erlang" => ">= 28.0.0"
      },
      links: %{
        "GitHub" => @repo_url,
        "Changelog" => "#{@repo_url}/blob/main/CHANGELOG.md"
      },
      maintainers: ["sntran"]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras:
        ["README.md"] ++
          Enum.map(guides(), &"guides/#{&1}.md") ++
          ["CHANGELOG.md", "CONTRIBUTING.md", "BENCHMARKS.md"],
      groups_for_extras: [
        Guides: ~r"^guides/",
        Project: ["CHANGELOG.md", "CONTRIBUTING.md", "BENCHMARKS.md"]
      ],
      # The history and the measurements name internal modules, and
      # functions that a later version removed.
      skip_undefined_reference_warnings_on: ["CHANGELOG.md", "BENCHMARKS.md"],
      groups_for_modules: [
        Fetch: [
          Web,
          Web.Request,
          Web.Response,
          Web.Headers,
          Web.FormData,
          Web.CacheStorage,
          Web.Cache
        ],
        Streams: [
          Web.ReadableStream,
          Web.ReadableStreamDefaultReader,
          Web.ReadableStreamBYOBReader,
          Web.ReadableStreamBYOBRequest,
          Web.ReadableStreamDefaultController,
          Web.ReadableByteStreamController,
          Web.ReadableStreamAsyncIterator,
          Web.WritableStream,
          Web.WritableStreamDefaultWriter,
          Web.WritableStreamDefaultController,
          Web.TransformStream,
          Web.TransformStreamDefaultController,
          Web.ByteLengthQueuingStrategy,
          Web.CountQueuingStrategy,
          Web.TextEncoderStream,
          Web.TextDecoderStream,
          Web.CompressionStream,
          Web.DecompressionStream
        ],
        "URLs and data": [
          Web.URL,
          Web.URLSearchParams,
          Web.URLPattern,
          Web.TextEncoder,
          Web.TextDecoder,
          Web.Blob,
          Web.File,
          Web.ArrayBuffer,
          Web.Uint8Array
        ],
        HTML: [
          Web.DOMParser,
          Web.Node,
          Web.Document,
          Web.DocumentType,
          Web.DocumentFragment,
          Web.Element,
          Web.HTMLTemplateElement,
          Web.DOMTokenList,
          Web.Text,
          Web.Comment,
          Web.CDATASection,
          Web.ProcessingInstruction,
          Web.XMLSerializer,
          Web.HTMLRewriter,
          Web.HTMLRewriter.Element,
          Web.HTMLRewriter.EndTag,
          Web.HTMLRewriter.Text,
          Web.HTMLRewriter.Comment,
          Web.HTMLRewriter.Doctype,
          Web.HTMLRewriter.DocumentEnd
        ],
        "Events and abort signals": [
          Web.EventTarget,
          Web.Event,
          Web.CustomEvent,
          Web.MessageEvent,
          Web.CloseEvent,
          Web.ErrorEvent,
          Web.PromiseRejectionEvent,
          Web.ExtendableEvent,
          Web.AbortController,
          Web.AbortSignal
        ],
        Messages: [Web.MessageChannel, Web.MessagePort, Web.BroadcastChannel],
        Network: [Web.Socket, Web.WebSocket, Web.WebSocketStream, Web.EventSource],
        Cryptography: [Web.Crypto, Web.SubtleCrypto, Web.CryptoKey],
        "Promises and iterators": [
          Web.Promise,
          Web.AsyncContext,
          Web.AsyncContext.Snapshot,
          Web.AsyncContext.Variable,
          Web.Iterator,
          Web.AsyncIterator,
          Web.Symbol,
          Web.Governor,
          Web.CountingGovernor,
          Web.AbortableGovernor,
          Web.GovernorToken
        ],
        "Locks, times, and the console": [
          Web.Navigator,
          Web.LockManager,
          Web.Lock,
          Web.Console,
          Web.Performance,
          Web.Performance.Mark,
          Web.Performance.Measure,
          Web.PerformanceObserver,
          Web.PerformanceObserverEntryList,
          Web.PerformanceResourceTiming,
          Web.PerformanceServerTiming
        ],
        Errors: [
          Web.DOMException,
          Web.QuotaExceededError,
          Web.WebSocketError,
          Web.TypeError,
          Web.RangeError,
          Web.SyntaxError,
          Web.URIError,
          Web.AggregateError,
          Web.SuppressedError
        ]
      ]
    ]
  end

  # The guides in the sequence of the README.
  defp guides do
    ~w(fetch http-client http-cache caches proxy sockets websockets server-sent-events
       handlers interactive-pages service-worker testing
       streams urls files-and-forms html binary-data cryptography
       promises iterators events messages timers-and-locks performance
       settings security web-platform-tests specifications)
  end

  def cli do
    [
      preferred_envs: [
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test,
        "coveralls.github": :test,
        precommit: :test
      ]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # The CA certificates for a system that has none: see
      # `Web.Socket.TLS`.
      {:castore, "~> 1.0", optional: true},
      # The reference of the tests of `Web.URL.IDNA` and
      # `Web.URL.Punycode`. The library does not use it.
      {:idna, "~> 8.0", only: :test},
      # Mint, and hpax that comes with Mint and with Bandit, are the
      # references of the differential tests of the HTTP client. The
      # library does not use them. Req, in `:dev`, uses Mint also: Mix
      # needs the two environments here.
      {:mint, "~> 1.6", only: [:dev, :test]},
      {:benchee, "~> 1.5", only: [:dev, :test]},
      {:stream_data, "~> 1.3", only: :test},
      # An HTTP server for the tests, and for the benchmark of the HTTP
      # clients in `bench/`.
      {:bandit, "~> 1.5", only: [:dev, :test]},
      # A second HTTP server for the tests of the plug `Web`: its processes
      # are different.
      {:plug_cowboy, "~> 2.7", only: :test},
      {:plug, "~> 1.16", optional: true},
      # The benchmark `bench/http_clients.exs` compares `Web.fetch/2` with
      # Req. Req is not a dependency of the package.
      {:req, "~> 0.5", only: :dev},
      # The TLA+ model checker, in Elixir. It checks the specifications in
      # `tla/`, and the property tests use it to compare the code with them.
      # The commit is fixed: `mix deps.update` does not get a new commit of
      # the branch `feat/native-tla-checker`. To update it, change `:ref`.
      {:accord,
       github: "sntran/accord",
       ref: "8de06a28c098800ccb57e203b8e199c9dec106d6",
       only: :test,
       runtime: false},
      {:excoveralls, "~> 0.18", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to ensure formatting is consistent before committing, you might run:
  #
  #     $ mix precommit
  #
  # See the documentation for `Mix` for more info on aliases.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp aliases do
    [
      precommit: ["format", "credo --strict", "test --cover"]
    ]
  end
end
