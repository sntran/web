defmodule Web.WPT.QuickJS.LocalTest do
  # Runs the JavaScript tests of the bridge and of the layer of
  # `test/wpt/quickjs/local/`: see `Web.Test.QuickJS.Bridge`. These files
  # are not files of WPT, and each of their tests must pass: they have no
  # list of expected results. The files `local/transferable-*.window.js`
  # are copies of tests of WPT: `Web.WPT.QuickJS.StreamsTest` runs them.
  use ExUnit.Case, async: true

  alias Web.Test.QuickJS.WPT

  @files [
    "local/event-loop-tasks.any.js",
    "local/message-tasks.any.js",
    "local/request-tasks.https.any.js",
    "local/structured-data.any.js",
    "local/window-messages.window.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
