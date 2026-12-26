defmodule Web.WPT.QuickJS.ResourceTimingTest do
  # Runs the files of web-platform-tests for the Resource Timing Standard:
  # the "resource" entries of `fetch`, with no change, in QuickJS against
  # the library. See `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT`
  # for the lists of expected results.
  #
  # The `fetch` of these files goes to the library. The library fetches the
  # files of WPT from the server of WPT of the run, and makes the entries:
  # see `server/4` in the bridge and `Web.Test.QuickJS.Server`. The page
  # loads its scripts from the server, thus the timeline has their entries.
  #
  # `idlharness.any.js` loads `idlharness.js`: for such a file, the global
  # object of the runner is a dedicated worker (see `runner.js`).
  #
  # Not in the list: the files for a window or a worker only.
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000
  @moduletag :capture_log

  alias Web.Test.QuickJS.WPT

  @files [
    "resource-timing/buffered-flag.any.js",
    "resource-timing/cors-preflight.any.js",
    "resource-timing/delivery-type.tentative.any.js",
    "resource-timing/idlharness.any.js",
    "resource-timing/sizes-cache.any.js",
    "resource-timing/sizes-redirect.any.js",
    "resource-timing/supported_resource_type.any.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
