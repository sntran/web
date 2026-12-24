defmodule Web.Uint8ArrayBase64Test do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.ArrayBuffer
  alias Web.Uint8Array

  # The steps FromBase64 and FromHex of the proposal "Uint8Array to/from
  # base64" (https://tc39.es/proposal-arraybuffer-base64/spec/), as the text
  # says them: one UTF-16 code unit at a time, with no fast path. The
  # property tests compare the library with these steps.
  defmodule Steps do
    import Bitwise

    @standard ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    @whitespace [0x09, 0x0A, 0x0C, 0x0D, 0x20]
    @hex ~c"0123456789abcdefABCDEF"
    @no_limit 2 ** 53 - 1

    # The code units of a string of Elixir, as a tuple.
    def units(string) do
      for(<<unit::16 <- :unicode.characters_to_binary(string, :utf8, :utf16)>>, do: unit)
      |> List.to_tuple()
    end

    # Returns `{read, bytes, error?}`.
    def from_base64(string, alphabet, handling, max_length \\ @no_limit)
    def from_base64(_string, _alphabet, _handling, 0), do: {0, [], false}

    def from_base64(string, alphabet, handling, max_length) do
      context = %{s: units(string), alphabet: alphabet, handling: handling, max: max_length}
      loop(context, 0, [], [], 0)
    end

    defp loop(c, read, bytes, chunk, index) do
      length = tuple_size(c.s)
      index = skip(c.s, index)

      if index == length do
        finish(c, read, bytes, chunk, length)
      else
        char = elem(c.s, index)
        index = index + 1

        if char == ?= do
          padding(c, read, bytes, chunk, index)
        else
          character(c, read, bytes, chunk, index, char)
        end
      end
    end

    defp finish(c, read, bytes, chunk, length) do
      cond do
        chunk == [] -> {length, bytes, false}
        c.handling == :stop_before_partial -> {read, bytes, false}
        c.handling == :loose and length(chunk) == 1 -> {read, bytes, true}
        c.handling == :loose -> {length, bytes ++ decode_chunk(chunk, false), false}
        true -> {read, bytes, true}
      end
    end

    defp padding(_c, read, bytes, chunk, _index) when length(chunk) < 2, do: {read, bytes, true}

    defp padding(c, read, bytes, chunk, index) do
      length = tuple_size(c.s)
      index = skip(c.s, index)

      case second_padding(c, chunk, index, length) do
        :partial when c.handling == :stop_before_partial -> {read, bytes, false}
        :partial -> {read, bytes, true}
        index when index < length -> {read, bytes, true}
        _index -> last_chunk(c, read, bytes, chunk, length)
      end
    end

    # After "=" and a chunk of 2 characters, a second "=" comes.
    defp second_padding(c, chunk, index, length) do
      cond do
        length(chunk) != 2 -> index
        index == length -> :partial
        elem(c.s, index) == ?= -> skip(c.s, index + 1)
        true -> index
      end
    end

    defp last_chunk(c, read, bytes, chunk, length) do
      case decode_chunk(chunk, c.handling == :strict) do
        :error -> {read, bytes, true}
        decoded -> {length, bytes ++ decoded, false}
      end
    end

    defp character(c, read, bytes, chunk, index, char) do
      char = standard(c.alphabet, char)
      remaining = c.max - length(bytes)

      cond do
        char not in @standard -> {read, bytes, true}
        remaining == 1 and length(chunk) == 2 -> {read, bytes, false}
        remaining == 2 and length(chunk) == 3 -> {read, bytes, false}
        length(chunk) == 3 -> full_chunk(c, bytes ++ decode_chunk(chunk ++ [char]), index)
        true -> loop(c, read, bytes, chunk ++ [char], index)
      end
    end

    defp full_chunk(c, bytes, index) do
      if length(bytes) == c.max, do: {index, bytes, false}, else: loop(c, index, bytes, [], index)
    end

    # The character of the standard alphabet for a character of base64url.
    defp standard(:base64url, ?-), do: ?+
    defp standard(:base64url, ?_), do: ?/
    defp standard(:base64url, char) when char in [?+, ?/], do: :error
    defp standard(_alphabet, char), do: char

    defp skip(s, index) do
      if index < tuple_size(s) and elem(s, index) in @whitespace,
        do: skip(s, index + 1),
        else: index
    end

    defp decode_chunk(chunk, throw_on_extra_bits \\ false) do
      count = length(chunk)
      padded = chunk ++ List.duplicate(?A, 4 - count)

      value =
        Enum.reduce(padded, 0, fn char, acc ->
          (acc <<< 6) + Enum.find_index(@standard, &(&1 == char))
        end)

      bytes = [value >>> 16, band(value >>> 8, 0xFF), band(value, 0xFF)]

      cond do
        count == 4 -> bytes
        throw_on_extra_bits and Enum.at(bytes, count - 1) != 0 -> :error
        true -> Enum.take(bytes, count - 1)
      end
    end

    # Returns `{read, bytes, error?}`.
    def from_hex(string, max_length \\ @no_limit) do
      s = units(string)
      length = tuple_size(s)

      if rem(length, 2) != 0 do
        {0, [], true}
      else
        hex(s, length, max_length, 0, [])
      end
    end

    defp hex(s, length, max_length, read, bytes) do
      if read < length and length(bytes) < max_length do
        pair = [elem(s, read), elem(s, read + 1)]

        if Enum.all?(pair, &(&1 in @hex)) do
          byte = pair |> List.to_string() |> String.to_integer(16)
          hex(s, length, max_length, read + 2, bytes ++ [byte])
        else
          {read, bytes, true}
        end
      else
        {read, bytes, false}
      end
    end
  end

  # The test cases of test262 for these methods, at the commit
  # e4a5a93b463b02653ce963c58c9fabbfaec528d3, from the directory
  # `test/built-ins/Uint8Array/` of https://github.com/tc39/test262. Each
  # case names its file.

  # fromBase64/results.js, prototype/setFromBase64/results.js, and
  # prototype/toBase64/results.js: the vectors of RFC 4648, section 10.
  @rfc_vectors [
    {"", ""},
    {"Zg==", "f"},
    {"Zm8=", "fo"},
    {"Zm9v", "foo"},
    {"Zm9vYg==", "foob"},
    {"Zm9vYmE=", "fooba"},
    {"Zm9vYmFy", "foobar"}
  ]

  # fromBase64/illegal-characters.js and
  # prototype/setFromBase64/illegal-characters.js.
  @illegal_base64 [
    "Zm.9v",
    "Zm9v^",
    "Zg==&",
    "Z−==",
    "Z＋==",
    "Zg\u00A0==",
    "Zg\u2009==",
    "Zg\u2028=="
  ]

  # fromBase64/last-chunk-handling.js: {input, handling, result}, where
  # the result `:error` is a SyntaxError.
  @last_chunk_cases (for handling <- [nil, "loose", "stop-before-partial", "strict"] do
                       [
                         {"ZXhhZg==", handling, <<101, 120, 97, 102>>},
                         {"ZXhhZg", handling,
                          case handling do
                            "stop-before-partial" -> <<101, 120, 97>>
                            "strict" -> :error
                            _loose -> <<101, 120, 97, 102>>
                          end},
                         {"ZXhhZh==", handling,
                          if(handling == "strict", do: :error, else: <<101, 120, 97, 102>>)},
                         {"ZXhhZh", handling,
                          case handling do
                            "stop-before-partial" -> <<101, 120, 97>>
                            "strict" -> :error
                            _loose -> <<101, 120, 97, 102>>
                          end},
                         {"ZXhhZg=", handling,
                          if(handling == "stop-before-partial",
                            do: <<101, 120, 97>>,
                            else: :error
                          )},
                         {"ZXhhZg===", handling, :error}
                       ]
                     end)
                    |> List.flatten()

  # fromBase64/last-chunk-invalid.js: padded chunks that are not complete
  # before the padding. Each mode throws.
  @incomplete_padding [
    "=",
    "==",
    "===",
    "====",
    "=====",
    "A=",
    "A==",
    "A===",
    "A====",
    "A=====",
    "AA====",
    "AA=====",
    "AAA==",
    "AAA===",
    "AAA====",
    "AAA=====",
    "AAAA=",
    "AAAA==",
    "AAAA===",
    "AAAA====",
    "AAAA=====",
    "AAAAA=",
    "AAAAA==",
    "AAAAA===",
    "AAAAA====",
    "AAAAA====="
  ]

  # fromHex/illegal-characters.js and prototype/setFromHex/illegal-characters.js.
  @illegal_hex [
    "a.a",
    "aa^",
    "a a",
    "a\ta",
    "a\na",
    "a\fa",
    "a\ra",
    "a\u00A0a",
    "a\u2009a",
    "a\u2028a"
  ]

  # fromHex/results.js and prototype/toHex/results.js.
  @hex_cases [
    {"", []},
    {"06", [6]},
    {"66", [102]},
    {"066f", [6, 111]},
    {"666f", [102, 111]},
    {"666F", [102, 111]},
    {"666f6f", [102, 111, 111]},
    {"666F6f", [102, 111, 111]},
    {"666f6f62", [102, 111, 111, 98]},
    {"666f6f6261", [102, 111, 111, 98, 97]},
    {"666f6f626172", [102, 111, 111, 98, 97, 114]}
  ]

  defp target(bytes), do: bytes |> :binary.list_to_bin() |> Uint8Array.from()
  defp filled(count), do: target(List.duplicate(255, count))

  defp set_base64(view, string, options \\ []) do
    {result, view} = Uint8Array.set_from_base64(view, string, options)
    {result, :binary.bin_to_list(to_string(view))}
  end

  defp set_hex(view, string) do
    {result, view} = Uint8Array.set_from_hex(view, string)
    {result, :binary.bin_to_list(to_string(view))}
  end

  defp options(nil), do: []
  defp options(handling), do: [last_chunk_handling: handling]

  describe "the examples of the proposal" do
    # The README of https://github.com/tc39/proposal-arraybuffer-base64.
    test "encode and decode the basic API" do
      bytes = target([72, 101, 108, 108, 111, 32, 87, 111, 114, 108, 100])

      assert Uint8Array.to_base64(bytes) == "SGVsbG8gV29ybGQ="
      assert Uint8Array.to_hex(bytes) == "48656c6c6f20576f726c64"
      assert to_string(Uint8Array.from_base64("SGVsbG8gV29ybGQ=")) == "Hello World"
      assert to_string(Uint8Array.from_hex("48656c6c6f20576f726c64")) == "Hello World"
    end

    test "write into an existing Uint8Array" do
      target = Uint8Array.new(ArrayBuffer.new(8))

      assert set_base64(target, "Zm9vYmFy") ==
               {%{read: 8, written: 6}, [102, 111, 111, 98, 97, 114, 0, 0]}
    end
  end

  describe "test262: toBase64 and toHex" do
    test "results.js: the vectors of RFC 4648" do
      for {encoded, bytes} <- @rfc_vectors do
        assert Uint8Array.to_base64(Uint8Array.from(bytes)) == encoded
      end
    end

    test "alphabet.js" do
      view = target([199, 239, 242])

      assert Uint8Array.to_base64(view) == "x+/y"
      assert Uint8Array.to_base64(view, alphabet: "base64") == "x+/y"
      assert Uint8Array.to_base64(view, alphabet: "base64url") == "x-_y"

      assert_raise Web.TypeError, fn -> Uint8Array.to_base64(view, alphabet: "other") end
    end

    test "omit-padding.js" do
      assert Uint8Array.to_base64(target([199, 239])) == "x+8="
      assert Uint8Array.to_base64(target([199, 239]), omit_padding: false) == "x+8="
      assert Uint8Array.to_base64(target([199, 239]), omit_padding: true) == "x+8"
      assert Uint8Array.to_base64(target([255]), omit_padding: true) == "/w"
      assert Uint8Array.to_base64(target([199, 239]), alphabet: "base64url") == "x-8="

      assert Uint8Array.to_base64(target([199, 239]), alphabet: "base64url", omit_padding: true) ==
               "x-8"

      assert Uint8Array.to_base64(target([255]), %{alphabet: "base64url", omit_padding: true}) ==
               "_w"

      # The Elixir form of ToBoolean: only `nil` and `false` are false.
      assert Uint8Array.to_base64(target([255]), omit_padding: nil) == "/w=="
      assert Uint8Array.to_base64(target([255]), omit_padding: 1) == "/w"
    end

    test "option-coercion.js: an alphabet that is not a string throws a TypeError" do
      for alphabet <- [:base64, {"base64"}, ["base64"]] do
        assert_raise Web.TypeError, fn ->
          Uint8Array.to_base64(target([0, 0]), alphabet: alphabet)
        end
      end
    end

    test "detached-buffer.js" do
      view = target([0, 0])
      ArrayBuffer.detach(view.buffer)

      assert_raise Web.TypeError, fn -> Uint8Array.to_base64(view) end
      assert_raise Web.TypeError, fn -> Uint8Array.to_hex(view) end

      # The options are read before the bytes: a bad option is the error.
      assert_raise Web.TypeError, ~r/alphabet/, fn ->
        Uint8Array.to_base64(view, alphabet: "other")
      end
    end

    test "receiver-not-uint8array.js" do
      for receiver <- [[], "bytes", ArrayBuffer.new("bytes")] do
        assert_raise Web.TypeError, ~r/must be a Uint8Array/, fn ->
          Uint8Array.to_base64(receiver, alphabet: "base64")
        end

        assert_raise Web.TypeError, ~r/must be a Uint8Array/, fn ->
          Uint8Array.to_hex(receiver)
        end
      end
    end

    test "toHex results.js" do
      for {encoded, bytes} <- @hex_cases, encoded == String.downcase(encoded) do
        assert Uint8Array.to_hex(target(bytes)) == encoded
      end
    end
  end

  describe "test262: fromBase64" do
    test "results.js: the vectors of RFC 4648" do
      for {encoded, bytes} <- @rfc_vectors do
        view = Uint8Array.from_base64(encoded)

        assert to_string(view) == bytes
        assert view.byte_length == byte_size(bytes)
        assert ArrayBuffer.byte_length(view.buffer) == byte_size(bytes)
      end
    end

    test "alphabet.js" do
      assert to_string(Uint8Array.from_base64("x+/y")) == <<199, 239, 242>>
      assert to_string(Uint8Array.from_base64("x+/y", alphabet: "base64")) == <<199, 239, 242>>
      assert to_string(Uint8Array.from_base64("x-_y", alphabet: "base64url")) == <<199, 239, 242>>

      assert_raise Web.SyntaxError, fn ->
        Uint8Array.from_base64("x+/y", alphabet: "base64url")
      end

      assert_raise Web.SyntaxError, fn -> Uint8Array.from_base64("x-_y") end
      assert_raise Web.SyntaxError, fn -> Uint8Array.from_base64("x-_y", alphabet: "base64") end
    end

    test "illegal-characters.js" do
      for string <- @illegal_base64 do
        assert_raise Web.SyntaxError, fn -> Uint8Array.from_base64(string) end
      end
    end

    test "last-chunk-handling.js" do
      for {string, handling, expected} <- @last_chunk_cases do
        case expected do
          :error ->
            assert_raise Web.SyntaxError, fn ->
              Uint8Array.from_base64(string, options(handling))
            end

          bytes ->
            assert to_string(Uint8Array.from_base64(string, options(handling))) == bytes,
                   "#{string} with #{inspect(handling)}"
        end
      end
    end

    test "last-chunk-invalid.js" do
      for string <- ["A", "ABCDA", "AA="], handling <- [nil, "loose", "strict"] do
        assert_raise Web.SyntaxError, fn -> Uint8Array.from_base64(string, options(handling)) end
      end

      sbp = [last_chunk_handling: "stop-before-partial"]
      assert to_string(Uint8Array.from_base64("A", sbp)) == ""
      assert to_string(Uint8Array.from_base64("ABCDA", sbp)) == <<0, 16, 131>>
      assert to_string(Uint8Array.from_base64("AA=", sbp)) == ""
      assert to_string(Uint8Array.from_base64("aQ=", sbp)) == ""
      assert to_string(Uint8Array.from_base64("ABCDAA=", sbp)) == <<0, 16, 131>>

      for string <- @incomplete_padding,
          handling <- [nil, "loose", "strict", "stop-before-partial"] do
        assert_raise Web.SyntaxError, fn -> Uint8Array.from_base64(string, options(handling)) end
      end
    end

    test "whitespace.js" do
      for string <- ["Z g==", "Z\tg==", "Z\ng==", "Z\fg==", "Z\rg=="] do
        view = Uint8Array.from_base64(string)
        assert to_string(view) == "f"
        assert ArrayBuffer.byte_length(view.buffer) == 1
      end
    end

    test "option-coercion.js and string-coercion.js" do
      assert_raise Web.TypeError, fn -> Uint8Array.from_base64("Zg==", alphabet: {"base64"}) end

      assert_raise Web.TypeError, fn ->
        Uint8Array.from_base64("Zg==", last_chunk_handling: :loose)
      end

      assert_raise Web.TypeError, fn -> Uint8Array.from_base64(dynamic(~c"Zg==")) end
      # The string is checked before the options.
      assert_raise Web.TypeError, ~r/must be a string/, fn ->
        Uint8Array.from_base64(dynamic(nil), alphabet: "other")
      end

      assert to_string(Uint8Array.from_base64("x-_y", %{alphabet: "base64url"})) ==
               <<199, 239, 242>>

      assert to_string(Uint8Array.from_base64("Zg==", %{last_chunk_handling: "strict"})) == "f"
    end
  end

  describe "test262: fromHex" do
    test "results.js" do
      for {string, bytes} <- @hex_cases do
        view = Uint8Array.from_hex(string)
        assert :binary.bin_to_list(to_string(view)) == bytes
        assert ArrayBuffer.byte_length(view.buffer) == length(bytes)
      end
    end

    test "illegal-characters.js and odd-length-input.js" do
      for string <- ["a" | @illegal_hex] do
        assert_raise Web.SyntaxError, fn -> Uint8Array.from_hex(string) end
      end
    end

    test "string-coercion.js" do
      assert_raise Web.TypeError, fn -> Uint8Array.from_hex(dynamic(~c"aa")) end
    end
  end

  describe "test262: setFromBase64" do
    test "results.js" do
      for {encoded, bytes} <- @rfc_vectors do
        {result, list} = set_base64(filled(8), encoded)
        written = byte_size(bytes)

        assert result == %{read: byte_size(encoded), written: written}
        assert list == :binary.bin_to_list(bytes) ++ List.duplicate(255, 8 - written)
      end
    end

    test "alphabet.js" do
      assert set_base64(filled(4), "x+/y") == {%{read: 4, written: 3}, [199, 239, 242, 255]}

      assert set_base64(filled(4), "x+/y", alphabet: "base64") ==
               {%{read: 4, written: 3}, [199, 239, 242, 255]}

      assert set_base64(filled(4), "x-_y", alphabet: "base64url") ==
               {%{read: 4, written: 3}, [199, 239, 242, 255]}

      assert_raise Web.SyntaxError, fn -> set_base64(filled(4), "x+/y", alphabet: "base64url") end
      assert_raise Web.SyntaxError, fn -> set_base64(filled(4), "x-_y") end
    end

    test "detached-buffer.js" do
      view = filled(3)
      ArrayBuffer.detach(view.buffer)

      assert_raise Web.TypeError, ~r/detached/, fn -> Uint8Array.set_from_base64(view, "Zg==") end
      # The buffer is checked before the string is decoded.
      assert_raise Web.TypeError, fn -> Uint8Array.set_from_base64(view, "!") end
    end

    test "illegal-characters.js" do
      for string <- @illegal_base64 do
        assert_raise Web.SyntaxError, fn -> set_base64(filled(5), string) end
      end
    end

    test "last-chunk-handling.js" do
      for handling <- [nil, "loose", "stop-before-partial", "strict"] do
        options = options(handling)

        for string <- ["ZXhhZg==", "ZXhhZh=="], handling != "strict" or string == "ZXhhZg==" do
          assert set_base64(filled(6), string, options) ==
                   {%{read: 8, written: 4}, [101, 120, 97, 102, 255, 255]}
        end

        for string <- ["ZXhhZg", "ZXhhZh"] do
          case handling do
            "stop-before-partial" ->
              assert set_base64(filled(6), string, options) ==
                       {%{read: 4, written: 3}, [101, 120, 97, 255, 255, 255]}

            "strict" ->
              assert_raise Web.SyntaxError, fn -> set_base64(filled(6), string, options) end

            _loose ->
              assert set_base64(filled(6), string, options) ==
                       {%{read: 6, written: 4}, [101, 120, 97, 102, 255, 255]}
          end
        end

        if handling == "stop-before-partial" do
          assert set_base64(filled(6), "ZXhhZg=", options) ==
                   {%{read: 4, written: 3}, [101, 120, 97, 255, 255, 255]}
        else
          assert_raise Web.SyntaxError, fn -> set_base64(filled(6), "ZXhhZg=", options) end
        end

        assert_raise Web.SyntaxError, fn -> set_base64(filled(6), "ZXhhZg===", options) end
      end

      assert_raise Web.SyntaxError, fn ->
        set_base64(filled(6), "ZXhhZh==", last_chunk_handling: "strict")
      end
    end

    test "subarray.js: the bytes go to the start of the view" do
      view = Uint8Array.new(filled(7).buffer, 2, 3)
      {result, view} = Uint8Array.set_from_base64(view, "Zm9vYmFy")

      assert result == %{read: 4, written: 3}
      assert to_string(view) == "foo"
      assert to_string(view.buffer) == <<255, 255, "foo", 255, 255>>
    end

    test "target-size.js" do
      cases = [
        {5, "Zm9vYmFy", [], {4, 3}},
        {4, "Zm9vYmE=", [], {4, 3}},
        {6, "Zm9vYmFy", [], {8, 6}},
        {5, "Zm9vYmE=", [], {8, 5}},
        {5, "Zm9vYmE", [], {7, 5}},
        {5, "Zm9vYmE=", [last_chunk_handling: "stop-before-partial"], {8, 5}},
        {5, "Zm9vYmE", [last_chunk_handling: "stop-before-partial"], {4, 3}},
        {7, "Zm9vYmFy", [], {8, 6}}
      ]

      for {size, string, options, {read, written}} <- cases do
        {result, list} = set_base64(filled(size), string, options)

        assert result == %{read: read, written: written}, "#{size} #{string}"

        assert list ==
                 Enum.take(~c"foobar", written) ++ List.duplicate(255, size - written)
      end
    end

    test "trailing-garbage-empty.js and trailing-garbage.js" do
      for handling <- ["loose", "strict", "stop-before-partial"] do
        options = [last_chunk_handling: handling]

        for string <- ["#", "a#", "aa#", "aaa#", "aaaa#"] do
          assert set_base64(filled(0), string, options) == {%{read: 0, written: 0}, []}
        end

        for string <- ["#", "a#", "aa#", "aaa#"] do
          assert_raise Web.SyntaxError, fn -> set_base64(filled(3), string, options) end
        end

        for string <- ["aaaa#", "aaaaa#", "aaaaaa#", "aaaaaaa#", "aaaaaaaa#"] do
          assert set_base64(filled(3), string, options) ==
                   {%{read: 4, written: 3}, [0x69, 0xA6, 0x9A]}
        end
      end
    end

    test "whitespace.js" do
      for string <- ["Z g==", "Z\tg==", "Z\ng==", "Z\fg==", "Z\rg=="] do
        assert set_base64(filled(3), string) == {%{read: 5, written: 1}, [102, 255, 255]}
      end
    end

    test "writes-up-to-error.js: the function raises, and the view of the caller has no change" do
      view = filled(5)

      for {string, options} <- [
            {"MjYyZm.9v", []},
            {"MjYyZg", [last_chunk_handling: "strict"]},
            {"MjYyZg===", []}
          ] do
        assert_raise Web.SyntaxError, fn -> Uint8Array.set_from_base64(view, string, options) end
      end

      assert to_string(view) == <<255, 255, 255, 255, 255>>
    end

    test "option-coercion.js and string-coercion.js" do
      assert_raise Web.TypeError, fn -> set_base64(filled(3), "Zg==", alphabet: {"base64"}) end

      assert_raise Web.TypeError, fn ->
        set_base64(filled(3), "Zg==", last_chunk_handling: {"strict"})
      end

      assert_raise Web.TypeError, ~r/must be a string/, fn ->
        Uint8Array.set_from_base64(filled(3), dynamic(1), alphabet: "other")
      end

      assert_raise Web.TypeError, ~r/must be a Uint8Array/, fn ->
        Uint8Array.set_from_base64(dynamic("view"), "Zg==")
      end

      assert set_base64(filled(4), "Zg==", %{last_chunk_handling: "strict"}) ==
               {%{read: 4, written: 1}, [102, 255, 255, 255]}
    end
  end

  describe "test262: setFromHex" do
    test "results.js" do
      for {string, bytes} <- @hex_cases do
        {result, list} = set_hex(filled(8), string)

        assert result == %{read: byte_size(string), written: length(bytes)}
        assert list == bytes ++ List.duplicate(255, 8 - length(bytes))
      end
    end

    test "detached-buffer.js" do
      view = filled(3)
      ArrayBuffer.detach(view.buffer)

      assert_raise Web.TypeError, fn -> Uint8Array.set_from_hex(view, "aa") end
    end

    test "illegal-characters.js and throws-when-string-length-is-odd.js" do
      for string <- @illegal_hex do
        assert_raise Web.SyntaxError, fn -> set_hex(filled(5), string) end
      end

      assert_raise Web.SyntaxError, fn -> set_hex(filled(0), "1") end
      assert_raise Web.SyntaxError, fn -> set_hex(filled(1), "1") end
    end

    test "subarray.js and target-size.js" do
      view = Uint8Array.new(filled(7).buffer, 2, 3)
      {result, view} = Uint8Array.set_from_hex(view, "aabbcc")

      assert result == %{read: 6, written: 3}
      assert to_string(view.buffer) == <<255, 255, 170, 187, 204, 255, 255>>

      assert set_hex(filled(2), "aabbcc") == {%{read: 4, written: 2}, [170, 187]}
      assert set_hex(filled(3), "aabbcc") == {%{read: 6, written: 3}, [170, 187, 204]}
      assert set_hex(filled(4), "aabbcc") == {%{read: 6, written: 3}, [170, 187, 204, 255]}
    end

    test "writes-up-to-error.js: the function raises, and the view of the caller has no change" do
      view = filled(5)

      for string <- ["aaa ", "aaag", "aaa"] do
        assert_raise Web.SyntaxError, fn -> Uint8Array.set_from_hex(view, string) end
      end

      assert to_string(view) == <<255, 255, 255, 255, 255>>
    end

    test "string-coercion.js and a receiver that is not a Uint8Array" do
      assert_raise Web.TypeError, ~r/must be a string/, fn ->
        Uint8Array.set_from_hex(filled(1), dynamic(~c"aa"))
      end

      assert_raise Web.TypeError, ~r/must be a Uint8Array/, fn ->
        Uint8Array.set_from_hex(dynamic(nil), "aa")
      end
    end
  end

  describe "the length of a string in UTF-16 code units" do
    test "decides the odd length of a hex string after the part that fits" do
      # "aa" and one character of two bytes: three code units.
      assert_raise Web.SyntaxError, fn -> set_hex(filled(1), "aaé") end
      # Two characters of two bytes: two code units, and the rest is not read.
      assert set_hex(filled(1), "aaéé") == {%{read: 2, written: 1}, [170]}
      # A character of four bytes is two code units.
      assert set_hex(filled(1), "aa😀") == {%{read: 2, written: 1}, [170]}
      assert_raise Web.SyntaxError, fn -> set_hex(filled(1), "aa😀é") end
    end

    test "counts the code units for each place of a character in a group of ASCII" do
      for length <- 0..20, place <- 0..length, {char, units} <- [{"", 0}, {"é", 1}, {"😀", 2}] do
        rest = String.duplicate("z", place) <> char <> String.duplicate("z", length - place)

        if rem(length + units, 2) == 0 do
          assert set_hex(filled(1), "aa" <> rest) == {%{read: 2, written: 1}, [170]}
        else
          assert_raise Web.SyntaxError, fn -> set_hex(filled(1), "aa" <> rest) end
        end
      end
    end
  end

  describe "options" do
    test "a value that is not a keyword list or a map raises a TypeError" do
      for options <- [nil, "base64", [1, 2], {:alphabet, "base64"}] do
        assert_raise Web.TypeError, ~r/keyword list or a map/, fn ->
          Uint8Array.from_base64("Zg==", options)
        end
      end
    end

    test "each other member is ignored" do
      assert to_string(Uint8Array.from_base64("Zg==", other: 1)) == "f"
      assert Uint8Array.to_base64(Uint8Array.from("f"), %{"alphabet" => 1}) == "Zg=="
    end
  end

  # Strings with the characters that change the steps: the alphabets, the
  # padding, whitespace, and characters that are not valid.
  defp base64_like do
    tokens =
      StreamData.frequency([
        {12, StreamData.member_of(~w(A Q Z g x a z 0 9 w))},
        {2, StreamData.member_of(["+", "/", "-", "_"])},
        {3, StreamData.constant("=")},
        {3, StreamData.member_of([" ", "\t", "\n", "\f", "\r"])},
        {1, StreamData.member_of(["!", "#", "é", "😀", "\u00A0", "\v"])}
      ])

    StreamData.map(StreamData.list_of(tokens, max_length: 24), &Enum.join/1)
  end

  # A valid encoding of random bytes, with whitespace at random places and
  # a random change at the end.
  defp encoded_like do
    gen all(
          bytes <- StreamData.binary(max_length: 64),
          url? <- StreamData.boolean(),
          padding? <- StreamData.boolean(),
          spaces <- StreamData.list_of(StreamData.integer(0..200), max_length: 4),
          tail <- StreamData.member_of(["", "", "=", "A", "AA", "!", " ", "AA=", "A==="])
        ) do
      encoded =
        if url?,
          do: Base.url_encode64(bytes, padding: padding?),
          else: Base.encode64(bytes, padding: padding?)

      spaces
      |> Enum.sort(:desc)
      |> Enum.reduce(encoded <> tail, fn at, string ->
        at = min(at, byte_size(string))
        binary_part(string, 0, at) <> "\n" <> binary_part(string, at, byte_size(string) - at)
      end)
    end
  end

  defp handling_option do
    StreamData.member_of([
      {nil, :loose},
      {"loose", :loose},
      {"strict", :strict},
      {"stop-before-partial", :stop_before_partial}
    ])
  end

  defp alphabet_option do
    StreamData.member_of([{nil, :base64}, {"base64", :base64}, {"base64url", :base64url}])
  end

  describe "the steps of the proposal" do
    property "fromBase64 gives the bytes of the steps, or a SyntaxError when the steps fail" do
      check all(
              string <- StreamData.one_of([base64_like(), encoded_like()]),
              {alphabet, alphabet_atom} <- alphabet_option(),
              {handling, handling_atom} <- handling_option(),
              max_runs: 2_000
            ) do
        options = [alphabet: alphabet, last_chunk_handling: handling]

        case Steps.from_base64(string, alphabet_atom, handling_atom) do
          {_read, _bytes, true} ->
            assert_raise Web.SyntaxError, fn -> Uint8Array.from_base64(string, options) end

          {_read, bytes, false} ->
            assert to_string(Uint8Array.from_base64(string, options)) ==
                     :binary.list_to_bin(bytes)
        end
      end
    end

    property "setFromBase64 reads and writes as the steps, at the offset of the view" do
      check all(
              string <- StreamData.one_of([base64_like(), encoded_like()]),
              {alphabet, alphabet_atom} <- alphabet_option(),
              {handling, handling_atom} <- handling_option(),
              size <- StreamData.integer(0..60),
              offset <- StreamData.integer(0..2),
              max_runs: 2_000
            ) do
        options = %{alphabet: alphabet, last_chunk_handling: handling}
        buffer = ArrayBuffer.new(String.duplicate(<<255>>, size + offset + 1))
        view = Uint8Array.new(buffer, offset, size)

        case Steps.from_base64(string, alphabet_atom, handling_atom, size) do
          {_read, _bytes, true} ->
            assert_raise Web.SyntaxError, fn ->
              Uint8Array.set_from_base64(view, string, options)
            end

          {read, bytes, false} ->
            {result, new_view} = Uint8Array.set_from_base64(view, string, options)
            written = length(bytes)

            assert result == %{read: read, written: written}

            assert to_string(new_view.buffer) ==
                     String.duplicate(<<255>>, offset) <>
                       :binary.list_to_bin(bytes) <>
                       String.duplicate(<<255>>, size - written + 1)
        end
      end
    end

    property "fromHex and setFromHex read and write as the steps" do
      hex_like =
        StreamData.list_of(
          StreamData.frequency([
            {12, StreamData.member_of(~w(0 9 a f A F))},
            {1, StreamData.member_of(["g", " ", "é", "😀"])}
          ]),
          max_length: 24
        )

      check all(
              string <- StreamData.map(hex_like, &Enum.join/1),
              size <- StreamData.integer(0..14),
              max_runs: 1_000
            ) do
        case Steps.from_hex(string) do
          {_read, _bytes, true} ->
            assert_raise Web.SyntaxError, fn -> Uint8Array.from_hex(string) end

          {_read, bytes, false} ->
            assert to_string(Uint8Array.from_hex(string)) == :binary.list_to_bin(bytes)
        end

        view = Uint8Array.new(ArrayBuffer.new(size))

        case Steps.from_hex(string, size) do
          {_read, _bytes, true} ->
            assert_raise Web.SyntaxError, fn -> Uint8Array.set_from_hex(view, string) end

          {read, bytes, false} ->
            {result, view} = Uint8Array.set_from_hex(view, string)
            assert result == %{read: read, written: length(bytes)}

            assert to_string(view) ==
                     :binary.list_to_bin(bytes) <> :binary.copy(<<0>>, size - length(bytes))
        end
      end
    end
  end

  describe "the same result as Base" do
    property "toBase64 and toHex encode as Base, and the decoders give the bytes back" do
      check all(
              bytes <- StreamData.binary(max_length: 200),
              padding? <- StreamData.boolean(),
              max_runs: 300
            ) do
        view = Uint8Array.from(bytes)
        omit = [omit_padding: not padding?]

        assert Uint8Array.to_base64(view, omit) == Base.encode64(bytes, padding: padding?)

        assert Uint8Array.to_base64(view, [alphabet: "base64url"] ++ omit) ==
                 Base.url_encode64(bytes, padding: padding?)

        assert Uint8Array.to_hex(view) == Base.encode16(bytes, case: :lower)

        assert to_string(Uint8Array.from_base64(Base.encode64(bytes))) == bytes

        assert to_string(Uint8Array.from_base64(Base.url_encode64(bytes), alphabet: "base64url")) ==
                 bytes

        assert to_string(Uint8Array.from_hex(Base.encode16(bytes))) == bytes
        assert to_string(Uint8Array.from_hex(Base.encode16(bytes, case: :lower))) == bytes
      end
    end

    property "each option gives the bytes back after a round trip" do
      check all(
              bytes <- StreamData.binary(max_length: 200),
              alphabet <- StreamData.member_of(["base64", "base64url"]),
              omit? <- StreamData.boolean(),
              handling <- StreamData.member_of(["loose", "strict", "stop-before-partial"]),
              line <- StreamData.integer(1..80),
              max_runs: 500
            ) do
        encoded =
          Uint8Array.to_base64(Uint8Array.from(bytes), alphabet: alphabet, omit_padding: omit?)

        # Lines of `line` characters, as a MIME encoder makes.
        wrapped =
          for(<<part::binary-size(1) <- encoded>>, do: part)
          |> Enum.chunk_every(line)
          |> Enum.join("\r\n")

        options = [alphabet: alphabet, last_chunk_handling: handling]
        complete? = not omit? or rem(byte_size(bytes), 3) == 0

        case handling do
          "strict" when not complete? ->
            assert_raise Web.SyntaxError, fn -> Uint8Array.from_base64(wrapped, options) end

          "stop-before-partial" when not complete? ->
            whole = byte_size(bytes) - rem(byte_size(bytes), 3)

            assert to_string(Uint8Array.from_base64(wrapped, options)) ==
                     binary_part(bytes, 0, whole)

          _complete ->
            assert to_string(Uint8Array.from_base64(wrapped, options)) == bytes
            assert to_string(Uint8Array.from_base64(encoded, options)) == bytes

            view = Uint8Array.new(ArrayBuffer.new(byte_size(bytes)))
            {result, view} = Uint8Array.set_from_base64(view, wrapped, options)
            assert result.written == byte_size(bytes)
            assert to_string(view) == bytes
        end

        hex = Uint8Array.to_hex(Uint8Array.from(bytes))

        {result, view} =
          Uint8Array.set_from_hex(Uint8Array.new(ArrayBuffer.new(byte_size(bytes))), hex)

        assert result == %{read: byte_size(hex), written: byte_size(bytes)}
        assert to_string(view) == bytes
      end
    end

    test "a large input decodes in runs, also with lines and near the end of the view" do
      bytes = :crypto.strong_rand_bytes(100_000)
      encoded = Base.encode64(bytes)
      wrapped = encoded |> :binary.bin_to_list() |> Enum.chunk_every(76) |> Enum.join("\r\n")

      assert to_string(Uint8Array.from_base64(encoded)) == bytes
      assert to_string(Uint8Array.from_base64(wrapped)) == bytes

      view = Uint8Array.new(ArrayBuffer.new(50_001))
      {result, view} = Uint8Array.set_from_base64(view, wrapped)
      # 50_001 bytes: 16_667 chunks, and the next chunk does not fit.
      assert result.written == 50_001
      assert to_string(view) == binary_part(bytes, 0, 50_001)
      assert result.read == 66_668 + 2 * div(66_668, 76)
    end
  end
end
