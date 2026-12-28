defmodule Web.Internal.Crypto.HMAC do
  @moduledoc false

  # The algorithm HMAC of the Web Cryptography API, with `:crypto.mac/4`.
  # `verify/3` compares in constant time.

  alias Web.Internal.Crypto

  @usages ["sign", "verify"]

  # The steps of each operation that need no key and no data. The
  # operation runs them, and `supports()` runs them alone: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`. Each length of zero
  # is an error, with a different kind in each operation.
  def check!("generateKey", %{hash: hash, length: length}, _length) do
    hash!(hash)

    if length == 0,
      do: Crypto.error!("OperationError", "The length of an HMAC key cannot be zero.")

    :ok
  end

  def check!("importKey", %{hash: hash, length: length}, _length) do
    if length == 0, do: Crypto.error!("DataError", "The length of an HMAC key cannot be zero.")
    hash!(hash)
    :ok
  end

  def check!("get key length", %{hash: hash, length: length}, _length) do
    hash!(hash)
    if length == 0, do: raise(Web.TypeError, "The length of an HMAC key cannot be zero.")
    :ok
  end

  def check!(_operation, _algorithm, _length), do: :ok

  def generate_key(%{hash: hash, length: length} = algorithm, extractable, usages) do
    Crypto.allow_usages!(usages, @usages)
    check!("generateKey", algorithm, nil)
    hash_name = hash.name
    length = length || block_size(hash_name)

    bytes = Crypto.take_bits(:crypto.strong_rand_bytes(div(length + 7, 8)), length)
    key(hash_name, length, bytes, extractable, usages)
  end

  def import_key(format, data, %{hash: hash, length: wanted} = algorithm, extractable, usages) do
    check!("importKey", algorithm, nil)
    Crypto.allow_usages!(usages, @usages)
    hash_name = hash.name

    bytes =
      case format do
        raw when raw in ["raw", "raw-secret"] -> data
        "jwk" -> import_jwk(data, hash_name, extractable, usages)
        other -> Crypto.format_error!(other, "HMAC")
      end

    length = bit_size(bytes)
    if length == 0, do: Crypto.error!("DataError", "An HMAC key cannot be empty.")

    length =
      cond do
        wanted == nil ->
          length

        wanted > length or wanted <= length - 8 ->
          Crypto.error!("DataError", "The length does not match the key.")

        true ->
          wanted
      end

    key(hash_name, length, bytes, extractable, usages)
  end

  defp import_jwk(jwk, hash_name, extractable, usages) do
    bytes = Crypto.decode64!(jwk, :k)
    alg = jwk_alg(hash_name)

    if Map.has_key?(jwk, :alg) and jwk.alg != alg do
      Crypto.error!("DataError", "The member alg of the JWK is not #{alg}.")
    end

    Crypto.check_jwk!(jwk, "oct", "sig", usages, extractable)
    bytes
  end

  defp key(hash_name, length, bytes, extractable, usages) do
    algorithm = %{name: "HMAC", length: length, hash: %{name: hash_name}}
    Crypto.key("secret", extractable, algorithm, Crypto.normalize_usages(usages), bytes)
  end

  defp hash!(%{name: name}) do
    if Crypto.sha?(name),
      do: name,
      else: Crypto.error!("NotSupportedError", "HMAC does not support #{name}.")
  end

  defp block_size(name) when name in ["SHA-1", "SHA-256"], do: 512
  defp block_size(_name), do: 1024

  defp jwk_alg("SHA-" <> bits), do: "HS" <> bits

  def export_key(raw, %{material: bytes}) when raw in ["raw", "raw-secret"], do: bytes

  def export_key("jwk", %{material: bytes, algorithm: %{hash: %{name: hash}}} = key) do
    key
    |> Crypto.jwk_attributes()
    |> Map.merge(%{kty: "oct", k: Crypto.encode64(bytes), alg: jwk_alg(hash)})
  end

  def export_key(format, _key), do: Crypto.format_error!(format, "HMAC")

  def get_key_length(%{hash: hash, length: length} = algorithm) do
    check!("get key length", algorithm, nil)
    length || block_size(hash.name)
  end

  def sign(_algorithm, %{material: bytes, algorithm: %{hash: %{name: hash}}}, data) do
    :crypto.mac(:hmac, Crypto.hash_type(hash), bytes, data)
  end

  def verify(algorithm, key, signature, data) do
    expected = sign(algorithm, key, data)
    byte_size(signature) == byte_size(expected) and :crypto.hash_equals(signature, expected)
  end
end
