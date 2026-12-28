defmodule Web.Dispatcher.HTTP.HPACK do
  @moduledoc false

  # HPACK (RFC 7541): the compression of the header fields of HTTP/2. A
  # connection has two contexts: an encoder for the header blocks that it
  # sends, and a decoder for the header blocks that it gets. Each context
  # has a dynamic table, and the two ends of a connection keep the same
  # table for each direction: thus the blocks of a connection go through
  # their context in the sequence of the connection.
  #
  # ## The dynamic table
  #
  # An entry has a sequence number: the number of the entries that came
  # before it. The table is a map from the sequence number to the entry.
  # The newest entry has the index 62, after the 61 entries of the static
  # table (RFC 7541, section 2.3.3): thus the index of an entry is
  # `61 + next - number`, and the table evicts the entry with the smallest
  # number. No step moves the entries.
  #
  # The size of an entry is the size of its name and its value plus 32
  # (section 4.1). An entry that is larger than the table makes the table
  # empty (section 4.4).
  #
  # ## The decoder
  #
  # `decode/3` reads a complete header block. The security rules:
  #
  #   * an integer has 5 bytes at most after its prefix: a larger one is
  #     an error (section 5.1);
  #   * a dynamic table size update is permitted only at the start of a
  #     block, and its size is not above the limit of the decoder
  #     (sections 4.2 and 6.3);
  #   * a string with the Huffman code that ends with a padding that is
  #     not valid, or that has the symbol EOS, is an error (section 5.2);
  #   * the decoded list has a limit: the size of the names and the values
  #     plus 32 for each field. Above the limit, the decoder reads the
  #     rest of the block to keep its table correct, and it keeps no more
  #     fields: the result is `{:too_large, size}`. Thus a small block of index
  #     references cannot fill the memory.
  #
  # The decoder copies each name and each value: a string that is a part
  # of a message of the socket would keep the full message in memory.
  #
  # ## The encoder
  #
  # For each field, the encoder selects the shortest representation:
  #
  #   * the index of an entry with the same name and value (section 6.1);
  #   * a literal with incremental indexing (section 6.2.1), thus the next
  #     block can use the index;
  #   * a literal without indexing (section 6.2.2) for a field whose value
  #     changes with each message, for example `:path` and
  #     `content-length`, and for an entry that would use more than 3/4 of
  #     the table: such an entry would evict the entries that are in use;
  #   * a literal that is never indexed (section 6.2.3) for the fields
  #     with credentials: `authorization`, `proxy-authorization`, and
  #     `cookie`. Section 7.1.3 recommends it: an attacker that can add
  #     fields to the same connection cannot find the value from the size
  #     of the blocks, and an intermediary does not put the value in a
  #     table.
  #
  # The encoder uses a table of 4,096 bytes at most, also when the peer
  # permits more: the header fields of a client are small, and the memory
  # of a connection has a limit that the peer cannot change. When the
  # limit of the peer changes the size of the table, the next block starts
  # with the dynamic table size updates of section 4.2.
  #
  # With the option `huffman: true`, a string has the Huffman code when
  # the result is not longer.

  import Bitwise

  alias Web.Dispatcher.HTTP.HPACK.Huffman

  # The static table (RFC 7541, Appendix A).
  @static [
    {":authority", ""},
    {":method", "GET"},
    {":method", "POST"},
    {":path", "/"},
    {":path", "/index.html"},
    {":scheme", "http"},
    {":scheme", "https"},
    {":status", "200"},
    {":status", "204"},
    {":status", "206"},
    {":status", "304"},
    {":status", "400"},
    {":status", "404"},
    {":status", "500"},
    {"accept-charset", ""},
    {"accept-encoding", "gzip, deflate"},
    {"accept-language", ""},
    {"accept-ranges", ""},
    {"accept", ""},
    {"access-control-allow-origin", ""},
    {"age", ""},
    {"allow", ""},
    {"authorization", ""},
    {"cache-control", ""},
    {"content-disposition", ""},
    {"content-encoding", ""},
    {"content-language", ""},
    {"content-length", ""},
    {"content-location", ""},
    {"content-range", ""},
    {"content-type", ""},
    {"cookie", ""},
    {"date", ""},
    {"etag", ""},
    {"expect", ""},
    {"expires", ""},
    {"from", ""},
    {"host", ""},
    {"if-match", ""},
    {"if-modified-since", ""},
    {"if-none-match", ""},
    {"if-range", ""},
    {"if-unmodified-since", ""},
    {"last-modified", ""},
    {"link", ""},
    {"location", ""},
    {"max-forwards", ""},
    {"proxy-authenticate", ""},
    {"proxy-authorization", ""},
    {"range", ""},
    {"referer", ""},
    {"refresh", ""},
    {"retry-after", ""},
    {"server", ""},
    {"set-cookie", ""},
    {"strict-transport-security", ""},
    {"transfer-encoding", ""},
    {"user-agent", ""},
    {"vary", ""},
    {"via", ""},
    {"www-authenticate", ""}
  ]

  @static_count length(@static)
  @static_entries List.to_tuple(@static)

  # The default of SETTINGS_HEADER_TABLE_SIZE, and the largest table of
  # the encoder.
  @default_size 4_096

  # The fields whose value changes with each message.
  @changing ~w(:path age content-length content-range date etag expires if-match
               if-modified-since if-none-match if-range if-unmodified-since last-modified
               location range referer set-cookie)

  # The fields with credentials.
  @sensitive ~w(authorization cookie proxy-authorization)

  # For each name of the static table: its first index, the index of each
  # of its values, and how the encoder writes a value that has no index.
  @names @static
         |> Enum.with_index(1)
         |> Enum.group_by(fn {{name, _value}, _index} -> name end)
         |> Map.new(fn {name, entries} ->
           values = Map.new(entries, fn {{_name, value}, index} -> {value, index} end)
           [{_entry, first} | _rest] = entries

           mode =
             cond do
               name in @sensitive -> :never
               name in @changing -> :plain
               true -> :index
             end

           {name, {first, values, mode}}
         end)

  defstruct size: 0,
            max: @default_size,
            limit: @default_size,
            next: 0,
            oldest: 0,
            entries: %{},
            # Only for an encoder: the sequence number of each pair of a
            # name and a value, and of the newest entry of each name; the
            # sizes of the table to tell the peer; and the Huffman option.
            pairs: nil,
            names: nil,
            updates: nil,
            huffman: false

  @type t :: %__MODULE__{}
  @type header :: {binary(), binary()}

  @doc """
  A context for the header blocks that the connection gets. `limit` is the
  largest size of the dynamic table that the peer can select: the value of
  SETTINGS_HEADER_TABLE_SIZE that the connection sends.
  """
  @spec decoder(non_neg_integer()) :: t()
  def decoder(limit \\ @default_size), do: %__MODULE__{max: limit, limit: limit}

  @doc """
  A context for the header blocks that the connection sends. The option
  `:huffman` is `true` to use the Huffman code for a string when the
  result is not longer. The default is `false`.
  """
  @spec encoder(keyword()) :: t()
  def encoder(options \\ []) do
    %__MODULE__{pairs: %{}, names: %{}, huffman: Keyword.get(options, :huffman, false)}
  end

  @doc """
  The peer of an encoder permits a dynamic table of `limit` bytes
  (SETTINGS_HEADER_TABLE_SIZE). The encoder uses 4,096 bytes at most. When
  the size of the table changes, the next block tells the peer.
  """
  @spec resize(t(), non_neg_integer()) :: t()
  def resize(%__MODULE__{pairs: pairs} = table, limit) when pairs != nil do
    case min(limit, @default_size) do
      size when size == table.max ->
        %{table | limit: limit}

      size ->
        # The smallest size between two blocks, and the last size (RFC
        # 7541, section 4.2).
        smallest =
          case table.updates do
            nil -> size
            {smallest, _last} -> min(smallest, size)
          end

        %{evict(table, size) | max: size, limit: limit, updates: {smallest, size}}
    end
  end

  @doc "The entries of the dynamic table, from the newest to the oldest."
  @spec entries(t()) :: [header()]
  def entries(%__MODULE__{} = table) do
    for number <- (table.next - 1)..table.oldest//-1, do: Map.fetch!(table.entries, number)
  end

  @doc "The size of the dynamic table (RFC 7541, section 4.1)."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{size: size}), do: size

  # ---------------------------------------------------------------------------
  # The decoder
  # ---------------------------------------------------------------------------

  @doc """
  Decodes a complete header block. `max_list_size` is the limit of the
  size of the decoded list: the result is `{:ok, {:too_large, size}, table}`
  for a block that gives more, with the size of the list of the full
  block.

  The errors are `:incomplete` (the block ends in a field),
  `:integer_too_large`, `{:invalid_index, index}`, `:invalid_huffman`,
  `:invalid_size_update` (not at the start of the block), and
  `{:table_size_above_limit, size, limit}`. After an error, the table is
  not correct: the connection cannot continue (RFC 7541, section 2.3.3).
  """
  @spec decode(binary(), t(), non_neg_integer() | :infinity) ::
          {:ok, [header()] | {:too_large, pos_integer()}, t()} | {:error, term()}
  def decode(block, %__MODULE__{} = table, max_list_size \\ :infinity) when is_binary(block) do
    room = if max_list_size == :infinity, do: 1 <<< 59, else: max_list_size

    # Above the limit, the room is negative: the size of the list is the
    # limit plus the bytes that the room does not have.
    case updates(block, table, room) do
      {:too_large, room, table} -> {:ok, {:too_large, max_list_size - room}, table}
      result -> result
    end
  catch
    :throw, {:hpack, reason} -> {:error, reason}
  end

  # The dynamic table size updates at the start of a block (section 6.3).
  defp updates(<<byte, rest::binary>>, table, room) when byte >= 0x20 and byte < 0x40 do
    {size, rest} = read_integer(byte &&& 0x1F, 0x1F, rest)

    if size > table.limit,
      do: throw({:hpack, {:table_size_above_limit, size, table.limit}}),
      else: updates(rest, %{evict(table, size) | max: size}, room)
  end

  defp updates(block, table, room), do: fields(block, table, [], room)

  defp fields(<<>>, table, :too_large, room), do: {:too_large, room, table}
  defp fields(<<>>, table, acc, _room), do: {:ok, :lists.reverse(acc), table}

  # An indexed field (section 6.1). The first clause is for an index in
  # one byte, the most frequent field: the loop continues in this
  # function, thus the runtime system makes no new binary for the bytes
  # that follow.
  defp fields(<<1::1, index::7, rest::binary>>, table, acc, room) when index < 0x7F do
    {name, value} = entry = fetch(table, index)
    room = room - (byte_size(name) + byte_size(value) + 32)
    fields(rest, table, keep(entry, acc, room), room)
  end

  defp fields(<<0xFF, rest::binary>>, table, acc, room) do
    {index, rest} = continue(rest, 0x7F, 0)
    {name, value} = entry = fetch(table, index)
    room = room - (byte_size(name) + byte_size(value) + 32)
    fields(rest, table, keep(entry, acc, room), room)
  end

  # A literal with incremental indexing (section 6.2.1).
  defp fields(<<byte, rest::binary>>, table, acc, room) when byte >= 0x40 do
    {name, value, rest} = literal(byte &&& 0x3F, 0x3F, rest, table)
    entry = {name, value}
    room = room - (byte_size(name) + byte_size(value) + 32)
    fields(rest, insert(table, entry), keep(entry, acc, room), room)
  end

  defp fields(<<byte, _rest::binary>>, _table, _acc, _room) when byte >= 0x20,
    do: throw({:hpack, :invalid_size_update})

  # A literal without indexing, or never indexed (sections 6.2.2 and
  # 6.2.3).
  defp fields(<<byte, rest::binary>>, table, acc, room) do
    {name, value, rest} = literal(byte &&& 0x0F, 0x0F, rest, table)
    room = room - (byte_size(name) + byte_size(value) + 32)
    fields(rest, table, keep({name, value}, acc, room), room)
  end

  # The list keeps a field while the room is not negative. The room does
  # not become larger: after the limit, the list keeps no field.
  defp keep(_entry, _acc, room) when room < 0, do: :too_large
  defp keep(entry, acc, _room), do: [entry | acc]

  # A new name, or the name of an entry.
  defp literal(0, _max, rest, _table) do
    {name, rest} = read_string(rest)
    {value, rest} = read_string(rest)
    {name, value, rest}
  end

  defp literal(index, max, rest, table) when index < max do
    {name, _value} = fetch(table, index)
    {value, rest} = read_string(rest)
    {name, value, rest}
  end

  defp literal(max, max, rest, table) do
    {index, rest} = continue(rest, max, 0)
    {name, _value} = fetch(table, index)
    {value, rest} = read_string(rest)
    {name, value, rest}
  end

  # A string literal (section 5.2). The first clause is for a string of
  # fewer than 127 bytes with no Huffman code.
  defp read_string(<<0::1, length::7, data::binary-size(length), rest::binary>>)
       when length < 0x7F,
       do: {:binary.copy(data), rest}

  defp read_string(<<byte, rest::binary>>) do
    {length, rest} = read_integer(byte &&& 0x7F, 0x7F, rest)

    case rest do
      <<data::binary-size(^length), rest::binary>> when byte >= 0x80 ->
        case Huffman.decode(data) do
          {:ok, text} -> {text, rest}
          :error -> throw({:hpack, :invalid_huffman})
        end

      <<data::binary-size(^length), rest::binary>> ->
        {:binary.copy(data), rest}

      _short ->
        throw({:hpack, :incomplete})
    end
  end

  defp read_string(<<>>), do: throw({:hpack, :incomplete})

  # An integer (section 5.1): the value of the prefix, and 7 bits in each
  # of the next bytes while the first bit is 1.
  defp read_integer(prefix, max, rest) when prefix < max, do: {prefix, rest}
  defp read_integer(max, max, rest), do: continue(rest, max, 0)

  defp continue(<<byte, rest::binary>>, value, shift) when shift <= 28 do
    value = value + ((byte &&& 0x7F) <<< shift)
    if byte >= 0x80, do: continue(rest, value, shift + 7), else: {value, rest}
  end

  defp continue(<<>>, _value, _shift), do: throw({:hpack, :incomplete})
  defp continue(_rest, _value, _shift), do: throw({:hpack, :integer_too_large})

  # The entry of an index: the static table, and then the dynamic table
  # from its newest entry (section 2.3.3).
  defp fetch(_table, index) when index >= 1 and index <= @static_count,
    do: elem(@static_entries, index - 1)

  defp fetch(table, index) do
    number = table.next - index + @static_count

    case table.entries do
      %{^number => entry} when index > @static_count -> entry
      _none -> throw({:hpack, {:invalid_index, index}})
    end
  end

  # ---------------------------------------------------------------------------
  # The dynamic table
  # ---------------------------------------------------------------------------

  defp insert(table, {name, value} = entry) do
    size = byte_size(name) + byte_size(value) + 32

    case evict(table, table.max - size) do
      table when size > table.max ->
        table

      table ->
        number = table.next

        %{
          table
          | entries: Map.put(table.entries, number, entry),
            next: number + 1,
            size: table.size + size
        }
    end
  end

  # Removes the oldest entries until the size is `room` at most.
  defp evict(%{size: size} = table, room) when size <= room, do: table
  defp evict(%{size: 0} = table, _room), do: table

  defp evict(table, room) do
    number = table.oldest
    {{name, value}, entries} = Map.pop!(table.entries, number)
    size = table.size - (byte_size(name) + byte_size(value) + 32)

    %{table | entries: entries, oldest: number + 1, size: size}
    |> forget(name, value, number)
    |> evict(room)
  end

  # A decoder has no index of the names and the values.
  defp forget(%{pairs: nil} = table, _name, _value, _number), do: table

  defp forget(table, name, value, number) do
    names =
      case table.names do
        %{^name => ^number} = names -> Map.delete(names, name)
        names -> names
      end

    %{table | pairs: Map.delete(table.pairs, {name, value}), names: names}
  end

  # ---------------------------------------------------------------------------
  # The encoder
  # ---------------------------------------------------------------------------

  @doc """
  Encodes a list of header fields as one header block. The names are in
  lower case, and the pseudo-header fields come first: the function does
  not check the fields.
  """
  @spec encode([header()], t()) :: {iodata(), t()}
  def encode(headers, %__MODULE__{pairs: pairs} = table) when pairs != nil do
    case table.updates do
      nil ->
        encode(headers, table, [])

      {size, size} ->
        encode(headers, %{table | updates: nil}, [put_integer(0x20, 0x1F, size)])

      {smallest, size} ->
        acc = [put_integer(0x20, 0x1F, smallest), put_integer(0x20, 0x1F, size)]
        encode(headers, %{table | updates: nil}, acc)
    end
  end

  defp encode([{name, value} | rest], table, acc) do
    case @names do
      %{^name => {index, values, mode}} ->
        case values do
          %{^value => index} -> encode(rest, table, [acc, put_integer(0x80, 0x7F, index)])
          _other -> dynamic(rest, table, acc, name, value, index, mode)
        end

      _other ->
        dynamic(rest, table, acc, name, value, nil, :index)
    end
  end

  defp encode([], table, acc), do: {acc, table}

  # A field that is not in the static table: an entry of the dynamic
  # table, or a literal.
  defp dynamic(rest, table, acc, _name, value, static, :never) do
    never = [put_integer(0x10, 0x0F, static), put_string(value, table)]
    encode(rest, table, [acc | never])
  end

  # A field whose value changes with each message is not in the dynamic
  # table: the encoder does not look for it.
  defp dynamic(rest, table, acc, _name, value, static, :plain) do
    plain = [put_integer(0x00, 0x0F, static), put_string(value, table)]
    encode(rest, table, [acc | plain])
  end

  defp dynamic(rest, table, acc, name, value, static, :index) do
    pair = {name, value}

    case table.pairs do
      %{^pair => number} ->
        index = @static_count + table.next - number
        encode(rest, table, [acc, put_integer(0x80, 0x7F, index)])

      _none ->
        literal(rest, table, acc, pair, static || dynamic_name(table, name))
    end
  end

  defp dynamic_name(table, name) do
    case table.names do
      %{^name => number} -> @static_count + table.next - number
      _none -> nil
    end
  end

  # The table keeps a copy of the name and the value: a string of the
  # caller can be a part of a much larger binary, for example of a message
  # of a socket, and the table lives as long as the connection.
  defp literal(rest, table, acc, {name, value}, index) do
    size = byte_size(name) + byte_size(value) + 32

    if size * 4 > table.max * 3 do
      encode(rest, table, [acc, name(0x00, 0x0F, index, name, table), put_string(value, table)])
    else
      field = [name(0x40, 0x3F, index, name, table), put_string(value, table)]
      pair = {:binary.copy(name), :binary.copy(value)}
      encode(rest, remember(table, pair, size), [acc | field])
    end
  end

  # The new entry of the dynamic table, with its sequence number for the
  # pair and for the name. The first clause is for a table with room: one
  # change of the table.
  defp remember(%{size: used, max: max, next: number} = table, {name, _value} = pair, size)
       when used + size <= max do
    %{
      table
      | entries: Map.put(table.entries, number, pair),
        next: number + 1,
        size: used + size,
        pairs: Map.put(table.pairs, pair, number),
        names: Map.put(table.names, name, number)
    }
  end

  defp remember(table, {name, _value} = pair, _size) do
    number = table.next
    table = insert(table, pair)

    %{
      table
      | pairs: Map.put(table.pairs, pair, number),
        names: Map.put(table.names, name, number)
    }
  end

  # The name of a literal: an index, or 0 and the string.
  defp name(pattern, _max, nil, name, table), do: [pattern, put_string(name, table)]
  defp name(pattern, max, index, _name, _table), do: put_integer(pattern, max, index)

  defp put_string(text, %{huffman: false}), do: [put_integer(0x00, 0x7F, byte_size(text)), text]

  defp put_string(text, _table) do
    size = byte_size(text)

    case Huffman.encode(text) do
      coded when byte_size(coded) <= size -> [put_integer(0x80, 0x7F, byte_size(coded)), coded]
      _longer -> [put_integer(0x00, 0x7F, size), text]
    end
  end

  # An integer with the bits of its representation in the first byte.
  defp put_integer(pattern, max, value) when value < max, do: pattern ||| value
  defp put_integer(pattern, max, value), do: [pattern ||| max | continuation(value - max)]

  defp continuation(value) when value < 0x80, do: [value]
  defp continuation(value), do: [0x80 ||| (value &&& 0x7F) | continuation(value >>> 7)]
end
