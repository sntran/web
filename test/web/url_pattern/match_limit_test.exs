defmodule Web.URLPattern.MatchLimitTest do
  # The setting `url_pattern_match_limit` is global: the tests of this
  # module do not run at the same time as other tests.
  use ExUnit.Case, async: false

  alias Web.URLPattern

  setup do
    previous = Application.fetch_env(:web, :url_pattern_match_limit)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:web, :url_pattern_match_limit, value)
        :error -> Application.delete_env(:web, :url_pattern_match_limit)
      end
    end)
  end

  # A lookahead needs the backtracking matcher. The nested quantifier costs
  # exponential time when the input does not match.
  defp pattern, do: URLPattern.new(%{pathname: "/((?:a+)+(?=b)b?)"})

  test "a match that needs more steps than the limit raises Web.RangeError" do
    pattern = pattern()

    assert URLPattern.test(pattern, %{pathname: "/aaab"})
    assert URLPattern.exec(pattern, %{pathname: "/aaab"}).pathname.groups == %{"0" => "aaab"}

    assert_raise Web.RangeError, ~r/1000000 steps/, fn ->
      URLPattern.test(pattern, %{pathname: "/" <> String.duplicate("a", 40) <> "!"})
    end
  end

  test "the setting url_pattern_match_limit changes the limit" do
    pattern = pattern()
    input = %{pathname: "/" <> String.duplicate("a", 12) <> "!"}
    refute URLPattern.test(pattern, input)

    Application.put_env(:web, :url_pattern_match_limit, 100)

    assert_raise Web.RangeError, ~r/more than 100 steps/, fn ->
      URLPattern.exec(pattern, input)
    end

    assert URLPattern.test(pattern, %{pathname: "/ab"})
  end

  # These patterns need no backtracking. The count of their states, or the
  # depth of their quantifiers, multiplies the time of each character.
  defp large_patterns do
    nested = String.duplicate("(?:", 200) <> "a" <> String.duplicate(")*", 200)

    for source <- [String.duplicate("a*", 480), nested],
        do: URLPattern.new(%{pathname: "/:x(#{source}b)"})
  end

  test "the limit is also for a pattern that needs no backtracking" do
    input = "https://example.com/" <> String.duplicate("a", 7_900)

    for pattern <- large_patterns() do
      assert URLPattern.test(pattern, "https://example.com/aaab")

      for function <- [&URLPattern.test/2, &URLPattern.exec/2] do
        error = assert_raise Web.RangeError, fn -> function.(pattern, input) end
        assert error.message =~ "more than 1000000 steps"
        assert error.message =~ "url_pattern_match_limit"
      end
    end
  end

  test "the setting url_pattern_match_limit changes the limit of a pattern that needs no backtracking" do
    [pattern, _nested] = large_patterns()
    input = %{pathname: "/" <> String.duplicate("a", 100) <> "b!"}
    refute URLPattern.test(pattern, input)

    Application.put_env(:web, :url_pattern_match_limit, 5_000)

    assert_raise Web.RangeError, ~r/more than 5000 steps/, fn ->
      URLPattern.test(pattern, input)
    end
  end

  test "a long input is no error for a usual pattern, also with a small limit" do
    Application.put_env(:web, :url_pattern_match_limit, 1)
    data = String.duplicate("aGVs", 10_000)
    pattern = URLPattern.new(%{protocol: "data", pathname: ":type/:subtype;base64,:data"})
    result = URLPattern.exec(pattern, "data:image/png;base64," <> data)
    assert result.pathname.groups == %{"type" => "image", "subtype" => "png", "data" => data}

    segments = String.duplicate("a.", 10_000)
    refute URLPattern.test(URLPattern.new(%{pathname: "/:a.:b.:c"}), %{pathname: "/#{segments}/"})
  end
end
