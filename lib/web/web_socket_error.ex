# credo:disable-for-this-file Credo.Check.Consistency.ExceptionNames
defmodule Web.WebSocketError do
  @moduledoc """
  An error with the close code and the reason of a WebSocket connection,
  as `WebSocketError` of the WebSockets Standard.

  The interface is in the pull request whatwg/websockets#48 of the
  Standard, with `Web.WebSocketStream`. The pull request is not merged:
  the interface can change.

  A `WebSocketError` is a `DOMException`: its fields are the fields of
  `Web.DOMException` (`name` is `"WebSocketError"`, and `code` is 0), and
  the attributes of `WebSocketError`:

    * `close_code` - the close code, or `nil`;
    * `reason` - the reason, a string.

  `Web.WebSocketStream` rejects its promise `closed` with this error when
  the connection did not close cleanly. A cancel of its readable side, or
  an abort of its writable side, with this error sends its close code and
  its reason to the server.

  ## Examples

      iex> error = Web.WebSocketError.new("done", close_code: 4000, reason: "bye")
      iex> {error.name, error.message, error.code, error.close_code, error.reason}
      {"WebSocketError", "done", 0, 4000, "bye"}

      iex> Web.WebSocketError.new("", reason: "bye").close_code
      1000

      iex> Web.WebSocketError.new("", close_code: 1001)
      ** (Web.DOMException) The close code must be 1000, or from 3000 to 4999: 1001
  """

  alias Web.Internal.WebSocket, as: Engine

  defexception name: "WebSocketError", message: "", code: 0, close_code: nil, reason: ""

  @typedoc """
  An error. The fields are the fields of `Web.DOMException`, and
  `close_code` and `reason`.
  """
  @type t :: %__MODULE__{
          name: String.t(),
          message: String.t(),
          code: 0,
          close_code: nil | 0..65_535,
          reason: String.t()
        }

  @doc """
  Makes an error, as the constructor `new WebSocketError(message, init)`.

  ## Options

  The members of `WebSocketCloseInfo`, as a keyword list or a map:

    * `:close_code` - an integer from 0 to 65535 (`[EnforceRange] unsigned
      short`). The default is `nil`. With a reason that is not empty, the
      default is 1000;
    * `:reason` - a string. The default is `""`. Bytes that are not UTF-8
      become U+FFFD, as for a `USVString`.

  Raises `Web.DOMException` with the name `InvalidAccessError` for a code
  that is not 1000 or from 3000 to 4999, and with the name `SyntaxError`
  for a reason of more than 123 bytes in UTF-8. Raises `Web.TypeError` for
  a code that is not an integer from 0 to 65535, and for a reason that is
  not a string.
  """
  @spec new(String.t(), keyword() | map()) :: t()
  def new(message \\ "", init \\ []) when is_binary(message) do
    {code, reason} = Engine.close_info!(init)
    __new__(message, close_code: code, reason: reason)
  end

  @impl true
  def exception(opts) when is_list(opts) do
    new(Keyword.get(opts, :message, ""), Keyword.take(opts, [:close_code, :reason]))
  end

  @doc false
  # An error of the socket: the code and the reason come from the
  # connection, with no check.
  @spec __new__(String.t(), keyword()) :: t()
  def __new__(message, opts \\ []) do
    %__MODULE__{
      message: message,
      close_code: Keyword.get(opts, :close_code),
      reason: Keyword.get(opts, :reason, "")
    }
  end
end
