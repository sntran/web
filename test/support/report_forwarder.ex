defmodule Web.Test.ReportForwarder do
  @moduledoc false

  # Sends the reports of `Web.report_error/1` and of the rejections that no
  # code handled to the test processes that attach, as
  # `{:report, event, metadata}`. A report is a log message with the metadata
  # `event`, a `Web.ErrorEvent` or a `Web.PromiseRejectionEvent`.
  #
  # A test gets each report of each process: the tests run at the same time,
  # thus a test matches a value that only it makes, such as a reference in the
  # error. See `Web.Test.LogTable` for the handler of `:logger`.

  @behaviour Web.Test.LogTable

  alias Web.Test.LogTable

  @doc "Starts to send the reports to `pid`. Returns the id for `detach/1`."
  @spec attach(pid()) :: reference()
  def attach(pid), do: LogTable.attach(__MODULE__, pid)

  @spec detach(reference()) :: :ok
  defdelegate detach(id), to: LogTable

  @doc """
  Marks `promise` as handled, as a combinator that does not wait for it.
  Returns `promise`. A test that reads the outcome with `Web.Promise.peek/1`
  only, and does not await the promise, uses it: thus a rejection of the
  promise has no report. Send the mark from the owner of the promise, or
  from a process that stops before the owner: then the mark comes before
  the stop of the owner.
  """
  @spec mark_handled(Web.Promise.t()) :: Web.Promise.t()
  def mark_handled(%Web.Promise{pid: pid} = promise) do
    if is_pid(pid), do: send(pid, :web_promise_handled)
    promise
  end

  @impl true
  def forward(%{meta: %{event: %{__struct__: module} = event} = meta}, pid, nil)
      when module in [Web.ErrorEvent, Web.PromiseRejectionEvent],
      do: send(pid, {:report, event, meta})

  def forward(_event, _pid, nil), do: :ok
end
