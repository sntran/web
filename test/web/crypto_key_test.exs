defmodule Web.CryptoKeyTest do
  use ExUnit.Case, async: true

  alias Web.ArrayBuffer
  alias Web.CryptoKey
  alias Web.MessageChannel
  alias Web.MessagePort
  alias Web.SubtleCrypto

  doctest Web.CryptoKey

  @aes_key "0123456789abcdef0123456789abcdef"

  describe "Inspect" do
    test "shows the attributes and not the key material of a secret key" do
      key = await(SubtleCrypto.import_key("raw", @aes_key, "AES-GCM", true, ["encrypt"]))
      text = inspect(key)

      assert text ==
               ~s|#Web.CryptoKey<type: "secret", extractable: true, | <>
                 ~s|algorithm: #{inspect(key.algorithm)}, usages: ["encrypt"]>|

      refute text =~ "material"
      refute text =~ "0123456789abcdef"
      refute inspect(key, limit: :infinity, structs: true) =~ "0123456789abcdef"
    end

    test "shows no part of the material of a private key" do
      pair =
        await(SubtleCrypto.generate_key(%{name: "ECDSA", named_curve: "P-256"}, true, ["sign"]))

      %{d: d} = await(SubtleCrypto.export_key("jwk", pair.private_key))
      text = inspect(pair, limit: :infinity, printable_limit: :infinity)

      refute text =~ "material"
      refute text =~ d
      refute text =~ inspect(Base.url_decode64!(d, padding: false), limit: :infinity)
      assert text =~ ~s|type: "private"|
    end

    test "an error of an import does not show the key data" do
      data = "secret key: 15B"
      error = rejection(SubtleCrypto.import_key("raw", data, "AES-GCM", true, ["encrypt"]))

      assert error.name == "DataError"
      refute Exception.message(error) =~ data
    end
  end

  describe "structured data" do
    test "a key is serializable: the clone does the operations of the key" do
      pair = await(SubtleCrypto.generate_key("Ed25519", false, ["sign", "verify"]))
      clone = Web.structured_clone(pair)

      assert %CryptoKey{type: "private", extractable: false, usages: ["sign"]} = clone.private_key
      assert clone == pair

      signature = await(SubtleCrypto.sign("Ed25519", clone.private_key, "data"))
      assert await(SubtleCrypto.verify("Ed25519", pair.public_key, signature, "data"))
    end

    test "the public exponent of an RSA key is a new Uint8Array in the clone" do
      algorithm = %{
        name: "RSA-PSS",
        modulus_length: 1024,
        public_exponent: <<1, 0, 1>>,
        hash: "SHA-256"
      }

      pair = await(SubtleCrypto.generate_key(algorithm, true, ["sign", "verify"]))
      clone = Web.structured_clone(pair.public_key)
      exponent = clone.algorithm.public_exponent

      assert to_string(exponent) == <<1, 0, 1>>
      assert exponent.id != pair.public_key.algorithm.public_exponent.id

      assert to_string(await(SubtleCrypto.export_key("spki", clone))) ==
               to_string(await(SubtleCrypto.export_key("spki", pair.public_key)))
    end

    test "a key goes through a MessagePort" do
      %{port1: port1, port2: port2} = MessageChannel.new()

      on_exit(fn ->
        MessagePort.close(port1)
        MessagePort.close(port2)
      end)

      test = self()
      MessagePort.onmessage(port2, fn event -> send(test, {:data, event.data}) end)

      key =
        await(SubtleCrypto.import_key("raw", @aes_key, "AES-CBC", false, ["encrypt", "decrypt"]))

      :ok = MessagePort.post_message(port1, %{key: key})

      assert_receive {:data, %{key: %CryptoKey{} = received}}
      assert received == key

      iv = :binary.copy(<<7>>, 16)
      ciphertext = await(SubtleCrypto.encrypt(%{name: "AES-CBC", iv: iv}, key, "hello"))
      plaintext = await(SubtleCrypto.decrypt(%{name: "AES-CBC", iv: iv}, received, ciphertext))
      assert ArrayBuffer.byte_length(ciphertext) == 16
      assert to_string(plaintext) == "hello"
    end
  end

  defp await(promise), do: Web.await(promise)

  defp rejection(promise), do: catch_exit(Web.await(promise))
end
