defmodule Web.Internal.Crypto.KDF do
  @moduledoc false

  # The key derivation algorithms HKDF (RFC 5869, over HMAC) and PBKDF2
  # (RFC 8018, with `:crypto.pbkdf2_hmac/5`) of the Web Cryptography API.
  # Their keys are secrets that the caller cannot export.

  alias Web.Internal.Crypto

  @usages ["deriveKey", "deriveBits"]

  def import_key(format, data, %{name: name}, extractable, usages)
      when format in ["raw", "raw-secret"] do
    Crypto.allow_usages!(usages, @usages)

    if extractable do
      Crypto.error!("SyntaxError", "A key of #{name} cannot be extractable.")
    end

    Crypto.key("secret", false, %{name: name}, Crypto.normalize_usages(usages), data)
  end

  def import_key(format, _data, %{name: name}, _extractable, _usages),
    do: Crypto.format_error!(format, name)

  def get_key_length(_algorithm), do: nil

  def derive_bits(_algorithm, _key, length) when is_nil(length) or rem(length, 8) != 0 do
    Crypto.error!("OperationError", "The length must be a multiple of 8.")
  end

  def derive_bits(%{name: "HKDF", hash: hash, salt: salt, info: info}, %{material: ikm}, length) do
    type = hash_type!(hash)
    size = Crypto.hash_size(hash.name)
    bytes = div(length, 8)

    if bytes > 255 * size do
      Crypto.error!("OperationError", "The length is too large for HKDF.")
    end

    prk = :crypto.mac(:hmac, type, salt, ikm)
    expand(type, prk, info, bytes, <<>>, [], 1)
  end

  def derive_bits(%{name: "PBKDF2", iterations: 0}, _key, _length) do
    Crypto.error!("OperationError", "The iterations of PBKDF2 cannot be zero.")
  end

  def derive_bits(%{name: "PBKDF2", hash: hash}, _key, 0) do
    _type = hash_type!(hash)
    <<>>
  end

  def derive_bits(%{name: "PBKDF2"} = algorithm, %{material: password}, length) do
    type = hash_type!(algorithm.hash)
    :crypto.pbkdf2_hmac(type, password, algorithm.salt, algorithm.iterations, div(length, 8))
  end

  # RFC 5869, section 2.3: T(i) = HMAC(PRK, T(i - 1) | info | i).
  defp expand(_type, _prk, _info, bytes, _previous, acc, _counter) when bytes <= 0 do
    acc |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp expand(type, prk, info, bytes, previous, acc, counter) do
    block = :crypto.mac(:hmac, type, prk, [previous, info, counter])
    take = min(bytes, byte_size(block))
    expand(type, prk, info, bytes - take, block, [binary_part(block, 0, take) | acc], counter + 1)
  end

  defp hash_type!(%{name: name}) do
    if Crypto.sha?(name),
      do: Crypto.hash_type(name),
      else: Crypto.error!("NotSupportedError", "The hash #{name} is not supported here.")
  end
end
