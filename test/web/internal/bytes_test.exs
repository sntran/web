defmodule Web.Internal.BytesTest do
  # The conversion of the bytes of a string to UTF-8. The functions of `String`
  # give the correct result: the module is faster for a long text.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.Bytes

  # Text with bytes that are not valid at some places.
  defp bytes do
    part = one_of([string(:utf8), binary(max_length: 4), string(:ascii)])
    map(list_of(part, max_length: 6), &IO.iodata_to_binary/1)
  end

  property "usv_string/1 replaces the sequences of bytes that are not valid" do
    check all(bytes <- bytes()) do
      assert Bytes.usv_string(bytes) == String.replace_invalid(bytes, "\uFFFD")
      assert Bytes.utf8?(bytes) == String.valid?(bytes)
    end
  end

  test "the limits of UTF-8" do
    for {bytes, text} <- [
          {"", ""},
          {"é😀", "é😀"},
          {"\uFEFFa", "\uFEFFa"},
          {<<0xEF, 0xBF, 0xBF>>, "\uFFFF"},
          {<<"a", 0xFF, "b">>, "a\uFFFDb"},
          # A character that is not complete.
          {<<"a", 0xE2, 0x82>>, "a\uFFFD"},
          # A surrogate, a longer form of U+0000, and a number after U+10FFFF.
          {<<0xED, 0xA0, 0x80>>, "\uFFFD\uFFFD\uFFFD"},
          {<<0xC0, 0x80>>, "\uFFFD\uFFFD"},
          {<<0xF4, 0x90, 0x80, 0x80>>, "\uFFFD\uFFFD\uFFFD\uFFFD"}
        ] do
      assert Bytes.usv_string(bytes) == text
      assert Bytes.utf8?(bytes) == (bytes == text)
    end
  end

  test "a valid string stays as it is, with no copy" do
    text = String.duplicate("Trần 😀 ", 100)
    assert :erts_debug.same(Bytes.usv_string(text), text)
  end
end
