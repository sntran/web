defmodule Web.WPT.QuickJS.BroadcastChannelTest do
  # Runs the files of web-platform-tests that make a `BroadcastChannel` of
  # the HTML Standard, with no change, in QuickJS against the library. See
  # `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT` for the lists of
  # expected results.
  #
  # The channels of the library with the same name are in one group of the
  # node: two runs at the same time with the same name of a channel get
  # the messages of each other. Thus these files do not run at the same
  # time as other tests. The other files of messages are in
  # `Web.WPT.QuickJS.MessagingTest`.
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Web.Test.QuickJS.WPT

  @files [
    "html/infrastructure/safe-passing-of-structured-data/shared-array-buffers/no-coop-coep.https.any.js",
    "webmessaging/MessageEvent-trusted.any.js",
    "webmessaging/broadcastchannel/basics.any.js",
    "webmessaging/broadcastchannel/interface.any.js",
    "webmessaging/broadcastchannel/origin.window.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
