defmodule Web.Internal.Crypto.OKP do
  @moduledoc false

  # The algorithms Ed25519 and X25519 of the Web Cryptography API, and
  # Ed448 and X448 of the Secure Curves in the Web Cryptography API, with
  # the EdDSA and the ECDH functions of `:crypto` (RFC 8032 and RFC 7748).
  #
  # The key material of a public key is `%{public: bytes}`. A private key
  # also has `private`: the private key of RFC 8032 or RFC 7748.

  alias Web.Internal.Crypto
  alias Web.Internal.Crypto.DER

  # The kind of `:crypto`, the curve, the object identifier of RFC 8410,
  # and the size of a key in bytes.
  @curves %{
    "Ed25519" => {:eddsa, :ed25519, {1, 3, 101, 112}, 32},
    "Ed448" => {:eddsa, :ed448, {1, 3, 101, 113}, 57},
    "X25519" => {:eddh, :x25519, {1, 3, 101, 110}, 32},
    "X448" => {:eddh, :x448, {1, 3, 101, 111}, 56}
  }

  defp usages(:eddsa), do: {["verify"], ["sign"]}
  defp usages(:eddh), do: {[], ["deriveKey", "deriveBits"]}

  # ---------------------------------------------------------------------------
  # The checks of the parameters
  # ---------------------------------------------------------------------------

  # The steps of each operation that need no key and no data. The
  # operation runs them, and `supports()` runs them alone: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`. The signature and the
  # verification check the context with `context!/1` at the same step.
  def check!(operation, algorithm, _length) when operation in ["sign", "verify"],
    do: context!(algorithm)

  # The steps of X25519 and X448 before the private key: the public key,
  # and the length of the shared secret.
  def check!("deriveBits", %{name: name, public: public}, length) do
    if public.type != "public" do
      Crypto.error!("InvalidAccessError", "The member public must be a public key.")
    end

    if public.algorithm.name != name do
      Crypto.error!("InvalidAccessError", "The member public is not a key of #{name}.")
    end

    {:eddh, _curve, _oid, size} = Map.fetch!(@curves, name)

    if length != nil and length > size * 8 do
      Crypto.error!("OperationError", "The length is greater than the length of the secret.")
    end

    :ok
  end

  def check!(_operation, _algorithm, _length), do: :ok

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  def generate_key(%{name: name}, extractable, usages) do
    {kind, curve, _oid, _size} = Map.fetch!(@curves, name)
    {public_usages, private_usages} = usages(kind)
    Crypto.allow_usages!(usages, public_usages ++ private_usages)
    {public, private} = :crypto.generate_key(kind, curve)
    algorithm = %{name: name}

    %{
      public_key:
        Crypto.key("public", true, algorithm, Crypto.intersect(usages, public_usages), %{
          public: public
        }),
      private_key:
        Crypto.key(
          "private",
          extractable,
          algorithm,
          Crypto.intersect(usages, private_usages),
          %{public: public, private: private}
        )
    }
  end

  def import_key(format, data, %{name: name}, extractable, usages) do
    {kind, _curve, oid, _size} = info = Map.fetch!(@curves, name)
    {public_usages, private_usages} = usages(kind)

    {type, material} =
      case format do
        raw when raw in ["raw", "raw-public"] ->
          Crypto.allow_usages!(usages, public_usages)
          {"public", %{public: sized!(data, info)}}

        "spki" ->
          Crypto.allow_usages!(usages, public_usages)

          case DER.spki(data) do
            {:ok, ^oid, :absent, key} ->
              {"public", %{public: sized!(key, info)}}

            _other ->
              Crypto.error!("DataError", "The data is not a SubjectPublicKeyInfo of #{name}.")
          end

        "pkcs8" ->
          Crypto.allow_usages!(usages, private_usages)
          {"private", import_pkcs8(data, name, info)}

        "jwk" ->
          private? = Map.has_key?(data, :d)
          Crypto.allow_usages!(usages, if(private?, do: private_usages, else: public_usages))
          import_jwk(data, name, info, extractable, usages, private?)

        other ->
          Crypto.format_error!(other, name)
      end

    Crypto.key(type, extractable, %{name: name}, Crypto.normalize_usages(usages), material)
  end

  defp sized!(bytes, {_kind, _curve, _oid, size}) when byte_size(bytes) == size, do: bytes

  defp sized!(_bytes, _info) do
    Crypto.error!("DataError", "The key does not have the size of the curve.")
  end

  # RFC 8410, section 7: the private key is `CurvePrivateKey ::= OCTET
  # STRING` in the `OCTET STRING` of the `PrivateKeyInfo`.
  defp import_pkcs8(data, name, {_kind, _curve, oid, _size} = info) do
    with {:ok, ^oid, :absent, key} <- DER.pkcs8(data),
         {:ok, 0x04, private} <- DER.single(key) do
      private!(sized!(private, info), info)
    else
      _other -> Crypto.error!("DataError", "The data is not a PrivateKeyInfo of #{name}.")
    end
  end

  defp private!(private, {kind, curve, _oid, _size}) do
    {public, _private} = :crypto.generate_key(kind, curve, private)
    %{public: public, private: private}
  end

  defp import_jwk(jwk, name, {kind, _curve, _oid, _size} = info, extractable, usages, private?) do
    use = if kind == :eddsa, do: "sig", else: "enc"

    Crypto.check_jwk!(jwk, "OKP", use, usages, extractable)

    if Map.get(jwk, :crv) != name do
      Crypto.error!("DataError", "The member crv of the JWK is not #{name}.")
    end

    if kind == :eddsa and Map.has_key?(jwk, :alg) and jwk.alg not in [name, "EdDSA"] do
      Crypto.error!("DataError", "The member alg of the JWK is not valid.")
    end

    public = sized!(Crypto.decode64!(jwk, :x), info)

    if private? do
      material = private!(sized!(Crypto.decode64!(jwk, :d), info), info)

      if material.public != public do
        Crypto.error!("DataError", "The member x of the JWK does not match the member d.")
      end

      {"private", material}
    else
      {"public", %{public: public}}
    end
  end

  def export_key(raw, %{type: "public", material: %{public: public}})
      when raw in ["raw", "raw-public"],
      do: public

  def export_key("spki", %{type: "public", material: %{public: public}, algorithm: %{name: name}}) do
    {_kind, _curve, oid, _size} = Map.fetch!(@curves, name)
    DER.encode_spki(oid, nil, public)
  end

  def export_key("pkcs8", %{
        type: "private",
        material: %{private: private},
        algorithm: %{name: name}
      }) do
    {_kind, _curve, oid, _size} = Map.fetch!(@curves, name)
    DER.encode_pkcs8(oid, nil, DER.encode_octet_string(private))
  end

  def export_key(format, _key) when format in ["raw", "raw-public", "spki", "pkcs8"] do
    Crypto.error!("InvalidAccessError", "The key type does not match the format.")
  end

  def export_key("jwk", %{material: material, algorithm: %{name: name}} = key) do
    {kind, _curve, _oid, _size} = Map.fetch!(@curves, name)

    jwk =
      key
      |> Crypto.jwk_attributes()
      |> Map.merge(%{kty: "OKP", crv: name, x: Crypto.encode64(material.public)})

    jwk = if kind == :eddsa, do: Map.put(jwk, :alg, name), else: jwk

    case material do
      %{private: private} -> Map.put(jwk, :d, Crypto.encode64(private))
      _public -> jwk
    end
  end

  def export_key(format, %{algorithm: %{name: name}}), do: Crypto.format_error!(format, name)

  def get_public_key(%{algorithm: %{name: name}, material: %{public: public}} = key, usages) do
    {kind, _curve, _oid, _size} = Map.fetch!(@curves, name)
    {public_usages, _private_usages} = usages(kind)
    Crypto.public_key(key, usages, public_usages, %{public: public})
  end

  # ---------------------------------------------------------------------------
  # Ed25519 and Ed448
  # ---------------------------------------------------------------------------

  def sign(algorithm, %{type: "private", material: material, algorithm: %{name: name}}, data) do
    context!(algorithm)
    {:eddsa, curve, _oid, _size} = Map.fetch!(@curves, name)
    :crypto.sign(:eddsa, :none, data, [material.private, curve])
  end

  def sign(_algorithm, _key, _data), do: type_error!()

  def verify(
        algorithm,
        %{type: "public", material: %{public: public}, algorithm: %{name: name}},
        signature,
        data
      ) do
    context!(algorithm)
    {:eddsa, curve, _oid, size} = Map.fetch!(@curves, name)

    byte_size(signature) == 2 * size and
      not small_order?(name, public) and
      not small_order?(name, binary_part(signature, 0, size)) and
      :crypto.verify(:eddsa, :none, data, signature, [public, curve])
  end

  def verify(_algorithm, _key, _signature, _data), do: type_error!()

  # The Standard refuses a public key or a point R (the first half of the
  # signature) of small order, and OpenSSL does not. A point of small order
  # has the y coordinate 0, 1, or -1, or on Ed25519 also the y coordinate
  # of a point of order 8 or its negative ("Taming the many EdDSAs",
  # table 6.1). The check reduces y modulo p: thus it also finds the
  # encodings that are not canonical.
  @ed25519_p 2 ** 255 - 19
  @ed25519_y8 0x7A03AC9277FDC74EC6CC392CFA53202A0F67100D760B3CBA4FD84D3D706A17C7
  @ed448_p 2 ** 448 - 2 ** 224 - 1

  defp small_order?("Ed25519", <<value::little-size(256)>>) do
    rem(rem(value, 2 ** 255), @ed25519_p) in [
      0,
      1,
      @ed25519_p - 1,
      @ed25519_y8,
      @ed25519_p - @ed25519_y8
    ]
  end

  defp small_order?("Ed448", <<y::little-size(448), _sign>>) do
    rem(y, @ed448_p) in [0, 1, @ed448_p - 1]
  end

  # `:crypto` has no context of Ed448 (RFC 8032, section 5.2): only the
  # empty context.
  defp context!(%{context: context}) when context not in [nil, <<>>] do
    Crypto.error!("NotSupportedError", "The library does not support a context of Ed448.")
  end

  defp context!(_algorithm), do: :ok

  # ---------------------------------------------------------------------------
  # X25519 and X448
  # ---------------------------------------------------------------------------

  # The name of the public key is the name of the algorithm (see
  # `check!/3`), and the name of the key is that name too (see
  # `Web.SubtleCrypto`).
  def derive_bits(%{public: public} = algorithm, key, length) do
    check!("deriveBits", algorithm, length)

    if key.type != "private" do
      type_error!()
    end

    {:eddh, curve, _oid, _size} = Map.fetch!(@curves, key.algorithm.name)
    Crypto.take_bits(shared_secret(public.material.public, key.material.private, curve), length)
  end

  # RFC 7748, section 6: a public key of small order gives the value zero.
  # OpenSSL refuses to give that value.
  defp shared_secret(public, private, curve) do
    :crypto.compute_key(:eddh, public, private, curve)
  rescue
    ErlangError -> Crypto.error!("OperationError", "The shared secret is zero.")
  end

  defp type_error! do
    Crypto.error!("InvalidAccessError", "The key type does not match the operation.")
  end
end
