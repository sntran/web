defmodule Web.WPT.QuickJS.BridgeRestTest do
  # The rest check of the bridge cannot see a process that waits for the
  # code server: see `Web.Test.QuickJS.Bridge.__load_code__/0`.
  use ExUnit.Case, async: true

  alias Web.Test.QuickJS.Bridge

  test "a run loads the code of the library, of the server, and of their applications first" do
    modules =
      for root <- [:web, :bandit],
          app <- [root | Application.spec(root, :applications)],
          module <- Application.spec(app, :modules) || [],
          do: module

    assert :ok = Bridge.__load_code__()
    assert Enum.reject(modules, &:code.is_loaded/1) == []
  end
end
