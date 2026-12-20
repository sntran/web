defmodule Web.URL.ParserConformanceTest do
  # Steps of the basic URL parser of the URL Standard that WPT
  # (`urltestdata.json`) does not examine. The expected results are the
  # results of the Standard, and of Node.js 22 (Ada).
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.URL

  # The serialized URL, or `nil` for a failure.
  defp href(input, base \\ nil) do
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

  # ---------------------------------------------------------------------------
  # The empty input with a base that has an opaque path
  # ---------------------------------------------------------------------------

  # The no scheme state of the URL Standard: with a base that has an opaque
  # path, an input that does not start with "#" is a failure, also the
  # empty input. Before, the empty input gave the base.
  test "the empty input with a base that has an opaque path is a failure" do
    for {input, base} <- [
          {"", "foo:a/b"},
          {"", "about:blank"},
          {"", "javascript:x"},
          {" ", "foo:a"},
          {"\t", "foo:a"},
          {"", "foo:a/b "}
        ] do
      assert href(input, base) == nil, "input #{inspect(input)}, base #{inspect(base)}"
    end

    assert href("#f", "foo:a") == "foo:a#f"
    assert href("", "foo:/a") == "foo:/a"
    assert href("", "foo://h/a") == "foo://h/a"
  end

  property "only a fragment is valid with a base that has an opaque path" do
    check all(
            path <- string(Enum.concat([?a..?z, [?:, ?., ?\s]]), min_length: 1, max_length: 6),
            input <- string([?a, ?/, ?., ??, ?#, ?\s, ?\t], max_length: 4)
          ) do
      base = "foo:" <> path
      stripped = input |> String.replace("\t", "") |> String.trim()

      if String.starts_with?(stripped, "#"),
        do: assert(href(input, base) != nil),
        else: assert(href(input, base) == nil)
    end
  end

  # ---------------------------------------------------------------------------
  # The empty port
  # ---------------------------------------------------------------------------

  # The port state of the URL Standard: a ":" with no digits after the host
  # is valid, and the port stays null. Before, the parser refused an empty
  # port in a URL that is not special, and with a host in brackets. A file
  # URL has no port state: "h:" is a drive letter, and other hosts with ":"
  # are a failure.
  test "an empty port after the host keeps the port null" do
    for {input, base, expected} <- [
          {"foo://h:/", nil, "foo://h/"},
          {"foo://h:/x", nil, "foo://h/x"},
          {"foo://h:", nil, "foo://h"},
          {"foo://u@h:/", nil, "foo://u@h/"},
          {"foo://u:p@h:/", nil, "foo://u:p@h/"},
          {"foo://[::1]:/", nil, "foo://[::1]/"},
          {"foo://h:?q", nil, "foo://h?q"},
          {"foo://h:#f", nil, "foo://h#f"},
          {"foo://%41:/", nil, "foo://%41/"},
          {"//h:/x", "foo://a/b", "foo://h/x"},
          {"http://[::1]:/", nil, "http://[::1]/"},
          {"ws://[::1]:", nil, "ws://[::1]/"},
          {"http://u@[::1]:/x", nil, "http://u@[::1]/x"},
          {"foo://:/", nil, nil},
          {"foo://u:p@:/", nil, nil},
          {"foo://h::/", nil, nil},
          {"foo://h:x/", nil, nil},
          {"foo://[::1]::/", nil, nil},
          {"foo://[::1]:x/", nil, nil},
          {"foo://h:65536/", nil, nil},
          {"file://h:/", nil, "file:///h:/"},
          {"file://a.example:/x", nil, nil},
          {"file://u@h:/", nil, nil}
        ] do
      assert href(input, base) == expected, "input #{inspect(input)}, base #{inspect(base)}"
    end

    url = URL.new("foo://h:/")
    assert URL.port(url) == ""
    assert URL.host(url) == "h"
  end

  property "an empty port gives the same URL as no port" do
    check all(
            scheme <- member_of(["foo", "sc", "http", "ws"]),
            user <- member_of(["", "u@", "u:p@"]),
            host <- member_of(["h", "a.example", "%41", "[::1]", "1.2.3.4"]),
            tail <- member_of(["", "/", "/x/y", "?q", "#f", "/x?q#f"])
          ) do
      with_colon = href(scheme <> "://" <> user <> host <> ":" <> tail)
      without = href(scheme <> "://" <> user <> host <> tail)

      assert with_colon == without
      assert with_colon != nil
    end
  end
end
