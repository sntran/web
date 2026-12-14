defmodule Web.Internal.Crypto.Digest do
  @moduledoc false

  # The digest algorithms of the Web Cryptography API: SHA-1, SHA-256,
  # SHA-384, and SHA-512, and SHA3-256, SHA3-384, and SHA3-512 of the
  # Modern Algorithms in the Web Cryptography API, with `:crypto.hash/2`.

  alias Web.Internal.Crypto

  def digest(%{name: name}, data), do: :crypto.hash(Crypto.hash_type(name), data)
end
