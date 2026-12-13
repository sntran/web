defmodule Web.WPT.QuickJS.BridgeRestTest do
  # The rest check of the bridge cannot see a process that waits for the
  # code server: see `Web.Test.QuickJS.Bridge.__load_code__/0`. The rest
  # check sees the process of a constructor when the process joins the run:
  # see `Web.Test.QuickJS.Bridge.join_run/1`.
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

  test "the process of a constructor joins the run, also when it stopped" do
    {:ok, leader} = StringIO.open("")
    pid = spawn(fn -> receive(do: (:stop -> :ok)) end)

    task =
      Task.async(fn ->
        monitor = Process.monitor(pid)
        Process.group_leader(self(), leader)
        assert Bridge.join_run(pid)
        assert Process.info(pid, :group_leader) == {:group_leader, leader}

        send(pid, :stop)
        assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
        assert Bridge.join_run(pid)
      end)

    Task.await(task)
  end
end
