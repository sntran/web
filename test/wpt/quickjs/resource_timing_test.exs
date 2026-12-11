defmodule Web.WPT.QuickJS.ResourceTimingTest do
  # Runs the files of web-platform-tests for the Resource Timing Standard:
  # the "resource" entries of `fetch`, with no change, in QuickJS against
  # the library. See `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT`
  # for the lists of expected results.
  #
  # The `fetch` of these files goes to the library. The library fetches the
  # files of WPT from a server of the run, and makes the entries: see
  # `server/2` in the bridge.
  #
  # Not in the list: the files for a window or a worker only, and these:
  #
  #   * `idlharness.any.js`: the global object of the runner is not a
  #     window or a worker, thus `idlharness.js` expects that the interfaces
  #     of Resource Timing do not exist;
  #   * `cors-preflight.any.js` and `delivery-type.tentative.any.js`: the
  #     helper `common/get-host-info.sub.js` needs the server of WPT, which
  #     writes the hosts and the ports into the file. With no server, the
  #     file throws before it makes a test.
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000
  @moduletag :capture_log

  alias Web.Test.QuickJS.WPT

  @files [
    "resource-timing/buffered-flag.any.js",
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
