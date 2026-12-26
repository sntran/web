defmodule Web.Internal.Crypto.Digest do
  @moduledoc false

  # The digest algorithms of the Web Cryptography API: SHA-1, SHA-256,
  # SHA-384, and SHA-512, and SHA3-256, SHA3-384, and SHA3-512 of the
  # Modern Algorithms in the Web Cryptography API, with `:crypto.hash/2`.

  alias Web.Internal.Crypto

  # A digest has no parameter to check: see
  # `Web.Internal.Crypto.Algorithm.check_support/3`.
  def check!(_operation, _algorithm, _length), do: :ok

  def digest(%{name: name}, data), do: :crypto.hash(Crypto.hash_type(name), data)
end
