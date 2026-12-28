defmodule Web.WPT.QuickJS.CacheStorageTest do
  # The `.any.js` files of `service-workers/cache-storage/` of WPT, in QuickJS
  # against `Web.CacheStorage` and `Web.Cache`. See `Web.Test.QuickJS.Bridge`,
  # and `Web.Test.QuickJS.WPT` for the lists of expected results. The other
  # files of the directory need a document or a service worker.
  #
  # All the processes of the node share the caches, and a test of a file
  # deletes all of them. Thus the files run one after the other, after the
  # modules that run at the same time.
  use ExUnit.Case, async: false

  # WPT gives most of the files a long time limit (`META: timeout=long`).
  @moduletag timeout: 300_000

  alias Web.Test.QuickJS.WPT

  @files [
    "service-workers/cache-storage/cache-abort.https.any.js",
    "service-workers/cache-storage/cache-add.https.any.js",
    "service-workers/cache-storage/cache-delete.https.any.js",
    "service-workers/cache-storage/cache-keys.https.any.js",
    "service-workers/cache-storage/cache-match.https.any.js",
    "service-workers/cache-storage/cache-matchAll.https.any.js",
    "service-workers/cache-storage/cache-put.https.any.js",
    "service-workers/cache-storage/cache-storage.https.any.js",
    "service-workers/cache-storage/cache-storage-buckets.https.any.js",
    "service-workers/cache-storage/cache-storage-keys.https.any.js",
    "service-workers/cache-storage/cache-storage-match.https.any.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
