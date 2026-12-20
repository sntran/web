defmodule Web.Internal.QueuingStrategy do
  @moduledoc false

  # The queuing strategy of a stream, with the steps of the Streams Standard:
  # ExtractHighWaterMark, ExtractSizeAlgorithm, EnqueueValueWithSize,
  # DequeueValue, and the desired size.
  #
  # A strategy is the dictionary `QueuingStrategy` of the Standard: a map or
  # a keyword list with the keys `:high_water_mark` and `:size`. A struct is
  # a map: the structs of this library (`Web.CountQueuingStrategy` and
  # `Web.ByteLengthQueuingStrategy`) have these two fields, as the objects of
  # the Standard have the two attributes.
  #
  # The size algorithm is `:count`, `:byte_length`, or the function of the
  # user. The size functions of the two strategies of this library are
  # `:count` and `:byte_length`: the stream process calls them. The
  # process that enqueues or writes the chunk calls the function of the
  # user, as the Standard does: thus the function can call the stream.
  #
  # JavaScript adds the sizes as double-precision numbers. An integer above
  # 2^53 is not exact in a double. Thus a sum of integers changes to a float
  # at that limit, and the result is the same as in JavaScript.
  #
  # A double that is too large is Infinity. An Elixir float cannot be
  # Infinity: the atoms `:infinity`, `:neg_infinity`, and `:nan` are the
  # values `Infinity`, `-Infinity`, and `NaN`, as in
  # `Web.CountQueuingStrategy`. Thus a total above the range of a double is
  # `:infinity`, as [[queueTotalSize]] is in JavaScript, and the desired
  # size is then `:neg_infinity` (or `:nan` when the high water mark is
  # also Infinity).

  alias Web.RangeError
  alias Web.TypeError

  @exact_limit 9_007_199_254_740_992

  @type high_water_mark :: number() | :infinity
  @type size :: :count | :byte_length | (term() -> term())

  @doc false
  # The constructors of `Web.CountQueuingStrategy` and
  # `Web.ByteLengthQueuingStrategy`: the member `highWaterMark` of the
  # dictionary `QueuingStrategyInit`, an unrestricted double of WebIDL. The
  # member is required.
  @spec init!(term()) :: Web.CountQueuingStrategy.high_water_mark()
  def init!(init) when is_list(init) or is_map(init) do
    case get(init, :high_water_mark) do
      value when is_number(value) or value in [:infinity, :neg_infinity, :nan] ->
        value

      nil ->
        raise TypeError, "The dictionary QueuingStrategyInit needs the key :high_water_mark."

      value ->
        raise TypeError, "The high water mark must be a number, got: #{inspect(value)}"
    end
  end

  def init!(init) do
    raise TypeError,
          "The argument must be the dictionary QueuingStrategyInit, got: #{inspect(init)}"
  end

  @doc false
  # ExtractHighWaterMark and ExtractSizeAlgorithm. Returns
  # `{high_water_mark, size}`. Raises `Web.TypeError` for a size that is not
  # a function, and `Web.RangeError` for a high water mark that is NaN or
  # below zero.
  @spec extract!(term(), high_water_mark()) :: {high_water_mark(), size()}
  def extract!(nil, default_hwm), do: {default_hwm, :count}

  def extract!(strategy, default_hwm) when is_list(strategy) or is_map(strategy) do
    size = size!(get(strategy, :size))
    {high_water_mark!(get(strategy, :high_water_mark), default_hwm), size}
  end

  def extract!(strategy, _default_hwm) do
    raise TypeError, "Invalid queuing strategy: #{inspect(strategy)}"
  end

  # A list that is not a keyword list has no member.
  defp get(strategy, key) when is_list(strategy) do
    case List.keyfind(strategy, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp get(strategy, key), do: Map.get(strategy, key)

  # The size functions of the strategies of this library run in the stream
  # process.
  defp size!(nil), do: :count

  defp size!(size) when is_function(size, 1) do
    cond do
      size == (&Web.CountQueuingStrategy.__size__/1) -> :count
      size == (&Web.ByteLengthQueuingStrategy.__size__/1) -> :byte_length
      true -> size
    end
  end

  defp size!(size) do
    raise TypeError, "The size of a queuing strategy must be a function, got: #{inspect(size)}"
  end

  @doc false
  # ExtractHighWaterMark: NaN and a value below zero are not permitted.
  @spec high_water_mark!(term(), high_water_mark()) :: high_water_mark()
  def high_water_mark!(nil, default_hwm), do: default_hwm
  def high_water_mark!(:infinity, _default_hwm), do: :infinity

  def high_water_mark!(hwm, _default_hwm) when is_number(hwm) and hwm >= 0 do
    # An integer above the range of a double is Infinity.
    if double(hwm) == :infinity, do: :infinity, else: hwm
  end

  def high_water_mark!(hwm, _default_hwm) do
    raise RangeError, "Invalid high water mark: #{inspect(hwm)}"
  end

  @doc false
  # Calls the size algorithm. Returns `{:ok, size}` with a valid size, or
  # `{:error, reason}`: the value that the function raised or threw, or a
  # `Web.RangeError` for a size that is not valid (EnqueueValueWithSize).
  @spec chunk_size(size(), term()) :: {:ok, number()} | {:error, term()}
  def chunk_size(:count, _chunk), do: {:ok, 1}
  def chunk_size(size, chunk), do: size |> call(chunk) |> validate()

  @doc false
  # Calls the size algorithm, and gives the result with no check. A value
  # that the function raises or throws is `{:thrown, kind, value,
  # stacktrace}`.
  @spec call(size(), term()) :: {:ok, term()} | {:thrown, atom(), term(), list()}
  def call(:count, _chunk), do: {:ok, 1}
  def call(:byte_length, chunk), do: call(&Web.ByteLengthQueuingStrategy.__size__/1, chunk)

  def call(size, chunk) when is_function(size, 1) do
    {:ok, size.(chunk)}
  catch
    kind, value -> {:thrown, kind, value, __STACKTRACE__}
  end

  @doc false
  # The checks of EnqueueValueWithSize: a size must be a number that is not
  # below zero, and not infinity. The size is a double: an integer above the
  # range of a double is Infinity.
  @spec validate({:ok, term()} | {:thrown, atom(), term(), list()}) ::
          {:ok, number()} | {:error, term()}
  def validate({:ok, size} = result) when is_number(size) and size >= 0 do
    if double(size) == :infinity, do: validate({:ok, :infinity}), else: result
  end

  def validate({:ok, size}) do
    {:error, RangeError.exception("Invalid size of a chunk: #{inspect(size)}")}
  end

  def validate({:thrown, kind, value, stacktrace}) do
    {:error, Exception.normalize(kind, value, stacktrace)}
  end

  @doc false
  # The total size of a queue after a chunk of `size` is added. A total
  # above the range of a double is `:infinity`, and stays so.
  @spec add(number() | :infinity, number()) :: number() | :infinity
  def add(:infinity, _size), do: :infinity

  def add(total, size) when is_integer(total) and is_integer(size) do
    sum = total + size
    if abs(sum) <= @exact_limit, do: sum, else: double(sum)
  end

  def add(total, size) do
    total + size
  rescue
    ArithmeticError -> :infinity
  end

  # The double of a number: `:infinity` above the range of a double. The
  # operands of `add/2` are never so far below zero.
  defp double(number) when is_float(number), do: number

  defp double(number) do
    :erlang.float(number)
  rescue
    ArgumentError -> :infinity
  end

  @doc false
  # DequeueValue: the total size after a chunk of `size` is removed. A
  # rounding error can give a value below zero: the total is then zero.
  # Infinity minus a size is Infinity.
  @spec subtract(number() | :infinity, number()) :: number() | :infinity
  def subtract(:infinity, _size), do: :infinity

  def subtract(total, size) do
    result = add(total, -size)
    if result < 0, do: 0, else: result
  end

  @doc false
  # The desired size: the high water mark minus the total size.
  @spec desired(high_water_mark(), number() | :infinity) ::
          number() | :infinity | :neg_infinity | :nan
  def desired(:infinity, :infinity), do: :nan
  def desired(:infinity, _total), do: :infinity
  def desired(_hwm, :infinity), do: :neg_infinity
  def desired(hwm, total), do: add(hwm, -total)

  @doc false
  # Tells if a desired size is above zero.
  @spec positive?(number() | :infinity | :neg_infinity | :nan) :: boolean()
  def positive?(:infinity), do: true
  def positive?(desired) when is_number(desired), do: desired > 0
  def positive?(_neg_infinity_or_nan), do: false
end
