defmodule Web.Internal.Crypto.AES do
  @moduledoc false

  # The algorithms AES-CTR, AES-CBC, AES-GCM, and AES-KW of the Web
  # Cryptography API, with the AES ciphers of `:crypto`. AES-KW is the
  # key wrap of RFC 3394 over AES-ECB: `:crypto` has no key wrap cipher.

  import Bitwise

  alias Web.Internal.Crypto

  @lengths [128, 192, 256]
  @tag_lengths [32, 64, 96, 104, 112, 120, 128]

  # The default initial value of RFC 3394, section 2.2.3.1.
  @kw_iv <<0xA6A6A6A6A6A6A6A6::64>>

  defp allowed_usages("AES-KW"), do: ["wrapKey", "unwrapKey"]
  defp allowed_usages(_name), do: ["encrypt", "decrypt", "wrapKey", "unwrapKey"]

  # ---------------------------------------------------------------------------
  # The checks of the parameters
  # ---------------------------------------------------------------------------

  # The steps of each operation that need no key and no data. The
  # operation runs them, and `supports()` runs them alone: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`.
  def check!(operation, %{length: length}, _length)
      when operation in ["generateKey", "get key length"] and length not in @lengths do
    Crypto.error!("OperationError", "The length of an AES key must be 128, 192, or 256 bits.")
  end

  def check!(operation, %{name: "AES-CBC", iv: iv}, _length)
      when operation in ["encrypt", "decrypt"] and byte_size(iv) != 16 do
    Crypto.error!("OperationError", "The iv of AES-CBC must have 16 bytes.")
  end

  def check!(operation, %{name: "AES-CTR", counter: counter, length: length}, _length)
      when operation in ["encrypt", "decrypt"] do
    if byte_size(counter) != 16 do
      Crypto.error!("OperationError", "The counter of AES-CTR must have 16 bytes.")
    end

    if length == 0 or length > 128 do
      Crypto.error!("OperationError", "The length of the counter must be from 1 to 128 bits.")
    end

    :ok
  end

  # `:crypto` takes an IV from 1 to 128 bytes: an IV with no bytes, or with
  # more bytes, is an `OperationError`.
  def check!(operation, %{name: "AES-GCM", iv: iv, tag_length: tag_length}, _length)
      when operation in ["encrypt", "decrypt"] do
    if tag_length not in [nil | @tag_lengths] do
      Crypto.error!("OperationError", "The tag length of AES-GCM is not valid.")
    end

    if byte_size(iv) not in 1..128 do
      Crypto.error!("OperationError", "The iv of AES-GCM is not supported.")
    end

    :ok
  end

  def check!(_operation, _algorithm, _length), do: :ok

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  def generate_key(%{name: name, length: length} = algorithm, extractable, usages) do
    Crypto.allow_usages!(usages, allowed_usages(name))
    check!("generateKey", algorithm, nil)
    key(name, :crypto.strong_rand_bytes(div(length, 8)), extractable, usages)
  end

  def import_key(format, data, %{name: name}, extractable, usages) do
    Crypto.allow_usages!(usages, allowed_usages(name))

    bytes =
      case format do
        raw when raw in ["raw", "raw-secret"] ->
          if bit_size(data) not in @lengths do
            Crypto.error!("DataError", "The length of an AES key must be 128, 192, or 256 bits.")
          end

          data

        "jwk" ->
          import_jwk(data, name, extractable, usages)

        other ->
          Crypto.format_error!(other, name)
      end

    key(name, bytes, extractable, usages)
  end

  defp import_jwk(jwk, name, extractable, usages) do
    bytes = Crypto.decode64!(jwk, :k)

    if bit_size(bytes) not in @lengths do
      Crypto.error!("DataError", "The length of an AES key must be 128, 192, or 256 bits.")
    end

    alg = jwk_alg(name, bit_size(bytes))

    if Map.has_key?(jwk, :alg) and jwk.alg != alg do
      Crypto.error!("DataError", "The member alg of the JWK is not #{alg}.")
    end

    Crypto.check_jwk!(jwk, "oct", "enc", usages, extractable)
    bytes
  end

  defp jwk_alg("AES-" <> mode, bits), do: "A#{bits}#{mode}"

  defp key(name, bytes, extractable, usages) do
    algorithm = %{name: name, length: bit_size(bytes)}
    Crypto.key("secret", extractable, algorithm, Crypto.normalize_usages(usages), bytes)
  end

  def export_key(raw, %{material: bytes}) when raw in ["raw", "raw-secret"], do: bytes

  def export_key("jwk", %{material: bytes, algorithm: %{name: name}} = key) do
    key
    |> Crypto.jwk_attributes()
    |> Map.merge(%{kty: "oct", k: Crypto.encode64(bytes), alg: jwk_alg(name, bit_size(bytes))})
  end

  def export_key(format, %{algorithm: %{name: name}}), do: Crypto.format_error!(format, name)

  def get_key_length(%{length: length} = algorithm) do
    check!("get key length", algorithm, nil)
    length
  end

  # ---------------------------------------------------------------------------
  # AES-CBC
  # ---------------------------------------------------------------------------

  def encrypt(%{name: "AES-CBC", iv: iv} = algorithm, %{material: key}, data) do
    check!("encrypt", algorithm, nil)
    pad = 16 - rem(byte_size(data), 16)
    padded = data <> :binary.copy(<<pad>>, pad)
    :crypto.crypto_one_time(cipher(key, "cbc"), key, iv, padded, encrypt: true, padding: :none)
  end

  # ---------------------------------------------------------------------------
  # AES-CTR
  # ---------------------------------------------------------------------------

  def encrypt(%{name: "AES-CTR"} = algorithm, %{material: key}, data) do
    check!("encrypt", algorithm, nil)
    ctr(algorithm, key, data)
  end

  # ---------------------------------------------------------------------------
  # AES-GCM
  # ---------------------------------------------------------------------------

  def encrypt(%{name: "AES-GCM"} = algorithm, %{material: key}, data) do
    check!("encrypt", algorithm, nil)
    {iv, aad, tag_length} = gcm_params(algorithm)
    {ciphertext, tag} = gcm(key, iv, data, aad, div(tag_length, 8), true)
    ciphertext <> tag
  end

  def decrypt(%{name: "AES-CBC", iv: iv} = algorithm, %{material: key}, data) do
    check!("decrypt", algorithm, nil)

    if data == <<>> or rem(byte_size(data), 16) != 0 do
      Crypto.error!("OperationError", "The data cannot be decrypted.")
    end

    padded =
      :crypto.crypto_one_time(cipher(key, "cbc"), key, iv, data, encrypt: false, padding: :none)

    unpad(padded)
  end

  def decrypt(%{name: "AES-CTR"} = algorithm, %{material: key}, data) do
    check!("decrypt", algorithm, nil)
    ctr(algorithm, key, data)
  end

  def decrypt(%{name: "AES-GCM"} = algorithm, %{material: key}, data) do
    check!("decrypt", algorithm, nil)
    {iv, aad, tag_length} = gcm_params(algorithm)
    tag_size = div(tag_length, 8)

    if byte_size(data) < tag_size do
      Crypto.error!("OperationError", "The data cannot be decrypted.")
    end

    size = byte_size(data) - tag_size
    <<ciphertext::binary-size(^size), tag::binary>> = data

    case gcm(key, iv, ciphertext, aad, tag, false) do
      plaintext when is_binary(plaintext) -> plaintext
      :error -> Crypto.error!("OperationError", "The data cannot be decrypted.")
    end
  end

  # The padding of PKCS #7: the last byte gives the number of bytes of the
  # padding, and each of them has that value.
  defp unpad(padded) do
    size = byte_size(padded)
    pad = :binary.last(padded)
    keep = size - pad

    with true <- pad in 1..16,
         <<plaintext::binary-size(^keep), padding::binary>> <- padded,
         true <- padding == :binary.copy(<<pad>>, pad) do
      plaintext
    else
      _other -> Crypto.error!("OperationError", "The data cannot be decrypted.")
    end
  end

  # The counter block has the counter in its rightmost `length` bits. The
  # counter wraps to zero, and the other bits do not change. The cipher of
  # `:crypto` adds one to the full block: thus the data goes in two parts
  # when the counter wraps.
  defp ctr(%{counter: counter, length: length}, key, data) do
    blocks = div(byte_size(data) + 15, 16)
    modulus = 1 <<< length

    if blocks > modulus do
      Crypto.error!(
        "OperationError",
        "The counter of AES-CTR cannot have a new value for each block."
      )
    end

    <<block::128>> = counter
    low = block &&& modulus - 1
    first = min(byte_size(data), (modulus - low) * 16)
    <<head::binary-size(^first), tail::binary>> = data
    cipher = cipher(key, "ctr")
    head = :crypto.crypto_one_time(cipher, key, counter, head, true)

    if tail == <<>> do
      head
    else
      wrapped = <<block - low::128>>
      head <> :crypto.crypto_one_time(cipher, key, wrapped, tail, true)
    end
  end

  defp gcm_params(%{iv: iv, additional_data: aad, tag_length: tag_length}),
    do: {iv, aad || <<>>, tag_length || 128}

  defp gcm(key, iv, data, aad, tag, encrypt?),
    do: :crypto.crypto_one_time_aead(cipher(key, "gcm"), key, iv, data, aad, tag, encrypt?)

  # ---------------------------------------------------------------------------
  # AES-KW (RFC 3394)
  # ---------------------------------------------------------------------------

  def wrap_key(%{name: "AES-KW"}, %{material: key}, data) do
    if byte_size(data) < 16 or rem(byte_size(data), 8) != 0 do
      Crypto.error!("OperationError", "The data of AES-KW must be a multiple of 64 bits.")
    end

    state = :crypto.crypto_init(cipher(key, "ecb"), key, encrypt: true)
    blocks = for <<block::binary-size(8) <- data>>, do: block
    n = length(blocks)

    {a, blocks} =
      Enum.reduce(0..5, {@kw_iv, blocks}, fn j, {a, blocks} ->
        wrap_round(state, a, blocks, n * j + 1, [])
      end)

    IO.iodata_to_binary([a | blocks])
  end

  def unwrap_key(%{name: "AES-KW"}, %{material: key}, data) do
    if byte_size(data) < 24 or rem(byte_size(data), 8) != 0 do
      Crypto.error!("OperationError", "The data cannot be unwrapped.")
    end

    state = :crypto.crypto_init(cipher(key, "ecb"), key, encrypt: false)
    <<a::binary-size(8), rest::binary>> = data
    blocks = for <<block::binary-size(8) <- rest>>, do: block
    n = length(blocks)

    {a, blocks} =
      Enum.reduce(5..0//-1, {a, Enum.reverse(blocks)}, fn j, {a, reversed} ->
        unwrap_round(state, a, reversed, n * j + n, [])
      end)

    if :crypto.hash_equals(a, @kw_iv) do
      IO.iodata_to_binary(Enum.reverse(blocks))
    else
      Crypto.error!("OperationError", "The data cannot be unwrapped.")
    end
  end

  defp wrap_round(_state, a, [], _t, acc), do: {a, Enum.reverse(acc)}

  defp wrap_round(state, a, [r | rest], t, acc) do
    <<msb::64, lsb::binary-size(8)>> = :crypto.crypto_update(state, a <> r)
    wrap_round(state, <<bxor(msb, t)::64>>, rest, t + 1, [lsb | acc])
  end

  # A round goes from the last block to the first: `reversed` has the last
  # block first. The result of a round has the last block first again.
  defp unwrap_round(_state, a, [], _t, acc), do: {a, Enum.reverse(acc)}

  defp unwrap_round(state, <<a::64>>, [r | rest], t, acc) do
    <<msb::binary-size(8), lsb::binary-size(8)>> =
      :crypto.crypto_update(state, <<bxor(a, t)::64, r::binary>>)

    unwrap_round(state, msb, rest, t - 1, [lsb | acc])
  end

  defp cipher(key, mode), do: :"aes_#{bit_size(key)}_#{mode}"
end
