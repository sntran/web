defmodule Web.Internal.Crypto.KEM do
  @moduledoc false

  # The steps of the methods `encapsulateKey()`, `encapsulateBits()`,
  # `decapsulateKey()`, and `decapsulateBits()` of the Modern Algorithms
  # in the Web Cryptography API, after the conversions of WebIDL that
  # `Web.SubtleCrypto` does. Of the algorithms of the library, only ML-KEM
  # (`Web.Internal.Crypto.MLKEM`) has these operations. On a node where
  # `:crypto` has no ML-KEM, the operations "encapsulate" and
  # "decapsulate" have no registered algorithm: the first normalization
  # gives a `NotSupportedError`, and the steps after it do not run.

  alias Web.ArrayBuffer
  alias Web.Internal.Crypto
  alias Web.Internal.Crypto.Algorithm

  @doc "The steps of `encapsulateKey()`: a map as the dictionary `EncapsulatedKey`."
  @spec encapsulate_key(term(), Web.CryptoKey.t(), term(), boolean(), [String.t()]) :: map()
  def encapsulate_key(algorithm, key, shared_key_algorithm, extractable, usages) do
    normalized = Algorithm.normalize!("encapsulate", algorithm)
    shared_type = Algorithm.normalize!("importKey", shared_key_algorithm)
    Crypto.check_key!(normalized, key, "encapsulateKey")
    bits = Algorithm.call(normalized.name, :encapsulate, [normalized, key])
    shared_key = shared_key!(bits.shared_key, shared_type, extractable, usages)
    %{shared_key: shared_key, ciphertext: ArrayBuffer.new(bits.ciphertext)}
  end

  @doc "The steps of `encapsulateBits()`: a map as the dictionary `EncapsulatedBits`."
  @spec encapsulate_bits(term(), Web.CryptoKey.t()) :: map()
  def encapsulate_bits(algorithm, key) do
    normalized = Algorithm.normalize!("encapsulate", algorithm)
    Crypto.check_key!(normalized, key, "encapsulateBits")
    bits = Algorithm.call(normalized.name, :encapsulate, [normalized, key])
    %{shared_key: ArrayBuffer.new(bits.shared_key), ciphertext: ArrayBuffer.new(bits.ciphertext)}
  end

  @doc "The steps of `decapsulateKey()`: the shared key, a `Web.CryptoKey`."
  @spec decapsulate_key(term(), Web.CryptoKey.t(), binary(), term(), boolean(), [String.t()]) ::
          Web.CryptoKey.t()
  def decapsulate_key(algorithm, key, ciphertext, shared_key_algorithm, extractable, usages) do
    normalized = Algorithm.normalize!("decapsulate", algorithm)
    shared_type = Algorithm.normalize!("importKey", shared_key_algorithm)
    Crypto.check_key!(normalized, key, "decapsulateKey")
    bits = Algorithm.call(normalized.name, :decapsulate, [normalized, key, ciphertext])
    shared_key!(bits, shared_type, extractable, usages)
  end

  @doc "The steps of `decapsulateBits()`: the shared secret, a `Web.ArrayBuffer`."
  @spec decapsulate_bits(term(), Web.CryptoKey.t(), binary()) :: ArrayBuffer.t()
  def decapsulate_bits(algorithm, key, ciphertext) do
    normalized = Algorithm.normalize!("decapsulate", algorithm)
    Crypto.check_key!(normalized, key, "decapsulateBits")
    ArrayBuffer.new(Algorithm.call(normalized.name, :decapsulate, [normalized, key, ciphertext]))
  end

  # The import of the shared secret in the format "raw-secret", then the
  # check of the usages. The import gives the normalized usages.
  defp shared_key!(secret, shared_type, extractable, usages) do
    arguments = ["raw-secret", secret, shared_type, extractable, usages]
    key = Algorithm.call(shared_type.name, :import_key, arguments)
    if usages == [], do: Crypto.error!("SyntaxError", "The shared key must have a usage.")
    key
  end

  @doc """
  The steps of `supports()` for the additional algorithm of
  "encapsulateKey" and "decapsulateKey": the algorithm of the shared key
  must import a secret of the length that "get shared key length" gives.
  """
  @spec additional_support?(term(), term()) :: boolean()
  def additional_support?(algorithm, additional) do
    case Algorithm.normalize("get shared key length", algorithm) do
      {:ok, normalized} ->
        length = Algorithm.call(normalized.name, :get_shared_key_length, [normalized])
        Algorithm.check_support("importKey", additional, nil) and imports?(additional, length)

      {:error, _error} ->
        false
    end
  end

  # The import key operation does not throw for each secret of `length`
  # bits: the algorithms of the library refuse a secret by its length
  # only, thus one secret of zeros tells it.
  defp imports?(additional, length) do
    {:ok, normalized} = Algorithm.normalize("importKey", additional)
    arguments = ["raw-secret", <<0::size(length)>>, normalized, false, []]
    _key = Algorithm.call(normalized.name, :import_key, arguments)
    true
  rescue
    _error in [Web.TypeError, Web.DOMException] -> false
  end
end
