defmodule Web.SubtleCryptoKeysTest do
  # The errors of the key formats and of the key types of each algorithm of
  # `Web.SubtleCrypto`: `import_key`, `export_key`, and the operations with
  # a key of a wrong type.
  use ExUnit.Case, async: true

  import Bitwise

  alias Web.Internal.Crypto.DER
  alias Web.SubtleCrypto

  @ec_public_key {1, 2, 840, 10_045, 2, 1}
  @p256 {1, 2, 840, 10_045, 3, 1, 7}
  @p384 {1, 3, 132, 0, 34}
  @secp256k1 {1, 3, 132, 0, 10}

  setup_all do
    rsa = fn name, hash, usages ->
      algorithm = %{name: name, modulus_length: 1024, public_exponent: <<1, 0, 1>>, hash: hash}
      await(SubtleCrypto.generate_key(algorithm, true, usages))
    end

    %{
      oaep: rsa.("RSA-OAEP", "SHA-1", ["encrypt", "decrypt"]),
      pss: rsa.("RSA-PSS", "SHA-256", ["sign", "verify"]),
      pkcs1: rsa.("RSASSA-PKCS1-v1_5", "SHA-256", ["sign", "verify"])
    }
  end

  # ---------------------------------------------------------------------------
  # JSON Web Key checks that each algorithm does
  # ---------------------------------------------------------------------------

  describe "the checks of a JWK" do
    @k Base.url_encode64("0123456789abcdef", padding: false)

    test "use, key_ops, ext, and the base64url members give a DataError" do
      jwk = %{kty: "oct", k: @k}
      import = &SubtleCrypto.import_key("jwk", &1, "AES-CBC", &2, ["encrypt"])

      assert await(import.(Map.put(jwk, :use, "enc"), false)).type == "secret"
      assert_reject("DataError", import.(Map.put(jwk, :use, "sig"), false))
      assert_reject("DataError", import.(Map.put(jwk, :key_ops, ["encrypt", "encrypt"]), false))
      assert_reject("DataError", import.(Map.put(jwk, :key_ops, ["decrypt"]), false))
      assert_reject("DataError", import.(Map.put(jwk, :ext, false), true))
      assert await(import.(Map.put(jwk, :ext, false), false)).extractable == false
      assert_reject("DataError", import.(%{jwk | k: "a+b/"}, false))
      assert_reject("DataError", import.(Map.delete(jwk, :k), false))
    end

    # RFC 7515, section 2: base64url with no padding. Chrome and Firefox
    # refuse the padding. RFC 4648, section 3.5, permits a decoder to accept
    # unused bits that are not zero: Node.js accepts them, and the library
    # also (audit L-21).
    test "a base64url member with padding gives a DataError", %{pss: pss} do
      hmac = %{name: "HMAC", hash: "SHA-256"}

      # Keys of 16 and of 17 bytes: their padding is "==" and "=". The text
      # with no padding gives the key.
      for bytes <- ["0123456789abcdef", "0123456789abcdefg"] do
        padded = %{kty: "oct", k: Base.url_encode64(bytes)}
        assert padded.k =~ ~r/=$/
        unpadded = %{padded | k: String.trim_trailing(padded.k, "=")}
        key = await(SubtleCrypto.import_key("jwk", unpadded, hmac, true, ["sign"]))
        assert bytes(SubtleCrypto.export_key("raw", key)) == bytes
        assert_reject("DataError", SubtleCrypto.import_key("jwk", padded, hmac, true, ["sign"]))
      end

      jwk = %{kty: "oct", k: @k}
      import = &SubtleCrypto.import_key("jwk", &1, "AES-CBC", true, ["encrypt"])
      assert_reject("DataError", import.(%{jwk | k: @k <> "="}))
      zeros = await(import.(%{jwk | k: "AAAAAAAAAAAAAAAAAAAAAA"}))

      for unused <- ["AAAAAAAAAAAAAAAAAAAAAB", "AAAAAAAAAAAAAAAAAAAAAP"] do
        key = await(import.(%{jwk | k: unused}))
        assert bytes(SubtleCrypto.export_key("raw", key)) == :binary.copy(<<0>>, 16)
        assert await(SubtleCrypto.export_key("jwk", key)).k == "AAAAAAAAAAAAAAAAAAAAAA"
      end

      assert bytes(SubtleCrypto.export_key("raw", zeros)) == :binary.copy(<<0>>, 16)

      # Each member of each key type: the modulus of an RSA key.
      public = await(SubtleCrypto.export_key("jwk", pss.public_key))
      algorithm = pss.public_key.algorithm
      padded = %{public | n: public.n <> "=="}
      assert await(SubtleCrypto.import_key("jwk", public, algorithm, true, ["verify"]))

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("jwk", padded, algorithm, true, ["verify"])
      )
    end

    # A JWK of a server, for example of a JWK Set, is JSON: its map has text
    # keys.
    test "a key from the JSON of a response needs no change", context do
      ec = &await(SubtleCrypto.generate_key(%{name: "ECDSA", named_curve: &1}, true, &2))
      rsa = %{name: "RSA-PSS", hash: "SHA-256"}
      hmac = %{name: "HMAC", hash: "SHA-256"}
      secret = await(SubtleCrypto.generate_key(hmac, true, ["sign", "verify"]))
      ed = await(SubtleCrypto.generate_key("Ed25519", true, ["sign", "verify"]))
      p256 = ec.("P-256", ["sign", "verify"])

      for {key, algorithm} <- [
            {secret, hmac},
            {context.pss.public_key, rsa},
            {context.pss.private_key, rsa},
            {p256.public_key, %{name: "ECDSA", named_curve: "P-256"}},
            {p256.private_key, %{name: "ECDSA", named_curve: "P-256"}},
            {ed.public_key, "Ed25519"},
            {ed.private_key, "Ed25519"}
          ] do
        jwk = await(SubtleCrypto.export_key("jwk", key))
        json = await(Web.Response.json(Web.Response.json(jwk)))
        assert is_binary(json["kty"])

        copy = await(SubtleCrypto.import_key("jwk", json, algorithm, true, key.usages))
        assert copy.type == key.type
        assert inspect(copy.algorithm) == inspect(key.algorithm)
        assert await(SubtleCrypto.export_key("jwk", copy)) == jwk
      end
    end

    test "a member with an atom key and a text key is a TypeError" do
      import = &SubtleCrypto.import_key("jwk", &1, "AES-CBC", true, ["encrypt"])

      error =
        assert_raise Web.TypeError, fn -> import.(%{:kty => "oct", :k => @k, "k" => @k}) end

      assert error.message ==
               "The JsonWebKey has the member k two times: with an atom key and with a text key."

      # The message does not have the value of the key.
      refute error.message =~ @k

      assert_raise Web.TypeError, ~r/RsaOtherPrimesInfo has the member d two times/, fn ->
        import.(%{"kty" => "oct", "k" => @k, "oth" => [%{:d => "AQ", "d" => "AQ"}]})
      end
    end

    test "nil is a member that is not present, and an unknown member has no effect" do
      import = &await(SubtleCrypto.import_key("jwk", &1, "AES-CBC", true, ["encrypt"]))

      for jwk <- [
            %{kty: "oct", k: @k, use: nil, alg: nil, ext: nil, key_ops: nil, oth: nil},
            %{"kty" => "oct", "k" => @k, "use" => nil, "alg" => nil, "kid" => "2026-12"},
            %{"kty" => "oct", :k => @k, "k" => nil, :kid => 1}
          ] do
        assert to_string(await(SubtleCrypto.export_key("raw", import.(jwk)))) ==
                 "0123456789abcdef"
      end
    end

    test "a member with the value false is a TypeError" do
      for jwk <- [%{kty: "oct", k: false}, %{"kty" => false}, %{"oth" => [%{"r" => false}]}] do
        assert_raise Web.TypeError, fn ->
          SubtleCrypto.import_key("jwk", jwk, "AES-CBC", true, ["encrypt"])
        end
      end
    end

    test "a JWK of another key type gives a DataError", %{pss: pss} do
      oct = %{kty: "oct", k: Base.url_encode64(:binary.copy(<<7>>, 32), padding: false)}
      ec = %{name: "ECDSA", named_curve: "P-256"}
      ec_public = generate(ec, ["sign", "verify"]).public_key
      ed_public = generate("Ed25519", ["sign", "verify"]).public_key
      export = &await(SubtleCrypto.export_key("jwk", &1))

      # Each JWK is correct, but for the member kty.
      for {jwk, algorithm, usages} <- [
            {oct, "AES-GCM", ["encrypt"]},
            {oct, %{name: "HMAC", hash: "SHA-256"}, ["sign"]},
            {oct, "ChaCha20-Poly1305", ["encrypt"]},
            {export.(ec_public), ec, ["verify"]},
            {export.(ed_public), "Ed25519", ["verify"]},
            {export.(pss.public_key), pss.public_key.algorithm, ["verify"]}
          ] do
        assert await(SubtleCrypto.import_key("jwk", jwk, algorithm, true, usages))
        kty = if jwk.kty == "EC", do: "RSA", else: "EC"
        jwk = %{jwk | kty: kty}
        assert_reject("DataError", SubtleCrypto.import_key("jwk", jwk, algorithm, true, usages))
      end
    end

    test "use is not checked for a key with no usages" do
      pair =
        await(
          SubtleCrypto.generate_key(%{name: "ECDH", named_curve: "P-256"}, true, ["deriveBits"])
        )

      jwk = Map.put(await(SubtleCrypto.export_key("jwk", pair.public_key)), :use, "sig")
      algorithm = %{name: "ECDH", named_curve: "P-256"}

      assert await(SubtleCrypto.import_key("jwk", jwk, algorithm, true, [])).type == "public"
    end
  end

  # ---------------------------------------------------------------------------
  # Secret keys
  # ---------------------------------------------------------------------------

  describe "AES" do
    test "generate_key refuses a length that is not 128, 192, or 256" do
      assert_reject(
        "OperationError",
        SubtleCrypto.generate_key(%{name: "AES-GCM", length: 64}, true, ["encrypt"])
      )
    end

    test "import_key refuses a format of other keys, and a bad JWK" do
      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("spki", "x", "AES-CTR", true, ["encrypt"])
      )

      short = %{kty: "oct", k: Base.url_encode64("0123456789abcde", padding: false)}

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("jwk", short, "AES-CBC", true, ["encrypt"])
      )

      jwk = %{kty: "oct", k: @k, alg: "A128GCM"}

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("jwk", jwk, "AES-CBC", true, ["encrypt"])
      )

      assert await(SubtleCrypto.import_key("jwk", jwk, "AES-GCM", true, ["encrypt"])).algorithm.length ==
               128
    end

    test "wrap_key of AES-KW refuses data that is not a multiple of 64 bits" do
      kek = await(SubtleCrypto.generate_key(%{name: "AES-KW", length: 128}, false, ["wrapKey"]))

      for length <- [72, 64] do
        key =
          await(
            SubtleCrypto.generate_key(%{name: "HMAC", hash: "SHA-256", length: length}, true, [
              "sign"
            ])
          )

        assert_reject("OperationError", SubtleCrypto.wrap_key("raw", key, kek, "AES-KW"))
      end
    end
  end

  describe "HMAC" do
    test "the length of a key is the block size of the hash when no length is given" do
      for {hash, length} <- [
            {"SHA-1", 512},
            {"SHA-256", 512},
            {"SHA-384", 1024},
            {"SHA-512", 1024}
          ] do
        algorithm = %{name: "HMAC", hash: hash}
        key = generate(algorithm, ["sign"])
        assert key.algorithm.length == length
        assert byte_size(bytes(SubtleCrypto.export_key("raw", key))) * 8 == length

        base = await(SubtleCrypto.import_key("raw", "secret", "HKDF", false, ["deriveKey"]))
        params = %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}
        key = await(SubtleCrypto.derive_key(params, base, algorithm, true, ["sign"]))
        assert key.algorithm.length == length
      end
    end

    test "generate_key refuses the length 0" do
      algorithm = %{name: "HMAC", hash: "SHA-256", length: 0}
      assert_reject("OperationError", SubtleCrypto.generate_key(algorithm, true, ["sign"]))
    end

    test "a hash that is not SHA-1 or SHA-2 gives a NotSupportedError" do
      algorithm = %{name: "HMAC", hash: "SHA3-256"}
      assert_reject("NotSupportedError", SubtleCrypto.generate_key(algorithm, true, ["sign"]))

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("raw", "key", algorithm, true, ["sign"])
      )
    end

    test "import_key takes a length in the last byte of the key only" do
      import =
        &SubtleCrypto.import_key(
          "raw",
          :binary.copy(<<1>>, 16),
          %{name: "HMAC", hash: "SHA-1", length: &1},
          true,
          ["sign"]
        )

      assert await(import.(128)).algorithm.length == 128
      assert await(import.(121)).algorithm.length == 121
      assert_reject("DataError", import.(120))
      assert_reject("DataError", import.(136))

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("raw", "", %{name: "HMAC", hash: "SHA-1"}, true, ["sign"])
      )
    end

    test "import_key refuses a format of other keys, and a JWK of another hash" do
      algorithm = %{name: "HMAC", hash: "SHA-256"}

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("spki", "x", algorithm, true, ["sign"])
      )

      jwk = %{kty: "oct", k: @k, alg: "HS512"}
      assert_reject("DataError", SubtleCrypto.import_key("jwk", jwk, algorithm, true, ["sign"]))

      assert await(
               SubtleCrypto.import_key("jwk", %{jwk | alg: "HS256"}, algorithm, true, ["sign"])
             ).type == "secret"
    end
  end

  describe "ChaCha20-Poly1305" do
    @chacha "ChaCha20-Poly1305"

    test "import_key takes raw-secret and jwk with 256 bits only" do
      key = :binary.copy(<<7>>, 32)
      usages = ["encrypt"]

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("raw", key, @chacha, true, usages)
      )

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("raw-secret", binary_part(key, 0, 16), @chacha, true, usages)
      )

      jwk = %{kty: "oct", k: Base.url_encode64(key, padding: false), alg: "A256GCM"}
      assert_reject("DataError", SubtleCrypto.import_key("jwk", jwk, @chacha, true, usages))

      imported =
        await(SubtleCrypto.import_key("jwk", %{jwk | alg: "C20P"}, @chacha, true, usages))

      assert_reject("NotSupportedError", SubtleCrypto.export_key("raw", imported))
      assert bytes(SubtleCrypto.export_key("raw-secret", imported)) == key
    end

    test "derive_key gives a key of 256 bits" do
      base = await(SubtleCrypto.import_key("raw", "secret", "HKDF", false, ["deriveKey"]))
      algorithm = %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}
      key = await(SubtleCrypto.derive_key(algorithm, base, @chacha, true, ["encrypt"]))

      assert byte_size(bytes(SubtleCrypto.export_key("raw-secret", key))) == 32
    end
  end

  describe "HKDF and PBKDF2" do
    test "import_key refuses an extractable key and each format but raw" do
      for name <- ["HKDF", "PBKDF2"] do
        assert_reject(
          "SyntaxError",
          SubtleCrypto.import_key("raw", "secret", name, true, ["deriveBits"])
        )

        assert_reject(
          "NotSupportedError",
          SubtleCrypto.import_key("jwk", %{kty: "oct"}, name, false, ["deriveBits"])
        )

        assert await(SubtleCrypto.import_key("raw-secret", "secret", name, false, ["deriveBits"])).type ==
                 "secret"
      end
    end

    test "HKDF derives at most 255 blocks of each hash" do
      key = await(SubtleCrypto.import_key("raw", "secret", "HKDF", false, ["deriveBits"]))

      for {hash, size} <- [{"SHA-1", 20}, {"SHA-384", 48}, {"SHA-512", 64}] do
        algorithm = %{name: "HKDF", hash: hash, salt: "", info: ""}

        assert byte_size(bytes(SubtleCrypto.derive_bits(algorithm, key, 255 * size * 8))) ==
                 255 * size

        assert_reject(
          "OperationError",
          SubtleCrypto.derive_bits(algorithm, key, (255 * size + 1) * 8)
        )
      end
    end

    # The member `iterations` is an `unsigned long`. `:crypto.pbkdf2_hmac/5`
    # takes at most 2^31 - 1 (a C `int` of OpenSSL), and its error has the
    # password in its stacktrace. The key derivation fails before the call.
    test "PBKDF2 with more than 2^31 - 1 iterations is an OperationError with no password" do
      password = "pbkdf2-test-password"
      usages = ["deriveBits", "deriveKey"]
      key = await(SubtleCrypto.import_key("raw", password, "PBKDF2", false, usages))
      aes = %{name: "AES-GCM", length: 128}
      pbkdf2 = %{name: "PBKDF2", hash: "SHA-256", salt: "salt", iterations: 2_147_483_647}

      assert SubtleCrypto.supports("deriveBits", pbkdf2, 256)

      for iterations <- [2_147_483_648, 4_294_967_295] do
        algorithm = %{pbkdf2 | iterations: iterations}
        error = assert_reject("OperationError", SubtleCrypto.derive_bits(algorithm, key, 256))
        refute inspect(error) =~ password

        assert_reject(
          "OperationError",
          SubtleCrypto.derive_key(algorithm, key, aes, false, ["encrypt"])
        )

        refute SubtleCrypto.supports("deriveBits", algorithm, 256)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # EC keys
  # ---------------------------------------------------------------------------

  describe "ECDSA and ECDH" do
    @ecdsa %{name: "ECDSA", named_curve: "P-256"}
    @ecdh %{name: "ECDH", named_curve: "P-256"}

    test "a curve that is not supported gives a NotSupportedError before the data" do
      algorithm = %{@ecdsa | named_curve: "P-192"}

      assert_reject("NotSupportedError", SubtleCrypto.generate_key(algorithm, true, ["sign"]))

      for format <- ["raw", "spki", "pkcs8"] do
        assert_reject(
          "NotSupportedError",
          SubtleCrypto.import_key(format, "x", algorithm, true, ["sign"])
        )
      end
    end

    test "import_key refuses a format of other keys" do
      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("raw-secret", "x", @ecdsa, true, [])
      )
    end

    test "import_key of spki refuses a key of another kind or of another curve", context do
      pair = generate(@ecdsa, ["sign", "verify"])
      point = bytes(SubtleCrypto.export_key("raw", pair.public_key))
      rsa = bytes(SubtleCrypto.export_key("spki", context.pss.public_key))
      import = &SubtleCrypto.import_key("spki", &1, &2, true, [])

      assert_reject("DataError", import.(rsa, @ecdsa))
      assert_reject("DataError", import.("not DER", @ecdsa))

      assert_reject(
        "DataError",
        import.(DER.encode_spki(@ec_public_key, DER.encode_oid(@secp256k1), point), @ecdsa)
      )

      assert_reject(
        "DataError",
        import.(DER.encode_spki(@ec_public_key, DER.encode_null(), point), @ecdsa)
      )

      assert_reject(
        "DataError",
        import.(DER.encode_spki(@ec_public_key, DER.encode_oid(@p384), point), @ecdsa)
      )

      # ECDH also takes the identifier id-ecDH (RFC 5480), and ECDSA does
      # not.
      ec_dh = DER.encode_spki({1, 3, 132, 1, 12}, DER.encode_oid(@p256), point)
      assert await(import.(ec_dh, @ecdh)).algorithm == @ecdh
      assert_reject("DataError", import.(ec_dh, @ecdsa))
    end

    test "import_key of pkcs8 checks the fields of the ECPrivateKey" do
      pair = generate(@ecdsa, ["sign", "verify"])
      other = generate(@ecdsa, ["sign", "verify"])
      %{d: d} = await(SubtleCrypto.export_key("jwk", pair.private_key))
      d = Base.url_decode64!(d, padding: false)
      point = bytes(SubtleCrypto.export_key("raw", pair.public_key))
      other_point = bytes(SubtleCrypto.export_key("raw", other.public_key))

      curve = DER.element(0xA0, DER.encode_oid(@p256))
      public = DER.element(0xA1, DER.encode_bit_string(point))
      import = &SubtleCrypto.import_key("pkcs8", ec_pkcs8(&1), @ecdsa, true, ["sign"])

      # The fields of OpenSSL: the curve and the public key.
      key = await(import.([1, d, curve, public]))

      assert bytes(SubtleCrypto.export_key("pkcs8", key)) ==
               bytes(SubtleCrypto.export_key("pkcs8", pair.private_key))

      assert await(import.([1, d])).type == "private"

      assert_reject(
        "DataError",
        import.([1, d, DER.element(0xA0, DER.encode_oid(@p384)), public])
      )

      assert_reject(
        "DataError",
        import.([1, d, DER.element(0xA1, DER.encode_bit_string(other_point))])
      )

      assert_reject("DataError", import.([1, d, public, curve]))
      assert_reject("DataError", import.([2, d]))
      assert_reject("DataError", import.([1, <<0>>]))
      assert_reject("DataError", import.([1, :binary.copy(<<0xFF>>, 32)]))
      assert_reject("DataError", import.([1, :binary.copy(<<1>>, 33)]))

      wrong = DER.encode_pkcs8(@ec_public_key, DER.encode_oid(@p256), "not DER")
      assert_reject("DataError", SubtleCrypto.import_key("pkcs8", wrong, @ecdsa, true, ["sign"]))

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("pkcs8", "not DER", @ecdsa, true, ["sign"])
      )
    end

    test "import_key of raw takes the compressed form, and refuses a point not on the curve" do
      import = &SubtleCrypto.import_key("raw", &1, @ecdsa, true, ["verify"])
      x = <<5::256>>

      # x = 5 is on P-256. The prefix gives the parity of y.
      for prefix <- [2, 3] do
        <<4, ^x::binary-size(32), y::binary-size(32)>> =
          bytes(SubtleCrypto.export_key("raw", await(import.(<<prefix>> <> x))))

        assert rem(:binary.last(y), 2) == prefix - 2
      end

      # No point of P-256 has x = 1.
      assert_reject("DataError", import.(<<2, 1::256>>))
      assert_reject("DataError", import.(<<4, 5::256, 5::256>>))
      assert_reject("DataError", import.(<<4>> <> :binary.copy(<<0xFF>>, 64)))
      assert_reject("DataError", import.(<<0>>))
      assert_reject("DataError", import.(<<4, 5::256>>))
    end

    test "import_key of jwk checks alg, crv, and the sizes of the members" do
      pair = generate(@ecdsa, ["sign", "verify"])
      jwk = await(SubtleCrypto.export_key("jwk", pair.private_key))
      import = &SubtleCrypto.import_key("jwk", &1, @ecdsa, true, ["sign"])

      assert await(import.(Map.put(jwk, :alg, "ES256"))).type == "private"
      assert_reject("DataError", import.(Map.put(jwk, :alg, "ES384")))
      assert_reject("DataError", import.(Map.put(jwk, :alg, "RS256")))
      assert_reject("DataError", import.(%{jwk | crv: "P-384"}))
      assert_reject("DataError", import.(%{jwk | x: Base.url_encode64(<<1>>, padding: false)}))
      assert_reject("DataError", import.(%{jwk | d: Base.url_encode64(<<1>>, padding: false)}))

      # ECDH has no member alg to check.
      ecdh = generate(@ecdh, ["deriveBits"])
      jwk = await(SubtleCrypto.export_key("jwk", ecdh.private_key))

      key =
        await(
          SubtleCrypto.import_key("jwk", Map.put(jwk, :alg, "ES384"), @ecdh, true, ["deriveBits"])
        )

      assert key.algorithm == @ecdh
    end

    test "export_key refuses a format of the other key type and a format of other keys" do
      pair = generate(@ecdsa, ["sign", "verify"])

      assert_reject("InvalidAccessError", SubtleCrypto.export_key("raw", pair.private_key))
      assert_reject("InvalidAccessError", SubtleCrypto.export_key("pkcs8", pair.public_key))
      assert_reject("NotSupportedError", SubtleCrypto.export_key("raw-secret", pair.public_key))
    end

    test "sign refuses a hash that is not SHA-1 or SHA-2" do
      pair = generate(@ecdsa, ["sign"])
      params = %{name: "ECDSA", hash: "SHA3-256"}
      assert_reject("NotSupportedError", SubtleCrypto.sign(params, pair.private_key, "data"))
    end

    test "derive_bits checks the public key" do
      pair = generate(@ecdh, ["deriveBits"])
      other = generate(%{@ecdh | named_curve: "P-384"}, ["deriveBits"])
      ecdsa = generate(@ecdsa, ["sign", "verify"])

      for public <- [pair.private_key, other.public_key, ecdsa.public_key] do
        assert_reject(
          "InvalidAccessError",
          SubtleCrypto.derive_bits(%{name: "ECDH", public: public}, pair.private_key, 256)
        )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # OKP keys
  # ---------------------------------------------------------------------------

  describe "Ed25519, Ed448, X25519, and X448" do
    test "import_key refuses a bad size, a format of other keys, and bad DER" do
      pair = generate("Ed25519", ["sign", "verify"])
      x25519 = generate("X25519", ["deriveBits"])
      spki = bytes(SubtleCrypto.export_key("spki", x25519.public_key))
      pkcs8 = bytes(SubtleCrypto.export_key("pkcs8", pair.private_key))

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("raw", :binary.copy(<<1>>, 31), "Ed25519", true, ["verify"])
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("raw-seed", "x", "Ed25519", true, ["sign"])
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("raw-private", "x", "X448", true, [])
      )

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("spki", spki, "Ed25519", true, ["verify"])
      )

      assert_reject("DataError", SubtleCrypto.import_key("pkcs8", pkcs8, "Ed448", true, ["sign"]))

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("pkcs8", "not DER", "Ed25519", true, ["sign"])
      )
    end

    test "import_key of jwk checks crv, alg, and that x is the public key of d" do
      pair = generate("Ed25519", ["sign", "verify"])
      other = generate("Ed25519", ["sign", "verify"])
      jwk = await(SubtleCrypto.export_key("jwk", pair.private_key))
      other_jwk = await(SubtleCrypto.export_key("jwk", other.private_key))
      import = &SubtleCrypto.import_key("jwk", &1, "Ed25519", true, ["sign"])

      assert await(import.(%{jwk | alg: "EdDSA"})).type == "private"
      assert_reject("DataError", import.(%{jwk | crv: "Ed448"}))
      assert_reject("DataError", import.(%{jwk | alg: "ES256"}))
      assert_reject("DataError", import.(%{jwk | x: other_jwk.x}))
    end

    test "export_key refuses a format of the other key type and a format of other keys" do
      pair = generate("X448", ["deriveBits"])

      assert_reject("InvalidAccessError", SubtleCrypto.export_key("raw", pair.private_key))
      assert_reject("InvalidAccessError", SubtleCrypto.export_key("spki", pair.private_key))
      assert_reject("NotSupportedError", SubtleCrypto.export_key("raw-seed", pair.private_key))
    end

    test "derive_bits checks the public key" do
      pair = generate("X25519", ["deriveBits"])
      x448 = generate("X448", ["deriveBits"])

      for public <- [pair.private_key, x448.public_key] do
        assert_reject(
          "InvalidAccessError",
          SubtleCrypto.derive_bits(%{name: "X25519", public: public}, pair.private_key, nil)
        )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # RSA keys
  # ---------------------------------------------------------------------------

  describe "RSA" do
    test "generate_key refuses a modulus or an exponent that it cannot use" do
      for {bits, exponent} <- [
            {256, <<1, 0, 1>>},
            {1025, <<1, 0, 1>>},
            {16_392, <<1, 0, 1>>},
            {1024, <<2>>},
            {1024, <<1>>},
            {1024, <<1, 0, 0, 0, 0, 0, 0, 0, 1>>}
          ] do
        algorithm = %{
          name: "RSA-PSS",
          modulus_length: bits,
          public_exponent: exponent,
          hash: "SHA-256"
        }

        assert_reject("OperationError", SubtleCrypto.generate_key(algorithm, true, ["sign"]))
      end
    end

    test "a hash that is not SHA-1 or SHA-2 gives a NotSupportedError", context do
      algorithm = %{
        name: "RSA-PSS",
        modulus_length: 1024,
        public_exponent: <<1, 0, 1>>,
        hash: "SHA3-256"
      }

      spki = bytes(SubtleCrypto.export_key("spki", context.pss.public_key))

      assert_reject("NotSupportedError", SubtleCrypto.generate_key(algorithm, true, ["sign"]))

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("spki", spki, algorithm, true, ["verify"])
      )
    end

    # With OpenSSL 3, Crypto 5.10 and earlier can make a key with a
    # different public exponent when the exponent has more than 32 bits.
    # The release notes give the versions with the correction (OTP-20515).
    # The library refuses such a key.
    test "a generated key has the public exponent of the request, or the generation is an OperationError" do
      version =
        :crypto
        |> Application.spec(:vsn)
        |> to_string()
        |> String.split(".")
        |> Enum.map(&String.to_integer/1)

      corrected? = version >= [5, 10, 1] or (version >= [5, 8, 3, 4] and version < [5, 9])

      for exponent <- [<<3, 0, 0, 0, 1>>, <<1, 0, 1, 0, 0, 0, 0, 1>>] do
        algorithm = %{
          name: "RSASSA-PKCS1-v1_5",
          modulus_length: 512,
          public_exponent: exponent,
          hash: "SHA-256"
        }

        promise = SubtleCrypto.generate_key(algorithm, true, ["sign", "verify"])

        if corrected? do
          %{public_key: public, private_key: private} = await(promise)
          jwk = await(SubtleCrypto.export_key("jwk", public))
          assert Base.url_decode64!(jwk.e, padding: false) == exponent

          signature = await(SubtleCrypto.sign("RSASSA-PKCS1-v1_5", private, "data"))
          assert await(SubtleCrypto.verify("RSASSA-PKCS1-v1_5", public, signature, "data"))
        else
          assert %Web.DOMException{name: "OperationError", message: message} =
                   catch_exit(await(promise))

          assert message == "The library cannot generate an RSA key with this public exponent."
        end
      end
    end

    test "generate_key takes the public exponent as a Uint8Array" do
      exponent = Web.Uint8Array.new(Web.ArrayBuffer.new(<<1, 0, 1>>))

      algorithm = %{
        name: "RSA-PSS",
        modulus_length: 512,
        public_exponent: exponent,
        hash: "SHA-1"
      }

      pair = await(SubtleCrypto.generate_key(algorithm, true, ["sign", "verify"]))

      assert Web.Uint8Array.to_binary(pair.public_key.algorithm.public_exponent) == <<1, 0, 1>>
    end

    test "export_key of jwk gives the alg of the name and the hash", context do
      assert await(SubtleCrypto.export_key("jwk", context.oaep.public_key)).alg == "RSA-OAEP"
      assert await(SubtleCrypto.export_key("jwk", context.pss.public_key)).alg == "PS256"
      assert await(SubtleCrypto.export_key("jwk", context.pkcs1.private_key)).alg == "RS256"
    end

    test "import_key refuses a format of other keys and bad DER", context do
      algorithm = %{name: "RSA-PSS", hash: "SHA-256"}
      ec = generate(%{name: "ECDSA", named_curve: "P-256"}, ["sign", "verify"])
      ec_spki = bytes(SubtleCrypto.export_key("spki", ec.public_key))
      ec_pkcs8 = bytes(SubtleCrypto.export_key("pkcs8", ec.private_key))
      spki = bytes(SubtleCrypto.export_key("spki", context.pss.public_key))

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.import_key("raw", "x", algorithm, true, ["verify"])
      )

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("spki", ec_spki, algorithm, true, ["verify"])
      )

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("pkcs8", ec_pkcs8, algorithm, true, ["sign"])
      )

      assert await(SubtleCrypto.import_key("spki", spki, algorithm, true, ["verify"])).type ==
               "public"
    end

    test "import_key of jwk checks alg, oth, the members, and the key", context do
      algorithm = %{name: "RSASSA-PKCS1-v1_5", hash: "SHA-256"}
      jwk = await(SubtleCrypto.export_key("jwk", context.pkcs1.private_key))
      import = &SubtleCrypto.import_key("jwk", &1, algorithm, true, ["sign"])

      assert await(import.(Map.delete(jwk, :alg))).type == "private"
      assert_reject("DataError", import.(%{jwk | alg: "RS384"}))
      assert_reject("DataError", import.(Map.put(jwk, :oth, [%{r: "AQ", d: "AQ", t: "AQ"}])))
      assert_reject("DataError", import.(%{jwk | n: ""}))
      assert_reject("DataError", import.(%{jwk | p: jwk.q}))
      assert_reject("DataError", import.(%{jwk | e: "Ag"}))
    end

    test "export_key refuses a format of the other key type and a format of other keys",
         context do
      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.export_key("spki", context.pss.private_key)
      )

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.export_key("pkcs8", context.pss.public_key)
      )

      assert_reject("NotSupportedError", SubtleCrypto.export_key("raw", context.pss.public_key))
    end

    test "a salt or data that is too long fails, and verify gives false", context do
      # A key of 1024 bits with SHA-256 has a salt of at most 94 bytes.
      params = %{name: "RSA-PSS", salt_length: 95}

      signature =
        bytes(SubtleCrypto.sign(%{params | salt_length: 94}, context.pss.private_key, "data"))

      assert_reject("OperationError", SubtleCrypto.sign(params, context.pss.private_key, "data"))
      refute await(SubtleCrypto.verify(params, context.pss.public_key, signature, "data"))

      assert await(
               SubtleCrypto.verify(
                 %{params | salt_length: 94},
                 context.pss.public_key,
                 signature,
                 "data"
               )
             )

      # OpenSSL refuses a salt length above 2^31 - 1.
      params = %{params | salt_length: 0xFFFF_FFFF}
      assert_reject("OperationError", SubtleCrypto.sign(params, context.pss.private_key, "data"))
      refute await(SubtleCrypto.verify(params, context.pss.public_key, signature, "data"))

      # RSA-OAEP with SHA-1 encrypts at most 128 - 2 * 20 - 2 = 86 bytes.
      oaep = %{name: "RSA-OAEP"}

      assert byte_size(
               bytes(SubtleCrypto.encrypt(oaep, context.oaep.public_key, :binary.copy(<<1>>, 86)))
             ) == 128

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(oaep, context.oaep.public_key, :binary.copy(<<1>>, 87))
      )
    end

    test "RSA-OAEP decrypt with another label gives an OperationError", %{oaep: oaep} do
      encrypt = &SubtleCrypto.encrypt(%{name: "RSA-OAEP", label: &1}, oaep.public_key, "data")
      decrypt = &SubtleCrypto.decrypt(%{name: "RSA-OAEP", label: &1}, oaep.private_key, &2)

      assert bytes(decrypt.("a", await(encrypt.("a")))) == "data"
      assert bytes(decrypt.(nil, await(encrypt.("")))) == "data"
      assert_reject("OperationError", decrypt.("b", await(encrypt.("a"))))
      assert_reject("OperationError", decrypt.(nil, await(encrypt.("a"))))
    end

    # The limits of the browsers: a modulus of at most 16384 bits, and a
    # public exponent of at most 64 bits.
    test "import_key takes a modulus of at most 16384 bits and an exponent of at most 64 bits" do
      rsa = %{name: "RSASSA-PKCS1-v1_5", hash: "SHA-256"}
      largest = (1 <<< 16_384) - 1
      too_large = (1 <<< 16_384) + 1

      for format <- ["spki", "jwk"] do
        import =
          &SubtleCrypto.import_key(format, rsa_public(format, &1, &2), rsa, true, ["verify"])

        assert await(import.(largest, 65_537)).algorithm.modulus_length == 16_384
        key = await(import.(largest, (1 <<< 64) - 1))
        assert Web.Uint8Array.to_binary(key.algorithm.public_exponent) == :binary.copy(<<255>>, 8)
        assert limit_error(import.(too_large, 65_537))
        assert limit_error(import.(largest, (1 <<< 64) + 1))
      end

      # The check of the limits comes before the checks of the private
      # parts.
      parts = [too_large, 65_537, 3, 5, 7, 1, 1, 1]

      for format <- ["pkcs8", "jwk"] do
        data = rsa_private(format, parts)
        assert limit_error(SubtleCrypto.import_key(format, data, rsa, true, ["sign"]))
      end
    end

    # The limit of BoringSSL (Chrome) for the import: a modulus of 512 bits
    # or more, as for the generation. The keys below the limit are valid
    # RSA keys: only the size refuses them.
    test "import_key takes a modulus of 512 bits or more (audit L-9)" do
      rsa = %{name: "RSASSA-PKCS1-v1_5", hash: "SHA-256"}
      smallest = (1 <<< 511) + 1

      for format <- ["spki", "jwk"] do
        import =
          &SubtleCrypto.import_key(format, rsa_public(format, &1, 65_537), rsa, true, ["verify"])

        assert await(import.(smallest)).algorithm.modulus_length == 512
        # The 12-bit key of the audit: 61 * 53.
        assert small_error(import.(3233))
        assert small_error(import.(smallest - 2))
      end

      # A real private key of 512 bits, and a real private key with the
      # prime 3 in the place of q: its modulus has about 258 bits.
      generation = Map.merge(rsa, %{modulus_length: 512, public_exponent: <<1, 0, 1>>})
      pair = generate(generation, ["sign", "verify"])
      jwk = await(SubtleCrypto.export_key("jwk", pair.private_key))

      [n, e, d, p, q, dp, dq, qi] =
        Enum.map([:n, :e, :d, :p, :q, :dp, :dq, :qi], &jwk_part(jwk, &1))

      assert bit_size(:binary.encode_unsigned(n)) == 512

      for format <- ["pkcs8", "jwk"] do
        data = rsa_private(format, [n, e, d, p, q, dp, dq, qi])
        key = await(SubtleCrypto.import_key(format, data, rsa, true, ["sign"]))
        assert key.algorithm.modulus_length == 512

        data = rsa_private(format, private_parts(p, 3, e))
        assert small_error(SubtleCrypto.import_key(format, data, rsa, true, ["sign"]))
      end
    end

    # A private exponent d + k * lcm(p - 1, q - 1) gives the same results,
    # and a coefficient qi + k * p also. RFC 8017 gives parts that are less
    # than the modulus: each larger part makes a DataError.
    test "import_key refuses a private key with a part that is not less than the modulus",
         %{pss: pss} do
      rsa = %{name: "RSA-PSS", hash: "SHA-256"}
      jwk = await(SubtleCrypto.export_key("jwk", pss.private_key))

      [n, e, d, p, q, dp, dq, qi] =
        Enum.map([:n, :e, :d, :p, :q, :dp, :dq, :qi], &jwk_part(jwk, &1))

      lambda = div((p - 1) * (q - 1), Integer.gcd(p - 1, q - 1))
      large_d = d + lambda * (div(n, lambda) + 1)
      large_qi = qi + p * (div(n, p) + 1)

      assert await(SubtleCrypto.import_key("jwk", jwk, rsa, true, ["sign"])).type == "private"

      for parts <- [
            [n, e, large_d, p, q, dp, dq, qi],
            [n, e, d, p, q, dp, dq, large_qi]
          ],
          format <- ["pkcs8", "jwk"] do
        data = rsa_private(format, parts)
        assert_reject("DataError", SubtleCrypto.import_key(format, data, rsa, true, ["sign"]))
      end
    end
  end

  # ---------------------------------------------------------------------------
  # A key of a wrong type
  # ---------------------------------------------------------------------------

  describe "a key with a usage of the other key type" do
    # A key of the library has the usages of its type. A struct with other
    # usages comes only from a change of the struct: the operation checks
    # the type also.
    test "gives an InvalidAccessError", context do
      ecdsa = generate(%{name: "ECDSA", named_curve: "P-256"}, ["sign", "verify"])
      ed = generate("Ed25519", ["sign", "verify"])
      ecdh = generate(%{name: "ECDH", named_curve: "P-256"}, ["deriveBits"])
      x25519 = generate("X25519", ["deriveBits"])

      signers = [
        {%{name: "ECDSA", hash: "SHA-256"}, ecdsa},
        {"Ed25519", ed},
        {%{name: "RSA-PSS", salt_length: 32}, context.pss},
        {"RSASSA-PKCS1-v1_5", context.pkcs1}
      ]

      for {params, pair} <- signers do
        public = %{pair.public_key | usages: ["sign"]}
        private = %{pair.private_key | usages: ["verify"]}

        assert_reject("InvalidAccessError", SubtleCrypto.sign(params, public, "data"))

        assert_reject(
          "InvalidAccessError",
          SubtleCrypto.verify(params, private, "signature", "data")
        )
      end

      oaep = context.oaep
      public = %{oaep.public_key | usages: ["decrypt"]}
      private = %{oaep.private_key | usages: ["encrypt"]}
      assert_reject("InvalidAccessError", SubtleCrypto.encrypt("RSA-OAEP", private, "data"))
      assert_reject("InvalidAccessError", SubtleCrypto.decrypt("RSA-OAEP", public, "data"))

      for {name, pair} <- [{"ECDH", ecdh}, {"X25519", x25519}] do
        public = %{pair.public_key | usages: ["deriveBits"]}
        algorithm = %{name: name, public: pair.public_key}
        assert_reject("InvalidAccessError", SubtleCrypto.derive_bits(algorithm, public, 8))
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # A PKCS #8 of P-256 with an ECPrivateKey of these fields: the version, the
  # private key, and the encoded optional fields.
  defp ec_pkcs8([version, d | rest]) do
    key = DER.sequence_of([DER.encode_integer(version), DER.encode_octet_string(d) | rest])
    DER.encode_pkcs8(@ec_public_key, DER.encode_oid(@p256), key)
  end

  @rsa_encryption {1, 2, 840, 113_549, 1, 1, 1}
  @rsa_parts [:n, :e, :d, :p, :q, :dp, :dq, :qi]

  # An RSA public key in a format, from the modulus and the exponent.
  defp rsa_public("spki", n, e) do
    key = DER.sequence_of([DER.encode_integer(n), DER.encode_integer(e)])
    DER.encode_spki(@rsa_encryption, DER.encode_null(), key)
  end

  defp rsa_public("jwk", n, e), do: %{kty: "RSA", n: base64url(n), e: base64url(e)}

  # An RSA private key in a format, from the parts n, e, d, p, q, dp, dq, and
  # qi.
  defp rsa_private("pkcs8", parts) do
    key = DER.sequence_of(Enum.map([0 | parts], &DER.encode_integer/1))
    DER.encode_pkcs8(@rsa_encryption, DER.encode_null(), key)
  end

  defp rsa_private("jwk", parts) do
    @rsa_parts |> Enum.zip(Enum.map(parts, &base64url/1)) |> Map.new() |> Map.put(:kty, "RSA")
  end

  # The parts n, e, d, p, q, dp, dq, and qi of the RSA key with the primes
  # p and q (RFC 8017, section 3.2).
  defp private_parts(p, q, e) do
    lambda = div((p - 1) * (q - 1), Integer.gcd(p - 1, q - 1))
    d = inverse(e, lambda)
    [p * q, e, d, p, q, rem(d, p - 1), rem(d, q - 1), inverse(q, p)]
  end

  # The inverse of a modulo m, with the extended algorithm of Euclid.
  defp inverse(a, m), do: inverse(rem(a, m), m, 1, 0, m)

  defp inverse(1, 0, s, _next, m), do: rem(rem(s, m) + m, m)

  defp inverse(r, next_r, s, next_s, m),
    do: inverse(next_r, r - div(r, next_r) * next_r, next_s, s - div(r, next_r) * next_s, m)

  defp jwk_part(jwk, member),
    do: :binary.decode_unsigned(Base.url_decode64!(Map.fetch!(jwk, member), padding: false))

  defp base64url(integer),
    do: Base.url_encode64(:binary.encode_unsigned(integer), padding: false)

  # The rejection of a key outside the limits of the library.
  defp limit_error(promise) do
    error = catch_exit(Web.await(promise))
    assert %Web.DOMException{name: "DataError"} = error
    assert error.message =~ "16384 bits"
  end

  # The rejection of a key with a modulus of less than 512 bits.
  defp small_error(promise) do
    error = catch_exit(Web.await(promise))
    assert %Web.DOMException{name: "DataError"} = error
    assert error.message =~ "less than 512 bits"
  end

  defp generate(algorithm, usages), do: await(SubtleCrypto.generate_key(algorithm, true, usages))

  defp await(promise), do: Web.await(promise)
  defp bytes(promise), do: to_string(await(promise))

  defp assert_reject(name, promise) do
    assert %Web.DOMException{name: ^name} = catch_exit(Web.await(promise))
  end
end
