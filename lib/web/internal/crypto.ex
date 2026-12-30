defmodule Web.Internal.Crypto do
  @moduledoc false

  # The steps that the algorithms of the Web Cryptography API share: the
  # key usages, the errors of the Standard, the JSON Web Key checks, and
  # base64url (RFC 4648, section 5, with no padding, as RFC 7515 uses it).
  #
  # The message of an error never has key material: it names the step
  # that failed.

  alias Web.CryptoKey
  alias Web.DOMException
  alias Web.TypeError

  # The enumeration `KeyUsage`, in its sequence.
  @usages [
    "encrypt",
    "decrypt",
    "sign",
    "verify",
    "deriveKey",
    "deriveBits",
    "wrapKey",
    "unwrapKey",
    "encapsulateKey",
    "encapsulateBits",
    "decapsulateKey",
    "decapsulateBits"
  ]

  @doc """
  The conversion of WebIDL to `sequence<KeyUsage>`: raises `Web.TypeError`
  for a value that is not a list of the values of the enumeration.
  """
  @spec usages!(term()) :: [String.t()]
  def usages!(usages) when is_list(usages) do
    if Enum.all?(usages, &(&1 in @usages)) do
      usages
    else
      raise TypeError, "Each key usage must be a value of the enumeration KeyUsage."
    end
  end

  def usages!(_usages), do: raise(TypeError, "The key usages must be a list.")

  @doc """
  The usages in the sequence of the enumeration, each one time: the
  "normalized value" of a list of usages.
  """
  @spec normalize_usages([String.t()]) :: [String.t()]
  def normalize_usages(usages), do: Enum.filter(@usages, &(&1 in usages))

  @doc "The usage intersection of `usages` and `allowed`, in the sequence of the enumeration."
  @spec intersect([String.t()], [String.t()]) :: [String.t()]
  def intersect(usages, allowed), do: Enum.filter(@usages, &(&1 in usages and &1 in allowed))

  @doc "A `SyntaxError` when `usages` has a value that is not in `allowed`."
  @spec allow_usages!([String.t()], [String.t()]) :: :ok
  def allow_usages!(usages, allowed) do
    if Enum.all?(usages, &(&1 in allowed)) do
      :ok
    else
      raise DOMException, name: "SyntaxError", message: "A key usage is not valid for the key."
    end
  end

  @doc "A new key."
  @spec key(String.t(), boolean(), map(), [String.t()], term()) :: CryptoKey.t()
  def key(type, extractable, algorithm, usages, material) do
    %CryptoKey{
      type: type,
      extractable: extractable,
      algorithm: algorithm,
      usages: usages,
      material: material
    }
  end

  @doc """
  The public key of the private key `key`, as `getPublicKey()` makes it
  after the check of the type: `public_usages` are the usages of a public
  key of the algorithm, and `material` is the key material of the public
  key. Raises `SyntaxError` for a usage that is not in `public_usages`.
  """
  @spec public_key(CryptoKey.t(), [String.t()], [String.t()], term()) :: CryptoKey.t()
  def public_key(%CryptoKey{algorithm: algorithm}, usages, public_usages, material) do
    allow_usages!(usages, public_usages)
    key("public", true, algorithm, normalize_usages(usages), material)
  end

  @doc """
  The checks of the key of an operation: the algorithm of `key` is the
  algorithm `normalized`, and `key` has the usage `usage`. Raises
  `InvalidAccessError`.
  """
  @spec check_key!(map(), CryptoKey.t(), String.t()) :: :ok
  def check_key!(%{name: name}, %CryptoKey{} = key, usage) do
    if key.algorithm.name != name do
      error!("InvalidAccessError", "The key is not a key of the algorithm #{name}.")
    end

    if usage not in key.usages do
      error!("InvalidAccessError", "The key does not have the usage #{usage}.")
    end

    :ok
  end

  @doc "Raises the `DOMException` with `name`."
  @spec error!(String.t(), String.t()) :: no_return()
  def error!(name, message), do: raise(DOMException, name: name, message: message)

  @doc "Raises `NotSupportedError` for a format that the algorithm does not support."
  @spec format_error!(String.t(), String.t()) :: no_return()
  def format_error!(format, name) do
    error!("NotSupportedError", "The algorithm #{name} does not support the format #{format}.")
  end

  # ---------------------------------------------------------------------------
  # Hash functions
  # ---------------------------------------------------------------------------

  @doc "The digest type of `:crypto` for the name of a hash algorithm."
  @spec hash_type(String.t()) :: atom()
  def hash_type("SHA-1"), do: :sha
  def hash_type("SHA-256"), do: :sha256
  def hash_type("SHA-384"), do: :sha384
  def hash_type("SHA-512"), do: :sha512
  def hash_type("SHA3-256"), do: :sha3_256
  def hash_type("SHA3-384"), do: :sha3_384
  def hash_type("SHA3-512"), do: :sha3_512

  @doc "The length of the output of a hash function, in bytes."
  @spec hash_size(String.t()) :: pos_integer()
  def hash_size("SHA-1"), do: 20
  def hash_size("SHA-256"), do: 32
  def hash_size("SHA-384"), do: 48
  def hash_size("SHA-512"), do: 64

  @doc "The hashes of SHA-2 and SHA-1, which the RSA, ECDSA, HMAC, HKDF, and PBKDF2 keys accept."
  @spec sha?(String.t()) :: boolean()
  def sha?(name), do: name in ["SHA-1", "SHA-256", "SHA-384", "SHA-512"]

  # ---------------------------------------------------------------------------
  # JSON Web Key
  # ---------------------------------------------------------------------------

  @string_members [:kty, :use, :alg, :crv, :x, :y, :d, :n, :e, :p, :q, :dp, :dq, :qi, :k] ++
                    [:pub, :priv]
  @prime_members [:r, :d, :t]

  # The members of the two dictionaries, with their names in a JSON text.
  @jwk_names Enum.map(@string_members ++ [:key_ops, :ext, :oth], &{&1, Atom.to_string(&1)})
  @prime_names Enum.map(@prime_members, &{&1, Atom.to_string(&1)})

  @doc """
  The conversion of WebIDL to the dictionary `JsonWebKey`: the members of
  the dictionary that are present, with atom keys. Each one has its type.

  A key of `map` is an atom, or a text as in a map from a JSON text. `nil`
  is a member that is not present. Raises `Web.TypeError` for a member with
  a value of a wrong type, and for a member with the two forms of its key:
  the function does not select one of two values.
  """
  @spec jwk!(map()) :: map()
  def jwk!(map) do
    jwk = members!(map, @jwk_names, "JsonWebKey")
    strings!(jwk, @string_members, "JsonWebKey")
    ext!(Map.get(jwk, :ext))
    key_ops!(Map.get(jwk, :key_ops))

    case jwk do
      %{oth: oth} -> %{jwk | oth: oth!(oth)}
      _no_oth -> jwk
    end
  end

  defp members!(map, names, dictionary) do
    for {member, name} <- names, value <- member!(map, member, name, dictionary), into: %{} do
      {member, value}
    end
  end

  defp member!(map, member, name, dictionary) do
    case {Map.get(map, member), Map.get(map, name)} do
      {nil, nil} ->
        []

      {value, nil} ->
        [value]

      {nil, value} ->
        [value]

      _two_values ->
        raise TypeError,
              "The #{dictionary} has the member #{name} two times: with an atom key and " <>
                "with a text key."
    end
  end

  defp strings!(map, members, dictionary) do
    for member <- members, is_map_key(map, member), not is_binary(Map.fetch!(map, member)) do
      raise TypeError, "The member #{member} of a #{dictionary} must be a string."
    end
  end

  defp ext!(value) when is_boolean(value) or is_nil(value), do: :ok
  defp ext!(_value), do: raise(TypeError, "The member ext of a JsonWebKey must be a boolean.")

  defp key_ops!(ops) do
    if ops != nil and not (is_list(ops) and Enum.all?(ops, &is_binary/1)) do
      raise TypeError, "The member key_ops of a JsonWebKey must be a list of strings."
    end
  end

  defp oth!(oth) when is_list(oth), do: Enum.map(oth, &other_prime!/1)
  defp oth!(_oth), do: raise(TypeError, "The member oth of a JsonWebKey must be a list.")

  defp other_prime!(%{} = info) when not is_struct(info) do
    info = members!(info, @prime_names, "RsaOtherPrimesInfo")
    strings!(info, @prime_members, "RsaOtherPrimesInfo")
    info
  end

  defp other_prime!(_info),
    do: raise(TypeError, "The member oth of a JsonWebKey must be a list of maps.")

  @doc """
  The checks of an import of a JSON Web Key that each algorithm does: the
  member `kty`, the member `use` (when `use` is given and `usages` is not
  empty), the member `key_ops`, and the member `ext`. Raises `DataError`.
  """
  @spec check_jwk!(map(), String.t(), String.t() | nil, [String.t()], boolean()) :: :ok
  def check_jwk!(jwk, kty, use, usages, extractable) do
    if Map.get(jwk, :kty) != kty,
      do: error!("DataError", "The member kty of the JWK is not #{kty}.")

    if use != nil and usages != [] and Map.has_key?(jwk, :use) and jwk.use != use do
      error!("DataError", "The member use of the JWK is not #{use}.")
    end

    check_key_ops!(Map.get(jwk, :key_ops), usages)

    if Map.get(jwk, :ext) == false and extractable do
      error!("DataError", "The JWK is not extractable.")
    end

    :ok
  end

  defp check_key_ops!(nil, _usages), do: :ok

  defp check_key_ops!(ops, usages) do
    if length(Enum.uniq(ops)) != length(ops) do
      error!("DataError", "The member key_ops of the JWK has a value two times.")
    end

    if not Enum.all?(usages, &(&1 in ops)) do
      error!("DataError", "The member key_ops of the JWK does not have each key usage.")
    end
  end

  @doc "The members `key_ops` and `ext` of an exported JSON Web Key."
  @spec jwk_attributes(CryptoKey.t()) :: map()
  def jwk_attributes(%CryptoKey{usages: usages, extractable: extractable}) do
    %{key_ops: usages, ext: extractable}
  end

  @doc """
  The bytes of a base64url member of a JSON Web Key. Raises `DataError`.

  The text has no padding `=`: RFC 7515, section 2, omits it, and Chrome
  and Firefox refuse it. The unused bits of the last character can be
  other than zero: RFC 4648, section 3.5, permits a decoder to accept
  them, and Node.js accepts them.
  """
  @spec decode64!(map(), atom()) :: binary()
  def decode64!(jwk, member) do
    case Map.fetch(jwk, member) do
      {:ok, text} ->
        with false <- String.contains?(text, "="),
             {:ok, bytes} <- Base.url_decode64(text, padding: false) do
          bytes
        else
          _error -> error!("DataError", "The member #{member} of the JWK is not base64url.")
        end

      :error ->
        error!("DataError", "The JWK has no member #{member}.")
    end
  end

  @doc "The base64url text of bytes, with no padding."
  @spec encode64(binary()) :: String.t()
  def encode64(bytes), do: Base.url_encode64(bytes, padding: false)

  @doc "The bytes of an unsigned integer, with `size` bytes."
  @spec pad(binary(), non_neg_integer()) :: binary()
  def pad(bytes, size) when byte_size(bytes) >= size, do: bytes
  def pad(bytes, size), do: :binary.copy(<<0>>, size - byte_size(bytes)) <> bytes

  @doc """
  The first `length` bits of `bytes`. The unused bits of the last byte are
  zero. The caller makes sure that `bytes` has `length` bits or more: for
  ECDH, X25519, and X448, `check!/3` of the algorithm refuses a longer
  length.
  """
  @spec take_bits(binary(), non_neg_integer() | nil) :: binary()
  def take_bits(bytes, nil), do: bytes

  def take_bits(bytes, length) do
    whole = div(length, 8)
    bits = rem(length, 8)

    case bytes do
      <<head::binary-size(^whole), _rest::binary>> when bits == 0 ->
        head

      <<head::binary-size(^whole), last::size(^bits), _rest::bitstring>> ->
        <<head::binary, last::size(bits), 0::size(8 - bits)>>
    end
  end
end
