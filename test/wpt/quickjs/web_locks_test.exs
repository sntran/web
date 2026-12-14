defmodule Web.WPT.QuickJS.WebLocksTest do
  # The `.any.js` and `.window.js` files of `web-locks/` of WPT, in QuickJS
  # against `Web.LockManager` and `Web.Lock`: `navigator.locks` of the
  # runner. See `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT` for
  # the lists of expected results.
  #
  # A file with `.https.` in its name runs in a secure context. The other
  # file, `non-secure-context.any.js`, runs in a context that is not
  # secure: the runner has no definition with [SecureContext], thus no
  # `navigator.locks`, no `LockManager`, and no `Lock`.
  #
  # All the processes of the node share one lock manager, and `query()`
  # shows all their locks: a test of `query()` sees the locks of each file
  # that runs at the same time. Thus the files run one after the other,
  # after the modules that run at the same time.
  #
  # `bfcache/contention.https.window.js` runs one time for each of its
  # variants: the file has no test without one.
  use ExUnit.Case, async: false

  # WPT gives some files a long time limit (`META: timeout=long`).
  @moduletag timeout: 300_000

  alias Web.Test.QuickJS.WPT

  @contention for context <- ["document", "worker", "nested-worker", "shared-worker"],
                  contention <- ["request", "request-if-available", "query"],
                  do:
                    "web-locks/bfcache/contention.https.window.js?context=#{context}&contention=#{contention}"

  @files [
           "web-locks/acquire.https.any.js",
           "web-locks/held.https.any.js",
           "web-locks/idlharness.https.any.js",
           "web-locks/ifAvailable.https.any.js",
           "web-locks/lock-attributes.https.any.js",
           "web-locks/mode-exclusive.https.any.js",
           "web-locks/mode-mixed.https.any.js",
           "web-locks/mode-shared.https.any.js",
           "web-locks/non-secure-context.any.js",
           "web-locks/query-empty.https.any.js",
           "web-locks/query.https.any.js",
           "web-locks/resource-names.https.any.js",
           "web-locks/secure-context.https.any.js",
           "web-locks/signal.https.any.js",
           "web-locks/steal.https.any.js",
           "web-locks/storage-buckets.tentative.https.any.js",
           "web-locks/windows.https.window.js"
         ] ++ @contention

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
