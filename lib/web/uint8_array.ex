defmodule Web.Uint8Array do
  @moduledoc """
  A view of a part of a `Web.ArrayBuffer`, as `Uint8Array` of ECMAScript.

  A view is an immutable struct. A view does not copy the bytes of its
  buffer. `to_string/1` gives the bytes of the view as a binary. It raises
  `Web.TypeError` when the buffer is detached.

  ## Chunks of bytes

  Each stream of bytes of this library gives its chunks as `Web.Uint8Array`
  values, as the Web standards specify: the body of a request or a response,
  `Web.Blob.stream/1`, the readable side of a socket, of a compression
  stream, and of `Web.TextEncoderStream`, and a default read of a byte
  stream. Use `to_string/1` to get the binary of a chunk:

      iex> response = Web.Response.new("hello")
      iex> Enum.map(response.body, &to_string/1)
      ["hello"]

  To get all the bytes of a body, use the functions of the body:
  `Web.Response.text/1`, `Web.Response.bytes/1`, or
  `Web.Response.array_buffer/1`.

  Each consumer of bytes of this library accepts a binary, a
  `Web.Uint8Array`, or a `Web.ArrayBuffer`.

  ## Views of a resizable buffer

  A view of a resizable `Web.ArrayBuffer` with no length tracks the length
  of its buffer, as in ECMAScript 2024: its field `:byte_length` is `:auto`.
  A view with a length goes out of bounds when the buffer becomes shorter
  than the end of the view. Use `byte_length/1`, `byte_offset/1`, and
  `length/1`: a view that is out of bounds, or of a detached buffer, has
  the length 0 and the offset 0. `to_string/1` raises `Web.TypeError` for
  such a view.

      iex> buffer = Web.ArrayBuffer.new("abcd", max_byte_length: 8)
      iex> tracking = Web.Uint8Array.new(buffer, 1)
      iex> fixed = Web.Uint8Array.new(buffer, 1, 3)
      iex> _shorter = Web.ArrayBuffer.resize(buffer, 2)
      iex> {to_string(tracking), Web.Uint8Array.length(fixed)}
      {"b", 0}

  The consumers of the Web standards that WebIDL gives no
  `[AllowResizable]` refuse a view of a resizable buffer with
  `Web.TypeError`: `Web.ReadableByteStreamController.enqueue/2`, a read of
  `Web.ReadableStreamBYOBReader`,
  `Web.ReadableStreamBYOBRequest.respond_with_new_view/2`,
  `Web.TextEncoder.encode_into/3`, `Web.WebSocket.send/2`, and a write of
  `Web.WebSocketStream`.

  ## Examples

      iex> buffer = Web.ArrayBuffer.new("hello")
      iex> uint8 = Web.Uint8Array.new(buffer, 1, 3)
      iex> uint8.byte_length
      3
      iex> to_string(uint8)
      "ell"

  ## Base64 and hex

  The functions of ECMAScript 2026 ("Uint8Array to/from base64") convert
  between a view and a string: `to_base64/2`, `to_hex/1`, `from_base64/2`,
  `from_hex/1`, `set_from_base64/3`, and `set_from_hex/2`.

      iex> bytes = Web.Uint8Array.from("Hello World")
      iex> Web.Uint8Array.to_base64(bytes)
      "SGVsbG8gV29ybGQ="
      iex> Web.Uint8Array.to_hex(bytes)
      "48656c6c6f20576f726c64"
      iex> Web.Uint8Array.from_base64("SGVsbG8gV29ybGQ=") |> to_string()
      "Hello World"

  The base64 options are the members of the options of ECMAScript:

    * `:alphabet`: `"base64"` (the default) or `"base64url"`;
    * `:last_chunk_handling` (`lastChunkHandling`): `"loose"` (the
      default), `"strict"`, or `"stop-before-partial"`;
    * `:omit_padding` (`omitPadding`) of `to_base64/2`: a value other than
      `nil` and `false` removes the padding `=`.

  The options are a keyword list or a map. A function ignores each other
  member, as a dictionary of ECMAScript does. A value that is not valid
  raises `Web.TypeError`. A string that is not valid raises
  `Web.SyntaxError`. The base64 decoders allow ASCII whitespace at each
  position. The hex decoder allows no whitespace.

  A view is an immutable struct, thus `set_from_base64/3` and
  `set_from_hex/2` return the result of ECMAScript (`read` and `written`)
  together with a new view, as `Web.TextEncoder.encode_into/3` does.
  `read` counts the characters of the string. When the string is not
  valid, ECMAScript writes the bytes before the error and then throws:
  these functions raise, thus the caller keeps its view, with no new
  bytes.

  The new view has a new buffer: each of these functions copies all the
  bytes of the buffer, also when it writes few bytes. Thus a loop that
  writes small parts into one large buffer costs the size of the buffer for
  each part. To decode many parts, decode each part with `from_base64/2`
  or `from_hex/1`, and join the bytes of the parts one time at the end.
  """

  alias Web.ArrayBuffer
  alias Web.Internal.Base64
  alias Web.SyntaxError
  alias Web.TypeError

  @enforce_keys [:id, :buffer, :byte_offset, :byte_length]
  defstruct [:id, :buffer, :byte_offset, :byte_length]

  @typedoc """
  A view. The fields `buffer`, `byte_offset`, and `byte_length` are the
  attributes of ECMAScript; use `byte_offset/1` and `byte_length/1` for a
  view of a resizable buffer. The field `id` is private.
  """
  @type t :: %__MODULE__{
          id: reference() | nil,
          buffer: ArrayBuffer.t(),
          byte_offset: non_neg_integer(),
          byte_length: non_neg_integer() | :auto
        }

  @doc """
  Makes a view with no bytes, as `new Uint8Array()`.
  """
  @spec new() :: t()
  def new, do: new(0)

  @doc """
  Makes a view, as the constructor `Uint8Array` of ECMAScript. The first
  argument has one of these forms:

    * A `Web.ArrayBuffer`, as `new Uint8Array(buffer, byteOffset, length)`:
      the view starts at the byte `offset` of the buffer, and does not copy
      the bytes. With no length, the view goes to the end of the buffer.
      With no length, a view of a resizable buffer tracks the length of the
      buffer: see "Views of a resizable buffer" above.
    * An integer, as `new Uint8Array(length)`: a new buffer with that
      number of zero bytes.
    * A `Web.Uint8Array`, as `new Uint8Array(typedArray)`: a new buffer
      with a copy of the bytes of the view.
    * A list or a different enumerable of numbers, as
      `new Uint8Array(iterable)`: a new buffer with one byte for each
      number. The conversion is ToUint8 of ECMAScript: a float loses its
      fraction, and the byte is the number modulo 256.

  Only a buffer uses `offset` and `length`.

  Raises `Web.TypeError` for a detached buffer, for a view that is out of
  bounds, and for each other value. ECMAScript converts some of these
  values to a number, and this function does not: `new Uint8Array("hello")`
  has no bytes there. For the bytes of a binary, use `from/1`.

  Raises `Web.RangeError` for an offset or a length that is not a
  non-negative integer, or that goes out of the buffer. A new buffer has
  the limits of `Web.ArrayBuffer.new/1`.

  ## Examples

      iex> view = Web.Uint8Array.new(Web.ArrayBuffer.new("hello"), 1)
      iex> {view.byte_offset, to_string(view)}
      {1, "ello"}

      iex> random = Web.Crypto.get_random_values(Web.Uint8Array.new(12))
      iex> Web.Uint8Array.length(random)
      12

      iex> [1, 2, 255, 256, -1, 3.9] |> Web.Uint8Array.new() |> to_string()
      <<1, 2, 255, 0, 255, 3>>
  """
  @spec new(
          ArrayBuffer.t() | non_neg_integer() | t() | Enumerable.t(number()),
          non_neg_integer(),
          non_neg_integer() | nil
        ) :: t()
  def new(source, offset \\ 0, length \\ nil)

  def new(%ArrayBuffer{} = buffer, offset, length) do
    ensure_attached!(buffer)
    max_length = ArrayBuffer.byte_length(buffer)
    validate_offset!(offset, max_length)

    byte_length =
      if is_nil(length) and ArrayBuffer.resizable?(buffer),
        do: :auto,
        else: resolve_length(offset, length, max_length)

    build_view(buffer, offset, byte_length)
  end

  def new(length, _offset, _length) when is_integer(length),
    do: length |> ArrayBuffer.new() |> new()

  def new(%__MODULE__{} = view, _offset, _length), do: from(view)

  def new(numbers, _offset, _length) when is_list(numbers),
    do: numbers |> uint8s("") |> from()

  def new(source, _offset, _length) do
    if Enumerable.impl_for(source) do
      source |> Enum.to_list() |> new()
    else
      raise TypeError,
            "The source of a Uint8Array must be an ArrayBuffer, a length, a Uint8Array, or " <>
              "an enumerable of numbers, got: #{inspect(source)}. For the bytes of a binary, " <>
              "use Web.Uint8Array.from/1."
    end
  end

  # ToUint8 of ECMAScript for each number: its integer part, modulo 256. The
  # binary gets the last 8 bits of an integer.
  defp uint8s([number | rest], acc) when is_integer(number),
    do: uint8s(rest, <<acc::binary, number>>)

  defp uint8s([number | rest], acc) when is_float(number),
    do: uint8s(rest, <<acc::binary, trunc(number)>>)

  defp uint8s([], acc), do: acc

  defp uint8s([other | _rest], _acc) do
    raise TypeError, "An element of a Uint8Array must be a number, got: #{inspect(other)}"
  end

  @doc """
  Returns the length of the view in bytes, as the getter `byteLength`.

  A view that tracks the length of its buffer has the length of the buffer
  after its offset. A view that is out of bounds, or of a detached buffer,
  has the length 0.
  """
  @spec byte_length(t()) :: non_neg_integer()
  def byte_length(%__MODULE__{} = view) do
    case bounds(view) do
      {_offset, length} -> length
      :out_of_bounds -> 0
    end
  end

  @doc """
  Returns the offset of the view in its buffer, as the getter
  `byteOffset`. A view that is out of bounds, or of a detached buffer, has
  the offset 0.
  """
  @spec byte_offset(t()) :: non_neg_integer()
  def byte_offset(%__MODULE__{} = view) do
    case bounds(view) do
      {offset, _length} -> offset
      :out_of_bounds -> 0
    end
  end

  @doc """
  Returns the count of elements of the view, as the getter `length`. An
  element of a `Uint8Array` is one byte: see `bytes_per_element/0`.
  """
  @spec length(t()) :: non_neg_integer()
  def length(%__MODULE__{} = view), do: byte_length(view)

  # The offset and the length of the view now, or `:out_of_bounds`, as
  # IsTypedArrayOutOfBounds and TypedArrayLength of ECMAScript. A detached
  # buffer has the length 0: a view of it is out of bounds, or has the
  # offset 0 and the length 0, as the getters give for a view out of bounds.
  defp bounds(%__MODULE__{buffer: buffer, byte_offset: offset, byte_length: length}) do
    size = ArrayBuffer.byte_length(buffer)

    cond do
      length == :auto and offset <= size -> {offset, size - offset}
      is_integer(length) and offset + length <= size -> {offset, length}
      true -> :out_of_bounds
    end
  end

  @doc false
  # True when the view is out of the bounds of its buffer.
  @spec __out_of_bounds__(t()) :: boolean()
  def __out_of_bounds__(%__MODULE__{} = view), do: bounds(view) == :out_of_bounds

  @doc """
  The constant `Uint8Array.BYTES_PER_ELEMENT` of ECMAScript (1): the size
  of one element in bytes.

  ## Examples

      iex> Web.Uint8Array.bytes_per_element()
      1
  """
  @spec bytes_per_element() :: 1
  def bytes_per_element, do: 1

  @doc """
  Makes a `Uint8Array` with a new buffer that has the given bytes.

  The bytes are a binary, iodata, a `Web.ArrayBuffer`, or a
  `Web.Uint8Array`.

  ## Examples

      iex> bytes = Web.Uint8Array.from("hello")
      iex> {bytes.byte_length, to_string(bytes)}
      {5, "hello"}

      iex> Web.Uint8Array.from([104, "i"]) |> to_string()
      "hi"
  """
  @spec from(iodata() | ArrayBuffer.t() | t()) :: t()
  def from(bytes) when is_binary(bytes), do: bytes |> ArrayBuffer.new() |> new()
  def from(bytes) when is_list(bytes), do: bytes |> IO.iodata_to_binary() |> from()
  def from(%ArrayBuffer{} = buffer), do: buffer |> ArrayBuffer.data() |> from()
  def from(%__MODULE__{} = view), do: view |> to_binary() |> from()

  defp ensure_attached!(buffer) do
    if ArrayBuffer.detached?(buffer) do
      raise TypeError.exception("Cannot create a Uint8Array from a detached ArrayBuffer")
    end
  end

  defp validate_offset!(offset, max_length) do
    if is_integer(offset) and offset >= 0 and offset <= max_length do
      :ok
    else
      raise Web.RangeError, "The byte offset #{inspect(offset)} is out of the buffer"
    end
  end

  defp resolve_length(offset, nil, max_length), do: max_length - offset

  defp resolve_length(offset, length, max_length)
       when is_integer(length) and length >= 0 and offset + length <= max_length,
       do: length

  defp resolve_length(_offset, length, _max_length) do
    raise Web.RangeError, "The length #{inspect(length)} is out of the buffer"
  end

  defp build_view(buffer, offset, byte_length) do
    %__MODULE__{id: make_ref(), buffer: buffer, byte_offset: offset, byte_length: byte_length}
  end

  @doc """
  Returns the bytes of the view in base64, as
  `Uint8Array.prototype.toBase64()`.

  The options are `:alphabet` and `:omit_padding`: see "Base64 and hex"
  above. Raises `Web.TypeError` when the buffer is detached.

  ## Examples

      iex> view = Web.Uint8Array.from(<<199, 239>>)
      iex> Web.Uint8Array.to_base64(view)
      "x+8="
      iex> Web.Uint8Array.to_base64(view, alphabet: "base64url", omit_padding: true)
      "x-8"
  """
  @spec to_base64(t(), keyword() | map()) :: String.t()
  def to_base64(view, options \\ [])

  def to_base64(%__MODULE__{} = view, options) do
    options = options!(options)
    alphabet = alphabet!(options)
    padding = Map.get(options, :omit_padding) in [nil, false]
    bytes = to_binary(view)

    case alphabet do
      :base64 -> Base.encode64(bytes, padding: padding)
      :base64url -> Base.url_encode64(bytes, padding: padding)
    end
  end

  def to_base64(other, _options), do: not_a_view!(other)

  @doc """
  Returns the bytes of the view in lowercase hex, as
  `Uint8Array.prototype.toHex()`.

  Raises `Web.TypeError` when the buffer is detached.

  ## Examples

      iex> Web.Uint8Array.to_hex(Web.Uint8Array.from(<<6, 111, 255>>))
      "066fff"
  """
  @spec to_hex(t()) :: String.t()
  def to_hex(%__MODULE__{} = view), do: view |> to_binary() |> :binary.encode_hex(:lowercase)
  def to_hex(other), do: not_a_view!(other)

  @doc """
  Makes a `Uint8Array` from a base64 string, as `Uint8Array.fromBase64()`.

  The options are `:alphabet` and `:last_chunk_handling`: see "Base64 and
  hex" above. Raises `Web.SyntaxError` when the string is not valid
  base64.

  ## Examples

      iex> Web.Uint8Array.from_base64("Zm9vYg==") |> to_string()
      "foob"
      iex> Web.Uint8Array.from_base64("Zm9v\\nYg") |> to_string()
      "foob"
      iex> Web.Uint8Array.from_base64("Zm9vYg", last_chunk_handling: "stop-before-partial")
      ...> |> to_string()
      "foo"
  """
  @spec from_base64(String.t(), keyword() | map()) :: t()
  def from_base64(string, options \\ [])

  def from_base64(string, options) when is_binary(string) do
    options = options!(options)
    alphabet = alphabet!(options)
    handling = last_chunk_handling!(options)

    case Base64.decode(string, alphabet, handling) do
      {:ok, bytes} -> from(bytes)
      :error -> syntax_error!("base64")
    end
  end

  def from_base64(_string, _options), do: not_a_string!()

  @doc """
  Makes a `Uint8Array` from a hex string, as `Uint8Array.fromHex()`.

  The digits can be lowercase or uppercase. Raises `Web.SyntaxError` when
  the string is not valid hex, also for a string with an odd length.

  ## Examples

      iex> Web.Uint8Array.from_hex("666F6f") |> to_string()
      "foo"
  """
  @spec from_hex(String.t()) :: t()
  def from_hex(string) when is_binary(string) do
    case Base64.from_hex(string, :infinity) do
      {:ok, _read, bytes} -> from(bytes)
      :error -> syntax_error!("hex")
    end
  end

  def from_hex(_string), do: not_a_string!()

  @doc """
  Decodes a base64 string into the view, as
  `Uint8Array.prototype.setFromBase64()`.

  Returns `{%{read: read, written: written}, view}`: `read` is the count of
  characters that the function read, `written` is the count of bytes that
  it wrote, and `view` is the view with the new bytes. The bytes go to the
  start of the view. The function stops before a chunk that does not fit.

  The options are `:alphabet` and `:last_chunk_handling`: see "Base64 and
  hex" above. Raises `Web.TypeError` when the buffer is detached, and
  `Web.SyntaxError` when the string is not valid base64.

  ## Examples

      iex> view = Web.Uint8Array.new(Web.ArrayBuffer.new(4))
      iex> {result, view} = Web.Uint8Array.set_from_base64(view, "Zm9vYmFy")
      iex> result
      %{read: 4, written: 3}
      iex> to_string(view)
      <<"foo", 0>>
  """
  @spec set_from_base64(t(), String.t(), keyword() | map()) ::
          {%{read: non_neg_integer(), written: non_neg_integer()}, t()}
  def set_from_base64(view, string, options \\ [])

  def set_from_base64(%__MODULE__{} = view, string, options) when is_binary(string) do
    options = options!(options)
    alphabet = alphabet!(options)
    handling = last_chunk_handling!(options)
    length = writable_length!(view)

    case Base64.from_base64(string, alphabet, handling, length) do
      {:ok, read, bytes} -> write(view, read, IO.iodata_to_binary(bytes))
      :error -> syntax_error!("base64")
    end
  end

  def set_from_base64(%__MODULE__{}, _string, _options), do: not_a_string!()
  def set_from_base64(other, _string, _options), do: not_a_view!(other)

  @doc """
  Decodes a hex string into the view, as
  `Uint8Array.prototype.setFromHex()`.

  Returns `{%{read: read, written: written}, view}`, as
  `set_from_base64/3` does. Raises `Web.TypeError` when the buffer is
  detached, and `Web.SyntaxError` when the string is not valid hex.

  ## Examples

      iex> view = Web.Uint8Array.new(Web.ArrayBuffer.new(2))
      iex> {result, view} = Web.Uint8Array.set_from_hex(view, "aabbcc")
      iex> {result, to_string(view)}
      {%{read: 4, written: 2}, <<170, 187>>}
  """
  @spec set_from_hex(t(), String.t()) ::
          {%{read: non_neg_integer(), written: non_neg_integer()}, t()}
  def set_from_hex(%__MODULE__{} = view, string) when is_binary(string) do
    length = writable_length!(view)

    case Base64.from_hex(string, length) do
      {:ok, read, bytes} -> write(view, read, bytes)
      :error -> syntax_error!("hex")
    end
  end

  def set_from_hex(%__MODULE__{}, _string), do: not_a_string!()
  def set_from_hex(other, _string), do: not_a_view!(other)

  defp options!(options) when is_map(options), do: options

  defp options!(options) when is_list(options) do
    if Keyword.keyword?(options), do: Map.new(options), else: invalid_options!(options)
  end

  defp options!(options), do: invalid_options!(options)

  defp invalid_options!(options) do
    raise TypeError, "The options must be a keyword list or a map, got: #{inspect(options)}"
  end

  defp alphabet!(options) do
    case Map.get(options, :alphabet) do
      nil ->
        :base64

      "base64" ->
        :base64

      "base64url" ->
        :base64url

      other ->
        raise TypeError, ~s(The alphabet must be "base64" or "base64url", got: #{inspect(other)})
    end
  end

  defp last_chunk_handling!(options) do
    case Map.get(options, :last_chunk_handling) do
      nil ->
        :loose

      "loose" ->
        :loose

      "strict" ->
        :strict

      "stop-before-partial" ->
        :stop_before_partial

      other ->
        raise TypeError,
              ~s(The last chunk handling must be "loose", "strict", or "stop-before-partial", ) <>
                "got: #{inspect(other)}"
    end
  end

  # The count of bytes that a decoder can write into the view.
  defp writable_length!(%__MODULE__{buffer: buffer} = view) do
    ensure_attached!(buffer)

    case bounds(view) do
      {_offset, length} -> length
      :out_of_bounds -> out_of_bounds!()
    end
  end

  defp out_of_bounds! do
    raise TypeError, "The Uint8Array is out of the bounds of its ArrayBuffer"
  end

  defp write(view, read, <<>>), do: {%{read: read, written: 0}, view}

  defp write(%__MODULE__{buffer: buffer, byte_offset: offset} = view, read, bytes) do
    {%{read: read, written: byte_size(bytes)},
     %{view | buffer: ArrayBuffer.replace(buffer, offset, bytes)}}
  end

  defp not_a_view!(other) do
    raise TypeError, "The receiver must be a Uint8Array, got: #{inspect(other)}"
  end

  defp not_a_string!, do: raise(TypeError, "The input must be a string")

  @spec syntax_error!(String.t()) :: no_return()
  defp syntax_error!(encoding), do: raise(SyntaxError, "The string is not valid #{encoding}")

  @doc false
  @spec identity(t()) :: reference() | nil
  def identity(%__MODULE__{} = uint8_array), do: uint8_array.id

  @doc false
  # The bytes of the view. A caller of the library uses `to_string/1`: see
  # the implementation of `String.Chars`.
  @spec to_binary(t()) :: binary()
  def to_binary(%__MODULE__{buffer: %ArrayBuffer{id: {_flag, _max}} = buffer} = view) do
    data = ArrayBuffer.data(buffer)

    case view do
      %{byte_offset: offset, byte_length: :auto} when offset <= byte_size(data) ->
        binary_part(data, offset, byte_size(data) - offset)

      %{byte_offset: offset, byte_length: len}
      when is_integer(len) and offset + len <= byte_size(data) ->
        binary_part(data, offset, len)

      _out_of_bounds ->
        out_of_bounds!()
    end
  end

  def to_binary(%__MODULE__{buffer: buffer, byte_offset: offset, byte_length: len}) do
    data = ArrayBuffer.data(buffer)
    binary_part(data, offset, len)
  end
end

defimpl String.Chars, for: Web.Uint8Array do
  # The bytes of the view, as a binary. A detached buffer raises
  # `Web.TypeError`.
  def to_string(view), do: Web.Uint8Array.to_binary(view)
end

defimpl Inspect, for: Web.Uint8Array do
  import Inspect.Algebra

  # A short form, because each chunk of a stream of bytes is a view:
  # `#Web.Uint8Array<"hello">`. The usual limits of `inspect/2` apply to the
  # bytes.
  def inspect(%Web.Uint8Array{buffer: buffer} = view, opts) do
    bytes =
      cond do
        Web.ArrayBuffer.detached?(buffer) -> "detached"
        Web.Uint8Array.__out_of_bounds__(view) -> "out of bounds"
        true -> to_doc(Web.Uint8Array.to_binary(view), opts)
      end

    concat(["#Web.Uint8Array<", bytes, ">"])
  end
end
