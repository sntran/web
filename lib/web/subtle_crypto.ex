defmodule Web.SubtleCrypto do
  @moduledoc """
  The operations of the Web Cryptography API, as the interface
  `SubtleCrypto` that `crypto.subtle` gives: encryption, signatures,
  digests, the derivation of keys, the encapsulation of keys, and the
  import, export, and wrap of keys.

  Each function returns a `Web.Promise`, as the Standard specifies. Only
  `supports/3` returns a boolean. The operation runs in the calling
  process, and the promise is settled when the function returns: the
  promise has no process. `Web.await/1` gives the result. An error of the
  Standard rejects the promise with a `Web.DOMException`
  (`NotSupportedError`, `SyntaxError`, `InvalidAccessError`, `DataError`,
  or `OperationError`) or with a `Web.TypeError`. Only an argument of a
  wrong type raises a `Web.TypeError` at once, as the conversion of WebIDL
  does.

      iex> digest = Web.await(Web.SubtleCrypto.digest("SHA-256", "abc"))
      iex> Base.encode16(to_string(digest), case: :lower)
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

      iex> algorithm = %{name: "HMAC", hash: "SHA-256"}
      iex> key = Web.await(Web.SubtleCrypto.generate_key(algorithm, false, ["sign", "verify"]))
      iex> signature = Web.await(Web.SubtleCrypto.sign("HMAC", key, "hello"))
      iex> Web.await(Web.SubtleCrypto.verify("HMAC", key, signature, "hello"))
      true
      iex> Web.await(Web.SubtleCrypto.verify("HMAC", key, signature, "hullo"))
      false

  ## Arguments

    * An algorithm is a string (the name) or a map with the member `:name`
      and the other members of its dictionary as snake_case atom keys:
      `%{name: "AES-GCM", iv: iv, tag_length: 128}`. The match of the name
      is ASCII case-insensitive. A hash is an algorithm too: `"SHA-256"` or
      `%{name: "SHA-256"}`.
    * A `BufferSource` (data, a signature, an IV, a salt) is a binary, a
      `Web.ArrayBuffer`, or a `Web.Uint8Array`. A result of bytes is a
      `Web.ArrayBuffer`.
    * A key is a `Web.CryptoKey`. A key pair is a map with the keys
      `:public_key` and `:private_key`, as the dictionary `CryptoKeyPair`.
    * A key usage is a string of the enumeration `KeyUsage`: `"encrypt"`,
      `"decrypt"`, `"sign"`, `"verify"`, `"deriveKey"`, `"deriveBits"`,
      `"wrapKey"`, or `"unwrapKey"`, and `"encapsulateKey"`,
      `"encapsulateBits"`, `"decapsulateKey"`, or `"decapsulateBits"` of
      the Modern Algorithms.
    * A format is `"raw"`, `"spki"`, `"pkcs8"`, or `"jwk"`, and the
      formats `"raw-public"`, `"raw-seed"`, and `"raw-secret"` of the
      Modern Algorithms. A JSON Web Key is a map with the atom keys of the
      dictionary `JsonWebKey`: `:kty`, `:use`, `:key_ops`, `:alg`, `:ext`,
      `:crv`, `:x`, `:y`, `:d`, `:n`, `:e`, `:p`, `:q`, `:dp`, `:dq`, `:qi`,
      `:oth`, and `:k`, and `:pub` and `:priv` of the key type `"AKP"`.
      A member with bytes is base64url text with no padding `=` (RFC 7515,
      section 2), as in Chrome and Firefox: a member with padding is a
      `DataError`.

  ## Algorithms

  | Algorithm | Operations | Formats |
  | --- | --- | --- |
  | RSASSA-PKCS1-v1_5, RSA-PSS | sign, verify | spki, pkcs8, jwk |
  | RSA-OAEP | encrypt, decrypt, wrap, unwrap | spki, pkcs8, jwk |
  | ECDSA (P-256, P-384, P-521) | sign, verify | raw, spki, pkcs8, jwk |
  | ECDH (P-256, P-384, P-521) | derive | raw, spki, pkcs8, jwk |
  | Ed25519, Ed448 | sign, verify | raw, spki, pkcs8, jwk |
  | X25519, X448 | derive | raw, spki, pkcs8, jwk |
  | AES-CTR, AES-CBC, AES-GCM | encrypt, decrypt, wrap, unwrap | raw, jwk |
  | AES-KW | wrap, unwrap | raw, jwk |
  | HMAC | sign, verify | raw, jwk |
  | HKDF, PBKDF2 | derive | raw |
  | ChaCha20-Poly1305 | encrypt, decrypt, wrap, unwrap | raw-secret, jwk |
  | ML-KEM-512, ML-KEM-768, ML-KEM-1024 | encapsulate, decapsulate | raw-public, spki, jwk |
  | ML-DSA-44, ML-DSA-65, ML-DSA-87 | sign, verify | raw-public, raw-seed, spki, pkcs8, jwk |
  | SHA-1, SHA-256, SHA-384, SHA-512 | digest | |
  | SHA3-256, SHA3-384, SHA3-512 | digest | |

  `get_public_key/2` gives the public key of a private key of RSA, ECDSA,
  ECDH, Ed25519, Ed448, X25519, X448, ML-KEM, and ML-DSA. `supports/3`
  tells if the library can do an operation with an algorithm and its
  parameters.

  The functions use `:crypto` and `:public_key` of Erlang/OTP. `:crypto`
  has ML-KEM and ML-DSA only with OpenSSL 3.5 or later. On a node with an
  older OpenSSL, these names give a `NotSupportedError`, and `supports/3`
  gives `false`. The application reads the algorithms of `:crypto` when it
  starts, and probes for the functions that only some versions of
  `:crypto` have. These are the limits of `:crypto` and of the library:

    * an Ed448 signature with a `context` that is not empty is a
      `NotSupportedError`;
    * `:crypto` cannot make an ML-KEM key from its seed: the import of an
      ML-KEM private key is a `NotSupportedError`;
    * `:crypto` does not give the seed of an ML-KEM key that it generates:
      the export of such a private key is an `OperationError`;
    * a PKCS #8 private key of ML-KEM or ML-DSA in the expanded form only
      is a `NotSupportedError`, as the Modern Algorithms allow, and an
      ML-KEM private key in the form "both" is a `NotSupportedError`;
    * an AES-GCM IV of more than 128 bytes is an `OperationError`;
    * an RSA key generation needs a modulus from 512 to 16384 bits, in
      whole bytes;
    * an RSA key has a modulus of at most 16384 bits and a public exponent
      of at most 64 bits, as in the browsers: the import of a larger key is
      a `DataError`, and its generation is an `OperationError`. Each part
      of an RSA private key is less than the modulus (RFC 8017);
    * the import of an RSA key with a modulus of less than 512 bits is a
      `DataError`, as in Chrome (BoringSSL);
    * PBKDF2 takes at most 2147483647 (2^31 - 1) iterations, the limit of
      `:crypto`: a larger count is an `OperationError`. A large count is a
      long operation: see "The work of PBKDF2" below;
    * RSA, ECDSA, HMAC, HKDF, and PBKDF2 accept only the hashes SHA-1,
      SHA-256, SHA-384, and SHA-512.

  Crypto 5.11 (Erlang/OTP 29.2) makes an ML-DSA key from its seed, and
  takes the context string of ML-DSA. With an earlier version of
  `:crypto`, these are also limits:

    * an ML-DSA signature with a `context` that is not empty is a
      `NotSupportedError`;
    * `:crypto` does not give the seed of an ML-DSA key that it generates:
      the export of such a private key is an `OperationError`;
    * `:crypto` cannot give the public key of an ML-DSA seed: for a
      private key from the format `"raw-seed"` or `"pkcs8"`,
      `get_public_key/2` and the export as `"jwk"` are an
      `OperationError`.

  For these limits, `supports/3` returns `false`.

  With OpenSSL 3, some versions of `:crypto` before Crypto 5.11 can make an
  RSA key with a different public exponent when the exponent has more than
  32 bits (OTP-20515). Such a key generation is an `OperationError`, but
  `supports/3` returns `true`.

  ## Security

  The verification of an HMAC compares in constant time. An error of a
  decryption is an `OperationError` with no detail of the cause. A bad
  signature gives `false`. A verification of Ed25519 or Ed448 gives `false`
  for a public key or a point R of small order. The key material does not
  go to the message of an error: see `Web.CryptoKey`. An error of
  `:crypto` or `:public_key` has the arguments of the call in its
  stacktrace: the key material, a password, or the data. Such an error
  rejects the promise with an `OperationError` with the fixed message
  "The operation failed.", and the error and its stacktrace do not go out
  of the operation.

  The limits of the size of an RSA key give a limit to the work of one
  operation: with no limit, the public key of an attacker can cost
  seconds of work for each verification. The reader of DER does its work
  in linear time, and refuses an object identifier of more than 128
  bytes.

  A generation of an RSA key of 4096 bits takes some seconds. The calling
  process waits for it.

  ### The work of PBKDF2

  The work of PBKDF2 increases with the count of iterations, and with the
  length of the result in blocks of the hash: two times the count is two
  times the work. On the computer of the test, 2,000,000 iterations of
  SHA-256 for 256 bits took 0.5 seconds. Thus the largest count takes
  approximately 9 minutes, and 512 bits take two times as long.

  The operation runs in the calling process, as each operation of this
  module. For more than 100 iterations or more than 64 bytes, `:crypto`
  does the work on a dirty CPU scheduler of the node. The normal
  schedulers continue to run the other processes, and the calling process
  waits. An exit signal does not stop the work: the dirty scheduler
  continues until the end, also after the stop of the process. The node
  has one dirty CPU scheduler for each normal scheduler, and these
  schedulers also do other work, for example the garbage collection of a
  large heap and the long operations of `:crypto`. Thus some derivations
  with a very large count at the same time can stop that work for some
  minutes.

  The length of the result multiplies the work again: each block of the
  hash in the result needs all the iterations. The length is an `unsigned
  long` of bits, thus a result can have up to 2^32 - 8 bits,
  approximately 512 MiB, in the memory of the calling process. On the
  computer of the test, 1,000 iterations of SHA-256 for 128 KiB (4,096
  blocks) took 0.8 seconds: the same count for 512 MiB takes
  approximately one hour.

  The Standard gives no limit, and the library adds no limit below the
  limit of `:crypto`. An application that takes the count or the length
  from data that it does not trust, for example the `p2c` of a JWE with
  PBES2, must set its own limit before it calls `derive_bits/3` or
  `derive_key/5`.

  ### The length of an HMAC key

  `generate_key/3` of HMAC takes a `length` of up to 2^32 - 1 bits, the
  largest `unsigned long`: the key then has approximately 512 MiB of
  random bytes, in the memory of the calling process. `derive_key/5` with
  PBKDF2 can also give an HMAC key of approximately 512 MiB. The Standard gives no
  limit, and the library adds no limit. An application that takes the
  length from data that it does not trust must set its own limit.
  """

  alias Web.ArrayBuffer
  alias Web.CryptoKey
  alias Web.DOMException
  alias Web.Internal.Crypto
  alias Web.Internal.Crypto.Algorithm
  alias Web.Internal.Crypto.KEM
  alias Web.Promise
  alias Web.TypeError

  defstruct []

  @typedoc """
  The object `crypto.subtle` (see `Web.Crypto.subtle/0`). It has no fields:
  the functions of this module are its methods.
  """
  @type t :: %__MODULE__{}

  @typedoc "An algorithm: a name, or a map with `:name` and the members of its dictionary."
  @type algorithm :: String.t() | map()

  @typedoc "A `BufferSource`."
  @type buffer_source :: binary() | ArrayBuffer.t() | Web.Uint8Array.t()

  @typedoc "The enumeration `KeyFormat`."
  @type key_format :: String.t()

  # The enumeration `KeyFormat`, of the Standard and of the Modern
  # Algorithms in the Web Cryptography API.
  @formats ["raw-public", "raw-private", "raw-seed", "raw-secret", "raw", "spki", "pkcs8", "jwk"]

  # ---------------------------------------------------------------------------
  # Encryption and signatures
  # ---------------------------------------------------------------------------

  @doc """
  Encrypts `data` with `key`, as `encrypt()`. The promise gives a
  `Web.ArrayBuffer`.

  Use a new random IV for each encryption with a key: AES-GCM and
  ChaCha20-Poly1305 are not secure when two messages have the same key and
  the same IV.

  ## Examples

      iex> key = Web.await(Web.SubtleCrypto.generate_key(%{name: "AES-GCM", length: 256}, false, ["encrypt", "decrypt"]))
      iex> algorithm = %{name: "AES-GCM", iv: :crypto.strong_rand_bytes(12)}
      iex> ciphertext = Web.await(Web.SubtleCrypto.encrypt(algorithm, key, "hello"))
      iex> to_string(Web.await(Web.SubtleCrypto.decrypt(algorithm, key, ciphertext)))
      "hello"
  """
  @spec encrypt(algorithm(), CryptoKey.t(), buffer_source()) :: Promise.t()
  def encrypt(algorithm, key, data), do: cipher("encrypt", algorithm, key, data)

  @doc """
  Decrypts `data` with `key`, as `decrypt()`. The promise gives a
  `Web.ArrayBuffer`. See `encrypt/3`.
  """
  @spec decrypt(algorithm(), CryptoKey.t(), buffer_source()) :: Promise.t()
  def decrypt(algorithm, key, data), do: cipher("decrypt", algorithm, key, data)

  @doc """
  Signs `data` with `key`, as `sign()`. The promise gives the signature, a
  `Web.ArrayBuffer`.
  """
  @spec sign(algorithm(), CryptoKey.t(), buffer_source()) :: Promise.t()
  def sign(algorithm, key, data), do: cipher("sign", algorithm, key, data)

  defp cipher(operation, algorithm, key, data) do
    key = key!(key, "The key")
    data = Algorithm.bytes!(data)

    settle(fn ->
      normalized = Algorithm.normalize!(operation, algorithm)
      check_key!(normalized, key, operation)
      ArrayBuffer.new(run(operation, normalized, key, data))
    end)
  end

  @doc """
  Verifies `signature` of `data` with `key`, as `verify()`. The promise
  gives `true` or `false`.
  """
  @spec verify(algorithm(), CryptoKey.t(), buffer_source(), buffer_source()) :: Promise.t()
  def verify(algorithm, key, signature, data) do
    key = key!(key, "The key")
    signature = Algorithm.bytes!(signature, "The signature")
    data = Algorithm.bytes!(data)

    settle(fn ->
      normalized = Algorithm.normalize!("verify", algorithm)
      check_key!(normalized, key, "verify")
      Algorithm.call(normalized.name, :verify, [normalized, key, signature, data])
    end)
  end

  @doc """
  Calculates the digest of `data`, as `digest()`. The promise gives a
  `Web.ArrayBuffer`.

  ## Examples

      iex> digest = Web.await(Web.SubtleCrypto.digest(%{name: "SHA-1"}, "abc"))
      iex> Web.Uint8Array.to_hex(Web.Uint8Array.new(digest))
      "a9993e364706816aba3e25717850c26c9cd0d89d"
  """
  @spec digest(algorithm(), buffer_source()) :: Promise.t()
  def digest(algorithm, data) do
    data = Algorithm.bytes!(data)

    settle(fn ->
      normalized = Algorithm.normalize!("digest", algorithm)
      ArrayBuffer.new(Crypto.Digest.digest(normalized, data))
    end)
  end

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  @doc """
  Makes a new key or a new key pair, as `generateKey()`. The promise gives
  a `Web.CryptoKey`, or a map with `:public_key` and `:private_key`.

  The public key of a pair is always extractable.

  ## Examples

      iex> algorithm = %{name: "ECDSA", named_curve: "P-256"}
      iex> pair = Web.await(Web.SubtleCrypto.generate_key(algorithm, true, ["sign", "verify"]))
      iex> {pair.public_key.usages, pair.private_key.usages}
      {["verify"], ["sign"]}
  """
  @spec generate_key(algorithm(), boolean(), [String.t()]) :: Promise.t()
  def generate_key(algorithm, extractable, usages) do
    extractable = extractable!(extractable)
    usages = Crypto.usages!(usages)

    settle(fn ->
      normalized = Algorithm.normalize!("generateKey", algorithm)
      result = Algorithm.call(normalized.name, :generate_key, [normalized, extractable, usages])

      case result do
        %CryptoKey{} = key -> check_usages!(key)
        %{private_key: private_key} -> check_usages!(private_key)
      end

      result
    end)
  end

  @doc """
  Makes a key from `key_data`, as `importKey()`. The promise gives a
  `Web.CryptoKey`.

  `key_data` is a `BufferSource` for the formats of bytes, and a map (a
  JSON Web Key) for the format `"jwk"`.

  ## Examples

      iex> jwk = %{kty: "oct", k: "AAECAwQFBgcICQoLDA0ODw", alg: "A128GCM"}
      iex> key = Web.await(Web.SubtleCrypto.import_key("jwk", jwk, "AES-GCM", true, ["encrypt"]))
      iex> key.algorithm
      %{name: "AES-GCM", length: 128}
  """
  @spec import_key(key_format(), buffer_source() | map(), algorithm(), boolean(), [String.t()]) ::
          Promise.t()
  def import_key(format, key_data, algorithm, extractable, usages) do
    format = format!(format)
    extractable = extractable!(extractable)
    usages = Crypto.usages!(usages)
    key_data = key_data!(format, key_data)

    settle(fn ->
      normalized = Algorithm.normalize!("importKey", algorithm)
      import!(format, key_data, normalized, extractable, usages)
    end)
  end

  defp import!(format, key_data, normalized, extractable, usages) do
    arguments = [format, key_data, normalized, extractable, usages]
    check_usages!(Algorithm.call(normalized.name, :import_key, arguments))
  end

  @doc """
  Gives the key material of `key` in `format`, as `exportKey()`. The
  promise gives a `Web.ArrayBuffer`, or a map for the format `"jwk"`.

  A key that is not extractable rejects the promise with an
  `InvalidAccessError`.

  ## Examples

      iex> key = Web.await(Web.SubtleCrypto.import_key("raw", "0123456789abcdef", "AES-CBC", true, ["encrypt"]))
      iex> Web.await(Web.SubtleCrypto.export_key("jwk", key))
      %{alg: "A128CBC", ext: true, k: "MDEyMzQ1Njc4OWFiY2RlZg", key_ops: ["encrypt"], kty: "oct"}
  """
  @spec export_key(key_format(), CryptoKey.t()) :: Promise.t()
  def export_key(format, key) do
    format = format!(format)
    key = key!(key, "The key")

    settle(fn ->
      case export!(format, key) do
        bytes when is_binary(bytes) -> ArrayBuffer.new(bytes)
        jwk -> jwk
      end
    end)
  end

  defp export!(format, %CryptoKey{algorithm: %{name: name}} = key) do
    if not Algorithm.supports?(name, "exportKey") do
      Crypto.error!("NotSupportedError", "The algorithm #{name} does not support an export.")
    end

    if not key.extractable do
      Crypto.error!("InvalidAccessError", "The key is not extractable.")
    end

    Algorithm.call(name, :export_key, [format, key])
  end

  @doc """
  Gives the public key of the private key `key`, as `getPublicKey()` of
  the Modern Algorithms in the Web Cryptography API. The promise gives a
  `Web.CryptoKey` with the algorithm of `key`, the usages `usages`, and
  `extractable` true.

  The promise rejects with a `Web.DOMException`:

    * `NotSupportedError` when the algorithm of `key` has no public key,
      for example AES-GCM or HMAC;
    * `InvalidAccessError` when `key` is not a private key;
    * `SyntaxError` when a usage of `usages` is not a usage of a public key
      of the algorithm, for example `"sign"` for ECDSA.

  ## Examples

      iex> pair = Web.await(Web.SubtleCrypto.generate_key("Ed25519", false, ["sign", "verify"]))
      iex> public_key = Web.await(Web.SubtleCrypto.get_public_key(pair.private_key, ["verify"]))
      iex> {public_key.type, public_key.extractable, public_key.usages}
      {"public", true, ["verify"]}
      iex> raw = Web.await(Web.SubtleCrypto.export_key("raw", public_key))
      iex> to_string(raw) == to_string(Web.await(Web.SubtleCrypto.export_key("raw", pair.public_key)))
      true
  """
  @spec get_public_key(CryptoKey.t(), [String.t()]) :: Promise.t()
  def get_public_key(key, usages) do
    key = key!(key, "The key")
    usages = Crypto.usages!(usages)

    settle(fn ->
      %CryptoKey{algorithm: %{name: name}} = key

      if not Algorithm.supports?(name, "get public key") do
        Crypto.error!("NotSupportedError", "The algorithm #{name} has no public key.")
      end

      if key.type != "private" do
        Crypto.error!("InvalidAccessError", "The key is not a private key.")
      end

      Algorithm.call(name, :get_public_key, [key, usages])
    end)
  end

  # ---------------------------------------------------------------------------
  # Derivation
  # ---------------------------------------------------------------------------

  @doc """
  Derives `length` bits from `base_key`, as `deriveBits()`. The promise
  gives a `Web.ArrayBuffer`. With ECDH, X25519, and X448, a `nil` length
  gives all the bits of the shared secret.

  ## Examples

      iex> key = Web.await(Web.SubtleCrypto.import_key("raw", "password", "PBKDF2", false, ["deriveBits"]))
      iex> algorithm = %{name: "PBKDF2", hash: "SHA-1", salt: "salt", iterations: 1}
      iex> bits = Web.await(Web.SubtleCrypto.derive_bits(algorithm, key, 160))
      iex> Base.encode16(to_string(bits), case: :lower)
      "0c60c80f961f0e71f3a9b524af6012062fe037a6"
  """
  @spec derive_bits(algorithm(), CryptoKey.t(), non_neg_integer() | nil) :: Promise.t()
  def derive_bits(algorithm, base_key, length \\ nil) do
    base_key = key!(base_key, "The base key")
    length = length!(length)

    settle(fn ->
      normalized = Algorithm.normalize!("deriveBits", algorithm)
      check_key!(normalized, base_key, "deriveBits")
      bits = Algorithm.call(normalized.name, :derive_bits, [normalized, base_key, length])
      ArrayBuffer.new(bits)
    end)
  end

  @doc """
  Derives a new key of the algorithm `derived_key_type` from `base_key`,
  as `deriveKey()`. The promise gives a `Web.CryptoKey`.

  ## Examples

      iex> key = Web.await(Web.SubtleCrypto.import_key("raw", "secret", "HKDF", false, ["deriveKey"]))
      iex> algorithm = %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}
      iex> derived = Web.await(Web.SubtleCrypto.derive_key(algorithm, key, %{name: "AES-GCM", length: 128}, false, ["encrypt"]))
      iex> derived.algorithm
      %{name: "AES-GCM", length: 128}
  """
  @spec derive_key(algorithm(), CryptoKey.t(), algorithm(), boolean(), [String.t()]) ::
          Promise.t()
  def derive_key(algorithm, base_key, derived_key_type, extractable, usages) do
    base_key = key!(base_key, "The base key")
    extractable = extractable!(extractable)
    usages = Crypto.usages!(usages)

    settle(fn ->
      normalized = Algorithm.normalize!("deriveBits", algorithm)
      import_type = Algorithm.normalize!("importKey", derived_key_type)
      length_type = Algorithm.normalize!("get key length", derived_key_type)
      check_key!(normalized, base_key, "deriveKey")
      length = Algorithm.call(length_type.name, :get_key_length, [length_type])
      secret = Algorithm.call(normalized.name, :derive_bits, [normalized, base_key, length])
      import!("raw-secret", secret, import_type, extractable, usages)
    end)
  end

  # ---------------------------------------------------------------------------
  # Encapsulation
  # ---------------------------------------------------------------------------

  @doc """
  Makes a new shared secret and its ciphertext with the public key
  `encapsulation_key`, and imports the secret as a key of the algorithm
  `shared_key_algorithm`, as `encapsulateKey()` of the Modern Algorithms
  in the Web Cryptography API. The promise gives a map, as the dictionary
  `EncapsulatedKey`: `:shared_key`, a `Web.CryptoKey`, and `:ciphertext`,
  a `Web.ArrayBuffer`.

  The algorithm is ML-KEM-512, ML-KEM-768, or ML-KEM-1024. The holder of
  the private key gets the same key from the ciphertext with
  `decapsulate_key/6`.

  ## Examples

      iex> pair = Web.await(Web.SubtleCrypto.generate_key("ML-KEM-768", false, ["encapsulateKey", "decapsulateKey"]))
      iex> aes = %{name: "AES-GCM", length: 256}
      iex> encapsulated = Web.await(Web.SubtleCrypto.encapsulate_key("ML-KEM-768", pair.public_key, aes, true, ["encrypt"]))
      iex> Web.ArrayBuffer.byte_length(encapsulated.ciphertext)
      1088
      iex> key = Web.await(Web.SubtleCrypto.decapsulate_key("ML-KEM-768", pair.private_key, encapsulated.ciphertext, aes, true, ["encrypt"]))
      iex> to_string(Web.await(Web.SubtleCrypto.export_key("raw", key))) == to_string(Web.await(Web.SubtleCrypto.export_key("raw", encapsulated.shared_key)))
      true
  """
  @spec encapsulate_key(algorithm(), CryptoKey.t(), algorithm(), boolean(), [String.t()]) ::
          Promise.t()
  def encapsulate_key(algorithm, encapsulation_key, shared_key_algorithm, extractable, usages) do
    key = key!(encapsulation_key, "The encapsulation key")
    extractable = extractable!(extractable)
    usages = Crypto.usages!(usages)

    settle(fn ->
      KEM.encapsulate_key(algorithm, key, shared_key_algorithm, extractable, usages)
    end)
  end

  @doc """
  Makes a new shared secret and its ciphertext with the public key
  `encapsulation_key`, as `encapsulateBits()`. The promise gives a map, as
  the dictionary `EncapsulatedBits`: `:shared_key` and `:ciphertext`, two
  `Web.ArrayBuffer` values. See `encapsulate_key/5`.

  ## Examples

      iex> pair = Web.await(Web.SubtleCrypto.generate_key("ML-KEM-512", false, ["encapsulateBits", "decapsulateBits"]))
      iex> encapsulated = Web.await(Web.SubtleCrypto.encapsulate_bits("ML-KEM-512", pair.public_key))
      iex> secret = Web.await(Web.SubtleCrypto.decapsulate_bits("ML-KEM-512", pair.private_key, encapsulated.ciphertext))
      iex> to_string(secret) == to_string(encapsulated.shared_key)
      true
  """
  @spec encapsulate_bits(algorithm(), CryptoKey.t()) :: Promise.t()
  def encapsulate_bits(algorithm, encapsulation_key) do
    key = key!(encapsulation_key, "The encapsulation key")
    settle(fn -> KEM.encapsulate_bits(algorithm, key) end)
  end

  @doc """
  Gets the shared secret of `ciphertext` with the private key
  `decapsulation_key`, and imports it as a key of the algorithm
  `shared_key_algorithm`, as `decapsulateKey()`. The promise gives a
  `Web.CryptoKey`. See `encapsulate_key/5`.

  A changed ciphertext of the correct size gives a different key, with no
  error (the implicit rejection of ML-KEM).
  """
  @spec decapsulate_key(
          algorithm(),
          CryptoKey.t(),
          buffer_source(),
          algorithm(),
          boolean(),
          [String.t()]
        ) :: Promise.t()
  def decapsulate_key(
        algorithm,
        decapsulation_key,
        ciphertext,
        shared_key_algorithm,
        extractable,
        usages
      ) do
    key = key!(decapsulation_key, "The decapsulation key")
    ciphertext = Algorithm.bytes!(ciphertext, "The ciphertext")
    extractable = extractable!(extractable)
    usages = Crypto.usages!(usages)

    settle(fn ->
      KEM.decapsulate_key(algorithm, key, ciphertext, shared_key_algorithm, extractable, usages)
    end)
  end

  @doc """
  Gets the shared secret of `ciphertext` with the private key
  `decapsulation_key`, as `decapsulateBits()`. The promise gives a
  `Web.ArrayBuffer`. See `encapsulate_bits/2`.
  """
  @spec decapsulate_bits(algorithm(), CryptoKey.t(), buffer_source()) :: Promise.t()
  def decapsulate_bits(algorithm, decapsulation_key, ciphertext) do
    key = key!(decapsulation_key, "The decapsulation key")
    ciphertext = Algorithm.bytes!(ciphertext, "The ciphertext")
    settle(fn -> KEM.decapsulate_bits(algorithm, key, ciphertext) end)
  end

  # ---------------------------------------------------------------------------
  # Wrap
  # ---------------------------------------------------------------------------

  @doc """
  Exports `key` in `format` and encrypts it with `wrapping_key`, as
  `wrapKey()`. The promise gives a `Web.ArrayBuffer`. The format `"jwk"`
  encrypts the JSON text of the key.

  ## Examples

      iex> kek = Web.await(Web.SubtleCrypto.generate_key(%{name: "AES-KW", length: 128}, false, ["wrapKey", "unwrapKey"]))
      iex> key = Web.await(Web.SubtleCrypto.generate_key(%{name: "AES-GCM", length: 256}, true, ["encrypt"]))
      iex> wrapped = Web.await(Web.SubtleCrypto.wrap_key("raw", key, kek, "AES-KW"))
      iex> Web.ArrayBuffer.byte_length(wrapped)
      40
      iex> unwrapped = Web.await(Web.SubtleCrypto.unwrap_key("raw", wrapped, kek, "AES-KW", "AES-GCM", true, ["encrypt"]))
      iex> raw = Web.await(Web.SubtleCrypto.export_key("raw", unwrapped))
      iex> to_string(raw) == to_string(Web.await(Web.SubtleCrypto.export_key("raw", key)))
      true
  """
  @spec wrap_key(key_format(), CryptoKey.t(), CryptoKey.t(), algorithm()) :: Promise.t()
  def wrap_key(format, key, wrapping_key, wrap_algorithm) do
    format = format!(format)
    key = key!(key, "The key")
    wrapping_key = key!(wrapping_key, "The wrapping key")

    settle(fn ->
      {operation, normalized} = normalize_wrap!("wrapKey", "encrypt", wrap_algorithm)
      check_key!(normalized, wrapping_key, "wrapKey")

      bytes =
        case export!(format, key) do
          bytes when is_binary(bytes) -> bytes
          jwk -> JSON.encode!(jwk)
        end

      ArrayBuffer.new(run(operation, normalized, wrapping_key, bytes))
    end)
  end

  @doc """
  Decrypts `wrapped_key` with `unwrapping_key` and imports the result in
  `format`, as `unwrapKey()`. The promise gives a `Web.CryptoKey`. See
  `wrap_key/4`.

  For the format `"jwk"`, the result is the JSON text of the key. The
  library reads it as `JSON.parse` of ECMAScript does: when an object has
  a member two times, the last member wins.
  """
  @spec unwrap_key(
          key_format(),
          buffer_source(),
          CryptoKey.t(),
          algorithm(),
          algorithm(),
          boolean(),
          [String.t()]
        ) :: Promise.t()
  def unwrap_key(
        format,
        wrapped_key,
        unwrapping_key,
        unwrap_algorithm,
        key_algorithm,
        extractable,
        usages
      ) do
    format = format!(format)
    wrapped_key = Algorithm.bytes!(wrapped_key, "The wrapped key")
    unwrapping_key = key!(unwrapping_key, "The unwrapping key")
    extractable = extractable!(extractable)
    usages = Crypto.usages!(usages)

    settle(fn ->
      {operation, normalized} = normalize_wrap!("unwrapKey", "decrypt", unwrap_algorithm)
      import_type = Algorithm.normalize!("importKey", key_algorithm)
      check_key!(normalized, unwrapping_key, "unwrapKey")
      bytes = run(operation, normalized, unwrapping_key, wrapped_key)
      key_data = if format == "jwk", do: parse_jwk!(bytes), else: bytes
      import!(format, key_data, import_type, extractable, usages)
    end)
  end

  # The algorithm of `wrapKey()` and `unwrapKey()`: an algorithm of the
  # operation "wrapKey" or "unwrapKey", else of "encrypt" or "decrypt".
  defp normalize_wrap!(operation, fallback, algorithm) do
    case Algorithm.normalize(operation, algorithm) do
      {:ok, normalized} -> {operation, normalized}
      {:error, _error} -> {fallback, Algorithm.normalize!(fallback, algorithm)}
    end
  end

  # The steps "parse a JWK": the JSON text of a `JsonWebKey`, with the
  # member `kty`. The Standard parses the text with `JSON.parse`: when an
  # object has a member name two times, the last member wins. `JSON.decode/1`
  # keeps the first member, thus each object here keeps the last one.
  defp parse_jwk!(bytes) do
    with {%{} = json, :ok, ""} <- JSON.decode(bytes, :ok, last_member_wins()),
         jwk = to_jwk(json),
         true <- Map.has_key?(jwk, :kty) do
      Crypto.jwk!(jwk)
    else
      _error -> Crypto.error!("DataError", "The unwrapped key is not a JSON Web Key.")
    end
  end

  # The decoders of `JSON.decode/3` for an object: a member replaces the
  # member with the same name before it.
  defp last_member_wins do
    [
      object_start: fn _parent -> %{} end,
      object_push: fn name, value, object -> Map.put(object, name, value) end,
      object_finish: fn object, parent -> {object, parent} end
    ]
  end

  @jwk_members ~w(kty use key_ops alg ext crv x y d n e p q dp dq qi oth k pub priv)
  @prime_members ~w(r d t)

  defp to_jwk(json) do
    for {name, value} <- json, name in @jwk_members, value != nil, into: %{} do
      {String.to_existing_atom(name), if(name == "oth", do: other_primes(value), else: value)}
    end
  end

  defp other_primes(list) when is_list(list) do
    Enum.map(list, fn
      %{} = info ->
        for {name, value} <- info, name in @prime_members, into: %{} do
          {String.to_existing_atom(name), value}
        end

      other ->
        other
    end)
  end

  defp other_primes(other), do: other

  # ---------------------------------------------------------------------------
  # Support
  # ---------------------------------------------------------------------------

  # The operations of `supports()`.
  @operations ~w(encrypt decrypt sign verify digest generateKey deriveKey deriveBits importKey
                 exportKey wrapKey unwrapKey encapsulateKey encapsulateBits decapsulateKey
                 decapsulateBits getPublicKey)

  @doc """
  Returns `true` when the library can do `operation` with `algorithm`, as
  the static method `SubtleCrypto.supports()` of the Modern Algorithms in
  the Web Cryptography API. The function returns a boolean, not a promise.

  `operation` is the name of a method, for example `"encrypt"`,
  `"deriveBits"`, or `"getPublicKey"`. The steps normalize `algorithm` for
  the operation, and run the checks of its parameters that need no key and
  no data. An unknown operation, an unknown algorithm, a member with a
  wrong value, and a limit of the library give `false`, with no error.
  An algorithm that `:crypto` of the node does not have, for example
  ML-KEM with OpenSSL 3.0, gives `false`.

  The third argument is one of the two overloads of the Standard:

    * `nil` or a length in bits: the length of `"deriveBits"`;
    * an algorithm: the algorithm of the key that `"deriveKey"` derives and
      `"unwrapKey"` imports, of the key that `"wrapKey"` exports, or of the
      shared key that `"encapsulateKey"` and `"decapsulateKey"` import.

  Raises `Web.TypeError` for an argument of a wrong type, as the conversion
  of WebIDL does: an operation that is not a string, an algorithm that is
  not a string or a map, and a third argument that is not `nil`, an
  integer from 0 to 4294967295, or an algorithm.

  ## Examples

      iex> Web.SubtleCrypto.supports("encrypt", %{name: "AES-GCM", iv: :crypto.strong_rand_bytes(12)})
      true
      iex> Web.SubtleCrypto.supports("generateKey", %{name: "AES-GCM", length: 100})
      false
      iex> Web.SubtleCrypto.supports("sign", "AES-GCM")
      false
      iex> algorithm = %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}
      iex> Web.SubtleCrypto.supports("deriveBits", algorithm, 256)
      true
      iex> Web.SubtleCrypto.supports("deriveBits", algorithm)
      false
      iex> Web.SubtleCrypto.supports("deriveKey", algorithm, %{name: "AES-GCM", length: 256})
      true
      iex> Web.SubtleCrypto.supports("getPublicKey", "Ed25519")
      true
  """
  @spec supports(String.t(), algorithm(), non_neg_integer() | algorithm() | nil) :: boolean()
  def supports(operation, algorithm, length_or_additional_algorithm \\ nil) do
    if not is_binary(operation), do: raise(TypeError, "The operation must be a string.")
    algorithm!(algorithm, "The algorithm")
    overload = overload!(length_or_additional_algorithm)
    operation in @operations and support?(operation, algorithm, overload)
  end

  # The conversion of the third argument selects the overload. It comes
  # before the steps, also for an unknown operation.
  defp overload!(nil), do: {:length, nil}
  defp overload!(length) when is_integer(length), do: {:length, length!(length)}

  defp overload!(additional)
       when is_binary(additional) or (is_map(additional) and not is_struct(additional)),
       do: {:additional, additional}

  defp overload!(_other),
    do: raise(TypeError, "The third argument must be nil, a length, or an algorithm.")

  defp support?(operation, algorithm, {:length, length}),
    do: Algorithm.check_support(operation, algorithm, length)

  defp support?(operation, algorithm, {:additional, additional}) do
    additional_support?(operation, algorithm, additional) and
      operation_support?(operation, algorithm, additional)
  end

  # The steps for the additional algorithm: the key that "deriveKey" and
  # "unwrapKey" import, and the key that "wrapKey" exports.
  # "encapsulateKey" and "decapsulateKey" import the shared secret: see
  # `Web.Internal.Crypto.KEM.additional_support?/2`.
  defp additional_support?(operation, _algorithm, additional)
       when operation in ["deriveKey", "unwrapKey"],
       do: Algorithm.check_support("importKey", additional, nil)

  defp additional_support?("wrapKey", _algorithm, additional),
    do: Algorithm.check_support("exportKey", additional, nil)

  defp additional_support?(operation, algorithm, additional)
       when operation in ["encapsulateKey", "decapsulateKey"],
       do: KEM.additional_support?(algorithm, additional)

  defp additional_support?(_operation, _algorithm, _additional), do: true

  # "deriveKey" is "deriveBits" with the length of the derived key.
  defp operation_support?("deriveKey", algorithm, additional) do
    with true <- Algorithm.check_support("get key length", additional, nil) do
      {:ok, normalized} = Algorithm.normalize("get key length", additional)
      length = Algorithm.call(normalized.name, :get_key_length, [normalized])
      Algorithm.check_support("deriveBits", algorithm, length)
    end
  end

  defp operation_support?(operation, algorithm, _additional),
    do: Algorithm.check_support(operation, algorithm, nil)

  # ---------------------------------------------------------------------------
  # The steps that the operations share
  # ---------------------------------------------------------------------------

  # Runs the steps of an operation and settles the promise: an error of
  # the Standard rejects the promise.
  #
  # Each other error is a failure of the operation, for example an error of
  # `:crypto` for an input that OpenSSL refuses. Such an error has the
  # arguments of the call in its stacktrace: the key material, a password,
  # or the data. Thus the promise rejects with an `OperationError` with a
  # fixed message, and the error and its stacktrace do not go out of the
  # function.
  defp settle(fun) do
    Promise.resolve(fun.())
  rescue
    error in [DOMException, TypeError] -> Promise.reject(error)
    _error -> Promise.reject(DOMException.new("The operation failed.", "OperationError"))
  end

  # The function of an algorithm module for each operation on bytes.
  @functions %{
    "encrypt" => :encrypt,
    "decrypt" => :decrypt,
    "sign" => :sign,
    "wrapKey" => :wrap_key,
    "unwrapKey" => :unwrap_key
  }

  defp run(operation, normalized, key, bytes) do
    Algorithm.call(normalized.name, Map.fetch!(@functions, operation), [normalized, key, bytes])
  end

  # The checks of the key: the algorithm of the key is the algorithm of
  # the operation, and the key has the usage.
  defp check_key!(normalized, key, usage), do: Crypto.check_key!(normalized, key, usage)

  # A secret key or a private key must have a usage.
  defp check_usages!(%CryptoKey{type: type, usages: []}) when type in ["secret", "private"] do
    Crypto.error!("SyntaxError", "A #{type} key must have one or more usages.")
  end

  defp check_usages!(key), do: key

  # The conversions of WebIDL.

  defp key!(%CryptoKey{} = key, _what), do: key
  defp key!(_value, what), do: raise(TypeError, "#{what} must be a Web.CryptoKey.")

  # An `AlgorithmIdentifier`: a string, or a map (an object).
  defp algorithm!(algorithm, _what) when is_binary(algorithm), do: algorithm
  defp algorithm!(%{} = algorithm, _what) when not is_struct(algorithm), do: algorithm
  defp algorithm!(_algorithm, what), do: raise(TypeError, "#{what} must be a string or a map.")

  defp extractable!(value) when is_boolean(value), do: value
  defp extractable!(_value), do: raise(TypeError, "The argument extractable must be a boolean.")

  defp format!(format) when format in @formats, do: format

  defp format!(_format) do
    raise TypeError, "The format must be a value of the enumeration KeyFormat."
  end

  defp key_data!("jwk", %{} = jwk) when not is_struct(jwk), do: Crypto.jwk!(jwk)

  defp key_data!("jwk", _data),
    do: raise(TypeError, "The key data of the format jwk must be a map.")

  defp key_data!(_format, data), do: Algorithm.bytes!(data, "The key data")

  defp length!(nil), do: nil
  defp length!(length) when is_integer(length) and length in 0..0xFFFF_FFFF, do: length

  defp length!(_length) do
    raise TypeError, "The length must be nil or an integer from 0 to 4294967295."
  end
end
