defmodule Web.Internal.Crypto.RSA do
  @moduledoc false

  # The algorithms RSASSA-PKCS1-v1_5, RSA-PSS, and RSA-OAEP of the Web
  # Cryptography API, with the RSA functions of `:crypto`.
  #
  # The key material is a map of integers: `n` and `e` for a public key,
  # and also `d`, `p`, `q`, `dp`, `dq`, and `qi` for a private key.

  import Bitwise

  alias Web.Internal.Crypto
  alias Web.Internal.Crypto.DER
  alias Web.Uint8Array

  @rsa_encryption {1, 2, 840, 113_549, 1, 1, 1}
  @private_fields [:d, :p, :q, :dp, :dq, :qi]

  # The limits of an RSA key, for the generation and for the import, as in
  # the browsers:
  #
  #   * the modulus has 512 bits or more: BoringSSL (Chrome) refuses a
  #     smaller modulus for the generation and for the import. A smaller
  #     modulus is easy to factor;
  #   * the modulus has at most 16384 bits: Chrome (BoringSSL) and Firefox
  #     (NSS) have the same limit;
  #   * the public exponent has at most 64 bits: Firefox (NSS) and OpenSSL
  #     have this limit; Chrome refuses an exponent of more than 33 bits.
  #
  # The cost of an operation grows faster than the size of the key: with no
  # limit, one public key of an attacker costs seconds of work for each
  # verification. A generation of a larger key also takes minutes. The
  # generation has more limits: see `check!/3`.
  @min_modulus 512
  @min_n 1 <<< (@min_modulus - 1)
  @max_modulus 16_384
  @max_n (1 <<< @max_modulus) - 1
  @max_exponent 0xFFFF_FFFF_FFFF_FFFF

  # The usages of the public key and of the private key.
  defp usages("RSA-OAEP"), do: {["encrypt", "wrapKey"], ["decrypt", "unwrapKey"]}
  defp usages(_name), do: {["verify"], ["sign"]}

  defp use_value("RSA-OAEP"), do: "enc"
  defp use_value(_name), do: "sig"

  # The member `alg` of a JSON Web Key for each hash.
  defp jwk_alg("RSASSA-PKCS1-v1_5", "SHA-" <> bits), do: "RS" <> bits
  defp jwk_alg("RSA-PSS", "SHA-" <> bits), do: "PS" <> bits
  defp jwk_alg("RSA-OAEP", "SHA-1"), do: "RSA-OAEP"
  defp jwk_alg("RSA-OAEP", "SHA-" <> bits), do: "RSA-OAEP-" <> bits

  # ---------------------------------------------------------------------------
  # The checks of the parameters
  # ---------------------------------------------------------------------------

  # The steps of each operation that need no key and no data. The
  # operation runs them, and `supports()` runs them alone: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`.
  #
  # The generation follows the steps "validate RSA key generation
  # parameters" of the Standard, with the limits of the library: a
  # modulus from 512 to 16384 bits, in whole bytes, and a public exponent
  # of at most 64 bits.
  def check!("generateKey", %{modulus_length: bits, public_exponent: exponent} = algorithm, _) do
    hash!(algorithm.hash)
    e = :binary.decode_unsigned(exponent)

    # The check of the size comes first: `1 <<< bits` needs a small `bits`.
    if bits < @min_modulus or bits > @max_modulus or rem(bits, 8) != 0 or e < 3 or
         e > @max_exponent or
         (e &&& 1) == 0 or e >= (1 <<< bits) - 1 do
      Crypto.error!(
        "OperationError",
        "The library cannot generate an RSA key with these parameters."
      )
    end

    :ok
  end

  def check!("importKey", %{hash: hash}, _length) do
    hash!(hash)
    :ok
  end

  def check!(_operation, _algorithm, _length), do: :ok

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  def generate_key(algorithm, extractable, usages) do
    %{name: name, modulus_length: bits, public_exponent: exponent, hash: hash} = algorithm
    {public_usages, private_usages} = usages(name)
    Crypto.allow_usages!(usages, public_usages ++ private_usages)
    check!("generateKey", algorithm, nil)
    hash_name = hash.name
    e = :binary.decode_unsigned(exponent)

    # The library checks the usages of the private key before the work of
    # the generation: the result is the same as the check of the Standard
    # after it, because the generation cannot fail.
    private_usages = Crypto.intersect(usages, private_usages)

    if private_usages == [] do
      Crypto.error!("SyntaxError", "The private key must have a usage.")
    end

    {_public, [made_e, n, d, p, q, dp, dq, qi]} = :crypto.generate_key(:rsa, {bits, e})

    # With OpenSSL 3, Crypto 5.10 (Erlang/OTP 29.1) and earlier can make a
    # key with a different public exponent when the exponent has more than
    # 32 bits (OTP-20515: fixed in Crypto 5.8.3.4, 5.10.1, and 5.11). The
    # private key then does not match the exponent of the request.
    if :binary.decode_unsigned(made_e) != e do
      Crypto.error!(
        "OperationError",
        "The library cannot generate an RSA key with this public exponent."
      )
    end

    [n, d, p, q, dp, dq, qi] = Enum.map([n, d, p, q, dp, dq, qi], &:binary.decode_unsigned/1)

    algorithm = %{
      name: name,
      modulus_length: bits,
      public_exponent: Uint8Array.from(exponent),
      hash: %{name: hash_name}
    }

    material = %{n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq, qi: qi}

    %{
      public_key:
        Crypto.key(
          "public",
          true,
          algorithm,
          Crypto.intersect(usages, public_usages),
          Map.take(material, [:n, :e])
        ),
      private_key: Crypto.key("private", extractable, algorithm, private_usages, material)
    }
  end

  defp hash!(%{name: name}) do
    if Crypto.sha?(name),
      do: name,
      else: Crypto.error!("NotSupportedError", "RSA does not support #{name}.")
  end

  def import_key(format, data, %{name: name, hash: hash} = algorithm, extractable, usages) do
    {public_usages, private_usages} = usages(name)
    check!("importKey", algorithm, nil)
    hash_name = hash.name

    {type, material} =
      case format do
        "spki" ->
          Crypto.allow_usages!(usages, public_usages)
          {"public", import_spki(data)}

        "pkcs8" ->
          Crypto.allow_usages!(usages, private_usages)
          {"private", import_pkcs8(data)}

        "jwk" ->
          private? = Map.has_key?(data, :d)
          Crypto.allow_usages!(usages, if(private?, do: private_usages, else: public_usages))
          import_jwk(data, name, hash_name, extractable, usages, private?)

        other ->
          Crypto.format_error!(other, name)
      end

    algorithm = %{
      name: name,
      modulus_length: bit_length(material.n),
      public_exponent: Uint8Array.from(:binary.encode_unsigned(material.e)),
      hash: %{name: hash_name}
    }

    Crypto.key(type, extractable, algorithm, Crypto.normalize_usages(usages), material)
  end

  defp import_spki(data) do
    with {:ok, @rsa_encryption, :null, key} <- DER.spki(data),
         {:ok, [{0x02, n}, {0x02, e}]} <- DER.sequence(key),
         {:ok, n} <- DER.integer(n),
         {:ok, e} <- DER.integer(e) do
      public!(%{n: n, e: e})
    else
      _other -> Crypto.error!("DataError", "The data is not an RSA SubjectPublicKeyInfo.")
    end
  end

  defp import_pkcs8(data) do
    with {:ok, @rsa_encryption, :null, key} <- DER.pkcs8(data),
         {:ok, [{0x02, <<0>>} | integers]} when length(integers) == 8 <- DER.sequence(key),
         true <- Enum.all?(integers, &match?({0x02, _content}, &1)),
         values = Enum.map(integers, fn {0x02, content} -> DER.integer(content) end),
         true <- Enum.all?(values, &match?({:ok, _value}, &1)) do
      [n, e, d, p, q, dp, dq, qi] = Enum.map(values, fn {:ok, value} -> value end)
      private!(%{n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq, qi: qi})
    else
      _other -> Crypto.error!("DataError", "The data is not an RSA PrivateKeyInfo.")
    end
  end

  defp import_jwk(jwk, name, hash_name, extractable, usages, private?) do
    Crypto.check_jwk!(jwk, "RSA", use_value(name), usages, extractable)

    case Map.fetch(jwk, :alg) do
      {:ok, alg} ->
        if alg != jwk_alg(name, hash_name) do
          Crypto.error!("DataError", "The member alg of the JWK does not match the hash.")
        end

      :error ->
        :ok
    end

    public = %{n: jwk_integer(jwk, :n), e: jwk_integer(jwk, :e)}

    if private? do
      if Map.has_key?(jwk, :oth) do
        Crypto.error!("DataError", "The library does not support an RSA key with more primes.")
      end

      {"private",
       private!(Map.merge(public, Map.new(@private_fields, &{&1, jwk_integer(jwk, &1)})))}
    else
      {"public", public!(public)}
    end
  end

  defp jwk_integer(jwk, member) do
    case Crypto.decode64!(jwk, member) do
      <<>> -> Crypto.error!("DataError", "The member #{member} of the JWK is empty.")
      bytes -> :binary.decode_unsigned(bytes)
    end
  end

  # The checks of a public key. The checks of the limits come first, and
  # cost little: the work of the other checks and of the operations then
  # has a limit.
  defp public!(%{n: n, e: e} = key) do
    if n > @max_n or e > @max_exponent do
      Crypto.error!(
        "DataError",
        "The library does not support an RSA key with a modulus of more than " <>
          "#{@max_modulus} bits or a public exponent of more than 64 bits."
      )
    end

    if n < @min_n do
      Crypto.error!(
        "DataError",
        "The library does not support an RSA key with a modulus of less than " <>
          "#{@min_modulus} bits."
      )
    end

    if n > 0 and (n &&& 1) == 1 and e > 1 and (e &&& 1) == 1 and e < n do
      key
    else
      Crypto.error!("DataError", "The RSA key is not valid.")
    end
  end

  # The checks of the parts of a private key with two primes (RFC 8017,
  # section 3.2). Each part is less than the modulus: the check comes before
  # the products, thus their work has a limit.
  defp private!(%{n: n} = key) do
    public!(Map.take(key, [:n, :e]))

    if Enum.all?(@private_fields, &(Map.fetch!(key, &1) < n)) and parts?(key),
      do: key,
      else: Crypto.error!("DataError", "The RSA key is not valid.")
  end

  defp parts?(%{n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq, qi: qi}) do
    p > 1 and q > 1 and p * q == n and dp == rem(d, p - 1) and dq == rem(d, q - 1) and
      rem(e * dp, p - 1) == 1 and rem(e * dq, q - 1) == 1 and rem(qi * q, p) == 1
  end

  defp bit_length(n) do
    <<first, _rest::binary>> = bytes = :binary.encode_unsigned(n)
    (byte_size(bytes) - 1) * 8 + length(Integer.digits(first, 2))
  end

  def export_key("spki", %{type: "public", material: key}) do
    DER.encode_spki(@rsa_encryption, DER.encode_null(), public_der(key))
  end

  def export_key("pkcs8", %{type: "private", material: key}) do
    integers =
      Enum.map(
        [0, key.n, key.e | Enum.map(@private_fields, &Map.fetch!(key, &1))],
        &DER.encode_integer/1
      )

    DER.encode_pkcs8(@rsa_encryption, DER.encode_null(), DER.sequence_of(integers))
  end

  def export_key(format, _key) when format in ["spki", "pkcs8"] do
    Crypto.error!("InvalidAccessError", "The key type does not match the format.")
  end

  def export_key(
        "jwk",
        %{material: key, algorithm: %{name: name, hash: %{name: hash}}} = crypto_key
      ) do
    fields = if Map.has_key?(key, :d), do: [:n, :e | @private_fields], else: [:n, :e]

    crypto_key
    |> Crypto.jwk_attributes()
    |> Map.merge(%{kty: "RSA", alg: jwk_alg(name, hash)})
    |> Map.merge(
      Map.new(fields, &{&1, Crypto.encode64(:binary.encode_unsigned(Map.fetch!(key, &1)))})
    )
  end

  def export_key(format, %{algorithm: %{name: name}}), do: Crypto.format_error!(format, name)

  def get_public_key(%{algorithm: %{name: name}, material: material} = key, usages) do
    {public_usages, _private_usages} = usages(name)
    Crypto.public_key(key, usages, public_usages, Map.take(material, [:n, :e]))
  end

  defp public_der(%{n: n, e: e}),
    do: DER.sequence_of([DER.encode_integer(n), DER.encode_integer(e)])

  # ---------------------------------------------------------------------------
  # Operations
  # ---------------------------------------------------------------------------

  def sign(algorithm, %{type: "private"} = key, data) do
    hash = Crypto.hash_type(key.algorithm.hash.name)
    :crypto.sign(:rsa, hash, data, private_key(key.material), options(algorithm, hash))
  rescue
    ErlangError -> Crypto.error!("OperationError", "The data cannot be signed.")
  end

  def sign(_algorithm, _key, _data), do: type_error!()

  def verify(algorithm, %{type: "public"} = key, signature, data) do
    hash = Crypto.hash_type(key.algorithm.hash.name)
    public = [key.material.e, key.material.n]
    :crypto.verify(:rsa, hash, data, signature, public, options(algorithm, hash))
  rescue
    ErlangError -> false
  end

  def verify(_algorithm, _key, _signature, _data), do: type_error!()

  defp options(%{name: "RSA-PSS", salt_length: salt}, hash),
    do: [rsa_padding: :rsa_pkcs1_pss_padding, rsa_pss_saltlen: salt, rsa_mgf1_md: hash]

  defp options(_algorithm, _hash), do: [rsa_padding: :rsa_pkcs1_padding]

  def encrypt(%{label: label}, %{type: "public"} = key, data) do
    options = oaep(key, label)
    :crypto.public_encrypt(:rsa, data, [key.material.e, key.material.n], options)
  rescue
    ErlangError -> Crypto.error!("OperationError", "The data cannot be encrypted.")
  end

  def encrypt(_algorithm, _key, _data), do: type_error!()

  def decrypt(%{label: label}, %{type: "private"} = key, data) do
    :crypto.private_decrypt(:rsa, data, private_key(key.material), oaep(key, label))
  rescue
    ErlangError -> Crypto.error!("OperationError", "The data cannot be decrypted.")
  end

  def decrypt(_algorithm, _key, _data), do: type_error!()

  defp oaep(key, label) do
    hash = Crypto.hash_type(key.algorithm.hash.name)

    [
      rsa_padding: :rsa_pkcs1_oaep_padding,
      rsa_oaep_md: hash,
      rsa_mgf1_md: hash,
      rsa_oaep_label: label || <<>>
    ]
  end

  defp private_key(key), do: [key.e, key.n, key.d, key.p, key.q, key.dp, key.dq, key.qi]

  defp type_error! do
    Crypto.error!("InvalidAccessError", "The key type does not match the operation.")
  end
end
