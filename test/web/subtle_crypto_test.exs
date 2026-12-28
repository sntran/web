defmodule Web.SubtleCryptoTest do
  use ExUnit.Case, async: true

  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.ArrayBuffer
  alias Web.CryptoKey
  alias Web.DOMException
  alias Web.SubtleCrypto
  alias Web.TypeError
  alias Web.Uint8Array

  # The examples of ML-KEM run in `Web.SubtleCryptoMLKEMTest`: `:crypto`
  # has ML-KEM only with OpenSSL 3.5 or later.
  doctest Web.SubtleCrypto, except: [encapsulate_key: 5, encapsulate_bits: 2]

  @key128 "0123456789abcdef"
  @iv :binary.copy(<<1>>, 16)

  # ---------------------------------------------------------------------------
  # Promises
  # ---------------------------------------------------------------------------

  describe "the promises" do
    test "are settled when the function returns, with no process" do
      fulfilled = SubtleCrypto.digest("SHA-1", "abc")
      rejected = SubtleCrypto.digest("MD5", "abc")

      assert %Web.Promise{pid: nil, state: {:fulfilled, %ArrayBuffer{}}} = fulfilled
      assert %Web.Promise{pid: nil, state: {:rejected, %DOMException{}}} = rejected
    end

    # An error of `:crypto` is not an error of the Standard: it is a failure
    # of the operation. Its stacktrace has the arguments of the call, such as
    # the key material. The key of the test has material that `:crypto`
    # refuses.
    test "an error of :crypto rejects with an OperationError that has no key material" do
      algorithm = %{name: "HMAC", hash: "SHA-256"}
      key = await(SubtleCrypto.import_key("raw", @key128, algorithm, false, ["sign", "verify"]))
      broken = %{key | material: ["hmac-test-s3cret", :not_bytes]}

      for promise <- [
            SubtleCrypto.sign("HMAC", broken, "data"),
            SubtleCrypto.verify("HMAC", broken, "signature", "data")
          ] do
        assert %Web.Promise{state: {:rejected, error}} = promise
        assert %DOMException{name: "OperationError", message: "The operation failed."} = error
        refute inspect(error) =~ "hmac-test-s3cret"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Normalize an algorithm
  # ---------------------------------------------------------------------------

  describe "normalize an algorithm" do
    test "the match of the name is case-insensitive, and gives the registered name" do
      key = await(SubtleCrypto.generate_key(%{name: "aEs-gCm", length: 128}, true, ["encrypt"]))
      assert key.algorithm.name == "AES-GCM"

      assert bytes(SubtleCrypto.digest("sha-256", "")) ==
               bytes(SubtleCrypto.digest(%{name: "SHA-256"}, ""))
    end

    test "the match is ASCII case-insensitive only" do
      # U+017F LATIN SMALL LETTER LONG S is S in the Unicode upper case.
      assert_reject("NotSupportedError", SubtleCrypto.digest("\u017Fha-256", "x"))
    end

    test "an unknown name, or a name with no such operation, is a NotSupportedError" do
      assert_reject("NotSupportedError", SubtleCrypto.digest("MD5", "abc"))
      assert_reject("NotSupportedError", SubtleCrypto.digest("AES-GCM", "abc"))
      assert_reject("NotSupportedError", SubtleCrypto.generate_key("HKDF", false, ["deriveKey"]))
      assert_reject("NotSupportedError", SubtleCrypto.generate_key("SHA-256", false, ["sign"]))
    end

    test "an algorithm that is not a string or a map is a TypeError" do
      for algorithm <- [42, nil, ["SHA-1"], ArrayBuffer.new(1)] do
        assert_reject(TypeError, SubtleCrypto.digest(algorithm, "abc"))
      end
    end

    test "a map with no name, or with a name that is not a string, is a TypeError" do
      assert_reject(TypeError, SubtleCrypto.digest(%{}, "abc"))
      assert_reject(TypeError, SubtleCrypto.digest(%{name: :sha256}, "abc"))
    end

    test "a required member that is missing or nil is a TypeError" do
      key = import_aes("AES-GCM", ["encrypt"])
      assert_reject(TypeError, SubtleCrypto.encrypt("AES-GCM", key, "data"))
      assert_reject(TypeError, SubtleCrypto.encrypt(%{name: "AES-GCM", iv: nil}, key, "data"))
      assert_reject(TypeError, SubtleCrypto.generate_key("HMAC", true, ["sign"]))
      assert_reject(TypeError, SubtleCrypto.generate_key(%{name: "AES-CBC"}, true, ["encrypt"]))
    end

    test "a member with a value of a wrong type is a TypeError" do
      key = import_aes("AES-GCM", ["encrypt"])
      assert_reject(TypeError, SubtleCrypto.encrypt(%{name: "AES-GCM", iv: 12}, key, "data"))

      assert_reject(
        TypeError,
        SubtleCrypto.encrypt(%{name: "AES-GCM", iv: @iv, tag_length: 256}, key, "data")
      )

      for length <- [-1, 65_536, 1.5, "128"] do
        assert_reject(
          TypeError,
          SubtleCrypto.generate_key(%{name: "AES-GCM", length: length}, true, ["encrypt"])
        )
      end

      rsa = %{name: "RSA-PSS", modulus_length: 1024, public_exponent: [1, 0, 1], hash: "SHA-256"}
      assert_reject(TypeError, SubtleCrypto.generate_key(rsa, true, ["sign"]))

      assert_reject(
        TypeError,
        SubtleCrypto.generate_key(%{name: "ECDSA", named_curve: 256}, true, ["sign"])
      )

      assert_reject(
        TypeError,
        SubtleCrypto.generate_key(%{name: "HMAC", hash: 1}, true, ["sign"])
      )

      assert_reject(
        TypeError,
        SubtleCrypto.derive_bits(%{name: "ECDH", public: "key"}, import_hkdf(), 8)
      )
    end

    test "the member hash is a normalized hash algorithm" do
      assert_reject(
        "NotSupportedError",
        SubtleCrypto.generate_key(%{name: "HMAC", hash: "MD5"}, true, ["sign"])
      )

      key =
        await(
          SubtleCrypto.generate_key(%{name: "HMAC", hash: %{name: "sha-384"}}, true, ["sign"])
        )

      assert key.algorithm.hash == %{name: "SHA-384"}
    end

    test "a member of a BufferSource type takes a binary, an ArrayBuffer, or a Uint8Array" do
      key = import_aes("AES-CBC", ["encrypt", "decrypt"])
      expected = bytes(SubtleCrypto.encrypt(%{name: "AES-CBC", iv: @iv}, key, "data"))

      for iv <- [
            ArrayBuffer.new(@iv),
            Uint8Array.from(@iv),
            Uint8Array.new(ArrayBuffer.new(<<9>> <> @iv), 1)
          ] do
        assert bytes(SubtleCrypto.encrypt(%{name: "AES-CBC", iv: iv}, key, "data")) == expected
      end
    end

    test "a detached ArrayBuffer has no bytes" do
      buffer = ArrayBuffer.new(@iv)
      _detached = ArrayBuffer.detach(buffer)
      key = import_aes("AES-CBC", ["encrypt"])

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(%{name: "AES-CBC", iv: buffer}, key, "data")
      )

      empty = bytes(SubtleCrypto.digest("SHA-256", ""))
      assert bytes(SubtleCrypto.digest("SHA-256", buffer)) == empty

      view = Uint8Array.from(@key128)
      _detached = ArrayBuffer.detach(view.buffer)

      assert_reject(
        "DataError",
        SubtleCrypto.import_key("raw", view, "AES-CBC", true, ["encrypt"])
      )
    end

    test "an optional member that is nil is absent" do
      key = import_aes("AES-GCM", ["encrypt"])
      algorithm = %{name: "AES-GCM", iv: :binary.copy(<<0>>, 12)}
      expected = bytes(SubtleCrypto.encrypt(algorithm, key, "data"))
      nils = Map.merge(algorithm, %{tag_length: nil, additional_data: nil})
      assert bytes(SubtleCrypto.encrypt(nils, key, "data")) == expected
    end
  end

  # ---------------------------------------------------------------------------
  # Usages
  # ---------------------------------------------------------------------------

  describe "usages" do
    test "a usage that the algorithm does not allow is a SyntaxError" do
      assert_reject(
        "SyntaxError",
        SubtleCrypto.generate_key(%{name: "AES-GCM", length: 128}, true, ["sign"])
      )

      assert_reject(
        "SyntaxError",
        SubtleCrypto.generate_key("Ed25519", true, ["sign", "encrypt"])
      )

      assert_reject(
        "SyntaxError",
        SubtleCrypto.import_key("raw", @key128, "AES-KW", true, ["encrypt"])
      )

      assert_reject(
        "SyntaxError",
        SubtleCrypto.import_key("raw", "pw", "PBKDF2", false, ["sign"])
      )
    end

    test "a secret key or a private key with no usage is a SyntaxError" do
      assert_reject(
        "SyntaxError",
        SubtleCrypto.generate_key(%{name: "AES-GCM", length: 128}, true, [])
      )

      assert_reject("SyntaxError", SubtleCrypto.generate_key("Ed25519", true, ["verify"]))

      assert_reject(
        "SyntaxError",
        SubtleCrypto.generate_key(%{name: "ECDH", named_curve: "P-256"}, true, [])
      )

      assert_reject("SyntaxError", SubtleCrypto.import_key("raw", @key128, "AES-CTR", true, []))
      assert_reject("SyntaxError", SubtleCrypto.import_key("raw", "pw", "HKDF", false, []))

      rsa = %{name: "RSA-OAEP", modulus_length: 1024, public_exponent: <<1, 0, 1>>, hash: "SHA-1"}
      assert_reject("SyntaxError", SubtleCrypto.generate_key(rsa, true, ["encrypt"]))
    end

    test "a public key can have no usage" do
      pair = await(SubtleCrypto.generate_key("Ed25519", true, ["sign"]))

      public =
        await(
          SubtleCrypto.import_key(
            "raw",
            bytes(SubtleCrypto.export_key("raw", pair.public_key)),
            "Ed25519",
            true,
            []
          )
        )

      assert {pair.public_key.usages, public.usages} == {[], []}
    end

    test "the usages of a key have the sequence of the enumeration, each one time" do
      usages = ["unwrapKey", "decrypt", "encrypt", "decrypt"]
      key = await(SubtleCrypto.import_key("raw", @key128, "AES-GCM", true, usages))
      assert key.usages == ["encrypt", "decrypt", "unwrapKey"]
    end

    test "a value that is not a list of KeyUsage values raises a TypeError" do
      assert_raise TypeError, fn ->
        SubtleCrypto.import_key("raw", @key128, "AES-GCM", true, "encrypt")
      end

      assert_raise TypeError, fn ->
        SubtleCrypto.import_key("raw", @key128, "AES-GCM", true, ["Encrypt"])
      end

      assert_raise TypeError, fn -> SubtleCrypto.generate_key("Ed25519", true, [:sign]) end
    end

    test "an operation with a key that does not have the usage is an InvalidAccessError" do
      key = import_aes("AES-CBC", ["decrypt"])

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.encrypt(%{name: "AES-CBC", iv: @iv}, key, "data")
      )

      hkdf = import_hkdf(["deriveKey"])
      params = %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}
      assert_reject("InvalidAccessError", SubtleCrypto.derive_bits(params, hkdf, 128))

      hkdf = import_hkdf(["deriveBits"])
      aes = %{name: "AES-CBC", length: 128}

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.derive_key(params, hkdf, aes, true, ["encrypt"])
      )
    end

    test "an operation with a key of an other algorithm is an InvalidAccessError" do
      key = import_aes("AES-CTR", ["encrypt"])

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.encrypt(%{name: "AES-CBC", iv: @iv}, key, "data")
      )

      hmac =
        await(
          SubtleCrypto.import_key("raw", @key128, %{name: "HMAC", hash: "SHA-1"}, true, [
            "sign",
            "verify"
          ])
        )

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.verify("Ed25519", hmac, "signature", "data")
      )
    end

    test "an operation with a key of the wrong type is an InvalidAccessError" do
      pair = await(SubtleCrypto.generate_key("Ed25519", true, ["sign", "verify"]))
      # A public key with the usage `sign`: the import allows only `verify`.
      public = %{pair.public_key | usages: ["sign"]}
      private = %{pair.private_key | usages: ["sign", "verify"]}
      assert_reject("InvalidAccessError", SubtleCrypto.sign("Ed25519", public, "data"))

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.verify("Ed25519", private, "signature", "data")
      )
    end
  end

  # ---------------------------------------------------------------------------
  # The conversions of WebIDL
  # ---------------------------------------------------------------------------

  describe "an argument of a wrong type" do
    test "raises a TypeError" do
      key = import_aes("AES-CBC", ["encrypt", "wrapKey", "unwrapKey"])
      cbc = %{name: "AES-CBC", iv: @iv}

      for fun <- [
            fn -> SubtleCrypto.encrypt(cbc, dynamic("not a key"), "data") end,
            fn -> SubtleCrypto.encrypt(cbc, key, 42) end,
            fn -> SubtleCrypto.decrypt(cbc, key, ["data"]) end,
            fn -> SubtleCrypto.sign("HMAC", dynamic(nil), "data") end,
            fn -> SubtleCrypto.verify("HMAC", key, :signature, "data") end,
            fn -> SubtleCrypto.digest("SHA-1", %{}) end,
            fn -> SubtleCrypto.generate_key("Ed25519", dynamic("true"), ["sign"]) end,
            fn -> SubtleCrypto.import_key("raw-key", @key128, "AES-CBC", true, ["encrypt"]) end,
            fn -> SubtleCrypto.import_key("raw", %{k: "a"}, "AES-CBC", true, ["encrypt"]) end,
            fn -> SubtleCrypto.import_key("jwk", @key128, "AES-CBC", true, ["encrypt"]) end,
            fn ->
              SubtleCrypto.import_key("jwk", ArrayBuffer.new(1), "AES-CBC", true, ["encrypt"])
            end,
            fn -> SubtleCrypto.import_key("jwk", %{kty: 1}, "AES-CBC", true, ["encrypt"]) end,
            fn -> SubtleCrypto.import_key("jwk", %{ext: "yes"}, "AES-CBC", true, ["encrypt"]) end,
            fn ->
              SubtleCrypto.import_key("jwk", %{key_ops: "sign"}, "AES-CBC", true, ["encrypt"])
            end,
            fn ->
              SubtleCrypto.import_key("jwk", %{key_ops: [1]}, "AES-CBC", true, ["encrypt"])
            end,
            fn -> SubtleCrypto.import_key("jwk", %{oth: "x"}, "AES-CBC", true, ["encrypt"]) end,
            fn -> SubtleCrypto.import_key("jwk", %{oth: [1]}, "AES-CBC", true, ["encrypt"]) end,
            fn ->
              SubtleCrypto.import_key("jwk", %{oth: [%{r: 1}]}, "AES-CBC", true, ["encrypt"])
            end,
            fn -> SubtleCrypto.export_key("raw", dynamic("key")) end,
            fn -> SubtleCrypto.export_key(dynamic(:raw), key) end,
            fn -> SubtleCrypto.derive_bits("HKDF", key, -1) end,
            fn -> SubtleCrypto.derive_bits("HKDF", key, dynamic(2.0)) end,
            fn -> SubtleCrypto.derive_bits("HKDF", key, 0x1_0000_0000) end,
            fn -> SubtleCrypto.derive_bits("HKDF", dynamic(nil), 8) end,
            fn -> SubtleCrypto.derive_key("HKDF", key, "AES-CBC", dynamic(1), ["encrypt"]) end,
            fn -> SubtleCrypto.wrap_key("raw", key, dynamic(:key), "AES-KW") end,
            fn -> SubtleCrypto.wrap_key("raw", dynamic(nil), key, "AES-KW") end,
            fn ->
              SubtleCrypto.unwrap_key("raw", 1, key, "AES-KW", "AES-CBC", true, ["encrypt"])
            end,
            fn ->
              SubtleCrypto.unwrap_key("raw", "data", key, "AES-KW", "AES-CBC", dynamic(nil), [
                "encrypt"
              ])
            end
          ] do
        assert_raise TypeError, fun
      end
    end
  end

  # WebIDL refuses a resizable buffer, and a view of one: the arguments of
  # the Web Cryptography API have no [AllowResizable].
  describe "a resizable buffer" do
    test "as an argument raises a TypeError" do
      buffer = ArrayBuffer.new("abc", max_byte_length: 8)
      key = import_aes("AES-KW", ["unwrapKey"])

      for fun <- [
            fn -> SubtleCrypto.digest("SHA-256", buffer) end,
            fn -> SubtleCrypto.digest("SHA-256", Uint8Array.new(buffer)) end,
            fn -> SubtleCrypto.digest("SHA-256", Uint8Array.new(buffer, 0, 2)) end,
            fn -> SubtleCrypto.import_key("raw", buffer, "HKDF", false, ["deriveBits"]) end,
            fn ->
              SubtleCrypto.unwrap_key("raw", buffer, key, "AES-KW", "AES-CBC", true, ["encrypt"])
            end
          ] do
        assert_raise TypeError, ~r/resizable/, fun
      end
    end

    test "as a member of the algorithm is a TypeError" do
      key = import_aes("AES-GCM", ["encrypt"])
      iv = ArrayBuffer.new(@iv, max_byte_length: 16)
      assert_reject(TypeError, SubtleCrypto.encrypt(%{name: "AES-GCM", iv: iv}, key, "data"))

      exponent = Uint8Array.new(ArrayBuffer.new(<<1, 0, 1>>, max_byte_length: 4))
      rsa = %{name: "RSA-PSS", modulus_length: 1024, public_exponent: exponent, hash: "SHA-256"}
      assert_reject(TypeError, SubtleCrypto.generate_key(rsa, true, ["sign"]))
    end
  end

  # ---------------------------------------------------------------------------
  # Export
  # ---------------------------------------------------------------------------

  describe "export_key/2" do
    test "a key that is not extractable is an InvalidAccessError" do
      key = await(SubtleCrypto.import_key("raw", @key128, "AES-GCM", false, ["encrypt"]))
      assert_reject("InvalidAccessError", SubtleCrypto.export_key("raw", key))
      assert_reject("InvalidAccessError", SubtleCrypto.export_key("jwk", key))
    end

    test "a key of an algorithm with no export is a NotSupportedError" do
      key = import_hkdf()
      # The algorithm check comes before the check of `extractable`.
      assert_reject("NotSupportedError", SubtleCrypto.export_key("raw", key))
    end

    test "a format that the algorithm does not have is a NotSupportedError" do
      key = import_aes("AES-GCM", ["encrypt"])

      for format <- ["spki", "pkcs8", "raw-public", "raw-private", "raw-seed"] do
        assert_reject("NotSupportedError", SubtleCrypto.export_key(format, key))
      end
    end

    test "gives an ArrayBuffer, or a map for the format jwk" do
      key = import_aes("AES-KW", ["wrapKey"])
      assert %ArrayBuffer{} = buffer = await(SubtleCrypto.export_key("raw", key))
      assert to_string(buffer) == @key128

      assert await(SubtleCrypto.export_key("jwk", key)) == %{
               kty: "oct",
               k: Base.url_encode64(@key128, padding: false),
               alg: "A128KW",
               key_ops: ["wrapKey"],
               ext: true
             }
    end
  end

  # ---------------------------------------------------------------------------
  # Wrap
  # ---------------------------------------------------------------------------

  describe "wrap_key/4 and unwrap_key/7" do
    setup do
      key =
        await(
          SubtleCrypto.import_key("raw", @key128, %{name: "HMAC", hash: "SHA-256"}, true, [
            "sign",
            "verify"
          ])
        )

      kw =
        await(
          SubtleCrypto.import_key("raw", :binary.copy(<<2>>, 32), "AES-KW", false, [
            "wrapKey",
            "unwrapKey"
          ])
        )

      gcm =
        await(
          SubtleCrypto.import_key("raw", :binary.copy(<<3>>, 32), "AES-GCM", false, [
            "wrapKey",
            "unwrapKey"
          ])
        )

      %{key: key, kw: kw, gcm: gcm}
    end

    test "AES-KW wraps the raw key, and the unwrap gives the key", %{key: key, kw: kw} do
      wrapped = await(SubtleCrypto.wrap_key("raw", key, kw, "AES-KW"))
      assert ArrayBuffer.byte_length(wrapped) == 24

      hmac = %{name: "HMAC", hash: "SHA-256"}

      unwrapped =
        await(SubtleCrypto.unwrap_key("raw", wrapped, kw, "aes-kw", hmac, false, ["sign"]))

      assert %CryptoKey{type: "secret", extractable: false, usages: ["sign"]} = unwrapped
      assert unwrapped.algorithm == key.algorithm

      assert bytes(SubtleCrypto.sign("HMAC", unwrapped, "data")) ==
               bytes(SubtleCrypto.sign("HMAC", key, "data"))
    end

    test "an algorithm with no wrap operation encrypts the JSON text of a JWK", %{
      key: key,
      gcm: gcm
    } do
      params = %{name: "AES-GCM", iv: :binary.copy(<<0>>, 12)}
      wrapped = await(SubtleCrypto.wrap_key("jwk", key, gcm, params))
      json = bytes(SubtleCrypto.decrypt(params, %{gcm | usages: ["decrypt"]}, wrapped))
      assert %{"kty" => "oct", "alg" => "HS256", "ext" => true} = JSON.decode!(json)

      hmac = %{name: "HMAC", hash: "SHA-256"}

      unwrapped =
        await(SubtleCrypto.unwrap_key("jwk", wrapped, gcm, params, hmac, true, ["verify"]))

      assert unwrapped.usages == ["verify"]
      assert bytes(SubtleCrypto.export_key("raw", unwrapped)) == @key128
    end

    test "the wrap checks the key and the wrapping key", %{key: key, kw: kw, gcm: gcm} do
      hidden = %{key | extractable: false}
      assert_reject("InvalidAccessError", SubtleCrypto.wrap_key("raw", hidden, kw, "AES-KW"))

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.wrap_key("raw", key, %{kw | usages: ["unwrapKey"]}, "AES-KW")
      )

      assert_reject("InvalidAccessError", SubtleCrypto.wrap_key("raw", key, gcm, "AES-KW"))
      assert_reject("NotSupportedError", SubtleCrypto.wrap_key("raw", key, kw, "HMAC"))

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.wrap_key("raw", import_hkdf(), kw, "AES-KW")
      )

      assert_reject("NotSupportedError", SubtleCrypto.wrap_key("spki", key, kw, "AES-KW"))
      assert_reject(TypeError, SubtleCrypto.wrap_key("raw", key, kw, %{name: "AES-GCM"}))
    end

    test "the unwrap checks the unwrapping key and the data", %{kw: kw, gcm: gcm} do
      hmac = %{name: "HMAC", hash: "SHA-256"}
      data = :binary.copy(<<0>>, 24)

      assert_reject(
        "OperationError",
        SubtleCrypto.unwrap_key("raw", data, kw, "AES-KW", hmac, true, ["sign"])
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.unwrap_key("raw", "short", kw, "AES-KW", hmac, true, ["sign"])
      )

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.unwrap_key("raw", data, %{kw | usages: ["wrapKey"]}, "AES-KW", hmac, true, [
          "sign"
        ])
      )

      assert_reject(
        "InvalidAccessError",
        SubtleCrypto.unwrap_key("raw", data, gcm, "AES-KW", hmac, true, ["sign"])
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.unwrap_key("raw", data, kw, "AES-KW", "SHA-1", true, ["sign"])
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.unwrap_key("raw", data, kw, "HMAC", hmac, true, ["sign"])
      )
    end

    test "the unwrapped key needs a usage, and the jwk data needs to be a JWK", %{
      key: key,
      kw: kw,
      gcm: gcm
    } do
      hmac = %{name: "HMAC", hash: "SHA-256"}
      wrapped = await(SubtleCrypto.wrap_key("raw", key, kw, "AES-KW"))

      assert_reject(
        "SyntaxError",
        SubtleCrypto.unwrap_key("raw", wrapped, kw, "AES-KW", hmac, true, [])
      )

      params = %{name: "AES-GCM", iv: :binary.copy(<<0>>, 12)}
      encrypt = %{gcm | usages: ["encrypt"]}

      for text <- ["not JSON", "[1, 2]", ~s|{"k": "AAAA"}|, <<0xFF, 0xFE>>] do
        data = await(SubtleCrypto.encrypt(params, encrypt, text))

        assert_reject(
          "DataError",
          SubtleCrypto.unwrap_key("jwk", data, gcm, params, hmac, true, ["sign"])
        )
      end

      data = await(SubtleCrypto.encrypt(params, encrypt, ~s|{"kty": "oct", "k": 1}|))

      assert_reject(
        TypeError,
        SubtleCrypto.unwrap_key("jwk", data, gcm, params, hmac, true, ["sign"])
      )
    end

    # The steps "parse a JWK" use `JSON.parse`: for a repeated member, the
    # last member wins. Node.js 22 gives the same results.
    test "the last copy of a repeated JSON member wins (audit L-20)", %{gcm: gcm} do
      params = %{name: "AES-GCM", iv: :binary.copy(<<0>>, 12)}
      encrypt = %{gcm | usages: ["encrypt"]}
      hmac = %{name: "HMAC", hash: "SHA-256"}
      first = Base.url_encode64(:binary.copy("A", 32), padding: false)
      last = Base.url_encode64(:binary.copy("B", 32), padding: false)
      unwrap = &SubtleCrypto.unwrap_key("jwk", &1, gcm, params, hmac, &2, &3)
      wrap = &await(SubtleCrypto.encrypt(params, encrypt, &1))

      json =
        ~s|{"kty":"oct","alg":"HS256","k":"#{first}","k":"#{last}","ext":true,"ext":false,| <>
          ~s|"key_ops":["sign","verify"],"key_ops":["verify"]}|

      # The last `ext` is false, and the last `key_ops` has only "verify".
      assert_reject("DataError", unwrap.(wrap.(json), true, ["verify"]))
      assert_reject("DataError", unwrap.(wrap.(json), false, ["sign"]))
      key = await(unwrap.(wrap.(json), false, ["verify"]))
      assert %CryptoKey{extractable: false, usages: ["verify"]} = key

      # The last `k` is the key.
      json = ~s|{"kty":"oct","k":"#{first}","ext":false,"k":"#{last}","ext":true}|
      key = await(unwrap.(wrap.(json), true, ["sign"]))
      assert bytes(SubtleCrypto.export_key("raw", key)) == :binary.copy("B", 32)

      # Each object of the text: the last `r` of an entry of `oth` is not a
      # string.
      json = ~s|{"kty":"oct","k":"#{last}","oth":[{"r":"AQ","r":5}]}|
      assert_reject(TypeError, unwrap.(wrap.(json), true, ["sign"]))

      # Text after the object is not JSON.
      assert_reject(
        "DataError",
        unwrap.(wrap.(~s|{"kty":"oct","k":"#{last}"} x|), true, ["sign"])
      )
    end

    test "the JSON text keeps only the members of JsonWebKey", %{gcm: gcm} do
      params = %{name: "AES-GCM", iv: :binary.copy(<<0>>, 12)}
      encrypt = %{gcm | usages: ["encrypt"]}
      k = Base.url_encode64(@key128, padding: false)

      json =
        ~s|{"kty": "oct", "k": "#{k}", "use": null, "extra": 1, "oth": [{"r": "AQ", "x": 2}]}|

      data = await(SubtleCrypto.encrypt(params, encrypt, json))
      # An `oct` key with the member `oth`: AES ignores the member.
      key = await(SubtleCrypto.unwrap_key("jwk", data, gcm, params, "AES-CBC", true, ["encrypt"]))
      assert bytes(SubtleCrypto.export_key("raw", key)) == @key128

      for oth <- ["5", "[1]"] do
        json = ~s|{"kty": "oct", "k": "#{k}", "oth": #{oth}}|
        data = await(SubtleCrypto.encrypt(params, encrypt, json))

        assert_reject(
          TypeError,
          SubtleCrypto.unwrap_key("jwk", data, gcm, params, "AES-CBC", true, ["encrypt"])
        )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Derivation
  # ---------------------------------------------------------------------------

  describe "derive_key/5" do
    test "gives a key of the derived type, with the length of that type" do
      key = import_hkdf(["deriveKey"])
      params = %{name: "HKDF", hash: "SHA-256", salt: "salt", info: "info"}
      hmac = %{name: "HMAC", hash: "SHA-512"}

      derived = await(SubtleCrypto.derive_key(params, key, hmac, true, ["sign"]))
      assert derived.algorithm == %{name: "HMAC", hash: %{name: "SHA-512"}, length: 1024}

      bits = await(SubtleCrypto.derive_bits(params, %{key | usages: ["deriveBits"]}, 1024))
      assert bytes(SubtleCrypto.export_key("raw", derived)) == to_string(bits)
    end

    test "a derived type with no length, or with a bad length, is an error" do
      key = import_hkdf(["deriveKey"])
      params = %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}

      assert_reject(
        "OperationError",
        SubtleCrypto.derive_key(params, key, "HKDF", false, ["deriveBits"])
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.derive_key(params, key, %{name: "AES-GCM", length: 64}, true, ["encrypt"])
      )

      assert_reject(
        TypeError,
        SubtleCrypto.derive_key(params, key, %{name: "HMAC", hash: "SHA-1", length: 0}, true, [
          "sign"
        ])
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.derive_key(params, key, %{name: "ECDSA", named_curve: "P-256"}, true, [
          "sign"
        ])
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.derive_key(params, key, "Ed25519", true, ["sign"])
      )

      assert_reject(
        "SyntaxError",
        SubtleCrypto.derive_key(params, key, %{name: "AES-GCM", length: 128}, true, [])
      )
    end

    test "an HMAC type with a length gives a key of that length" do
      key = import_hkdf(["deriveKey"])
      params = %{name: "HKDF", hash: "SHA-1", salt: "", info: ""}
      hmac = %{name: "HMAC", hash: "SHA-1", length: 160}
      derived = await(SubtleCrypto.derive_key(params, key, hmac, false, ["verify"]))
      assert derived.algorithm.length == 160
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp await(promise), do: Web.await(promise)
  defp bytes(promise), do: to_string(await(promise))

  defp import_aes(name, usages),
    do: await(SubtleCrypto.import_key("raw", @key128, name, true, usages))

  defp import_hkdf(usages \\ ["deriveBits"]),
    do: await(SubtleCrypto.import_key("raw", "input key", "HKDF", false, usages))

  defp assert_reject(name, promise) when is_binary(name) do
    assert %DOMException{name: ^name} = catch_exit(Web.await(promise))
  end

  defp assert_reject(module, promise) when is_atom(module) do
    assert %^module{} = catch_exit(Web.await(promise))
  end
end
