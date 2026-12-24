defmodule Web.Internal.Brotli.Dictionary do
  @moduledoc false

  # The static dictionary of brotli and its word transformations: RFC 7932,
  # section 8, appendix A, and appendix B.
  #
  # The bytes of the dictionary come from `dictionary.txt`, which this module
  # reads when it compiles. The bytes are one binary: a word is a part of
  # it.

  import Bitwise

  @data_file Path.join(__DIR__, "dictionary.txt")
  @external_resource @data_file

  @bytes @data_file
         |> File.read!()
         |> String.split("\n", trim: true)
         |> Enum.reject(&String.starts_with?(&1, "#"))
         |> Enum.join()
         |> Base.decode16!(case: :lower)

  # NDBITS of appendix A: the number of words of each length is
  # `1 <<< NDBITS[length]`, for a length from 4 to 24.
  @ndbits {0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5}

  # DOFFSET of section 8: the offset of the first word of each length.
  @doffset 0..24
           |> Enum.map_reduce(0, fn length, offset ->
             words = if length < 4, do: 0, else: 1 <<< elem(@ndbits, length)
             {offset, offset + length * words}
           end)
           |> elem(0)
           |> List.to_tuple()

  # The 121 transforms of appendix B: the prefix, the elementary transform,
  # and the suffix.
  @transforms {
    {"", :identity, ""},
    {"", :identity, " "},
    {" ", :identity, " "},
    {"", {:omit_first, 1}, ""},
    {"", :ferment_first, " "},
    {"", :identity, " the "},
    {" ", :identity, ""},
    {"s ", :identity, " "},
    {"", :identity, " of "},
    {"", :ferment_first, ""},
    {"", :identity, " and "},
    {"", {:omit_first, 2}, ""},
    {"", {:omit_last, 1}, ""},
    {", ", :identity, " "},
    {"", :identity, ", "},
    {" ", :ferment_first, " "},
    {"", :identity, " in "},
    {"", :identity, " to "},
    {"e ", :identity, " "},
    {"", :identity, "\""},
    {"", :identity, "."},
    {"", :identity, "\">"},
    {"", :identity, "\n"},
    {"", {:omit_last, 3}, ""},
    {"", :identity, "]"},
    {"", :identity, " for "},
    {"", {:omit_first, 3}, ""},
    {"", {:omit_last, 2}, ""},
    {"", :identity, " a "},
    {"", :identity, " that "},
    {" ", :ferment_first, ""},
    {"", :identity, ". "},
    {".", :identity, ""},
    {" ", :identity, ", "},
    {"", {:omit_first, 4}, ""},
    {"", :identity, " with "},
    {"", :identity, "'"},
    {"", :identity, " from "},
    {"", :identity, " by "},
    {"", {:omit_first, 5}, ""},
    {"", {:omit_first, 6}, ""},
    {" the ", :identity, ""},
    {"", {:omit_last, 4}, ""},
    {"", :identity, ". The "},
    {"", :ferment_all, ""},
    {"", :identity, " on "},
    {"", :identity, " as "},
    {"", :identity, " is "},
    {"", {:omit_last, 7}, ""},
    {"", {:omit_last, 1}, "ing "},
    {"", :identity, "\n\t"},
    {"", :identity, ":"},
    {" ", :identity, ". "},
    {"", :identity, "ed "},
    {"", {:omit_first, 9}, ""},
    {"", {:omit_first, 7}, ""},
    {"", {:omit_last, 6}, ""},
    {"", :identity, "("},
    {"", :ferment_first, ", "},
    {"", {:omit_last, 8}, ""},
    {"", :identity, " at "},
    {"", :identity, "ly "},
    {" the ", :identity, " of "},
    {"", {:omit_last, 5}, ""},
    {"", {:omit_last, 9}, ""},
    {" ", :ferment_first, ", "},
    {"", :ferment_first, "\""},
    {".", :identity, "("},
    {"", :ferment_all, " "},
    {"", :ferment_first, "\">"},
    {"", :identity, "=\""},
    {" ", :identity, "."},
    {".com/", :identity, ""},
    {" the ", :identity, " of the "},
    {"", :ferment_first, "'"},
    {"", :identity, ". This "},
    {"", :identity, ","},
    {".", :identity, " "},
    {"", :ferment_first, "("},
    {"", :ferment_first, "."},
    {"", :identity, " not "},
    {" ", :identity, "=\""},
    {"", :identity, "er "},
    {" ", :ferment_all, " "},
    {"", :identity, "al "},
    {" ", :ferment_all, ""},
    {"", :identity, "='"},
    {"", :ferment_all, "\""},
    {"", :ferment_first, ". "},
    {" ", :identity, "("},
    {"", :identity, "ful "},
    {" ", :ferment_first, ". "},
    {"", :identity, "ive "},
    {"", :identity, "less "},
    {"", :ferment_all, "'"},
    {"", :identity, "est "},
    {" ", :ferment_first, "."},
    {"", :ferment_all, "\">"},
    {" ", :identity, "='"},
    {"", :ferment_first, ","},
    {"", :identity, "ize "},
    {"", :ferment_all, "."},
    {"\xC2\xA0", :identity, ""},
    {" ", :identity, ","},
    {"", :ferment_first, "=\""},
    {"", :ferment_all, "=\""},
    {"", :identity, "ous "},
    {"", :ferment_all, ", "},
    {"", :ferment_first, "='"},
    {" ", :ferment_first, ","},
    {" ", :ferment_all, "=\""},
    {" ", :ferment_all, ", "},
    {"", :ferment_all, ","},
    {"", :ferment_all, "("},
    {"", :ferment_all, ". "},
    {" ", :ferment_all, "."},
    {"", :ferment_all, "='"},
    {" ", :ferment_all, ". "},
    {" ", :ferment_first, "=\""},
    {" ", :ferment_all, "='"},
    {" ", :ferment_first, "='"}
  }

  @doc "The bytes of the dictionary: the array DICT of appendix A."
  @spec bytes() :: binary()
  def bytes, do: @bytes

  @doc """
  The transforms of appendix B, as a list of `{prefix, transform, suffix}`.
  """
  @spec transforms() :: [{binary(), atom() | {atom(), pos_integer()}, binary()}]
  def transforms, do: Tuple.to_list(@transforms)

  @doc """
  The word of the dictionary for a copy length and a word identifier, as
  section 8 specifies. Returns `:error` for a length out of the range 4 to
  24, or a transform identifier larger than 120.
  """
  @spec word(non_neg_integer(), non_neg_integer()) :: binary() | :error
  def word(length, word_id) when length >= 4 and length <= 24 do
    bits = elem(@ndbits, length)
    transform_id = word_id >>> bits

    if transform_id < tuple_size(@transforms) do
      index = word_id &&& (1 <<< bits) - 1
      base = binary_part(@bytes, elem(@doffset, length) + index * length, length)
      {prefix, transform, suffix} = elem(@transforms, transform_id)
      <<prefix::binary, apply_transform(transform, base)::binary, suffix::binary>>
    else
      :error
    end
  end

  def word(_length, _word_id), do: :error

  # The index of the words for the encoder: a hash table of the first 4 bytes
  # of each word. An entry has 16 bits: the length of the word (5 bits), and
  # its index (11 bits). The entries of a hash are together, and `@heads` has
  # the number of the first entry of each hash.
  @hash_bits 13
  @hash_factor 0x2F0A_3C5B

  entries =
    for length <- 4..24, index <- 0..((1 <<< elem(@ndbits, length)) - 1) do
      <<key::32-little, _rest::binary>> =
        binary_part(@bytes, elem(@doffset, length) + index * length, length)

      {(key * @hash_factor &&& 0xFFFF_FFFF) >>> (32 - @hash_bits), length, index}
    end

  sorted = Enum.sort(entries)
  counts = Enum.frequencies_by(sorted, &elem(&1, 0))

  @entries for {_hash, length, index} <- sorted, into: <<>>, do: <<length::5, index::11>>
  @heads 0..(1 <<< @hash_bits)
         |> Enum.scan(0, fn hash, sum -> sum + Map.get(counts, hash - 1, 0) end)
         |> then(&for head <- &1, into: <<>>, do: <<head::16>>)

  # The transforms that cut 0 to 9 bytes at the end of a word.
  @cuts for cut <- 0..9,
            transform = if(cut == 0, do: :identity, else: {:omit_last, cut}),
            do: Enum.find_index(Tuple.to_list(@transforms), &(&1 == {"", transform, ""}))
  @cut_transforms List.to_tuple(@cuts)

  @doc """
  The words for the bytes of `buffer` from `position` to `stop`, for an
  encoder. Each one is `{matched, length, word_id}`: the first `matched` bytes
  are the word of `word(length, word_id)`. The words are the words of the
  dictionary with 0 to 9 bytes cut at the end, as in the reference encoder at
  its medium levels. `key` is the first 4 bytes, as a little-endian integer.
  """
  @spec matches(binary(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          [{pos_integer(), pos_integer(), non_neg_integer()}]
  def matches(buffer, position, stop, key) do
    skip = 2 * ((key * @hash_factor &&& 0xFFFF_FFFF) >>> (32 - @hash_bits))
    <<_skip::binary-size(^skip), first::16, next::16, _rest::binary>> = @heads
    matches(first, next, buffer, position, stop - position, [])
  end

  defp matches(next, next, _buffer, _position, _size, acc), do: acc

  defp matches(entry, next, buffer, position, size, acc) do
    skip = 2 * entry
    <<_skip::binary-size(^skip), length::5, index::11, _rest::binary>> = @entries
    word = binary_part(@bytes, elem(@doffset, length) + index * length, length)
    data = binary_part(buffer, position, min(length, size))
    matched = :binary.longest_common_prefix([word, data])

    acc =
      if matched >= 4 and length - matched <= 9 do
        transform_id = elem(@cut_transforms, length - matched)
        [{matched, length, (transform_id <<< elem(@ndbits, length)) + index} | acc]
      else
        acc
      end

    matches(entry + 1, next, buffer, position, size, acc)
  end

  defp apply_transform(:identity, word), do: word
  defp apply_transform(:ferment_first, word), do: ferment(word, <<>>, :first)
  defp apply_transform(:ferment_all, word), do: ferment(word, <<>>, :all)

  defp apply_transform({:omit_first, count}, word) when byte_size(word) < count, do: <<>>

  defp apply_transform({:omit_first, count}, word),
    do: binary_part(word, count, byte_size(word) - count)

  defp apply_transform({:omit_last, count}, word) when byte_size(word) < count, do: <<>>

  defp apply_transform({:omit_last, count}, word),
    do: binary_part(word, 0, byte_size(word) - count)

  # The function `Ferment` of section 8. A byte below 192 is ASCII: a letter
  # becomes upper case. A byte below 224 starts a sequence of two bytes, and
  # the second byte changes. A larger byte starts a sequence of three bytes,
  # and the third byte changes. A sequence that the word cuts does not
  # change.
  defp ferment(<<>>, acc, _scope), do: acc

  defp ferment(<<byte, rest::binary>>, acc, scope) when byte < 192 do
    byte = if byte >= ?a and byte <= ?z, do: bxor(byte, 32), else: byte
    continue(rest, <<acc::binary, byte>>, scope)
  end

  defp ferment(<<byte, next, rest::binary>>, acc, scope) when byte < 224,
    do: continue(rest, <<acc::binary, byte, bxor(next, 32)>>, scope)

  defp ferment(<<byte, second, third, rest::binary>>, acc, scope) when byte >= 224,
    do: continue(rest, <<acc::binary, byte, second, bxor(third, 5)>>, scope)

  defp ferment(rest, acc, _scope), do: acc <> rest

  defp continue(rest, acc, :first), do: acc <> rest
  defp continue(rest, acc, :all), do: ferment(rest, acc, :all)
end
