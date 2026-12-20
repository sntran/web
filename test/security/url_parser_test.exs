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
end
