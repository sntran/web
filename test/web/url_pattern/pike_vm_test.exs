defmodule Web.URLPattern.PikeVMTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Test.{Cost, QuickJS}
  alias Web.URLPattern.{PikeVM, RegExp}

  # A limit that no test comes to.
  @no_limit 1_000_000_000

  # The groups of a match as strings, with `nil` for a group that does not
  # take part.
  defp strings(:nomatch, _input, _groups), do: nil

  defp strings({:match, captures}, input, groups) do
    captures
    |> Enum.concat(List.duplicate({-1, 0}, groups + 1 - length(captures)))
    |> Enum.map(fn
      {-1, 0} -> nil
      {start, length} -> binary_part(input, start, length)
    end)
  end

  # The results of `RegExp.prototype.exec` of ECMAScript (QuickJS
  # 2026-06-04), with the flags "vd", or "vdi" when the second element is
  # true.
  @ecmascript [
    {"(a|ab)(c|bcd)(d*)", false, "abcd", ["abcd", "a", "bcd", ""]},
    {"(a*)*", false, "b", ["", nil]},
    {"(a*)+", false, "b", ["", ""]},
    {"(?:(a)|b)+", false, "ab", ["ab", nil]},
    {"(z)((a+)?(b+)?(c))*", false, "zaacbbbcac", ["zaacbbbcac", "z", "ac", "a", nil, "c"]},
    {"(a+?)(a*)", false, "aaa", ["aaa", "a", "aa"]},
    {"(a+)(a*?)", false, "aaa", ["aaa", "aaa", ""]},
    {"(?:a|())*", false, "aab", ["aa", nil]},
    {"(?:()|a)*", false, "aab", ["aa", nil]},
    {"(a?)*?b", false, "aab", ["aab", "a"]},
    {"(?:a?){2,}b", false, "b", ["b"]},
    {"(a){2,3}", false, "aaaa", ["aaa", "a"]},
    {"(a){2,3}?", false, "aaaa", ["aa", "a"]},
    {"x(a|b)??y", false, "xby", ["xby", "b"]},
    {"\\bfoo\\b", false, "a foo b", ["foo"]},
    {"\\Boo\\B", false, "foo fooo", ["oo"]},
    {"(?m:^b$)", false, "a\nb\nc", ["b"]},
    {"(?m:^)b", false, "a\u{2028}b", ["b"]},
    {"a$", false, "a\nb", nil},
    {"^a|b", false, "cab", ["b"]},
    {"(?i:k)+", false, "kK\u{212A}", ["kK\u{212A}"]},
    {"(?i:s)+", false, "sS\u{17F}", ["sS\u{17F}"]},
    {"(?i:[k-l])+", false, "KlL\u{212A}", ["KlL\u{212A}"]},
    {"(?i:[^k])", false, "K\u{212A}x", ["x"]},
    {"(?i:[0-9_])+", false, "09_", ["09_"]},
    {"(?i:\u{E9})+", false, "\u{C9}\u{E9}", ["\u{C9}\u{E9}"]},
    {"[\u{3B1}-\u{3C9}]+", false, "x\u{3B1}\u{3B2}\u{3B3}", ["\u{3B1}\u{3B2}\u{3B3}"]},
    {"[^a]", false, "a\u{E9}", ["\u{E9}"]},
    {"\\p{L}+", false, "1\u{E9}a", ["\u{E9}a"]},
    {"\\W+", false, "a\u{E9}\u{E8}b", ["\u{E9}\u{E8}"]},
    {"\\D\\d", false, "a1", ["a1"]},
    {"\\s+", false, "a \u{2028}\u{A0}b", [" \u{2028}\u{A0}"]},
    {"(?s:.)", false, "\n", ["\n"]},
    {".", false, "\n\u{E9}", ["\u{E9}"]},
    {"x*", false, "", [""]},
    {"(a)|(b)", false, "b", ["b", nil, "b"]},
    {"(?:(a)|(b))*", false, "ab", ["ab", nil, "b"]},
    {"((a)|b)*", false, "ab", ["ab", "b", nil]},
    {"(?:a|b)*?c", false, "abc", ["abc"]},
    {"(?<n>a)(?<m>b)?", false, "a", ["a", "a", nil]},
    {"a{0}", false, "a", [""]},
    {"(?:a*)*b", false, "aaab", ["aaab"]},
    {"(?:a*?)+?b", false, "aab", ["aab"]},
    {"(a|)+", false, "aa", ["aa", "a"]},
    {"(|a)+", false, "aa", ["aa", "a"]},
    {"(?:\\b|a)+", false, "ab", ["a"]},
    {"[\\q{a}b]+", false, "ab", ["ab"]},
    {"\\u{1F600}+", false, "\u{1F600}\u{1F600}", ["\u{1F600}\u{1F600}"]},
    {"(?i:A)", true, "a", ["a"]},
    {"[a-c]", true, "B", ["B"]}
  ]

  test "gives the groups of ECMAScript" do
    for {source, ignore_case, input, expected} <- @ecmascript do
      regex = RegExp.compile!(source, ignore_case)
      assert regex.program != nil, source

      assert {source, input,
              strings(PikeVM.run(regex.program, input, @no_limit), input, regex.groups)} ==
               {source, input, expected}

      assert {source, input, strings(RegExp.exec(regex, input), input, regex.groups)} ==
               {source, input, expected}
    end
  end

  test "complement/1 gives the code points that are in no range" do
    assert PikeVM.complement([]) == [{0, 0x10FFFF}]
    assert PikeVM.complement([{0, 0x10FFFF}]) == []

    assert PikeVM.complement([{?b, ?c}, {?a, ?a}, {?x, ?z}]) == [
             {0, ?`},
             {?d, ?w},
             {?{, 0x10FFFF}
           ]
  end

  test "compile/2 gives nil for a program that is too large" do
    # A repeat of a repeat: 10,000 copies of the atom.
    regex = RegExp.compile!("(?:a{100}){100}", false)
    assert regex.program == nil
    assert RegExp.exec(regex, String.duplicate("a", 9_999)) == :nomatch
    assert RegExp.exec(regex, String.duplicate("a", 10_000)) == {:match, [{0, 10_000}]}

    assert RegExp.compile!("(?:a{10}){10}", false).program != nil
  end

  test "costs linear time in the length of the input" do
    for {source, unit, tail} <- [
          {"^/([^\\/]+?)\\.([^\\/]+?)$", ".", "/"},
          {"^/([^\\/]+?)-([^\\/]+?)-([^\\/]+?)$", "-", "/"},
          {"((?:a+)+)b", "a", "!"},
          {"(?:(a*)*)*c", "a", "!"},
          {"(?:a|a)*b", "a", "!"}
        ] do
      %{program: program} = RegExp.compile!(source, false)
      small = "/" <> String.duplicate(unit, 2_000) <> tail
      large = "/" <> String.duplicate(unit, 4_000) <> tail

      assert PikeVM.run(program, small, @no_limit) == :nomatch
      small_cost = Cost.reductions(fn -> PikeVM.run(program, small, @no_limit) end)
      large_cost = Cost.reductions(fn -> PikeVM.run(program, large, @no_limit) end)
      assert large_cost < 2.5 * small_cost, "#{source}: #{small_cost}, #{large_cost}"
    end
  end

  # ---------------------------------------------------------------------------
  # Random patterns
  # ---------------------------------------------------------------------------

  @atoms ["a", "b", "A", ".", "[ab]", "[^a]", "\\w", "\\W", "\\d", "\\s", "(?:)", "(a*)"] ++
           ["(?:a|ab)", "(?:ab|a)", "(a|)", "\\b", "\\B", "^", "$", "(?m:^)", "(?m:$)"] ++
           ["(?s:.)", "(?i:a)", "(?-i:a)", "\\u{E9}", "[\\u{E8}-\\u{EA}]", "[[a-c]--b]"]

  @quantifiers ["", "", "*", "+", "?", "*?", "+?", "??", "{0,2}", "{1,2}", "{2}", "{2,}"] ++
                 ["{0,2}?", "{1,3}?"]

  defp pattern do
    tree(member_of(@atoms), fn child ->
      one_of([
        map({child, child}, fn {left, right} -> left <> right end),
        map({child, child}, fn {left, right} -> left <> "|" <> right end),
        map({child, member_of(@quantifiers)}, fn {inner, q} -> "(" <> inner <> ")" <> q end),
        map({child, member_of(@quantifiers)}, fn {inner, q} -> "(?:" <> inner <> ")" <> q end),
        map({child, member_of(@quantifiers)}, fn {inner, q} -> "(?:" <> inner <> "|)" <> q end),
        map(child, &("(?i:" <> &1 <> ")"))
      ])
    end)
  end

  defp input, do: string([?a, ?b, ?A, ?\n, ?\s, ?1, ?é], max_length: 8)

  # A pattern where `:re` gives the groups of ECMAScript: `exec/2` uses
  # `:re` first for it.
  property "the Pike VM gives the result of :re for a safe pattern" do
    check all(source <- pattern(), input <- input(), ignore_case <- boolean(), max_runs: 500) do
      regex = RegExp.compile!(source, ignore_case)

      if regex.fast do
        expected =
          case :re.run(input, regex.pcre, [{:capture, :all, :index}]) do
            {:match, captures} ->
              {:match, captures ++ List.duplicate({-1, 0}, regex.groups + 1 - length(captures))}

            :nomatch ->
              :nomatch
          end

        assert PikeVM.run(regex.program, input, @no_limit) == expected
      end
    end
  end

  # The count of the steps of a match: the least limit that is sufficient.
  defp steps(program, input) do
    1
    |> Stream.iterate(&(&1 * 2))
    |> Enum.find(&(PikeVM.run(program, input, &1) != :limit))
    |> then(&least(program, input, div(&1, 2), &1))
  end

  # `low` is not sufficient, and `high` is.
  defp least(_program, _input, low, high) when high - low <= 1, do: high

  defp least(program, input, low, high) do
    middle = div(low + high, 2)

    if PikeVM.run(program, input, middle) == :limit,
      do: least(program, input, middle, high),
      else: least(program, input, low, middle)
  end

  property "a limit gives the same result, or no result" do
    check all(source <- pattern(), input <- input(), max_runs: 300) do
      program = RegExp.compile!(source, false).program

      if program do
        result = PikeVM.run(program, input, @no_limit)
        steps = steps(program, input)

        # Each position has each state of the program one time, at most. An
        # expression with no `^` starts again at each position.
        positions = String.length(input) + 1
        assert steps <= 2 * positions * tuple_size(program.code) * program.width

        for limit <- 1..(steps + 2) do
          assert PikeVM.run(program, input, limit) == if(limit < steps, do: :limit, else: result)
        end
      end
    end
  end

  test "the steps are the states of the pattern at each character" do
    steps = fn source, length ->
      steps(RegExp.compile!(source, false).program, String.duplicate("a", length))
    end

    # The program is `save, bol, char, eol, save, match`. A thread is at the
    # first three before the "a", and at the others after it.
    assert steps.("^a$", 1) == 6

    # With no `^`, a match starts at each position: the program is `save,
    # char, save, match`. The three positions start with two states each, and
    # the "a" adds two.
    assert steps(RegExp.compile!("a", false).program, "ba") == 8

    # One more `a*` adds the same count of steps for each character.
    for count <- [10, 50] do
      source = &("^" <> String.duplicate("a*", &1) <> "b$")
      assert steps.(source.(count), 100) in (count * 100)..(5 * count * 100)

      assert_in_delta steps.(source.(count), 200) / steps.(source.(count), 100), 2, 0.05
      assert_in_delta steps.(source.(2 * count), 100) / steps.(source.(count), 100), 2, 0.2
    end
  end

  test "a limit ends a match with a large pattern, also at the first character" do
    nested = String.duplicate("(?:", 200) <> "a" <> String.duplicate(")*", 200)

    for source <- [String.duplicate("a*", 2_000), nested, String.duplicate(nested, 5)] do
      %{program: program} = RegExp.compile!("^" <> source <> "b$", false)
      cost = &Cost.reductions(fn -> :limit = PikeVM.run(program, &1, 20_000) end)
      small = cost.(String.duplicate("a", 200))
      large = cost.(String.duplicate("a", 20_000))
      # The cost depends on the limit, and not on the input.
      assert large < 1.2 * small, "#{small}, #{large}"
      assert large < 100 * 20_000, "#{large}"
    end
  end

  # The start and the length of each group in UTF-16 code units, as
  # ECMAScript gives them.
  defp code_units(:nomatch, _input, _groups), do: nil

  defp code_units({:match, captures}, input, groups) do
    captures
    |> Enum.concat(List.duplicate({-1, 0}, groups + 1 - length(captures)))
    |> Enum.map(fn
      {-1, 0} ->
        nil

      {start, length} ->
        [
          utf16_length(binary_part(input, 0, start)),
          utf16_length(binary_part(input, start, length))
        ]
    end)
  end

  defp utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

  @tag :tmp_dir
  property "exec/2 gives the result of ECMAScript (QuickJS) for random patterns", %{
    tmp_dir: tmp_dir
  } do
    script = Path.join(tmp_dir, "exec.js")

    File.write!(script, """
    var cases = JSON.parse(std.loadFile(scriptArgs[1]));
    std.out.puts(JSON.stringify(cases.map(function (c) {
      var m = new RegExp(c[0], c[2] ? "vdi" : "vd").exec(c[1]);
      return m && m.indices.map(function (x) { return x ? [x[0], x[1] - x[0]] : null; });
    })));
    """)

    check all(
            cases <- list_of(tuple({pattern(), input(), boolean()}), length: 200),
            max_runs: 5
          ) do
      data = Path.join(tmp_dir, "cases.json")
      File.write!(data, JSON.encode!(Enum.map(cases, &Tuple.to_list/1)))
      {output, 0} = System.cmd(QuickJS.path!(), ["--std", script, data])

      for {{source, input, ignore_case}, expected} <- Enum.zip(cases, JSON.decode!(output)) do
        regex = RegExp.compile!(source, ignore_case)
        actual = code_units(RegExp.exec(regex, input), input, regex.groups)
        assert {source, input, ignore_case, actual} == {source, input, ignore_case, expected}
      end
    end
  end
end
