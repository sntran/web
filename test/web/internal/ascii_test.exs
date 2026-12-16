defmodule Web.Internal.AsciiTest do
  use ExUnit.Case, async: true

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
end
