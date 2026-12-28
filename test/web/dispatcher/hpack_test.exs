defmodule Web.Dispatcher.HTTP.HPACKTest do
  # HPACK (RFC 7541) of the HTTP/2 connection: the examples of Appendix C
  # with the dynamic table after each step, the Huffman code of Appendix B,
  # the rules of the encoder, each error of the decoder, and the comparison
  # with hpax.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HPACK.Huffman

  defp hex(text), do: text |> String.replace(~r/\s/, "") |> Base.decode16!(case: :lower)

  defp encode(headers, table) do
    {block, table} = HPACK.encode(headers, table)
    {IO.iodata_to_binary(block), table}
  end

  # ---------------------------------------------------------------------------
  # RFC 7541, Appendix C
  # ---------------------------------------------------------------------------

  describe "the integers of Appendix C.1" do
    # A dynamic table size update has a prefix of 5 bits.
    test "10 with a prefix of 5 bits is one byte" do
      table = HPACK.resize(HPACK.encoder(), 10)
      assert {<<0b001_01010>>, _table} = encode([], table)
      assert {:ok, [], %{max: 10}} = HPACK.decode(<<0b001_01010>>, HPACK.decoder())
    end

    test "1337 with a prefix of 5 bits has two more bytes" do
      table = HPACK.resize(HPACK.encoder(), 1337)
      assert {<<0b001_11111, 0b10011010, 0b00001010>>, _table} = encode([], table)

      assert {:ok, [], %{max: 1337}} =
               HPACK.decode(<<0b001_11111, 0b10011010, 0b00001010>>, HPACK.decoder())
    end

    # The length of a string starts at the limit of a byte, after the bit
    # of the Huffman code.
    test "42 at the start of a byte is one byte" do
      value = String.duplicate("v", 42)
      assert {<<0x04, 42, ^value::binary>>, _table} = encode([{":path", value}], HPACK.encoder())
    end
  end

  describe "the header field representations of Appendix C.2" do
    test "C.2.1: a literal with incremental indexing" do
      block = hex("400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572")
      headers = [{"custom-key", "custom-header"}]

      assert {:ok, ^headers, table} = HPACK.decode(block, HPACK.decoder())
      assert {HPACK.entries(table), HPACK.size(table)} == {headers, 55}

      assert {^block, table} = encode(headers, HPACK.encoder())
      assert {HPACK.entries(table), HPACK.size(table)} == {headers, 55}
    end

    test "C.2.2: a literal without indexing" do
      block = hex("040c 2f73 616d 706c 652f 7061 7468")
      headers = [{":path", "/sample/path"}]

      assert {:ok, ^headers, table} = HPACK.decode(block, HPACK.decoder())
      assert HPACK.entries(table) == []

      assert {^block, table} = encode(headers, HPACK.encoder())
      assert HPACK.entries(table) == []
    end

    test "C.2.3: a literal that is never indexed" do
      block = hex("1008 7061 7373 776f 7264 0673 6563 7265 74")
      assert {:ok, [{"password", "secret"}], table} = HPACK.decode(block, HPACK.decoder())
      assert HPACK.entries(table) == []
    end

    test "C.2.4: an indexed field" do
      assert {:ok, [{":method", "GET"}], table} = HPACK.decode(<<0x82>>, HPACK.decoder())
      assert HPACK.entries(table) == []
      assert {<<0x82>>, _table} = encode([{":method", "GET"}], HPACK.encoder())
    end
  end

  @requests [
    {[
       {":method", "GET"},
       {":scheme", "http"},
       {":path", "/"},
       {":authority", "www.example.com"}
     ], [{":authority", "www.example.com"}], 57},
    {[
       {":method", "GET"},
       {":scheme", "http"},
       {":path", "/"},
       {":authority", "www.example.com"},
       {"cache-control", "no-cache"}
     ], [{"cache-control", "no-cache"}, {":authority", "www.example.com"}], 110},
    {[
       {":method", "GET"},
       {":scheme", "https"},
       {":path", "/index.html"},
       {":authority", "www.example.com"},
       {"custom-key", "custom-value"}
     ],
     [
       {"custom-key", "custom-value"},
       {"cache-control", "no-cache"},
       {":authority", "www.example.com"}
     ], 164}
  ]

  @request_blocks [
    "8286 8441 0f77 7777 2e65 7861 6d70 6c65 2e63 6f6d",
    "8286 84be 5808 6e6f 2d63 6163 6865",
    "8287 85bf 400a 6375 7374 6f6d 2d6b 6579 0c63 7573 746f 6d2d 7661 6c75 65"
  ]

  @huffman_request_blocks [
    "8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff",
    "8286 84be 5886 a8eb 1064 9cbf",
    "8287 85bf 4088 25a8 49e9 5ba9 7d7f 8925 a849 e95b b8e8 b4bf"
  ]

  describe "the requests of Appendix C.3 and C.4" do
    for {name, blocks, options} <- [
          {"C.3: with no Huffman code", @request_blocks, []},
          {"C.4: with the Huffman code", @huffman_request_blocks, [huffman: true]}
        ] do
      test "#{name}, the decoder gives the fields and the table of each step" do
        steps = Enum.zip(unquote(blocks), @requests)

        Enum.reduce(steps, HPACK.decoder(), fn {block, {headers, entries, size}}, table ->
          assert {:ok, ^headers, table} = HPACK.decode(hex(block), table)
          assert {HPACK.entries(table), HPACK.size(table)} == {entries, size}
          table
        end)
      end

      test "#{name}, the encoder gives the bytes and the table of each step" do
        steps = Enum.zip(unquote(blocks), @requests)
        encoder = HPACK.encoder(unquote(options))

        Enum.reduce(steps, encoder, fn {block, {headers, entries, size}}, table ->
          assert {bytes, table} = encode(headers, table)
          assert bytes == hex(block)
          assert {HPACK.entries(table), HPACK.size(table)} == {entries, size}
          table
        end)
      end
    end
  end

  @cookie "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1"

  @responses [
    {[
       {":status", "302"},
       {"cache-control", "private"},
       {"date", "Mon, 21 Oct 2013 20:13:21 GMT"},
       {"location", "https://www.example.com"}
     ],
     [
       {"location", "https://www.example.com"},
       {"date", "Mon, 21 Oct 2013 20:13:21 GMT"},
       {"cache-control", "private"},
       {":status", "302"}
     ], 222},
    {[
       {":status", "307"},
       {"cache-control", "private"},
       {"date", "Mon, 21 Oct 2013 20:13:21 GMT"},
       {"location", "https://www.example.com"}
     ],
     [
       {":status", "307"},
       {"location", "https://www.example.com"},
       {"date", "Mon, 21 Oct 2013 20:13:21 GMT"},
       {"cache-control", "private"}
     ], 222},
    {[
       {":status", "200"},
       {"cache-control", "private"},
       {"date", "Mon, 21 Oct 2013 20:13:22 GMT"},
       {"location", "https://www.example.com"},
       {"content-encoding", "gzip"},
       {"set-cookie", @cookie}
     ],
     [
       {"set-cookie", @cookie},
       {"content-encoding", "gzip"},
       {"date", "Mon, 21 Oct 2013 20:13:22 GMT"}
     ], 215}
  ]

  @response_blocks [
    "4803 3330 3258 0770 7269 7661 7465 611d 4d6f 6e2c 2032 3120 4f63 7420 3230 3133
     2032 303a 3133 3a32 3120 474d 546e 1768 7474 7073 3a2f 2f77 7777 2e65 7861 6d70
     6c65 2e63 6f6d",
    "4803 3330 37c1 c0bf",
    "88c1 611d 4d6f 6e2c 2032 3120 4f63 7420 3230 3133 2032 303a 3133 3a32 3220 474d
     54c0 5a04 677a 6970 7738 666f 6f3d 4153 444a 4b48 514b 425a 584f 5157 454f 5049
     5541 5851 5745 4f49 553b 206d 6178 2d61 6765 3d33 3630 303b 2076 6572 7369 6f6e
     3d31"
  ]

  @huffman_response_blocks [
    "4882 6402 5885 aec3 771a 4b61 96d0 7abe 9410 54d4 44a8 2005 9504 0b81 66e0 82a6
     2d1b ff6e 919d 29ad 1718 63c7 8f0b 97c8 e9ae 82ae 43d3",
    "4883 640e ffc1 c0bf",
    "88c1 6196 d07a be94 1054 d444 a820 0595 040b 8166 e084 a62d 1bff c05a 839b d9ab
     77ad 94e7 821d d7f2 e6c7 b335 dfdf cd5b 3960 d5af 2708 7f36 72c1 ab27 0fb5 291f
     9587 3160 65c0 03ed 4ee5 b106 3d50 07"
  ]

  # The table has 256 bytes: the examples show the eviction of entries.
  describe "the responses of Appendix C.5 and C.6, with a table of 256 bytes" do
    for {name, blocks} <- [
          {"C.5: with no Huffman code", @response_blocks},
          {"C.6: with the Huffman code", @huffman_response_blocks}
        ] do
      test "#{name}, the decoder gives the fields and the table of each step" do
        steps = Enum.zip(unquote(blocks), @responses)

        Enum.reduce(steps, HPACK.decoder(256), fn {block, {headers, entries, size}}, table ->
          assert {:ok, ^headers, table} = HPACK.decode(hex(block), table)
          assert {HPACK.entries(table), HPACK.size(table)} == {entries, size}
          table
        end)
      end
    end

    # The encoder of the library does not put `date` and `location` in
    # the table, thus its bytes are not the bytes of the examples. A
    # decoder gets the same fields from them.
    test "the encoder evicts entries in a table of 256 bytes, and a decoder follows it" do
      encoder = HPACK.encoder() |> HPACK.resize(256)

      Enum.reduce(@responses, {encoder, HPACK.decoder(256)}, fn {headers, _entries, _size},
                                                                {encoder, decoder} ->
        {block, encoder} = encode(headers, encoder)
        assert {:ok, ^headers, decoder} = HPACK.decode(block, decoder)
        assert HPACK.entries(encoder) == HPACK.entries(decoder)
        assert HPACK.size(encoder) <= 256
        {encoder, decoder}
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # The Huffman code
  # ---------------------------------------------------------------------------

  describe "the Huffman code" do
    # Each row of the table of Appendix B: the symbol, the code as bits,
    # the code as a hexadecimal integer, and the number of bits.
    @rows "../../support/hpack/rfc7541_appendix_b.txt"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.map(fn row ->
            [_all, symbol, bits, code, length] =
              Regex.run(~r/\(\s*(\d+)\)\s+\|([01|]+)\s+([0-9a-f]+)\s+\[\s*(\d+)\]/, row)

            {String.to_integer(symbol), String.replace(bits, "|", ""),
             String.to_integer(code, 16), String.to_integer(length)}
          end)

    test "the table of Appendix B has each symbol, and its two forms of a code agree" do
      assert Enum.map(@rows, &elem(&1, 0)) == Enum.to_list(0..256)

      for {_symbol, bits, code, length} <- @rows do
        assert String.length(bits) == length
        assert String.to_integer(bits, 2) == code
      end
    end

    test "each symbol has the code of Appendix B" do
      for {symbol, _bits, code, length} <- @rows, symbol < 256 do
        padding = rem(8 - rem(length, 8), 8)
        expected = <<code::size(length), (1 <<< padding) - 1::size(padding)>>

        assert Huffman.encode(<<symbol>>) == expected
        assert Huffman.decode(expected) == {:ok, <<symbol>>}
      end
    end

    test "the symbol EOS in a string is an error" do
      {256, _bits, eos, 30} = List.last(@rows)
      # The symbol EOS, the letter "a", and a padding of 5 bits.
      assert Huffman.decode(<<eos::30, 0b00011::5, 0b11111::5>>) == :error
      # The same bytes with no EOS.
      assert Huffman.decode(<<0b00011::5, 0b111::3>>) == {:ok, "a"}
    end

    test "a padding of more than 7 bits is an error" do
      assert Huffman.decode(<<0b00011::5, 0b111::3, 0xFF>>) == :error
      assert Huffman.decode(<<0xFF>>) == :error
    end

    test "a padding that is not the start of EOS is an error" do
      assert Huffman.decode(<<0b00011::5, 0b110::3>>) == :error
      assert Huffman.decode(<<0b00011::5, 0b000::3>>) == :error
      # The letter "a" two times needs 10 bits: 6 bits of padding.
      assert Huffman.decode(<<0b00011::5, 0b00011::5, 0b111111::6>>) == {:ok, "aa"}
      assert Huffman.decode(<<0b00011::5, 0b00011::5, 0b111110::6>>) == :error
    end

    test "the empty string has no bytes" do
      assert Huffman.encode("") == ""
      assert Huffman.decode("") == {:ok, ""}
    end

    property "a string that is encoded and decoded does not change" do
      check all(text <- binary()) do
        coded = Huffman.encode(text)
        assert Huffman.decode(coded) == {:ok, text}
      end
    end

    property "hpax decodes the code of the library, and the library the code of hpax" do
      check all(text <- binary()) do
        table = HPAX.new(4_096, huffman_encoding: :always)
        {block, _table} = HPAX.encode([{:no_store, "x", text}], table)
        assert {:ok, [{"x", ^text}], _table} = HPACK.decode(IO.iodata_to_binary(block), decoder())

        {block, _table} = encode([{"x", text}], HPACK.encoder(huffman: true) |> HPACK.resize(0))
        # The first byte is the dynamic table size update.
        <<0x20, block::binary>> = block
        table = HPAX.new(4_096) |> HPAX.protocol_resize(0)
        assert {:ok, [{"x", ^text}], _table} = HPAX.decode(<<0x20, block::binary>>, table)
      end
    end
  end

  defp decoder, do: HPACK.decoder()

  # ---------------------------------------------------------------------------
  # The encoder
  # ---------------------------------------------------------------------------

  describe "the encoder" do
    test "writes one byte for a field of the static table" do
      headers = [{":method", "POST"}, {":status", "404"}, {"accept-encoding", "gzip, deflate"}]
      assert {<<0x83, 0x8D, 0x90>>, _table} = encode(headers, HPACK.encoder())
    end

    test "writes one byte for a field that a block before put in the table" do
      headers = [{"user-agent", "web/1.0"}, {"x-custom", "value"}]
      {first, table} = encode(headers, HPACK.encoder())
      assert byte_size(first) > 20
      # The newest entry has the index 62.
      assert {<<0xBF, 0xBE>>, ^table} = encode(headers, table)
    end

    test "uses the name of an entry of the table for a new value" do
      {_block, table} = encode([{"x-custom", "one"}], HPACK.encoder())
      # A literal with incremental indexing, with the name of the index 62.
      assert {<<0x7E, 3, "two">>, table} = encode([{"x-custom", "two"}], table)
      assert HPACK.entries(table) == [{"x-custom", "two"}, {"x-custom", "one"}]
    end

    for name <- ~w(authorization cookie proxy-authorization) do
      test "never puts the field #{name} in a table" do
        value = "secret-" <> unquote(name)
        assert {block, table} = encode([{unquote(name), value}], HPACK.encoder())
        # The representation "never indexed" has the bits 0001.
        assert <<0b0001::4, _index::4, _rest::binary>> = block
        assert HPACK.entries(table) == []
        # The second time, the value goes again: it is in no table.
        assert {^block, ^table} = encode([{unquote(name), value}], table)
        assert {:ok, [{unquote(name), ^value}], _table} = HPACK.decode(block, decoder())
      end
    end

    for name <- ~w(:path content-length date etag if-none-match location range) do
      test "does not put the field #{name} in the table: its value changes" do
        assert {block, table} = encode([{unquote(name), "/some/value"}], HPACK.encoder())
        # The representation "without indexing" has the bits 0000.
        assert <<0b0000::4, _index::4, _rest::binary>> = block
        assert HPACK.entries(table) == []
      end
    end

    test "does not put an entry of more than 3/4 of the table in the table" do
      {_block, table} = encode([{"x-small", "kept"}], HPACK.encoder())
      large = String.duplicate("v", 3_072 - 32 - byte_size("x-large") + 1)

      assert {<<0b0000::4, 0::4, _rest::binary>>, table} = encode([{"x-large", large}], table)
      assert HPACK.entries(table) == [{"x-small", "kept"}]

      fits = binary_part(large, 0, byte_size(large) - 1)
      assert {<<0b01::2, 0::6, _rest::binary>>, table} = encode([{"x-large", fits}], table)
      assert HPACK.entries(table) == [{"x-large", fits}, {"x-small", "kept"}]
    end

    test "evicts the oldest entries, and forgets their names" do
      value = String.duplicate("v", 1_000)
      headers = for index <- 1..5, do: {"x-#{index}", value}
      {_block, table} = encode(headers, HPACK.encoder())

      # An entry has 1,035 bytes: the table of 4,096 bytes keeps 3.
      assert HPACK.entries(table) == [{"x-5", value}, {"x-4", value}, {"x-3", value}]
      assert HPACK.size(table) == 3 * 1_035
      assert map_size(table.pairs) == 3
      assert Map.keys(table.names) == ["x-3", "x-4", "x-5"]

      # The name and the value of an evicted entry are literals again.
      assert {<<0b01::2, 0::6, 3, "x-1", _rest::binary>>, _table} =
               encode([{"x-1", value}], table)
    end

    test "keeps the newest entry of a name when it evicts an older entry of the name" do
      value = String.duplicate("v", 1_000)
      headers = [{"x-a", value}, {"x-b", value}, {"x-c", value}, {"x-a", "new"}]
      {_block, table} = encode(headers, HPACK.encoder())
      # The first entry of `x-a` has the number 0, and the last one 3.
      assert table.names["x-a"] == 3

      {_block, table} = encode([{"x-d", value}], table)

      assert HPACK.entries(table) == [
               {"x-d", value},
               {"x-a", "new"},
               {"x-c", value},
               {"x-b", value}
             ]

      assert table.names["x-a"] == 3
      # The name of the entry `x-a` has the index 63.
      assert {<<0x7F, 0x00, 5, "newer">>, _table} = encode([{"x-a", "newer"}], table)
    end

    test "tells the peer a smaller table at the start of the next block" do
      {_block, table} = encode([{"x-custom", "value"}], HPACK.encoder())
      table = HPACK.resize(table, 0)
      assert HPACK.entries(table) == []

      assert {<<0x20, 0x82>>, table} = encode([{":method", "GET"}], table)
      # Only the first block has the update.
      assert {<<0x82>>, _table} = encode([{":method", "GET"}], table)
    end

    test "tells the smallest size and the last size after two changes" do
      table = HPACK.encoder() |> HPACK.resize(0) |> HPACK.resize(100) |> HPACK.resize(2_000)
      assert {<<0x20, 0x3F, 177, 15, 0x82>>, table} = encode([{":method", "GET"}], table)
      assert table.max == 2_000

      # The size goes down and up again to the size of before: the table
      # lost its entries, thus the two updates go.
      {_block, table} = encode([{"x-custom", "value"}], table)
      table = table |> HPACK.resize(0) |> HPACK.resize(2_000)
      assert HPACK.entries(table) == []
      assert {<<0x20, 0x3F, 177, 15>>, _table} = encode([], table)
    end

    test "uses 4,096 bytes at most, and tells nothing when the peer permits more" do
      table = HPACK.resize(HPACK.encoder(), 1_000_000)
      assert %{max: 4_096, limit: 1_000_000, updates: nil} = table

      value = String.duplicate("v", 1_000)
      {block, table} = encode(for(index <- 1..9, do: {"x-#{index}", value}), table)
      assert <<0b01::2, 0::6, _rest::binary>> = block
      assert HPACK.size(table) <= 4_096
    end

    test "tells nothing for a limit that does not change the table" do
      table = HPACK.resize(HPACK.encoder(), 4_096)
      assert {<<0x82>>, _table} = encode([{":method", "GET"}], table)
    end

    test "keeps a copy of each string in its table" do
      # The runtime system copies a part of 64 bytes or less itself. Thus
      # the name and the value are longer.
      message =
        String.duplicate("n", 70) <> String.duplicate("v", 100) <> :binary.copy(<<0>>, 10_000)

      <<name::binary-size(70), value::binary-size(100), _rest::binary>> = message
      {_block, table} = encode([{name, value}, {"x-a", value}], HPACK.encoder())
      assert HPACK.entries(table) == [{"x-a", value}, {name, value}]

      for {name, value} <- HPACK.entries(table) ++ Map.keys(table.pairs),
          string <- [name, value] do
        assert :binary.referenced_byte_size(string) == byte_size(string)
      end

      for name <- Map.keys(table.names) do
        assert :binary.referenced_byte_size(name) == byte_size(name)
      end
    end

    test "uses the Huffman code only when the result is not longer" do
      table = HPACK.encoder(huffman: true)
      # The code of "#" has 12 bits: 3 bytes for "##", and 2 bytes with no code.
      assert {<<0x04, 2, "##">>, table} = encode([{":path", "##"}], table)
      # The code of "307" has 3 bytes, as the text.
      assert {<<0x48, 0x83, 0x64, 0x0E, 0xFF>>, _table} = encode([{":status", "307"}], table)
    end
  end

  # ---------------------------------------------------------------------------
  # The errors of the decoder
  # ---------------------------------------------------------------------------

  describe "the decoder" do
    test "refuses the index 0, and an index after the end of the table" do
      assert HPACK.decode(<<0x80>>, decoder()) == {:error, {:invalid_index, 0}}
      assert HPACK.decode(<<0xBE>>, decoder()) == {:error, {:invalid_index, 62}}

      {:ok, _headers, table} = HPACK.decode(<<0x40, 1, "a", 1, "b">>, decoder())
      assert {:ok, [{"a", "b"}], ^table} = HPACK.decode(<<0xBE>>, table)
      assert HPACK.decode(<<0xBF>>, table) == {:error, {:invalid_index, 63}}
      # The name of a literal has the same rule.
      assert HPACK.decode(<<0x7F, 0x00, 1, "b">>, table) == {:error, {:invalid_index, 63}}
      assert HPACK.decode(<<0x0F, 0x30, 1, "b">>, table) == {:error, {:invalid_index, 63}}
    end

    test "refuses an integer of more than 5 bytes after its prefix" do
      # The index 127 + 0: a correct integer with bytes that add nothing.
      assert {:error, {:invalid_index, 127}} =
               HPACK.decode(<<0xFF, 0x80, 0x80, 0x80, 0x80, 0x00>>, decoder())

      assert HPACK.decode(<<0xFF, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00>>, decoder()) ==
               {:error, :integer_too_large}

      # The length of a string, and the size of the table.
      assert HPACK.decode(<<0x00, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01>>, decoder()) ==
               {:error, :integer_too_large}

      assert HPACK.decode(<<0x3F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01>>, decoder()) ==
               {:error, :integer_too_large}
    end

    test "refuses a block that ends in a field" do
      complete = <<0x40, 3, "abc", 3, "def">>
      assert {:ok, [{"abc", "def"}], _table} = HPACK.decode(complete, decoder())

      for size <- 1..(byte_size(complete) - 1) do
        assert HPACK.decode(binary_part(complete, 0, size), decoder()) == {:error, :incomplete}
      end

      # An integer that does not end.
      assert HPACK.decode(<<0xFF>>, decoder()) == {:error, :incomplete}
      assert HPACK.decode(<<0xFF, 0x80>>, decoder()) == {:error, :incomplete}
      # A string that is longer than the block.
      assert HPACK.decode(<<0x00, 0x7F, 0xFF, 0xFF, 0x03, "a">>, decoder()) ==
               {:error, :incomplete}
    end

    test "refuses a string with a Huffman code that is not valid" do
      assert HPACK.decode(<<0x00, 1, "a", 0x81, 0x00>>, decoder()) == {:error, :invalid_huffman}
      assert HPACK.decode(<<0x00, 0x81, 0x00, 1, "a">>, decoder()) == {:error, :invalid_huffman}
      assert {:ok, [{"a", "a"}], _table} = HPACK.decode(<<0x00, 0x81, 0x1F, 1, "a">>, decoder())
    end

    test "permits a dynamic table size update only at the start of a block" do
      assert {:ok, [{":method", "GET"}], %{max: 0}} = HPACK.decode(<<0x20, 0x82>>, decoder())
      # Two updates at the start: the smallest size and the last size.
      assert {:ok, [], %{max: 100}} = HPACK.decode(<<0x20, 0x3F, 69>>, decoder())
      assert HPACK.decode(<<0x82, 0x20>>, decoder()) == {:error, :invalid_size_update}
    end

    test "refuses a dynamic table size update above its limit" do
      assert {:ok, [], %{max: 4_096}} = HPACK.decode(<<0x3F, 225, 31>>, decoder())

      assert HPACK.decode(<<0x3F, 226, 31>>, decoder()) ==
               {:error, {:table_size_above_limit, 4_097, 4_096}}

      assert HPACK.decode(<<0x21>>, HPACK.decoder(0)) ==
               {:error, {:table_size_above_limit, 1, 0}}
    end

    test "evicts entries when the peer makes the table smaller" do
      {:ok, _headers, table} =
        HPACK.decode(<<0x40, 1, "a", 1, "b", 0x40, 1, "c", 1, "d">>, decoder())

      assert HPACK.entries(table) == [{"c", "d"}, {"a", "b"}]

      assert {:ok, [], table} = HPACK.decode(<<0x3F, 3>>, table)
      assert {table.max, HPACK.entries(table), HPACK.size(table)} == {34, [{"c", "d"}], 34}
      assert HPACK.decode(<<0xBF>>, table) == {:error, {:invalid_index, 63}}
    end

    test "makes the table empty for an entry that is larger than the table" do
      {:ok, _headers, table} = HPACK.decode(<<0x40, 1, "a", 1, "b">>, HPACK.decoder(40))
      assert HPACK.entries(table) == [{"a", "b"}]

      block = <<0x40, 1, "c", 8, "too long">>
      assert {:ok, [{"c", "too long"}], table} = HPACK.decode(block, table)
      assert {HPACK.entries(table), HPACK.size(table)} == {[], 0}
    end

    test "gives a field of the static table for each index from 1 to 61" do
      for index <- 1..61 do
        assert {:ok, [{name, value}], _table} = HPACK.decode(<<0x80 ||| index>>, decoder())
        assert {<<first, _rest::binary>>, _table} = encode([{name, value}], HPACK.encoder())
        # A name with two entries of the same value does not occur: the
        # encoder gives the same index.
        assert first == (0x80 ||| index)
      end
    end

    test "gives the entry of an index of more than one byte" do
      # 70 entries of 34 bytes: the dynamic table has the indexes 62 to
      # 131, and the newest entry has the index 62.
      block = for number <- 1..70, into: <<>>, do: <<0x40, 1, "n", 1, number>>
      {:ok, _fields, table} = HPACK.decode(block, decoder())

      # The index 127 is a full prefix of 7 bits and the byte 0.
      assert {:ok, [{"n", <<5>>}], ^table} = HPACK.decode(<<0xFF, 0>>, table)
      assert {:ok, [{"n", <<1>>}], ^table} = HPACK.decode(<<0xFF, 4>>, table)
      assert HPACK.decode(<<0xFF, 5>>, table) == {:error, {:invalid_index, 132}}

      # The name of a literal: a prefix of 6 bits, and a prefix of 4 bits.
      assert {:ok, [{"n", "v"}], after_literal} = HPACK.decode(<<0x7F, 64, 1, "v">>, table)
      assert hd(HPACK.entries(after_literal)) == {"n", "v"}
      assert {:ok, [{"n", "v"}], ^table} = HPACK.decode(<<0x0F, 112, 1, "v">>, table)
    end

    test "counts each representation of a field for the limit of the list" do
      {:ok, _fields, table} = HPACK.decode(<<0x40, 1, "a", 1, "b">>, decoder())

      blocks = [
        # An index of one byte, and the same index in two bytes.
        <<0xBE>>,
        # A literal with incremental indexing, without indexing, and never
        # indexed.
        <<0x40, 1, "a", 1, "b">>,
        <<0x00, 1, "a", 1, "b">>,
        <<0x10, 1, "a", 1, "b">>
      ]

      for block <- blocks do
        assert {:ok, [{"a", "b"}], _table} = HPACK.decode(block, table, 34)
        assert {:ok, {:too_large, 34}, _table} = HPACK.decode(block, table, 33)
        assert {:ok, {:too_large, 68}, _table} = HPACK.decode(block <> block, table, 33)
      end

      # An index of more than one byte.
      many = for number <- 1..70, into: <<>>, do: <<0x40, 1, "n", 1, number>>
      {:ok, _fields, table} = HPACK.decode(many, decoder())
      assert {:ok, [{"n", <<5>>}], ^table} = HPACK.decode(<<0xFF, 0>>, table, 34)
      assert {:ok, {:too_large, 34}, ^table} = HPACK.decode(<<0xFF, 0>>, table, 33)
      assert {:ok, {:too_large, 68}, ^table} = HPACK.decode(<<0xFF, 0, 0xFF, 0>>, table, 33)
    end

    test "copies the strings out of the block" do
      # The runtime system copies a part of 64 bytes or less itself. Thus
      # the name and the value are longer.
      name = String.duplicate("n", 70)
      value = String.duplicate("v", 100)
      block = <<0x00, 70, name::binary, 100, value::binary, 0::size(8 * 10_000)>>
      <<field::binary-size(173), _rest::binary>> = block
      assert {:ok, [{^name, ^value} = {name, value}], _table} = HPACK.decode(field, decoder())
      assert :binary.referenced_byte_size(name) == 70
      assert :binary.referenced_byte_size(value) == 100

      # A string of 127 bytes or more has its length in more than one byte.
      long = String.duplicate("w", 200)
      block = <<0x00, 1, "n", 0x7F, 73, long::binary, 0::size(8 * 10_000)>>
      <<field::binary-size(205), _rest::binary>> = block
      assert {:ok, [{"n", ^long = long}], _table} = HPACK.decode(field, decoder())
      assert :binary.referenced_byte_size(long) == 200
    end

    test "stops to keep fields above the limit of the list, and keeps its table correct" do
      # An entry of 1,000 bytes, and then 100 references to it: 100 bytes
      # of the block give 100,000 bytes of fields.
      value = String.duplicate("v", 1_000 - 32 - 1)
      entry = <<0x40, 1, "a", 0x7F, (byte_size(value) - 127 &&& 0x7F) ||| 0x80, 6, value::binary>>
      {:ok, [{"a", ^value}], _table} = HPACK.decode(entry, decoder())

      block = entry <> :binary.copy(<<0xBE>>, 100) <> <<0x40, 1, "b", 1, "c">>

      # The size is the size of the list of the full block: 101 fields of
      # 1,000 bytes, and one field of 34 bytes.
      assert {:ok, {:too_large, 101_034}, table} = HPACK.decode(block, decoder(), 50_000)
      # The table has the entries of the full block.
      assert HPACK.entries(table) == [{"b", "c"}, {"a", value}]
      assert {:ok, [{"b", "c"}], ^table} = HPACK.decode(<<0xBE>>, table, 50_000)

      # The limit is the size of the names and the values, plus 32 for
      # each field.
      assert {:ok, [_one], _table} = HPACK.decode(entry, decoder(), 1_000)
      assert {:ok, {:too_large, 1_000}, _table} = HPACK.decode(entry, decoder(), 999)
      assert {:ok, headers, _table} = HPACK.decode(block, decoder())
      assert length(headers) == 102
    end
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  @names ~w(:authority :path accept accept-encoding authorization content-length cookie date
            user-agent x-a x-b x-custom-name x-request-id)

  defp name do
    one_of([member_of(@names), string(Enum.concat([?a..?z, ?0..?9, [?-]]), min_length: 1)])
  end

  # A few values come again and again: they use the entries of the table.
  defp value do
    frequency([
      {3, member_of(["", "/", "gzip", "web/0.5.0", "example.com", "a=b; c=d"])},
      {2, binary(max_length: 40)},
      {1, binary(min_length: 200, max_length: 3_000)}
    ])
  end

  defp block, do: list_of(tuple({name(), value()}), max_length: 12)

  # A header block, or a change of SETTINGS_HEADER_TABLE_SIZE.
  defp step do
    frequency([
      {5, tuple({constant(:block), block()})},
      {1, tuple({constant(:resize), member_of([0, 50, 100, 1_000, 4_096, 5_000, 8_192])})}
    ])
  end

  property "a decoder gets the fields of each block of an encoder, with the same table" do
    check all(steps <- list_of(step(), max_length: 20), huffman <- boolean()) do
      Enum.reduce(steps, {HPACK.encoder(huffman: huffman), HPACK.decoder()}, fn
        {:block, headers}, {encoder, decoder} ->
          {block, encoder} = encode(headers, encoder)
          assert {:ok, ^headers, decoder} = HPACK.decode(block, decoder)
          assert HPACK.entries(encoder) == HPACK.entries(decoder)
          assert HPACK.size(encoder) == HPACK.size(decoder)
          assert HPACK.size(encoder) == size(HPACK.entries(encoder))
          assert HPACK.size(encoder) <= min(encoder.max, 4_096)
          assert encoder.max == decoder.max
          assert_index(encoder)
          {encoder, decoder}

        {:resize, limit}, {encoder, decoder} ->
          {HPACK.resize(encoder, limit), decoder}
      end)
    end
  end

  defp size(entries) do
    entries
    |> Enum.map(fn {name, value} -> byte_size(name) + byte_size(value) + 32 end)
    |> Enum.sum()
  end

  # The index of the encoder has each entry of the table, and no other.
  defp assert_index(encoder) do
    entries = HPACK.entries(encoder)
    assert encoder.pairs |> Map.keys() |> Enum.sort() == entries |> Enum.uniq() |> Enum.sort()

    assert encoder.names |> Map.keys() |> Enum.sort() ==
             entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
  end

  property "hpax decodes the blocks of the library" do
    check all(steps <- list_of(step(), max_length: 20), huffman <- boolean()) do
      Enum.reduce(steps, {HPACK.encoder(huffman: huffman), HPAX.new(4_096)}, fn
        {:block, headers}, {encoder, decoder} ->
          {block, encoder} = encode(headers, encoder)
          assert {:ok, ^headers, decoder} = HPAX.decode(block, decoder)
          {encoder, decoder}

        # The peer changed its setting: it needs the update in the next
        # block.
        {:resize, limit}, {encoder, decoder} ->
          {HPACK.resize(encoder, limit), HPAX.protocol_resize(decoder, limit)}
      end)
    end
  end

  defp action, do: member_of([:store, :store_name, :no_store, :never_store])

  defp hpax_step do
    frequency([
      {5, tuple({constant(:block), list_of(tuple({action(), name(), value()}), max_length: 12)})},
      {1, tuple({constant(:resize), member_of([0, 50, 100, 1_000, 4_096, 5_000, 8_192])})}
    ])
  end

  # The library is the decoder with a limit of 8,192 bytes: hpax uses each
  # size that its peer permits.
  property "the library decodes the blocks of hpax" do
    check all(
            steps <- list_of(hpax_step(), max_length: 20),
            huffman <- member_of([:never, :always])
          ) do
      encoder = HPAX.new(4_096, huffman_encoding: huffman)

      Enum.reduce(steps, {encoder, %{HPACK.decoder(8_192) | max: 4_096}}, fn
        {:block, headers}, {encoder, decoder} ->
          {block, encoder} = HPAX.encode(headers, encoder)
          expected = for {_action, name, value} <- headers, do: {name, value}
          assert {:ok, ^expected, decoder} = HPACK.decode(IO.iodata_to_binary(block), decoder)
          {encoder, decoder}

        {:resize, limit}, {encoder, decoder} ->
          {HPAX.resize(encoder, limit), decoder}
      end)
    end
  end

  property "the decoder gives a result or an error for each input, and does not fail" do
    check all(block <- binary(), limit <- member_of([0, 100, 4_096])) do
      case HPACK.decode(block, HPACK.decoder(limit), 1_000) do
        {:ok, {:too_large, size}, %HPACK{}} -> assert size > 1_000
        {:ok, headers, %HPACK{} = table} -> assert is_list(headers) and HPACK.size(table) <= limit
        {:error, _reason} -> :ok
      end
    end
  end
end
