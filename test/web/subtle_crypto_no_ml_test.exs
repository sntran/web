defmodule Web.SubtleCryptoNoMLTest do
  # On a node where `:crypto` has no ML-KEM or no ML-DSA (OpenSSL before
  # 3.5), the registry does not have these algorithms: each method gives a
  # `NotSupportedError`, and `supports/3` gives `false`. The tags
  # `:no_ml_kem` and `:no_ml_dsa` select these tests: see
  # `test/test_helper.exs`.
  use ExUnit.Case, async: true

  alias Web.DOMException
  alias Web.SubtleCrypto

  setup_all do
    key = await(SubtleCrypto.generate_key(%{name: "AES-GCM", length: 256}, true, ["encrypt"]))
    %{key: key}
  end

  describe "with no ML-KEM" do
    @describetag :no_ml_kem

    @kem_names ["ML-KEM-512", "ML-KEM-768", "ML-KEM-1024"]

    test "each method gives a NotSupportedError", %{key: key} do
      for name <- @kem_names, algorithm <- [name, %{name: name}] do
        promises = [
          SubtleCrypto.generate_key(algorithm, true, ["decapsulateBits"]),
          SubtleCrypto.import_key("raw-public", <<0::6400>>, algorithm, true, []),
          SubtleCrypto.encapsulate_bits(algorithm, key),
          SubtleCrypto.encapsulate_key(algorithm, key, "HKDF", false, ["deriveBits"]),
          SubtleCrypto.decapsulate_bits(algorithm, key, ""),
          SubtleCrypto.decapsulate_key(algorithm, key, "", "HKDF", false, ["deriveBits"])
        ]

        for promise <- promises do
          assert %DOMException{name: "NotSupportedError"} = catch_exit(await(promise))
        end
      end
    end

    test "supports/3 gives false" do
      operations = [
        "generateKey",
        "importKey",
        "exportKey",
        "getPublicKey",
        "encapsulateKey",
        "encapsulateBits",
        "decapsulateKey",
        "decapsulateBits"
      ]

      for name <- @kem_names, operation <- operations do
        refute SubtleCrypto.supports(operation, name), "#{operation} #{name}"
      end

      refute SubtleCrypto.supports("encapsulateKey", "ML-KEM-768", "HKDF")
    end
  end

  describe "with no ML-DSA" do
    @describetag :no_ml_dsa

    @dsa_names ["ML-DSA-44", "ML-DSA-65", "ML-DSA-87"]

    test "each method gives a NotSupportedError", %{key: key} do
      for name <- @dsa_names, algorithm <- [name, %{name: name}] do
        promises = [
          SubtleCrypto.generate_key(algorithm, true, ["sign"]),
          SubtleCrypto.import_key("raw-seed", <<0::256>>, algorithm, true, ["sign"]),
          SubtleCrypto.sign(algorithm, key, "data"),
          SubtleCrypto.verify(algorithm, key, "", "data")
        ]

        for promise <- promises do
          assert %DOMException{name: "NotSupportedError"} = catch_exit(await(promise))
        end
      end
    end

    test "supports/3 gives false" do
      operations = ["generateKey", "importKey", "exportKey", "getPublicKey", "sign", "verify"]

      for name <- @dsa_names, operation <- operations do
        refute SubtleCrypto.supports(operation, name), "#{operation} #{name}"
      end
    end
  end

  defp await(promise), do: Web.await(promise)
end
