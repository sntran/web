# Cryptography

`Web.Crypto` is the global `crypto` of the Web Cryptography API:
`get_random_values/1` and `random_uuid/1` use the random generator of OpenSSL.

`random_uuid(version: 7)` gives a UUID of version 7, whose first bits are the
time: the values of a node sort by the sequence of their calls, also in one
millisecond, for example as the keys of a table. Version 7 is a proposal for the
API (issue 561).

The functions of `Web.SubtleCrypto` are the operations of `crypto.subtle`. Each
operation runs in the calling process, with `:crypto` and `:public_key` of
Erlang/OTP, and returns a settled `Web.Promise`: the promise has no process.

A `Web.CryptoKey` is a value. Its key material does not go to `inspect`, to a
log, or to the message of an exception. The attributes `extractable` and
`usages` are checks of the API, not a security boundary: each process of the
node that has the key can read its material (see `Web.CryptoKey`).

Use a new random IV for each encryption with a key, as the example does.

```elixir
use Web

algorithm = %{name: "AES-GCM", length: 256}
key = await(SubtleCrypto.generate_key(algorithm, false, ["encrypt", "decrypt"]))
iv = Crypto.get_random_values(Uint8Array.new(12))
ciphertext = await(SubtleCrypto.encrypt(%{name: "AES-GCM", iv: iv}, key, "hello"))
to_string(await(SubtleCrypto.decrypt(%{name: "AES-GCM", iv: iv}, key, ciphertext)))
# => "hello"

pair = await(SubtleCrypto.generate_key("Ed25519", true, ["sign", "verify"]))
signature = await(SubtleCrypto.sign("Ed25519", pair.private_key, "message"))
await(SubtleCrypto.verify("Ed25519", pair.public_key, signature, "message"))
# => true

pair.private_key
# => #Web.CryptoKey<type: "private", extractable: true, algorithm: %{name: "Ed25519"}, usages: ["sign"]>

await(SubtleCrypto.get_public_key(pair.private_key, ["verify"])).type
# => "public"

SubtleCrypto.supports("generateKey", %{name: "AES-GCM", length: 256})
# => true
SubtleCrypto.supports("generateKey", %{name: "AES-GCM", length: 100})
# => false
```

A JSON Web Key of a server works as it comes from `Response.json/1`, with its
text keys. For example, this code reads the first public key of a JWK Set:

```elixir
def verification_key(url) do
  %{"keys" => [jwk | _others]} = await(Response.json(await(fetch(url))))
  algorithm = %{name: "RSASSA-PKCS1-v1_5", hash: "SHA-256"}
  await(SubtleCrypto.import_key("jwk", jwk, algorithm, false, ["verify"]))
end
```

`SubtleCrypto.supports/3` returns a boolean, not a promise: it tells if the
library can do an operation with an algorithm and its parameters.
`SubtleCrypto.get_public_key/2` gives the public key of a private key.

## Limits

The library has the limits of the browsers for an RSA key: a modulus of 512 to
16384 bits and a public exponent of at most 64 bits. The import of a key outside
these limits is a `DataError`, and its generation is an `OperationError`. Thus
the work of one operation has a limit, and a key that is easy to factor is
refused.

PBKDF2 takes at most 2147483647 (2^31 - 1) iterations, the limit of `:crypto`: a
larger count is an `OperationError`. The largest count takes some minutes on a
dirty CPU scheduler, and an exit signal does not stop it. The length of the
result (at most 2^32 - 8 bits, approximately 512 MiB) multiplies that work.

An HMAC key of `generate_key/3` can also have approximately 512 MiB. An
application that takes the count or a length from data that it does not trust
must set its own limit: see "The work of PBKDF2" and "The length of an HMAC key"
in `Web.SubtleCrypto`.

An error of `:crypto` for an input that OpenSSL refuses rejects the promise with
an `OperationError` with a fixed message: the arguments of the call (a key, a
password, or the data) do not go to a stacktrace or to a log.

## ML-KEM and ML-DSA

ML-KEM (`encapsulate_key/5`, `encapsulate_bits/2`, `decapsulate_key/6`, and
`decapsulate_bits/3`) and ML-DSA (`sign/3` and `verify/4`) are available where
`:crypto` has them: with OpenSSL 3.5 or later. The application reads
`:crypto.supports/1` when it starts. On an older OpenSSL, their names give a
`NotSupportedError`, and `supports/3` gives `false`.

Crypto 5.11 (Erlang/OTP 29.2) makes an ML-DSA key pair from its seed, and takes
the context string of ML-DSA. The application probes for these two functions
when it starts (less than 1 ms). Where `:crypto` has them, the export of a
generated ML-DSA private key works, a private key from a seed has its public
key, and a signature with a `context` works. With an earlier version of
`:crypto`, these operations give an `OperationError` or a `NotSupportedError`,
and `supports/3` gives `false` for a context that is not empty.

## The algorithms

The documentation of `Web.SubtleCrypto` has the table of the algorithms, their
operations, and their key formats. The library has no algorithm that `:crypto`
does not give: see [Web Platform Tests](web-platform-tests.md).
