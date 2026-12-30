defmodule Web.CloseEvent do
  @moduledoc """
  The event of the close of a WebSocket connection, as `CloseEvent` of the
  WebSockets Standard.

  A `Web.WebSocket` gives this event to the listeners of `close`. The event
  has the fields of `Web.Event`, and the functions of `Web.Event` accept
  it, for example `Web.Event.current_target/1`. The other fields are the
  attributes of `CloseEvent`:

    * `was_clean` - `true` when the closing handshake was complete;
    * `code` - the status code of the close frame of the server. It is
      1005 for a close frame with no status code, and 1006 for a
      connection that closed with no close frame of the server;
    * `reason` - the reason of the close frame of the server.

  An event that a socket fires has `is_trusted: true`.

  ## Examples

      iex> event = Web.CloseEvent.new("close", was_clean: true, code: 1000, reason: "done")
      iex> {event.type, event.was_clean, event.code, event.reason}
      {"close", true, 1000, "done"}
  """

  alias Web.Internal.Bytes

  defstruct type: "close",
            was_clean: false,
            code: 0,
            reason: "",
            target: nil,
            current_target: nil,
            bubbles: false,
            cancelable: false,
            composed: false,
            is_trusted: false,
            time_stamp: 0.0,
            flags: nil

  @typedoc "An event of the close of a connection."
  @type t :: %__MODULE__{
          type: String.t(),
          was_clean: boolean(),
          code: 0..65_535,
          reason: String.t(),
          target: term(),
          current_target: term(),
          bubbles: boolean(),
          cancelable: boolean(),
          composed: boolean(),
          is_trusted: boolean(),
          time_stamp: float(),
          flags: :atomics.atomics_ref() | nil
        }

  @members [:was_clean, :code, :reason]

  @doc """
  Makes an event, as the constructor `new CloseEvent(type, eventInitDict)`.

  ## Options

  The members of `CloseEventInit`:

    * `:bubbles`, `:cancelable`, and `:composed` - the members of
      `EventInit`. The default is `false`;
    * `:was_clean` - the default is `false`;
    * `:code` - a number. The default is 0. It becomes an `unsigned
      short` as Web IDL specifies: the integer part, modulo 65536;
    * `:reason` - a string. The default is `""`. Bytes that are not UTF-8
      become U+FFFD, as for a `USVString`.

  Raises `Web.TypeError` for a code that is not a number, and for a reason
  that is not a string.

  ## Examples

      iex> event = Web.CloseEvent.new("close")
      iex> {event.was_clean, event.code, event.reason}
      {false, 0, ""}
  """
  @spec new(String.t() | atom(), keyword()) :: t()
  def new(type, opts \\ []) do
    opts = Keyword.take(opts, [:bubbles, :cancelable, :composed | @members])
    __new__(type, Keyword.merge(opts, code: code!(opts), reason: reason!(opts)))
  end

  # The conversion of Web IDL to an `unsigned short`.
  defp code!(opts) do
    case Keyword.get(opts, :code, 0) do
      code when is_integer(code) -> Integer.mod(code, 65_536)
      code when is_float(code) -> code |> trunc() |> Integer.mod(65_536)
      code -> raise Web.TypeError, "The code must be a number, got: #{inspect(code)}"
    end
  end

  defp reason!(opts) do
    case Keyword.get(opts, :reason, "") do
      reason when is_binary(reason) -> Bytes.usv_string(reason)
      reason -> raise Web.TypeError, "The reason must be a string, got: #{inspect(reason)}"
    end
  end

  @doc false
  # An event with the fields of a dispatch: the options of `new/2`, and
  # `:target` and `:current_target` (the default is the target).
  @spec __new__(String.t() | atom(), keyword()) :: t()
  def __new__(type, opts) do
    event = Web.Event.__new__(type, opts)

    %__MODULE__{
      type: event.type,
      was_clean: Keyword.get(opts, :was_clean, false) == true,
      code: Keyword.get(opts, :code, 0),
      reason: Keyword.get(opts, :reason, ""),
      target: event.target,
      current_target: event.current_target,
      bubbles: event.bubbles,
      cancelable: event.cancelable,
      composed: event.composed,
      time_stamp: event.time_stamp,
      flags: event.flags
    }
  end

  @doc false
  # An event that a socket fires, as "fire an event" of the DOM Standard:
  # `isTrusted` is true.
  @spec __create__(String.t() | atom(), keyword()) :: t()
  def __create__(type, opts), do: %{__new__(type, opts) | is_trusted: true}
end
