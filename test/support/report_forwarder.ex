defmodule Web.Test.ReportForwarder do
  @moduledoc false

  # A handler of `:logger` that sends the reports of `Web.report_error/1`
  # and of the rejections that no code handled to the test processes that
  # attach, as `{:report, event, metadata}`. A report is a log message with
  # the metadata `event`, a `Web.ErrorEvent` or a `Web.PromiseRejectionEvent`.
  #
  # The handler sends each report of each process: the tests run at the
  # same time, thus a test matches a value that only it makes, such as a
  # reference in the error.
  #
  # `test/test_helper.exs` adds the handler one time, before the tests
  # start. The server of `:logger` can lose a handler that one process adds
  # while a different process removes a handler: thus a test does not add
  # or remove a handler, it adds its process to a table.

  @table __MODULE__

  @doc "Adds the handler and its table. The process of the call keeps the table."
  @spec start() :: :ok
  def start do
    @table = :ets.new(@table, [:named_table, :public, :set])
    :logger.add_handler(__MODULE__, __MODULE__, %{level: :all})
  end

  @doc "Starts to send the reports to `pid`. Returns the id for `detach/1`."
  @spec attach(pid()) :: pid()
  def attach(pid) do
    true = :ets.insert(@table, {pid})
    pid
  end

  @spec detach(pid()) :: :ok
  def detach(pid) do
    true = :ets.delete(@table, pid)
    :ok
  end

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

  # The callback of the handler.
  def log(%{meta: %{event: %{__struct__: module} = event} = meta}, _config)
      when module in [Web.ErrorEvent, Web.PromiseRejectionEvent] do
    for {pid} <- :ets.tab2list(@table), do: send(pid, {:report, event, meta})
    :ok
  end

  def log(_event, _config), do: :ok
end
