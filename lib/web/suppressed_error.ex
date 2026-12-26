defmodule Web.SuppressedError do
  @moduledoc """
  The error of a disposal that failed after a different error, as
  `SuppressedError` of ECMAScript.

  `Web.using/2` raises it when its block failed, and the disposal of the
  resource failed too. No error is lost:

    * `error` - the value that the disposal threw;
    * `suppressed` - the value that the block threw.

  A value is an exception, or the value of a `throw`, or the reason of an
  `exit`. When the disposals of nested `Web.using/2` blocks fail,
  `suppressed` is the `Web.SuppressedError` of the inner disposal.

  The library has no constructor `new SuppressedError(error, suppressed,
  message)`: only `Web.using/2` makes this error. The default message is
  `"An error was suppressed during disposal."`.
  """

  defexception [:error, :suppressed, message: "An error was suppressed during disposal."]

  @typedoc "An error with the value of the disposal and the value of the block."
  @type t :: %__MODULE__{error: term(), suppressed: term(), message: String.t()}
end
