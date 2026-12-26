defmodule Web.Internal.AsciiTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.Ascii

  # The token characters of HTTP (RFC 9110, section 5.6.2).
  @tchar ~c"!#$%&'*+-.^_`|~" ++
           Enum.to_list(?0..?9) ++ Enum.to_list(?A..?Z) ++ Enum.to_list(?a..?z)

  test "tchar?/1 accepts only the token characters of RFC 9110 (section 5.6.2)" do
    # The guard expands here when the test runs, thus the test also runs
    # the macro of the guard.
    {token_char?, _binding} =
      Code.eval_quoted(
        quote do
          require Ascii

          fn
            char when Ascii.tchar?(char) -> true
            _char -> false
          end
        end
      )

    for byte <- 0..255 do
      assert {byte, token_char?.(byte)} == {byte, byte in @tchar}
    end
  end

  test "bounded_integer/3 gives the value, or :overflow for too many digits" do
    assert Ascii.bounded_integer("", 10, 5) == 0
    assert Ascii.bounded_integer("0000", 10, 5) == 0
    assert Ascii.bounded_integer("0065535", 10, 5) == 65_535
    assert Ascii.bounded_integer("100000", 10, 5) == :overflow
    assert Ascii.bounded_integer("00ffffffff", 16, 8) == 0xFFFF_FFFF
    assert Ascii.bounded_integer("100000000", 16, 8) == :overflow
    assert Ascii.bounded_integer(String.duplicate("0", 2_100_000) <> "7", 8, 11) == 7
    assert Ascii.bounded_integer(String.duplicate("9", 2_100_000), 10, 10) == :overflow
  end

  property "bounded_integer/3 gives the value of String.to_integer/2 when it has the digits" do
    check all(
            digits <- string(?0..?9, min_length: 1, max_length: 12),
            size <- integer(1..10)
          ) do
      value = String.to_integer(digits)

      expected =
        if String.length(Integer.to_string(value)) <= size or value == 0,
          do: value,
          else: :overflow

      assert Ascii.bounded_integer(digits, 10, size) == expected
    end
  end
end
