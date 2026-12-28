defmodule Web.SubtleCryptoGetPublicKeyTest do
  # `Web.SubtleCrypto.get_public_key/2`: `getPublicKey()` of the Modern
  # Algorithms in the Web Cryptography API.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.CryptoKey
  alias Web.DOMException
  alias Web.SubtleCrypto
  alias Web.TypeError

  # The algorithms of each kind, with the usages of a key pair and of its
  # public key.
  @signatures [
    {%{name: "ECDSA", named_curve: "P-256"}, %{name: "ECDSA", hash: "SHA-256"}},
    {%{name: "ECDSA", named_curve: "P-384"}, %{name: "ECDSA", hash: "SHA-384"}},
    {%{name: "ECDSA", named_curve: "P-521"}, %{name: "ECDSA", hash: "SHA-512"}},
    {"Ed25519", "Ed25519"},
    {"Ed448", "Ed448"}
  ]

  @agreements [
    %{name: "ECDH", named_curve: "P-256"},
    %{name: "ECDH", named_curve: "P-384"},
    %{name: "ECDH", named_curve: "P-521"},
    "X25519",
    "X448"
  ]

  # An RSA key takes a long time to generate: the tests use the same keys
  # of 1024 bits.
  setup_all do
    rsa = fn name, usages ->
      algorithm = %{
        name: name,
        modulus_length: 1024,
        public_exponent: <<1, 0, 1>>,
        hash: "SHA-256"
      }

      await(SubtleCrypto.generate_key(algorithm, false, usages))
    end

    %{
      rsa: %{
        "RSASSA-PKCS1-v1_5" => rsa.("RSASSA-PKCS1-v1_5", ["sign", "verify"]),
        "RSA-PSS" => rsa.("RSA-PSS", ["sign", "verify"]),
        "RSA-OAEP" => rsa.("RSA-OAEP", ["encrypt", "decrypt"])
      }
    }
  end

  describe "get_public_key/2" do
    test "gives the public key of each algorithm", %{rsa: rsa} do
      pairs =
        [
          {rsa["RSASSA-PKCS1-v1_5"], ["verify"]},
          {rsa["RSA-PSS"], ["verify"]},
          {rsa["RSA-OAEP"], ["encrypt", "wrapKey"]}
        ] ++
          for({algorithm, _params} <- @signatures, do: {pair(algorithm, ["sign"]), ["verify"]}) ++
          for(algorithm <- @agreements, do: {pair(algorithm, ["deriveBits"]), []})

      for {pair, usages} <- pairs do
        public_key = await(SubtleCrypto.get_public_key(pair.private_key, usages))

        assert %CryptoKey{type: "public", extractable: true, usages: ^usages} = public_key
        assert public_key.algorithm == pair.private_key.algorithm
        assert spki(public_key) == spki(pair.public_key)
        # The key has only the material of the public key.
        assert public_key == %{pair.public_key | usages: usages}
      end
    end

    test "accepts the empty list of usages, and normalizes the usages", %{rsa: rsa} do
      pair = pair("Ed25519", ["sign"])
      assert await(SubtleCrypto.get_public_key(pair.private_key, [])).usages == []

      oaep = rsa["RSA-OAEP"].private_key
      usages = ["wrapKey", "encrypt", "wrapKey"]
      assert await(SubtleCrypto.get_public_key(oaep, usages)).usages == ["encrypt", "wrapKey"]
    end

    test "the public key is extractable when the private key is not" do
      pair = pair(%{name: "ECDSA", named_curve: "P-256"}, ["sign"])
      refute pair.private_key.extractable

      public_key = await(SubtleCrypto.get_public_key(pair.private_key, ["verify"]))
      assert public_key.extractable
      assert jwk(public_key) == jwk(pair.public_key)
    end

    test "rejects a key of an algorithm with no public key with NotSupportedError" do
      for {algorithm, usages} <- [
            {%{name: "AES-GCM", length: 128}, ["encrypt"]},
            {%{name: "HMAC", hash: "SHA-256"}, ["sign"]},
            {"ChaCha20-Poly1305", ["encrypt"]}
          ] do
        key = await(SubtleCrypto.generate_key(algorithm, true, usages))
        assert_reject("NotSupportedError", SubtleCrypto.get_public_key(key, []))
      end

      hkdf = await(SubtleCrypto.import_key("raw", "secret", "HKDF", false, ["deriveBits"]))
      assert_reject("NotSupportedError", SubtleCrypto.get_public_key(hkdf, []))
    end

    test "rejects a key that is not a private key with InvalidAccessError", %{rsa: rsa} do
      for pair <- [pair("Ed25519", ["sign"]), pair("X25519", ["deriveBits"]), rsa["RSA-PSS"]] do
        assert_reject("InvalidAccessError", SubtleCrypto.get_public_key(pair.public_key, []))
      end
    end

    test "rejects a usage that a public key cannot have with SyntaxError", %{rsa: rsa} do
      cases = [
        {pair(%{name: "ECDSA", named_curve: "P-256"}, ["sign"]), ["sign"]},
        {pair("Ed448", ["sign"]), ["verify", "sign"]},
        {pair(%{name: "ECDH", named_curve: "P-384"}, ["deriveBits"]), ["deriveBits"]},
        {pair("X448", ["deriveKey"]), ["deriveKey"]},
        {rsa["RSA-OAEP"], ["decrypt"]},
        {rsa["RSASSA-PKCS1-v1_5"], ["encrypt"]}
      ]

      for {pair, usages} <- cases do
        assert_reject("SyntaxError", SubtleCrypto.get_public_key(pair.private_key, usages))
      end
    end

    test "the check of the type comes before the check of the usages" do
      pair = pair("Ed25519", ["sign"])
      assert_reject("InvalidAccessError", SubtleCrypto.get_public_key(pair.public_key, ["sign"]))
    end

    test "raises TypeError at once for an argument of a wrong type" do
      pair = pair("Ed25519", ["sign"])

      for {key, usages} <- [
            {"key", ["verify"]},
            {%{type: "private"}, ["verify"]},
            {pair.private_key, "verify"},
            {pair.private_key, ["verify", "read"]},
            {pair.private_key, [:verify]}
          ] do
        assert_raise TypeError, fn -> SubtleCrypto.get_public_key(key, usages) end
      end
    end

    test "the key material is not in inspect or in a message of an error" do
      pair = await(SubtleCrypto.generate_key("Ed25519", true, ["sign", "verify"]))
      public_key = await(SubtleCrypto.get_public_key(pair.private_key, ["verify"]))
      raw = to_string(await(SubtleCrypto.export_key("raw", public_key)))
      %{d: d} = await(SubtleCrypto.export_key("jwk", pair.private_key))
      private = Base.url_decode64!(d, padding: false)

      text = inspect(public_key, limit: :infinity, printable_limit: :infinity)
      refute text =~ inspect(raw, limit: :infinity)

      error = catch_exit(Web.await(SubtleCrypto.get_public_key(pair.private_key, ["sign"])))
      message = Exception.message(error)

      for bytes <- [raw, private], encoded <- encodings(bytes) do
        refute message =~ encoded
      end
    end
  end

  describe "the properties of get_public_key/2" do
    property "the public key has the export of the public key of the pair and signs" do
      check all(
              {algorithm, params} <- member_of(@signatures),
              data <- binary(max_length: 64),
              max_runs: 20
            ) do
        pair = pair(algorithm, ["sign"])
        public_key = await(SubtleCrypto.get_public_key(pair.private_key, ["verify"]))

        assert spki(public_key) == spki(pair.public_key)
        signature = await(SubtleCrypto.sign(params, pair.private_key, data))
        assert await(SubtleCrypto.verify(params, public_key, signature, data))
      end
    end

    property "the public key has the export of the public key of the pair and derives" do
      check all(algorithm <- member_of(@agreements), max_runs: 20) do
        pair = pair(algorithm, ["deriveBits"])
        peer = pair(algorithm, ["deriveBits"])
        public_key = await(SubtleCrypto.get_public_key(pair.private_key, []))
        name = public_key.algorithm.name

        assert spki(public_key) == spki(pair.public_key)

        derived = bits(%{name: name, public: public_key}, peer.private_key)
        assert derived == bits(%{name: name, public: pair.public_key}, peer.private_key)
      end
    end

    property "the public key of RSA encrypts and verifies", %{rsa: rsa} do
      check all(data <- binary(max_length: 64), max_runs: 10) do
        oaep = rsa["RSA-OAEP"]
        public_key = await(SubtleCrypto.get_public_key(oaep.private_key, ["encrypt"]))
        assert spki(public_key) == spki(oaep.public_key)

        ciphertext = await(SubtleCrypto.encrypt("RSA-OAEP", public_key, data))

        assert to_string(await(SubtleCrypto.decrypt("RSA-OAEP", oaep.private_key, ciphertext))) ==
                 data

        pss = rsa["RSA-PSS"]
        public_key = await(SubtleCrypto.get_public_key(pss.private_key, ["verify"]))
        params = %{name: "RSA-PSS", salt_length: 32}
        signature = await(SubtleCrypto.sign(params, pss.private_key, data))
        assert await(SubtleCrypto.verify(params, public_key, signature, data))
      end
    end
  end

  defp pair(algorithm, private_usages) do
    public_usages =
      case private_usages do
        ["sign"] -> ["verify"]
        _derive -> []
      end

    await(SubtleCrypto.generate_key(algorithm, false, private_usages ++ public_usages))
  end

  defp spki(key), do: to_string(await(SubtleCrypto.export_key("spki", key)))
  defp jwk(key), do: await(SubtleCrypto.export_key("jwk", key))
  defp bits(algorithm, key), do: to_string(await(SubtleCrypto.derive_bits(algorithm, key, nil)))

  defp encodings(bytes) do
    [
      inspect(bytes, limit: :infinity),
      Base.encode16(bytes),
      Base.encode16(bytes, case: :lower),
      Base.encode64(bytes),
      Base.url_encode64(bytes, padding: false)
    ]
  end

  defp await(promise), do: Web.await(promise)

  defp assert_reject(name, promise) do
    assert %DOMException{name: ^name} = catch_exit(Web.await(promise))
  end
end
