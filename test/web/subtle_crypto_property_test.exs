defmodule Web.SubtleCryptoPropertyTest do
  # The properties of the operations of `Web.SubtleCrypto`: a round trip
  # gives its input, and a changed byte makes a signature not valid.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.Crypto.DER
  alias Web.SubtleCrypto

  @hashes ["SHA-1", "SHA-256", "SHA-384", "SHA-512"]
  @curves ["P-256", "P-384", "P-521"]

  # An RSA key takes a long time to generate: each property uses the same
  # keys of 1024 bits.
  setup_all do
    rsa = fn name, usages ->
      algorithm = %{
        name: name,
        modulus_length: 1024,
        public_exponent: <<1, 0, 1>>,
        hash: "SHA-256"
      }

      await(SubtleCrypto.generate_key(algorithm, true, usages))
    end

    %{
      oaep: rsa.("RSA-OAEP", ["encrypt", "decrypt"]),
      pss: rsa.("RSA-PSS", ["sign", "verify"]),
      pkcs1: rsa.("RSASSA-PKCS1-v1_5", ["sign", "verify"])
    }
  end

  describe "encrypt and decrypt" do
    property "decrypt of the result of encrypt gives the input" do
      check all(
              {key, params} <- cipher(),
              data <- binary(max_length: 256)
            ) do
        ciphertext = await(SubtleCrypto.encrypt(params, key, data))
        assert bytes(SubtleCrypto.decrypt(params, key, ciphertext)) == data
      end
    end

    property "decrypt of the result of RSA-OAEP encrypt gives the input", %{oaep: pair} do
      check all(
              data <- binary(max_length: 62),
              label <- one_of([constant(nil), binary(max_length: 32)])
            ) do
        params = %{name: "RSA-OAEP", label: label}
        ciphertext = await(SubtleCrypto.encrypt(params, pair.public_key, data))
        assert bytes(SubtleCrypto.decrypt(params, pair.private_key, ciphertext)) == data
      end
    end

    property "a changed byte of an authenticated ciphertext gives an OperationError",
             %{oaep: pair} do
      check all(
              {key, params} <- authenticated(pair),
              data <- binary(max_length: 62),
              index <- non_negative_integer(),
              mask <- integer(1..255)
            ) do
        {encrypt_key, decrypt_key} = key
        ciphertext = bytes(SubtleCrypto.encrypt(params, encrypt_key, data))
        changed = change(ciphertext, index, mask)

        assert %Web.DOMException{name: "OperationError"} =
                 catch_exit(Web.await(SubtleCrypto.decrypt(params, decrypt_key, changed)))
      end
    end
  end

  describe "sign and verify" do
    property "verify of the result of sign gives true, and false for a changed byte",
             context do
      check all(
              {sign_key, verify_key, params} <- signer(context),
              data <- binary(max_length: 256),
              index <- non_negative_integer(),
              mask <- integer(1..255)
            ) do
        signature = bytes(SubtleCrypto.sign(params, sign_key, data))

        assert await(SubtleCrypto.verify(params, verify_key, signature, data))

        refute await(
                 SubtleCrypto.verify(params, verify_key, change(signature, index, mask), data)
               )

        refute await(SubtleCrypto.verify(params, verify_key, signature, data <> <<mask>>))
      end
    end
  end

  describe "export_key and import_key" do
    property "an import of an export gives the same key, for each format of the key",
             context do
      check all(key <- key(context)) do
        for format <- formats(key) do
          exported = export(format, key)

          imported =
            await(SubtleCrypto.import_key(format, exported, key.algorithm, true, key.usages))

          # The public exponent of an RSA key is a new `Web.Uint8Array`.
          assert {imported.type, plain(imported.algorithm), imported.usages} ==
                   {key.type, plain(key.algorithm), key.usages}

          assert export(format, imported) == exported, format
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # JSON Web Keys
  # ---------------------------------------------------------------------------

  describe "JSON Web Keys" do
    # A model of `JSON.parse`: the last copy of a member wins (audit L-20).
    property "unwrap_key gives the last copy of each repeated member of the JSON text" do
      wrapping =
        await(
          SubtleCrypto.import_key("raw", :binary.copy(<<7>>, 16), "AES-GCM", false, [
            "encrypt",
            "unwrapKey"
          ])
        )

      params = %{name: "AES-GCM", iv: :binary.copy(<<1>>, 12)}

      check all(
              keys <- list_of(binary(length: 16), min_length: 1, max_length: 4),
              exts <- list_of(boolean(), max_length: 3),
              order <- list_of(integer(), length: length(keys) + length(exts))
            ) do
        members =
          Enum.map(keys, &{"k", ~s|"#{Base.url_encode64(&1, padding: false)}"|}) ++
            Enum.map(exts, &{"ext", to_string(&1)})

        # A random sequence of the members. The model keeps the last copy.
        members =
          order |> Enum.zip(members) |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))

        model = Map.new(members)

        text =
          Enum.map_join([{"kty", ~s|"oct"|} | members], ",", fn {name, value} ->
            ~s|"#{name}":#{value}|
          end)

        wrapped =
          await(
            SubtleCrypto.encrypt(params, %{wrapping | usages: ["encrypt"]}, "{" <> text <> "}")
          )

        promise =
          SubtleCrypto.unwrap_key("jwk", wrapped, wrapping, params, "AES-GCM", true, ["encrypt"])

        if model["ext"] == "false" do
          assert %Web.Promise{state: {:rejected, %Web.DOMException{name: "DataError"}}} = promise
        else
          raw = to_string(await(SubtleCrypto.export_key("raw", await(promise))))
          assert ~s|"#{Base.url_encode64(raw, padding: false)}"| == model["k"]
        end
      end
    end

    # The model is the import of the same map with atom keys only.
    property "each member of a JWK can have an atom key or a text key" do
      hmac = %{name: "HMAC", hash: "SHA-256"}

      result = fn jwk ->
        try do
          SubtleCrypto.import_key("jwk", jwk, hmac, true, ["sign"]).state
        rescue
          error in Web.TypeError -> error.message
        end
      end

      members =
        optional_map(%{
          kty: member_of(["oct", "RSA", nil]),
          k: member_of(["AAECAwQFBgcICQoLDA0ODw", "AA==", 5, false, nil]),
          alg: member_of(["HS256", "HS512", nil]),
          use: member_of(["sig", "enc", nil]),
          ext: member_of([true, false, "true", nil]),
          key_ops: member_of([["sign"], ["verify"], "sign", nil]),
          oth: member_of([[], [%{r: "AQ"}], [%{r: 1}], [1], nil]),
          kid: member_of(["1", 1, nil])
        })

      check all(jwk <- members, texts <- list_of(member_of(Map.keys(jwk) ++ [:none]))) do
        mixed =
          Map.new(jwk, fn {name, value} ->
            if name in texts, do: {Atom.to_string(name), text_primes(value)}, else: {name, value}
          end)

        assert result.(mixed) == result.(jwk)
      end
    end

    # RFC 7515, section 2: no padding. RFC 4648, section 3.5: the unused
    # bits of the last character can be other than zero (audit L-21).
    property "a base64url member with padding is a DataError, and the unused bits do not count" do
      hmac = %{name: "HMAC", hash: "SHA-256"}
      import = &SubtleCrypto.import_key("jwk", %{kty: "oct", k: &1}, hmac, true, ["sign"])
      alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

      check all(bytes <- binary(min_length: 1, max_length: 40), unused <- integer(0..15)) do
        padded = Base.url_encode64(bytes)
        text = Base.url_encode64(bytes, padding: false)
        key = await(import.(text))
        assert to_string(await(SubtleCrypto.export_key("raw", key))) == bytes

        if padded != text do
          assert %Web.Promise{state: {:rejected, %Web.DOMException{name: "DataError"}}} =
                   import.(padded)

          # The last character has 2 or 4 unused bits. Each value of them
          # gives the same bytes.
          bits = if rem(byte_size(bytes), 3) == 1, do: 4, else: 2
          last = Enum.find_index(alphabet, &(&1 == :binary.last(text)))
          changed = Enum.at(alphabet, Bitwise.bor(last, rem(unused, Bitwise.bsl(1, bits))))
          other = binary_part(text, 0, byte_size(text) - 1) <> <<changed>>
          key = await(import.(other))
          assert to_string(await(SubtleCrypto.export_key("raw", key))) == bytes
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The limits of the library
  # ---------------------------------------------------------------------------

  describe "the limits of the library" do
    # `:crypto.pbkdf2_hmac/5` takes at most 2^31 - 1 iterations. The key
    # derivation fails before the call, and the error has no password.
    property "PBKDF2 with more than 2^31 - 1 iterations is an OperationError" do
      password = "pbkdf2-property-password"
      key = await(SubtleCrypto.import_key("raw", password, "PBKDF2", false, ["deriveBits"]))

      check all(
              iterations <-
                one_of([integer(1..2_147_483_647), integer(2_147_483_648..0xFFFF_FFFF)]),
              hash <- member_of(@hashes),
              max_runs: 50
            ) do
        algorithm = %{name: "PBKDF2", hash: hash, salt: "salt", iterations: iterations}
        supported? = iterations <= 2_147_483_647
        assert SubtleCrypto.supports("deriveBits", algorithm, 256) == supported?

        if not supported? do
          promise = SubtleCrypto.derive_bits(algorithm, key, 256)
          assert %Web.Promise{state: {:rejected, error}} = promise
          assert %Web.DOMException{name: "OperationError"} = error
          refute inspect(error) =~ password
        end
      end
    end

    # The import of an RSA public key checks the size of the modulus and of
    # the public exponent first: the other checks of a public key do not
    # find a random odd modulus. The smallest modulus is 512 bits, as in
    # BoringSSL (audit L-9).
    property "an RSA public key has a modulus of 512 to 16384 bits and an exponent of at most 64 bits" do
      check all(
              modulus_bits <-
                one_of([
                  integer(2..64),
                  integer(500..530),
                  integer(1_024..1_100),
                  integer(16_300..16_500)
                ]),
              exponent_bits <- one_of([integer(2..70), constant(17)]),
              low <- integer(0..0xFFFF_FFFF),
              format <- member_of(["spki", "jwk"]),
              max_runs: 100
            ) do
        top = Bitwise.bsl(1, modulus_bits - 1)
        n = Bitwise.bor(top + rem(Bitwise.bsl(low, 1), top), 1)
        e = Bitwise.bsl(1, exponent_bits - 1) + 1
        rsa = %{name: "RSASSA-PKCS1-v1_5", hash: "SHA-256"}
        promise = SubtleCrypto.import_key(format, rsa_public(format, n, e), rsa, true, ["verify"])

        cond do
          modulus_bits in 512..16_384 and exponent_bits <= 64 ->
            assert %Web.CryptoKey{algorithm: %{modulus_length: ^modulus_bits}} = await(promise)

          modulus_bits < 512 and exponent_bits <= 64 ->
            assert %Web.Promise{state: {:rejected, %Web.DOMException{} = error}} = promise
            assert error.name == "DataError"
            assert error.message =~ "less than 512 bits"

          true ->
            assert %Web.Promise{state: {:rejected, %Web.DOMException{name: "DataError"}}} =
                     promise
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Generators
  # ---------------------------------------------------------------------------

  # A secret key and the parameters of a cipher.
  defp cipher do
    one_of([
      gen all(length <- member_of([128, 192, 256]), iv <- binary(length: 16)) do
        {secret(%{name: "AES-CBC", length: length}), %{name: "AES-CBC", iv: iv}}
      end,
      gen all(
            length <- member_of([128, 192, 256]),
            counter <- binary(length: 16),
            bits <- integer(8..128)
          ) do
        {secret(%{name: "AES-CTR", length: length}),
         %{name: "AES-CTR", counter: counter, length: bits}}
      end,
      aes_gcm(),
      chacha20_poly1305()
    ])
  end

  defp aes_gcm do
    gen all(
          length <- member_of([128, 192, 256]),
          iv <- binary(min_length: 1, max_length: 64),
          tag_length <- member_of([nil, 32, 64, 96, 104, 112, 120, 128]),
          additional_data <- one_of([constant(nil), binary(max_length: 64)])
        ) do
      params = %{
        name: "AES-GCM",
        iv: iv,
        tag_length: tag_length,
        additional_data: additional_data
      }

      {secret(%{name: "AES-GCM", length: length}), params}
    end
  end

  defp chacha20_poly1305 do
    gen all(
          iv <- binary(length: 12),
          additional_data <- one_of([constant(nil), binary(max_length: 64)])
        ) do
      params = %{name: "ChaCha20-Poly1305", iv: iv, additional_data: additional_data}
      {secret("ChaCha20-Poly1305"), params}
    end
  end

  # The keys of encrypt and of decrypt, and the parameters, of a cipher with
  # authentication.
  defp authenticated(pair) do
    one_of([
      gen all({key, params} <- one_of([aes_gcm(), chacha20_poly1305()])) do
        {{key, key}, params}
      end,
      constant({{pair.public_key, pair.private_key}, %{name: "RSA-OAEP"}})
    ])
  end

  # The key that signs, the key that verifies, and the parameters.
  defp signer(context) do
    one_of([
      gen all(hash <- member_of(@hashes), length <- member_of([nil, 8, 256, 1024])) do
        key = secret(%{name: "HMAC", hash: hash, length: length}, ["sign", "verify"])
        {key, key, "HMAC"}
      end,
      gen all(curve <- member_of(@curves), hash <- member_of(@hashes)) do
        pair = pair(%{name: "ECDSA", named_curve: curve}, ["sign", "verify"])
        {pair.private_key, pair.public_key, %{name: "ECDSA", hash: hash}}
      end,
      gen all(name <- member_of(["Ed25519", "Ed448"])) do
        pair = pair(name, ["sign", "verify"])
        {pair.private_key, pair.public_key, name}
      end,
      gen all(salt_length <- integer(0..94)) do
        {context.pss.private_key, context.pss.public_key,
         %{name: "RSA-PSS", salt_length: salt_length}}
      end,
      constant({context.pkcs1.private_key, context.pkcs1.public_key, "RSASSA-PKCS1-v1_5"})
    ])
  end

  # A key of each kind that has an export.
  defp key(context) do
    pairs =
      one_of([
        gen all(name <- member_of(["ECDSA", "ECDH"]), curve <- member_of(@curves)) do
          usages = if name == "ECDSA", do: ["sign", "verify"], else: ["deriveBits"]
          pair(%{name: name, named_curve: curve}, usages)
        end,
        gen all(name <- member_of(["Ed25519", "Ed448", "X25519", "X448"])) do
          usages = if name =~ "Ed", do: ["sign", "verify"], else: ["deriveKey"]
          pair(name, usages)
        end,
        member_of([context.oaep, context.pss, context.pkcs1])
      ])

    one_of([
      gen all(
            name <- member_of(["AES-CBC", "AES-CTR", "AES-GCM", "AES-KW"]),
            length <- member_of([128, 192, 256])
          ) do
        usages = if name == "AES-KW", do: ["wrapKey", "unwrapKey"], else: ["encrypt"]
        secret(%{name: name, length: length}, usages)
      end,
      gen all(hash <- member_of(@hashes), length <- member_of([nil, 8, 256, 1024])) do
        secret(%{name: "HMAC", hash: hash, length: length}, ["sign"])
      end,
      map(constant("ChaCha20-Poly1305"), &secret/1),
      gen all(pair <- pairs, side <- member_of([:public_key, :private_key])) do
        Map.fetch!(pair, side)
      end
    ])
  end

  defp formats(%{type: "secret", algorithm: %{name: "ChaCha20-Poly1305"}}),
    do: ["raw-secret", "jwk"]

  defp formats(%{type: "secret"}), do: ["raw", "raw-secret", "jwk"]
  defp formats(%{type: "public", algorithm: %{name: "RSA" <> _rest}}), do: ["spki", "jwk"]
  defp formats(%{type: "public"}), do: ["raw", "raw-public", "spki", "jwk"]
  defp formats(%{type: "private"}), do: ["pkcs8", "jwk"]

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp secret(algorithm, usages \\ ["encrypt", "decrypt"]),
    do: await(SubtleCrypto.generate_key(algorithm, true, usages))

  defp pair(algorithm, usages), do: await(SubtleCrypto.generate_key(algorithm, true, usages))

  defp export(format, key) do
    case await(SubtleCrypto.export_key(format, key)) do
      %Web.ArrayBuffer{} = buffer -> to_string(buffer)
      jwk -> jwk
    end
  end

  defp rsa_public("spki", n, e) do
    key = DER.sequence_of([DER.encode_integer(n), DER.encode_integer(e)])
    DER.encode_spki({1, 2, 840, 113_549, 1, 1, 1}, DER.encode_null(), key)
  end

  defp rsa_public("jwk", n, e), do: %{kty: "RSA", n: base64url(n), e: base64url(e)}

  # The entries of the member `oth` with text keys.
  defp text_primes([%{r: value}]), do: [%{"r" => value}]
  defp text_primes(value), do: value

  defp base64url(integer),
    do: Base.url_encode64(:binary.encode_unsigned(integer), padding: false)

  defp plain(%{public_exponent: exponent} = algorithm),
    do: %{algorithm | public_exponent: Web.Uint8Array.to_binary(exponent)}

  defp plain(algorithm), do: algorithm

  defp change(bytes, index, mask) do
    index = rem(index, byte_size(bytes))
    <<before::binary-size(^index), byte, rest::binary>> = bytes
    <<before::binary, Bitwise.bxor(byte, mask), rest::binary>>
  end

  defp await(promise), do: Web.await(promise)
  defp bytes(promise), do: to_string(await(promise))
end
