defmodule Web.ErrorEvent do
  @moduledoc """
  The event of an exception that no code caught, as `ErrorEvent` of the
  HTML Standard.

  The steps "report an exception" make this event: `Web.report_error/2`,
  a listener of an event that raises, throws, or exits, and a callback of
  `Web.set_timeout/3` or `Web.set_interval/3` that fails. The event has the
  fields of `Web.Event`, and the functions of `Web.Event` accept it. The
  other fields are the attributes of `ErrorEvent`:

    * `message` - a text that tells the error;
    * `filename` - the file of the code where the error occurred, or `""`;
    * `lineno` - the line in that file, or 0;
    * `colno` - the column in that line, or 0. A stacktrace of Erlang has
      no column, thus an event of the library has 0;
    * `error` - the value that the code raised, threw, or gave to
      `Web.report_error/2`.

  ## Where the event goes

  A process of the library is a global object, but not an `EventTarget`.
  Thus the library has no event `error` on the global object, and no
  `onerror` property: the library writes the report to `Logger`, as the
  "suitable alternative mechanism" of the WinterTC Minimum Common API. The
  message has the level `:error` and the metadata:

    * `event` - the `Web.ErrorEvent`;
    * `crash_reason` - `{exception, stacktrace}` for an exception,
      `{{:nocatch, value}, stacktrace}` for a value that the code threw, or
      `{reason, stacktrace}` for an exit, as the crash reports of Erlang.
      The handlers of `Logger` use it to format the error.

  A host that runs a script language on the library can give its global
  object the event: the event then goes to the host and not to `Logger`.

  ## Examples

      iex> event = Web.ErrorEvent.new("error", message: "boom", lineno: 7, error: :boom)
      iex> {event.type, event.message, event.filename, event.lineno, event.colno, event.error}
      {"error", "boom", "", 7, 0, :boom}
  """

  alias Web.Internal.Bytes

  defstruct type: "error",
            message: "",
            filename: "",
            lineno: 0,
            colno: 0,
            error: nil,
            target: nil,
            current_target: nil,
            bubbles: false,
            cancelable: false,
            composed: false,
            is_trusted: false,
            time_stamp: 0.0,
            flags: nil

  @typedoc "An event of an error."
  @type t :: %__MODULE__{
          type: String.t(),
          message: String.t(),
          filename: String.t(),
          lineno: non_neg_integer(),
          colno: non_neg_integer(),
          error: term(),
          target: term(),
          current_target: term(),
          bubbles: boolean(),
          cancelable: boolean(),
          composed: boolean(),
          is_trusted: boolean(),
          time_stamp: float(),
          flags: :atomics.atomics_ref() | nil
        }

  @members [:message, :filename, :lineno, :colno, :error]

  @doc """
  Makes an event, as the constructor `new ErrorEvent(type, eventInitDict)`.

  ## Options

  The members of `ErrorEventInit`:

    * `:bubbles`, `:cancelable`, and `:composed` - the members of
      `EventInit`. The default is `false`;
    * `:message` - a string. The default is `""`;
    * `:filename` - a string. The default is `""`. Bytes that are not
      UTF-8 become U+FFFD, as for a `USVString`;
    * `:lineno` and `:colno` - numbers. The default is 0. Each becomes an
      `unsigned long` as Web IDL specifies: the integer part, modulo 2^32;
    * `:error` - each value. The default is `nil`.

  Raises `Web.TypeError` for a message or a file name that is not a
  string, and for a line or a column that is not a number.

  ## Examples

      iex> event = Web.ErrorEvent.new("error", lineno: -1, colno: 2.5)
      iex> {event.message, event.lineno, event.colno, event.error}
      {"", 4294967295, 2, nil}
  """
  @spec new(String.t() | atom(), keyword()) :: t()
  def new(type, opts \\ []) do
    opts = Keyword.take(opts, [:bubbles, :cancelable, :composed | @members])

    __new__(
      type,
      Keyword.merge(opts,
        message: string!(opts, :message),
        filename: opts |> string!(:filename) |> Bytes.usv_string(),
        lineno: unsigned_long!(opts, :lineno),
        colno: unsigned_long!(opts, :colno)
      )
    )
  end

  defp string!(opts, key) do
    case Keyword.get(opts, key, "") do
      value when is_binary(value) -> value
      value -> raise Web.TypeError, "The #{key} must be a string, got: #{inspect(value)}"
    end
  end

  # The conversion of Web IDL to an `unsigned long`.
  defp unsigned_long!(opts, key) do
    case Keyword.get(opts, key, 0) do
      value when is_integer(value) -> Integer.mod(value, 4_294_967_296)
      value when is_float(value) -> value |> trunc() |> Integer.mod(4_294_967_296)
      value -> raise Web.TypeError, "The #{key} must be a number, got: #{inspect(value)}"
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
      message: Keyword.get(opts, :message, ""),
      filename: Keyword.get(opts, :filename, ""),
      lineno: Keyword.get(opts, :lineno, 0),
      colno: Keyword.get(opts, :colno, 0),
      error: Keyword.get(opts, :error),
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
  # An event of the steps "report an exception", as "fire an event" of the
  # DOM Standard: `isTrusted` is true.
  @spec __create__(String.t() | atom(), keyword()) :: t()
  def __create__(type, opts), do: %{__new__(type, opts) | is_trusted: true}
end
