defmodule Web.Dispatcher.HTTP.HPACK.Huffman do
  @moduledoc false

  # The Huffman code of HPACK (RFC 7541, section 5.2 and Appendix B) for
  # the string literals of a header block.
  #
  # The decoder is a state machine that takes 4 bits at a time. A state
  # is a node of the tree of the code: the bits of a symbol that is not
  # complete. For each state and each value of 4 bits, a table gives the
  # next state and the symbol that the bits complete: one at most, because
  # the shortest code has 5 bits. The table has 257 states: the 256 nodes
  # of the tree, and the state of an error, which no input leaves. The
  # compiler makes the table from the list of the codes.
  #
  # The end of a string (RFC 7541, section 5.2): the bits after the last
  # symbol are the most significant bits of the code of EOS, which are all
  # 1, and 7 bits at most. A padding of more bits, a padding with a bit 0,
  # and the symbol EOS in the string are errors.

  import Bitwise

  # The code and the number of bits of each symbol, from 0 to 255, and of
  # EOS (256): the table of RFC 7541, Appendix B.
  @codes [
    {0x1FF8, 13},
    {0x7FFFD8, 23},
    {0xFFFFFE2, 28},
    {0xFFFFFE3, 28},
    {0xFFFFFE4, 28},
    {0xFFFFFE5, 28},
    {0xFFFFFE6, 28},
    {0xFFFFFE7, 28},
    {0xFFFFFE8, 28},
    {0xFFFFEA, 24},
    {0x3FFFFFFC, 30},
    {0xFFFFFE9, 28},
    {0xFFFFFEA, 28},
    {0x3FFFFFFD, 30},
    {0xFFFFFEB, 28},
    {0xFFFFFEC, 28},
    {0xFFFFFED, 28},
    {0xFFFFFEE, 28},
    {0xFFFFFEF, 28},
    {0xFFFFFF0, 28},
    {0xFFFFFF1, 28},
    {0xFFFFFF2, 28},
    {0x3FFFFFFE, 30},
    {0xFFFFFF3, 28},
    {0xFFFFFF4, 28},
    {0xFFFFFF5, 28},
    {0xFFFFFF6, 28},
    {0xFFFFFF7, 28},
    {0xFFFFFF8, 28},
    {0xFFFFFF9, 28},
    {0xFFFFFFA, 28},
    {0xFFFFFFB, 28},
    {0x14, 6},
    {0x3F8, 10},
    {0x3F9, 10},
    {0xFFA, 12},
    {0x1FF9, 13},
    {0x15, 6},
    {0xF8, 8},
    {0x7FA, 11},
    {0x3FA, 10},
    {0x3FB, 10},
    {0xF9, 8},
    {0x7FB, 11},
    {0xFA, 8},
    {0x16, 6},
    {0x17, 6},
    {0x18, 6},
    {0x0, 5},
    {0x1, 5},
    {0x2, 5},
    {0x19, 6},
    {0x1A, 6},
    {0x1B, 6},
    {0x1C, 6},
    {0x1D, 6},
    {0x1E, 6},
    {0x1F, 6},
    {0x5C, 7},
    {0xFB, 8},
    {0x7FFC, 15},
    {0x20, 6},
    {0xFFB, 12},
    {0x3FC, 10},
    {0x1FFA, 13},
    {0x21, 6},
    {0x5D, 7},
    {0x5E, 7},
    {0x5F, 7},
    {0x60, 7},
    {0x61, 7},
    {0x62, 7},
    {0x63, 7},
    {0x64, 7},
    {0x65, 7},
    {0x66, 7},
    {0x67, 7},
    {0x68, 7},
    {0x69, 7},
    {0x6A, 7},
    {0x6B, 7},
    {0x6C, 7},
    {0x6D, 7},
    {0x6E, 7},
    {0x6F, 7},
    {0x70, 7},
    {0x71, 7},
    {0x72, 7},
    {0xFC, 8},
    {0x73, 7},
    {0xFD, 8},
    {0x1FFB, 13},
    {0x7FFF0, 19},
    {0x1FFC, 13},
    {0x3FFC, 14},
    {0x22, 6},
    {0x7FFD, 15},
    {0x3, 5},
    {0x23, 6},
    {0x4, 5},
    {0x24, 6},
    {0x5, 5},
    {0x25, 6},
    {0x26, 6},
    {0x27, 6},
    {0x6, 5},
    {0x74, 7},
    {0x75, 7},
    {0x28, 6},
    {0x29, 6},
    {0x2A, 6},
    {0x7, 5},
    {0x2B, 6},
    {0x76, 7},
    {0x2C, 6},
    {0x8, 5},
    {0x9, 5},
    {0x2D, 6},
    {0x77, 7},
    {0x78, 7},
    {0x79, 7},
    {0x7A, 7},
    {0x7B, 7},
    {0x7FFE, 15},
    {0x7FC, 11},
    {0x3FFD, 14},
    {0x1FFD, 13},
    {0xFFFFFFC, 28},
    {0xFFFE6, 20},
    {0x3FFFD2, 22},
    {0xFFFE7, 20},
    {0xFFFE8, 20},
    {0x3FFFD3, 22},
    {0x3FFFD4, 22},
    {0x3FFFD5, 22},
    {0x7FFFD9, 23},
    {0x3FFFD6, 22},
    {0x7FFFDA, 23},
    {0x7FFFDB, 23},
    {0x7FFFDC, 23},
    {0x7FFFDD, 23},
    {0x7FFFDE, 23},
    {0xFFFFEB, 24},
    {0x7FFFDF, 23},
    {0xFFFFEC, 24},
    {0xFFFFED, 24},
    {0x3FFFD7, 22},
    {0x7FFFE0, 23},
    {0xFFFFEE, 24},
    {0x7FFFE1, 23},
    {0x7FFFE2, 23},
    {0x7FFFE3, 23},
    {0x7FFFE4, 23},
    {0x1FFFDC, 21},
    {0x3FFFD8, 22},
    {0x7FFFE5, 23},
    {0x3FFFD9, 22},
    {0x7FFFE6, 23},
    {0x7FFFE7, 23},
    {0xFFFFEF, 24},
    {0x3FFFDA, 22},
    {0x1FFFDD, 21},
    {0xFFFE9, 20},
    {0x3FFFDB, 22},
    {0x3FFFDC, 22},
    {0x7FFFE8, 23},
    {0x7FFFE9, 23},
    {0x1FFFDE, 21},
    {0x7FFFEA, 23},
    {0x3FFFDD, 22},
    {0x3FFFDE, 22},
    {0xFFFFF0, 24},
    {0x1FFFDF, 21},
    {0x3FFFDF, 22},
    {0x7FFFEB, 23},
    {0x7FFFEC, 23},
    {0x1FFFE0, 21},
    {0x1FFFE1, 21},
    {0x3FFFE0, 22},
    {0x1FFFE2, 21},
    {0x7FFFED, 23},
    {0x3FFFE1, 22},
    {0x7FFFEE, 23},
    {0x7FFFEF, 23},
    {0xFFFEA, 20},
    {0x3FFFE2, 22},
    {0x3FFFE3, 22},
    {0x3FFFE4, 22},
    {0x7FFFF0, 23},
    {0x3FFFE5, 22},
    {0x3FFFE6, 22},
    {0x7FFFF1, 23},
    {0x3FFFFE0, 26},
    {0x3FFFFE1, 26},
    {0xFFFEB, 20},
    {0x7FFF1, 19},
    {0x3FFFE7, 22},
    {0x7FFFF2, 23},
    {0x3FFFE8, 22},
    {0x1FFFFEC, 25},
    {0x3FFFFE2, 26},
    {0x3FFFFE3, 26},
    {0x3FFFFE4, 26},
    {0x7FFFFDE, 27},
    {0x7FFFFDF, 27},
    {0x3FFFFE5, 26},
    {0xFFFFF1, 24},
    {0x1FFFFED, 25},
    {0x7FFF2, 19},
    {0x1FFFE3, 21},
    {0x3FFFFE6, 26},
    {0x7FFFFE0, 27},
    {0x7FFFFE1, 27},
    {0x3FFFFE7, 26},
    {0x7FFFFE2, 27},
    {0xFFFFF2, 24},
    {0x1FFFE4, 21},
    {0x1FFFE5, 21},
    {0x3FFFFE8, 26},
    {0x3FFFFE9, 26},
    {0xFFFFFFD, 28},
    {0x7FFFFE3, 27},
    {0x7FFFFE4, 27},
    {0x7FFFFE5, 27},
    {0xFFFEC, 20},
    {0xFFFFF3, 24},
    {0xFFFED, 20},
    {0x1FFFE6, 21},
    {0x3FFFE9, 22},
    {0x1FFFE7, 21},
    {0x1FFFE8, 21},
    {0x7FFFF3, 23},
    {0x3FFFEA, 22},
    {0x3FFFEB, 22},
    {0x1FFFFEE, 25},
    {0x1FFFFEF, 25},
    {0xFFFFF4, 24},
    {0xFFFFF5, 24},
    {0x3FFFFEA, 26},
    {0x7FFFF4, 23},
    {0x3FFFFEB, 26},
    {0x7FFFFE6, 27},
    {0x3FFFFEC, 26},
    {0x3FFFFED, 26},
    {0x7FFFFE7, 27},
    {0x7FFFFE8, 27},
    {0x7FFFFE9, 27},
    {0x7FFFFEA, 27},
    {0x7FFFFEB, 27},
    {0xFFFFFFE, 28},
    {0x7FFFFEC, 27},
    {0x7FFFFED, 27},
    {0x7FFFFEE, 27},
    {0x7FFFFEF, 27},
    {0x7FFFFF0, 27},
    {0x3FFFFEE, 26},
    {0x3FFFFFFF, 30}
  ]

  eos = 256

  # The tree of the code: a map from a node to its two children. A child
  # is `{:node, id}` or `{:symbol, symbol}`. The root is the node 0.
  tree =
    @codes
    |> Enum.with_index()
    |> Enum.reduce(%{0 => %{}}, fn {{code, length}, symbol}, tree ->
      bits = for shift <- (length - 1)..0//-1, do: code >>> shift &&& 1

      {tree, node} =
        bits
        |> Enum.drop(-1)
        |> Enum.reduce({tree, 0}, fn bit, {tree, node} ->
          case tree[node][bit] do
            {:node, child} ->
              {tree, child}

            nil ->
              child = map_size(tree)
              {tree |> put_in([node, bit], {:node, child}) |> Map.put(child, %{}), child}
          end
        end)

      put_in(tree, [node, List.last(bits)], {:symbol, symbol})
    end)

  # The step of 4 bits from a node: the next node, and the symbol that the
  # bits complete. The symbol EOS gives `:error`.
  step = fn node, nibble ->
    Enum.reduce_while(3..0//-1, {node, nil}, fn shift, {node, symbol} ->
      case tree[node][nibble >>> shift &&& 1] do
        {:node, child} -> {:cont, {child, symbol}}
        {:symbol, ^eos} -> {:halt, :error}
        {:symbol, symbol} -> {:cont, {0, symbol}}
      end
    end)
  end

  # The state of an error.
  @failed map_size(tree)

  # An entry of the table is one integer: the next state, a flag for a
  # complete symbol, and the symbol.
  @table (for node <- 0..@failed, nibble <- 0..15 do
            case node != @failed && step.(node, nibble) do
              {next, nil} -> next <<< 9
              {next, symbol} -> next <<< 9 ||| 0x100 ||| symbol
              _error -> @failed <<< 9
            end
          end)
         |> List.to_tuple()

  # The states where a string can end: the root, and the nodes of 1 to 7
  # bits that are all 1.
  @accepting Enum.scan(1..7, 0, fn _bit, node ->
               {:node, child} = tree[node][1]
               child
             end)

  @encode_table @codes |> Enum.take(256) |> List.to_tuple()
  @lengths @codes |> Enum.take(256) |> Enum.map(&elem(&1, 1)) |> List.to_tuple()

  @doc """
  Decodes a string that has the Huffman code. Returns `:error` for the
  symbol EOS in the string, and for a padding that is not valid.
  """
  @spec decode(binary()) :: {:ok, binary()} | :error
  def decode(data) when is_binary(data), do: decode(data, 0, <<>>)

  defp decode(<<high::4, low::4, rest::binary>>, state, acc) do
    first = elem(@table, state <<< 4 ||| high)
    second = elem(@table, (first >>> 9) <<< 4 ||| low)
    acc = if (first &&& 0x100) == 0, do: acc, else: <<acc::binary, first &&& 0xFF>>
    acc = if (second &&& 0x100) == 0, do: acc, else: <<acc::binary, second &&& 0xFF>>
    decode(rest, second >>> 9, acc)
  end

  defp decode(<<>>, 0, acc), do: {:ok, acc}
  defp decode(<<>>, state, acc) when state in @accepting, do: {:ok, acc}
  defp decode(<<>>, _state, _acc), do: :error

  @doc """
  Encodes a string with the Huffman code. The bits after the last symbol
  are 1, to the end of the byte.
  """
  @spec encode(binary()) :: binary()
  def encode(data) when is_binary(data), do: encode(data, <<>>)

  defp encode(<<byte, rest::binary>>, acc) do
    {code, length} = elem(@encode_table, byte)
    encode(rest, <<acc::bitstring, code::size(length)>>)
  end

  defp encode(<<>>, acc) do
    case rem(bit_size(acc), 8) do
      0 -> acc
      used -> <<acc::bitstring, 0xFF::size(8 - used)>>
    end
  end

  @doc "The number of bytes of a string with the Huffman code."
  @spec encoded_size(binary()) :: non_neg_integer()
  def encoded_size(data) when is_binary(data), do: encoded_size(data, 0)

  defp encoded_size(<<byte, rest::binary>>, bits),
    do: encoded_size(rest, bits + elem(@lengths, byte))

  defp encoded_size(<<>>, bits), do: (bits + 7) >>> 3
end
