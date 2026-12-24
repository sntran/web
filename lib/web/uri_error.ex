defmodule Web.URIError do
  @moduledoc """
  An exception for text that the URI functions cannot encode or decode, as
  `URIError` of ECMAScript.

  `Web.encode_uri/1`, `Web.encode_uri_component/1`, `Web.decode_uri/1`, and
  `Web.decode_uri_component/1` raise it.

  The field `cause` has the error that caused this one, if there is one, as
  the option `cause` of the constructor `URIError(message, options)`.

  `raise Web.URIError, "text"` gives the message. `raise Web.URIError,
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
