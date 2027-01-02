defmodule Web.LiveDocumentTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Internal.DOM.{Handle, Server}
  alias Web.Internal.LazyStream
  alias Web.Node, as: DOMNode
  alias Web.Test.Poll

  doctest Web.DOMTokenList
  doctest Web.DocumentFragment
  doctest Web.Text
  doctest Web.Comment

  defp parse(html, type \\ "text/html"),
    do: DOMParser.parse_from_string(DOMParser.new(), html, type)

  defp xml(xml), do: parse(xml, "application/xml")
  defp body(document), do: document |> Document.body() |> Element.inner_html()
  defp one(document, selector), do: Document.query_selector(document, selector)
  defp error(name, fun), do: assert(%{name: ^name} = assert_raise(Web.DOMException, fun))

  describe "a node of a document that changed" do
    test "shows the change, also when it came before" do
      document = parse("<ul><li>a<li>b</ul>")
      ul = one(document, "ul")
      [a, b] = Element.children(ul)

      assert DOMNode.is_same_node(DOMNode.append_child(ul, a), a)
      assert body(document) == "<ul><li>b</li><li>a</li></ul>"
      assert DOMNode.is_same_node(DOMNode.first_child(ul), b)
      assert DOMNode.is_same_node(DOMNode.next_sibling(b), a)
      assert DOMNode.previous_sibling(b) == nil
      assert DOMNode.contains(ul, a)
      assert DOMNode.is_same_node(DOMNode.owner_document(a), document)

      assert DOMNode.is_same_node(DOMNode.remove_child(ul, a), a)
      assert DOMNode.parent_node(a) == nil
      refute DOMNode.connected?(a)
      assert DOMNode.is_same_node(DOMNode.get_root_node(a), a)
      assert DOMNode.is_same_node(DOMNode.owner_document(a), document)
      assert Element.outer_html(a) == "<li>a</li>"
    end

    test "can go to a different document, with the nodes below it" do
      from = parse("<table><tr><td id=a>x<template>t</template></table><p>")
      to = parse("<ol>")
      cell = one(from, "#a")
      text = DOMNode.first_child(cell)
      template = Element.last_element_child(cell)
      content = HTMLTemplateElement.content(template)

      DOMNode.append_child(one(to, "ol"), one(from, "table"))
      assert body(from) == "<p></p>"
      assert DOMNode.is_same_node(one(to, "#a"), cell)
      assert DOMNode.is_same_node(DOMNode.owner_document(text), to)
      assert DOMNode.is_same_node(HTMLTemplateElement.content(template), content)

      # A second move.
      DOMNode.append_child(Document.body(from), cell)
      assert body(from) == "<p></p><td id=\"a\">x<template>t</template></td>"
      assert DOMNode.is_same_node(DOMNode.owner_document(text), from)
      assert DOMNode.is_same_node(DOMNode.parent_node(text), cell)
    end

    test "can go to a tree that is in no document" do
      from = parse("<p>a")
      to = parse("")
      div = Document.create_element(to, "div")
      p = DOMNode.append_child(div, one(from, "p"))

      assert DOMNode.is_same_node(DOMNode.owner_document(p), to)
      assert DOMNode.is_same_node(DOMNode.get_root_node(p), div)
      assert body(from) == ""
      assert body(to) == ""
    end

    test "has the nodes of a search in tree order" do
      document = parse("<div id=a><p>1</p></div><div id=b><p>2</p></div><p>3</p>")
      DOMNode.insert_before(Document.body(document), one(document, "#b"), one(document, "#a"))

      texts = fn nodes -> Enum.map_join(nodes, &DOMNode.text_content/1) end
      assert texts.(Document.query_selector_all(document, "p")) == "213"
      assert texts.(Document.get_elements_by_tag_name(document, "p")) == "213"
      assert texts.(Document.query_selector_all(document, "#a > p, body > p")) == "13"
      assert DOMNode.compare_document_position(one(document, "#b"), one(document, "#a")) == 4
      assert DOMNode.compare_document_position(one(document, "#a"), one(document, "#b")) == 2
      assert Element.matches(one(document, "#b"), ":first-child:has(+ #a)")
      alone = Document.create_element(document, "p")
      Element.id(alone, "a")
      assert Element.matches(alone, "p:only-child:nth-child(1 of #a):not(p + p)")
      assert DOMNode.text_content(document) == nil
      assert DOMNode.text_content(Document.body(document)) == "213"
    end

    test "is equal to a node with the same content" do
      document = parse("<p class=a>x<p class=a>y")
      [x, y] = Document.query_selector_all(document, "p")
      DOMNode.text_content(y, "x")
      assert DOMNode.is_equal_node(x, y)
      Element.class_name(x, "b")
      refute DOMNode.is_equal_node(x, y)
    end

    test "inspect" do
      document = parse("<p>a")
      Element.id(one(document, "p"), "b")
      assert inspect(one(document, "p")) == ~s(#Web.Element<<p id="b">>)
      assert inspect(Element.class_list(one(document, "p"))) == "#Web.DOMTokenList<class>"
    end
  end

  describe "the place of a new child" do
    test "insert_before/3 and replace_child/3" do
      document = parse("<p>a</p><b>b</b>")
      body = Document.body(document)
      [p, b] = Element.children(body)

      DOMNode.insert_before(body, b, p)
      assert body(document) == "<b>b</b><p>a</p>"
      DOMNode.insert_before(body, b, b)
      assert body(document) == "<b>b</b><p>a</p>"
      DOMNode.insert_before(body, b, nil)
      assert body(document) == "<p>a</p><b>b</b>"

      i = Document.create_element(document, "I")
      assert DOMNode.is_same_node(DOMNode.replace_child(body, i, p), p)
      assert body(document) == "<i></i><b>b</b>"
      DOMNode.replace_child(body, b, i)
      assert body(document) == "<b>b</b>"
      DOMNode.replace_child(body, b, b)
      assert body(document) == "<b>b</b>"
      DOMNode.append_child(body, p)
      DOMNode.replace_child(body, p, b)
      assert body(document) == "<p>a</p>"
    end

    test "a fragment gives its children" do
      document = parse("<p>")
      fragment = Document.create_document_fragment(document)
      DocumentFragment.append(fragment, ["a", Document.create_comment(document, "c")])
      DOMNode.insert_before(Document.body(document), fragment, one(document, "p"))
      assert body(document) == "a<!--c--><p></p>"
      refute DOMNode.has_child_nodes(fragment)
      DOMNode.append_child(Document.body(document), fragment)
      assert body(document) == "a<!--c--><p></p>"
    end

    test "a place that is not possible is an error" do
      document = parse("<!DOCTYPE html><p>a<b></b></p>")
      body = Document.body(document)
      p = one(document, "p")
      text = DOMNode.first_child(p)
      error("HierarchyRequestError", fn -> DOMNode.append_child(text, one(document, "b")) end)
      error("HierarchyRequestError", fn -> DOMNode.append_child(p, body) end)
      error("HierarchyRequestError", fn -> DOMNode.append_child(p, p) end)
      error("HierarchyRequestError", fn -> DOMNode.append_child(p, document) end)

      error("HierarchyRequestError", fn -> DOMNode.append_child(p, Document.doctype(document)) end)

      error("NotFoundError", fn -> DOMNode.insert_before(body, text, one(document, "b")) end)
      error("NotFoundError", fn -> DOMNode.replace_child(body, text, one(document, "b")) end)
      error("NotFoundError", fn -> DOMNode.remove_child(body, text) end)
      assert body(document) == "<p>a<b></b></p>"
    end

    test "a template cannot go into its contents" do
      document = parse("<template><p></p></template><i>")
      template = one(document, "template")
      content = HTMLTemplateElement.content(template)
      p = DocumentFragment.first_element_child(content)
      error("HierarchyRequestError", fn -> DOMNode.append_child(p, template) end)
      error("HierarchyRequestError", fn -> DOMNode.append_child(content, template) end)

      # The nodes are in a fragment, as in a browser.
      error("HierarchyRequestError", fn ->
        Element.append(p, [one(document, "i"), template])
      end)

      assert body(document) == ""
      assert DOMNode.text_content(DOMNode.parent_node(template)) == ""
      Element.append(p, "x")
      assert Element.outer_html(template) == "<template><p>x</p></template>"
    end

    test "the children of a document" do
      new = Document.new()
      html = Document.create_element(new, "html")
      error("HierarchyRequestError", fn -> Document.append(new, "a") end)
      error("HierarchyRequestError", fn -> Document.append(new, [html, "a"]) end)

      comment = DOMNode.append_child(new, Comment.new("a"))
      DOMNode.append_child(new, html)

      error("HierarchyRequestError", fn ->
        Document.append(new, Document.create_element(new, "a"))
      end)

      doctype = Document.doctype(parse("<!DOCTYPE html>"))
      error("HierarchyRequestError", fn -> DOMNode.append_child(new, doctype) end)
      DOMNode.insert_before(new, doctype, html)
      error("HierarchyRequestError", fn -> DOMNode.insert_before(new, html, comment) end)
      error("HierarchyRequestError", fn -> DOMNode.insert_before(new, doctype, comment) end)

      assert XMLSerializer.serialize_to_string(XMLSerializer.new(), new) =~
               "<!--a--><!DOCTYPE html>"

      fragment = Document.create_document_fragment(new)
      DocumentFragment.append(fragment, [Comment.new("b")])
      DOMNode.append_child(new, fragment)
      assert length(DOMNode.child_nodes(new)) == 4
      DocumentFragment.append(fragment, Document.create_element(new, "b"))
      error("HierarchyRequestError", fn -> DOMNode.append_child(new, fragment) end)
      DOMNode.replace_child(new, fragment, html)
      assert Element.local_name(Document.document_element(new)) == "b"
    end
  end

  describe "ParentNode and ChildNode" do
    test "append, prepend, and replace_children" do
      document = parse("<p>a</p>")
      p = one(document, "p")
      Element.append(p, ["b", Document.create_element(document, "i"), 1])
      assert body(document) == "<p>ab<i></i>1</p>"
      Element.prepend(p, one(document, "i"))
      assert body(document) == "<p><i></i>ab1</p>"
      Element.replace_children(p, ["c", one(document, "i")])
      assert body(document) == "<p>c<i></i></p>"
      Element.replace_children(p, [])
      assert body(document) == "<p></p>"

      error("HierarchyRequestError", fn ->
        Element.replace_children(p, Document.body(document))
      end)
    end

    test "before, after, replace_with, and remove" do
      document = parse("<p>a</p><i></i><b></b>")
      [p, i, b] = Element.children(Document.body(document))
      Element.before(p, [b, "1"])
      assert body(document) == "<b></b>1<p>a</p><i></i>"
      Element.before(i, [p, i])
      assert body(document) == "<b></b>1<p>a</p><i></i>"
      Element.before(b, b)
      assert body(document) == "<b></b>1<p>a</p><i></i>"
      Element.after(b, [i, "2"])
      assert body(document) == "<b></b><i></i>21<p>a</p>"
      Element.after(b, i)
      assert body(document) == "<b></b><i></i>21<p>a</p>"
      Element.replace_with(b, [i, b])
      assert body(document) == "<i></i><b></b>21<p>a</p>"
      Element.replace_with(b, "3")
      assert body(document) == "<i></i>321<p>a</p>"
      Element.remove(p)
      assert body(document) == "<i></i>321"

      # With no parent, there is nothing to do.
      for name <- [:before, :after, :replace_with], do: apply(Element, name, [p, "x"])
      Element.remove(p)
      assert DOMNode.parent_node(p) == nil
      assert Element.outer_html(p) == "<p>a</p>"
    end

    test "a doctype and a comment are ChildNodes too" do
      document = parse("<!DOCTYPE html><!--a-->")
      doctype = Document.doctype(document)
      DocumentType.after(doctype, Comment.new("b"))
      DocumentType.remove(doctype)
      assert Document.doctype(document) == nil
      [b, a | _] = DOMNode.child_nodes(document)
      assert {Comment.data(b), Comment.data(a)} == {"b", "a"}
    end
  end

  # The coverage does not see a macro that ran in the compile of the library.
  defmodule Mixins do
    use Web.Internal.DOM.TextData
    defstruct [:tree, :index]
    @type t :: %__MODULE__{}
  end

  test "the functions of a text are those of its mixins" do
    functions = Mixins.__info__(:functions) -- [__struct__: 0, __struct__: 1]
    assert functions -- Text.__info__(:functions) == []
    assert {:after, 2} in functions
  end

  describe "texts" do
    test "text_content/2 and node_value/2" do
      document = parse("<p>a<b>c</b></p>")
      p = one(document, "p")
      b = one(document, "b")
      DOMNode.text_content(p, "<")
      assert body(document) == "<p>&lt;</p>"
      assert DOMNode.text_content(b) == "c"
      DOMNode.text_content(p, "")
      refute DOMNode.has_child_nodes(p)
      DOMNode.text_content(DOMNode.append_child(p, Text.new("x")), "y")
      DOMNode.node_value(DOMNode.append_child(p, Comment.new("x")), "z")
      assert body(document) == "<p>y<!--z--></p>"

      # These have no value.
      DOMNode.node_value(p, "a")
      DOMNode.text_content(document, "a")
      assert body(document) == "<p>y<!--z--></p>"
    end

    test "the offsets count units of UTF-16" do
      text = Text.new("a😀b")
      assert Text.length(text) == 4
      assert Text.substring_data(text, 1, 2) == "😀"
      assert Text.substring_data(text, 3, 100) == "b"
      # A half of a pair has no form in a string.
      assert Text.substring_data(text, 0, 2) == "a\uFFFD"

      Text.replace_data(text, 1, 2, "-")
      assert Text.data(text) == "a-b"
      text |> Text.append_data("c") |> Text.insert_data(0, "0") |> Text.delete_data(1, 2)
      assert Text.data(text) == "0bc"
      assert Text.data(Text.data(text, "é")) == "é"

      for fun <- [
            &Text.substring_data(&1, 2, 0),
            &Text.insert_data(&1, 2, ""),
            &Text.delete_data(&1, 2, 1),
            &Text.split_text(&1, 2)
          ],
          do: error("IndexSizeError", fn -> fun.(text) end)
    end

    test "split_text/2 and normalize/1" do
      document = parse("<p>abcd<b>e</b></p>")
      p = one(document, "p")
      text = DOMNode.first_child(p)
      rest = Text.split_text(text, 1)
      assert {Text.data(text), Text.data(rest)} == {"a", "bcd"}
      assert DOMNode.is_same_node(DOMNode.next_sibling(text), rest)
      assert Text.whole_text(rest) == "abcd"
      Element.append(p, ["", "f", "", "g"])
      Element.prepend(p, "")
      Element.append(one(document, "b"), "")
      DOMNode.normalize(p)
      assert Enum.map(DOMNode.child_nodes(p), &DOMNode.text_content/1) == ["abcd", "e", "fg"]
      assert DOMNode.parent_node(rest) == nil

      alone = Text.new("ab")
      assert Text.data(Text.split_text(alone, 1)) == "b"
      assert Text.data(alone) == "a"
    end
  end

  describe "attributes" do
    test "set, remove, and toggle" do
      document = parse("<p a=1>")
      p = one(document, "p")
      p |> Element.set_attribute("B", 2) |> Element.set_attribute("a", "3")
      assert body(document) == ~s(<p a="3" b="2"></p>)
      assert Element.toggle_attribute(p, "C")
      refute Element.toggle_attribute(p, "c")
      assert Element.toggle_attribute(p, "c", true)
      assert Element.toggle_attribute(p, "c", true)
      refute Element.toggle_attribute(p, "c", false)
      refute Element.toggle_attribute(p, "c", false)
      p |> Element.remove_attribute("A") |> Element.remove_attribute("a") |> Element.id("i")
      assert body(document) == ~s(<p b="2" id="i"></p>)
      assert DOMNode.is_same_node(Document.get_element_by_id(document, "i"), p)

      for name <- ["", "a b", "a=", "a/", "a>"],
          do: error("InvalidCharacterError", fn -> Element.set_attribute(p, name, "") end)

      error("InvalidCharacterError", fn -> Element.toggle_attribute(p, "") end)
    end

    test "with a namespace" do
      xlink = "http://www.w3.org/1999/xlink"
      document = parse("<svg xlink:href=a>")
      svg = one(document, "svg")
      Element.set_attribute_ns(svg, xlink, "x:href", "b")
      assert body(document) == ~s(<svg xlink:href="b"></svg>)
      assert Element.get_attribute_ns(svg, xlink, "href") == "b"
      Element.set_attribute_ns(svg, xlink, "x:title", "c")
      Element.set_attribute_ns(svg, "", "d", "e")
      assert Element.get_attribute_names(svg) == ["xlink:href", "x:title", "d"]
      svg |> Element.remove_attribute_ns(xlink, "href") |> Element.remove_attribute_ns("", "d")
      Element.remove_attribute_ns(svg, xlink, "none")
      assert Element.get_attribute_names(svg) == ["x:title"]

      for {namespace, name} <- [
            {nil, "a:b"},
            {"u", "xml:a"},
            {"u", "xmlns"},
            {"u", "xmlns:a"},
            {"http://www.w3.org/2000/xmlns/", "a"}
          ],
          do:
            error("NamespaceError", fn -> Element.set_attribute_ns(svg, namespace, name, "") end)

      error("InvalidCharacterError", fn -> Element.set_attribute_ns(svg, "u", ":a", "") end)
      error("InvalidCharacterError", fn -> Element.set_attribute_ns(svg, "u", "a:", "") end)
    end

    test "a colon in HTML does not divide the name" do
      document = parse("<p a:b=1>")
      p = Element.id(one(document, "p"), "c")
      assert Element.get_attribute_ns(p, nil, "a:b") == "1"
      assert Element.get_attribute_ns(p, nil, "b") == nil
      assert Element.outer_html(p) == ~s(<p a:b="1" id="c"></p>)
      Element.remove_attribute_ns(p, nil, "a:b")
      assert Element.get_attribute_names(p) == ["id"]
    end

    test "DOMTokenList" do
      document = parse("<p class=' a  b a '>")
      p = one(document, "p")
      list = Element.class_list(p)
      assert {DOMTokenList.length(list), DOMTokenList.item(list, 1)} == {2, "b"}
      assert DOMTokenList.item(list, 2) == nil

      assert {Enum.count(list), "a" in list, Enum.at(list, 0), "#{list}"} ==
               {2, true, "a", " a  b a "}

      list |> DOMTokenList.add(["c", "a"]) |> DOMTokenList.remove("b")
      assert Element.class_name(p) == "a c"
      refute DOMTokenList.toggle(list, "a")
      assert DOMTokenList.toggle(list, "a")
      assert DOMTokenList.toggle(list, "a", true)
      refute DOMTokenList.toggle(list, "d", false)
      assert DOMTokenList.replace(list, "c", "a")
      refute DOMTokenList.replace(list, "c", "d")
      assert DOMTokenList.value(list) == "a"
      assert DOMTokenList.contains(DOMTokenList.value(list, "x y"), "y")
      assert Element.class_name(Element.class_list(p, "z")) == "z"

      error("SyntaxError", fn -> DOMTokenList.add(list, "") end)
      error("InvalidCharacterError", fn -> DOMTokenList.toggle(list, "a b") end)

      # No attribute and no word: no change.
      body = Document.body(document)
      DOMTokenList.remove(Element.class_list(body), "a")
      refute Element.has_attribute(body, "class")
    end
  end

  describe "HTML of a program" do
    test "inner_html/2" do
      document = parse("<table></table><div></div><template></template>")
      Element.inner_html(one(document, "table"), "<tr><td>a")
      Element.inner_html(one(document, "div"), "<li>b<script>1</script>")
      template = one(document, "template")
      content = HTMLTemplateElement.content(template)
      assert DOMNode.is_same_node(Element.inner_html(template, "<td>c"), template)

      assert body(document) ==
               "<table><tbody><tr><td>a</td></tr></tbody></table>" <>
                 "<div><li>b<script>1</script></li></div><template><td>c</td></template>"

      assert DocumentFragment.child_element_count(content) == 1
      refute DOMNode.has_child_nodes(template)
    end

    test "text in a table with no table around it" do
      document = parse("<table>")
      table = one(document, "table")
      Element.inner_html(table, "a<b>c")
      assert body(document) == "<table>a<b>c</b></table>"
      Element.inner_html(table, "<tr><td>1")
      Element.inner_html(one(document, "tbody"), "<tr>a")
      assert body(document) == "<table><tbody><tr></tr>a</tbody></table>"
    end

    test "the parent can go away while the parser works" do
      document = parse("<p>")
      p = one(document, "p")
      Element.remove(p)

      error("NoModificationAllowedError", fn ->
        Handle.change(p, :insert_parsed, [:afterend, {:parsed, []}])
      end)
    end

    test "outer_html/2" do
      document = parse("<p>a</p><b></b>")
      p = one(document, "p")
      Element.outer_html(p, "1<i>2")
      assert body(document) == "1<i>2</i><b></b>"
      assert DOMNode.parent_node(p) == nil
      assert Element.outer_html(Element.outer_html(p, "x")) == "<p>a</p>"

      fragment = DOMNode.append_child(Document.create_document_fragment(document), p)
      assert Element.outer_html(Element.outer_html(fragment, "<td>x")) == "<p>a</p>"

      error("NoModificationAllowedError", fn ->
        Element.outer_html(Document.document_element(document), "x")
      end)
    end

    test "the positions of insert_adjacent_*" do
      document = parse("<p>a</p>")
      p = one(document, "p")

      for {position, html} <- [
            {"beforeBegin", "1"},
            {"afterbegin", "2"},
            {"beforeend", "3"},
            {"afterend", "4"}
          ],
          do: Element.insert_adjacent_html(p, position, "<i>#{html}")

      assert body(document) == "<i>1</i><p><i>2</i>a<i>3</i></p><i>4</i>"
      [one, _, _, four] = Document.query_selector_all(document, "i")
      assert DOMNode.is_same_node(Element.insert_adjacent_element(p, "afterbegin", four), four)
      Element.insert_adjacent_element(p, "beforeend", one)
      Element.insert_adjacent_text(p, "beforebegin", "<")
      Element.insert_adjacent_text(p, "afterend", ">")
      assert body(document) == "&lt;<p><i>4</i><i>2</i>a<i>3</i><i>1</i></p>&gt;"

      html = Document.document_element(document)
      Element.insert_adjacent_html(html, "beforeend", "<head><u>")
      assert DOMNode.node_name(Element.last_element_child(html)) == "U"

      alone = Document.create_element(document, "a")
      assert Element.insert_adjacent_element(alone, "afterend", p) == nil

      error("NoModificationAllowedError", fn ->
        Element.insert_adjacent_html(alone, "afterend", "")
      end)

      error("NoModificationAllowedError", fn ->
        Element.insert_adjacent_html(html, "afterend", "")
      end)

      error("SyntaxError", fn -> Element.insert_adjacent_html(p, "end", "") end)
    end

    test "XML" do
      document = xml("<a xmlns='u' xmlns:p='v'><b/></a>")
      b = one(document, "b")
      Element.inner_html(b, "<p:c xml:lang='x'/>t<?d e?>")
      c = Element.first_element_child(b)
      assert {Element.namespace_uri(c), Element.prefix(c)} == {"v", "p"}

      assert XMLSerializer.serialize_to_string(XMLSerializer.new(), document) ==
               ~s(<a xmlns="u" xmlns:p="v"><b><p:c xml:lang="x"/>t<?d e?></b></a>)

      error("SyntaxError", fn -> Element.inner_html(b, "<c>") end)
      error("SyntaxError", fn -> Element.insert_adjacent_html(b, "afterend", "&x;") end)

      error("NoModificationAllowedError", fn ->
        Element.insert_adjacent_html(Document.create_element(document, "d"), "afterend", "<c>")
      end)

      error("SyntaxError", fn -> Element.inner_html(b, "</b>") end)
      fragment = Document.create_document_fragment(document)
      d = DOMNode.append_child(fragment, Document.create_element(document, "d"))
      Element.outer_html(d, "<e/>")
      assert Element.local_name(DocumentFragment.first_element_child(fragment)) == "e"
    end
  end

  describe "nodes that a program makes" do
    test "the functions of a document" do
      html = parse("")
      assert DOMNode.node_name(Document.create_element(html, "P")) == "P"
      assert Element.local_name(Document.create_element(html, "P")) == "p"
      assert Document.create_element(html, "a:b") |> Element.prefix() == nil
      template = Document.create_element(html, "template")
      assert DocumentFragment.child_element_count(HTMLTemplateElement.content(template)) == 0

      document = xml("<a/>")
      assert Element.namespace_uri(Document.create_element(document, "P")) == nil
      xhtml = parse("<a/>", "application/xhtml+xml")
      assert Element.namespace_uri(Document.create_element(xhtml, "P")) =~ "xhtml"

      element = Document.create_element_ns(document, "u", "p:b")
      assert {Element.prefix(element), Element.namespace_uri(element)} == {"p", "u"}
      xmlns = "http://www.w3.org/2000/xmlns/"
      Element.set_attribute_ns(element, xmlns, "xmlns:p", "v")
      assert Element.outer_html(element) == ~s(<ns1:b xmlns:ns1="u" xmlns:p="v"/>)

      # The HTML of names that the parser does not give.
      element = Document.create_element_ns(html, "u", "p:b")
      Element.set_attribute_ns(element, xmlns, "xmlns:p", "v")
      Element.set_attribute_ns(element, xmlns, "xmlns", "v")
      Element.set_attribute_ns(element, "http://www.w3.org/XML/1998/namespace", "q:lang", "en")
      assert Element.outer_html(element) == ~s(<p:b xmlns:p="v" xmlns="v" xml:lang="en"></p:b>)
      element = Document.create_element_ns(html, "http://www.w3.org/2000/svg", "path")

      element =
        Element.append(
          element,
          Document.create_element_ns(html, "http://www.w3.org/1998/Math/MathML", "mi")
        )

      assert Element.outer_html(element) == "<path><mi></mi></path>"
      element = Document.create_element_ns(document, "http://www.w3.org/1999/xhtml", "p:template")
      assert HTMLTemplateElement.content(element)
      element = Document.create_element_ns(document, "http://www.w3.org/1999/xhtml", "b")
      assert DOMNode.is_equal_node(element, Document.create_element(xhtml, "b"))

      cdata = Document.create_cdata_section(document, "<")
      pi = Document.create_processing_instruction(document, "b", "c d='e'")
      a = Document.document_element(document)
      Element.append(a, [cdata, pi, Document.create_text_node(document, "<")])
      assert Element.outer_html(a) == "<a><![CDATA[<]]><?b c d='e'?>&lt;</a>"

      assert {ProcessingInstruction.target(pi), ProcessingInstruction.data(pi)} ==
               {"b", "c d='e'"}

      ProcessingInstruction.data(pi, "")
      ProcessingInstruction.append_data(pi, "x")
      CDATASection.append_data(cdata, "&")
      assert Element.outer_html(a) == "<a><![CDATA[<&]]><?b x?>&lt;</a>"

      for name <- ["", "1", "a b", "a>", "é "],
          do: error("InvalidCharacterError", fn -> Document.create_element(document, name) end)

      error("NotSupportedError", fn -> Document.create_cdata_section(html, "") end)
      error("InvalidCharacterError", fn -> Document.create_cdata_section(document, "]]>") end)

      for {target, data} <- [{"1", ""}, {"", ""}, {"a b", ""}, {"a", "?>"}] do
        error("InvalidCharacterError", fn ->
          Document.create_processing_instruction(document, target, data)
        end)
      end
    end

    test "the document of a node with no document" do
      assert DOMNode.owner_document(Text.new()) == nil
      assert DOMNode.owner_document(DOMNode.clone_node(Comment.new("a"))) == nil
      assert DOMNode.owner_document(Document.new()) == nil
      assert Document.content_type(Document.new()) == "application/xml"
    end

    test "clone_node/2, import_node/3, and adopt_node/2" do
      document = parse("<p id=a>b<template>c</template></p>")
      p = one(document, "p")
      Element.set_attribute(p, "x", "y")
      shallow = DOMNode.clone_node(p)
      deep = DOMNode.clone_node(p, true)
      assert Element.outer_html(shallow) == ~s(<p id="a" x="y"></p>)
      assert DOMNode.is_equal_node(deep, p)
      assert Element.outer_html(deep) == Element.outer_html(p)
      assert DOMNode.is_same_node(DOMNode.owner_document(deep), document)
      DOMNode.text_content(deep, "")
      assert body(document) == ~s(<p id="a" x="y">b<template>c</template></p>)

      # A copy of a document is a document that did not change.
      copy = DOMNode.clone_node(document, true)
      DOMNode.text_content(p, "")
      assert DOMNode.text_content(one(copy, "p")) == "b"

      other = parse("")
      import = Document.import_node(other, one(copy, "p"), true)
      assert DOMNode.is_same_node(DOMNode.owner_document(import), other)
      assert DOMNode.parent_node(import) == nil
      assert Document.import_node(other, p) |> Element.outer_html() == ~s(<p id="a" x="y"></p>)

      assert DOMNode.is_same_node(Document.adopt_node(other, p), p)
      assert DOMNode.is_same_node(DOMNode.owner_document(p), other)
      assert DOMNode.parent_node(p) == nil
      assert body(document) == ""

      template = Document.import_node(other, one(copy, "template"))
      assert Element.outer_html(template) == "<template></template>"
      doctype = Document.doctype(parse("<!DOCTYPE html>"))
      assert DocumentType.name(Document.import_node(other, doctype)) == "html"

      error("NotSupportedError", fn -> Document.import_node(other, document) end)
      error("NotSupportedError", fn -> Document.adopt_node(other, document) end)
    end
  end

  describe "the title and the body" do
    test "title/2" do
      document = parse("<title>a</title>")
      assert Document.title(Document.title(document, " b  c ")) == "b c"
      assert DOMNode.text_content(one(document, "title")) == " b  c "
      Element.remove(one(document, "title"))
      Document.title(document, "d")
      assert Element.outer_html(Document.head(document)) == "<head><title>d</title></head>"
      Element.remove(Document.head(document))
      assert Document.title(Document.title(document, "e")) == ""
      assert Document.title(Document.title(Document.new(), "e")) == ""

      svg = xml("<svg xmlns='http://www.w3.org/2000/svg'><a/></svg>")
      Document.title(svg, "f")
      assert Element.outer_html(Document.document_element(svg)) =~ "<title>f</title><a/>"
      Document.title(svg, "g")
      assert Document.title(svg) == "g"
      assert Document.title(Document.title(xml("<a/>"), "h")) == ""
    end

    test "body/2" do
      document = parse("<p>a")
      old = Document.body(document)
      new = Document.create_element(document, "body")
      Document.body(document, new)
      assert DOMNode.is_same_node(Document.body(document), new)
      assert DOMNode.parent_node(old) == nil
      Document.body(document, new)
      assert DOMNode.is_same_node(Document.body(document), new)
      Element.remove(new)
      Document.body(document, old)
      assert body(document) == "<p>a</p>"

      error("HierarchyRequestError", fn -> Document.body(document, one(document, "p")) end)
      error("HierarchyRequestError", fn -> Document.body(Document.new(), old) end)
    end
  end

  describe "the process of a document" do
    # The process that has the changes, or `nil`.
    defp server(node), do: Handle.process(node.tree)

    test "starts with the first change, one for each owner" do
      a = parse("<p>")
      b = parse("<p>")
      assert {server(a), server(b)} == {nil, nil}
      Element.id(one(a, "p"), "x")
      assert is_pid(server(a))
      assert server(b) == nil
      Element.id(one(b, "p"), "x")
      assert server(a) == server(b)
    end

    test "stops with its owner" do
      test = self()

      owner =
        spawn_link(fn ->
          document = parse("<p>a")
          Element.id(one(document, "p"), "b")
          send(test, {:document, document, server(document)})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:document, document, pid}, 5_000
      p = one(document, "p")
      assert Element.id(p) == "b"

      new = Document.create_element(DOMNode.owner_document(p), "b")
      monitor = Process.monitor(pid)
      # A message that it does not know has no effect.
      send(pid, :other)
      send(owner, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000

      # The node with the process, and the node with the value.
      error("InvalidStateError", fn -> Element.id(p) end)
      error("InvalidStateError", fn -> Element.id(p, "c") end)
      error("InvalidStateError", fn -> Element.id(new, "c") end)
      Poll.eventually(fn -> Server.find(document.tree.id) == nil end)
      error("InvalidStateError", fn -> Document.body(document) end)

      # A change that began before the first change of the document.
      call = [Server.start(self()), [document.tree], :before, [{:node, document.tree.id, 0}, []]]
      assert apply(Server, :change, call) == :different
      assert Server.find(document.tree.id) == nil
      assert inspect(p) == "#Web.Element<...>"
    end

    test "a document of a process that stopped goes to the process that changes it" do
      document = Task.await(Task.async(fn -> parse("<p>a") end))
      Element.id(one(document, "p"), "b")
      assert body(document) == ~s(<p id="b">a</p>)
    end

    test "two owners" do
      mine = parse("<p>")
      test = self()

      spawn_link(fn ->
        document = parse("<i>")
        Element.id(one(document, "i"), "a")
        send(test, {:document, document})

        receive do
          :stop -> :ok
        end
      end)

      assert_receive {:document, other}, 5_000
      # A document that did not change goes to the process of the other one.
      assert DOMNode.append_child(Document.body(other), one(parse("<u>"), "u"))
      Element.id(one(mine, "p"), "b")
      i = one(other, "i")
      error("WrongDocumentError", fn -> DOMNode.append_child(Document.body(mine), i) end)
      DOMNode.append_child(Document.body(mine), Document.import_node(mine, i, true))
      assert body(mine) == ~s(<p id="b"></p><i id="a"></i>)

      # A new node goes to the process of its document.
      b = Document.create_element(other, "b")
      Element.id(b, "c")
      assert server(b) == server(other)
    end

    test "a change that finds a different process starts again" do
      registry = LazyStream.registry()
      document = parse("<p>")
      test = self()

      # A process that has the name of the document, and has not set its flag.
      other =
        spawn_link(fn ->
          {:ok, _} = Registry.register(registry, {Document, document.tree.id}, nil)
          send(test, :registered)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :registered, 5_000
      change = Task.async(fn -> Element.id(one(document, "p"), "a") end)
      assert Task.yield(change, 50) == nil
      send(other, :stop)
      Task.await(change)
      assert body(document) == ~s(<p id="a"></p>)
    end

    test "a change that finds a process that stops starts again" do
      document = parse("<p>")
      test = self()

      # A process that has the name of the process of the owner, and that stops with
      # its first call.
      spawn(fn ->
        {:ok, _} = Registry.register(LazyStream.registry(), {Document, test}, nil)
        send(test, :registered)

        receive do
          {:"$gen_call", _from, _request} -> :ok
        end
      end)

      assert_receive :registered, 5_000
      Element.id(one(document, "p"), "a")
      assert body(document) == ~s(<p id="a"></p>)
    end

    test "a document of a different node of Erlang" do
      # A reference of this node, with the name of a different node.
      <<131, 90, size::16, _::binary>> =
        term = :erlang.term_to_binary(make_ref(), minor_version: 2)

      name = Atom.to_string(node())
      <<131, 90, ^size::16, 119, length, ^name::binary-size(length), rest::binary>> = term
      other = "web@other"

      id =
        :erlang.binary_to_term(
          <<131, 90, size::16, 119, byte_size(other), other::binary, rest::binary>>
        )

      document = parse("<p>a")
      document = %{document | tree: %{document.tree | id: id}}
      assert DOMNode.text_content(one(document, "p")) == "a"
      error("InvalidStateError", fn -> DOMNode.text_content(one(document, "p"), "b") end)
      copy = DOMNode.clone_node(document, true)
      DOMNode.text_content(one(copy, "p"), "b")
      assert body(copy) == "<p>b</p>"
    end

    test "changes of different processes at the same time" do
      document = parse("<ul></ul>")
      ul = one(document, "ul")

      1..20
      |> Enum.map(fn _ ->
        Task.async(fn ->
          for _ <- 1..50, do: Element.append(ul, Document.create_element(document, "li"))
        end)
      end)
      |> Task.await_many(30_000)

      assert Element.child_element_count(ul) == 1000
      assert length(Document.query_selector_all(document, "li:nth-child(odd)")) == 500
    end

    test "a promise and a variable of AsyncContext have the same document" do
      document = parse("<p>a</p>")
      variable = AsyncContext.Variable.new(name: "document")

      AsyncContext.Variable.run(variable, document, fn ->
        Promise.resolve("b")
        |> Promise.then(fn text ->
          document = AsyncContext.Variable.get(variable)
          DOMNode.text_content(one(document, "p"), text)
          Document.create_element(document, "i")
        end)
      end)
      |> await()
      |> then(&DOMNode.append_child(Document.body(document), &1))

      assert body(document) == "<p>b</p><i></i>"
    end

    test "a text that changes again and again does not use more memory" do
      document = parse("<p></p><div></div>")
      p = one(document, "p")
      div = one(document, "div")

      change = fn ->
        DOMNode.text_content(p, "a")
        Element.inner_html(div, "<template><i>b</i></template>")
      end

      entries = fn ->
        Handle.value(document, &__MODULE__.entries/2)
      end

      change.()
      change.()
      count = entries.()
      for _ <- 1..20, do: change.()
      assert entries.() == count

      # A program has this one.
      text = DOMNode.first_child(p)
      change.()
      assert DOMNode.text_content(text) == "a"
      assert DOMNode.parent_node(text) == nil
    end
  end

  def entries(%{changes: changes, contents: contents, prefixes: prefixes}, _index) do
    for map <- [changes.items, changes.links, changes.ends, changes.marked, contents, prefixes],
        do: map_size(map)
  end

  # ---- A changed document and a fresh one ----

  @names ~w(div p li svg template)
  @selectors ["*", "p", "#a", ".b", "div > *", "p ~ *", "* + li", ":empty", ":has(> p)"] ++
               [":nth-child(2)", ":nth-last-of-type(1)", ":first-child", ":not(:has(*)) + *"]

  defp markup do
    leaf = member_of(["", "x", "<!--c-->", "<p></p>", "<li id='a'>y</li>", "<svg><p/></svg>"])

    tree(leaf, fn inner ->
      map(
        {member_of(@names), member_of(["", " id='a'", " class='b'"]),
         list_of(inner, max_length: 3)},
        fn
          {name, attribute, inner} -> "<#{name}#{attribute}>#{inner}</#{name}>"
        end
      )
    end)
  end

  defp xhtml(markup) do
    parse(
      ~s(<html xmlns="http://www.w3.org/1999/xhtml"><body>#{markup}</body></html>),
      "application/xhtml+xml"
    )
  end

  defp step do
    one_of([
      {member_of([:append, :before, :after, :replace]), integer(0..40), integer(0..40)},
      {member_of([:remove, :text, :split, :class, :normalize, :clone, :content]), integer(0..40)},
      {member_of([:inner, :outer]), integer(0..40), markup()}
    ])
  end

  defp walk(node), do: [node | node |> DOMNode.child_nodes() |> Enum.flat_map(&walk/1)]

  defp run(step, document, other) do
    nodes = walk(document) ++ walk(other)
    change(step, &Enum.at(nodes, rem(&1, length(nodes))))
  rescue
    # The step is not possible for these nodes.
    _ in [Web.DOMException, Web.TypeError, FunctionClauseError, UndefinedFunctionError] -> :error
  end

  defp change({:append, a, b}, at), do: DOMNode.append_child(at.(a), at.(b))

  defp change({:before, a, b}, at),
    do: DOMNode.insert_before(DOMNode.parent_node(at.(a)), at.(b), at.(a))

  defp change({:after, a, b}, at), do: at.(a).__struct__.after(at.(a), [at.(b), "t"])

  defp change({:replace, a, b}, at),
    do: DOMNode.replace_child(DOMNode.parent_node(at.(a)), at.(b), at.(a))

  defp change({:remove, a}, at), do: at.(a).__struct__.remove(at.(a))
  defp change({:text, a}, at), do: DOMNode.text_content(at.(a), "z")
  defp change({:split, a}, at), do: Text.split_text(at.(a), 1)
  defp change({:class, a}, at), do: Element.class_name(at.(a), "b")
  defp change({:normalize, a}, at), do: DOMNode.normalize(at.(a))

  defp change({:clone, a}, at),
    do: DOMNode.append_child(at.(a), DOMNode.clone_node(at.(a), true))

  defp change({:content, a}, at),
    do: DOMNode.append_child(at.(a), HTMLTemplateElement.content(at.(a)))

  defp change({:inner, a, html}, at), do: Element.inner_html(at.(a), html)
  defp change({:outer, a, html}, at), do: Element.outer_html(at.(a), html)

  # What a program can read of each node, with the number of a node for a node.
  defp read(document) do
    nodes = walk(document)
    numbers = nodes |> Enum.map(&Handle.place/1) |> Enum.with_index() |> Map.new()
    number = &(&1 && Map.fetch!(numbers, Handle.place(&1)))
    for node <- nodes, do: {read(node, number), read_element(node, number)}
  end

  defp read(node, number) do
    steps = ~w(parent_node parent_element first_child last_child previous_sibling next_sibling)a

    {DOMNode.node_name(node), DOMNode.node_value(node), DOMNode.text_content(node),
     Enum.map(steps, &number.(apply(DOMNode, &1, [node])))}
  end

  defp read_element(%Element{} = element, number) do
    found = Enum.map(@selectors, &Element.query_selector_all(element, &1))
    named = Enum.map(["p", "*"], &Element.get_elements_by_tag_name(element, &1))
    lists = [Element.children(element) | found ++ named]

    others = [
      Element.closest(element, "div + *, .b"),
      Element.previous_element_sibling(element),
      Element.next_element_sibling(element)
    ]

    {Element.outer_html(element), Element.attributes(element),
     Element.child_element_count(element), Enum.map(others, number),
     Enum.map(lists, &Enum.map(&1, number))}
  end

  defp read_element(_node, _number), do: nil

  # Each step asks the process, so a case is slow.
  property "a document that changed reads as a fresh copy of it" do
    check all(
            a <- markup(),
            b <- markup(),
            xml <- boolean(),
            steps <- list_of(step(), min_length: 1, max_length: 12),
            max_runs: 200
          ) do
      {document, other} = if xml, do: {xhtml(a), xhtml(b)}, else: {parse(a), parse(b)}
      Enum.each(steps, &run(&1, document, other))

      for document <- [document, other] do
        copy = DOMNode.clone_node(document, true)
        assert server(copy) == nil
        assert read(document) == read(copy)
        assert DOMNode.is_equal_node(document, copy)
      end
    end
  end
end
