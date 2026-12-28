# credo:disable-for-this-file Credo.Check.Consistency.ExceptionNames
defmodule Web.QuotaExceededError do
  @moduledoc """
  An error for a request that is more than a quota, as
  `QuotaExceededError` of the Web IDL Standard.

  A `QuotaExceededError` is a `DOMException`: its fields are the fields of
  `Web.DOMException` (`name` is `"QuotaExceededError"`, and `code` is 22),
  and the attributes of `QuotaExceededError`:

    * `quota` - the quota, a number, or `nil`;
    * `requested` - the requested amount, a number, or `nil`.

  The Standard does not recommend the use of the code 22: use the name.
  The name `"QuotaExceededError"` of a `Web.DOMException` is an old form,
  and the Standard does not recommend it.

  `Web.Crypto.get_random_values/1` raises this error for an array of more
  than 65536 bytes. A structured clone keeps the fields `quota` and
  `requested`.

  ## Examples

      iex> error = Web.QuotaExceededError.new("Too large.", quota: 10, requested: 12)
      iex> {error.name, error.message, error.code, error.quota, error.requested}
      {"QuotaExceededError", "Too large.", 22, 10, 12}

      iex> error = Web.QuotaExceededError.new()
      iex> {error.message, error.quota, error.requested}
      {"", nil, nil}

      iex> Web.QuotaExceededError.new("", quota: 10, requested: 5)
      ** (Web.RangeError) The requested amount 5 must not be less than the quota 10.
  """

  defexception name: "QuotaExceededError", message: "", code: 22, quota: nil, requested: nil

  @typedoc """
  An error. The fields are the fields of `Web.DOMException`, and `quota`
  and `requested`.
  """
  @type t :: %__MODULE__{
          name: String.t(),
          message: String.t(),
          code: 22,
          quota: nil | number(),
          requested: nil | number()
        }

  @doc """
  Makes an error, as the constructor `new QuotaExceededError(message,
  options)`.

  ## Options

  The members of `QuotaExceededErrorOptions`, as a keyword list or a map:

    * `:quota` - a number. The default is `nil`;
    * `:requested` - a number. The default is `nil`.

  Raises `Web.RangeError` for a quota or a requested amount that is less
  than 0, and for a requested amount that is less than the quota. Raises
  `Web.TypeError` for a value that is not a number, and for options that
  are not a keyword list or a map.

  `raise Web.QuotaExceededError, message: "Too large.", quota: 10` makes
  the error with this function.
  """
  @spec new(String.t(), keyword() | map()) :: t()
  def new(message \\ "", options \\ []) when is_binary(message) do
    quota = options |> member(:quota) |> number!("quota")
    requested = options |> member(:requested) |> number!("requested")

    if quota != nil and quota < 0 do
      raise Web.RangeError, "The quota must not be less than 0, got: #{quota}"
    end

    if requested != nil and requested < 0 do
      raise Web.RangeError, "The requested amount must not be less than 0, got: #{requested}"
    end

    if quota != nil and requested != nil and requested < quota do
      raise Web.RangeError,
            "The requested amount #{requested} must not be less than the quota #{quota}."
    end

    %__MODULE__{message: message, quota: quota, requested: requested}
  end

  @impl true
  def exception(opts) when is_list(opts) do
    new(Keyword.get(opts, :message, ""), Keyword.take(opts, [:quota, :requested]))
  end

  defp member(options, key) when is_list(options), do: Keyword.get(options, key)
  defp member(options, key) when is_map(options), do: Map.get(options, key)

  defp member(options, _key) do
    raise Web.TypeError,
          "The options must be a keyword list or a map, got: #{inspect(options)}"
  end

  # Web IDL: a `double`. A number of Erlang is finite.
  defp number!(nil, _member), do: nil
  defp number!(value, _member) when is_number(value), do: value

  defp number!(value, member) do
    raise Web.TypeError, "The #{member} must be a number, got: #{inspect(value)}"
  end
end
