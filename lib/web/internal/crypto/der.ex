defmodule Web.Internal.Crypto.DER do
  @moduledoc false

  # A strict reader and a writer of the Distinguished Encoding Rules (DER,
  # ITU-T X.690) for the structures of the keys: `SubjectPublicKeyInfo`
  # (RFC 5280), `PrivateKeyInfo` and `OneAsymmetricKey` (RFC 5208 and RFC
  # 5958), `RSAPublicKey` and `RSAPrivateKey` (RFC 8017), and
  # `ECPrivateKey` (RFC 5915).
  #
  # The reader refuses each encoding that DER does not allow: a long form
  # of a length that the short form can give, a length with zero bytes at
  # its start, an integer with a byte at its start that is not necessary,
  # and bytes after the end of an element. Each function returns `:error`
  # for such an encoding: the caller gives the `DataError` of the Standard.

  import Bitwise

  @sequence 0x30
  @integer 0x02
  @bit_string 0x03
  @octet_string 0x04
  @null 0x05
  @oid 0x06

  # ---------------------------------------------------------------------------
  # The reader
  # ---------------------------------------------------------------------------

  @doc "The tag and the content of the one element of `bytes`, with no bytes after it."
  @spec single(binary()) :: {:ok, byte(), binary()} | :error
  def single(bytes) when is_binary(bytes) do
    case read(bytes) do
      {:ok, tag, content, <<>>} -> {:ok, tag, content}
      _other -> :error
    end
  end

  @doc "The elements of the content of a constructed element, as pairs of a tag and a content."
  @spec elements(binary()) :: {:ok, [{byte(), binary()}]} | :error
  def elements(content), do: elements(content, [])

  defp elements(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp elements(content, acc) do
    case read(content) do
      {:ok, tag, value, rest} -> elements(rest, [{tag, value} | acc])
      :error -> :error
    end
  end

  @doc "The elements of the one `SEQUENCE` of `bytes`."
  @spec sequence(binary()) :: {:ok, [{byte(), binary()}]} | :error
  def sequence(bytes) do
    case single(bytes) do
      {:ok, @sequence, content} -> elements(content)
      _other -> :error
    end
  end

  # One element: a tag of one byte, a length, and the content.
  defp read(<<tag, rest::binary>>) when (tag &&& 0x1F) != 0x1F do
    with {:ok, length, rest} <- read_length(rest),
         <<content::binary-size(^length), rest::binary>> <- rest do
      {:ok, tag, content, rest}
    else
      _other -> :error
    end
  end

  defp read(_bytes), do: :error

  defp read_length(<<0::1, length::7, rest::binary>>), do: {:ok, length, rest}

  defp read_length(<<1::1, count::7, rest::binary>>) when count in 1..4 do
    size = count * 8

    case rest do
      # The shortest form: the long form only for 128 or more, and no zero
      # byte at the start.
      <<length::size(^size), rest::binary>> when length >= 128 and length >>> (size - 8) != 0 ->
        {:ok, length, rest}

      _other ->
        :error
    end
  end

  defp read_length(_bytes), do: :error

  @doc "The value of the content of a non-negative `INTEGER`."
  @spec integer(binary()) :: {:ok, non_neg_integer()} | :error
  def integer(<<0, next, _rest::binary>>) when next < 0x80, do: :error
  def integer(<<first, _rest::binary>>) when first >= 0x80, do: :error

  def integer(<<_first, _rest::binary>> = content),
    do: {:ok, :binary.decode_unsigned(content)}

  def integer(_content), do: :error

  @doc "The bytes of the content of a `BIT STRING` with no unused bits."
  @spec bit_string(binary()) :: {:ok, binary()} | :error
  def bit_string(<<0, bytes::binary>>), do: {:ok, bytes}
  def bit_string(_content), do: :error

  # The longest content of an `OBJECT IDENTIFIER` that the reader decodes.
  # Each object identifier of the library has at most 11 bytes, thus a
  # longer content cannot match. The decode of an arc of many bytes makes
  # a large integer, and each shift of the decode copies it: the work grows
  # as the square of the size. With this limit, the work has a limit.
  @max_oid 128

  @doc """
  The arcs of the content of an `OBJECT IDENTIFIER`. A content of more than
  128 bytes is an error.
  """
  @spec oid(binary()) :: {:ok, tuple()} | :error
  def oid(content) when byte_size(content) in 1..@max_oid do
    case arcs(content, 0, []) do
      {:ok, [first | rest]} ->
        {:ok, List.to_tuple(first_arcs(first) ++ rest)}

      :error ->
        :error
    end
  end

  def oid(_content), do: :error

  defp first_arcs(value) when value < 40, do: [0, value]
  defp first_arcs(value) when value < 80, do: [1, value - 40]
  defp first_arcs(value), do: [2, value - 80]

  # A value starts with no byte 0x80: the shortest form.
  defp arcs(<<0x80, _rest::binary>>, 0, _acc), do: :error

  defp arcs(<<1::1, bits::7, rest::binary>>, value, acc) when rest != <<>>,
    do: arcs(rest, value <<< 7 ||| bits, acc)

  defp arcs(<<0::1, bits::7, rest::binary>>, value, acc),
    do: arcs(rest, 0, [value <<< 7 ||| bits | acc])

  defp arcs(<<>>, 0, acc), do: {:ok, Enum.reverse(acc)}
  defp arcs(_content, _value, _acc), do: :error

  @doc """
  The algorithm identifier of a `SEQUENCE { OBJECT IDENTIFIER, parameters }`:
  the arcs, and the parameters as `:absent`, `:null`, or `{tag, content}`.
  """
  @spec algorithm(byte(), binary()) :: {:ok, tuple(), term()} | :error
  def algorithm(@sequence, content) do
    case elements(content) do
      {:ok, [{@oid, oid}]} -> with {:ok, arcs} <- oid(oid), do: {:ok, arcs, :absent}
      {:ok, [{@oid, oid}, {@null, <<>>}]} -> with {:ok, arcs} <- oid(oid), do: {:ok, arcs, :null}
      {:ok, [{@oid, oid}, params]} -> with {:ok, arcs} <- oid(oid), do: {:ok, arcs, params}
      _other -> :error
    end
  end

  def algorithm(_tag, _content), do: :error

  @doc """
  Reads a `SubjectPublicKeyInfo`: the algorithm identifier and the bytes of
  the public key.
  """
  @spec spki(binary()) :: {:ok, tuple(), term(), binary()} | :error
  def spki(bytes) do
    with {:ok, [{tag, algorithm}, {@bit_string, key}]} <- sequence(bytes),
         {:ok, arcs, params} <- algorithm(tag, algorithm),
         {:ok, key} <- bit_string(key) do
      {:ok, arcs, params, key}
    else
      _other -> :error
    end
  end

  @doc """
  Reads a `PrivateKeyInfo` (version 0) or a `OneAsymmetricKey` (version 1):
  the algorithm identifier and the bytes of the private key. The
  attributes and the public key of a `OneAsymmetricKey` can be present.
  """
  @spec pkcs8(binary()) :: {:ok, tuple(), term(), binary()} | :error
  def pkcs8(bytes) do
    with {:ok, [{@integer, version}, {tag, algorithm}, {@octet_string, key} | rest]} <-
           sequence(bytes),
         {:ok, version} when version in [0, 1] <- integer(version),
         true <- optional_fields?(rest, version),
         {:ok, arcs, params} <- algorithm(tag, algorithm) do
      {:ok, arcs, params, key}
    else
      _other -> :error
    end
  end

  # `[0] IMPLICIT Attributes`, then, in version 1 only, `[1] IMPLICIT
  # BIT STRING`.
  defp optional_fields?([], _version), do: true
  defp optional_fields?([{0xA0, _attributes} | rest], version), do: public_field?(rest, version)
  defp optional_fields?(rest, version), do: public_field?(rest, version)

  defp public_field?([], _version), do: true
  defp public_field?([{0x81, _key}], 1), do: true
  defp public_field?(_rest, _version), do: false

  # ---------------------------------------------------------------------------
  # The writer
  # ---------------------------------------------------------------------------

  @doc "An element with `tag` and `content`."
  @spec element(byte(), iodata()) :: binary()
  def element(tag, content) do
    content = IO.iodata_to_binary(content)
    <<tag, encode_length(byte_size(content))::binary, content::binary>>
  end

  defp encode_length(length) when length < 128, do: <<length>>

  defp encode_length(length) do
    bytes = :binary.encode_unsigned(length)
    <<0x80 ||| byte_size(bytes), bytes::binary>>
  end

  @doc "A `SEQUENCE` of encoded elements."
  @spec sequence_of([binary()]) :: binary()
  def sequence_of(items), do: element(@sequence, items)

  @doc "A non-negative `INTEGER`."
  @spec encode_integer(non_neg_integer()) :: binary()
  def encode_integer(value) when is_integer(value) and value >= 0 do
    bytes = :binary.encode_unsigned(value)

    bytes =
      case bytes do
        <<first, _rest::binary>> when first >= 0x80 -> <<0, bytes::binary>>
        _other -> bytes
      end

    element(@integer, bytes)
  end

  @doc "A `BIT STRING` with no unused bits."
  @spec encode_bit_string(binary()) :: binary()
  def encode_bit_string(bytes), do: element(@bit_string, [0, bytes])

  @doc "An `OCTET STRING`."
  @spec encode_octet_string(binary()) :: binary()
  def encode_octet_string(bytes), do: element(@octet_string, bytes)

  @doc "A `NULL`."
  @spec encode_null() :: binary()
  def encode_null, do: element(@null, <<>>)

  @doc "An `OBJECT IDENTIFIER`."
  @spec encode_oid(tuple()) :: binary()
  def encode_oid(arcs) do
    [first, second | rest] = Tuple.to_list(arcs)
    element(@oid, Enum.map([first * 40 + second | rest], &encode_arc/1))
  end

  defp encode_arc(value) when value < 128, do: <<value>>

  defp encode_arc(value) do
    {last, high} = {value &&& 0x7F, value >>> 7}
    encode_high(high, [<<last>>])
  end

  defp encode_high(0, acc), do: acc

  defp encode_high(value, acc),
    do: encode_high(value >>> 7, [<<0x80 ||| (value &&& 0x7F)>> | acc])

  @doc "A `SubjectPublicKeyInfo`."
  @spec encode_spki(tuple(), binary() | nil, binary()) :: binary()
  def encode_spki(arcs, params, key) do
    sequence_of([algorithm_identifier(arcs, params), encode_bit_string(key)])
  end

  @doc "A `PrivateKeyInfo` of version 0."
  @spec encode_pkcs8(tuple(), binary() | nil, binary()) :: binary()
  def encode_pkcs8(arcs, params, key) do
    sequence_of([
      encode_integer(0),
      algorithm_identifier(arcs, params),
      encode_octet_string(key)
    ])
  end

  defp algorithm_identifier(arcs, nil), do: sequence_of([encode_oid(arcs)])
  defp algorithm_identifier(arcs, params), do: sequence_of([encode_oid(arcs), params])
end
