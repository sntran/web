defmodule Web.Internal.Crypto.MLDSA do
  @moduledoc false

  # The algorithms ML-DSA-44, ML-DSA-65, and ML-DSA-87 (FIPS 204) of the
  # Modern Algorithms in the Web Cryptography API, with
  # `:crypto.generate_key/2,3`, `:crypto.sign/4`, and `:crypto.verify/5`.
  #
  # `:crypto` has ML-DSA only with OpenSSL 3.5 or later. `absent/0` gives
  # the parameter sets that `:crypto` of the node does not have, and the
  # registry does not have them: see
  # `Web.Internal.Crypto.Algorithm.put_registry/0`.
  #
  # The key material of a public key is `%{public: pk}`. A private key has
  # `public`, `seed`, and `private`, and each one can be `nil`:
  #
  #   * `public`: the public key;
  #   * `seed`: the seed ξ of 32 bytes. `:crypto.sign/4` signs with
  #     `{:seed, seed}`;
  #   * `private`: the private key in the expanded form of FIPS 204.
  #     `:crypto.sign/4` signs with it when the seed is not known.
  #
  # These are the limits of `:crypto`:
  #
  #   * it does not give the seed of a key that it generates. A generated
  #     private key has `public` and `private`, and no seed: its export is
  #     an `OperationError`, as step 2 of "export key" specifies for key
  #     material that cannot be accessed;
  #   * it cannot give the public key of a seed. A private key from the
  #     formats "raw-seed" and "pkcs8" (the seed form) has only the seed:
  #     `getPublicKey()` and the export as "jwk" give an `OperationError`.
  #     A JSON Web Key has the public key and the seed: the import checks
  #     that the two match with a signature of `:crypto`;
  #   * it has no context string: a `context` that is not empty is a
  #     `NotSupportedError`, as the context of Ed448.

  alias Web.Internal.Crypto
  alias Web.Internal.Crypto.DER
  alias Web.Internal.Crypto.MLKEM

  # The type of `:crypto`, the object identifier of RFC 9881 (FIPS 204),
  # and the size in bytes of the public key.
  @sets %{
    "ML-DSA-44" => {:mldsa44, {2, 16, 840, 1, 101, 3, 4, 3, 17}, 1312},
    "ML-DSA-65" => {:mldsa65, {2, 16, 840, 1, 101, 3, 4, 3, 18}, 1952},
    "ML-DSA-87" => {:mldsa87, {2, 16, 840, 1, 101, 3, 4, 3, 19}, 2592}
  }

  @public_usages ["verify"]
  @private_usages ["sign"]

  # The seed ξ has 32 bytes.
  @seed_size 32

  @doc "The names of the parameter sets that `:crypto` of the node does not have."
  @spec absent() :: [String.t()]
  def absent do
    public_keys = Keyword.get(:crypto.supports(), :public_keys, [])
    for {name, {type, _oid, _size}} <- @sets, type not in public_keys, do: name
  end

  # The steps of each operation that need no key and no data. The
  # operation runs them, and `supports()` runs them alone: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`.
  def check!(operation, algorithm, _length) when operation in ["sign", "verify"],
    do: context!(algorithm)

  def check!(_operation, _algorithm, _length), do: :ok

  # A context has at most 255 bytes (FIPS 204, section 5.2). `:crypto`
  # gives no option for the context string: only the empty context.
  defp context!(%{context: context}) when is_binary(context) and byte_size(context) > 255 do
    Crypto.error!("OperationError", "The context of ML-DSA has more than 255 bytes.")
  end

  defp context!(%{context: context}) when context not in [nil, <<>>] do
    Crypto.error!("NotSupportedError", "The library does not support a context of ML-DSA.")
  end

  defp context!(_algorithm), do: :ok

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  def generate_key(%{name: name}, extractable, usages) do
    Crypto.allow_usages!(usages, @public_usages ++ @private_usages)
    {type, _oid, _size} = Map.fetch!(@sets, name)
    {public, private} = :crypto.generate_key(type, [])
    algorithm = %{name: name}

    %{
      public_key:
        Crypto.key("public", true, algorithm, Crypto.intersect(usages, @public_usages), %{
          public: public
        }),
      private_key:
        Crypto.key(
          "private",
          extractable,
          algorithm,
          Crypto.intersect(usages, @private_usages),
          %{public: public, seed: nil, private: private}
        )
    }
  end

  def import_key(format, data, %{name: name}, extractable, usages) do
    {_type, oid, _size} = info = Map.fetch!(@sets, name)

    {type, material} =
      case format do
        "spki" ->
          Crypto.allow_usages!(usages, @public_usages)

          case DER.spki(data) do
            {:ok, ^oid, :absent, key} ->
              {"public", %{public: sized!(key, info)}}

            _other ->
              Crypto.error!("DataError", "The data is not a SubjectPublicKeyInfo of #{name}.")
          end

        "raw-public" ->
          Crypto.allow_usages!(usages, @public_usages)
          {"public", %{public: sized!(data, info)}}

        "pkcs8" ->
          Crypto.allow_usages!(usages, @private_usages)
          {"private", import_pkcs8(data, name, info)}

        "raw-seed" ->
          Crypto.allow_usages!(usages, @private_usages)
          {"private", %{public: nil, seed: seed!(data), private: nil}}

        "jwk" ->
          import_jwk(data, name, info, extractable, usages)

        other ->
          Crypto.format_error!(other, name)
      end

    Crypto.key(type, extractable, %{name: name}, Crypto.normalize_usages(usages), material)
  end

  defp sized!(bytes, {_type, _oid, size}) when byte_size(bytes) == size, do: bytes

  defp sized!(_bytes, _info) do
    Crypto.error!("DataError", "The key does not have the size of the parameter set.")
  end

  defp seed!(seed) when byte_size(seed) == @seed_size, do: seed

  defp seed!(_seed),
    do: Crypto.error!("DataError", "The seed of an ML-DSA key must have 32 bytes.")

  # The private key of a `PrivateKeyInfo` is the choice
  # `ML-DSA-xx-PrivateKey` of RFC 9881: the seed (`[0] IMPLICIT OCTET
  # STRING`), the expanded key (`OCTET STRING`), or both (`SEQUENCE`).
  defp import_pkcs8(data, name, {_type, oid, _size} = info) do
    with {:ok, ^oid, :absent, key} <- DER.pkcs8(data),
         {:ok, tag, content} <- DER.single(key) do
      private_key!(tag, content, info)
    else
      _other -> Crypto.error!("DataError", "The data is not a PrivateKeyInfo of #{name}.")
    end
  end

  defp private_key!(0x80, seed, _info), do: %{public: nil, seed: seed!(seed), private: nil}

  defp private_key!(0x04, _expanded, _info) do
    Crypto.error!("NotSupportedError", "The library does not support an expanded ML-DSA key.")
  end

  # The form "both": `:crypto` gives the public key of the expanded key,
  # and a signature with the seed must verify with that public key.
  defp private_key!(0x30, content, {type, _oid, _size}) do
    with {:ok, [{0x04, seed}, {0x04, private}]} when byte_size(seed) == @seed_size <-
           DER.elements(content),
         {:ok, public} <- public_key(type, private) do
      matching!(type, seed, public)
      %{public: public, seed: seed, private: private}
    else
      _other -> not_private_key!()
    end
  end

  defp private_key!(_tag, _content, _info), do: not_private_key!()

  defp not_private_key! do
    Crypto.error!("DataError", "The private key is not an ML-DSA private key.")
  end

  # `:crypto` gives the public key of an expanded private key. OpenSSL
  # refuses an expanded key of a wrong size, and an expanded key whose
  # public key does not give its value tr.
  defp public_key(type, private) do
    {public, ^private} = :crypto.generate_key(type, [], private)
    {:ok, public}
  rescue
    ErlangError -> :error
  end

  # The public key `public` is the public key of the seed when a signature
  # with the seed verifies with it. `:crypto` cannot give the public key of
  # a seed.
  defp matching!(type, seed, public) do
    signature = :crypto.sign(type, :none, <<>>, {:seed, seed})

    if not :crypto.verify(type, :none, <<>>, signature, public) do
      Crypto.error!("DataError", "The public key does not match the seed.")
    end

    :ok
  end

  defp import_jwk(jwk, name, {type, _oid, _size} = info, extractable, usages) do
    private? = Map.has_key?(jwk, :priv)
    Crypto.allow_usages!(usages, if(private?, do: @private_usages, else: @public_usages))
    MLKEM.check_jwk!(jwk, name, "sig", usages, extractable)

    if private? do
      seed = seed!(Crypto.decode64!(jwk, :priv))
      public = sized!(Crypto.decode64!(jwk, :pub), info)
      matching!(type, seed, public)
      {"private", %{public: public, seed: seed, private: nil}}
    else
      {"public", %{public: sized!(Crypto.decode64!(jwk, :pub), info)}}
    end
  end

  def export_key("spki", %{type: "public", material: %{public: public}, algorithm: %{name: name}}) do
    {_type, oid, _size} = Map.fetch!(@sets, name)
    DER.encode_spki(oid, nil, public)
  end

  def export_key("raw-public", %{type: "public", material: %{public: public}}), do: public

  def export_key("pkcs8", %{type: "private", material: material, algorithm: %{name: name}}) do
    {_type, oid, _size} = Map.fetch!(@sets, name)
    DER.encode_pkcs8(oid, nil, DER.element(0x80, known_seed!(material)))
  end

  def export_key("raw-seed", %{type: "private", material: material}), do: known_seed!(material)

  def export_key(format, _key) when format in ["spki", "raw-public", "pkcs8", "raw-seed"] do
    Crypto.error!("InvalidAccessError", "The key type does not match the format.")
  end

  def export_key("jwk", %{material: material, algorithm: %{name: name}} = key) do
    jwk =
      key
      |> Crypto.jwk_attributes()
      |> Map.merge(%{kty: "AKP", alg: name, pub: Crypto.encode64(known_public!(material))})

    case key.type do
      "private" -> Map.put(jwk, :priv, Crypto.encode64(known_seed!(material)))
      "public" -> jwk
    end
  end

  def export_key(format, %{algorithm: %{name: name}}), do: Crypto.format_error!(format, name)

  defp known_seed!(%{seed: seed}) when is_binary(seed), do: seed

  defp known_seed!(_material) do
    Crypto.error!("OperationError", "The library does not know the seed of the ML-DSA key.")
  end

  defp known_public!(%{public: public}) when is_binary(public), do: public

  defp known_public!(_material) do
    Crypto.error!(
      "OperationError",
      "The library does not know the public key of the ML-DSA seed."
    )
  end

  def get_public_key(%{material: material} = key, usages) do
    Crypto.public_key(key, usages, @public_usages, %{public: known_public!(material)})
  end

  # ---------------------------------------------------------------------------
  # Signatures
  # ---------------------------------------------------------------------------

  def sign(algorithm, %{type: "private", material: material, algorithm: %{name: name}}, data) do
    context!(algorithm)
    {type, _oid, _size} = Map.fetch!(@sets, name)
    :crypto.sign(type, :none, data, signing_key(material))
  end

  def sign(_algorithm, _key, _data), do: type_error!()

  defp signing_key(%{seed: seed}) when is_binary(seed), do: {:seed, seed}
  defp signing_key(%{private: private}), do: private

  def verify(
        algorithm,
        %{type: "public", material: %{public: public}, algorithm: %{name: name}},
        signature,
        data
      ) do
    context!(algorithm)
    {type, _oid, _size} = Map.fetch!(@sets, name)
    :crypto.verify(type, :none, data, signature, public)
  end

  def verify(_algorithm, _key, _signature, _data), do: type_error!()

  defp type_error! do
    Crypto.error!("InvalidAccessError", "The key type does not match the operation.")
  end
end
