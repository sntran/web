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
  #   * `seed`: the seed ξ of 32 bytes. `:crypto.sign/5` signs with
  #     `{:seed, seed}`;
  #   * `private`: the private key in the expanded form of FIPS 204.
  #     `:crypto.sign/5` signs with it when it is known: this costs less
  #     than a signature with the seed.
  #
  # Crypto 5.11 (Erlang/OTP 29.2) adds two functions. `put_functions/0`
  # probes for each one when the application starts, and `functions/0`
  # gives the result:
  #
  #   * `seed`: `:crypto.generate_key/3` gives the public key and the
  #     expanded private key of a seed (OTP-20548). A generated key then
  #     has its seed, and a private key from a seed has its public key;
  #   * `context`: `:crypto.sign/5` and `:crypto.verify/6` take the option
  #     `context_string` (OTP-20368).
  #
  # Without these functions (Crypto 5.10, Erlang/OTP 29.1 and earlier),
  # these are the limits of `:crypto`:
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
  #
  # When each supported node has Crypto 5.11 or later, the paths for a
  # node without these functions can go.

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

  @doc """
  The names of the parameter sets that `:crypto` of the node does not have.
  See `Web.Internal.Crypto.MLKEM.absent/0`.
  """
  @spec absent() :: [String.t()]
  def absent do
    public_keys = :crypto.supports(:public_keys)
    for {name, {type, _oid, _size}} <- @sets, type not in public_keys, do: name
  end

  @functions_key {__MODULE__, :functions}

  @doc """
  Probes for each function of `:crypto` that Crypto 5.11 (Erlang/OTP
  29.2) adds for ML-DSA, and keeps the result for `functions/0`.
  `Web.Internal.Crypto.Algorithm.put_registry/0` calls it when the
  application starts. A probe calls the function: thus the result is also
  correct for a build with a different OpenSSL, and for a later
  maintenance version of Erlang/OTP that gets the function.
  """
  @spec put_functions() :: :ok
  def put_functions do
    :persistent_term.put(@functions_key, %{seed: seed?(), context: context?()})
  end

  @doc """
  The functions of `:crypto` of this node that Crypto 5.11 (Erlang/OTP
  29.2) adds: `seed` (a key pair from a seed) and `context` (the option
  `context_string`). An operation reads them one time.
  """
  @spec functions() :: %{seed: boolean(), context: boolean()}
  def functions, do: :persistent_term.get(@functions_key)

  # The seed of the probes.
  @probe_seed <<0::256>>

  # Crypto 5.11 (Erlang/OTP 29.2): `:crypto.generate_key/3` gives the key
  # pair of `{:seed, seed}`. An earlier version raises an error.
  defp seed? do
    match?({_public, _private}, :crypto.generate_key(:mldsa44, [], {:seed, @probe_seed}))
  rescue
    _error -> false
  end

  # Crypto 5.11 (Erlang/OTP 29.2): `:crypto.verify/6` takes the option
  # `context_string`. An earlier version raises an error for each option.
  # Each byte string of 1312 bytes is a public key of ML-DSA-44, and an
  # empty signature does not verify: the probe costs little.
  defp context? do
    is_boolean(:crypto.verify(:mldsa44, :none, <<>>, <<>>, <<0::10_496>>, context_string: <<0>>))
  rescue
    _error -> false
  end

  # The steps of each operation that need no key and no data. The
  # operation runs them, and `supports()` runs them alone: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`.
  def check!(operation, algorithm, _length) when operation in ["sign", "verify"],
    do: context!(algorithm, functions())

  def check!(_operation, _algorithm, _length), do: :ok

  # A context has at most 255 bytes (FIPS 204, section 5.2). Without the
  # option `context_string` (Crypto 5.10 and earlier), `:crypto` signs
  # only with the empty context.
  defp context!(%{context: context}, _functions)
       when is_binary(context) and byte_size(context) > 255 do
    Crypto.error!("OperationError", "The context of ML-DSA has more than 255 bytes.")
  end

  defp context!(%{context: context}, %{context: false}) when context not in [nil, <<>>] do
    Crypto.error!("NotSupportedError", "The library does not support a context of ML-DSA.")
  end

  defp context!(_algorithm, _functions), do: :ok

  # Crypto 5.11 (Erlang/OTP 29.2): the option `context_string` for a
  # context that is not empty. `context!/2` allows such a context only on
  # a node with the option. An empty context is the same as no option, and
  # Crypto 5.10 refuses each option.
  defp options(%{context: context}) when context not in [nil, <<>>],
    do: [context_string: context]

  defp options(_algorithm), do: []

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  def generate_key(%{name: name}, extractable, usages) do
    Crypto.allow_usages!(usages, @public_usages ++ @private_usages)
    {type, _oid, _size} = Map.fetch!(@sets, name)
    %{public: public} = material = generated(type, functions())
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
          material
        )
    }
  end

  # Crypto 5.11 (Erlang/OTP 29.2): the key pair of a random seed. The
  # private key has its seed, thus each format can export it.
  defp generated(type, %{seed: true}), do: of_seed(type, :crypto.strong_rand_bytes(@seed_size))

  # Crypto 5.10 and earlier: `:crypto` does not give the seed of the key
  # that it generates.
  defp generated(type, %{seed: false}) do
    {public, private} = :crypto.generate_key(type, [])
    %{public: public, seed: nil, private: private}
  end

  # Crypto 5.11 (Erlang/OTP 29.2): the public key and the expanded private
  # key of a seed.
  defp of_seed(type, seed) do
    {public, private} = :crypto.generate_key(type, [], {:seed, seed})
    %{public: public, seed: seed, private: private}
  end

  # The key material of a seed alone. Crypto 5.10 and earlier cannot give
  # its public key: the key has only the seed.
  defp seed_material({type, _oid, _size}, seed, %{seed: true}), do: of_seed(type, seed)
  defp seed_material(_info, seed, %{seed: false}), do: %{public: nil, seed: seed, private: nil}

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
          {"private", seed_material(info, seed!(data), functions())}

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

  defp private_key!(0x80, seed, info), do: seed_material(info, seed!(seed), functions())

  defp private_key!(0x04, _expanded, _info) do
    Crypto.error!("NotSupportedError", "The library does not support an expanded ML-DSA key.")
  end

  defp private_key!(0x30, content, {type, _oid, _size}) do
    case DER.elements(content) do
      {:ok, [{0x04, seed}, {0x04, private}]} when byte_size(seed) == @seed_size ->
        both!(type, seed, private, functions())

      _other ->
        not_private_key!()
    end
  end

  defp private_key!(_tag, _content, _info), do: not_private_key!()

  defp not_private_key! do
    Crypto.error!("DataError", "The private key is not an ML-DSA private key.")
  end

  # The form "both". Crypto 5.11 (Erlang/OTP 29.2): the expanded key of
  # the seed must be the expanded key of the data, as the check of the
  # seed of RFC 9881 specifies.
  defp both!(type, seed, private, %{seed: true}) do
    material = of_seed(type, seed)

    if material.private != private do
      Crypto.error!("DataError", "The expanded private key does not match the seed.")
    end

    material
  end

  # Crypto 5.10 and earlier: `:crypto` gives the public key of the
  # expanded key, and a signature with the seed must verify with that
  # public key.
  defp both!(type, seed, private, %{seed: false}) do
    case public_key(type, private) do
      {:ok, public} ->
        matching!(type, seed, public)
        %{public: public, seed: seed, private: private}

      :error ->
        not_private_key!()
    end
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

  # Crypto 5.10 and earlier: the public key `public` is the public key of
  # the seed when a signature with the seed verifies with it. `:crypto`
  # cannot give the public key of a seed.
  defp matching!(type, seed, public) do
    signature = :crypto.sign(type, :none, <<>>, {:seed, seed})
    if not :crypto.verify(type, :none, <<>>, signature, public), do: mismatch!()
    :ok
  end

  defp mismatch!, do: Crypto.error!("DataError", "The public key does not match the seed.")

  defp import_jwk(jwk, name, {type, _oid, _size} = info, extractable, usages) do
    private? = Map.has_key?(jwk, :priv)
    Crypto.allow_usages!(usages, if(private?, do: @private_usages, else: @public_usages))
    MLKEM.check_jwk!(jwk, name, "sig", usages, extractable)

    if private? do
      seed = seed!(Crypto.decode64!(jwk, :priv))
      public = sized!(Crypto.decode64!(jwk, :pub), info)
      {"private", jwk_material(type, seed, public, functions())}
    else
      {"public", %{public: sized!(Crypto.decode64!(jwk, :pub), info)}}
    end
  end

  # Crypto 5.11 (Erlang/OTP 29.2): the public key of the seed must be the
  # member `pub`.
  defp jwk_material(type, seed, public, %{seed: true}) do
    material = of_seed(type, seed)
    if material.public != public, do: mismatch!()
    material
  end

  # Crypto 5.10 and earlier: a signature with the seed must verify with
  # the member `pub`.
  defp jwk_material(type, seed, public, %{seed: false}) do
    matching!(type, seed, public)
    %{public: public, seed: seed, private: nil}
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
    context!(algorithm, functions())
    {type, _oid, _size} = Map.fetch!(@sets, name)
    :crypto.sign(type, :none, data, signing_key(material), options(algorithm))
  end

  def sign(_algorithm, _key, _data), do: type_error!()

  # The expanded private key when it is known: OpenSSL loads it in less
  # time than it makes the key of the seed.
  defp signing_key(%{private: private}) when is_binary(private), do: private
  defp signing_key(%{seed: seed}), do: {:seed, seed}

  def verify(
        algorithm,
        %{type: "public", material: %{public: public}, algorithm: %{name: name}},
        signature,
        data
      ) do
    context!(algorithm, functions())
    {type, _oid, _size} = Map.fetch!(@sets, name)
    :crypto.verify(type, :none, data, signature, public, options(algorithm))
  end

  def verify(_algorithm, _key, _signature, _data), do: type_error!()

  defp type_error! do
    Crypto.error!("InvalidAccessError", "The key type does not match the operation.")
  end
end
