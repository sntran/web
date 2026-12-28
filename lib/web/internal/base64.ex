defmodule Web.Internal.Base64 do
  @moduledoc false

  # The steps FromBase64 and FromHex of ECMAScript 2026 (the proposal
  # "Uint8Array to/from base64"), for a binary.
  #
  # A string of JavaScript has UTF-16 code units, and a string of Elixir
  # has UTF-8 bytes. Each character before the position `read` is ASCII,
  # thus `read` is a count of bytes and a count of code units.
  #
  # FromBase64 reads one character at a time. This module decodes each run
  # of full chunks with `Base`, and reads one character at a time only at
  # whitespace, at padding, at the end of the string, and near the maximum
  # length. The result is the same: a property test compares this module
  # with the steps of the proposal.

  import Bitwise

  @type alphabet :: :base64 | :base64url
  @type handling :: :loose | :strict | :stop_before_partial
  @type result :: {:ok, non_neg_integer(), iodata()} | :error

  # The characters that stop a run of full chunks: ASCII whitespace and
  # the padding.
  @special ["=", " ", "\t", "\n", "\f", "\r"]
  @whitespace [" ", "\t", "\n", "\f", "\r"]

  defguardp is_whitespace(char) when char in [?\s, ?\t, ?\n, ?\f, ?\r]

  @doc """
  Decodes all of `string`, as `Uint8Array.fromBase64()`. Returns the
  bytes, or `:error` for a `SyntaxError`.
  """
  @spec decode(binary(), alphabet(), handling()) :: {:ok, binary()} | :error
  def decode(string, alphabet, handling) do
    # Most input has no whitespace: `Base` decodes it in one call.
    case decode_runs(string, alphabet) do
      {:ok, bytes} ->
        last_chunk(string, bytes, alphabet, handling)

      :error ->
        # The whitespace changes only `read`, and this caller does not
        # read it: the steps read the string with no whitespace.
        stripped = :binary.replace(string, @whitespace, "", [:global])

        case from_base64(stripped, alphabet, handling, :infinity) do
          {:ok, _read, bytes} -> {:ok, IO.iodata_to_binary(bytes)}
          :error -> :error
        end
    end
  end

  # `Base` accepts a last chunk of 2 or 3 characters, with or with no
  # padding, and ignores its extra bits: as "loose" does.
  defp last_chunk(_string, bytes, _alphabet, :loose), do: {:ok, bytes}

  defp last_chunk(string, bytes, alphabet, handling) do
    size = byte_size(string)
    padding = padding(string, size)

    case {rem(size - padding, 4), padding} do
      {0, _padding} -> {:ok, bytes}
      {count, 0} -> unpadded(bytes, count, handling)
      {count, _padding} -> padded_bits(bytes, string, size - padding, count, alphabet, handling)
    end
  end

  defp padding(string, size) do
    cond do
      size >= 2 and binary_part(string, size - 2, 2) == "==" -> 2
      size >= 1 and binary_part(string, size - 1, 1) == "=" -> 1
      true -> 0
    end
  end

  # A last chunk of `count` characters with no padding.
  defp unpadded(_bytes, _count, :strict), do: :error

  defp unpadded(bytes, count, :stop_before_partial),
    do: {:ok, binary_part(bytes, 0, byte_size(bytes) - (count - 1))}

  # A last chunk of `count` characters and padding, before `size`.
  defp padded_bits(bytes, string, size, count, alphabet, :strict) do
    last = sextet(:binary.at(string, size - 1), alphabet)
    if extra_bits(last, count) == 0, do: {:ok, bytes}, else: :error
  end

  defp padded_bits(bytes, _string, _size, _count, _alphabet, :stop_before_partial),
    do: {:ok, bytes}

  # The bits of the last character that do not go into a byte.
  defp extra_bits(value, 2), do: band(value, 0xF)
  defp extra_bits(value, 3), do: band(value, 0x3)

  @doc """
  The steps FromBase64(string, alphabet, lastChunkHandling, maxLength).
  Returns `{:ok, read, bytes}`, or `:error` for a `SyntaxError`.
  """
  @spec from_base64(binary(), alphabet(), handling(), non_neg_integer() | :infinity) :: result()
  def from_base64(_string, _alphabet, _handling, 0), do: {:ok, 0, []}

  def from_base64(string, alphabet, handling, max_length) do
    special = :binary.compile_pattern(@special)
    run(string, 0, 0, [], 0, {alphabet, handling, max_length, byte_size(string), special})
  end

  # At the start of a chunk: decodes the full chunks before the next
  # whitespace or padding with one call of `Base`. A run that does not
  # decode has a character that is not in the alphabet: the steps also
  # stop with an error there, because the run fits in the maximum length.
  defp run(rest, index, read, acc, written, context) do
    {_alphabet, _handling, max_length, _length, special} = context

    limit =
      case :binary.match(rest, special) do
        {position, 1} -> position
        :nomatch -> byte_size(rest)
      end

    case min(div(limit, 4), room(max_length, written)) do
      0 -> step(rest, index, read, acc, written, 0, 0, context)
      chunks -> run_chunks(rest, index, acc, written, chunks, context)
    end
  end

  defp run_chunks(rest, index, acc, written, chunks, context) do
    {alphabet, _handling, max_length, _length, _special} = context
    size = 4 * chunks
    <<part::binary-size(^size), rest::binary>> = rest

    with {:ok, bytes} <- decode_runs(part, alphabet) do
      index = index + size
      written = written + 3 * chunks
      acc = [acc | bytes]

      if written == max_length,
        do: {:ok, index, acc},
        else: step(rest, index, index, acc, written, 0, 0, context)
    end
  end

  # The number of full chunks that fit in the maximum length.
  defp room(:infinity, _written), do: :infinity
  defp room(max_length, written), do: div(max_length - written, 3)

  # One character, as one turn of the loop of FromBase64. `chunk` has the
  # value of `count` characters, 6 bits for each one.
  defp step(<<char, rest::binary>>, index, read, acc, written, chunk, count, context)
       when is_whitespace(char) do
    if count == 0,
      do: run(rest, index + 1, read, acc, written, context),
      else: step(rest, index + 1, read, acc, written, chunk, count, context)
  end

  defp step(<<>>, _index, read, acc, _written, chunk, count, context) do
    {_alphabet, handling, _max_length, length, _special} = context

    cond do
      count == 0 -> {:ok, length, acc}
      handling == :stop_before_partial -> {:ok, read, acc}
      handling == :loose and count > 1 -> {:ok, length, [acc | partial(chunk, count)]}
      true -> :error
    end
  end

  defp step(<<?=, rest::binary>>, _index, read, acc, _written, chunk, count, context)
       when count >= 2 do
    {_alphabet, handling, _max_length, length, _special} = context

    case {count, skip(rest)} do
      {2, <<>>} when handling == :stop_before_partial -> {:ok, read, acc}
      {2, <<?=, rest::binary>>} -> padded(skip(rest), chunk, count, acc, handling, length)
      {3, rest} -> padded(rest, chunk, count, acc, handling, length)
      {2, _rest} -> :error
    end
  end

  defp step(<<?=, _rest::binary>>, _index, _read, _acc, _written, _chunk, _count, _context) do
    :error
  end

  defp step(<<char, rest::binary>>, index, read, acc, written, chunk, count, context) do
    {alphabet, _handling, max_length, _length, _special} = context

    case sextet(char, alphabet) do
      :error ->
        :error

      value ->
        if full?(max_length, written, count) do
          {:ok, read, acc}
        else
          chunk = bor(chunk <<< 6, value)
          next(rest, index + 1, read, acc, written, chunk, count + 1, context)
        end
    end
  end

  defp next(rest, index, _read, acc, written, chunk, 4, context) do
    {_alphabet, _handling, max_length, _length, _special} = context
    acc = [acc | <<chunk::24>>]
    written = written + 3

    if written == max_length,
      do: {:ok, index, acc},
      else: run(rest, index, index, acc, written, context)
  end

  defp next(rest, index, read, acc, written, chunk, count, context) do
    step(rest, index, read, acc, written, chunk, count, context)
  end

  # The steps stop before a chunk whose bytes do not fit.
  defp full?(:infinity, _written, _count), do: false
  defp full?(max_length, written, 2), do: max_length - written == 1
  defp full?(max_length, written, 3), do: max_length - written == 2
  defp full?(_max_length, _written, _count), do: false

  # After the padding, only whitespace can come.
  defp padded(<<>>, chunk, count, acc, handling, length) do
    if handling == :strict and extra_bits(chunk, count) != 0,
      do: :error,
      else: {:ok, length, [acc | partial(chunk, count)]}
  end

  defp padded(_rest, _chunk, _count, _acc, _handling, _length), do: :error

  # The bytes of a last chunk of 2 or 3 characters.
  defp partial(chunk, 2), do: <<chunk >>> 4>>
  defp partial(chunk, 3), do: <<chunk >>> 2::16>>

  defp skip(<<char, rest::binary>>) when is_whitespace(char), do: skip(rest)
  defp skip(rest), do: rest

  defp decode_runs(part, :base64), do: Base.decode64(part, padding: false)
  defp decode_runs(part, :base64url), do: Base.url_decode64(part, padding: false)

  defp sextet(char, _alphabet) when char in ?A..?Z, do: char - ?A
  defp sextet(char, _alphabet) when char in ?a..?z, do: char - ?a + 26
  defp sextet(char, _alphabet) when char in ?0..?9, do: char - ?0 + 52
  defp sextet(?+, :base64), do: 62
  defp sextet(?/, :base64), do: 63
  defp sextet(?-, :base64url), do: 62
  defp sextet(?_, :base64url), do: 63
  defp sextet(_char, _alphabet), do: :error

  @doc """
  The steps FromHex(string, maxLength). Returns `{:ok, read, bytes}`, or
  `:error` for a `SyntaxError`.
  """
  @spec from_hex(binary(), non_neg_integer() | :infinity) ::
          {:ok, non_neg_integer(), binary()} | :error
  def from_hex(string, max_length) do
    size = byte_size(string)

    if max_length == :infinity or 2 * max_length >= size do
      decode_hex(string, size)
    else
      # The steps read only the start, but the length of all the string
      # must be even.
      read = 2 * max_length
      <<head::binary-size(^read), rest::binary>> = string
      if odd_units?(rest), do: :error, else: decode_hex(head, read)
    end
  end

  defp decode_hex(string, read) do
    {:ok, read, :binary.decode_hex(string)}
  rescue
    # An odd length, or a character that is not a hex digit.
    ArgumentError -> :error
  end

  # The count of UTF-16 code units of a UTF-8 binary is the count of its
  # bytes, less the continuation bytes, plus one for each sequence of four
  # bytes. Six ASCII bytes go in one step, as two small integers of the VM.
  defp odd_units?(binary), do: rem(units(binary, 0), 2) == 1

  defp units(<<a::24, b::24, rest::binary>>, count) when band(bor(a, b), 0x808080) == 0,
    do: units(rest, count + 6)

  defp units(<<byte, rest::binary>>, count) when byte < 0x80, do: units(rest, count + 1)
  defp units(<<byte, rest::binary>>, count) when byte < 0xC0, do: units(rest, count)
  defp units(<<byte, rest::binary>>, count) when byte >= 0xF0, do: units(rest, count + 2)
  defp units(<<_byte, rest::binary>>, count), do: units(rest, count + 1)
  defp units(<<>>, count), do: count
end
