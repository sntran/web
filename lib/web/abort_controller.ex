defmodule Web.AbortController do
  @moduledoc """
  A controller of an abort signal, as `AbortController` of the DOM
  Standard.

  The field `signal` is the attribute `signal`: a `Web.AbortSignal`. Give
  the signal to an operation, for example to `Web.fetch/2` with the option
  `:signal`. `abort/2` aborts the signal, and the operation stops.

  The signal is a process. It stops after the abort, and when the process
  that made the controller stops and nothing uses the signal: see
  `Web.AbortSignal`. Only a process that has the controller can abort the
  signal: a process that has only the signal cannot.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> Web.AbortSignal.aborted?(controller.signal)
      false
      iex> Web.AbortController.abort(controller, :timeout)
      :ok
      iex> {Web.AbortSignal.aborted?(controller.signal), Web.AbortSignal.reason(controller.signal)}
      {true, :timeout}
      iex> Process.sleep(10)
      iex> Process.alive?(controller.signal.pid)
      false
  """

  defstruct [:signal, :key]

  @typedoc """
  A controller. The field `signal` is the signal of the controller. The
  field `key` is private: only a process with the controller can abort the
  signal.
  """
  @type t :: %__MODULE__{
          signal: Web.AbortSignal.t(),
          key: reference() | nil
        }

  @doc """
  Makes a controller with a new signal that is not aborted, as the
  constructor `new AbortController()`. The process of the signal belongs
  to the calling process.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> match?(%Web.AbortController{signal: %Web.AbortSignal{}}, controller)
      true
      iex> Web.AbortController.abort(controller)
      :ok
  """
  def new do
    {signal, key} = Web.AbortSignal.__new__()
    %__MODULE__{signal: signal, key: key}
  end

  @doc """
  Aborts the signal of the controller, as `abort(reason)`. Returns `:ok`.
  The default reason is a `Web.DOMException` with the name `AbortError`.

  The listeners of the event `abort` of the signal, and of the signals of
  `Web.AbortSignal.any/1` that depend on it, run in the calling process
  before this function returns, as the DOM Standard specifies. A second
  abort does nothing.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> Web.AbortController.abort(controller, :manual_cancel)
      :ok
  """
  def abort(%__MODULE__{} = controller, reason \\ Web.DOMException.abort_error()) do
    Web.AbortSignal.__signal_abort__(controller, reason)
  end
end
