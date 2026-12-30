defmodule Web.WPT.QuickJS.FetchHTTPCacheTest do
  # Runs the files of web-platform-tests for the HTTP cache of `fetch`, with no
  # change, in QuickJS against the library. See `Web.Test.QuickJS.Bridge`, and
  # `Web.Test.QuickJS.WPT` for the lists of expected results.
  #
  # The cache of a browser is a private cache, thus the setting `:http_cache` is
  # `:private` for the run. The setting applies to the application, thus the
  # module cannot run at the same time as other tests.
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  setup_all do
    previous = Application.get_env(:web, :http_cache, false)
    Application.put_env(:web, :http_cache, :private)
    on_exit(fn -> Application.put_env(:web, :http_cache, previous) end)
  end

  alias Web.Test.QuickJS.WPT

  @files [
    "fetch/api/basic/conditional-get.any.js",
    "fetch/api/request/request-cache-default-conditional.any.js",
    "fetch/api/request/request-cache-default.any.js",
    "fetch/api/request/request-cache-force-cache.any.js",
    "fetch/api/request/request-cache-no-cache.any.js",
    "fetch/api/request/request-cache-no-store.any.js",
    "fetch/api/request/request-cache-only-if-cached.any.js",
    "fetch/api/request/request-cache-reload.any.js",
    "fetch/http-cache/304-update.any.js",
    "fetch/http-cache/cc-request.any.js",
    "fetch/http-cache/credentials.tentative.any.js",
    "fetch/http-cache/freshness.any.js",
    "fetch/http-cache/heuristic.any.js",
    "fetch/http-cache/invalidate.any.js",
    "fetch/http-cache/partial.any.js",
    "fetch/http-cache/post-patch.any.js",
    "fetch/http-cache/status.any.js",
    "fetch/http-cache/vary.any.js",
    "fetch/stale-while-revalidate/fetch.any.js",
    "resource-timing/delivery-type.tentative.any.js",
    "resource-timing/sizes-cache.any.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
