defmodule Web.URLPattern.ErrorMessageTest do
  # The message of an error of a pattern tells the component, the group,
  # the place, and the reason. The Standard gives only a `TypeError`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.URLPattern
  alias Web.URLPattern.{Parser, RegExp}

  defp pathname_error(pathname),
    do: assert_raise(Web.TypeError, fn -> URLPattern.new(%{pathname: pathname}) end).message

  defp regexp_error(source),
    do: assert_raise(Web.TypeError, fn -> RegExp.compile!(source, false) end).message

  describe "a pattern string" do
    test "tells the place and the reason of an error of the tokenizer" do
      for {pathname, message} <- [
            {"/a\\", ~S|is not valid at character 3: the "\" has no character after it.|},
            {"/:", ~S|is not valid at character 2: the ":" has no name after it.|},
            {"/()", ~S|is not valid at character 2: the regular expression in "()" is empty.|},
            {"/(a", ~S|is not valid at the end: the "(" at character 2 has no ")".|},
            {"/(é)",
             "is not valid at character 3: a regular expression can have only ASCII characters."},
            {"/(?a)",
             ~S|is not valid at character 3: a regular expression cannot start with "?".|},
            {"/(a\\é)",
             ~S|is not valid at character 4: a "\" in a regular expression needs an ASCII | <>
               ~S|character after it.|},
            {"/(a(b))",
             ~S|is not valid at character 4: a "(" in a regular expression needs a "?" after | <>
               ~S|it, as in "(?:".|}
          ] do
        assert pathname_error(pathname) == "The pathname pattern #{inspect(pathname)} " <> message
      end
    end

    test "tells the place and the reason of an error of the parser" do
      for {pathname, message} <- [
            {"/{a", ~S|is not valid at the end: a "{" has no "}".|},
            {"/{a{b}}",
             ~S|is not valid at character 4: a group in "{" and "}" cannot have "{" at this place.|},
            {"/a}", ~S|is not valid at character 3: a "}" has no "{".|},
            {"/a?",
             ~S|is not valid at character 3: the modifier "?" has no group before it, as in | <>
               ~S|"{text}?".|},
            {"/:id/:id", ~S|is not valid at character 6: it has the group name "id" two times.|}
          ] do
        assert pathname_error(pathname) == "The pathname pattern #{inspect(pathname)} " <> message
      end
    end

    test "names the component of the error" do
      assert_raise Web.TypeError,
                   ~r/^The hostname pattern "a\?b" is not valid at character 2/,
                   fn ->
                     URLPattern.new(%{hostname: "a?b"})
                   end

      assert_raise Web.TypeError,
                   ~r/^The search pattern "\(é\)" is not valid at character 2/,
                   fn ->
                     URLPattern.new("https://example.com/?(é)")
                   end

      assert_raise Web.TypeError, ~r/^The protocol pattern "\(a" is not valid at the end/, fn ->
        URLPattern.new(%{protocol: "(a"})
      end
    end

    test "with no component, is a pattern string" do
      assert_raise Web.TypeError,
                   ~S|The pattern string "(a" is not valid at the end: the "(" at character 1 has no ")".|,
                   fn -> Parser.tokenize("(a", :strict) end
    end

    test "tells the value of a fixed text that is not valid" do
      assert_raise Web.TypeError, ~S|The hostname "a b" is not valid.|, fn ->
        URLPattern.new(%{hostname: "a b"})
      end

      assert_raise Web.TypeError, ~S|The port "100000" is not valid.|, fn ->
        URLPattern.new(%{port: "100000"})
      end

      assert_raise Web.TypeError, ~S|The protocol "a b" is not valid.|, fn ->
        URLPattern.new(%{protocol: "a b"})
      end
    end
  end

  describe "a regular expression of a group" do
    # A `/` in a class needs a `\` with the flag `v`: the error that is easy
    # to make.
    test "tells the group, the place in the regular expression, and the reason" do
      assert pathname_error("/books/:id([^/]+)") ==
               ~S|The regular expression "[^/]+" of the group "id" in the pathname pattern | <>
                 ~S|"/books/:id([^/]+)" is not valid at character 3: a "/" in a class needs a | <>
                 ~S|"\" before it.|

      assert URLPattern.test(URLPattern.new(%{pathname: "/books/:id([^\\/]+)"}), %{
               pathname: "/books/7"
             })
    end

    test "tells the reason of each error" do
      for {regexp, place, reason} <- [
            {"\\b+", 3, "an assertion cannot have a quantifier"},
            {"(?<a>x)(?<a>y)", 11, ~S|the expression has the group name "a" two times|},
            {"*", 1, ~S|the quantifier "*" has no atom before it: use "\*" for the character|},
            {"]", 1, ~S|the character "]" needs a "\" before it|},
            {"(?x:a)", 3, "the modifiers of the group are not valid"},
            {"a{", 2, ~S|the "{" is not a quantifier: use "\{" for the character|},
            {"a{2,1}", 2, "the numbers of the quantifier are not in order"},
            {"a{1000000}", 2, "a number of the quantifier is too large"},
            {"\\k<1>", 4, ~S|the group name "1" is not valid|},
            {"\\m", 1, ~S|the escape "\m" is not valid|},
            {"[ab&&c]", 4,
             ~S|a class cannot have "&&" after two or more items: put the items in a class, | <>
               ~S|as in "[[ab]&&c]"|},
            {"[a--b-c]", 6, ~S|a class with "--" needs "--" or "]" after each operand|},
            {"[a&&]", 5, ~S|the "&&" has no operand after it|},
            {"[a-c&&b]", 2,
             ~S|a range cannot be an operand of "&&" or "--": put it in a class, as in | <>
               ~S|"[[a-z]--b]"|},
            {"[\\q{a]", 2, ~S|the "\q{" has no "}"|},
            {"[\\uD800-a]", 2, "a range of a class cannot have a lone surrogate"},
            {"[z-a]", 2, "the characters of the range are not in order"},
            {"[!!]", 2, ~S|the characters "!!" are reserved in a class: use "\!"|},
            {"[\\q{\\uD800}]", 5, "a string of a class cannot have a lone surrogate"},
            {"[\\q{ab|c/}]", 9, ~S|a "/" in a class needs a "\" before it|}
          ] do
        pathname = "/(" <> regexp <> ")"

        assert pathname_error(pathname) ==
                 "The regular expression #{inspect(regexp)} of the group \"0\" in the pathname " <>
                   "pattern #{inspect(pathname)} is not valid at character #{place}: #{reason}."
      end
    end

    test "tells the reason of an error that no group has alone" do
      assert pathname_error("/((?<a>x))/((?<a>y))") ==
               ~S|A regular expression in the pathname pattern "/((?<a>x))/((?<a>y))" is not | <>
                 ~S|valid: the expression has the group name "a" two times.|

      assert pathname_error("/(\\2)") ==
               ~S|A regular expression in the pathname pattern "/(\\2)" is not valid: the | <>
                 "expression has no group for this backreference."

      assert pathname_error("/(\\k<b>)") ==
               ~S|A regular expression in the pathname pattern "/(\\k<b>)" is not valid: the | <>
                 ~S|expression has no group with the name "b".|
    end

    # A part can refer to the group of another part: the parts are one
    # regular expression.
    test "permits a reference to the group of another part" do
      pattern = URLPattern.new(%{pathname: "/(a)/(\\1)"})
      assert URLPattern.test(pattern, %{pathname: "/a/a"})
      refute URLPattern.test(pattern, %{pathname: "/a/b"})
    end

    test "tells the reason of PCRE2 for an expression that PCRE2 refuses" do
      assert pathname_error("/(\\p{Foo})") =~
               ~r/^The regular expression "\\\\p\{Foo\}" of the group "0" in the pathname pattern "\/\(\\\\p\{Foo\}\)" is not valid: PCRE2 refuses it \(.+\)\.$/

      # A group with a backreference does not go to PCRE2 alone.
      assert pathname_error("/(a)/((?<=a+)\\1)") =~
               ~r/^A regular expression in the pathname pattern .+ is not valid: PCRE2 refuses it \(.+\)\.$/
    end
  end

  describe "RegExp.compile!/2" do
    test "tells the place and the reason of each error" do
      for {source, place, reason} <- [
            {"(?:a", "at the end", ~S|a "(" has no ")"|},
            {"a)", "at character 2", ~S|a ")" has no "("|},
            {"(?<1a>x)", "at character 4", ~S|the group name "1a" is not valid|},
            {"(?<a", "at character 4", ~S|the group name has no ">"|},
            {"\\k<a", "at character 1", ~S|the "\k<" has no ">"|},
            {"\\2", "at character 1", "the expression has no group for this backreference"},
            {"\\k<b>", "at character 1", ~S|the expression has no group with the name "b"|},
            {"\\01", "at character 1", ~S|the escape "\0" cannot have a digit after it|},
            {"\\xZZ", "at character 1", ~S|the escape "\x" needs two hex digits|},
            {"\\uZZZZ", "at character 1", ~S|the escape "\u" needs four hex digits|},
            {"\\", "at character 1", ~S|the "\" has no character after it|},
            {"\\p{a b}", "at character 1", ~S|the property "a b" is not valid|},
            {"\\p{Foo=Bar}", "at character 1", ~S|the property "Foo=Bar" is not valid|},
            {"\\p{L", "at character 1", ~S|the escape "\p{" needs a name and a "}"|},
            {"[a", "at the end", ~S|a "[" has no "]"|},
            {"[/]", "at character 2", ~S|a "/" in a class needs a "\" before it|}
          ] do
        assert regexp_error(source) ==
                 "The regular expression #{inspect(source)} is not valid #{place}: #{reason}."
      end
    end

    test "tells one reason for each error of \\u{...}" do
      for source <- ["\\u{G}", "\\u{1234567}", "\\u{110000}", "\\u{}"] do
        assert regexp_error(source) ==
                 "The regular expression #{inspect(source)} is not valid at character 1: " <>
                   ~S|the escape "\u{...}" needs hex digits of a code point, 10FFFF or less, | <>
                   ~S|and a "}".|
      end
    end

    test "counts the place in code points" do
      assert regexp_error("éé]") =~ "at character 3:"

      assert_raise Web.TypeError, ~r/at character 2: the character "\]"/, fn ->
        RegExp.translate!("a]")
      end
    end
  end

  @alphabet ~c"ab()[]{}?*+\\^$|-&/:<>!kpquxdz0129,=é"

  defp source, do: StreamData.list_of(StreamData.member_of(@alphabet), max_length: 12)

  describe "each error" do
    property "of a regular expression has a place in its text, or no place" do
      check all(chars <- source(), max_runs: 2_000) do
        text = List.to_string(chars)

        case RegExp.compile(text, false) do
          {:ok, _regex} ->
            :ok

          {:error, nil, reason} ->
            assert is_binary(reason)

          {:error, position, reason} ->
            assert position in 0..length(chars)
            message = RegExp.message(text, position, reason)
            assert message =~ ~r/ is not valid (at character \d+|at the end): .+\.$/s
        end
      end
    end

    property "of a pattern is a TypeError that names the component" do
      check all(chars <- source(), max_runs: 2_000) do
        pathname = "/" <> List.to_string(chars)

        try do
          URLPattern.new(%{pathname: pathname})
        rescue
          error in Web.TypeError ->
            assert error.message =~ "pathname pattern #{inspect(pathname)}"
            assert String.ends_with?(error.message, ".")
        end
      end
    end

    property "of a group is the error of the group alone" do
      check all(chars <- source(), max_runs: 2_000) do
        regexp = List.to_string(chars)

        # A "(", a ")", a "\\" at the end, a "?" at the start, and a
        # character that is not ASCII are errors of the pattern string. A
        # backreference refers to the group of the pattern.
        with {:error, position, reason} when position != nil <- RegExp.compile(regexp, false),
             false <- String.contains?(regexp, ["(", ")", "\\1", "\\2", "\\9", "\\k", "é"]),
             false <- String.ends_with?(regexp, "\\") or String.starts_with?(regexp, "?") do
          assert pathname_error("/(" <> regexp <> ")") ==
                   "The regular expression #{inspect(regexp)} of the group \"0\" in the " <>
                     "pathname pattern #{inspect("/(" <> regexp <> ")")} is not valid" <>
                     "#{Parser.place(regexp, position)}: #{reason}."
        end
      end
    end
  end
end
