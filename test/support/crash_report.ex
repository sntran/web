defmodule Web.TestSupport.CrashReport do
  @moduledoc false

  # Tells a test when the emulator logs the report of a process that failed.
  # The emulator keeps such a report in its own queue, and gives it to the
  # logger some time after the stop of the process: a call to a different
  # process cannot tell when it comes. Thus a test that makes a process fail
  # on purpose waits for the message `{:crash_report, event}` in its
  # `capture_log/1`. See `Web.Test.LogTable` for the handler of `:logger`.

  @behaviour Web.Test.LogTable

  alias Web.Test.LogTable

  def attach(pid), do: LogTable.attach(__MODULE__, pid)

  defdelegate detach(id), to: LogTable

  @impl true
  def forward(%{level: :error, meta: %{error_logger: %{emulator: true}}} = event, pid, nil),
    do: send(pid, {:crash_report, event})

  def forward(_event, _pid, nil), do: :ok
end
