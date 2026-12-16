defmodule Web.Internal.AsciiUserAgentTest do
  # The grammar of the header `User-Agent` (RFC 9110, section 10.1.5). The
  # setting `:user_agent` must follow it, as the Minimum Common API of
  # WinterTC requires for `navigator.userAgent`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.Ascii

  test "accepts a product, then products and comments with white space before each one" do
    for value <- [
          "MyRuntime",
          "web/0.5.0 (Elixir 1.20.5; OTP 29)",
          "CERN-LineMode/2.15 libwww/2.17b3",
          "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko)",
          "a\t(b)  c",
          "a (b (c) d)",
          "a (\\(not nested\\) \\\\)",
          "a (\xC3\xA9)",
          "a ()"
        ] do
      assert Ascii.user_agent?(value), inspect(value)
    end
  end

  test "refuses each other value" do
    for value <- [
          "",
          " web",
          "web ",
          "web/",
          "/1.0",
          "web/1.0/2",
          "web(comment)",
          "(comment)",
          "web (comment",
          "web (comment))",
          "web (a\\",
          "web\r\nx-a: b",
          "web\0",
          "web, other",
          "wéb",
          :web,
          ~c"web",
          nil
        ] do
      refute Ascii.user_agent?(value), inspect(value)
    end
  end

  property "accepts each value that the grammar makes" do
    check all(value <- user_agent()) do
      assert Ascii.user_agent?(value)
    end
  end

  # A control character is not in a token, in white space, in the text of a
  # comment, or in a quoted pair. The tab is white space.
  property "refuses a value with a control character" do
    check all(
            value <- user_agent(),
            position <- integer(0..byte_size(value)),
            char <- member_of(Enum.to_list(0..8) ++ Enum.to_list(10..31) ++ [127])
          ) do
      <<before::binary-size(^position), rest::binary>> = value
      refute Ascii.user_agent?(before <> <<char>> <> rest)
    end
  end

  @tchars Enum.concat([?0..?9, ?A..?Z, ?a..?z, ~c"!#$%&'*+-.^_`|~"])
  @ctext Enum.concat([[?\t, ?\s], 0x21..0x27, 0x2A..0x5B, 0x5D..0x7E])

  defp user_agent do
    gen all(
          first <- product(),
          rest <- list_of(tuple({space(), one_of([product(), comment()])}), max_length: 4)
        ) do
      first <> Enum.map_join(rest, fn {space, item} -> space <> item end)
    end
  end

  defp token, do: string(@tchars, min_length: 1, max_length: 8)

  defp product do
    one_of([
      token(),
      map(tuple({token(), token()}), fn {name, version} -> "#{name}/#{version}" end)
    ])
  end

  defp space, do: string([?\s, ?\t], min_length: 1, max_length: 3)

  # A comment with text, quoted pairs, and one nested comment.
  defp comment do
    gen all(
          before <- text(),
          nested <- one_of([constant(""), map(text(), &"(#{&1})")]),
          last <- text()
        ) do
      "(" <> before <> nested <> last <> ")"
    end
  end

  defp text do
    map(list_of(one_of([string(@ctext, length: 1), quoted_pair()]), max_length: 6), &Enum.join/1)
  end

  defp quoted_pair, do: map(member_of([?(, ?), ?\\, ?\t, ?a]), &<<?\\, &1>>)
end
