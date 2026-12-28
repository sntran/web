defmodule Web.URLPattern.RegExpTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.URLPattern
  alias Web.URLPattern.RegExp

  @alphabet ~c"abcdefgh01234"

  defp matches?(source, text, ignore_case \\ false),
    do: RegExp.exec(RegExp.compile!("^(?:" <> source <> ")$", ignore_case), text) != :nomatch

  # The set of the characters of the alphabet that a class matches.
  defp matched(source) do
    for char <- @alphabet, matches?(source, <<char>>), into: MapSet.new(), do: char
  end

  describe "translate!/1" do
    test "keeps the syntax that PCRE2 reads in the same way" do
      for source <-
            ["a|b", "(?:a)", "(?<n>a)\\k<n>", "(?=a)", "(?!a)", "(?<=a)", "(?<!a)", "^$"] ++
              ["\\d\\D\\w\\W\\b\\B", "a*?b+?c??", "a{2}b{2,}c{2,3}?", "(?i:a)", "(?-i:a)"] do
        assert RegExp.translate!(source) == source
      end
    end

    test "writes the escapes of ECMAScript in the syntax of PCRE2" do
      for {source, pcre} <- [
            {"\\u0041", "A"},
            {"\\u{1F600}", "\\x{1F600}"},
            {"\\uD83D\\uDE00", "\\x{1F600}"},
            {"\\x41\\x2e", "A\\x{2E}"},
            {"\\cJ", "\\x{A}"},
            {"\\0", "\\x{0}"},
            {"\\f\\n\\r\\t\\v", "\\x{C}\\x{A}\\x{D}\\x{9}\\x{B}"},
            {"\\/\\.", "\\x{2F}\\x{2E}"},
            {"(a)\\1", "(a)\\g{1}"},
            {"\\p{Letter}\\P{gc=Lu}", "\\p{L}\\P{Lu}"},
            {"\\p{Script=Greek}\\p{Script_Extensions=Latn}", "\\p{sc=Greek}\\p{scx=Latn}"},
            {"\\p{ID_Start}", "\\p{ID_Start}"},
            {"é", "\\x{E9}"}
          ] do
        assert RegExp.translate!(source) == pcre
      end
    end

    test "gives the matches of ECMAScript" do
      assert matches?("\\u0041", "A")
      refute matches?(".", "\n")
      refute matches?(".", "\u2028")
      assert matches?(".", "é")
      assert matches?("(?s:.)", "\n")
      assert matches?("(?s:(?-s:.)|x)", "x")
      refute matches?("(?s:(?-s:.))", "\n")
      assert matches?("\\s", "\u00A0")
      assert matches?("\\s", "\uFEFF")
      refute matches?("\\s", "a")
      assert matches?("\\S", "a")
      assert matches?("\\uD83D\\uDE00", "😀")
      refute matches?("\\uD83D", "😀")
      assert matches?("\\p{Script=Greek}+", "αβ")
      refute matches?("a", "a\n")
      assert matches?("A", "a", true)
      refute matches?("A", "a")
    end

    test "raises TypeError for the syntax that ECMAScript refuses" do
      for source <-
            ["\\H", "\\m", "\\-", "\\A", "\\z", "\\x4", "\\c1", "\\01", "\\u12", "\\u{110000}"] ++
              ["\\u{}", "\\u{1G}", "\\k", "\\k<y>", "\\k<1>", "\\k<a", "(a)\\2", "\\p{}", "\\p{L"] ++
              ["\\p{Foo=Bar}", "\\p{a-b}", "(?R)", "(?0)", "(?P<n>a)", "(?ii:a)", "(?-:a)"] ++
              ["(?x:a)", "(?i-i:a)", "(?<1a>x)", "(?<x>a)(?<x>b)", "(?<x", "(", ")", "a)"] ++
              ["a**", "*a", "a|*", "{", "}", "]", "a{", "a{2,1}", "(?=a)*", "(?<=a)+", "^*"] ++
              ["\\b+", "\\p{UnknownProperty}"] do
        assert_raise Web.TypeError, fn -> RegExp.compile!(source, false) end
      end
    end
  end

  describe "a class of the flag v" do
    test "has the escapes of a class" do
      assert RegExp.translate!("[a-z\\d]") == "[\\x{61}-\\x{7A}\\d]"
      assert RegExp.translate!("[\\-\\&\\b\\]]") == "[\\x{2D}\\x{26}\\x{8}\\x{5D}]"
      assert RegExp.translate!("[\\p{L}\\P{Nd}]") == "[\\p{L}\\P{Nd}]"
      assert matched("[\\s\\d]") == MapSet.new(~c"01234")
      assert matched("[\\S--[a-e]]") == MapSet.new(~c"fgh01234")
    end

    test "matches nothing when empty, and each character when negated and empty" do
      refute matches?("[]", "a")
      assert matches?("[^]", "\n")
    end

    test "matches the strings of \\q" do
      assert matches?("[\\q{abc|d}x]", "abc")
      assert matches?("[\\q{abc|d}x]", "x")
      refute matches?("[\\q{abc|d}x]", "ab")
      assert matches?("[\\q{}]", "")
      assert matches?("[[a-c]--\\q{b}]", "a")
      refute matches?("[[a-c]--\\q{b}]", "b")
    end

    test "matches a surrogate never" do
      refute matches?("[\\uD800]", "a")
      refute matches?("[\\uD800a]", "b")
    end

    test "raises TypeError for the syntax that the flag v refuses" do
      for source <-
            [
              "[",
              "[a-",
              "[a-]",
              "[ab--c]",
              "[a-c--b]",
              "[(]",
              "[)]",
              "[{]",
              "[}]",
              "[/]",
              "[|]",
              "[a&&b-c]",
              "[ab&&c]"
            ] ++
              ["[a--b&&c]", "[a&&&b]", "[a!!b]", "[a&&]", "[z-a]", "[\\q{a]", "[\\q{\\uD800}]"] ++
              ["[\\uD800-a]", "[\\", "[\\H]"] do
        assert_raise Web.TypeError, fn -> RegExp.compile!(source, false) end
      end
    end

    test "gives the sets of the flag v" do
      assert matched("[[a-h]--a]") == MapSet.new(~c"bcdefgh")
      assert matched("[\\d&&[0-1]]") == MapSet.new(~c"01")
      assert matched("[[a-h]--[aeh]--c]") == MapSet.new(~c"bdfg")
      assert matched("[[a-f]&&[d-h]&&[^e]]") == MapSet.new(~c"df")
      assert matched("[^[a-c][0-9]]") == MapSet.new(~c"defgh")
      assert matched("[^[a-c]&&[b-h]]") == MapSet.new(~c"adefgh01234")
      assert matched("[a[c-e]0]") == MapSet.new(~c"acde0")
      assert matched("[[[a-h]--[c-f]]&&[a-d]]") == MapSet.new(~c"ab")
      assert matched("[\\p{L}--[a-d]]") == MapSet.new(~c"efgh")
    end

    # A class expression as data, with its text in the syntax of the flag v
    # and the set of the characters that it matches.
    defp class_expression do
      # The characters of a leaf have no repeat. `uniq_list_of/2` is not
      # applicable: on an alphabet that is small, it stops with an error
      # after 10 repeats in sequence.
      leaf =
        gen all(chars <- list_of(member_of(@alphabet), min_length: 1, max_length: 5)) do
          chars = Enum.uniq(chars)
          {"[" <> List.to_string(chars) <> "]", MapSet.new(chars)}
        end

      tree(leaf, fn child ->
        one_of([
          gen all({left, left_set} <- child, {right, right_set} <- child) do
            {"[" <> left <> "--" <> right <> "]", MapSet.difference(left_set, right_set)}
          end,
          gen all({left, left_set} <- child, {right, right_set} <- child) do
            {"[" <> left <> "&&" <> right <> "]", MapSet.intersection(left_set, right_set)}
          end,
          gen all({left, left_set} <- child, {right, right_set} <- child) do
            {"[" <> left <> right <> "]", MapSet.union(left_set, right_set)}
          end,
          gen all({inner, inner_set} <- child) do
            {"[^" <> inner <> "]", MapSet.difference(MapSet.new(@alphabet), inner_set)}
          end
        ])
      end)
    end

    property "gives the same set as the operators of the flag v, for each expression" do
      check all({source, expected} <- class_expression(), max_runs: 200) do
        assert matched(source) == expected
      end
    end
  end

  describe "a URL pattern" do
    test "accepts a subtraction and an intersection in a group" do
      consonants = URLPattern.new(%{pathname: "/([[a-z]--[aeiou]]+)"})
      assert URLPattern.test(consonants, %{pathname: "/bcd"})
      refute URLPattern.test(consonants, %{pathname: "/bad"})

      low_digits = URLPattern.new(%{pathname: "/([\\d&&[0-4]]+)"})
      assert URLPattern.test(low_digits, %{pathname: "/0421"})
      refute URLPattern.test(low_digits, %{pathname: "/0451"})
    end

    test "refuses a class that has no end" do
      assert_raise Web.TypeError, fn -> URLPattern.new(%{pathname: "/([[a-z]--a)"}) end
    end
  end

  describe "a number in the source" do
    test "can have leading zeros, and has no conversion of more digits than a valid value has" do
      assert matches?("\\u{0000000041}", "A")
      assert matches?("a\\u{000}", "a\0")
      assert matches?("a{0002}", "aa")
      assert matches?("a{000,0001}", "")
      assert RegExp.compile!("a{00065535}", false).program == nil

      zeros = String.duplicate("0", 100_000)
      assert matches?("\\u{" <> zeros <> "42}", "B")
      assert matches?("a{" <> zeros <> "3}", "aaa")
    end

    test "raises TypeError for a value that is too large" do
      # PCRE2 refuses a bound of more than 65,535.
      for source <-
            ["a{65536}", "a{1,123456}", "\\u{1234567}", "\\u{110000}"] ++
              ["a{" <> String.duplicate("9", 2_100_000) <> "}"] ++
              ["\\u{" <> String.duplicate("f", 2_100_000) <> "}"] do
        assert_raise Web.TypeError, fn -> RegExp.compile!(source, false) end
      end
    end
  end

  describe "exec/2" do
    test "gives the result of the Pike VM when :re comes to its step limit" do
      # The first alternative costs quadratic time in :re, and fails.
      regex = RegExp.compile!("^(?:([^\\/]+?)\\.([^\\/]+?)!)?(.*)$", false)
      assert regex.fast
      input = String.duplicate(".", 1_000)

      assert {:error, :match_limit} =
               :re.run(input, regex.pcre, [:report_errors, {:match_limit, 10_000}])

      assert RegExp.exec(regex, input) == {:match, [{0, 1_000}, {-1, 0}, {-1, 0}, {0, 1_000}]}
    end

    test "uses the Pike VM for a pattern with a group in a repeat" do
      # :re keeps the group of an earlier iteration. ECMAScript clears it.
      regex = RegExp.compile!("(?:(a)|b)+", false)
      refute regex.fast
      assert {:match, [{0, 2}, {0, 1}]} = :re.run("ab", regex.pcre, [{:capture, :all, :index}])
      assert RegExp.exec(regex, "ab") == {:match, [{0, 2}, {-1, 0}]}
    end

    test "uses :re for a backreference, a lookaround, and a string of a class" do
      for {source, input, expected} <- [
            {"(a)\\1", "aa", {:match, [{0, 2}, {0, 1}]}},
            {"(?<n>a)\\k<n>", "aa", {:match, [{0, 2}, {0, 1}]}},
            {"a(?=b)", "ab", {:match, [{0, 1}]}},
            {"(?<!b)a", "ba", :nomatch},
            {"[\\q{ab|c}]+", "abc", {:match, [{0, 3}]}}
          ] do
        regex = RegExp.compile!(source, false)
        assert regex.program == nil
        assert RegExp.exec(regex, input) == expected
      end
    end

    test "raises Web.RangeError when :re needs more steps than the limit, and never gives a wrong result" do
      regex = RegExp.compile!("^(?:(a+)+b|\\1.*)$", false)
      assert regex.program == nil
      assert RegExp.exec(regex, "aaab") == {:match, [{0, 4}, {0, 3}]}

      error =
        assert_raise Web.RangeError, fn ->
          RegExp.exec(regex, String.duplicate("a", 40) <> "!")
        end

      assert error.message =~ "1000000 steps"
      assert error.message =~ "url_pattern_match_limit"
    end
  end
end
