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

  # ---------------------------------------------------------------------------
  # The file slash state
  # ---------------------------------------------------------------------------

  # The file slash state of the URL Standard: when the first segment of the
  # base path is a normalized Windows drive letter, a reference that starts
  # with one slash keeps that drive letter. Before, the parser removed it.
  # Node.js 22 (Ada) gives "file:///c:x/b" for "/b" with the base
  # "file:///c:x", but "c:x" is not a Windows drive letter in the Standard.
  test "a reference with one slash keeps the drive letter of a file base" do
    for {input, base, expected} <- [
          {"file:/b", "file://h/c:/x", "file://h/c:/b"},
          {"/b", "file://h/c:/x", "file://h/c:/b"},
          {"\\b", "file://h/c:/x", "file://h/c:/b"},
          {"file:\\b", "file://h/c:/x", "file://h/c:/b"},
          {"FILE:/b", "file://h/c:/x", "file://h/c:/b"},
          {"file:/b", "file:///c|/x", "file:///c:/b"},
          {"file:/b", "file:///C:/x", "file:///C:/b"},
          {"/b", "file:///c:", "file:///c:/b"},
          {"/b", "file:///c:/", "file:///c:/b"},
          {"/b?q#f", "file:///c:/x/y", "file:///c:/b?q#f"},
          {"/b", "file:///c:/x?q#f", "file:///c:/b"},
          {"file:/?q", "file:///c:/x", "file:///c:/?q"},
          {"file:/#f", "file:///c:/x", "file:///c:/#f"},
          {"/", "file:///c:/x", "file:///c:/"},
          {"file:/./b", "file://h/c:/x", "file://h/c:/b"},
          {"file:/../b", "file://h/c:/x", "file://h/c:/b"},
          {"file:/b/..", "file://h/c:/x", "file://h/c:/"},
          {"file:/%2e%2e", "file://h/c:/x", "file://h/c:/"},
          {"/..\\..", "file:///c:/x", "file:///c:/"},
          {"/ b", "file:///c:/x", "file:///c:/%20b"},
          {"/c:x", "file:///c:/x", "file:///c:/c:x"},
          {"/c|x", "file:///c:/x", "file:///c:/c|x"},
          {"/b", "file://localhost/c:/x", "file:///c:/b"},
          {"file:/d:/b", "file://h/c:/x", "file://h/d:/b"},
          {"/c|", "file:///c:/x", "file:///c:"},
          {"file:/b", "file://h/x/c:/y", "file://h/b"},
          {"/b", "file://h/%43:/x", "file://h/b"},
          {"/b", "file:///c:x", "file:///b"},
          {"//h/b", "file:///c:/x", "file://h/b"}
        ] do
      assert href(input, base) == expected, "input #{inspect(input)}, base #{inspect(base)}"
    end
  end

  # The reference with one slash continues the path after the drive letter
  # of the base, thus it gives the URL of the host, the drive letter, and
  # the reference. With no drive letter, it gives the URL of the host and
  # the reference.
  property "a reference with one slash gives the drive letter of the base and the reference" do
    check all(
            host <- member_of(["", "h"]),
            first <- member_of(["c:", "C:", "c|", "z:", "c:x", "%63:", "cc:", "c"]),
            last <- member_of(["", "/", "/x", "/x/y/"]),
            separator <- member_of(["/", "\\"]),
            head <- member_of(["b", "..", ".", "%2e", "%2E%2e", "x y", "c"]),
            tail <- list_of(member_of(["b", "..", ".", "%2e", "", "c"]), max_length: 3),
            suffix <- member_of(["", "?q", "#f", "?q#f"])
          ) do
      base = "file://" <> host <> "/" <> first <> last
      input = separator <> Enum.join([head | tail], separator) <> suffix

      drive =
        if first in ["c:", "C:", "c|", "z:"], do: "/" <> String.replace(first, "|", ":"), else: ""

      assert href(input, base) == href("file://" <> host <> drive <> input)
    end
  end

  # The file state and the shorten step of the URL Standard: a
  # path-relative reference starts in the directory of the base, and ".."
  # does not remove a drive letter that is the first segment of the path.
  # Before, ".." with the base "file:///c:/x" gave "file:///".
  test "a path-relative reference keeps the drive letter of a file base" do
    for {input, base, expected} <- [
          {"..", "file:///c:/x", "file:///c:/"},
          {"../b", "file:///c:/x", "file:///c:/b"},
          {"..\\b", "file:///c:/x/", "file:///c:/b"},
          {"../..", "file:///c:/x/y", "file:///c:/"},
          {"../../..", "file:///c:/x/y", "file:///c:/"},
          {"./../..", "file:///c:/x", "file:///c:/"},
          {"x/../..", "file:///c:/", "file:///c:/"},
          {"x/%2e/..", "file:///c:/y/", "file:///c:/y/"},
          {"..", "file://h/c:/x/y", "file://h/c:/"},
          {"file:..", "file:///c:/x", "file:///c:/"},
          {"..?q#f", "file:///z:/x", "file:///z:/?q#f"},
          {"%2E%2e/.././..?q#f", "file://h/c|", "file://h/c:/?q#f"},
          {"x y?q#f", "file://h/c:", "file://h/c:/x%20y?q#f"},
          {"b", "file:///c:", "file:///c:/b"},
          {".", "file:///c:", "file:///c:/"},
          {"..", "file:///c:", "file:///c:/"},
          {"b", "file:///C:/x/y", "file:///C:/x/b"},
          {"x/d|", "file:///c:/", "file:///c:/x/d|"},
          {"", "file:///c:/x", "file:///c:/x"},
          {"?q", "file:///c:/x", "file:///c:/x?q"},
          {"#f", "file:///c:/x", "file:///c:/x#f"}
        ] do
      assert href(input, base) == expected, "input #{inspect(input)}, base #{inspect(base)}"
    end
  end

  # The path-relative reference continues the directory of the base, thus
  # it gives the URL of the host, the directory, and the reference.
  property "a path-relative reference gives the directory of the base and the reference" do
    check all(
            host <- member_of(["", "h"]),
            drive <- member_of(["c:", "C:", "c|", "z:"]),
            {tail, directory} <-
              member_of([
                {"", "/"},
                {"/", "/"},
                {"/z", "/"},
                {"/x/", "/x/"},
                {"/x/z", "/x/"},
                {"/x/y/z", "/x/y/"}
              ]),
            scheme <- member_of(["", "file:"]),
            separator <- member_of(["/", "\\"]),
            head <- member_of(["b", "..", ".", "%2e", "%2E%2e", "x y", "c"]),
            segments <- list_of(member_of(["b", "..", ".", "%2e", "", "c"]), max_length: 3),
            suffix <- member_of(["", "?q", "#f", "?q#f"])
          ) do
      base = "file://" <> host <> "/" <> drive <> tail
      input = Enum.join([head | segments], separator) <> suffix
      prefix = "file://" <> host <> "/" <> String.replace(drive, "|", ":") <> directory

      assert href(scheme <> input, base) == href(prefix <> input)
    end
  end

  # ---------------------------------------------------------------------------
  # A file URL with no file base
  # ---------------------------------------------------------------------------

  # The file state of the URL Standard uses the base only when the base is a
  # file URL. With no file base, the rest of the input is the path of a URL
  # with the empty host. Before, "file:.//b" with a file base did not use
  # the base, and "file:..//b" or "file:%2e//b" lost the empty segment.
  test "a file URL uses the base only when the base is a file URL" do
    for {input, base, expected} <- [
          {"file:.//b", "file:///x/y", "file:///x//b"},
          {"file:.//b", "file://h/x/y", "file://h/x//b"},
          {"file:.//b?q", "file:///x/y", "file:///x//b?q"},
          {"file:.//", "file:///x/y", "file:///x//"},
          {"file:.//b", "file:///c:", "file:///c://b"},
          {"file:.//b", "http://h/x", "file:////b"},
          {"file:.//b", "about:blank", "file:////b"},
          {"file:.//b", nil, "file:////b"},
          {"file:..//b", nil, "file:////b"},
          {"file:..//b", "file:///x/y", "file:////b"},
          {"file:%2e//b", nil, "file:////b"},
          {"file:%2E//b", "http://h/x", "file:////b"},
          {"file:%2e\\\\b", nil, "file:////b"},
          {"file:%2e%2e//b", nil, "file:////b"},
          {"file:%2e//", nil, "file:////"},
          {"file:%2e//b/../c", nil, "file:////c"},
          {"file:b", "http://h/x/y", "file:///b"},
          {"file:/b", "http://h/c:/x", "file:///b"},
          {"file:c:/x", "http://h/", "file:///c:/x"},
          {"file:..", "https://a/b/c", "file:///"},
          {"file:?q", "http://h/x", "file:///?q"},
          {"file:", "http://h/x", "file:///"},
          {"file:", "file:///x/y?q#f", "file:///x/y?q"}
        ] do
      assert href(input, base) == expected, "input #{inspect(input)}, base #{inspect(base)}"
    end
  end

  property "a file URL with a base that is not a file URL is the same as with no base" do
    check all(
            parts <-
              list_of(
                member_of(["/", "\\", ".", "..", "%2e", "%2E%2e", "b", "c:", "c|", "?q", "#f"]),
                max_length: 5
              ),
            base <-
              member_of(["http://h/x/y", "https://a/", "ws://h", "foo://h/x", "about:blank"])
          ) do
      input = "file:" <> Enum.join(parts)
      assert href(input, base) == href(input)
    end
  end

  property "a file URL with no file base gives the path of a URL with the empty host" do
    check all(
            head <- member_of([".", "..", "%2e", "%2E%2e", "b", "x y"]),
            separators <- member_of(["", "/", "//", "\\", "/\\", "\\\\"]),
            parts <-
              list_of(member_of(["/", "\\", ".", "..", "%2e", "b", "?q", "#f"]), max_length: 4)
          ) do
      rest = head <> separators <> Enum.join(parts)
      assert href("file:" <> rest) == href("file:///" <> rest)
    end
  end

  # ---------------------------------------------------------------------------
  # A dot written as "%2e" in a reference
  # ---------------------------------------------------------------------------

  # The path state of the URL Standard: "%2e" is a single-dot segment, and
  # ".%2e", "%2e." and "%2e%2e" are double-dot segments, in any case of the
  # letter. Before, these segments in a reference with a base did not count
  # as dots before a "..": "/b/%2e/../c" gave "/b/c".
  test "a dot written as %2e in a reference with a base is a dot" do
    for {input, base, expected} <- [
          {"/b/%2e/../c", "http://h/x", "http://h/c"},
          {"b/%2e/../c", "http://h/x/", "http://h/x/c"},
          {"/b/%2E/../c", "http://h/", "http://h/c"},
          {"b/%2e/..", "http://h/a/", "http://h/a/"},
          {"/b/%2e/%2e/../c", "http://h/", "http://h/c"},
          {"/b/c/%2e%2e/%2e/../d", "http://h/", "http://h/d"},
          {"b/c/%2e%2e/../d", "http://h/a/", "http://h/a/d"},
          {"b/%2E%2e/../c?q", "https://h/a/b/", "https://h/a/c?q"},
          {"/b/%2e\\..\\c", "http://h/", "http://h/c"},
          {"/b/%2e/../c", "ws://h/", "ws://h/c"},
          {"/b/%2e/../c", "foo://h/x", "foo://h/c"},
          {"b/%2e/../c", "foo://h/a/", "foo://h/a/c"},
          {"/b/%2e/../c", "foo:/a/", "foo:/c"},
          {"/b/%2e/../c", "file:///x", "file:///c"},
          {"/b/.%2e/c", "http://h/", "http://h/c"},
          {"/b/%2e/c", "http://h/", "http://h/b/c"},
          {"/b/%2e?%2e/..#%2e", "http://h/", "http://h/b/?%2e/..#%2e"},
          {"/b?x/%2e/y#z/%2e/..", "http://h/", "http://h/b?x/%2e/y#z/%2e/.."},
          {"b?x/%2e/y", "foo://h/a/", "foo://h/a/b?x/%2e/y"}
        ] do
      assert href(input, base) == expected, "input #{inspect(input)}, base #{inspect(base)}"
    end
  end

  @literal_dots %{
    "%2e" => ".",
    "%2E" => ".",
    ".%2e" => "..",
    "%2e." => "..",
    "%2e%2e" => "..",
    "%2E%2e" => "..",
    "%2E%2E" => ".."
  }

  property "a dot written as %2e in a reference is the same as a dot" do
    dot_segments = Map.keys(@literal_dots)

    check all(
            base <-
              member_of([
                "http://h/a/b",
                "https://h/a/b/c/d",
                "ws://h/x",
                "foo://h/a/b/",
                "foo:/a/b",
                "file:///x/y",
                "file:///c:/x"
              ]),
            lead <- member_of(["", "/"]),
            head <- member_of(["b", ".", ".." | dot_segments]),
            tail <- list_of(member_of(["b", "", ".", ".." | dot_segments]), max_length: 4),
            suffix <- member_of(["", "?q", "#f", "?%2e/..#%2e"])
          ) do
      segments = [head | tail]
      encoded = lead <> Enum.join(segments, "/") <> suffix
      literal = lead <> Enum.map_join(segments, "/", &Map.get(@literal_dots, &1, &1)) <> suffix

      assert href(encoded, base) == href(literal, base)
    end
  end
end
