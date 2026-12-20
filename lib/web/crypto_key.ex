defmodule Web.CryptoKey do
  @moduledoc """
  A key of the Web Cryptography API, as `CryptoKey`.

  The fields are the attributes of the Standard:

    * `type`: `"public"`, `"private"`, or `"secret"`;
    * `extractable`: `true` when `Web.SubtleCrypto.export_key/2` and
      `Web.SubtleCrypto.wrap_key/4` can give the key material;
    * `algorithm`: the algorithm of the key, as a map with the members of
      its dictionary `KeyAlgorithm` in snake_case, for example
      `%{name: "AES-GCM", length: 256}`. The member `public_exponent` of an
      RSA key is a `Web.Uint8Array`, and the member `hash` is a map with the
      name of the hash function;
    * `usages`: the list of the operations that the key can do, for
      example `["sign", "verify"]`.

  The key material is in a private field. The `Inspect` implementation
  shows only the four attributes, thus the key material does not go to a
  log or to the message of an error.

  `extractable` and `usages` are checks of this API only, not a security
  boundary. A key is a struct: each process of the node that has the key
  can read the field `material`, and can make a copy with other values of
  `extractable` and `usages`. Also `inspect/2` with `structs: false` shows
  the key material. Do not give a key to code that you do not trust.

  `Web.SubtleCrypto` makes the keys: a key has no constructor, as in the
  Standard. A key is serializable: `Web.structured_clone/2` and a
  `Web.MessagePort` give a copy of the key.

  ## Examples

      iex> pair = Web.await(Web.SubtleCrypto.generate_key("Ed25519", false, ["sign", "verify"]))
      iex> key = pair.private_key
      iex> {key.type, key.extractable, key.algorithm, key.usages}
      {"private", false, %{name: "Ed25519"}, ["sign"]}
      iex> inspect(key)
      ~s|#Web.CryptoKey<type: "private", extractable: false, algorithm: %{name: "Ed25519"}, usages: ["sign"]>|
  """

  @enforce_keys [:type, :extractable, :algorithm, :usages, :material]
  defstruct [:type, :extractable, :algorithm, :usages, :material]

  @typedoc "The enumeration `KeyType`."
  @type key_type :: String.t()

  @typedoc "A key. The field `material` is private."
  @type t :: %__MODULE__{
          type: key_type(),
          extractable: boolean(),
          algorithm: map(),
          usages: [String.t()],
          material: term()
        }
end

defimpl Inspect, for: Web.CryptoKey do
  import Inspect.Algebra

  # Only the attributes of the Standard: the key material never shows.
  def inspect(%Web.CryptoKey{} = key, opts) do
    fields = [
      type: key.type,
      extractable: key.extractable,
      algorithm: key.algorithm,
      usages: key.usages
    ]

    container_doc("#Web.CryptoKey<", fields, ">", opts, fn {name, value}, opts ->
      concat([Atom.to_string(name), ": ", to_doc(value, opts)])
    end)
  end
end
