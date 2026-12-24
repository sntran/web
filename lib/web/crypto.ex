defmodule Web.Crypto do
  @moduledoc """
  Random values and the operations of the Web Cryptography API, as the
  global `crypto` and its interface `Crypto`.

  `get_random_values/1` and `random_uuid/1` use the random generator of
  OpenSSL (`:crypto.strong_rand_bytes/1`): the values of
  `get_random_values/1` are good for keys. `subtle/0` gives
  `%Web.SubtleCrypto{}`: the functions of `Web.SubtleCrypto` do the
  operations.

      iex> view = Web.Crypto.get_random_values(Web.Uint8Array.new(16))
      iex> view.byte_length
      16
      iex> uuid = Web.Crypto.random_uuid()
      iex> String.match?(uuid, ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
      true
      iex> Web.Crypto.subtle()
      %Web.SubtleCrypto{}
  """

  alias Web.ArrayBuffer
  alias Web.DOMException
  alias Web.Internal.UUIDTime
  alias Web.QuotaExceededError
  alias Web.RangeError
  alias Web.TypeError
  alias Web.Uint8Array

  defstruct []

  @typedoc "The object `crypto`."
  @type t :: %__MODULE__{}

  # The limit of `getRandomValues()`, in bytes.
  @quota 65_536

  @doc """
  Fills `view` with random bytes and returns it, as `getRandomValues()`.

  A struct of Elixir cannot change: the result is `view` with the new bytes
  in its buffer. The buffer keeps its identity, as with
  `Web.TextEncoder.encode_into/3`. A view of a detached buffer has no
  bytes: the result is `view`.

  Raises a `Web.TypeError` when `view` is a view of a resizable buffer: the
  conversion of WebIDL refuses it, because the argument has no
  `[AllowResizable]`.

  Raises a `Web.DOMException` with the name `TypeMismatchError` when
  `view` is not a `Web.Uint8Array`: the Standard accepts only an array of
  integers.

  Raises a `Web.QuotaExceededError` when `view` has more than 65536 bytes.
  The Standard gives no quota and no requested amount to this error: the
  fields `quota` and `requested` are `nil`.

  ## Examples

      iex> view = Web.Uint8Array.new(Web.ArrayBuffer.new(8), 2, 4)
      iex> view = Web.Crypto.get_random_values(view)
      iex> <<0, 0, _random::binary-size(4), 0, 0>> = to_string(view.buffer)
      iex> view.byte_length
      4
  """
  @spec get_random_values(Uint8Array.t()) :: Uint8Array.t()
  def get_random_values(%Uint8Array{buffer: buffer} = view) do
    cond do
      ArrayBuffer.resizable?(buffer) ->
        raise TypeError, "The view cannot be a view of a resizable Web.ArrayBuffer."

      ArrayBuffer.detached?(buffer) ->
        view

      view.byte_length > @quota ->
        raise QuotaExceededError,
          message: "The view has #{view.byte_length} bytes: the limit is #{@quota} bytes."

      true ->
        bytes = :crypto.strong_rand_bytes(view.byte_length)
        %{view | buffer: ArrayBuffer.replace(buffer, view.byte_offset, bytes)}
    end
  end

  def get_random_values(_view) do
    raise DOMException,
      name: "TypeMismatchError",
      message: "The view must be an array of integers: a Web.Uint8Array."
  end

  @doc """
  Returns a new UUID (RFC 9562), as `randomUUID()`: 36 characters in lower
  case.

  ## Options

    * `:version` - the version of the UUID: 4 or 7. The default, or `nil`, is
      4, which is the version of the Web Cryptography API.

  Version 4 has 122 random bits.

  Version 7 has the time of the system in its first 48 bits, in milliseconds
  since the Unix epoch, then 12 bits of the fraction of the millisecond, and
  62 random bits. This is the method 3 of RFC 9562, section 6.2. Each value
  of a node is larger than all the values before it, also in the same
  millisecond, in different processes, and after the time of the system
  moved back. Thus the values sort by the sequence of their calls, which is
  good for the key of a table of a database. Two nodes have no common
  sequence, only the time of their systems. Each reader of the value sees its
  time: use version 4 when the time is private.

  The Web Cryptography API does not have version 7 yet: it is a proposal
  (issue 561 of the API), which has the name `randomUUIDv7()` at this time.
  The option keeps one function for all the versions. The proposal does not
  specify the sequence in one millisecond.

  Raises `Web.RangeError` for a different version, and `Web.TypeError` for
  options that are not a keyword list or a map.

  ## Examples

      iex> uuid = Web.Crypto.random_uuid()
      iex> {String.length(uuid), String.at(uuid, 14)}
      {36, "4"}

      iex> uuid = Web.Crypto.random_uuid(version: 7)
      iex> {String.length(uuid), String.at(uuid, 14)}
      {36, "7"}
      iex> <<time::48, _random::80>> = uuid |> String.replace("-", "") |> Base.decode16!(case: :lower)
      iex> abs(System.system_time(:millisecond) - time) < 60_000
      true

      iex> uuids = for _index <- 1..1_000, do: Web.Crypto.random_uuid(version: 7)
      iex> uuids == uuids |> Enum.sort() |> Enum.uniq()
      true
  """
  @spec random_uuid(keyword() | map()) :: String.t()
  def random_uuid(options \\ [])

  def random_uuid(options) when is_map(options) do
    case Map.get(options, :version) do
      version when version in [nil, 4] ->
        <<a::48, b::12, c::62, _unused::6>> = :crypto.strong_rand_bytes(16)
        serialize(a, 4, b, c)

      7 ->
        {milliseconds, fraction} = UUIDTime.take()
        <<c::62, _unused::2>> = :crypto.strong_rand_bytes(8)
        serialize(milliseconds, 7, fraction, c)

      version ->
        raise RangeError, "The version of a UUID must be 4 or 7, got: #{inspect(version)}"
    end
  end

  def random_uuid(options) do
    if not Keyword.keyword?(options) do
      raise TypeError, "The options must be a keyword list or a map, got: #{inspect(options)}"
    end

    random_uuid(Map.new(options))
  end

  # The fields of RFC 9562: 48 bits, the version, 12 bits, the variant, and 62
  # bits.
  defp serialize(a, version, b, c) do
    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> =
      Base.encode16(<<a::48, version::4, b::12, 2::2, c::62>>, case: :lower)

    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  @doc """
  The attribute `subtle`: the struct of `Web.SubtleCrypto`, whose functions
  do the operations of the Web Cryptography API.
  """
  @spec subtle() :: Web.SubtleCrypto.t()
  def subtle, do: %Web.SubtleCrypto{}
end
