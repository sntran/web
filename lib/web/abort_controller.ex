defmodule Web.AbortController do
  @moduledoc """
  A controller of an abort signal, as `AbortController` of the DOM
  Standard.

  The field `signal` is the attribute `signal`: a `Web.AbortSignal`. Give
  the signal to an operation, for example to `Web.fetch/2` with the option
  `:signal`. `abort/2` aborts the signal, and the operation stops.

  A controller is a value, and belongs to no process. Its signal has a
  process only while something waits for the abort, for example a request of
  `Web.fetch/2` or a listener: see `Web.AbortSignal`. Thus a process that
  lives for a long time, such as a `GenServer` or a LiveView, can make a
  controller for each piece of work, and a controller that goes out of use
  leaves nothing. Only a process that has the controller can abort the
  signal: a process that has only the signal cannot.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> Web.AbortSignal.aborted?(controller.signal)
      false
      iex> Web.AbortController.abort(controller, :timeout)
      :ok
      iex> {Web.AbortSignal.aborted?(controller.signal), Web.AbortSignal.reason(controller.signal)}
      {true, :timeout}
  """

  alias Web.Internal.AbortStore

  defstruct [:signal, :key]

  @typedoc """
  A controller. The field `signal` is the signal of the controller. The
  field `key` is private: only a process with the controller can abort the
  signal.
  """
  @type t :: %__MODULE__{
          signal: Web.AbortSignal.t(),
          key: integer() | nil
        }

  @doc """
  Makes a controller with a new signal that is not aborted, as the
  constructor `new AbortController()`.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> match?(%Web.AbortController{signal: %Web.AbortSignal{}}, controller)
      true
      iex> Web.AbortController.abort(controller)
      :ok
  """
  def new do
    {flag, key} = AbortStore.new()
    %__MODULE__{signal: %Web.AbortSignal{ref: flag, kind: :flag}, key: key}
  end

  @doc """
  Aborts the signal of the controller, as `abort(reason)`. Returns `:ok`.
  With no reason, or with `nil` (`undefined`), the reason is a
  `Web.DOMException` with the name `AbortError`.

  The listeners of the event `abort` of the signal, and of the signals of
  `Web.AbortSignal.any/1` that depend on it, run in the calling process
  before this function returns, as the DOM Standard specifies. A second
  abort does nothing.

  ## Examples

      iex> controller = Web.AbortController.new()
      iex> Web.AbortController.abort(controller, :manual_cancel)
      :ok
  """
  def abort(%__MODULE__{} = controller, reason \\ nil) do
    Web.AbortSignal.__signal_abort__(controller, reason)
  end
end
