defmodule Web.WPT.QuickJS.NavigatorTest do
  # The file of WPT for the members of `navigator` that a worker also has,
  # in QuickJS against `Web.Navigator`. The runner has only `userAgent`
  # of `NavigatorID`: the member that the WinterTC Minimum Common API asks
  # for. See `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT` for the
  # list of expected results.
  #
  # Not in the list: the other files of `the-navigator-object/`,
  # `clientinformation.window.js` and `per-global.window.js`. They test the
  # navigator of a window and of its frames.
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000

  alias Web.Test.QuickJS.WPT

  test "html/webappapis/system-state-and-capabilities/the-navigator-object/navigator.any.js" do
    WPT.check!(
      "html/webappapis/system-state-and-capabilities/the-navigator-object/navigator.any.js"
    )
  end
end
