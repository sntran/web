defmodule Web.TypeError do
  @moduledoc """
  An exception for a value of a wrong type, as `TypeError` of ECMAScript.

  The functions of the library raise it, or reject with it, where a
  Standard throws a `TypeError`: for an argument of a wrong type, and for
  an operation that the Standard does not permit, such as a read of a
  stream that is locked.

  The field `cause` has the error that caused this one, if there is one, as
  the option `cause` of the constructor `TypeError(message, options)`. For
  example, a `Web.fetch/2` that fails rejects with a `Web.TypeError` whose
  cause is the network error.

  `raise Web.TypeError, "text"` gives the message. `raise Web.TypeError,
  message: "text", cause: error` gives the message and the cause.
  """
  defexception [:message, :cause]

  @typedoc "An exception with a message and an optional cause."
  @type t :: %__MODULE__{message: String.t(), cause: term()}

  @impl true
  def exception(message) when is_binary(message) do
    %__MODULE__{message: message}
  end

  def exception(opts) when is_list(opts) do
    %__MODULE__{message: Keyword.fetch!(opts, :message), cause: Keyword.get(opts, :cause)}
  end
end
