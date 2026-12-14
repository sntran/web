defmodule Web.Internal.Crypto.MLKEM do
  @moduledoc false

  # The algorithms ML-KEM-512, ML-KEM-768, and ML-KEM-1024 (FIPS 203) of
  # the Modern Algorithms in the Web Cryptography API, with
  # `:crypto.generate_key/2`, `:crypto.encapsulate_key/2`, and
  # `:crypto.decapsulate_key/3`. `Web.Internal.Crypto.KEM` does the steps
  # of the methods `encapsulateKey()`, `encapsulateBits()`,
  # `decapsulateKey()`, and `decapsulateBits()`.
  #
  # `:crypto` has ML-KEM only with OpenSSL 3.5 or later. `absent/0` gives
  # the parameter sets that `:crypto` of the node does not have, and the
  # registry does not have them: see
  # `Web.Internal.Crypto.Algorithm.put_registry/0`.
  #
  # The key material of a public key is `%{public: ek}`, the encapsulation
  # key. A private key also has `private`: the decapsulation key in the
  # expanded form of FIPS 203. These are the limits of `:crypto`:
  #
  #   * it cannot make a key from the seed (d, z). Thus an import of a
  #     private key is a `NotSupportedError`: the formats "raw-seed",
  #     "pkcs8", and "jwk" all give the seed;
  #   * it does not give the seed of a key that it generates. Thus an
  #     export of a private key is an `OperationError`, as step 2 of
  #     "export key" specifies for key material that cannot be accessed.

  alias Web.Internal.Crypto
  alias Web.Internal.Crypto.DER

  # The type of `:crypto`, the object identifier of RFC 9935 (FIPS 203),
  # and the sizes in bytes of the encapsulation key and of the ciphertext.
  @sets %{
    "ML-KEM-512" => {:mlkem512, {2, 16, 840, 1, 101, 3, 4, 4, 1}, 800, 768},
    "ML-KEM-768" => {:mlkem768, {2, 16, 840, 1, 101, 3, 4, 4, 2}, 1184, 1088},
    "ML-KEM-1024" => {:mlkem1024, {2, 16, 840, 1, 101, 3, 4, 4, 3}, 1568, 1568}
  }

  @public_usages ["encapsulateKey", "encapsulateBits"]
  @private_usages ["decapsulateKey", "decapsulateBits"]

  # The seed (d, z) has 64 bytes.
  @seed_size 64

  @doc """
  The names of the parameter sets that `:crypto` of the node does not have.
  `:crypto.supports/1` reads only the list of the KEMs: `:crypto.supports/0`
  also makes the list of the curves, which takes about 20 ms at the first
  call.
  """
  @spec absent() :: [String.t()]
  def absent do
    kems = :crypto.supports(:kems)
    for {name, {type, _oid, _size, _ciphertext}} <- @sets, type not in kems, do: name
  end

  # The operations of ML-KEM have no parameters: no check can fail.
  def check!(_operation, _algorithm, _length), do: :ok

  # The steps "get shared key length": the shared secret has 256 bits.
  def get_shared_key_length(_algorithm), do: 256

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  def generate_key(%{name: name}, extractable, usages) do
    Crypto.allow_usages!(usages, @public_usages ++ @private_usages)
    {type, _oid, _size, _ciphertext} = Map.fetch!(@sets, name)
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
          %{public: public, private: private}
        )
    }
  end

  def import_key(format, data, %{name: name}, extractable, usages) do
    {_type, oid, _size, _ciphertext} = info = Map.fetch!(@sets, name)

    public =
      case format do
        "spki" ->
          Crypto.allow_usages!(usages, @public_usages)

          case DER.spki(data) do
            {:ok, ^oid, :absent, key} ->
              sized!(key, info)

            _other ->
              Crypto.error!("DataError", "The data is not a SubjectPublicKeyInfo of #{name}.")
          end

        "raw-public" ->
          Crypto.allow_usages!(usages, @public_usages)
          sized!(data, info)

        "pkcs8" ->
          Crypto.allow_usages!(usages, @private_usages)
          import_pkcs8(data, name, info)

        "raw-seed" ->
          Crypto.allow_usages!(usages, @private_usages)
          seed_key!(data)

        "jwk" ->
          import_jwk(data, name, info, extractable, usages)

        other ->
          Crypto.format_error!(other, name)
      end

    Crypto.key("public", extractable, %{name: name}, Crypto.normalize_usages(usages), %{
      public: public
    })
  end

  defp sized!(bytes, {_type, _oid, size, _ciphertext}) when byte_size(bytes) == size, do: bytes

  defp sized!(_bytes, _info) do
    Crypto.error!("DataError", "The key does not have the size of the parameter set.")
  end

  # The private key of a `PrivateKeyInfo` is the choice
  # `ML-KEM-xxx-PrivateKey` of RFC 9935: the seed (`[0] IMPLICIT OCTET
  # STRING`), the expanded key (`OCTET STRING`), or both (`SEQUENCE`).
  # Each form needs a key from a seed, or does not have the seed: no
  # import can succeed.
  defp import_pkcs8(data, name, {_type, oid, _size, _ciphertext}) do
    with {:ok, ^oid, :absent, key} <- DER.pkcs8(data),
         {:ok, tag, content} <- DER.single(key) do
      private_key!(tag, content)
    else
      _other -> Crypto.error!("DataError", "The data is not a PrivateKeyInfo of #{name}.")
    end
  end

  defp private_key!(0x80, seed), do: seed_key!(seed)

  defp private_key!(0x04, _expanded) do
    Crypto.error!("NotSupportedError", "The library does not support an expanded ML-KEM key.")
  end

  defp private_key!(0x30, content) do
    case DER.elements(content) do
      {:ok, [{0x04, seed}, {0x04, _expanded}]} when byte_size(seed) == @seed_size ->
        # The library cannot check that the seed gives the expanded key.
        Crypto.error!(
          "NotSupportedError",
          "The library cannot make an ML-KEM key from a seed, thus it cannot check the seed."
        )

      _other ->
        Crypto.error!("DataError", "The private key is not an ML-KEM private key.")
    end
  end

  defp private_key!(_tag, _content) do
    Crypto.error!("DataError", "The private key is not an ML-KEM private key.")
  end

  # `:crypto` cannot make a key from the seed (d, z).
  defp seed_key!(seed) when byte_size(seed) == @seed_size do
    Crypto.error!("NotSupportedError", "The library cannot make an ML-KEM key from a seed.")
  end

  defp seed_key!(_seed) do
    Crypto.error!("DataError", "The seed of an ML-KEM key must have 64 bytes.")
  end

  defp import_jwk(jwk, name, info, extractable, usages) do
    private? = Map.has_key?(jwk, :priv)
    Crypto.allow_usages!(usages, if(private?, do: @private_usages, else: @public_usages))
    check_jwk!(jwk, name, "enc", usages, extractable)

    if private? do
      seed_key!(Crypto.decode64!(jwk, :priv))
    else
      sized!(Crypto.decode64!(jwk, :pub), info)
    end
  end

  @doc """
  The checks of a JSON Web Key of the key type "AKP" (RFC 9964), in the
  sequence of the steps: the members `kty`, `alg`, `use`, `key_ops`, and
  `ext`. Raises `DataError`. ML-DSA uses them too.
  """
  @spec check_jwk!(map(), String.t(), String.t(), [String.t()], boolean()) :: :ok
  def check_jwk!(jwk, name, use, usages, extractable) do
    if Map.get(jwk, :kty) != "AKP" do
      Crypto.error!("DataError", "The member kty of the JWK is not AKP.")
    end

    if Map.get(jwk, :alg) != name do
      Crypto.error!("DataError", "The member alg of the JWK is not #{name}.")
    end

    Crypto.check_jwk!(jwk, "AKP", use, usages, extractable)
  end

  def export_key("spki", %{type: "public", material: %{public: public}, algorithm: %{name: name}}) do
    {_type, oid, _size, _ciphertext} = Map.fetch!(@sets, name)
    DER.encode_spki(oid, nil, public)
  end

  def export_key("raw-public", %{type: "public", material: %{public: public}}), do: public

  def export_key(
        "jwk",
        %{type: "public", material: %{public: public}, algorithm: algorithm} = key
      ) do
    key
    |> Crypto.jwk_attributes()
    |> Map.merge(%{kty: "AKP", alg: algorithm.name, pub: Crypto.encode64(public)})
  end

  # The formats of a private key give the seed: `:crypto` does not give it.
  def export_key(format, %{type: "private"}) when format in ["pkcs8", "raw-seed", "jwk"] do
    Crypto.error!("OperationError", "The library does not know the seed of the ML-KEM key.")
  end

  def export_key(format, _key) when format in ["spki", "raw-public", "pkcs8", "raw-seed"] do
    Crypto.error!("InvalidAccessError", "The key type does not match the format.")
  end

  def export_key(format, %{algorithm: %{name: name}}), do: Crypto.format_error!(format, name)

  def get_public_key(%{material: %{public: public}} = key, usages),
    do: Crypto.public_key(key, usages, @public_usages, %{public: public})

  # ---------------------------------------------------------------------------
  # Encapsulation and decapsulation
  # ---------------------------------------------------------------------------

  # The steps "encapsulate": the shared secret and the ciphertext. OpenSSL
  # does the encapsulation key check of FIPS 203, section 7.2, when it
  # reads the key.
  def encapsulate(_algorithm, %{type: "public", material: %{public: public}} = key) do
    {type, _oid, _size, _ciphertext} = Map.fetch!(@sets, key.algorithm.name)

    try do
      :crypto.encapsulate_key(type, public)
    rescue
      ErlangError -> Crypto.error!("OperationError", "The encapsulation key check failed.")
    else
      {shared_key, ciphertext} -> %{shared_key: shared_key, ciphertext: ciphertext}
    end
  end

  def encapsulate(_algorithm, _key), do: type_error!()

  # The steps "decapsulate". The decapsulation input check of FIPS 203,
  # section 7.3, refuses a ciphertext of a wrong size. A changed
  # ciphertext of the correct size gives a different secret, with no
  # error (the implicit rejection of FIPS 203).
  def decapsulate(_algorithm, %{type: "private", material: material} = key, ciphertext) do
    {type, _oid, _size, size} = Map.fetch!(@sets, key.algorithm.name)

    if byte_size(ciphertext) != size do
      Crypto.error!(
        "OperationError",
        "The ciphertext does not have the size of the parameter set."
      )
    end

    :crypto.decapsulate_key(type, material.private, ciphertext)
  end

  def decapsulate(_algorithm, _key, _ciphertext), do: type_error!()

  defp type_error! do
    Crypto.error!("InvalidAccessError", "The key type does not match the operation.")
  end
end
