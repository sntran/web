defmodule Web.WPT.QuickJS.BridgeRestTest do
  # The rest check of the bridge cannot see a process that waits for the
  # code server: see `Web.Test.QuickJS.Bridge.__load_code__/0`.
  use ExUnit.Case, async: true

  alias Web.Test.QuickJS.Bridge

  test "a run loads the code of the library, of the server, and of their applications first" do
    modules =
      for app <- [:web | Application.spec(:web, :applications)],
          module <- Application.spec(app, :modules) || [],
          do: module

    # The server of WPT is a part of the test support: its modules are
    # modules of the application `web` in the tests.
    assert Web.Test.QuickJS.Server in modules
    assert Web.Test.QuickJS.Handlers in modules
    assert :ok = Bridge.__load_code__()
    assert Enum.reject(modules, &:code.is_loaded/1) == []
  end
end
