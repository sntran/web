defmodule Web.WPT.QuickJS.TimersTest do
  # Runs the files of web-platform-tests for the operations `setTimeout()`,
  # `setInterval()`, `clearTimeout()`, `clearInterval()`, and
  # `reportError()` of the mixin `WindowOrWorkerGlobalScope` of the HTML
  # Standard, with no change, in QuickJS against the library. In the files
  # of `html/webappapis/timers/`, the timers of the page are the timers of
  # the library, and the bridge is the event loop: see "The global object"
  # in `Web.Test.QuickJS.Bridge`. See `Web.Test.QuickJS.WPT` for the lists
  # of expected results.
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000

  alias Web.Test.QuickJS.WPT

  @files [
    "html/webappapis/scripting/reporterror.any.js",
    "html/webappapis/timers/clearinterval-from-callback.any.js",
    "html/webappapis/timers/cleartimeout-clearinterval.any.js",
    "html/webappapis/timers/evil-spec-example.any.js",
    "html/webappapis/timers/missing-timeout-setinterval.any.js",
    "html/webappapis/timers/negative-setinterval.any.js",
    "html/webappapis/timers/negative-settimeout.any.js",
    "html/webappapis/timers/setinterval-settimeout-clamping.any.js",
    "html/webappapis/timers/type-long-setinterval.any.js",
    "html/webappapis/timers/type-long-settimeout.any.js",
    "html/webappapis/timers/zero-settimeout.any.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
