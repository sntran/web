# The Web Cryptography API: `Web.Crypto` (`crypto`) and `Web.SubtleCrypto`
# (`crypto.subtle`). Each operation runs in the calling process, and
# returns a promise that is already settled.
#
# The script needs no network.
#
# Usage: mix run examples/web_crypto.exs

use Web

# A result of bytes is an `ArrayBuffer`. This function shows it as hex.
hex = fn buffer -> buffer |> Uint8Array.new() |> Uint8Array.to_hex() end

# A new random IV of 12 bytes for AES-GCM.
new_iv = fn -> Crypto.get_random_values(Uint8Array.new(12)) end

# 1. Random values, and a digest.
IO.puts("random UUID: #{Crypto.random_uuid()}")
# The first bits of version 7 are the time: the UUIDs sort by their time.
IO.puts("UUID of version 7: #{Crypto.random_uuid(version: 7)}")
IO.puts("SHA-256 of \"hello\": #{hex.(await(SubtleCrypto.digest("SHA-256", "hello")))}")

# 2. Encrypt and decrypt with AES-GCM. Use a new random IV for each
#    message with the same key.
aes = %{name: "AES-GCM", length: 256}
key = await(SubtleCrypto.generate_key(aes, false, ["encrypt", "decrypt"]))
iv = new_iv.()
ciphertext = await(SubtleCrypto.encrypt(%{name: "AES-GCM", iv: iv}, key, "meet at noon"))
plaintext = await(SubtleCrypto.decrypt(%{name: "AES-GCM", iv: iv}, key, ciphertext))
IO.puts("AES-GCM: #{hex.(ciphertext)} -> #{to_string(plaintext)}")

# The key material does not go to `inspect` or to a log.
IO.puts("key: #{inspect(key)}")

# A ciphertext with a changed byte does not decrypt: the promise rejects
# with an `OperationError`.
<<first, rest::binary>> = to_string(Uint8Array.new(ciphertext))
tampered = <<Bitwise.bxor(first, 1), rest::binary>>

result =
  SubtleCrypto.decrypt(%{name: "AES-GCM", iv: iv}, key, tampered)
  |> Promise.catch(fn %DOMException{name: name} -> {:rejected, name} end)
  |> await()

IO.puts("changed ciphertext: #{inspect(result)}")

# 3. Sign and verify with Ed25519. The public key goes to a different
#    party as a JSON Web Key.
pair = await(SubtleCrypto.generate_key("Ed25519", true, ["sign", "verify"]))
signature = await(SubtleCrypto.sign("Ed25519", pair.private_key, "release 1.0"))

jwk = await(SubtleCrypto.export_key("jwk", pair.public_key))
IO.puts("public JWK: #{inspect(jwk)}")
public_key = await(SubtleCrypto.import_key("jwk", jwk, "Ed25519", true, ["verify"]))

for message <- ["release 1.0", "release 1.1"] do
  valid = await(SubtleCrypto.verify("Ed25519", public_key, signature, message))
  IO.puts("signature of #{inspect(message)} is valid: #{valid}")
end

# 4. Agree on a key with X25519. Each party has its private key and the
#    public key of the other party. The two parties get the same AES key,
#    and no key goes on the network.
alice = await(SubtleCrypto.generate_key("X25519", false, ["deriveKey"]))
bob = await(SubtleCrypto.generate_key("X25519", false, ["deriveKey"]))

derive = fn private_key, public_key ->
  algorithm = %{name: "X25519", public: public_key}
  await(SubtleCrypto.derive_key(algorithm, private_key, aes, false, ["encrypt", "decrypt"]))
end

alice_key = derive.(alice.private_key, bob.public_key)
bob_key = derive.(bob.private_key, alice.public_key)

iv = new_iv.()
ciphertext = await(SubtleCrypto.encrypt(%{name: "AES-GCM", iv: iv}, alice_key, "from Alice"))
plaintext = await(SubtleCrypto.decrypt(%{name: "AES-GCM", iv: iv}, bob_key, ciphertext))
IO.puts("Bob decrypts: #{to_string(plaintext)}")

# 5. `supports/3` tells if this node can do an operation. ML-DSA needs
#    OpenSSL 3.5 or later.
IO.puts("ML-DSA-65 signatures: #{SubtleCrypto.supports("sign", "ML-DSA-65")}")
