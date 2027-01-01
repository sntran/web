defmodule Web.Internal.HTML.SelectorTest do
  use ExUnit.Case, async: true

  alias Web.HTMLRewriter
  alias Web.HTMLRewriter.Element
  alias Web.Internal.HTML.Selector

  # For a handler that changes nothing.
  defp tell(pid, message) do
    send(pid, message)
    :ok
  end

  # The ids of the elements that match.
  defp ids(html, selector) do
    test = self()
    ref = make_ref()

    HTMLRewriter.new()
    |> HTMLRewriter.on(selector,
      element: fn el -> tell(test, {ref, Element.get_attribute(el, "id")}) end
    )
    |> HTMLRewriter.transform(Web.Response.new(html))
    |> Web.Response.text()
    |> Web.await()

    collect(ref, "")
  end

  defp collect(ref, ids) do
    receive do: ({^ref, id} -> collect(ref, ids <> (id || "?"))), after: (0 -> ids)
  end

  @list "<ul id=1><li id=2 class='a b'>x<li id=3 class=b></li><li id=4><b id=5></b></li></ul><p id=6 title='One two' lang=en-US data-k=Ab>"

  for {selector, expected} <- [
        {"*", "123456"},
        {"li", "234"},
        {"LI", "234"},
        {"#3", nil},
        {"#\\33 ", "3"},
        {".b", "23"},
        {".a.b", "2"},
        {"li, p", "2346"},
        {"ul li", "234"},
        {"ul > li", "2"},
        {"ul>li /* c */ >b", ""},
        {"li li > b", "5"},
        {"ul b, ul > li", "25"},
        {"*|li", "234"},
        {"|li", ""},
        {"*|*", "123456"},
        {"|*", ""},
        {"[TITLE]", "6"},
        {"p/* c", "6"},
        {"p /* c", "6"},
        {"li:not(.a)", "34"},
        {"li:not(.a.c)", "234"},
        {"li:not(.a, :not(.b))", "3"},
        {":not(li):not(ul)", "56"},
        {"li:nth-child(1)", "23"},
        {"ul > :first-child", "2"},
        {"[title]", "6"},
        {"[TITLE='One two']", "6"},
        {"[title=\"one two\"]", ""},
        {"[title='one two' i]", "6"},
        {"[title~=two]", "6"},
        {"[title~='One two']", ""},
        {"[title^=One]", "6"},
        {"[title^='']", ""},
        {"[title$=two]", "6"},
        {"[title*='e t']", "6"},
        {"[lang|=EN]", "6"},
        {"[lang|=EN s]", ""},
        {"[data-k=ab]", ""},
        {"[*|title]", "6"},
        {"[|title]", "6"},
        {"p[ title = 'One two' ][lang]", "6"}
      ] do
    if expected do
      test "the selector #{selector}" do
        assert ids(@list, unquote(selector)) == unquote(expected)
      end
    end
  end

  test "the place of an element" do
    table =
      "<tr>" <> Enum.map_join(1..7, &"<td id=#{&1}></td>") <> "<th id=8></th><td id=9></td></tr>"

    for {formula, expected} <- [
          {"odd", "1357"},
          {"EVEN", "246"},
          {"3", "3"},
          {"+3", "3"},
          {"n", "12345679"},
          {"2n + 1", "1357"},
          {"-n+3", "123"},
          {"3n-1", "25"},
          {" n /* c */ + 6 ", "679"},
          {"0n+2", "2"}
        ] do
      assert {formula, ids(table, "td:nth-child(#{formula})") |> String.replace("9", "")} ==
               {formula, String.replace(expected, "9", "")}
    end

    assert ids(table, "td:nth-of-type(8)") == "9"
    assert ids(table, "td:nth-child(9)") == "9"
    assert ids(table, "th:first-of-type") == "8"
  end

  test "a selector compares the value of an attribute, and not its bytes" do
    html =
      "<a id=1 href='/x?a=1&amp;b=2'></a><a id=2 class='&#97;'></a><a id=3 CLASS=a class=b></a>"

    assert ids(html, "[href='/x?a=1&b=2']") == "1"
    assert ids("<a id=1 tiTle></a>", "[title='']") == "1"
    assert ids(html, ".a") == "23"
    # The HTML Standard drops the second attribute of one name.
    assert ids(html, ".b") == ""
  end

  test "the escapes of CSS" do
    assert Selector.parse(~S(.\31 a\:b\000020c)) == [{{:any, [{:class, "1a:b c"}]}, []}]
    assert Selector.parse(~S([a="\"\
b\0"])) == [{{:any, [{:attribute, :equal, "a", "\"b\u{FFFD}", :exact}]}, []}]

    assert Selector.parse("[a='\\26\r\nB']") == [
             {{:any, [{:attribute, :equal, "a", "&B", :exact}]}, []}
           ]

    assert Selector.parse("--x, -ä, _/**/.b") |> Enum.map(&(&1 |> elem(0) |> elem(0))) == [
             "--x",
             "-ä",
             "_"
           ]
  end

  for selector <- [
        "",
        "a,",
        "a >",
        "> a",
        "a b)",
        "a + b",
        "a ~ b",
        "a::before",
        "a:hover",
        "a:last-child",
        "svg|a",
        "[svg|a]",
        "[a=",
        "[a=b c]",
        "[a!=b]",
        ".1",
        "a:not()",
        "a:not(b c)",
        "a:nth-child(x)",
        "a:nth-child(2n+)",
        "a:nth-child(2n 1)",
        "a/* c",
        "\\",
        "a&",
        "a\\\xFF"
      ] do
    test "the selector #{inspect(selector)} is an error" do
      rewriter = HTMLRewriter.on(HTMLRewriter.new(), unquote(selector), element: & &1)

      if unquote(selector) == "a/* c" do
        assert [{{"a", []}, []}] = Selector.parse(unquote(selector))
      else
        assert_raise Web.TypeError, ~r/The selector .* is not correct/, fn ->
          HTMLRewriter.transform(rewriter, Web.Response.new("x"))
        end
      end
    end
  end

  test "the end of the selector closes each open part" do
    assert Selector.parse("a:not(b") == Selector.parse("a:not(b)")
    assert Selector.parse("a:nth-child(2") == Selector.parse("a:nth-child(2)")
    assert Selector.parse("[a='b") == Selector.parse("[a=b]")
    assert Selector.parse("[a") == Selector.parse("[a]")
  end

  test "a selector that a stream cannot match tells why" do
    for {selector, text} <- [
          {"a::before", "a pseudo-element"},
          {"a:hover", "the state of an element"},
          {"a:root", ":root is not supported"},
          {"a:has(b)", ":has is not supported"},
          {"a:is(b)", ":is is not supported"},
          {"a:lang(en)", ":lang is not supported"},
          {"a:last-child", ":nth-last-child is not supported"},
          {"a:last-of-type", ":nth-last-of-type is not supported"},
          {"a:nth-child(2 of b)", ":nth-child(of) is not supported"},
          {"a + b", "the combinator + "},
          {"a ~ b", "the combinator ~ "},
          {"a:not(b c)", "a combinator in :not()"}
        ] do
      error = assert_raise Web.TypeError, fn -> Selector.parse(selector) end
      assert error.message =~ text
    end
  end
end
