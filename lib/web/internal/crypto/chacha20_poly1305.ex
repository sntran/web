defmodule Web.Internal.Crypto.ChaCha20Poly1305 do
  @moduledoc false

  # The algorithm ChaCha20-Poly1305 (RFC 8439) of the Modern Algorithms in
  # the Web Cryptography API, with the AEAD cipher of `:crypto`. A key has
  # 256 bits, the IV has 96 bits, and the tag has 128 bits.

  alias Web.Internal.Crypto

  @name "ChaCha20-Poly1305"
  @usages ["encrypt", "decrypt", "wrapKey", "unwrapKey"]

  def generate_key(_algorithm, extractable, usages) do
    Crypto.allow_usages!(usages, @usages)
    key(:crypto.strong_rand_bytes(32), extractable, usages)
  end

  def import_key(format, data, _algorithm, extractable, usages) do
    Crypto.allow_usages!(usages, @usages)

    bytes =
      case format do
        "raw-secret" -> data
        "jwk" -> import_jwk(data, extractable, usages)
        other -> Crypto.format_error!(other, @name)
      end

    if byte_size(bytes) != 32 do
      Crypto.error!("DataError", "A key of ChaCha20-Poly1305 must have 256 bits.")
    end

    key(bytes, extractable, usages)
  end

  defp import_jwk(jwk, extractable, usages) do
    bytes = Crypto.decode64!(jwk, :k)

    if Map.has_key?(jwk, :alg) and jwk.alg != "C20P" do
      Crypto.error!("DataError", "The member alg of the JWK is not C20P.")
    end

    Crypto.check_jwk!(jwk, "oct", "enc", usages, extractable)
    bytes
  end

  defp key(bytes, extractable, usages) do
    Crypto.key("secret", extractable, %{name: @name}, Crypto.normalize_usages(usages), bytes)
  end

  def export_key("raw-secret", %{material: bytes}), do: bytes

  def export_key("jwk", %{material: bytes} = key) do
    key
    |> Crypto.jwk_attributes()
    |> Map.merge(%{kty: "oct", k: Crypto.encode64(bytes), alg: "C20P"})
  end

  def export_key(format, _key), do: Crypto.format_error!(format, @name)

  def get_key_length(_algorithm), do: 256

  def encrypt(algorithm, %{material: key}, data) do
    {iv, aad} = params!(algorithm)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:chacha20_poly1305, key, iv, data, aad, 16, true)

    ciphertext <> tag
  end

  def decrypt(algorithm, %{material: key}, data) do
    {iv, aad} = params!(algorithm)

    if byte_size(data) < 16 do
      Crypto.error!("OperationError", "The data cannot be decrypted.")
    end

    size = byte_size(data) - 16
    <<ciphertext::binary-size(^size), tag::binary>> = data

    case :crypto.crypto_one_time_aead(:chacha20_poly1305, key, iv, ciphertext, aad, tag, false) do
      plaintext when is_binary(plaintext) -> plaintext
      :error -> Crypto.error!("OperationError", "The data cannot be decrypted.")
    end
  end

  defp params!(%{iv: iv, additional_data: aad, tag_length: tag_length}) do
    if byte_size(iv) != 12 do
      Crypto.error!("OperationError", "The iv of ChaCha20-Poly1305 must have 96 bits.")
    end

    if tag_length not in [nil, 128] do
      Crypto.error!("OperationError", "The tag of ChaCha20-Poly1305 must have 128 bits.")
    end

    {iv, aad || <<>>}
  end
end
