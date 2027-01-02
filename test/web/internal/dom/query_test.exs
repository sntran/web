defmodule Web.Internal.DOM.QueryTest do
  use ExUnit.Case, async: true

  alias Web.Internal.DOM
  alias Web.Internal.DOM.Query

  @html """
  <!DOCTYPE html><html id=html lang=en><head id=head></head><body id=body>
  <div id=a class="x y" title="Abc"><p id=b>text</p><p id=c class=x></p><i id=d></i><p id=e lang=de-Latn-CH></p></div>
  <ul id=f><li id=g class=x></li><li id=h></li><li id=i class=x></li><li id=j></li><li id=k class=x><b id=l></b></li></ul>
  <svg id=m lang=fr><linearGradient id=n Title=Q /><a id=o xlink:href=x /></svg><math id=p><mi id=q xml:lang=it></mi></math>
  <x-y id=r></x-y></body></html>
  """

  defp find(html, selector) do
    tree = DOM.parse(html)

    for index <- Query.all(tree, 0, selector),
        do: tree |> DOM.item(index) |> DOM.attribute("id") |> String.to_atom()
  end

  # Chromium gives the same elements.
  for {selector, ids} <- [
        {"p", ~w(b c e)a},
        {"P.x", ~w(c)a},
        {"#a > p", ~w(b c e)a},
        {"#a p + i", ~w(d)a},
        {"p + p", ~w(c)a},
        {"p ~ p", ~w(c e)a},
        {"i~p", ~w(e)a},
        {"body b", ~w(l)a},
        {"ul > b, ul b", ~w(l)a},
        {"div ~ ul > li:first-child", ~w(g)a},
        {"li:last-child", ~w(k)a},
        {"b:only-child, p:only-of-type, i:only-of-type", ~w(d l)a},
        {"p:first-of-type, p:last-of-type", ~w(b e)a},
        {"li:nth-child(2n+1)", ~w(g i k)a},
        {"li:nth-child(2 of .x)", ~w(i)a},
        {"li:nth-last-child(1 of .x)", ~w(k)a},
        {"li:nth-last-child(-n+2)", ~w(j k)a},
        {"p:nth-of-type(2)", ~w(c)a},
        {"p:nth-last-of-type(2)", ~w(c)a},
        {"#a :not(p)", ~w(d)a},
        {"li:not(.x, ul > :nth-child(2))", ~w(j)a},
        {":is(p, li).x", ~w(c g i k)a},
        {":where(#a, %, [5]) > i", ~w(d)a},
        {":is()", []},
        {"li:has(b)", ~w(k)a},
        {"li:has(+ .x)", ~w(h j)a},
        {"p:has(~ i)", ~w(b c)a},
        {"div:has(> i)", ~w(a)a},
        {"div:has(~ ul b)", ~w(a)a},
        {"div:has(+ ul > li > b)", ~w(a)a},
        {"div:has(~ p)", []},
        {"div:has(:is(:has(p), i))", ~w(a)a},
        {":root", ~w(html)a},
        {":scope > body > div", ~w(a)a},
        {"div :empty", ~w(c d e)a},
        {"[title]", ~w(a n)a},
        {"[title=abc]", []},
        {"[title=abc i], [TITLE^=A], [title$=c], [title*=b]", ~w(a)a},
        {"[class~=y], [id|=a]", ~w(a)a},
        {"linearGradient", ~w(n)a},
        {"lineargradient", []},
        {"[Title]", ~w(a)a},
        {"*|a", ~w(o)a},
        {"|a", []},
        {"a:link, :any-link", ~w(o)a},
        {"body > :lang(en)", ~w(a f p r)a},
        {":lang(de-CH)", ~w(e)a},
        {":lang('*-ch', \"it\")", ~w(e q)a},
        {":lang(fr)", ~w(m n o)a},
        {":lang(de-DE), :lang(d), :lang(de-x-ch)", []},
        {":lang(*-ch)", ~w(e)a},
        {":lang('de-*-ch')", ~w(e)a},
        {":is(\\70, [id='a,)']).x", ~w(c)a},
        {":is(:not(i), b", ~w(html head body a b c e f g h i j k l m n o p q r)a},
        {":lang(*)", ~w(html head body a b c d e f g h i j k l m n o p q r)a},
        {"body > :not(:defined)", ~w(r)a},
        {"p:hover, p::before, p:first-line, :host(p), ::-webkit-x", []},
        {"[id=a", ~w(a)a},
        {"p:not(.x", ~w(b e)a},
        {"[id='a", ~w(a)a},
        {"[id", ~w(html head body a b c d e f g h i j k l m n o p q r)a},
        {"li:nth-child(2", ~w(h)a},
        {"\\69 ", ~w(d)a},
        {"p/* a */.x", ~w(c)a}
      ] do
    test "the selector #{inspect(selector)}" do
      assert find(@html, unquote(selector)) == unquote(ids)
    end
  end

  for selector <- [
        "",
        "a >",
        "> a",
        "a,,b",
        "a:not()",
        ":lang(en x)",
        ":not(a])",
        "[id='\n']",
        "a::before b",
        ":not(::before)",
        ":has()",
        ":has(a::before)",
        ":has(:has(a))",
        ":has(:not(:has(a)))",
        ":has(b > :nth-child(1 of :has(a)))",
        ":nth-child(1 of",
        ":hover(a)",
        ":root(a)",
        ":bogus",
        "::bogus",
        ":valid",
        ":dir(ltr)",
        ":lang()",
        "x|a",
        "[x|a]",
        "a)",
        "#1",
        ".-1"
      ] do
    test "the selector #{inspect(selector)} is an error" do
      error =
        assert_raise Web.DOMException, fn -> Query.all(DOM.parse(""), 0, unquote(selector)) end

      assert error.name == "SyntaxError"
    end
  end

  # The modules of the library compile before the tests, so this one shows that
  # the functions come from `use`.
  defmodule Fragment do
    use Web.Internal.DOM.ParentNode
    defstruct [:tree, :index]
    @type t :: %__MODULE__{}
  end

  test "each node with children has the functions to find elements" do
    fragment = %Fragment{tree: DOM.parse("<p>"), index: 0}
    assert %Web.Element{} = Fragment.query_selector(fragment, "p")
    assert Fragment.child_element_count(fragment) == 1
  end

  test "the contents of a template can be :scope" do
    tree = DOM.parse("<template><b><i>").contents[3]
    assert Query.all(tree, 0, ":scope > b") == [1]
    assert Query.all(tree, 0, ":scope i") == [2]
    assert Query.all(tree, 0, "p > :scope > b, p :scope > b") == []
  end

  test ":empty ignores comments" do
    assert find("<!DOCTYPE html><i id=a><!--a--><?b?></i><i id=b><!--a--> </i>", "i:empty") == [
             :a
           ]
  end

  # Without the memo, each of these searches does more than 100,000,000 steps.
  test "a search between many siblings is not quadratic" do
    items = for i <- 1..20_000, into: "", do: "<li id=#{i}><b></b>"
    tree = DOM.parse("<!DOCTYPE html><ul>#{items}</ul>")

    for {selector, count} <- [
          {"li:nth-last-child(2)", 1},
          {"li:nth-last-child(2 of li)", 1},
          {"li:nth-child(even of li)", 10_000},
          {"li:nth-of-type(even)", 10_000},
          {"li:nth-last-of-type(odd)", 10_000},
          {"li:only-of-type", 0},
          {"li:first-child ~ li", 19_999},
          {"i ~ li", 0},
          {"li:has(~ i)", 0},
          {"li:has(~ li:last-child b)", 19_999},
          {"li:has(+ i)", 0},
          {"ul:has(i) b", 0},
          {"ul:has(> li) b", 20_000}
        ] do
      assert {selector, length(Query.all(tree, 0, selector))} == {selector, count}
    end
  end

  test "a search between many controls is not quadratic" do
    inputs = for i <- 1..10_000, into: "", do: "<input type=radio name=n#{i} checked form=f>"
    tree = DOM.parse("<!DOCTYPE html><fieldset disabled>#{inputs}</fieldset>")
    assert length(Query.all(tree, 0, "input:disabled:checked")) == 10_000

    options = String.duplicate("<option>", 10_000)
    tree = DOM.parse("<!DOCTYPE html><select>#{options}</select>")
    assert length(Query.all(tree, 0, "option:checked")) == 1
  end

  test "a search with many ancestors stops when no ancestor can match" do
    tree = DOM.parse("<!DOCTYPE html>" <> String.duplicate("<div>", 500) <> "<i>")
    assert Query.all(tree, 0, "b div div div div div i") == []
    assert length(Query.all(tree, 0, "div div > div div div i")) == 1
  end

  test "the case of a class and of an id has no effect in quirks mode" do
    assert find("<i id=a class=X><i id=B>", ".x, #b") == [:a, :B]
    assert find("<!DOCTYPE html><i id=a class=X><i id=B>", ".x, #b") == []
    assert find("<i id=a class=X><i id=B>", "p .x, p #b") == []
  end

  test "an empty language" do
    html = "<!DOCTYPE html><i id=a></i><i id=b lang></i><i id=c lang=en-x-ch></i>"
    assert find(html, "i:lang('')") == [:b]
    assert find(html, "i:lang('*')") == [:c]
    assert find(html, "i:lang(en-ch)") == []
  end

  test "the state of a control" do
    html = """
    <!DOCTYPE html>
    <form id=form><input id=a type=checkbox checked><input id=b type=radio name=n checked><input id=c type=radio name=n checked>
    <input id=d type=radio checked><input id=e checked required><input id=f type=submit required></form>
    <input id=g type=radio name=n checked><input id=h type=radio name=n form=form><textarea id=i required></textarea>
    <input id=s type=radio name=z form=none checked><input id=t type=radio name=z form=form checked>
    <fieldset id=j disabled><legend id=k><button id=l></button></legend><legend id=m><button id=n></button></legend><p id=o><select id=p></select></p></fieldset>
    <fieldset id=q><button id=r></button></fieldset><div id=u disabled></div><details id=v open></details><dialog id=w></dialog>
    """

    assert find(html, ":checked") == ~w(a c d g s t)a
    assert find(html, ":required") == ~w(e i)a
    assert find(html, "input:optional") == ~w(a b c d f g h s t)a
    assert find(html, ":disabled") == ~w(j n p)a
    assert find(html, "button:enabled, fieldset:enabled") == ~w(l q r)a
    assert find(html, ":open") == ~w(v)a
    assert find("<svg id=a>", ":checked, :open") == []
  end

  test "the state of an option" do
    html = """
    <select id=s1><option id=a></option><option id=b></option></select>
    <select id=s2><option id=c disabled></option><optgroup id=g disabled><option id=d></option></optgroup><div id=x><option id=e></option></div></select>
    <select id=s3><option id=f selected></option><option id=h selected></option></select>
    <select id=s4 multiple><option id=i selected></option><option id=j selected></option><option id=k></option></select>
    <select id=s5 size=2><option id=l></option></select>
    <option id=m selected></option><option id=n></option>
    <datalist id=y><option id=o selected></option></datalist>
    """

    assert find(html, "option:checked") == ~w(a e h i j m o)a
    assert find(html, "option:disabled, optgroup:disabled") == ~w(c g d)a
    assert find(html, "select option:enabled") == ~w(a b e f h i j k l)a
    assert find("<template id=t><option>", "option") == []
  end

  test "an optgroup in an optgroup has no option of the select" do
    html =
      "<select id=s><optgroup id=a><svg id=b><desc id=c><optgroup id=d><option id=e></svg></select>"

    assert find(html, "option:checked") == []
  end
end
