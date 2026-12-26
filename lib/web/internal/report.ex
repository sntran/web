defmodule Web.Internal.Report do
  @moduledoc false

  # The steps "report an exception" of the HTML Standard, and the report of
  # a rejected promise that no code handled ("notify about rejected
  # promises"). Each exception that the library catches in the code of a
  # user comes here: `Web.report_error/1`, a listener that fails (see
  # `Web.Internal.EventTarget.Dispatch` and `Web.Internal.EventTarget.Runner`),
  # a callback of a timer (see `Web.Internal.Timer`), and a task of an event
  # loop. Thus each report has one format.
  #
  # ## Where a report goes
  #
  # The report goes to the global object of the calling process. A process
  # of the library is a global object, but not an `EventTarget`. Thus with
  # no host, the report goes to `Logger`: the "suitable alternative
  # mechanism" of the WinterTC Minimum Common API. The message has the level
  # `:error`, and the metadata `event` (the event) and `crash_reason`.
  #
  # A host whose global object is an `EventTarget` gives the function
  # `fire` with its event loop (see `Web.Internal.EventLoop`):
  #
  #   * an exception fires `error` with `fire`, in the calling process,
  #     before the report returns, as the Standard does;
  #   * a rejection queues a task on the event loop. The task fires
  #     `unhandledrejection` with `fire`, in its own process. This is the
  #     task of the steps "notify about rejected promises".
  #
  # The global object has the flag "error reporting mode" of the Standard:
  # an exception of a listener of `error` goes to `Logger`, and does not
  # fire `error` again. The flag is in the process dictionary: the
  # listeners of `fire` run in the calling process.

  require Logger

  alias Web.ErrorEvent
  alias Web.Internal.EventLoop
  alias Web.PromiseRejectionEvent

  @reporting {__MODULE__, :reporting}

  @doc """
  The steps "report an exception" for a value that code raised, threw, or
  exited with: the arguments of a `catch kind, reason` and its stacktrace.
  `context` is the first line of the text of the log, and tells which code
  failed.
  """
  @spec exception(:error | :throw | :exit, term(), Exception.stacktrace(), String.t()) :: :ok
  def exception(kind, reason, stacktrace, context) do
    error = if kind == :error, do: Exception.normalize(:error, reason, stacktrace), else: reason
    report(kind, error, stacktrace, context)
  end

  @doc """
  The steps of `reportError(e)`: `value` is reported as an exception that
  no code caught. The location of the report is the first place of
  `stacktrace`. With `nil`, it is the caller.
  """
  @spec error(term(), Exception.stacktrace() | nil) :: :ok
  def error(value, stacktrace) do
    kind = if is_exception(value), do: :error, else: :throw
    report(kind, value, stacktrace || caller(), "Code reported an exception.")
  end

  defp caller do
    {:current_stacktrace, stacktrace} = Process.info(self(), :current_stacktrace)
    Enum.drop_while(stacktrace, &own_frame?/1)
  end

  # The frames of the report itself, and of `Web.report_error/2`.
  defp own_frame?({module, _function, _arity, _location}),
    do: module in [Process, __MODULE__, Web]

  defp report(kind, error, stacktrace, context) do
    {filename, lineno} = location(stacktrace)

    event =
      ErrorEvent.__create__("error",
        cancelable: true,
        message: message(kind, error, stacktrace),
        filename: filename,
        lineno: lineno,
        error: error
      )

    case fire() do
      nil ->
        text = context <> "\n" <> Exception.format(kind, error, stacktrace)
        log(text, event, crash_reason(kind, error, stacktrace))

      fire ->
        reporting(fn -> fire.(event) end)
    end

    :ok
  end

  # The function `fire` of the host, or `nil` when the global object of the
  # process is not an `EventTarget`, or is in error reporting mode.
  defp fire do
    case EventLoop.host() do
      {_loop, fire} when is_function(fire, 1) -> if Process.get(@reporting), do: nil, else: fire
      _none -> nil
    end
  end

  defp reporting(fun) do
    Process.put(@reporting, true)

    try do
      fun.()
    after
      Process.delete(@reporting)
    end
  end

  # The first frame with a file: a frame of a built-in function of Erlang
  # has no file. A stacktrace of Erlang has no column.
  defp location(stacktrace) do
    Enum.find_value(stacktrace, {"", 0}, fn frame ->
      with {_module, _function, _arity, location} <- frame,
           file when file != nil <- location[:file] do
        {to_string(file), Keyword.get(location, :line, 0)}
      else
        _no_file -> nil
      end
    end)
  end

  # The banner of Elixir, such as `(RuntimeError) boom`, with no `** `.
  defp message(kind, error, stacktrace) do
    kind |> Exception.format_banner(error, stacktrace) |> String.replace_prefix("** ", "")
  end

  # The form of `crash_reason` of the crash reports of Erlang.
  defp crash_reason(:throw, value, stacktrace), do: {{:nocatch, value}, stacktrace}
  defp crash_reason(_kind, reason, stacktrace), do: {reason, stacktrace}

  @doc """
  Reports a rejected promise that no code handled, for the global object
  of `host` (`nil` with no host). The process of the promise calls this
  when it stops: see `Web.Promise`.
  """
  @spec rejection(Web.Promise.t(), term(), EventLoop.host() | nil, Exception.stacktrace()) :: :ok
  def rejection(promise, reason, host, stacktrace \\ []) do
    event =
      PromiseRejectionEvent.__create__("unhandledrejection",
        cancelable: true,
        promise: promise,
        reason: reason
      )

    case host do
      {loop, fire} when is_function(fire, 1) ->
        EventLoop.task(loop, {__MODULE__, :fire_rejection, [host, event, Process.group_leader()]})

      _none ->
        text = "A promise rejected, and no code handled the rejection: " <> describe(reason)
        log(text <> stack_text(stacktrace), event, {reason, stacktrace})
    end
  end

  # The stacktrace of an exception in an executor or in a callback.
  defp stack_text([]), do: ""
  defp stack_text(stacktrace), do: "\n" <> Exception.format_stacktrace(stacktrace)

  @doc false
  # The task of the steps "notify about rejected promises", in the process
  # of the task: see `Web.Internal.EventLoop.run/1`.
  @spec fire_rejection(EventLoop.host(), PromiseRejectionEvent.t(), pid()) :: :ok
  def fire_rejection({_loop, fire} = host, event, leader) do
    true = Process.group_leader(self(), leader)
    :ok = EventLoop.enter(host)
    _not_canceled = fire.(event)
    :ok
  end

  defp describe(reason) do
    if is_exception(reason),
      do: message(:error, reason, []),
      else: inspect(reason)
  end

  # The metadata is for the handlers of `Logger`, such as an error tracker:
  # the application, not the library, sets the format of its console.
  defp log(text, event, crash_reason) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.error(text, event: event, crash_reason: crash_reason)
  end
end
