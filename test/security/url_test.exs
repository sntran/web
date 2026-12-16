defmodule Web.Security.URLTest do
  # The costs of the URL parser and of URLPattern that grow faster than the
  # input. Each test asserts the safe behavior. The tests come from the
  # audit of the BEAM resources: findings BR-4, BR-5, BR-6, BR-7, BR-9,
  # and BR-12.
  #
  # The cost tests compare two sizes of input. A linear cost gives a ratio
  # of approximately 2. The tests count reductions with
  # `Web.Test.Cost.reductions/1`: the count does not depend on the clock.
  use ExUnit.Case, async: true

  alias Web.Test.Cost
  alias Web.URLPattern

  # The result of a function, or the module of the exception that it
  # raises.
  defp outcome(fun) do
    {:ok, fun.()}
  rescue
    error -> {:raised, error.__struct__}
  end

  # ---------------------------------------------------------------------------
  # BR-4: Punycode of a long label
  # ---------------------------------------------------------------------------

  # A URL whose host is one label of `count` different CJK code points.
  defp unicode_host_url(count) do
    label = for index <- 1..count, into: "", do: <<0x4E00 + rem(index * 7919, 20_000)::utf8>>
    "http://" <> label <> "/"
  end

  # BR-4 (high). The URL parser encoded a Unicode label with
  # `:punycode.encode/1` of the dependency idna, two times. The encoder
  # reads all the label for each different code point: the cost was
  # quadratic. A redirect with a host of 16,000 code points (48 KB) took
  # 1.6 s of CPU, and a field `location` can have 256 KiB.
  test "BR-4: a host with a long label of different code points costs linear time" do
    small_url = unicode_host_url(2_000)
    large_url = unicode_host_url(4_000)

    small_cost = Cost.reductions(fn -> Web.URL.parse(small_url) end)
    large_cost = Cost.reductions(fn -> Web.URL.parse(large_url) end)

    assert large_cost < 2.5 * small_cost,
           "2,000 code points cost #{small_cost} reductions, 4,000 cost #{large_cost}"
  end

  # ---------------------------------------------------------------------------
  # BR-5, BR-6, BR-7: URLPattern
  # ---------------------------------------------------------------------------

  # BR-5 (high). The pattern "/:name.:ext" becomes the regular expression
  # `^/([^/]+?)\.([^/]+?)$`. `:re.run/3` backtracked: for a path of n dots
  # the cost was quadratic, and with three groups it was cubic. PCRE2
  # stopped at its match limit (approximately 130 ms) and gave `:nomatch`.
  test "BR-5: the match of a pattern with two groups in one segment costs linear time" do
    pattern = URLPattern.new(%{pathname: "/:name.:ext"})
    small_path = "/" <> String.duplicate(".", 1_000) <> "/x"
    large_path = "/" <> String.duplicate(".", 2_000) <> "/x"

    small_cost = Cost.reductions(fn -> URLPattern.test(pattern, %{pathname: small_path}) end)
    large_cost = Cost.reductions(fn -> URLPattern.test(pattern, %{pathname: large_path}) end)

    assert large_cost < 2.5 * small_cost,
           "A path of 1,000 dots costs #{small_cost} reductions, 2,000 dots cost #{large_cost}"
  end

  # BR-6 (medium). A regular expression group with nested quantifiers
  # backtracked exponentially. 25 characters reached the match limit of
  # PCRE2.
  test "BR-6: a group with nested quantifiers costs linear time" do
    pattern = URLPattern.new(%{pathname: "/((?:a+)+)"})
    small_path = "/" <> String.duplicate("a", 16) <> "!"
    large_path = "/" <> String.duplicate("a", 20) <> "!"

    small_cost = Cost.reductions(fn -> URLPattern.test(pattern, %{pathname: small_path}) end)
    large_cost = Cost.reductions(fn -> URLPattern.test(pattern, %{pathname: large_path}) end)

    assert large_cost < 2 * small_cost,
           "16 letters cost #{small_cost} reductions, 20 letters cost #{large_cost}"
  end

  # BR-6 (medium). At the match limit, `:re.run/3` gave `:nomatch` without
  # an error. ECMAScript matches the second alternative.
  test "BR-6: the match limit does not change the result of a match" do
    pattern = URLPattern.new(%{pathname: "/((?:a+)+b|.*)"})

    assert URLPattern.test(pattern, %{pathname: "/aaaaa!"})
    assert URLPattern.test(pattern, %{pathname: "/" <> String.duplicate("a", 30) <> "!"})
  end

  # BR-7 (medium). "Add a part" looked for the name of each new group in
  # the list of all the parts: the cost of a pattern string with n groups
  # was quadratic.
  test "BR-7: the compile of a pattern with many groups costs linear time" do
    small = Enum.map_join(1..1_000, fn index -> "/:s#{index}" end)
    large = Enum.map_join(1..2_000, fn index -> "/:l#{index}" end)

    small_cost = Cost.reductions(fn -> URLPattern.new(%{pathname: small}) end)
    large_cost = Cost.reductions(fn -> URLPattern.new(%{pathname: large}) end)

    assert large_cost < 2.5 * small_cost,
           "1,000 groups cost #{small_cost} reductions, 2,000 groups cost #{large_cost}"
  end

  # ---------------------------------------------------------------------------
  # BR-9: integers from long digit strings
  # ---------------------------------------------------------------------------

  # BR-9 (medium). The IPv4 number parser, the port setter, and the port of
  # URLPattern gave each digit string to `String.to_integer/1`. The cost
  # is more than linear, and from approximately 2,000,000 digits the
  # function raises `SystemLimitError`. The Standards return failure.
  test "BR-9: a URL with a number of two million digits is a failure, not an exception" do
    digits = String.duplicate("9", 2_100_000)
    url = Web.URL.new("http://a/")
    pattern = URLPattern.new(%{pathname: "/*"})

    outcomes = %{
      parse_ipv4: outcome(fn -> Web.URL.parse("http://" <> digits <> "/") end),
      parse_hex_ipv4: outcome(fn -> Web.URL.parse("http://0x" <> digits <> "/") end),
      port_setter: outcome(fn -> url |> Web.URL.port(digits) |> Web.URL.port() end),
      hostname_setter: outcome(fn -> url |> Web.URL.hostname(digits) |> Web.URL.hostname() end),
      url_pattern_test: outcome(fn -> URLPattern.test(pattern, %{port: digits}) end)
    }

    assert outcomes == %{
             parse_ipv4: {:ok, nil},
             parse_hex_ipv4: {:ok, nil},
             port_setter: {:ok, ""},
             hostname_setter: {:ok, "a"},
             url_pattern_test: {:ok, false}
           }
  end

  # ---------------------------------------------------------------------------
  # BR-12: Percent signs without two hex digits
  # ---------------------------------------------------------------------------

  # BR-12 (high). For a "%" that has no two hex digits after it, the
  # encoder of the path, the query, and the fragment made the remaining
  # input again (`<<a::utf8, b::utf8, rest::binary>>`). Each "%" copied
  # all the remaining input: the cost was quadratic. A server that sent 20
  # redirects with a field `location` of "/" and 250,000 "%" used 17 s of
  # CPU for one fetch.
  test "BR-12: a URL with many percent signs costs linear time" do
    small_url = "http://a.example/" <> String.duplicate("%", 40_000)
    large_url = "http://a.example/" <> String.duplicate("%", 80_000)

    small_cost = Cost.reductions(fn -> Web.URL.parse(small_url) end)
    large_cost = Cost.reductions(fn -> Web.URL.parse(large_url) end)

    assert large_cost < 2.5 * small_cost,
           "40,000 percent signs cost #{small_cost} reductions, 80,000 cost #{large_cost}"
  end
end
