defmodule Web.TestSupport.LogForwarder do
  @moduledoc false

  # Sends the messages of `Web.Console` to a test process, as
  # `{:console, level, text, metadata}`. See `Web.Test.LogTable` for the
  # handler of `:logger`.
  #
  # With `attach/1`, the test gets only the messages of its own process,
  # thus the tests can run at the same time. With `attach/2` and the option
  # `all: true`, it gets the messages of each process that has the key
  # `:console_test` with the pid of the test in its logger metadata.

  @behaviour Web.Test.LogTable

  alias Web.Test.LogTable

  def attach(pid, opts \\ []),
    do: LogTable.attach(__MODULE__, pid, Keyword.get(opts, :all, false))

  defdelegate detach(id), to: LogTable

  @impl true
  def forward(%{level: level, msg: msg, meta: %{console: true} = meta}, pid, all?) do
    if meta[:pid] == pid or (all? and meta[:console_test] == pid),
      do: send(pid, {:console, level, text(msg), meta})
  end

  def forward(_event, _pid, _all?), do: :ok

  defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
end
