defmodule Web.Internal.Crypto.Algorithm do
  @moduledoc false

  # The registered algorithms of the Web Cryptography API, and the steps
  # "normalize an algorithm" of the Standard.
  #
  # An algorithm of the caller is a string, or a map with the member
  # `:name` and the other members of its dictionary in snake_case. The
  # steps find the registered algorithm for the operation, with an ASCII
  # case-insensitive match of the name, and convert the map to the
  # dictionary of the algorithm for that operation (`desiredType`). The
  # result is a map with the name of the registration and each member of
  # the dictionary: an absent optional member is `nil`. A member of a
  # `BufferSource` type is a copy of its bytes (a binary), and a member of
  # the type `HashAlgorithmIdentifier` is a normalized hash algorithm.
  #
  # A member with a value of a wrong type is a `TypeError`, as the
  # conversion of WebIDL to the dictionary. A missing required member is
  # a `TypeError` too.

  alias Web.ArrayBuffer
  alias Web.CryptoKey
  alias Web.DOMException
  alias Web.Internal.Crypto
  alias Web.TypeError
  alias Web.Uint8Array

  @octet 0xFF
  @unsigned_short 0xFFFF
  @unsigned_long 0xFFFF_FFFF

  # The members of each dictionary, in the sequence of WebIDL: each
  # inherited dictionary first, then each member in lexicographic order.
  # A member is `{key, type, required?}`.
  @dictionaries %{
    algorithm: [],
    rsa_hashed_key_gen_params: [
      {:modulus_length, {:integer, @unsigned_long}, true},
      {:public_exponent, :big_integer, true},
      {:hash, :hash, true}
    ],
    rsa_hashed_import_params: [{:hash, :hash, true}],
    rsa_pss_params: [{:salt_length, {:integer, @unsigned_long}, true}],
    rsa_oaep_params: [{:label, :buffer, false}],
    ecdsa_params: [{:hash, :hash, true}],
    ec_key_gen_params: [{:named_curve, :string, true}],
    ec_key_import_params: [{:named_curve, :string, true}],
    ecdh_key_derive_params: [{:public, :key, true}],
    aes_ctr_params: [{:counter, :buffer, true}, {:length, {:integer, @octet}, true}],
    aes_key_gen_params: [{:length, {:integer, @unsigned_short}, true}],
    aes_derived_key_params: [{:length, {:integer, @unsigned_short}, true}],
    aes_cbc_params: [{:iv, :buffer, true}],
    aes_gcm_params: [
      {:additional_data, :buffer, false},
      {:iv, :buffer, true},
      {:tag_length, {:integer, @octet}, false}
    ],
    hmac_import_params: [{:hash, :hash, true}, {:length, {:integer, @unsigned_long}, false}],
    hmac_key_gen_params: [{:hash, :hash, true}, {:length, {:integer, @unsigned_long}, false}],
    hkdf_params: [{:hash, :hash, true}, {:info, :buffer, true}, {:salt, :buffer, true}],
    pbkdf2_params: [
      {:hash, :hash, true},
      {:iterations, {:integer, @unsigned_long}, true},
      {:salt, :buffer, true}
    ],
    ed448_params: [{:context, :buffer, false}],
    context_params: [{:context, :buffer, false}],
    aead_params: [
      {:additional_data, :buffer, false},
      {:iv, :buffer, true},
      {:tag_length, {:integer, @octet}, false}
    ]
  }

  @hashes [{"SHA-1", :algorithm}, {"SHA-256", :algorithm}, {"SHA-384", :algorithm}] ++
            [{"SHA-512", :algorithm}, {"SHA3-256", :algorithm}, {"SHA3-384", :algorithm}] ++
            [{"SHA3-512", :algorithm}]

  @ciphers [
    {"RSA-OAEP", :rsa_oaep_params},
    {"AES-CTR", :aes_ctr_params},
    {"AES-CBC", :aes_cbc_params},
    {"AES-GCM", :aes_gcm_params},
    {"ChaCha20-Poly1305", :aead_params}
  ]

  @signers [
    {"RSASSA-PKCS1-v1_5", :algorithm},
    {"RSA-PSS", :rsa_pss_params},
    {"ECDSA", :ecdsa_params},
    {"Ed25519", :algorithm},
    {"Ed448", :ed448_params},
    {"HMAC", :algorithm},
    {"ML-DSA-44", :context_params},
    {"ML-DSA-65", :context_params},
    {"ML-DSA-87", :context_params}
  ]

  @rsa ["RSASSA-PKCS1-v1_5", "RSA-PSS", "RSA-OAEP"]
  @ec ["ECDSA", "ECDH"]
  @okp ["Ed25519", "X25519", "Ed448", "X448"]
  @aes ["AES-CTR", "AES-CBC", "AES-GCM", "AES-KW"]
  @ml_kem ["ML-KEM-512", "ML-KEM-768", "ML-KEM-1024"]
  @ml_dsa ["ML-DSA-44", "ML-DSA-65", "ML-DSA-87"]

  # The registered algorithms of each operation, with the dictionary of the
  # operation.
  @registry %{
    "encrypt" => @ciphers,
    "decrypt" => @ciphers,
    "sign" => @signers,
    "verify" => @signers,
    "digest" => @hashes,
    "generateKey" =>
      Enum.map(@rsa, &{&1, :rsa_hashed_key_gen_params}) ++
        Enum.map(@ec, &{&1, :ec_key_gen_params}) ++
        Enum.map(@okp, &{&1, :algorithm}) ++
        Enum.map(@aes, &{&1, :aes_key_gen_params}) ++
        [{"HMAC", :hmac_key_gen_params}, {"ChaCha20-Poly1305", :algorithm}] ++
        Enum.map(@ml_kem ++ @ml_dsa, &{&1, :algorithm}),
    "deriveBits" => [
      {"ECDH", :ecdh_key_derive_params},
      {"X25519", :ecdh_key_derive_params},
      {"X448", :ecdh_key_derive_params},
      {"HKDF", :hkdf_params},
      {"PBKDF2", :pbkdf2_params}
    ],
    "importKey" =>
      Enum.map(@rsa, &{&1, :rsa_hashed_import_params}) ++
        Enum.map(@ec, &{&1, :ec_key_import_params}) ++
        Enum.map(@okp ++ @aes, &{&1, :algorithm}) ++
        [
          {"HMAC", :hmac_import_params},
          {"HKDF", :algorithm},
          {"PBKDF2", :algorithm},
          {"ChaCha20-Poly1305", :algorithm}
        ] ++ Enum.map(@ml_kem ++ @ml_dsa, &{&1, :algorithm}),
    "exportKey" =>
      Enum.map(
        @rsa ++ @ec ++ @okp ++ @aes ++ ["HMAC", "ChaCha20-Poly1305"] ++ @ml_kem ++ @ml_dsa,
        &{&1, :algorithm}
      ),
    "encapsulate" => Enum.map(@ml_kem, &{&1, :algorithm}),
    "decapsulate" => Enum.map(@ml_kem, &{&1, :algorithm}),
    "get shared key length" => Enum.map(@ml_kem, &{&1, :algorithm}),
    "wrapKey" => [{"AES-KW", :algorithm}],
    "unwrapKey" => [{"AES-KW", :algorithm}],
    "get key length" =>
      Enum.map(@aes, &{&1, :aes_derived_key_params}) ++
        [
          {"HMAC", :hmac_import_params},
          {"HKDF", :algorithm},
          {"PBKDF2", :algorithm},
          {"ChaCha20-Poly1305", :algorithm}
        ],
    # The algorithms that can derive the public key of a private key, for
    # `getPublicKey()`. The Standard has no registration of this
    # operation: no normalization uses it.
    "get public key" => Enum.map(@rsa ++ @ec ++ @okp ++ @ml_kem ++ @ml_dsa, &{&1, :algorithm})
  }

  # The registered names of each operation, by their name in upper case.
  # `put_registry/0` removes the names of the algorithms that `:crypto`
  # does not have.
  @names Map.new(@registry, fn {operation, entries} ->
           {operation,
            Map.new(entries, fn {name, type} -> {String.upcase(name), {name, type}} end)}
         end)

  # The module that does the operations of each algorithm.
  @modules Map.new(
             Enum.map(@rsa, &{&1, Crypto.RSA}) ++
               Enum.map(@ec, &{&1, Crypto.EC}) ++
               Enum.map(@okp, &{&1, Crypto.OKP}) ++
               Enum.map(@aes, &{&1, Crypto.AES}) ++
               Enum.map(@hashes, fn {name, _type} -> {name, Crypto.Digest} end) ++
               [
                 {"HMAC", Crypto.HMAC},
                 {"HKDF", Crypto.KDF},
                 {"PBKDF2", Crypto.KDF},
                 {"ChaCha20-Poly1305", Crypto.ChaCha20Poly1305}
               ] ++
               Enum.map(@ml_kem, &{&1, Crypto.MLKEM}) ++
               Enum.map(@ml_dsa, &{&1, Crypto.MLDSA})
           )

  # The modules of the algorithms that `:crypto` has only with some
  # versions of OpenSSL. Each one gives the names that `:crypto` of the
  # node does not have, with `absent/0`.
  @optional [Crypto.MLKEM, Crypto.MLDSA]

  @registry_key {__MODULE__, :names}

  @doc """
  Keeps the registered names of each operation for `normalize!/2` and
  `supports?/2`, with no name of an algorithm that `:crypto` of this node
  does not have. The application calls this function at its start, or the
  first operation before that start calls it: a release can start on a node
  with a different OpenSSL from the node that compiled it. A read of
  `:persistent_term` does not copy the value.

  It also keeps the functions of `:crypto` that only some versions have:
  see `Web.Internal.Crypto.MLDSA.put_functions/0`.
  """
  @spec put_registry() :: :ok
  def put_registry do
    absent = Enum.flat_map(@optional, & &1.absent())

    names =
      Map.new(@names, fn {operation, names} ->
        {operation, Map.reject(names, fn {_key, {name, _type}} -> name in absent end)}
      end)

    # The names come last: an operation that finds them also finds the
    # functions.
    Crypto.MLDSA.put_functions()
    :persistent_term.put(@registry_key, names)
  end

  # Two processes can calculate the names at the same time: they put the
  # same value.
  defp names do
    case :persistent_term.get(@registry_key, nil) do
      nil ->
        put_registry()
        names()

      names ->
        names
    end
  end

  @doc """
  The steps "normalize an algorithm" for the operation `operation`.
  Returns `{:ok, normalized}`, or `{:error, exception}`.
  """
  @spec normalize(String.t(), term()) :: {:ok, map()} | {:error, Exception.t()}
  def normalize(operation, algorithm) do
    {:ok, normalize!(operation, algorithm)}
  rescue
    error in [TypeError, DOMException] -> {:error, error}
  end

  @doc "As `normalize/2`, but raises the error."
  @spec normalize!(String.t(), term()) :: map()
  def normalize!(operation, name) when is_binary(name), do: normalize!(operation, %{name: name})

  def normalize!(operation, %{} = algorithm) when not is_struct(algorithm) do
    name =
      case Map.fetch(algorithm, :name) do
        {:ok, name} when is_binary(name) -> name
        {:ok, _other} -> raise TypeError, "The member name of an algorithm must be a string."
        :error -> raise TypeError, "The algorithm has no member name."
      end

    # An operation can have no registered algorithm, such as "encapsulate"
    # on a node with no ML-KEM.
    case Map.fetch(Map.get(names(), operation, %{}), String.upcase(name, :ascii)) do
      {:ok, {registered, type}} ->
        @dictionaries
        |> Map.fetch!(type)
        |> Map.new(fn {key, kind, required?} ->
          {key, member(algorithm, key, kind, required?)}
        end)
        |> Map.put(:name, registered)

      :error ->
        raise DOMException,
          name: "NotSupportedError",
          message: "The algorithm #{inspect(name)} does not support the operation #{operation}."
    end
  end

  def normalize!(_operation, _algorithm) do
    raise TypeError, "An algorithm must be a string or a map with the member name."
  end

  # The value of one member: `nil` for an absent optional member.
  defp member(algorithm, key, kind, required?) do
    case Map.fetch(algorithm, key) do
      {:ok, nil} -> absent(key, required?)
      {:ok, value} -> convert(key, kind, value)
      :error -> absent(key, required?)
    end
  end

  defp absent(key, true), do: raise(TypeError, "The algorithm has no member #{key}.")
  defp absent(_key, false), do: nil

  defp convert(_key, :buffer, value) when is_binary(value), do: :binary.copy(value)
  defp convert(key, :buffer, value), do: bytes!(value, "The member #{key}")

  defp convert(_key, {:integer, max}, value)
       when is_integer(value) and value >= 0 and value <= max,
       do: value

  defp convert(key, {:integer, max}, _value) do
    raise TypeError, "The member #{key} must be an integer from 0 to #{max}."
  end

  defp convert(key, :big_integer, %Uint8Array{buffer: buffer} = value) do
    if ArrayBuffer.resizable?(buffer),
      do: resizable!("The member #{key}"),
      else: to_string(value)
  end

  defp convert(_key, :big_integer, value) when is_binary(value), do: value

  defp convert(key, :big_integer, _value) do
    raise TypeError, "The member #{key} must be a Web.Uint8Array."
  end

  defp convert(_key, :hash, value), do: normalize!("digest", value)
  defp convert(_key, :string, value) when is_binary(value), do: value
  defp convert(key, :string, _value), do: raise(TypeError, "The member #{key} must be a string.")
  defp convert(_key, :key, %CryptoKey{} = key), do: key

  defp convert(key, :key, _value),
    do: raise(TypeError, "The member #{key} must be a Web.CryptoKey.")

  @doc """
  A copy of the bytes of a `BufferSource`: a binary, a `Web.ArrayBuffer`,
  or a `Web.Uint8Array`. A detached buffer has no bytes, as the steps "get
  a copy of the bytes held by the buffer source" of WebIDL specify.
  Raises `Web.TypeError` for a resizable buffer, for a view of one, and for
  each other value: the conversion of WebIDL refuses a resizable buffer,
  because the arguments of the Web Cryptography API have no
  `[AllowResizable]`.
  """
  @spec bytes!(term(), String.t()) :: binary()
  def bytes!(value, what \\ "The data")
  def bytes!(value, _what) when is_binary(value), do: value

  def bytes!(%ArrayBuffer{} = buffer, what) do
    cond do
      ArrayBuffer.resizable?(buffer) -> resizable!(what)
      ArrayBuffer.detached?(buffer) -> <<>>
      true -> :binary.copy(buffer.data)
    end
  end

  def bytes!(%Uint8Array{buffer: buffer} = view, what) do
    cond do
      ArrayBuffer.resizable?(buffer) -> resizable!(what)
      ArrayBuffer.detached?(buffer) -> <<>>
      true -> :binary.copy(to_string(view))
    end
  end

  def bytes!(_value, what) do
    raise TypeError, "#{what} must be a binary, a Web.ArrayBuffer, or a Web.Uint8Array."
  end

  defp resizable!(what) do
    raise TypeError, "#{what} cannot be a resizable Web.ArrayBuffer, or a view of one."
  end

  @doc """
  Calls `function` of the module of the registered algorithm `name` with
  `arguments`: the steps of the operation for that algorithm.
  """
  @spec call(String.t(), atom(), list()) :: term()
  def call(name, function, arguments), do: apply(Map.fetch!(@modules, name), function, arguments)

  @doc "True when the registered algorithm `name` supports `operation`."
  @spec supports?(String.t(), String.t()) :: boolean()
  def supports?(name, operation) do
    Map.has_key?(Map.fetch!(names(), operation), String.upcase(name, :ascii))
  end

  @doc """
  The steps "check support for an algorithm" of the Modern Algorithms in
  the Web Cryptography API: true when the library can do `operation` with
  `algorithm`. `length` is the length of "deriveBits", or `nil`.
  """
  @spec check_support(String.t(), term(), non_neg_integer() | nil) :: boolean()
  def check_support(operation, algorithm, length)
      when operation in ["encapsulateKey", "encapsulateBits"],
      do: check_support("encapsulate", algorithm, length)

  def check_support(operation, algorithm, length)
      when operation in ["decapsulateKey", "decapsulateBits"],
      do: check_support("decapsulate", algorithm, length)

  def check_support("getPublicKey", algorithm, _length) do
    case normalize("exportKey", algorithm) do
      {:ok, %{name: name}} -> supports?(name, "get public key")
      {:error, _error} -> false
    end
  end

  def check_support(operation, algorithm, length) do
    case normalize(operation, algorithm) do
      {:ok, normalized} -> determine_support(operation, normalized, length)
      {:error, _error} when operation == "wrapKey" -> check_support("encrypt", algorithm, nil)
      {:error, _error} when operation == "unwrapKey" -> check_support("decrypt", algorithm, nil)
      {:error, _error} -> false
    end
  end

  # The steps "determine support from operation steps": the steps of the
  # operation before the first step that needs a key or data. These are
  # the checks of the parameters, `check!/3` of the module of the
  # algorithm, which the operation also runs. The usages of "generateKey"
  # and "importKey" are the empty list: their check cannot fail.
  defp determine_support(operation, normalized, length) do
    call(normalized.name, :check!, [operation, normalized, length])
    true
  rescue
    _error in [TypeError, DOMException] -> false
  end
end
