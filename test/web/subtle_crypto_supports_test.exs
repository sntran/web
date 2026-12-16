defmodule Web.SubtleCryptoSupportsTest do
  # `Web.SubtleCrypto.supports/3`: the static method `supports()` of the
  # Modern Algorithms in the Web Cryptography API.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Web.ArrayBuffer
  alias Web.SubtleCrypto
  alias Web.TypeError

  @gcm %{name: "AES-GCM", iv: :binary.copy(<<0>>, 12)}
  @hkdf %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}
  @pbkdf2 %{name: "PBKDF2", hash: "SHA-256", salt: "salt", iterations: 1}

  setup_all do
    pair = fn algorithm -> await(SubtleCrypto.generate_key(algorithm, false, ["deriveBits"])) end

    %{
      x25519: pair.("X25519"),
      x448: pair.("X448"),
      p256: pair.(%{name: "ECDH", named_curve: "P-256"}),
      p521: pair.(%{name: "ECDH", named_curve: "P-521"})
    }
  end

  describe "supports/3 for each operation" do
    test "encrypt and decrypt" do
      for operation <- ["encrypt", "decrypt"] do
        assert SubtleCrypto.supports(operation, @gcm)
        assert SubtleCrypto.supports(operation, %{name: "AES-CBC", iv: iv(16)})
        assert SubtleCrypto.supports(operation, %{name: "AES-CTR", counter: iv(16), length: 64})
        assert SubtleCrypto.supports(operation, "RSA-OAEP")
        assert SubtleCrypto.supports(operation, %{name: "ChaCha20-Poly1305", iv: iv(12)})

        refute SubtleCrypto.supports(operation, "AES-GCM")
        refute SubtleCrypto.supports(operation, "AES-KW")
        refute SubtleCrypto.supports(operation, "Ed25519")
      end
    end

    test "sign and verify" do
      for operation <- ["sign", "verify"] do
        assert SubtleCrypto.supports(operation, "HMAC")
        assert SubtleCrypto.supports(operation, "Ed25519")
        assert SubtleCrypto.supports(operation, "Ed448")
        assert SubtleCrypto.supports(operation, %{name: "Ed448", context: ""})
        assert SubtleCrypto.supports(operation, "RSASSA-PKCS1-v1_5")
        assert SubtleCrypto.supports(operation, %{name: "RSA-PSS", salt_length: 32})
        assert SubtleCrypto.supports(operation, %{name: "ECDSA", hash: "SHA-384"})

        # The limits of the library: SHA-3 for ECDSA, and a context of Ed448.
        refute SubtleCrypto.supports(operation, %{name: "ECDSA", hash: "SHA3-256"})
        refute SubtleCrypto.supports(operation, %{name: "Ed448", context: "context"})
        refute SubtleCrypto.supports(operation, "ECDSA")
        refute SubtleCrypto.supports(operation, "X25519")
      end
    end

    test "digest" do
      for name <- ["SHA-1", "SHA-256", "SHA-384", "SHA-512", "SHA3-256", "SHA3-384", "SHA3-512"] do
        assert SubtleCrypto.supports("digest", name)
      end

      refute SubtleCrypto.supports("digest", "SHA-224")
      refute SubtleCrypto.supports("digest", "MD5")
    end

    test "generateKey" do
      assert SubtleCrypto.supports("generateKey", %{name: "AES-GCM", length: 256})
      assert SubtleCrypto.supports("generateKey", %{name: "AES-KW", length: 192})
      assert SubtleCrypto.supports("generateKey", %{name: "HMAC", hash: "SHA-512"})
      assert SubtleCrypto.supports("generateKey", %{name: "HMAC", hash: "SHA-1", length: 7})
      assert SubtleCrypto.supports("generateKey", %{name: "ECDSA", named_curve: "P-521"})
      assert SubtleCrypto.supports("generateKey", "Ed25519")
      assert SubtleCrypto.supports("generateKey", "X448")
      assert SubtleCrypto.supports("generateKey", "ChaCha20-Poly1305")
      assert SubtleCrypto.supports("generateKey", rsa(2048, 65_537))

      refute SubtleCrypto.supports("generateKey", %{name: "AES-GCM", length: 100})
      refute SubtleCrypto.supports("generateKey", %{name: "HMAC", hash: "SHA-256", length: 0})
      refute SubtleCrypto.supports("generateKey", %{name: "HMAC", hash: "SHA3-256"})
      refute SubtleCrypto.supports("generateKey", %{name: "ECDH", named_curve: "P-192"})
      refute SubtleCrypto.supports("generateKey", "HKDF")
      refute SubtleCrypto.supports("generateKey", "SHA-256")
    end

    test "generateKey of RSA validates the parameters, with the limits of the library" do
      assert SubtleCrypto.supports("generateKey", rsa(1024, 3))
      assert SubtleCrypto.supports("generateKey", rsa(1024, (1 <<< 64) - 1))

      # The Standard: an exponent less than 3, even, or from 2^n - 1.
      refute SubtleCrypto.supports("generateKey", rsa(1024, 1))
      refute SubtleCrypto.supports("generateKey", rsa(1024, 65_536))
      refute SubtleCrypto.supports("generateKey", rsa(1024, (1 <<< 1024) - 1))
      refute SubtleCrypto.supports("generateKey", rsa(1024, (1 <<< 1024) + 1))

      # The library: a modulus from 512 to 16384 bits, in whole bytes, a
      # public exponent of at most 64 bits, and a hash of SHA-1 or SHA-2.
      refute SubtleCrypto.supports("generateKey", rsa(1024, (1 <<< 64) + 1))
      refute SubtleCrypto.supports("generateKey", rsa(1024, (1 <<< 1024) - 3))
      refute SubtleCrypto.supports("generateKey", rsa(256, 65_537))
      refute SubtleCrypto.supports("generateKey", rsa(1028, 65_537))
      refute SubtleCrypto.supports("generateKey", rsa(16_392, 65_537))
      refute SubtleCrypto.supports("generateKey", %{rsa(1024, 3) | hash: "SHA3-256"})
    end

    test "the generation of RSA refuses an exponent of 2^n - 1, as supports/3" do
      algorithm = rsa(512, (1 <<< 512) - 1)
      refute SubtleCrypto.supports("generateKey", algorithm)

      assert_reject(
        "OperationError",
        SubtleCrypto.generate_key(algorithm, false, ["sign", "verify"])
      )
    end

    test "importKey and exportKey" do
      assert SubtleCrypto.supports("importKey", %{name: "HMAC", hash: "SHA-256"})
      assert SubtleCrypto.supports("importKey", %{name: "ECDH", named_curve: "P-256"})
      assert SubtleCrypto.supports("importKey", %{name: "RSA-OAEP", hash: "SHA-1"})
      assert SubtleCrypto.supports("importKey", "HKDF")
      assert SubtleCrypto.supports("importKey", "X25519")
      assert SubtleCrypto.supports("exportKey", "AES-GCM")
      assert SubtleCrypto.supports("exportKey", "Ed448")
      assert SubtleCrypto.supports("exportKey", "ECDH")

      refute SubtleCrypto.supports("importKey", %{name: "HMAC", hash: "SHA-256", length: 0})
      refute SubtleCrypto.supports("importKey", %{name: "RSA-PSS", hash: "SHA3-512"})
      refute SubtleCrypto.supports("importKey", %{name: "ECDSA", named_curve: "P-192"})
      refute SubtleCrypto.supports("exportKey", "HKDF")
      refute SubtleCrypto.supports("exportKey", "PBKDF2")
    end

    test "deriveBits of HKDF and PBKDF2 uses the length" do
      assert SubtleCrypto.supports("deriveBits", @hkdf, 256)
      assert SubtleCrypto.supports("deriveBits", @hkdf, 255 * 256)
      assert SubtleCrypto.supports("deriveBits", @pbkdf2, 512)
      assert SubtleCrypto.supports("deriveBits", @pbkdf2, 0)

      refute SubtleCrypto.supports("deriveBits", @hkdf)
      refute SubtleCrypto.supports("deriveBits", @hkdf, 255)
      refute SubtleCrypto.supports("deriveBits", @hkdf, 255 * 256 + 8)
      refute SubtleCrypto.supports("deriveBits", %{@pbkdf2 | iterations: 0}, 256)
      refute SubtleCrypto.supports("deriveBits", @pbkdf2, 12)
      refute SubtleCrypto.supports("deriveBits", "HKDF", 256)
    end

    test "deriveBits of ECDH, X25519, and X448 uses the public key and the length", keys do
      x25519 = %{name: "X25519", public: keys.x25519.public_key}
      x448 = %{name: "X448", public: keys.x448.public_key}
      p521 = %{name: "ECDH", public: keys.p521.public_key}

      assert SubtleCrypto.supports("deriveBits", x25519)
      assert SubtleCrypto.supports("deriveBits", x25519, 256)
      assert SubtleCrypto.supports("deriveBits", x448, 448)
      assert SubtleCrypto.supports("deriveBits", p521, 528)
      assert SubtleCrypto.supports("deriveBits", %{name: "ECDH", public: keys.p256.public_key})

      refute SubtleCrypto.supports("deriveBits", x25519, 264)
      refute SubtleCrypto.supports("deriveBits", x448, 456)
      refute SubtleCrypto.supports("deriveBits", p521, 536)

      # A public key that is a private key, or of another algorithm.
      refute SubtleCrypto.supports("deriveBits", %{x25519 | public: keys.x25519.private_key})
      refute SubtleCrypto.supports("deriveBits", %{x25519 | public: keys.x448.public_key})
      refute SubtleCrypto.supports("deriveBits", %{p521 | public: keys.x25519.public_key})
      refute SubtleCrypto.supports("deriveBits", %{name: "X25519", public: "key"})
      refute SubtleCrypto.supports("deriveBits", "X25519")
    end

    test "deriveKey uses the length of the derived key", keys do
      x25519 = %{name: "X25519", public: keys.x25519.public_key}

      assert SubtleCrypto.supports("deriveKey", @hkdf, %{name: "AES-GCM", length: 256})
      assert SubtleCrypto.supports("deriveKey", @hkdf, %{name: "HMAC", hash: "SHA-512"})
      assert SubtleCrypto.supports("deriveKey", @pbkdf2, %{name: "AES-KW", length: 128})
      assert SubtleCrypto.supports("deriveKey", x25519, %{name: "AES-CBC", length: 256})
      assert SubtleCrypto.supports("deriveKey", x25519, "ChaCha20-Poly1305")

      # HMAC with SHA-512 has a length of 1024 bits: more than X25519 gives.
      refute SubtleCrypto.supports("deriveKey", x25519, %{name: "HMAC", hash: "SHA-512"})
      refute SubtleCrypto.supports("deriveKey", @hkdf, %{name: "AES-GCM", length: 100})
      refute SubtleCrypto.supports("deriveKey", @hkdf, %{name: "HMAC", hash: "SHA-1", length: 0})
      # HKDF has the length null: "deriveBits" of HKDF refuses it.
      refute SubtleCrypto.supports("deriveKey", @hkdf, "HKDF")
      refute SubtleCrypto.supports("deriveKey", @hkdf, "Ed25519")
      refute SubtleCrypto.supports("deriveKey", "HKDF", %{name: "AES-GCM", length: 256})
    end

    test "wrapKey and unwrapKey use encrypt and decrypt for an algorithm with no wrap" do
      for operation <- ["wrapKey", "unwrapKey"] do
        assert SubtleCrypto.supports(operation, "AES-KW")
        assert SubtleCrypto.supports(operation, @gcm)
        assert SubtleCrypto.supports(operation, "RSA-OAEP")
        assert SubtleCrypto.supports(operation, %{name: "ChaCha20-Poly1305", iv: iv(12)})

        refute SubtleCrypto.supports(operation, "AES-GCM")
        refute SubtleCrypto.supports(operation, %{name: "AES-CBC", iv: iv(8)})
        refute SubtleCrypto.supports(operation, "HMAC")
      end
    end

    test "wrapKey exports, and unwrapKey imports, the additional algorithm" do
      assert SubtleCrypto.supports("wrapKey", "AES-KW", "Ed25519")
      assert SubtleCrypto.supports("unwrapKey", "AES-KW", %{name: "HMAC", hash: "SHA-256"})

      refute SubtleCrypto.supports("wrapKey", "AES-KW", "HKDF")
      refute SubtleCrypto.supports("unwrapKey", "AES-KW", %{name: "HMAC", hash: "SHA3-256"})
      refute SubtleCrypto.supports("unwrapKey", "AES-KW", "Unknown")
      refute SubtleCrypto.supports("unwrapKey", "Ed25519", "AES-GCM")
    end

    test "getPublicKey" do
      for name <-
            ["RSASSA-PKCS1-v1_5", "RSA-PSS", "RSA-OAEP", "ECDSA", "ECDH"] ++
              ["Ed25519", "Ed448", "X25519", "X448"] do
        assert SubtleCrypto.supports("getPublicKey", name)
        assert SubtleCrypto.supports("getPublicKey", %{name: String.downcase(name)})
      end

      for name <- ["AES-GCM", "AES-KW", "HMAC", "HKDF", "ChaCha20-Poly1305", "SHA-256", "Unknown"] do
        refute SubtleCrypto.supports("getPublicKey", name)
      end
    end

    test "a member or an argument that the operation does not use has no effect" do
      # "sign" of HMAC normalizes with the dictionary Algorithm: it has no
      # member hash.
      assert SubtleCrypto.supports("sign", %{name: "HMAC", hash: "MD5"})
      assert SubtleCrypto.supports("encrypt", @gcm, 128)
      assert SubtleCrypto.supports("encrypt", @gcm, "Unknown")
      assert SubtleCrypto.supports("digest", "SHA-256", %{name: "AES-GCM", length: 1})
    end
  end

  describe "supports/3 gives false" do
    test "for encapsulation and decapsulation with an algorithm that is not a KEM of the library" do
      operations = ["encapsulateKey", "encapsulateBits", "decapsulateKey", "decapsulateBits"]

      for operation <- operations,
          name <- ["MLKEM768-X25519", "AES-GCM", "X25519"],
          third <- [nil, %{name: "HMAC", hash: "SHA-256", length: 256}] do
        refute SubtleCrypto.supports(operation, name, third)
      end
    end

    test "for each algorithm that the library does not have" do
      cases = [
        {"generateKey", "MLKEM768-X25519"},
        {"encrypt", %{name: "AES-OCB", iv: iv(12)}},
        {"generateKey", %{name: "AES-OCB", length: 128}},
        {"sign", %{name: "KMAC128", output_length: 256}},
        {"generateKey", "KMAC256"},
        {"deriveBits", "Argon2id", 256},
        {"importKey", "Argon2i"},
        {"digest", %{name: "cSHAKE128", output_length: 256}},
        {"digest", %{name: "TurboSHAKE256", output_length: 256}},
        {"digest", %{name: "KT128", output_length: 256}},
        {"sign", "SLH-DSA-SHA2-128s"}
      ]

      for {operation, algorithm} <- cases do
        refute SubtleCrypto.supports(operation, algorithm)
      end

      refute SubtleCrypto.supports("deriveBits", "Argon2id", 256)
    end

    test "for an unknown operation, with no error" do
      for operation <- ["", "frobnicate", "ENCRYPT", "get key length", "encapsulate"] do
        refute SubtleCrypto.supports(operation, @gcm)
        refute SubtleCrypto.supports(operation, @gcm, "AES-GCM")
      end

      # The operations of the Standard that are not methods.
      refute SubtleCrypto.supports("get key length", %{name: "AES-GCM", length: 128})
      refute SubtleCrypto.supports("get public key", "Ed25519")
    end

    test "for an unknown algorithm or a member with a wrong value, with no error" do
      cases = [
        {"encrypt", "Unknown"},
        {"encrypt", %{}},
        {"encrypt", %{name: 42}},
        {"encrypt", %{name: "AES-GCM", iv: 42}},
        {"encrypt", %{name: "AES-GCM", iv: iv(12), tag_length: 100}},
        {"encrypt", %{name: "AES-CTR", counter: iv(16), length: 0}},
        {"encrypt", %{name: "AES-CTR", counter: iv(16), length: 129}},
        {"encrypt", %{name: "AES-CTR", counter: iv(8), length: 64}},
        {"encrypt", %{name: "ChaCha20-Poly1305", iv: iv(12), tag_length: 100}},
        {"encrypt", %{name: "ChaCha20-Poly1305", iv: iv(10)}},
        {"generateKey", %{name: "HMAC", hash: "MD5"}},
        {"sign", %{name: "RSA-PSS", salt_length: -1}},
        {"generateKey", %{name: "AES-GCM", length: "256"}},
        {"generateKey", %{name: "ECDSA", named_curve: 256}},
        {"generateKey", %{name: "RSA-PSS", modulus_length: 2048, hash: "SHA-256"}}
      ]

      for {operation, algorithm} <- cases do
        refute SubtleCrypto.supports(operation, algorithm)
      end
    end

    test "for an IV of AES-GCM out of the limits of :crypto" do
      assert SubtleCrypto.supports("encrypt", %{name: "AES-GCM", iv: iv(1)})
      assert SubtleCrypto.supports("decrypt", %{name: "AES-GCM", iv: iv(128), tag_length: 96})

      refute SubtleCrypto.supports("encrypt", %{name: "AES-GCM", iv: ""})
      refute SubtleCrypto.supports("decrypt", %{name: "AES-GCM", iv: iv(129)})
    end
  end

  describe "supports/3 raises TypeError" do
    test "for an operation that is not a string" do
      for operation <- [nil, :encrypt, 42, ["encrypt"]] do
        assert_raise TypeError, fn -> SubtleCrypto.supports(operation, @gcm) end
      end
    end

    test "for an algorithm that is not a string or a map" do
      for algorithm <- [nil, 42, :aes_gcm, ["AES-GCM"], ArrayBuffer.new(1)] do
        assert_raise TypeError, fn -> SubtleCrypto.supports("encrypt", algorithm) end
        assert_raise TypeError, fn -> SubtleCrypto.supports("encrypt", algorithm, 128) end
      end
    end

    test "for a third argument that is not nil, a length, or an algorithm" do
      for third <- [-1, 1 <<< 32, 1.5, true, :aes, ["AES-GCM"], ArrayBuffer.new(1)],
          operation <- ["deriveBits", "frobnicate"] do
        assert_raise TypeError, fn -> SubtleCrypto.supports(operation, @hkdf, third) end
      end

      assert SubtleCrypto.supports("deriveBits", %{@hkdf | hash: "SHA-512"}, (1 <<< 15) - 8)
      refute SubtleCrypto.supports("deriveBits", @hkdf, (1 <<< 32) - 8)
    end
  end

  describe "the properties of supports/3" do
    property "is true when the operation has no error of a parameter" do
      check all(
              name <- member_of(["AES-GCM", "AES-CBC", "AES-CTR", "AES-KW", "HMAC"]),
              length <- one_of([member_of([0, 128, 192, 256]), integer(0..600)]),
              max_runs: 50
            ) do
        algorithm = %{name: name, length: length, hash: "SHA-256"}
        usages = if name == "HMAC", do: ["sign"], else: ["wrapKey"]
        promise = SubtleCrypto.generate_key(algorithm, false, usages)

        assert SubtleCrypto.supports("generateKey", algorithm) ==
                 match?(%Web.Promise{state: {:fulfilled, _key}}, promise)
      end
    end

    # The limit of HKDF is 255 times the size of the hash: 40800 bits for
    # SHA-1, and 65280 bits for SHA-256.
    property "is true when deriveBits of HKDF gives the bits" do
      key = await(SubtleCrypto.import_key("raw", "secret", "HKDF", false, ["deriveBits"]))

      check all(
              hash <- member_of(["SHA-1", "SHA-256"]),
              length <-
                one_of([integer(0..300), integer(40_760..40_840), integer(65_240..65_320)]),
              max_runs: 50
            ) do
        algorithm = %{@hkdf | hash: hash}
        promise = SubtleCrypto.derive_bits(algorithm, key, length)

        assert SubtleCrypto.supports("deriveBits", algorithm, length) ==
                 match?(%Web.Promise{state: {:fulfilled, _bits}}, promise)
      end
    end
  end

  defp rsa(bits, exponent) do
    %{
      name: "RSASSA-PKCS1-v1_5",
      modulus_length: bits,
      public_exponent: :binary.encode_unsigned(exponent),
      hash: "SHA-256"
    }
  end

  defp iv(size), do: :binary.copy(<<1>>, size)

  defp await(promise), do: Web.await(promise)

  defp assert_reject(name, promise) do
    assert %Web.DOMException{name: ^name} = catch_exit(Web.await(promise))
  end
end
