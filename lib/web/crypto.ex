defmodule Web.Crypto do
  @moduledoc """
  Random values and the operations of the Web Cryptography API, as the
  global `crypto` and its interface `Crypto`.

  `get_random_values/1` and `random_uuid/0` use the random generator of
  OpenSSL (`:crypto.strong_rand_bytes/1`): the values are good for keys.
  `subtle/0` gives `%Web.SubtleCrypto{}`: the functions of
  `Web.SubtleCrypto` do the operations.

      iex> view = Web.Crypto.get_random_values(Web.Uint8Array.new(Web.ArrayBuffer.new(16)))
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
  alias Web.QuotaExceededError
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
  Returns a new random UUID of version 4 (RFC 9562), as `randomUUID()`:
  36 characters in lower case.

  ## Examples

      iex> uuid = Web.Crypto.random_uuid()
      iex> {String.length(uuid), String.at(uuid, 14)}
      {36, "4"}
  """
  @spec random_uuid() :: String.t()
  def random_uuid do
    <<a::48, _version::4, b::12, _variant::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> =
      Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)

    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  @doc """
  The attribute `subtle`: the struct of `Web.SubtleCrypto`, whose functions
  do the operations of the Web Cryptography API.
  """
  @spec subtle() :: Web.SubtleCrypto.t()
  def subtle, do: %Web.SubtleCrypto{}
end
