defmodule Web.Internal.Crypto.KDF do
  @moduledoc false

  # The key derivation algorithms HKDF (RFC 5869, over HMAC) and PBKDF2
  # (RFC 8018, with `:crypto.pbkdf2_hmac/5`) of the Web Cryptography API.
  # Their keys are secrets that the caller cannot export.

  alias Web.Internal.Crypto

  @usages ["deriveKey", "deriveBits"]

  # The largest iteration count of PBKDF2 that `:crypto.pbkdf2_hmac/5`
  # accepts: OpenSSL takes the count as a C `int`. The member `iterations`
  # is an `unsigned long`, thus a larger value is valid in WebIDL.
  @max_iterations 2_147_483_647

  # The steps of "deriveBits" that need no key: the checks of the length
  # and of the parameters. The operation runs them, and `supports()` runs
  # them alone: see `Web.Internal.Crypto.Algorithm.check_support/3`.
  def check!("deriveBits", _algorithm, length) when is_nil(length) or rem(length, 8) != 0 do
    Crypto.error!("OperationError", "The length must be a multiple of 8.")
  end

  def check!("deriveBits", %{name: "HKDF", hash: hash}, length) do
    hash!(hash)

    if length > 255 * Crypto.hash_size(hash.name) * 8 do
      Crypto.error!("OperationError", "The length is too large for HKDF.")
    end

    :ok
  end

  def check!("deriveBits", %{name: "PBKDF2", iterations: 0}, _length) do
    Crypto.error!("OperationError", "The iterations of PBKDF2 cannot be zero.")
  end

  # A count that `:crypto` refuses is a failure of the key derivation: the
  # Standard then throws an `OperationError`. The check comes before the
  # call: the error of `:crypto` has the password in its stacktrace.
  def check!("deriveBits", %{name: "PBKDF2", hash: hash, iterations: iterations}, _length) do
    hash!(hash)

    if iterations > @max_iterations do
      Crypto.error!(
        "OperationError",
        "The library cannot run PBKDF2 with more than #{@max_iterations} iterations."
      )
    end

    :ok
  end

  def check!(_operation, _algorithm, _length), do: :ok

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

  def derive_bits(%{name: "HKDF", hash: hash, salt: salt, info: info} = algorithm, key, length) do
    check!("deriveBits", algorithm, length)
    type = Crypto.hash_type(hash.name)
    prk = :crypto.mac(:hmac, type, salt, key.material)
    expand(type, prk, info, div(length, 8), <<>>, [], 1)
  end

  def derive_bits(%{name: "PBKDF2"} = algorithm, key, length) do
    check!("deriveBits", algorithm, length)

    if length == 0 do
      <<>>
    else
      type = Crypto.hash_type(algorithm.hash.name)

      :crypto.pbkdf2_hmac(
        type,
        key.material,
        algorithm.salt,
        algorithm.iterations,
        div(length, 8)
      )
    end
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

  defp hash!(%{name: name}) do
    if not Crypto.sha?(name),
      do: Crypto.error!("NotSupportedError", "The hash #{name} is not supported here.")
  end
end
