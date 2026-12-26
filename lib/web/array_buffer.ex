defmodule Web.ArrayBuffer do
  @moduledoc """
  A sequence of bytes with a fixed length, or a resizable length, as
  `ArrayBuffer` of ECMAScript.

  A buffer is a struct around a binary. The BEAM shares a large binary
  between processes by reference, thus a buffer needs no table and no
  process, and the VM collects it as each other term.

  ## Detached buffers

  A buffer can be detached, as in ECMAScript. These operations detach a
  buffer:

    * `transfer/2` and `transfer_to_fixed_length/2`;
    * a transfer with `Web.structured_clone/2` or with a message port;
    * a read with `Web.ReadableStreamBYOBReader`.

  All the copies of the struct on the same node see the detached state. Use
  `to_string/1` and `byte_length/1` to read a buffer: `to_string/1` gives
  the bytes as a binary, and raises `Web.TypeError` for a detached buffer.
  The field `:data` of the struct does not show the detached state.

  The detached state is one flag in an `:atomics` array. The VM collects the
  flag together with the last copy of the struct. A struct that came from a
  different node has no flag on this node, and is never detached here.

  ## Resizable buffers

  `new/2` with the option `:max_byte_length` makes a resizable buffer, as
  `new ArrayBuffer(length, { maxByteLength })` of ECMAScript 2024.
  `resize/2` changes its length, from 0 to the maximum length. The buffer
  has only the bytes of its length: the maximum length is not allocated.
  `transfer/2` keeps the resizable state, and `transfer_to_fixed_length/2`
  makes a buffer with a fixed length.

  All the copies of the struct on the same node see the length of the last
  resize, as they see the detached state: the `:atomics` array of the
  buffer has the length. The bytes are in each copy. `resize/2` returns a
  struct with the bytes of the new length. A different copy reads its own
  bytes, cut to the current length, and zero bytes after the end of its own
  bytes:

      iex> buffer = Web.ArrayBuffer.new("abcd", max_byte_length: 8)
      iex> grown = Web.ArrayBuffer.resize(buffer, 6)
      iex> {Web.ArrayBuffer.byte_length(buffer), to_string(buffer), to_string(grown)}
      {6, <<"abcd", 0, 0>>, <<"abcd", 0, 0>>}
      iex> _shrunk = Web.ArrayBuffer.resize(grown, 2)
      iex> {to_string(buffer), to_string(grown)}
      {"ab", "ab"}

  Thus a copy that was made before a shrink and a grow has its old bytes
  between the two lengths. In ECMAScript these bytes are zeros: keep the
  struct that `resize/2` returns, and make new views from it.

  The fields `:data` and `:byte_length` of a resizable buffer are the bytes
  and the length of the copy. Use `to_string/1` and `byte_length/1`. A
  resizable struct that came from a different node has the length of its
  own bytes.

  ## The largest length

  A buffer with a length argument has zero bytes, and the VM allocates
  them at once: `new/1` and `new/2` with a length, `resize/2`, and
  `transfer/2` and `transfer_to_fixed_length/2` with a new length. The
  step CreateByteDataBlock of ECMAScript throws a `RangeError` when it
  cannot allocate the bytes. The VM cannot tell that before the
  allocation, and a failed allocation stops the node. Thus a length that
  is larger than the setting `config :web, max_array_buffer_length:
  bytes` raises `Web.RangeError`, and the buffer does not change. The
  default is 4294967296 (4 GiB). The setting is an integer from 0 to
  2^53 - 1. A buffer from a binary has no limit: the binary is in memory
  already. The maximum length of a resizable buffer is not allocated, and
  it has no limit but 2^53 - 1.

  ## Examples

      iex> buffer = Web.ArrayBuffer.new("hello")
      iex> moved = Web.ArrayBuffer.transfer(buffer)
      iex> {to_string(moved), Web.ArrayBuffer.detached?(buffer)}
      {"hello", true}
      iex> Web.ArrayBuffer.byte_length(buffer)
      0
  """

  alias Web.RangeError
  alias Web.TypeError

  @enforce_keys [:id, :data, :byte_length]
  defstruct [:id, :data, :byte_length]

  # The identity of a resizable buffer is its `:atomics` array and its
  # maximum length. The array has one slot: 0 when the buffer is detached,
  # else the length plus 1. A buffer with a fixed length has an array with
  # the detached flag.
  @typedoc """
  A buffer. The field `id` is private. Use `to_string/1` and
  `byte_length/1` to read the bytes and the length.
  """
  @type t :: %__MODULE__{
          id: reference() | {reference(), non_neg_integer()} | nil,
          data: binary(),
          byte_length: non_neg_integer()
        }

  @detached 1

  # The largest length that ToIndex of ECMAScript accepts.
  @max_index 2 ** 53 - 1

  @doc """
  Makes a buffer with a fixed length, as the constructor
  `new ArrayBuffer(length)`.

  The argument is a byte length: the buffer then has that number of zero
  bytes. The argument can also be a binary: the buffer then has these
  bytes. ECMAScript has no such argument.

  Raises `Web.RangeError` for an integer that is not from 0 to 2^53 - 1,
  as ECMAScript specifies, and `Web.TypeError` for each other value.
  Raises `Web.RangeError` for a length that is larger than the setting
  `:max_array_buffer_length`: see "The largest length".

  ## Examples

      iex> buffer = Web.ArrayBuffer.new("hello")
      iex> {to_string(buffer), Web.ArrayBuffer.byte_length(buffer)}
      {"hello", 5}

      iex> buffer = Web.ArrayBuffer.new(4)
      iex> {to_string(buffer), Web.ArrayBuffer.byte_length(buffer)}
      {<<0, 0, 0, 0>>, 4}
  """
  @spec new(binary() | non_neg_integer()) :: t()
  def new(data) when is_binary(data) do
    %__MODULE__{id: new_flag(), data: data, byte_length: byte_size(data)}
  end

  def new(byte_length) when is_integer(byte_length) do
    new(zeros!(index!(byte_length, "byte length")))
  end

  def new(other), do: invalid_input!(other)

  @doc """
  Makes a buffer from a binary or a byte length, with the options of
  `new ArrayBuffer(length, options)`. The options are a keyword list or a
  map.

  The option `:max_byte_length` (`maxByteLength`) makes a resizable buffer
  with that maximum length. With no option, or `nil`, the buffer has a
  fixed length, as with `new/1`.

  Raises `Web.RangeError` when the length is larger than the maximum
  length, and when the maximum length is negative or above 2^53 - 1. A
  length that is larger than the setting `:max_array_buffer_length` also
  raises `Web.RangeError`: see "The largest length".
  Raises `Web.TypeError` for a maximum length that is not an integer, and
  for options that are not a keyword list or a map. A first argument that
  is not valid raises as for `new/1`.

  ## Examples

      iex> buffer = Web.ArrayBuffer.new(2, max_byte_length: 16)
      iex> {Web.ArrayBuffer.resizable?(buffer), Web.ArrayBuffer.max_byte_length(buffer)}
      {true, 16}
  """
  @spec new(binary() | non_neg_integer(), keyword() | map()) :: t()
  def new(data, options) when is_binary(data) or is_integer(data) do
    # ToIndex(length) comes before the options, as in ECMAScript.
    length = if is_binary(data), do: byte_size(data), else: index!(data, "byte length")

    case max_byte_length_option!(options) do
      nil ->
        new(data)

      # The check comes before the allocation of the bytes.
      max when length > max ->
        raise RangeError, "The length #{length} is larger than the maximum length #{max}."

      max when is_binary(data) ->
        resizable(data, max)

      max ->
        resizable(zeros!(data), max)
    end
  end

  def new(other, _options), do: invalid_input!(other)

  # Each argument that is not a binary or an integer. The error is the
  # same for `new/1` and `new/2`.
  @spec invalid_input!(term()) :: no_return()
  defp invalid_input!(other) do
    raise TypeError,
          "ArrayBuffer input must be a binary or a byte length, got: #{inspect(other)}"
  end

  defp max_byte_length_option!(options) when is_list(options) or is_map(options) do
    if is_list(options) and not Keyword.keyword?(options) do
      raise TypeError, "The options must be a keyword list or a map, got: #{inspect(options)}"
    end

    case options |> Map.new() |> Map.get(:max_byte_length) do
      nil -> nil
      max -> index!(max, "maximum length")
    end
  end

  defp max_byte_length_option!(options) do
    raise TypeError, "The options must be a keyword list or a map, got: #{inspect(options)}"
  end

  defp resizable(data, max) do
    flag = :atomics.new(1, signed: false)
    :ok = :atomics.put(flag, 1, byte_size(data) + 1)
    %__MODULE__{id: {flag, max}, data: data, byte_length: byte_size(data)}
  end

  # The steps CreateByteDataBlock of ECMAScript: `length` zero bytes. See
  # "The largest length".
  defp zeros!(length) do
    if too_large?(length), do: raise(too_large_error(length))
    :binary.copy(<<0>>, length)
  end

  defp too_large?(length), do: length > Web.Application.max_array_buffer_length()

  defp too_large_error(length) do
    RangeError.exception(
      "The length #{length} is larger than the largest length of an ArrayBuffer, " <>
        "#{Web.Application.max_array_buffer_length()} (the setting :max_array_buffer_length)."
    )
  end

  # The steps ToIndex of ECMAScript, for an Elixir integer.
  defp index!(value, _name) when is_integer(value) and value in 0..@max_index, do: value

  defp index!(value, name) when is_integer(value),
    do: raise(RangeError, "The #{name} must be from 0 to 2^53 - 1, got: #{value}")

  defp index!(value, name),
    do: raise(TypeError, "The #{name} must be an integer, got: #{inspect(value)}")

  @doc """
  Returns `true` if the buffer is resizable, as the getter `resizable`.
  """
  @spec resizable?(t()) :: boolean()
  def resizable?(%__MODULE__{id: id}), do: is_tuple(id)

  @doc """
  Returns the maximum length of the buffer, as the getter `maxByteLength`.

  A buffer with a fixed length has its length. A detached buffer has 0.
  """
  @spec max_byte_length(t()) :: non_neg_integer()
  def max_byte_length(%__MODULE__{id: {_flag, max}} = buffer) do
    if detached?(buffer), do: 0, else: max
  end

  def max_byte_length(%__MODULE__{} = buffer), do: byte_length(buffer)

  @doc """
  Changes the length of a resizable buffer, as `resize(newLength)`, and
  returns the buffer with the bytes of the new length. New bytes are zeros.

  Each copy of the struct on the node sees the new length: see "Resizable
  buffers" above.

  Raises `Web.TypeError` for a buffer with a fixed length and for a
  detached buffer. Raises `Web.RangeError` when `new_length` is negative,
  or larger than the maximum length, or larger than the setting
  `:max_array_buffer_length` (see "The largest length").

  ## Examples

      iex> buffer = Web.ArrayBuffer.new("hi", max_byte_length: 4)
      iex> buffer |> Web.ArrayBuffer.resize(3) |> to_string()
      <<"hi", 0>>
  """
  @spec resize(t(), non_neg_integer()) :: t()
  def resize(%__MODULE__{id: {flag, max}} = buffer, new_length) do
    new_length = index!(new_length, "length")

    # The sequence of the checks of ECMAScript: the detached state, the
    # maximum length, then the allocation (CreateByteDataBlock).
    cond do
      new_length <= max and not too_large?(new_length) ->
        swap_length(buffer, flag, buffer.byte_length, new_length)

      detached?(buffer) ->
        raise TypeError.exception("Cannot resize a detached ArrayBuffer")

      new_length > max ->
        raise RangeError, "The length #{new_length} is larger than the maximum length #{max}."

      true ->
        raise too_large_error(new_length)
    end
  end

  def resize(%__MODULE__{}, _new_length) do
    raise TypeError.exception("Cannot resize an ArrayBuffer with a fixed length")
  end

  # A different process can resize or detach the buffer at the same time:
  # the length changes only when it is `length`. The first try uses the
  # length of this copy. When a different copy changed the length, the
  # next try uses the length that the array has.
  defp swap_length(buffer, flag, length, new_length) do
    case exchange(flag, length + 1, new_length + 1) do
      :ok ->
        %{buffer | data: buffer.data |> fit(length) |> fit(new_length), byte_length: new_length}

      :foreign ->
        %{buffer | data: fit(buffer.data, new_length), byte_length: new_length}

      0 ->
        raise TypeError.exception("Cannot resize a detached ArrayBuffer")

      value ->
        swap_length(buffer, flag, value - 1, new_length)
    end
  end

  defp exchange(flag, expected, desired) do
    :atomics.compare_exchange(flag, 1, expected, desired)
  rescue
    # The struct came from a different node. Its array is not on this node.
    ArgumentError -> :foreign
  end

  # The length of a resizable buffer, or `:detached`. A struct that came
  # from a different node has no array on this node: `:foreign`.
  defp read_length(flag) do
    case :atomics.get(flag, 1) do
      0 -> :detached
      value -> value - 1
    end
  rescue
    ArgumentError -> :foreign
  end

  # The bytes of a copy of a resizable buffer at the current length.
  defp current(%__MODULE__{id: {flag, _max}, data: data}) do
    case read_length(flag) do
      :foreign -> {:ok, data}
      :detached -> :detached
      length -> {:ok, fit(data, length)}
    end
  end

  @doc false
  # The bytes of the buffer. Raises `Web.TypeError` when the buffer is
  # detached. A caller of the library uses `to_string/1`: see the
  # implementation of `String.Chars`.
  @spec data(t()) :: binary()
  def data(%__MODULE__{id: id} = buffer) when not is_tuple(id) do
    if detached?(buffer) do
      raise TypeError.exception("Cannot access a detached ArrayBuffer")
    else
      buffer.data
    end
  end

  def data(%__MODULE__{} = buffer) do
    case current(buffer) do
      {:ok, bytes} -> bytes
      :detached -> raise TypeError.exception("Cannot access a detached ArrayBuffer")
    end
  end

  @doc """
  Returns the length of the buffer in bytes, as the getter `byteLength`. A
  detached buffer has the length 0.
  """
  @spec byte_length(t()) :: non_neg_integer()
  def byte_length(%__MODULE__{id: id} = buffer) when not is_tuple(id) do
    if detached?(buffer), do: 0, else: buffer.byte_length
  end

  def byte_length(%__MODULE__{id: {flag, _max}} = buffer) do
    case read_length(flag) do
      :foreign -> byte_size(buffer.data)
      :detached -> 0
      length -> length
    end
  end

  @doc """
  Returns `true` if the buffer is detached, as the getter `detached`.
  """
  @spec detached?(t()) :: boolean()
  def detached?(%__MODULE__{id: id}) when is_reference(id) do
    :atomics.get(id, 1) == @detached
  rescue
    # The struct came from a different node. Its flag is not on this node.
    ArgumentError -> false
  end

  def detached?(%__MODULE__{id: {flag, _max}}), do: read_length(flag) == :detached
  def detached?(%__MODULE__{}), do: false

  @doc false
  # Detaches the buffer and returns it with no bytes. All the copies of the
  # struct on this node become detached. In ECMAScript, only `transfer()`
  # and a transfer of `structuredClone()` or of a message detach a buffer.
  @spec detach(t()) :: t()
  def detach(%__MODULE__{id: id} = buffer) do
    case id do
      {flag, _max} -> set_flag(flag, 0)
      flag when is_reference(flag) -> set_flag(flag, @detached)
      nil -> :ok
    end

    %{buffer | data: <<>>, byte_length: 0}
  end

  @doc """
  Moves the bytes to a new buffer and detaches this buffer, as
  `ArrayBuffer.prototype.transfer()` of ECMAScript.

  With `new_length`, the new buffer has that length: the bytes are cut, or
  zero bytes are added. A resizable buffer gives a resizable buffer with
  the same maximum length.

  The checks come in the sequence of ECMAScript, and the buffer stays
  attached when a check fails:

    1. ToIndex: `Web.RangeError` for an integer `new_length` that is not
       from 0 to 2^53 - 1, and `Web.TypeError` for a `new_length` that is
       not `nil` or an integer;
    2. `Web.TypeError` when the buffer is detached;
    3. `Web.RangeError` when `new_length` is larger than the maximum length
       of a resizable buffer, or larger than the setting
       `:max_array_buffer_length` (see "The largest length").

  ## Examples

      iex> buffer = Web.ArrayBuffer.new("hello")
      iex> to_string(Web.ArrayBuffer.transfer(buffer, 2))
      "he"

      iex> buffer = Web.ArrayBuffer.new("hi")
      iex> to_string(Web.ArrayBuffer.transfer(buffer, 4))
      <<"hi", 0, 0>>
  """
  @spec transfer(t(), non_neg_integer() | nil) :: t()
  def transfer(buffer, new_length \\ nil)

  def transfer(%__MODULE__{id: {_flag, max}} = buffer, new_length) do
    buffer |> copy_and_detach(new_length, max) |> resizable(max)
  end

  def transfer(%__MODULE__{} = buffer, new_length) do
    buffer |> copy_and_detach(new_length, nil) |> new()
  end

  @doc """
  Moves the bytes to a new buffer with a fixed length, and detaches this
  buffer, as `ArrayBuffer.prototype.transferToFixedLength()` of
  ECMAScript 2024.

  With `new_length`, the new buffer has that length, as with `transfer/2`.
  The checks and the errors are those of `transfer/2`, with no maximum
  length.

  ## Examples

      iex> buffer = Web.ArrayBuffer.new("hello", max_byte_length: 8)
      iex> moved = Web.ArrayBuffer.transfer_to_fixed_length(buffer)
      iex> {to_string(moved), Web.ArrayBuffer.resizable?(moved)}
      {"hello", false}
  """
  @spec transfer_to_fixed_length(t(), non_neg_integer() | nil) :: t()
  def transfer_to_fixed_length(buffer, new_length \\ nil)

  def transfer_to_fixed_length(%__MODULE__{} = buffer, new_length) do
    buffer |> copy_and_detach(new_length, nil) |> new()
  end

  # The steps ArrayBufferCopyAndDetach: ToIndex of the new length, the
  # checks, then the copy. The buffer stays attached when the new length is
  # larger than the maximum length `max` of the new buffer, or than the
  # setting `:max_array_buffer_length`.
  defp copy_and_detach(buffer, new_length, max) do
    new_length = if new_length == nil, do: nil, else: index!(new_length, "new length")

    cond do
      detached?(buffer) ->
        raise TypeError.exception("Cannot transfer a detached ArrayBuffer")

      is_integer(max) and is_integer(new_length) and new_length > max ->
        raise RangeError, "The length #{new_length} is larger than the maximum length #{max}."

      is_integer(new_length) and too_large?(new_length) ->
        raise too_large_error(new_length)

      true ->
        bytes = fit(data(buffer), new_length)
        _detached = detach(buffer)
        bytes
    end
  end

  @doc false
  # Returns the buffer with `chunk` at the byte offset. The length of the
  # buffer does not change. Only the one holder of a buffer can use this
  # function, because the result has the same identity.
  @spec replace(t(), non_neg_integer(), binary()) :: t()
  def replace(%__MODULE__{id: {_flag, _max}} = buffer, offset, chunk) do
    # A copy of a resizable buffer has the bytes of the current length
    # first. A detached copy keeps its own bytes, as a fixed buffer does.
    data =
      case current(buffer) do
        {:ok, bytes} -> bytes
        :detached -> buffer.data
      end

    replace(%__MODULE__{id: nil, data: data, byte_length: byte_size(data)}, offset, chunk)
    |> Map.put(:id, buffer.id)
  end

  def replace(%__MODULE__{data: data} = buffer, offset, chunk)
      when is_integer(offset) and offset >= 0 and is_binary(chunk) and
             offset + byte_size(chunk) <= byte_size(data) do
    case {offset, byte_size(chunk) == byte_size(data)} do
      # The chunk is the full buffer. No copy is necessary.
      {0, true} ->
        %{buffer | data: chunk}

      _other ->
        tail_start = offset + byte_size(chunk)
        tail = binary_part(data, tail_start, byte_size(data) - tail_start)
        %{buffer | data: IO.iodata_to_binary([binary_part(data, 0, offset), chunk, tail])}
    end
  end

  @doc false
  @spec identity(t()) :: reference() | nil
  def identity(%__MODULE__{} = buffer), do: buffer.id

  # A new `:atomics` array has the value 0 in each slot: the buffer is attached.
  defp new_flag, do: :atomics.new(1, signed: false)

  defp set_flag(flag, value) do
    :atomics.put(flag, 1, value)
  rescue
    # The struct came from a different node. Its flag is not on this node.
    ArgumentError -> :ok
  end

  # The bytes cut to `length`, or with zero bytes after them.
  defp fit(data, nil), do: data
  defp fit(data, length) when length == byte_size(data), do: data
  defp fit(data, length) when length < byte_size(data), do: binary_part(data, 0, length)
  defp fit(data, length), do: data <> :binary.copy(<<0>>, length - byte_size(data))
end

defimpl String.Chars, for: Web.ArrayBuffer do
  # The bytes of the buffer, as a binary. A detached buffer raises
  # `Web.TypeError`.
  def to_string(buffer), do: Web.ArrayBuffer.data(buffer)
end
