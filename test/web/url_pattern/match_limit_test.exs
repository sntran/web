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
end
