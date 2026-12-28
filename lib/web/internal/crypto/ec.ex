defmodule Web.Internal.Crypto.EC do
  @moduledoc false

  # The algorithms ECDSA and ECDH of the Web Cryptography API, on the
  # curves P-256, P-384, and P-521, with the functions of `:crypto`.
  #
  # The key material of a public key is the point in its uncompressed form
  # (SEC 1, section 2.3.3): `%{point: point}`. A private key also has the
  # scalar, with the full size of the curve: `%{point: point, d: d}`.
  #
  # WebCrypto gives an ECDSA signature as `r || s`, each with the size of
  # the curve. `:crypto` gives and takes the DER form of RFC 3279: the
  # functions below convert.

  import Bitwise

  alias Web.Internal.Crypto
  alias Web.Internal.Crypto.DER

  @ec_public_key {1, 2, 840, 10_045, 2, 1}
  @ec_dh {1, 3, 132, 1, 12}

  @curves %{
    "P-256" => {:secp256r1, {1, 2, 840, 10_045, 3, 1, 7}, 32},
    "P-384" => {:secp384r1, {1, 3, 132, 0, 34}, 48},
    "P-521" => {:secp521r1, {1, 3, 132, 0, 35}, 66}
  }

  @oids Map.new(@curves, fn {name, {_curve, oid, _size}} -> {oid, name} end)

  defp usages("ECDSA"), do: {["verify"], ["sign"]}
  defp usages("ECDH"), do: {[], ["deriveKey", "deriveBits"]}

  # ---------------------------------------------------------------------------
  # The checks of the parameters
  # ---------------------------------------------------------------------------

  # The steps of each operation that need no key and no data. The
  # operation runs them, and `supports()` runs them alone: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`. The generation and the
  # import check the curve with `curve!/1`, and the signature and the
  # verification check the hash with `hash_type!/1`, at the same step.
  def check!(operation, %{named_curve: named_curve}, _length)
      when operation in ["generateKey", "importKey"] do
    curve!(named_curve)
    :ok
  end

  def check!(operation, %{hash: hash}, _length) when operation in ["sign", "verify"] do
    _type = hash_type!(hash)
    :ok
  end

  # The steps of ECDH before the private key: the public key, and the
  # largest length of its curve.
  def check!("deriveBits", %{name: name, public: public}, length) do
    if public.type != "public" do
      Crypto.error!("InvalidAccessError", "The member public must be a public key.")
    end

    if public.algorithm.name != name do
      Crypto.error!("InvalidAccessError", "The member public is not a key of #{name}.")
    end

    {_curve, _oid, size} = curve!(public.algorithm.named_curve)

    if length != nil and length > size * 8 do
      Crypto.error!("OperationError", "The length is greater than the length of the secret.")
    end

    :ok
  end

  def check!(_operation, _algorithm, _length), do: :ok

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  def generate_key(%{name: name, named_curve: named_curve}, extractable, usages) do
    {public_usages, private_usages} = usages(name)
    Crypto.allow_usages!(usages, public_usages ++ private_usages)
    {curve, _oid, size} = curve!(named_curve)
    {point, d} = :crypto.generate_key(:ecdh, curve)
    algorithm = %{name: name, named_curve: named_curve}

    %{
      public_key:
        Crypto.key("public", true, algorithm, Crypto.intersect(usages, public_usages), %{
          point: point
        }),
      private_key:
        Crypto.key(
          "private",
          extractable,
          algorithm,
          Crypto.intersect(usages, private_usages),
          %{point: point, d: Crypto.pad(d, size)}
        )
    }
  end

  defp curve!(named_curve) do
    case Map.fetch(@curves, named_curve) do
      {:ok, curve} ->
        curve

      :error ->
        Crypto.error!("NotSupportedError", "The curve #{inspect(named_curve)} is not supported.")
    end
  end

  def import_key(format, data, %{name: name, named_curve: named_curve}, extractable, usages) do
    # The Standard checks the curve of the algorithm first.
    curve = curve!(named_curve)
    {public_usages, private_usages} = usages(name)

    {type, material} =
      case format do
        raw when raw in ["raw", "raw-public"] ->
          Crypto.allow_usages!(usages, public_usages)
          {"public", %{point: point!(data, curve)}}

        "spki" ->
          Crypto.allow_usages!(usages, public_usages)
          {"public", import_spki(data, name, named_curve)}

        "pkcs8" ->
          Crypto.allow_usages!(usages, private_usages)
          {"private", import_pkcs8(data, name, named_curve)}

        "jwk" ->
          private? = Map.has_key?(data, :d)
          Crypto.allow_usages!(usages, if(private?, do: private_usages, else: public_usages))
          import_jwk(data, name, named_curve, extractable, usages, private?)

        other ->
          Crypto.format_error!(other, name)
      end

    algorithm = %{name: name, named_curve: named_curve}
    Crypto.key(type, extractable, algorithm, Crypto.normalize_usages(usages), material)
  end

  # The algorithm identifier of a key: `id-ecPublicKey`, or `id-ecDH` for
  # ECDH, with a named curve.
  defp key_curve(arcs, params, name) do
    with true <- arcs == @ec_public_key or (name == "ECDH" and arcs == @ec_dh),
         {0x06, oid} <- params,
         {:ok, oid} <- DER.oid(oid) do
      Map.get(@oids, oid, :unknown)
    else
      _other -> Crypto.error!("DataError", "The key is not an EC key with a named curve.")
    end
  end

  defp same_curve!(:unknown, _named_curve) do
    Crypto.error!("DataError", "The curve of the key is not supported.")
  end

  defp same_curve!(curve, named_curve) when curve == named_curve, do: curve!(curve)

  defp same_curve!(_curve, _named_curve) do
    Crypto.error!("DataError", "The curve of the key does not match the algorithm.")
  end

  defp import_spki(data, name, named_curve) do
    case DER.spki(data) do
      {:ok, arcs, params, key} ->
        curve = same_curve!(key_curve(arcs, params, name), named_curve)
        %{point: point!(key, curve)}

      :error ->
        Crypto.error!("DataError", "The data is not a SubjectPublicKeyInfo.")
    end
  end

  defp import_pkcs8(data, name, named_curve) do
    case DER.pkcs8(data) do
      {:ok, arcs, params, key} ->
        {_curve, oid, _size} = curve = same_curve!(key_curve(arcs, params, name), named_curve)
        ec_private_key!(key, curve, oid)

      :error ->
        Crypto.error!("DataError", "The data is not a PrivateKeyInfo.")
    end
  end

  # RFC 5915: `ECPrivateKey ::= SEQUENCE { version INTEGER { 1 }, privateKey
  # OCTET STRING, parameters [0] ECParameters OPTIONAL, publicKey [1] BIT
  # STRING OPTIONAL }`.
  defp ec_private_key!(bytes, curve, oid) do
    with {:ok, [{0x02, <<1>>}, {0x04, d} | rest]} <- DER.sequence(bytes),
         {:ok, public} <- optional_fields(rest, oid) do
      private!(d, public, curve)
    else
      _other -> Crypto.error!("DataError", "The data is not an ECPrivateKey.")
    end
  end

  defp optional_fields([{0xA0, params} | rest], oid) do
    with {:ok, 0x06, content} <- DER.single(params),
         {:ok, ^oid} <- DER.oid(content) do
      optional_fields(rest, oid)
    else
      _other -> :error
    end
  end

  defp optional_fields([{0xA1, public}], _oid) do
    with {:ok, 0x03, content} <- DER.single(public), do: DER.bit_string(content)
  end

  defp optional_fields([], _oid), do: {:ok, nil}
  defp optional_fields(_rest, _oid), do: :error

  # The private key with its public point. A public point of the input must
  # be the point of the scalar.
  defp private!(d, public, {curve, _oid, size} = info) do
    params = :crypto.ec_curve(curve)
    {_field, _curve, _base, order, _cofactor} = params
    order = :binary.decode_unsigned(order)
    scalar = :binary.decode_unsigned(d)

    if byte_size(d) > size or scalar < 1 or scalar >= order do
      Crypto.error!("DataError", "The private key is not valid.")
    end

    d = Crypto.pad(d, size)
    {point, _d} = :crypto.generate_key(:ecdh, curve, d)

    if public != nil and point!(public, info) != point do
      Crypto.error!("DataError", "The public key does not match the private key.")
    end

    %{point: point, d: d}
  end

  defp import_jwk(jwk, name, named_curve, extractable, usages, private?) do
    use = if name == "ECDSA", do: "sig", else: "enc"
    Crypto.check_jwk!(jwk, "EC", use, usages, extractable)
    if name == "ECDSA", do: check_alg!(Map.get(jwk, :alg), named_curve)

    if Map.get(jwk, :crv) != named_curve do
      Crypto.error!("DataError", "The member crv of the JWK does not match the algorithm.")
    end

    {_curve, _oid, size} = curve = curve!(named_curve)
    x = Crypto.decode64!(jwk, :x)
    y = Crypto.decode64!(jwk, :y)

    if byte_size(x) != size or byte_size(y) != size do
      Crypto.error!("DataError", "The coordinates of the JWK do not have the size of the curve.")
    end

    point = point!(<<4, x::binary, y::binary>>, curve)

    if private? do
      d = Crypto.decode64!(jwk, :d)

      if byte_size(d) != size do
        Crypto.error!("DataError", "The member d of the JWK does not have the size of the curve.")
      end

      {"private", private!(d, point, curve)}
    else
      {"public", %{point: point}}
    end
  end

  # The member `alg` of an ECDSA key, when it is present, gives the curve.
  defp check_alg!(nil, _named_curve), do: :ok

  defp check_alg!(alg, named_curve) do
    case Map.fetch(%{"ES256" => "P-256", "ES384" => "P-384", "ES512" => "P-521"}, alg) do
      {:ok, ^named_curve} -> :ok
      _other -> Crypto.error!("DataError", "The member alg of the JWK does not match the curve.")
    end
  end

  # SEC 1, section 2.3.4: a point in the uncompressed or the compressed
  # form, on the curve. The result has the uncompressed form.
  defp point!(bytes, {curve, _oid, size}) do
    {{:prime_field, p}, {a, b, _seed}, _base, _order, _cofactor} = :crypto.ec_curve(curve)
    [p, a, b] = Enum.map([p, a, b], &:binary.decode_unsigned/1)

    {x, y} =
      case bytes do
        <<4, x::binary-size(^size), y::binary-size(^size)>> ->
          {:binary.decode_unsigned(x), :binary.decode_unsigned(y)}

        <<prefix, x::binary-size(^size)>> when prefix in [2, 3] ->
          x = :binary.decode_unsigned(x)
          {x, decompress!(x, prefix - 2, p, a, b)}

        _other ->
          Crypto.error!("DataError", "The data is not a point of the curve.")
      end

    if x >= p or y >= p or rem(y * y - (x * x * x + a * x + b), p) != 0 do
      Crypto.error!("DataError", "The data is not a point of the curve.")
    end

    <<4, Crypto.pad(:binary.encode_unsigned(x), size)::binary,
      Crypto.pad(:binary.encode_unsigned(y), size)::binary>>
  end

  # The square root modulo p, for p = 3 (mod 4): each curve here has such a
  # p.
  defp decompress!(x, parity, p, a, b) do
    alpha = Integer.mod(x * x * x + a * x + b, p)
    beta = :binary.decode_unsigned(:crypto.mod_pow(alpha, div(p + 1, 4), p))

    if Integer.mod(beta * beta, p) != alpha do
      Crypto.error!("DataError", "The data is not a point of the curve.")
    end

    if (beta &&& 1) == parity, do: beta, else: p - beta
  end

  def export_key(raw, %{type: "public", material: %{point: point}})
      when raw in ["raw", "raw-public"],
      do: point

  def export_key("spki", %{type: "public", material: %{point: point}, algorithm: algorithm}) do
    {_curve, oid, _size} = curve!(algorithm.named_curve)
    DER.encode_spki(@ec_public_key, DER.encode_oid(oid), point)
  end

  def export_key("pkcs8", %{type: "private", material: material, algorithm: algorithm}) do
    {_curve, oid, _size} = curve!(algorithm.named_curve)

    key =
      DER.sequence_of([
        DER.encode_integer(1),
        DER.encode_octet_string(material.d),
        DER.element(0xA1, DER.encode_bit_string(material.point))
      ])

    DER.encode_pkcs8(@ec_public_key, DER.encode_oid(oid), key)
  end

  def export_key(format, _key) when format in ["raw", "raw-public", "spki", "pkcs8"] do
    Crypto.error!("InvalidAccessError", "The key type does not match the format.")
  end

  def export_key("jwk", %{material: material, algorithm: algorithm} = key) do
    {_curve, _oid, size} = curve!(algorithm.named_curve)
    <<4, x::binary-size(^size), y::binary-size(^size)>> = material.point

    jwk =
      key
      |> Crypto.jwk_attributes()
      |> Map.merge(%{
        kty: "EC",
        crv: algorithm.named_curve,
        x: Crypto.encode64(x),
        y: Crypto.encode64(y)
      })

    case material do
      %{d: d} -> Map.put(jwk, :d, Crypto.encode64(d))
      _public -> jwk
    end
  end

  def export_key(format, %{algorithm: %{name: name}}), do: Crypto.format_error!(format, name)

  def get_public_key(%{algorithm: %{name: name}, material: %{point: point}} = key, usages) do
    {public_usages, _private_usages} = usages(name)
    Crypto.public_key(key, usages, public_usages, %{point: point})
  end

  # ---------------------------------------------------------------------------
  # ECDSA
  # ---------------------------------------------------------------------------

  def sign(%{hash: hash}, %{type: "private", material: %{d: d}, algorithm: algorithm}, data) do
    {curve, _oid, size} = curve!(algorithm.named_curve)
    der = :crypto.sign(:ecdsa, hash_type!(hash), data, [d, curve])
    {:ok, [{0x02, r}, {0x02, s}]} = DER.sequence(der)
    {:ok, r} = DER.integer(r)
    {:ok, s} = DER.integer(s)
    Crypto.pad(:binary.encode_unsigned(r), size) <> Crypto.pad(:binary.encode_unsigned(s), size)
  end

  def sign(_algorithm, _key, _data), do: type_error!()

  def verify(
        %{hash: hash},
        %{type: "public", material: %{point: point}, algorithm: algorithm},
        signature,
        data
      ) do
    {curve, _oid, size} = curve!(algorithm.named_curve)
    type = hash_type!(hash)

    case signature do
      <<r::binary-size(^size), s::binary-size(^size)>> ->
        der =
          DER.sequence_of([
            DER.encode_integer(:binary.decode_unsigned(r)),
            DER.encode_integer(:binary.decode_unsigned(s))
          ])

        :crypto.verify(:ecdsa, type, data, der, [point, curve])

      _other ->
        false
    end
  end

  def verify(_algorithm, _key, _signature, _data), do: type_error!()

  defp hash_type!(%{name: name}) do
    if Crypto.sha?(name),
      do: Crypto.hash_type(name),
      else: Crypto.error!("NotSupportedError", "ECDSA does not support #{name}.")
  end

  # ---------------------------------------------------------------------------
  # ECDH
  # ---------------------------------------------------------------------------

  def derive_bits(%{public: public} = params, key, length) do
    check!("deriveBits", params, length)

    if key.type != "private" do
      type_error!()
    end

    # The name of the public key is the name of the algorithm (see
    # `check!/3`), and the name of the key is that name too (see
    # `Web.SubtleCrypto`): only the curves can differ.
    if public.algorithm.named_curve != key.algorithm.named_curve do
      Crypto.error!("InvalidAccessError", "The public key does not match the private key.")
    end

    {curve, _oid, size} = curve!(key.algorithm.named_curve)

    secret =
      :crypto.compute_key(:ecdh, public.material.point, key.material.d, curve)
      |> Crypto.pad(size)

    Crypto.take_bits(secret, length)
  end

  defp type_error! do
    Crypto.error!("InvalidAccessError", "The key type does not match the operation.")
  end
end
