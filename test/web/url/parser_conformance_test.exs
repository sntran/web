defmodule Web.URL.ParserConformanceTest do
  # Steps of the basic URL parser of the URL Standard that WPT
  # (`urltestdata.json`) does not examine. The expected results are the
  # results of the Standard, and of Node.js 22 (Ada).
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.URL

  # The serialized URL, or `nil` for a failure.
  defp href(input, base) do
    case URL.parse(input, base) do
      nil -> nil
      url -> URL.href(url)
    end
  end

  # ---------------------------------------------------------------------------
  # The text of the base
  # ---------------------------------------------------------------------------

  # The constructor of `URL` parses the text of the base first, and a base
  # that is not a valid URL is a failure. Before, the parser used the text
  # of the base with no parse.
  test "the text of the base is parsed first" do
    for {input, base, expected} <- [
          {"x", "  http://a.example/\t", "http://a.example/x"},
          {"x", "http:\\\\a.example\\b\\c", "http://a.example/b/x"},
          {"x", "http:a.example/x", "http://a.example/x"},
          {"x", "ws:a.example/x", "ws://a.example/x"},
          {"x", "HTTP://A.example/x", "http://a.example/x"},
          {"//b.example/", "file://h:1/c", nil},
          {"x", "http://a b/", nil},
          {"x", "http://１.２.３.４.５/", nil}
        ] do
      assert href(input, base) == expected, "input #{inspect(input)}, base #{inspect(base)}"
    end

    refute URL.can_parse("//b.example/", "file://h:1/c")
    assert_raise Web.TypeError, "Invalid base URL", fn -> URL.new("x", "http://a b/") end
  end

  defp base_text do
    gen all(
          lead <- member_of(["", " ", "\t"]),
          scheme <- member_of(["http:", "HTTP:", "ws:", "file:", "foo:"]),
          slashes <- member_of(["//", "\\\\", "/", ""]),
          host <- member_of(["a.example", "A.EXAMPLE", "h:1", "a b", "%41", "１.２", "[::1]"]),
          path <- member_of(["", "/x/y", "\\x\\y", "/c:/x", "/a/../b"]),
          trail <- member_of(["", " ", "\t"])
        ) do
      lead <> scheme <> slashes <> host <> path <> trail
    end
  end

  property "a base text gives the result of the URL that it parses to" do
    check all(
            base <- base_text(),
            input <- member_of(["x", "../y", "//b.example/", "?q", "#f", "", "/p", "C|/x"])
          ) do
      expected =
        case URL.parse(base) do
          nil -> nil
          url -> href(input, url)
        end

      assert href(input, base) == expected
    end
  end
end
