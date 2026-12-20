defmodule Web.Security.URLParserTest do
  # The URL parser, the setters of `Web.URL`, and `Web.URLPattern` give the
  # results of the URL Standard for inputs that can change the host, the
  # scheme, or the path of a URL. The tests come from the security audit of
  # the branch feat/web-standards-conformance. The name of each test starts
  # with the ID of its finding.
  #
  # The expected results are the results of Node.js 22 (Ada), which
  # follows the URL Standard. Where the two are different, a comment gives
  # the step of the Standard.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.URL
  alias Web.URLPattern

  # The serialized URL, or `nil` for a failure.
  defp href(input, base \\ nil) do
    case URL.parse(input, base) do
      nil -> nil
      url -> URL.href(url)
    end
  end

  # The serialized URL after the setter `name` with `value`.
  defp set(input, name, value), do: URL |> apply(name, [URL.new(input), value]) |> URL.href()

  # ---------------------------------------------------------------------------
  # H-3: an IPv6 address with percent-encoding
  # ---------------------------------------------------------------------------

  # H-3 (high). "http://%3A%3A1/" gave "http://[::1]/". In the host parser
  # of the URL Standard, only an input that starts with "[" is an IPv6
  # address. After the percent-decode, ":", "[", and "]" are forbidden
  # domain code points: the host is a failure.
  test "H-3: a percent-encoded IPv6 address is not a host" do
    for input <- [
          "http://%3A%3A1/",
          "http://%5B%3A%3A1%5D/",
          "https://%3A%3Affff%3A127.0.0.1/x",
          "http://[::1%25eth0]/",
          "http://[fe80::1%eth0]/"
        ] do
      assert href(input) == nil, "input #{inspect(input)}"
    end

    assert href("http://[::1]/") == "http://[::1]/"
    # An opaque host keeps the percent-encoding.
    assert href("foo://%3A%3A1/") == "foo://%3A%3A1/"
  end

  test "H-3: the setters host and hostname refuse an IPv6 address with no brackets" do
    assert set("http://a.example/", :hostname, "%3A%3A1") == "http://a.example/"
    assert set("http://a.example/", :host, "%3A%3A1") == "http://a.example/"
    assert set("ws://a.example/", :hostname, "::1") == "ws://a.example/"
    assert set("ws://a.example/", :host, "::1") == "ws://a.example/"
    assert set("foo://a.example/", :hostname, "::1") == "foo://a.example/"
    assert set("http://a.example/", :hostname, "a:b") == "http://a.example/"
    # The setter of host sets the host before it reads the port.
    assert set("http://a.example/", :host, "a:b") == "http://a/"
    assert set("ws://a.example/", :host, "[::1]:8080") == "ws://[::1]:8080/"
    assert set("http://a.example/", :hostname, "[::1]") == "http://[::1]/"
    assert set("foo://a.example/", :hostname, "%3A%3A1") == "foo://%3A%3A1/"
  end

  test "H-3: URLPattern does not read a percent-encoded IPv6 address as a host" do
    pattern = URLPattern.new(%{hostname: "[\\:\\:1]"})

    refute URLPattern.test(pattern, "http://%3A%3A1/")
    refute URLPattern.test(pattern, %{hostname: "%3A%3A1"})
    assert URLPattern.test(pattern, %{hostname: "[::1]"})
    refute URLPattern.test(URLPattern.new(%{hostname: "*"}), %{hostname: "%3A%3A1"})
    assert_raise Web.TypeError, fn -> URLPattern.new(%{hostname: "%3A%3A1"}) end
  end

  defp host_text do
    ["0", "1", "f", ":", "%3A", "%3a", "%5B", "%5D", "[", "]", "."]
    |> member_of()
    |> list_of(max_length: 8)
    |> map(&Enum.join/1)
  end

  property "H-3: only a host that starts with \"[\" is an IPv6 address" do
    check all(text <- host_text(), max_runs: 300) do
      for url <- [
            URL.parse("http://" <> text <> "/"),
            URL.hostname(URL.new("ws://a.example/"), text),
            URL.host(URL.new("http://a.example/"), text)
          ],
          url != nil,
          URL.hostname(url) != "a.example" do
        if String.contains?(URL.hostname(url), ":"),
          do: assert(String.starts_with?(text, "[")),
          else: refute(URL.hostname(url) =~ ~r/[\[\]%]/)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # L-27: brackets with no IPv6 address, and the host of a file URL
  # ---------------------------------------------------------------------------

  # L-27 (low). "foo://[evil.com]/" gave the host "evil.com". In the URL
  # Standard, a host in brackets is an IPv6 address.
  test "L-27: a host in brackets must be an IPv6 address" do
    for input <- ["foo://[evil.com]/", "http://[evil.com]/", "foo://[1.2.3.4]/"] do
      assert href(input) == nil, "input #{inspect(input)}"
    end

    assert set("foo://a.example/", :hostname, "[evil.com]") == "foo://a.example/"
    assert_raise Web.TypeError, fn -> URLPattern.new(%{hostname: "[evil.com]"}) end
  end

  # The file host state reads all the authority: a file URL can have an
  # empty host, but not userinfo or a port.
  test "L-27: a file URL with userinfo or a port is a failure" do
    assert href("file://https://evil/") == nil
    assert href("file://h:80/") == nil
    # A base that is not a valid URL is a failure.
    assert href("/C:/x", "file://a b/") == nil
    assert href("C|/x", "file://h:1/c") == nil
  end

  # One letter and ":" is a Windows drive letter: "file://a:/x" is
  # "file:///a:/x". Thus the text before the separator has two letters or
  # more.
  property "L-27: a file URL with an at sign or a colon in its authority is a failure" do
    check all(
            user <- string(?a..?z, min_length: 2, max_length: 6),
            separator <- member_of(["@", ":"]),
            host <- string(Enum.concat(?a..?z, ?0..?9), max_length: 6)
          ) do
      assert href("file://" <> user <> separator <> host <> "/x") == nil
    end
  end

  property "L-27: brackets with no IPv6 address are a failure" do
    check all(label <- string(Enum.concat([?a..?z, ?0..?9, [?.]]), max_length: 10)) do
      assert href("foo://[" <> label <> "]/") == nil
      assert href("http://[" <> label <> "]/") == nil
    end
  end

  # ---------------------------------------------------------------------------
  # L-11: a host that ends in a number
  # ---------------------------------------------------------------------------

  # L-11 (low). "http://１.２.３.４.５/" gave the host "1.2.3.4.5". The host
  # parser of the URL Standard examines the ASCII host after the mapping
  # of UTS #46: when its last label is a number, it must be an IPv4
  # address.
  test "L-11: a host that ends in a number after the mapping must be an IPv4 address" do
    for input <- [
          "http://１.２.３.４.５/",
          "http://1.2.3.4.5/",
          "http://a.1/",
          "http://0x100000000/",
          "http://a.0x/",
          "http://a.09/"
        ] do
      assert href(input) == nil, "input #{inspect(input)}"
    end

    assert href("http://０ｘ７ｆ.１/") == "http://127.0.0.1/"
    assert href("http://１２７.０.０.１/") == "http://127.0.0.1/"
    assert href("http://1.2.3.4./") == "http://1.2.3.4/"

    assert set("http://a.example/", :hostname, "１.２.３.４.５") == "http://a.example/"
    assert set("http://a.example/", :host, "１.２.３.４.５:81") == "http://a.example/"
    assert set("http://a.example/", :hostname, "０ｘ７ｆ.１") == "http://127.0.0.1/"
    assert_raise Web.TypeError, fn -> URLPattern.new(%{hostname: "１.２.３.４.５"}) end
    refute URLPattern.test(URLPattern.new(%{hostname: "*"}), %{hostname: "１.２.３.４.５"})
  end

  defp numeric_host do
    label =
      ["1", "0", "9", "x", "a", "１", "０", "ｘ", "２５５"]
      |> member_of()
      |> list_of(min_length: 1, max_length: 3)
      |> map(&Enum.join/1)

    gen all(
          labels <- list_of(label, min_length: 1, max_length: 6),
          separator <- member_of([".", "．", "。"]),
          trailing <- member_of(["", "."])
        ) do
      Enum.join(labels, separator) <> trailing
    end
  end

  property "L-11: a host that ends in a number is an IPv4 address" do
    check all(text <- numeric_host(), max_runs: 300) do
      with %URL{} = url <- URL.parse("http://" <> text <> "/") do
        hostname = URL.hostname(url)
        last = hostname |> String.trim_trailing(".") |> String.split(".") |> List.last()

        if last =~ ~r/^([0-9]+|0[xX][0-9a-fA-F]*)$/ do
          assert {:ok, _address} = :inet.parse_ipv4strict_address(String.to_charlist(hostname))
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Informational item 9: a label with the prefix "xn--"
  # ---------------------------------------------------------------------------

  # Item 9. The audit expected a failure for "xn--", "xn--a", "a.xn--", and
  # "xn--1ug", as Node.js 22 gives. The domain to ASCII of the URL
  # Standard (with beStrict false) gives an ASCII domain in lowercase,
  # whatever the result of Unicode ToASCII is, "due to web compatibility".
  # WPT (`toascii.json` and `urltestdata.json`) has these results. Thus the
  # library accepts these hosts.
  test "item 9: an ASCII host with a label xn-- that is not valid Punycode is a valid host" do
    for {input, expected} <- [
          {"http://xn--a/", "http://xn--a/"},
          {"http://a.xn--/", "http://a.xn--/"},
          {"http://xn--1ug/", "http://xn--1ug/"},
          {"http://xn--/", "http://xn--/"},
          {"http://XN--A/", "http://xn--a/"}
        ] do
      assert href(input) == expected, "input #{inspect(input)}"
      # The parse with a base, and the setter, do not use the fast parse.
      assert href(String.replace_prefix(input, "http:", ""), "http://b.example/") == expected
      assert set("http://b.example/", :hostname, URL.hostname(URL.new(input))) == expected
    end
  end

  # ---------------------------------------------------------------------------
  # H-2: a reference with the scheme of its base
  # ---------------------------------------------------------------------------

  # H-2 (high). With a base of the same scheme, "http:https://evil.example/x"
  # gave "https://evil.example/x". The URL Standard ("special relative or
  # authority state", then "relative state") reads the rest as a path: a
  # second scheme is never a scheme.
  @base "http://good.example/dir/page"

  test "H-2: a second scheme after the scheme of the base is a part of the path" do
    for {input, base, expected} <- [
          {"http:https://evil.example/x", @base,
           "http://good.example/dir/https://evil.example/x"},
          {"http:file:///etc/passwd", @base, "http://good.example/dir/file:///etc/passwd"},
          {"http:ws://evil.example/", @base, "http://good.example/dir/ws://evil.example/"},
          {"http:\thttps://evil.example/x", @base,
           "http://good.example/dir/https://evil.example/x"},
          {"http:\nhttps://evil.example/x", @base,
           "http://good.example/dir/https://evil.example/x"},
          {"HTTP:https://evil.example/x", @base,
           "http://good.example/dir/https://evil.example/x"},
          {"http:https:evil.example", @base, "http://good.example/dir/https:evil.example"},
          {"http:javascript:alert(1)", @base, "http://good.example/dir/javascript:alert(1)"},
          {"file:http://evil.example/", "file:///home/u/a",
           "file:///home/u/http://evil.example/"},
          {"https:http://evil.example/", "https://good.example/",
           "https://good.example/http://evil.example/"},
          {"ws:wss://evil.example/", "ws://good.example/a",
           "ws://good.example/wss://evil.example/"},
          {"ftp:http://evil.example/", "ftp://good.example/a/b",
           "ftp://good.example/a/http://evil.example/"}
        ] do
      assert href(input, base) == expected, "input #{inspect(input)}"
    end
  end

  test "H-2: the rest after the scheme of the base is a relative reference" do
    for {input, expected} <- [
          {"http:", "http://good.example/dir/page"},
          {"http:?q", "http://good.example/dir/page?q"},
          {"http:#f", "http://good.example/dir/page#f"},
          {"http:x", "http://good.example/dir/x"},
          {"http:/x", "http://good.example/x"},
          {"http:%2e%2e/x", "http://good.example/x"},
          {"http:@/x", "http://good.example/dir/@/x"}
        ] do
      assert href(input, @base) == expected, "input #{inspect(input)}"
    end
  end

  test "H-2: two slashes after the scheme of the base start an authority" do
    for input <- [
          "http://evil.example/",
          "http:\\\\evil.example/",
          "http:/\\evil.example/",
          "http:\t//evil.example/"
        ] do
      assert href(input, @base) == "http://evil.example/", "input #{inspect(input)}"
    end

    # "Special authority ignore slashes state": with no base, the slashes
    # after the scheme of a special URL are optional.
    assert href("http:///x") == "http://x/"
    assert href("https:///test") == "https://test/"

    # With no base, a special URL with no host is a failure.
    for input <- ["http:", "http:?x", "https:#x"] do
      assert href(input) == nil, "input #{inspect(input)}"
    end
  end

  property "H-2: with no base, the slashes after a special scheme are optional" do
    check all(
            scheme <- member_of(["http", "https", "ws", "wss", "ftp"]),
            slashes <- string([?/, ?\\], max_length: 4),
            host <- string(?a..?z, min_length: 1, max_length: 8)
          ) do
      assert href(scheme <> ":" <> slashes <> host <> "/x") == scheme <> "://" <> host <> "/x"
    end
  end

  test "H-2: the setter of protocol does not change the scheme of a file URL with an empty host" do
    # The setter of protocol ("scheme state" with a state override) returns
    # when the scheme is "file" and the host is empty.
    assert set("file:///test", :protocol, "https") == "file:///test"
    assert set("file://h/test", :protocol, "https") == "https://h/test"
  end

  @special_bases [
    "http://good.example/dir/page?q#f",
    "https://good.example/a/",
    "ws://good.example/x",
    "wss://good.example",
    "ftp://good.example/a/b"
  ]

  @schemes ["", "https:", "http:", "file:", "ws:", "HTTPS:", "javascript:"]

  @parts [
    "//",
    "/",
    "\\",
    "evil.example",
    "@",
    ":",
    "?",
    "#",
    ".",
    "..",
    "%2e",
    "\t",
    "\n",
    " ",
    "a",
    "1",
    "[::1]"
  ]

  # A base, the scheme of the base in lowercase or uppercase, and a rest
  # that often starts with a different scheme.
  defp same_scheme_reference do
    gen all(
          base <- member_of(@special_bases),
          upcase? <- boolean(),
          scheme <- member_of(@schemes),
          parts <-
            list_of(frequency([{1, constant("//")}, {4, member_of(@parts)}]), max_length: 6)
        ) do
      [base_scheme, _rest] = String.split(base, ":", parts: 2)
      base_scheme = if upcase?, do: String.upcase(base_scheme), else: base_scheme
      {base, base_scheme, scheme <> Enum.join(parts)}
    end
  end

  # Two slashes ("/" or "\") at the start of the rest start an authority.
  defp authority_start?(<<first, second, _rest::binary>>),
    do: first in [?/, ?\\] and second in [?/, ?\\]

  defp authority_start?(_rest), do: false

  # The rest as a reference with no scheme. The "relative state" of the URL
  # Standard reads the rest. A reference with no scheme gives the same
  # state when it starts with "/", "\", "?", or "#", or when it is empty.
  # Otherwise "./" at the start makes sure that the parser does not read a
  # scheme in it, or remove spaces at its start, and does not change the
  # path.
  defp scheme_free(""), do: ""
  defp scheme_free(<<char, _rest::binary>> = rest) when char in [?/, ?\\, ??, ?#], do: rest
  defp scheme_free(rest), do: "./" <> rest

  property "H-2: a reference with the scheme of its base and no two slashes keeps the host" do
    check all({base, scheme, rest} <- same_scheme_reference(), max_runs: 500) do
      base_url = URL.new(base)
      url = URL.parse(scheme <> ":" <> rest, base)
      # The URL Standard removes the spaces at the end, and each tab and
      # newline, first.
      stripped = rest |> String.replace(["\t", "\n"], "") |> String.trim_trailing(" ")

      if authority_start?(stripped) do
        # The host can change. The scheme stays the same.
        assert url == nil or URL.protocol(url) == URL.protocol(base_url)
      else
        assert %URL{} = url
        assert URL.protocol(url) == URL.protocol(base_url)
        assert URL.host(url) == URL.host(base_url)
        assert URL.href(url) == URL.href(URL.new(scheme_free(stripped), base))
      end
    end
  end

  # ---------------------------------------------------------------------------
  # L-27: an authority with no host
  # ---------------------------------------------------------------------------

  # L-27 (low). "//@" with a special base gave the base. In the URL
  # Standard, a reference that starts with "//" has an authority, and a
  # special URL with an empty host is a failure.
  test "L-27: an authority with no host is a failure, not the base" do
    for input <- ["//@", "//:", "//::1", "//a@", "//a:b@", "//@/x", "\\\\@", "//:80"] do
      assert href(input, @base) == nil, "input #{inspect(input)}"
    end

    # A file URL can have an empty host, but not userinfo.
    assert href("//@/C|/x", "file:///a") == nil
  end

  property "L-27: an authority with no host is a failure" do
    check all(
            userinfo <- string(Enum.concat([?a..?z, [?:]]), max_length: 6),
            port <- string(?0..?9, max_length: 4)
          ) do
      assert href("//" <> userinfo <> "@", @base) == nil
      assert href("//:" <> port, @base) == nil
    end
  end

  # ---------------------------------------------------------------------------
  # M-5: the path of a URL with an empty host
  # ---------------------------------------------------------------------------

  # M-5 (medium). "foo:///x/../y/./z" kept the dot segments, and
  # "foo:///<script>" kept the "<" and the ">". The "path state" of the URL
  # Standard applies to each path: it removes the dot segments and uses the
  # path percent-encode set.
  test "M-5: the path of a URL with an empty host has no dot segments and is percent-encoded" do
    assert URL.pathname(URL.new("foo:///x/../y/./z")) == "/y/z"
    assert href("foo:///<script>") == "foo:///%3Cscript%3E"
    assert href("foo:///a b\"c`{}") == "foo:///a%20b%22c%60%7B%7D"
    assert href("foo:///a/%2e%2E/b") == "foo:///b"
    assert href("app:///public/../admin/secret") == "app:///admin/secret"
    assert href("foo:///./") == "foo:///"
  end

  test "M-5: URLPattern does not match a path that leaves its directory with .." do
    pattern = URLPattern.new(%{protocol: "app", pathname: "/public/*"})

    refute URLPattern.test(pattern, "app:///public/../admin/secret")
    refute URLPattern.test(pattern, "app:///public/%2e%2e/admin")
    assert URLPattern.test(pattern, "app:///public/x")
  end

  defp path_text do
    ["/", ".", "..", "%2e", "%2E", "a", " ", "<", ">", "\"", "`", "{", "}", "^", "|", "é", "\x01"]
    |> member_of()
    |> list_of(max_length: 8)
    |> map(&Enum.join/1)
  end

  property "M-5: a path after an empty host is the path after a host" do
    check all(path <- path_text(), max_runs: 300) do
      empty_host = URL.new("foo:///" <> path)
      host = URL.new("foo://h/" <> path)

      assert URL.pathname(empty_host) == URL.pathname(host)
      refute URL.pathname(empty_host) =~ ~r{(^|/)\.\.?(/|$)}
    end
  end

  # ---------------------------------------------------------------------------
  # Informational item 8: the setter of search
  # ---------------------------------------------------------------------------

  # Item 8. The setter of search removed the "?" at the start with a slice
  # of graphemes: a combining mark after the "?" also went away.
  test "item 8: the setter of search removes only the \"?\" at the start" do
    assert set("http://a/", :search, "?\u0301x") == "http://a/?%CC%81x"
    assert set("http://a/", :search, "\u0301x") == "http://a/?%CC%81x"
    assert set("http://a/", :search, "??x") == "http://a/??x"
  end

  property "item 8: the setter of search gives the same query with and without the \"?\"" do
    check all(
            text <-
              string([0x300..0x36F, ?a, ?é, ??], min_length: 1, max_length: 6)
              |> filter(&(not String.starts_with?(&1, "?")))
          ) do
      url = URL.new("http://a.example/")
      assert URL.href(URL.search(url, "?" <> text)) == URL.href(URL.search(url, text))
    end
  end

  # ---------------------------------------------------------------------------
  # Text that is not UTF-8
  # ---------------------------------------------------------------------------

  # The setter of username gave "http://%FF@a.example/" for the byte 0xFF,
  # and the other setters raised `Web.TypeError`. A setter converts its
  # value as Web IDL converts a value to a `USVString`: each sequence of
  # bytes that is not valid UTF-8 becomes U+FFFD, as a lone surrogate does
  # in JavaScript.
  test "a setter changes bytes that are not UTF-8 to U+FFFD, as for a USVString" do
    url = "http://a.example/p"

    assert set(url, :username, "x\xFF") == "http://x%EF%BF%BD@a.example/p"
    assert set(url, :password, "\xFF") == "http://:%EF%BF%BD@a.example/p"
    assert set(url, :pathname, "/\xFF") == "http://a.example/%EF%BF%BD"
    assert set(url, :search, "\xFF") == "http://a.example/p?%EF%BF%BD"
    assert set(url, :hash, "\xFF") == "http://a.example/p#%EF%BF%BD"
    assert set(url, :hostname, "x\xFF") == url
    assert set(url, :host, "x\xFF") == url
    assert set(url, :port, "\xFF") == url
    assert set(url, :protocol, "\xFF") == url
    assert URL.href(URL.href(URL.new(url), "http://b/\xFF")) == "http://b/%EF%BF%BD"

    # The constructor does not convert its text.
    assert_raise Web.TypeError, fn -> URL.new("http://b/\xFF") end
  end

  @setters [:href, :protocol, :username, :password, :host, :hostname, :port, :pathname] ++
             [:search, :hash]

  property "a setter gives for bytes that are not UTF-8 the result of U+FFFD" do
    check all(
            value <- binary(max_length: 8),
            name <- member_of(@setters),
            base <- member_of(["http://u:p@a.example:81/p?q#h", "foo://a.example/p", "foo:x"])
          ) do
      url = URL.new(base)
      text = String.replace_invalid(value, "\uFFFD")

      assert outcome(fn -> apply(URL, name, [url, value]) end) ==
               outcome(fn -> apply(URL, name, [url, text]) end)
    end
  end

  defp outcome(fun) do
    {:ok, fun.()}
  rescue
    error in Web.TypeError -> {:raised, error.__struct__}
  end

  # ---------------------------------------------------------------------------
  # L-6: URLPattern and text that is not UTF-8
  # ---------------------------------------------------------------------------

  @components [:protocol, :username, :password, :hostname, :port, :pathname, :search, :hash]

  # L-6 (low). A map with a value that is not UTF-8 raised
  # `FunctionClauseError` in `test/3` and `exec/3`, and
  # `UnicodeConversionError` in `new/2`. `Web.URL.new/2` raises
  # `Web.TypeError` for such text, thus a URLPattern does the same: `new/2`
  # raises `Web.TypeError`, and a match gives no match.
  test "L-6: URLPattern gives no match for a map with text that is not UTF-8" do
    pattern = URLPattern.new(%{pathname: "/*"})

    refute URLPattern.test(pattern, %{pathname: "/\xFF"})
    assert URLPattern.exec(pattern, %{pathname: "/\xFF"}) == nil
    refute URLPattern.test(pattern, %{pathname: "/\xFF", base_url: "https://a.example/"})
    refute URLPattern.test(pattern, %{pathname: "x", base_url: "https://a.example/\xFF"})
    refute URLPattern.test(URLPattern.new(%{hostname: "*"}), %{hostname: "a\xFF"})
    refute URLPattern.test(URLPattern.new(%{search: "*"}), %{search: "a\xFF"})
    refute URLPattern.test(URLPattern.new(%{username: "*"}), %{username: "\xFF"})
    refute URLPattern.test(pattern, "https://a.example/\xFF")
    refute URLPattern.test(pattern, "x", "https://a.example/\xFF")
  end

  test "L-6: URLPattern.new/2 raises Web.TypeError for text that is not UTF-8" do
    assert_raise Web.TypeError, "The pathname of a URLPatternInit is not valid UTF-8.", fn ->
      URLPattern.new(%{pathname: "/\xFF"})
    end

    assert_raise Web.TypeError, "The pattern string is not valid UTF-8.", fn ->
      URLPattern.new("https://a.example/\xFF")
    end

    assert_raise Web.TypeError, fn -> URLPattern.new(%{"baseURL" => "https://a.example/\xFF"}) end
    assert_raise Web.TypeError, fn -> URLPattern.new("/x", "https://a.example/\xFF") end
  end

  property "L-6: text that is not UTF-8 is no match, or Web.TypeError for a pattern" do
    any = URLPattern.new(%{})

    check all(
            value <- filter(binary(min_length: 1, max_length: 6), &(not String.valid?(&1))),
            key <- member_of(@components)
          ) do
      refute URLPattern.test(any, %{key => value})
      assert URLPattern.exec(any, %{key => value}) == nil
      refute URLPattern.test(any, "https://a.example/" <> value)
      assert_raise Web.TypeError, fn -> URLPattern.new(%{key => value}) end
      assert_raise Web.TypeError, fn -> URLPattern.new("https://a.example/" <> value) end
    end
  end
end
