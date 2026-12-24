defmodule Web.URIFunctionsTest do
  # The URI functions of ECMAScript: ECMA-262, "URI Handling Functions".
  # The tables have the cases of the test262 directories
  # `built-ins/encodeURI`, `encodeURIComponent`, `decodeURI`, and
  # `decodeURIComponent`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, except: [connect: 1, connect: 2, init: 1, call: 2]

  alias Web.URIError

  @unescaped ~c"-_.!~*'()" ++ Enum.concat([?a..?z, ?A..?Z, ?0..?9])
  @reserved ~c";/?:@&=+$,#"

  test "each ASCII character stays or becomes an escape" do
    for char <- 0..127 do
      escape = "%" <> Base.encode16(<<char>>)

      assert encode_uri_component(<<char>>) == if(char in @unescaped, do: <<char>>, else: escape)

      assert encode_uri(<<char>>) ==
               if(char in @unescaped or char in @reserved, do: <<char>>, else: escape)

      assert decode_uri_component(escape) == <<char>>
      assert decode_uri_component(String.downcase(escape)) == <<char>>
      assert decode_uri(escape) == if(char in @reserved, do: escape, else: <<char>>)
    end
  end

  test "decode_uri keeps the case of an escape that it does not decode" do
    assert decode_uri("%2f%2F%3b%20") == "%2f%2F%3b "
  end

  test "the first and the last code point of each length" do
    for {code_point, escapes} <- [
          {0x80, "%C2%80"},
          {0x7FF, "%DF%BF"},
          {0x800, "%E0%A0%80"},
          {0xD7FF, "%ED%9F%BF"},
          {0xE000, "%EE%80%80"},
          {0xFFFF, "%EF%BF%BF"},
          {0x10000, "%F0%90%80%80"},
          {0x10FFFF, "%F4%8F%BF%BF"}
        ],
        {encode, decode} <- [
          {&encode_uri/1, &decode_uri/1},
          {&encode_uri_component/1, &decode_uri_component/1}
        ] do
      assert encode.(<<code_point::utf8>>) == escapes
      assert decode.(escapes) == <<code_point::utf8>>
    end
  end

  test "an escape that is not valid is a URIError" do
    for text <- [
          # No two hex digits.
          "%",
          "a%",
          "%1",
          "%1G",
          "%G1",
          "% 1",
          "%%41",
          # A byte that cannot be the first byte of a character.
          "%80",
          "%BF",
          "%F8%A1%A1%A1%A1",
          "%FF",
          # No escape, or no correct escape, for each other byte.
          "%C3",
          "%C3a",
          "%C3%",
          "%C3%A",
          "%C3%GG",
          "%C3%41",
          "%E2%82",
          "%E2%82x",
          "%F0%9F%98",
          "%F0%9F%98é",
          # An overlong sequence, a surrogate, and a code point that is too
          # large.
          "%C0%AF",
          "%E0%80%AF",
          "%ED%A0%80",
          "%ED%BF%BF",
          "%F0%80%80%AF",
          "%F4%90%80%80",
          "%F7%BF%BF%BF"
        ],
        decode <- [&decode_uri/1, &decode_uri_component/1] do
      assert_raise URIError, ~r/an escape that is not valid/, fn -> decode.(text) end
    end
  end

  # A string of ECMAScript with a surrogate that has no pair.
  test "the encoder refuses text that is not valid UTF-8, and the decoder does not change it" do
    for text <- [<<0xFF>>, <<"a", 0xC3>>, <<0xED, 0xA0, 0x80>>] do
      assert_raise URIError, "The text is not valid UTF-8.", fn -> encode_uri(text) end
      assert_raise URIError, "The text is not valid UTF-8.", fn -> encode_uri_component(text) end
      assert decode_uri(text <> "%41") == text <> "A"
      assert decode_uri_component(text <> "%41") == text <> "A"
    end
  end

  test "an argument becomes a string" do
    for fun <- [&encode_uri/1, &encode_uri_component/1, &decode_uri/1, &decode_uri_component/1] do
      assert fun.(nil) == "null"
      assert fun.(12) == "12"
      assert fun.(:ok) == "ok"
      assert fun.("") == ""
    end

    url = Web.URL.new("https://example.com/a?b=c")
    assert encode_uri_component(url) == "https%3A%2F%2Fexample.com%2Fa%3Fb%3Dc"
  end

  test "URIError has a message and a cause" do
    assert %URIError{message: "bad", cause: nil} = URIError.exception("bad")
    assert %URIError{message: "bad", cause: 1} = URIError.exception(message: "bad", cause: 1)
    assert_raise URIError, "bad", fn -> raise URIError, "bad" end
  end

  property "a decode gives the text of the encode" do
    check all(text <- string(:printable)) do
      assert text |> encode_uri_component() |> decode_uri_component() == text
      # The characters that `encodeURI` does not encode are not escapes.
      assert text |> encode_uri() |> decode_uri() == text
      assert encode_uri_component(text) =~ ~r/\A[-\w.!~*'()%]*\z/
    end
  end

  property "the decoders give the same result as a reference" do
    escape =
      map({integer(0..255), boolean()}, fn {byte, down?} ->
        "%" <> Base.encode16(<<byte>>, case: if(down?, do: :lower, else: :upper))
      end)

    escaped_char =
      map(string(:printable, length: 1), fn char ->
        for <<byte <- char>>, into: "", do: "%" <> Base.encode16(<<byte>>)
      end)

    text = one_of([constant("%"), constant("+"), string(:printable, max_length: 3)])
    part = frequency([{5, escaped_char}, {1, escape}, {1, text}])

    check all(parts <- list_of(part, max_length: 6)) do
      text = Enum.join(parts)
      assert result(&decode_uri_component/1, text) == reference(text, [])
      assert result(&decode_uri/1, text) == reference(text, @reserved)
    end
  end

  defp result(fun, text) do
    fun.(text)
  rescue
    URIError -> :error
  end

  # The escapes that follow each other are one group. The bytes of a group
  # must be valid UTF-8.
  defp reference(text, keep) do
    parts =
      for part <- Regex.split(~r/(?:%[0-9A-Fa-f]{2})+/, text, include_captures: true) do
        cond do
          part =~ ~r/\A%[0-9A-Fa-f]{2}/ -> group(part, keep)
          String.contains?(part, "%") -> :error
          true -> part
        end
      end

    if :error in parts, do: :error, else: Enum.join(parts)
  end

  defp group(escapes, keep) do
    hexes = String.split(escapes, "%", trim: true)
    bytes = Enum.map(hexes, &String.to_integer(&1, 16))

    if bytes |> :binary.list_to_bin() |> String.valid?(),
      do: bytes |> Enum.zip(hexes) |> Enum.map_join(&decoded(&1, keep)),
      else: :error
  end

  defp decoded({byte, hex}, keep), do: if(byte in keep, do: "%" <> hex, else: <<byte>>)
end
