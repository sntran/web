defmodule Web.SubtleCryptoMLKEMTest do
  # ML-KEM-512, ML-KEM-768, and ML-KEM-1024 of the Modern Algorithms in
  # the Web Cryptography API, and the methods `encapsulateKey()`,
  # `encapsulateBits()`, `decapsulateKey()`, and `decapsulateBits()`.
  # `:crypto` has ML-KEM only with OpenSSL 3.5 or later: see
  # `test/test_helper.exs`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.ArrayBuffer
  alias Web.CryptoKey
  alias Web.DOMException
  alias Web.SubtleCrypto
  alias Web.TypeError

  @moduletag :ml_kem

  doctest Web.SubtleCrypto, only: [encapsulate_key: 5, encapsulate_bits: 2]

  @public_usages ["encapsulateKey", "encapsulateBits"]
  @private_usages ["decapsulateKey", "decapsulateBits"]
  @all @public_usages ++ @private_usages

  # Each parameter set: the name, the sizes in bytes of the encapsulation
  # key, of the ciphertext, and of the expanded decapsulation key, and the
  # first bytes of its SubjectPublicKeyInfo and PrivateKeyInfo. The bytes
  # come from `WebCryptoAPI/modern-algos/import_export/ML-KEM_importKey_fixtures.js`
  # of WPT, with the seed of that file.
  @sets [
    {"ML-KEM-512", 800, 768, "30820332300b06096086480165030404010382032100",
     "3054020100300b060960864801650304040104428040",
     "a526c1a4847a68ad53d6e31fe7b798e4608c4117538308cdf5c07ae2f45e866d763cadcb194bbd901625a3354e95b95082eba1318da00b2898128e1e38fc81d3"},
    {"ML-KEM-768", 1184, 1088, "308204b2300b0609608648016503040402038204a100",
     "3054020100300b060960864801650304040204428040",
     "a6c81d64c63050a48fd7026c6aa2e76b6f8f020eb7fd9c115bd54bc87059f337c909f0aac05634e47a10498b1e0be0758f027c153f5bd25ea07b63bdac3debbf"},
    {"ML-KEM-1024", 1568, 1568, "30820632300b06096086480165030404030382062100",
     "3054020100300b060960864801650304040304428040",
     "9875b2e6b586f481a77da608b55fced28870db7d06767a5326f439cd32623b2ee8421191ccfca2b97474f21c84c1fb4127036591ae15c390ea0e9e2031398e71"}
  ]

  @names Enum.map(@sets, &elem(&1, 0))

  setup_all do
    pairs = Map.new(@names, &{&1, await(SubtleCrypto.generate_key(&1, true, @all))})
    %{pairs: pairs}
  end

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  describe "generate_key/3" do
    test "makes a key pair of each parameter set", %{pairs: pairs} do
      for {name, size, _ciphertext, _spki, _pkcs8, _seed} <- @sets do
        %{public_key: public, private_key: private} = pairs[name]

        assert %CryptoKey{type: "public", extractable: true, usages: @public_usages} = public
        assert %CryptoKey{type: "private", extractable: true, usages: @private_usages} = private
        assert public.algorithm == %{name: name}
        assert private.algorithm == %{name: name}

        assert ArrayBuffer.byte_length(await(SubtleCrypto.export_key("raw-public", public))) ==
                 size
      end
    end

    test "matches the name with no case, and gives the public key with extractable true" do
      pair = await(SubtleCrypto.generate_key("ml-kem-768", false, ["decapsulateBits"]))
      assert pair.public_key.algorithm == %{name: "ML-KEM-768"}
      assert {pair.public_key.extractable, pair.public_key.usages} == {true, []}

      assert {pair.private_key.extractable, pair.private_key.usages} ==
               {false, ["decapsulateBits"]}
    end

    test "refuses a usage of an other kind, and a private key with no usage" do
      for usages <- [["sign"], ["encapsulateKey", "deriveBits"], [], ["encapsulateBits"]] do
        assert_reject("SyntaxError", SubtleCrypto.generate_key("ML-KEM-512", true, usages))
      end
    end

    test "gives a different key each time" do
      raw = fn ->
        bytes(SubtleCrypto.export_key("raw-public", generate("ML-KEM-512").public_key))
      end

      assert raw.() != raw.()
    end
  end

  describe "import_key/5 and export_key/2 of a public key" do
    test "give the same key in the formats raw-public, spki, and jwk", %{pairs: pairs} do
      for {name, _size, _ciphertext, spki_head, _pkcs8, _seed} <- @sets do
        public = pairs[name].public_key
        raw = bytes(SubtleCrypto.export_key("raw-public", public))
        spki = bytes(SubtleCrypto.export_key("spki", public))
        jwk = await(SubtleCrypto.export_key("jwk", public))

        # The SubjectPublicKeyInfo of RFC 9935, as in WPT.
        assert spki == Base.decode16!(spki_head, case: :lower) <> raw

        assert jwk == %{
                 kty: "AKP",
                 alg: name,
                 pub: Base.url_encode64(raw, padding: false),
                 key_ops: @public_usages,
                 ext: true
               }

        for {format, data} <- [{"raw-public", raw}, {"spki", spki}, {"jwk", jwk}] do
          key = await(SubtleCrypto.import_key(format, data, name, true, ["encapsulateBits"]))
          assert %CryptoKey{type: "public", usages: ["encapsulateBits"]} = key
          assert key.algorithm == %{name: name}
          assert bytes(SubtleCrypto.export_key("raw-public", key)) == raw
        end
      end
    end

    test "the imported key encapsulates for the private key", %{pairs: pairs} do
      pair = pairs["ML-KEM-1024"]
      raw = bytes(SubtleCrypto.export_key("raw-public", pair.public_key))

      key =
        await(SubtleCrypto.import_key("raw-public", raw, "ML-KEM-1024", false, @public_usages))

      bits = await(SubtleCrypto.encapsulate_bits("ML-KEM-1024", key))

      assert to_string(bits.shared_key) ==
               bytes(
                 SubtleCrypto.decapsulate_bits("ML-KEM-1024", pair.private_key, bits.ciphertext)
               )
    end

    test "a key of a wrong size is a DataError", %{pairs: pairs} do
      raw = bytes(SubtleCrypto.export_key("raw-public", pairs["ML-KEM-768"].public_key))
      spki = bytes(SubtleCrypto.export_key("spki", pairs["ML-KEM-768"].public_key))
      short = binary_part(raw, 0, 1183)

      assert_reject("DataError", import("raw-public", short, "ML-KEM-768", @public_usages))
      assert_reject("DataError", import("raw-public", raw, "ML-KEM-512", @public_usages))
      assert_reject("DataError", import("raw-public", "", "ML-KEM-768", @public_usages))
      assert_reject("DataError", import("spki", spki, "ML-KEM-1024", @public_usages))
      jwk = %{kty: "AKP", alg: "ML-KEM-768", pub: Base.url_encode64(short, padding: false)}
      assert_reject("DataError", import("jwk", jwk, "ML-KEM-768", @public_usages))
    end

    test "a SubjectPublicKeyInfo of an other algorithm or with parameters is a DataError",
         %{pairs: pairs} do
      raw = bytes(SubtleCrypto.export_key("raw-public", pairs["ML-KEM-512"].public_key))
      # The object identifier of ML-KEM-768, and a NULL as parameters.
      other = Base.decode16!("30820332300b06096086480165030404020382032100", case: :lower) <> raw

      null =
        Base.decode16!("30820334300d060960864801650304040105000382032100", case: :lower) <> raw

      for data <- [other, null, "not DER", raw] do
        assert_reject("DataError", import("spki", data, "ML-KEM-512", @public_usages))
      end
    end

    test "a JSON Web Key with a wrong member is a DataError", %{pairs: pairs} do
      jwk = await(SubtleCrypto.export_key("jwk", pairs["ML-KEM-512"].public_key))

      cases = [
        Map.put(jwk, :kty, "OKP"),
        Map.delete(jwk, :kty),
        Map.put(jwk, :alg, "ML-KEM-768"),
        Map.delete(jwk, :alg),
        Map.put(jwk, :use, "sig"),
        Map.put(jwk, :key_ops, ["encapsulateKey"]),
        Map.put(jwk, :key_ops, ["encapsulateBits", "encapsulateBits"]),
        Map.put(jwk, :ext, false),
        Map.put(jwk, :pub, "not base64url!"),
        Map.delete(jwk, :pub)
      ]

      for data <- cases do
        assert_reject("DataError", import("jwk", data, "ML-KEM-512", ["encapsulateBits"]))
      end

      # The member use "enc", and no check of use with no usages.
      assert %CryptoKey{} = await(import("jwk", Map.put(jwk, :use, "enc"), "ML-KEM-512", []))
      assert %CryptoKey{} = await(import("jwk", Map.put(jwk, :use, "sig"), "ML-KEM-512", []))
    end

    test "the members kty and alg come before use in the sequence of the checks",
         %{pairs: pairs} do
      jwk = await(SubtleCrypto.export_key("jwk", pairs["ML-KEM-512"].public_key))
      wrong = %{jwk | kty: "OKP", alg: "ML-KEM-768"} |> Map.put(:use, "sig")

      assert %DOMException{name: "DataError", message: "The member kty of the JWK is not AKP."} =
               reason(import("jwk", wrong, "ML-KEM-512", ["encapsulateBits"]))

      assert %DOMException{message: "The member alg of the JWK is not ML-KEM-512."} =
               reason(import("jwk", %{wrong | kty: "AKP"}, "ML-KEM-512", ["encapsulateBits"]))
    end

    test "a usage of a private key is a SyntaxError", %{pairs: pairs} do
      public = pairs["ML-KEM-512"].public_key
      raw = bytes(SubtleCrypto.export_key("raw-public", public))
      spki = bytes(SubtleCrypto.export_key("spki", public))
      jwk = await(SubtleCrypto.export_key("jwk", public))

      for {format, data} <- [{"raw-public", raw}, {"spki", spki}, {"jwk", jwk}],
          usages <- [["decapsulateBits"], ["sign"]] do
        assert_reject("SyntaxError", import(format, data, "ML-KEM-512", usages))
      end
    end

    test "an other format is a NotSupportedError", %{pairs: pairs} do
      raw = bytes(SubtleCrypto.export_key("raw-public", pairs["ML-KEM-512"].public_key))

      for format <- ["raw", "raw-secret", "raw-private"] do
        assert_reject("NotSupportedError", import(format, raw, "ML-KEM-512", @public_usages))

        assert_reject(
          "NotSupportedError",
          SubtleCrypto.export_key(format, pairs["ML-KEM-512"].public_key)
        )
      end
    end
  end

  describe "the private keys: the limits of :crypto" do
    test "an import of a seed is a NotSupportedError: :crypto cannot make a key from a seed" do
      for {name, _size, _ciphertext, _spki, pkcs8_head, seed} <- @sets do
        seed = Base.decode16!(seed, case: :lower)
        pkcs8 = Base.decode16!(pkcs8_head, case: :lower) <> seed
        jwk = %{kty: "AKP", alg: name, priv: Base.url_encode64(seed, padding: false), pub: "AA"}

        for {format, data} <- [{"raw-seed", seed}, {"pkcs8", pkcs8}, {"jwk", jwk}] do
          assert %DOMException{name: "NotSupportedError", message: message} =
                   reason(import(format, data, name, @private_usages))

          assert message == "The library cannot make an ML-KEM key from a seed."
        end
      end
    end

    test "a seed of a wrong size is a DataError" do
      for seed <- ["", :binary.copy(<<1>>, 32), :binary.copy(<<1>>, 65)] do
        assert_reject("DataError", import("raw-seed", seed, "ML-KEM-768", @private_usages))
        jwk = %{kty: "AKP", alg: "ML-KEM-768", priv: Base.url_encode64(seed, padding: false)}
        assert_reject("DataError", import("jwk", jwk, "ML-KEM-768", @private_usages))
        pkcs8 = pkcs8("ML-KEM-768", <<0x80, byte_size(seed), seed::binary>>)
        assert_reject("DataError", import("pkcs8", pkcs8, "ML-KEM-768", @private_usages))
      end
    end

    test "a PrivateKeyInfo in the expanded form or in the form both is a NotSupportedError" do
      expanded = :binary.copy(<<1>>, 1632)
      seed = :binary.copy(<<2>>, 64)
      expanded_form = pkcs8("ML-KEM-512", octet_string(expanded))
      both = pkcs8("ML-KEM-512", sequence([octet_string(seed), octet_string(expanded)]))

      assert %DOMException{name: "NotSupportedError", message: message} =
               reason(import("pkcs8", expanded_form, "ML-KEM-512", @private_usages))

      assert message == "The library does not support an expanded ML-KEM key."

      assert %DOMException{name: "NotSupportedError", message: message} =
               reason(import("pkcs8", both, "ML-KEM-512", @private_usages))

      assert message =~ "cannot check the seed"
    end

    test "a PrivateKeyInfo that is not an ML-KEM private key is a DataError" do
      seed = :binary.copy(<<2>>, 64)

      cases = [
        # The form both with a seed of a wrong size, with one element, and
        # with a wrong tag.
        pkcs8(
          "ML-KEM-512",
          sequence([octet_string(binary_part(seed, 0, 32)), octet_string("x")])
        ),
        pkcs8("ML-KEM-512", sequence([octet_string(seed)])),
        pkcs8("ML-KEM-512", sequence([<<0x80, 64, seed::binary>>, octet_string("x")])),
        # A private key that is not one element of DER, or of an other tag.
        pkcs8("ML-KEM-512", <<0x80, 64, seed::binary, 0>>),
        pkcs8("ML-KEM-512", <<0x81, 64, seed::binary>>),
        # The object identifier of ML-KEM-768, and bytes that are not DER.
        pkcs8("ML-KEM-768", <<0x80, 64, seed::binary>>),
        "not DER"
      ]

      for data <- cases do
        assert_reject("DataError", import("pkcs8", data, "ML-KEM-512", @private_usages))
      end
    end

    test "a usage of a public key is a SyntaxError" do
      seed = :binary.copy(<<1>>, 64)
      jwk = %{kty: "AKP", alg: "ML-KEM-512", priv: Base.url_encode64(seed, padding: false)}

      for {format, data} <- [
            {"raw-seed", seed},
            {"pkcs8", pkcs8("ML-KEM-512", <<0x80, 64, seed::binary>>)},
            {"jwk", jwk}
          ] do
        assert_reject("SyntaxError", import(format, data, "ML-KEM-512", ["encapsulateBits"]))
      end
    end

    test "an export of a generated private key is an OperationError: :crypto does not give its seed",
         %{pairs: pairs} do
      private = pairs["ML-KEM-768"].private_key

      for format <- ["pkcs8", "raw-seed", "jwk"] do
        assert %DOMException{name: "OperationError", message: message} =
                 reason(SubtleCrypto.export_key(format, private))

        assert message == "The library does not know the seed of the ML-KEM key."
      end
    end

    test "a format of the other key type is an InvalidAccessError", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-768"]

      for {format, key} <- [
            {"spki", private},
            {"raw-public", private},
            {"pkcs8", public},
            {"raw-seed", public}
          ] do
        assert_reject("InvalidAccessError", SubtleCrypto.export_key(format, key))
      end
    end

    test "a key that is not extractable is an InvalidAccessError" do
      pair = await(SubtleCrypto.generate_key("ML-KEM-512", false, @all))
      assert_reject("InvalidAccessError", SubtleCrypto.export_key("pkcs8", pair.private_key))
    end
  end

  describe "get_public_key/2" do
    test "gives the public key of the private key", %{pairs: pairs} do
      for name <- @names do
        %{public_key: public, private_key: private} = pairs[name]
        key = await(SubtleCrypto.get_public_key(private, ["encapsulateKey"]))

        assert %CryptoKey{type: "public", extractable: true, usages: ["encapsulateKey"]} = key
        assert key.algorithm == %{name: name}

        assert bytes(SubtleCrypto.export_key("raw-public", key)) ==
                 bytes(SubtleCrypto.export_key("raw-public", public))
      end
    end

    test "a usage of a private key is a SyntaxError, and a public key is an InvalidAccessError",
         %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]
      assert_reject("SyntaxError", SubtleCrypto.get_public_key(private, ["decapsulateBits"]))
      assert_reject("InvalidAccessError", SubtleCrypto.get_public_key(public, []))
    end
  end

  # ---------------------------------------------------------------------------
  # Encapsulation
  # ---------------------------------------------------------------------------

  describe "encapsulate_bits/2 and decapsulate_bits/3" do
    test "give the same secret of 256 bits, and a ciphertext of the size of the set",
         %{pairs: pairs} do
      for {name, _size, ciphertext_size, _spki, _pkcs8, _seed} <- @sets do
        %{public_key: public, private_key: private} = pairs[name]
        bits = await(SubtleCrypto.encapsulate_bits(%{name: name}, public))

        assert %{shared_key: %ArrayBuffer{} = secret, ciphertext: %ArrayBuffer{} = ciphertext} =
                 bits

        assert map_size(bits) == 2
        assert ArrayBuffer.byte_length(secret) == 32
        assert ArrayBuffer.byte_length(ciphertext) == ciphertext_size

        decapsulated = await(SubtleCrypto.decapsulate_bits(name, private, ciphertext))
        assert %ArrayBuffer{} = decapsulated
        assert to_string(decapsulated) == to_string(secret)
      end
    end

    test "give a new secret each time", %{pairs: pairs} do
      public = pairs["ML-KEM-512"].public_key
      first = await(SubtleCrypto.encapsulate_bits("ML-KEM-512", public))
      second = await(SubtleCrypto.encapsulate_bits("ML-KEM-512", public))
      assert to_string(first.shared_key) != to_string(second.shared_key)
      assert to_string(first.ciphertext) != to_string(second.ciphertext)
    end

    test "accept a ciphertext as a binary, a Web.ArrayBuffer, or a Web.Uint8Array",
         %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-768"]
      bits = await(SubtleCrypto.encapsulate_bits("ML-KEM-768", public))
      ciphertext = to_string(bits.ciphertext)

      for data <- [
            ciphertext,
            ArrayBuffer.new(ciphertext),
            Web.Uint8Array.new(ArrayBuffer.new(ciphertext))
          ] do
        assert bytes(SubtleCrypto.decapsulate_bits("ML-KEM-768", private, data)) ==
                 to_string(bits.shared_key)
      end
    end

    test "a changed ciphertext gives a different secret, with no error", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-768"]
      bits = await(SubtleCrypto.encapsulate_bits("ML-KEM-768", public))
      <<first, rest::binary>> = to_string(bits.ciphertext)
      changed = <<Bitwise.bxor(first, 1), rest::binary>>

      secret = bytes(SubtleCrypto.decapsulate_bits("ML-KEM-768", private, changed))
      assert byte_size(secret) == 32
      assert secret != to_string(bits.shared_key)
    end

    test "a ciphertext of a wrong size is an OperationError", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-768"]

      ciphertext =
        to_string(await(SubtleCrypto.encapsulate_bits("ML-KEM-768", public)).ciphertext)

      for data <- ["", binary_part(ciphertext, 0, 1087), ciphertext <> <<0>>] do
        assert_reject(
          "OperationError",
          SubtleCrypto.decapsulate_bits("ML-KEM-768", private, data)
        )
      end
    end

    test "a key that fails the encapsulation key check of FIPS 203 is an OperationError" do
      # Each coefficient of 12 bits is 4095: more than the modulus 3329.
      key = await(import("raw-public", :binary.copy(<<0xFF>>, 800), "ML-KEM-512", @public_usages))

      assert %DOMException{name: "OperationError", message: message} =
               reason(SubtleCrypto.encapsulate_bits("ML-KEM-512", key))

      assert message == "The encapsulation key check failed."

      assert_reject(
        "OperationError",
        SubtleCrypto.encapsulate_key("ML-KEM-512", key, "HKDF", false, ["deriveBits"])
      )
    end
  end

  describe "encapsulate_key/5 and decapsulate_key/6" do
    test "give the same shared key, with the extractable flag and the usages", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]

      # A key of HKDF cannot be extractable.
      shared_types = [
        {%{name: "AES-GCM", length: 256}, ["decrypt", "encrypt"], %{name: "AES-GCM", length: 256},
         [true, false]},
        {%{name: "HMAC", hash: "SHA-256"}, ["sign"],
         %{name: "HMAC", hash: %{name: "SHA-256"}, length: 256}, [true, false]},
        {"HKDF", ["deriveBits"], %{name: "HKDF"}, [false]},
        {"ChaCha20-Poly1305", ["encrypt"], %{name: "ChaCha20-Poly1305"}, [true]}
      ]

      for {type, usages, algorithm, flags} <- shared_types, extractable <- flags do
        encapsulated =
          await(SubtleCrypto.encapsulate_key("ML-KEM-512", public, type, extractable, usages))

        assert %{shared_key: %CryptoKey{} = key, ciphertext: %ArrayBuffer{} = ciphertext} =
                 encapsulated

        assert map_size(encapsulated) == 2
        assert ArrayBuffer.byte_length(ciphertext) == 768
        assert {key.type, key.extractable, key.algorithm} == {"secret", extractable, algorithm}
        assert key.usages == Enum.sort_by(usages, &(&1 != "encrypt"))

        decapsulated =
          await(
            SubtleCrypto.decapsulate_key(
              "ML-KEM-512",
              private,
              ciphertext,
              type,
              extractable,
              usages
            )
          )

        assert %CryptoKey{} = decapsulated
        assert {decapsulated.algorithm, decapsulated.usages} == {algorithm, key.usages}
        assert decapsulated.material == key.material
      end
    end

    test "the shared secret is the secret of encapsulate_bits/2", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-768"]
      key = await(SubtleCrypto.encapsulate_key("ML-KEM-768", public, "AES-KW", true, ["wrapKey"]))
      secret = bytes(SubtleCrypto.decapsulate_bits("ML-KEM-768", private, key.ciphertext))
      assert bytes(SubtleCrypto.export_key("raw", key.shared_key)) == secret
    end

    test "a shared key with no usage is a SyntaxError", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]
      ciphertext = await(SubtleCrypto.encapsulate_bits("ML-KEM-512", public)).ciphertext

      assert %DOMException{name: "SyntaxError", message: "The shared key must have a usage."} =
               reason(SubtleCrypto.encapsulate_key("ML-KEM-512", public, "AES-GCM", true, []))

      assert_reject(
        "SyntaxError",
        SubtleCrypto.decapsulate_key("ML-KEM-512", private, ciphertext, "AES-GCM", true, [])
      )
    end

    test "a shared key algorithm that cannot import the secret is an error of the import",
         %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]
      ciphertext = await(SubtleCrypto.encapsulate_bits("ML-KEM-512", public)).ciphertext
      hmac128 = %{name: "HMAC", hash: "SHA-256", length: 128}

      cases = [
        {"DataError", hmac128, ["sign"]},
        {"NotSupportedError", "Ed25519", ["verify"]},
        {"NotSupportedError", "Unknown", ["encrypt"]},
        {"SyntaxError", "AES-GCM", ["sign"]},
        {TypeError, %{name: "HMAC"}, ["sign"]}
      ]

      for {error, type, usages} <- cases do
        assert_reject(
          error,
          SubtleCrypto.encapsulate_key("ML-KEM-512", public, type, true, usages)
        )

        assert_reject(
          error,
          SubtleCrypto.decapsulate_key("ML-KEM-512", private, ciphertext, type, true, usages)
        )
      end
    end
  end

  describe "the checks of the encapsulation and decapsulation" do
    test "a key of an other algorithm or with no usage is an InvalidAccessError", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]
      ciphertext = await(SubtleCrypto.encapsulate_bits("ML-KEM-512", public)).ciphertext
      only_bits = await(import("spki", spki(public), "ML-KEM-512", ["encapsulateBits"]))

      bits_pair =
        await(
          SubtleCrypto.generate_key("ML-KEM-512", false, @public_usages ++ ["decapsulateBits"])
        )

      cases = [
        SubtleCrypto.encapsulate_bits("ML-KEM-768", public),
        SubtleCrypto.encapsulate_key("ML-KEM-768", public, "HKDF", false, ["deriveBits"]),
        SubtleCrypto.decapsulate_bits("ML-KEM-768", private, ciphertext),
        SubtleCrypto.decapsulate_key("ML-KEM-768", private, ciphertext, "HKDF", false, [
          "deriveBits"
        ]),
        SubtleCrypto.encapsulate_key("ML-KEM-512", only_bits, "HKDF", false, ["deriveBits"]),
        SubtleCrypto.decapsulate_key(
          "ML-KEM-512",
          bits_pair.private_key,
          ciphertext,
          "HKDF",
          false,
          ["deriveBits"]
        ),
        # A private key has no usage of an encapsulation, and a public key
        # no usage of a decapsulation.
        SubtleCrypto.encapsulate_bits("ML-KEM-512", private),
        SubtleCrypto.decapsulate_bits("ML-KEM-512", public, ciphertext)
      ]

      for promise <- cases do
        assert %DOMException{name: "InvalidAccessError", message: message} = reason(promise)
        assert message =~ ~r/^The key (is not a key of the algorithm|does not have the usage)/
      end
    end

    test "a key of the wrong type is an InvalidAccessError", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]
      ciphertext = await(SubtleCrypto.encapsulate_bits("ML-KEM-512", public)).ciphertext
      # The usages of the other type: no import or generation gives them.
      public = %{public | usages: @private_usages}
      private = %{private | usages: @public_usages}

      for promise <- [
            SubtleCrypto.encapsulate_bits("ML-KEM-512", private),
            SubtleCrypto.decapsulate_bits("ML-KEM-512", public, ciphertext)
          ] do
        assert %DOMException{
                 name: "InvalidAccessError",
                 message: "The key type does not match the operation."
               } = reason(promise)
      end
    end

    test "an algorithm that is not a KEM is a NotSupportedError", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]

      for name <- ["AES-GCM", "ML-DSA-44", "MLKEM768-X25519", "Unknown"] do
        assert_reject("NotSupportedError", SubtleCrypto.encapsulate_bits(name, public))
        assert_reject("NotSupportedError", SubtleCrypto.decapsulate_bits(name, private, ""))
      end
    end

    test "the normalizations come before the checks of the key", %{pairs: pairs} do
      private = pairs["ML-KEM-512"].private_key

      # The key does not have the usage, but the shared key algorithm is
      # not known.
      assert_reject(
        "NotSupportedError",
        SubtleCrypto.encapsulate_key("ML-KEM-512", private, "Unknown", true, ["sign"])
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.decapsulate_key("ML-KEM-512", private, "", "Unknown", true, ["sign"])
      )
    end

    test "an argument of a wrong type raises Web.TypeError at once", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-KEM-512"]

      assert_raise TypeError, fn ->
        SubtleCrypto.encapsulate_bits("ML-KEM-512", dynamic("key"))
      end

      assert_raise TypeError, fn ->
        SubtleCrypto.encapsulate_key("ML-KEM-512", dynamic(nil), "HKDF", true, [])
      end

      assert_raise TypeError, fn ->
        SubtleCrypto.encapsulate_key("ML-KEM-512", public, "HKDF", dynamic(1), [])
      end

      assert_raise TypeError, fn ->
        SubtleCrypto.encapsulate_key("ML-KEM-512", public, "HKDF", true, ["x"])
      end

      assert_raise TypeError, fn -> SubtleCrypto.decapsulate_bits("ML-KEM-512", private, 42) end

      assert_raise TypeError, fn ->
        SubtleCrypto.decapsulate_bits("ML-KEM-512", dynamic(:key), "")
      end

      assert_raise TypeError, fn ->
        SubtleCrypto.decapsulate_key("ML-KEM-512", private, nil, "HKDF", true, ["deriveBits"])
      end

      assert_raise TypeError, fn ->
        SubtleCrypto.decapsulate_key("ML-KEM-512", private, "", "HKDF", dynamic("true"), [
          "deriveBits"
        ])
      end
    end
  end

  # ---------------------------------------------------------------------------
  # supports/3
  # ---------------------------------------------------------------------------

  describe "supports/3" do
    test "gives true for each operation of ML-KEM" do
      operations = ["generateKey", "importKey", "exportKey", "getPublicKey"] ++ @all

      for name <- @names, operation <- operations do
        assert SubtleCrypto.supports(operation, name), "#{operation} #{name}"
      end

      for operation <- ["sign", "verify", "encrypt", "deriveBits", "wrapKey"] do
        refute SubtleCrypto.supports(operation, "ML-KEM-768")
      end
    end

    test "checks the shared key algorithm of encapsulateKey and decapsulateKey" do
      for operation <- ["encapsulateKey", "decapsulateKey"] do
        assert SubtleCrypto.supports(operation, "ML-KEM-768", %{
                 name: "HMAC",
                 hash: "SHA-256",
                 length: 256
               })

        assert SubtleCrypto.supports(operation, "ML-KEM-512", %{name: "AES-GCM", length: 256})
        assert SubtleCrypto.supports(operation, "ML-KEM-1024", "HKDF")

        # The import of a secret of 256 bits fails.
        refute SubtleCrypto.supports(operation, "ML-KEM-768", %{
                 name: "HMAC",
                 hash: "SHA-256",
                 length: 128
               })

        refute SubtleCrypto.supports(operation, "ML-KEM-768", %{
                 name: "HMAC",
                 hash: "SHA-256",
                 length: 512
               })

        refute SubtleCrypto.supports(operation, "ML-KEM-768", "Ed25519")
        # The import of the shared key algorithm is not known.
        refute SubtleCrypto.supports(operation, "ML-KEM-768", "Unknown")
        refute SubtleCrypto.supports(operation, "ML-KEM-768", %{name: "HMAC", hash: "MD5"})
        # The algorithm has no shared key length.
        refute SubtleCrypto.supports(operation, "AES-GCM", "AES-GCM")
      end

      # The other two operations do not use the additional algorithm.
      assert SubtleCrypto.supports("encapsulateBits", "ML-KEM-768", "Ed25519")
      assert SubtleCrypto.supports("decapsulateBits", "ML-KEM-768", 128)
    end
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  describe "properties" do
    property "decapsulate_bits/3 gives the secret of encapsulate_bits/2, and a changed ciphertext does not",
             %{pairs: pairs} do
      check all(
              name <- member_of(@names),
              index <- integer(0..767),
              bit <- integer(0..7),
              max_runs: 15
            ) do
        %{public_key: public, private_key: private} = pairs[name]
        bits = await(SubtleCrypto.encapsulate_bits(name, public))
        ciphertext = to_string(bits.ciphertext)

        assert bytes(SubtleCrypto.decapsulate_bits(name, private, ciphertext)) ==
                 to_string(bits.shared_key)

        <<head::binary-size(^index), byte, rest::binary>> = ciphertext
        changed = <<head::binary, Bitwise.bxor(byte, Bitwise.bsl(1, bit)), rest::binary>>

        refute bytes(SubtleCrypto.decapsulate_bits(name, private, changed)) ==
                 to_string(bits.shared_key)
      end
    end

    property "the export and the import of a public key give the same key" do
      check all(
              name <- member_of(@names),
              format <- member_of(["raw-public", "spki", "jwk"]),
              max_runs: 9
            ) do
        public = generate(name).public_key
        data = await(SubtleCrypto.export_key(format, public))
        data = if format == "jwk", do: data, else: to_string(data)
        key = await(import(format, data, name, @public_usages))
        assert key.material == public.material
        assert key.usages == public.usages
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp generate(name), do: await(SubtleCrypto.generate_key(name, true, @all))

  defp import(format, data, name, usages),
    do: SubtleCrypto.import_key(format, data, name, true, usages)

  defp spki(key), do: bytes(SubtleCrypto.export_key("spki", key))

  # A PrivateKeyInfo with the object identifier of `name`, and the bytes of
  # the private key.
  defp pkcs8(name, private) do
    {^name, _size, _ciphertext, _spki, head, _seed} = List.keyfind(@sets, name, 0)
    # The version and the AlgorithmIdentifier, after the tag and the length.
    prefix = binary_part(Base.decode16!(head, case: :lower), 2, 16)
    content = prefix <> octet_string(private)
    <<0x30>> <> der_length(byte_size(content)) <> content
  end

  defp octet_string(bytes), do: <<0x04>> <> der_length(byte_size(bytes)) <> bytes

  defp sequence(items) do
    content = Enum.join(items)
    <<0x30>> <> der_length(byte_size(content)) <> content
  end

  defp der_length(size) when size < 128, do: <<size>>
  defp der_length(size) when size < 256, do: <<0x81, size>>
  defp der_length(size), do: <<0x82, size::16>>

  defp await(promise), do: Web.await(promise)
  defp bytes(promise), do: to_string(await(promise))

  defp reason(promise), do: catch_exit(Web.await(promise))

  defp assert_reject(name, promise) when is_binary(name) do
    assert %DOMException{name: ^name} = reason(promise)
  end

  defp assert_reject(module, promise) when is_atom(module) do
    assert %^module{} = reason(promise)
  end
end
