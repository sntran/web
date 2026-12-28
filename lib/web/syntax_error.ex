defmodule Web.SyntaxError do
  @moduledoc """
  An exception for text that cannot be parsed, as `SyntaxError` of
  ECMAScript.

  For example, `Web.Response.json/1` rejects with this exception when the
  body is not JSON. The field `cause` has the error of the parser.
  `Web.Uint8Array.from_base64/2` and `Web.Uint8Array.from_hex/1` raise it
  for text that is not valid base64 or hex.

  `raise Web.SyntaxError, "text"` gives the message. `raise
  Web.SyntaxError, message: "text", cause: error` gives the message and the
  cause.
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
