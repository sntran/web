defmodule Web.DOMParserTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Node, as: DOMNode

  doctest Web.DOMParser
  doctest Web.Node
  doctest Web.Document
  doctest Web.Element
  doctest Web.HTMLTemplateElement

  defp parse(html), do: DOMParser.parse_from_string(DOMParser.new(), html, "text/html")
  defp html(document), do: document |> Document.document_element() |> Element.outer_html()
  defp body(html), do: html |> parse() |> Document.body() |> Element.inner_html()
  defp ids(nodes), do: Enum.map(nodes, &(&1 && Element.id(&1)))

  describe "parse_from_string/3" do
    test "always gives a document with its three elements" do
      assert html(parse("")) == "<html><head></head><body></body></html>"

      assert html(parse("<!DOCTYPE html><p>a")) ==
               "<html><head></head><body><p>a</p></body></html>"
    end

    test "takes HTML and XML" do
      for type <- ["text/xml", "application/xml", "application/xhtml+xml", "image/svg+xml"] do
        document = DOMParser.parse_from_string(DOMParser.new(), "<a/>", type)
        assert Document.content_type(document) == type
      end

      assert_raise Web.TypeError, fn ->
        DOMParser.parse_from_string(DOMParser.new(), "", "text/plain")
      end
    end

    test "replaces bytes that are not UTF-8, as a string of Web IDL" do
      assert body("a\xFFb") == "a\uFFFDb"
    end

    test "escapes the text and the attributes" do
      assert body("<p title='&quot;<&nbsp;'>&lt;&amp;&nbsp;&quot;<br></p><!--x--><?a b>") ==
               ~s(<p title="&quot;&lt;&nbsp;">&lt;&amp;&nbsp;"<br></p><!--x--><?a b?>)

      assert body("<xmp>a<b&amp;</xmp><svg><style>&lt;</style><path/></svg>") ==
               "<xmp>a<b&amp;</xmp><svg><style>&lt;</style><path></path></svg>"
    end

    test "an element deeper than 512 has no children" do
      document = parse(String.duplicate("<div>", 600) <> "x")
      assert length(Document.query_selector_all(document, "div")) == 600

      deep = Stream.iterate(Document.body(document), &Element.last_element_child/1)
      assert deep |> Enum.take_while(& &1) |> length() == 512

      for html <- ["<b>", "<svg>", "<a>", "<li>", "<b id=1><i>", "<selectedcontent>"] do
        document = parse(String.duplicate("<div>", 600) <> html <> "x<p>y")
        assert DOMNode.text_content(Document.body(document)) == "xy"
      end
    end

    test "the first attribute with a name has an effect" do
      assert body("<p a=1 b=2 A=3>x") == ~s(<p a="1" b="2">x</p>)
      many = Enum.map_join(1..9, " ", &"a#{&1}=x")
      assert body("<p #{many} a9=y>") == body("<p #{many}>")
    end

    test "does not change the flags of the process" do
      html = "<!DOCTYPE html>" <> String.duplicate("<p>a", 10_000)
      xml = "<a>" <> String.duplicate("<b/>", 10_000) <> "</a>"
      flags = [:min_heap_size, :max_heap_size]

      for limit <- [0, 50_000_000] do
        Task.async(fn ->
          Process.flag(:max_heap_size, limit)
          before = Process.info(self(), flags)
          assert html |> parse() |> Document.query_selector_all("p") |> length() == 10_000
          document = DOMParser.parse_from_string(DOMParser.new(), xml, "text/xml")
          assert document |> Document.query_selector_all("b") |> length() == 10_000
          assert Process.info(self(), flags) == before
        end)
        |> Task.await()
      end
    end

    test "the time for a document with many open elements is not quadratic" do
      html = String.duplicate("<x>", 20_000) <> String.duplicate("<y></x>", 20_000)
      assert length(Document.query_selector_all(parse(html), "x")) == 20_000
    end

    property "the HTML of a document gives the same document" do
      tag = member_of(~w(div span em ul ol section h1 code))

      tree =
        tree(string(:alphanumeric, min_length: 1), fn child ->
          map({tag, string(:printable), list_of(child, max_length: 4)}, fn {tag, value, children} ->
            value = String.replace(value, "\r", "")
            {tag, value, children}
          end)
        end)

      check all(tree <- tree) do
        document = parse("<!DOCTYPE html><div>" <> write(tree) <> "</div>")
        again = parse("<!DOCTYPE html>" <> html(document))
        assert DOMNode.is_equal_node(document, again)
        assert html(again) == html(document)
      end
    end

    defp write(text) when is_binary(text), do: text

    defp write({tag, value, children}) do
      value = value |> String.replace("&", "&amp;") |> String.replace("\"", "&quot;")
      "<#{tag} title=\"#{value}\">#{Enum.map(children, &write/1)}</#{tag}>"
    end
  end

  describe "Document" do
    test "the parts of the document" do
      document =
        parse("""
        <!DOCTYPE html PUBLIC "p" "s"><title> A
          page </title><form name=f></form><a href=x id=a></a><a id=b></a><map><area href=y id=c></map>
        <img id=d name=f><script id=e></script><svg><a href=z></a><title>no</title></svg>
        """)

      assert Document.title(document) == "A page"
      assert ids([Document.get_element_by_id(document, "c")]) == ["c"]
      assert Document.get_element_by_id(document, "") == nil
      assert Document.get_element_by_id(document, "none") == nil
      assert ids(Document.links(document)) == ["a", "c"]
      assert ids(Document.images(document)) == ["d"]
      assert ids(Document.scripts(document)) == ["e"]
      assert length(Document.forms(document)) == 1

      assert document |> Document.get_elements_by_name("f") |> Enum.map(&Element.local_name/1) ==
               ["form", "img"]

      assert Document.content_type(document) == "text/html"
      assert Document.character_set(document) == "UTF-8"
      assert Document.compat_mode(document) == "CSS1Compat"
      assert document |> Document.head() |> Element.tag_name() == "HEAD"

      doctype = Document.doctype(document)

      assert {DocumentType.name(doctype), DocumentType.public_id(doctype),
              DocumentType.system_id(doctype)} == {"html", "p", "s"}
    end

    test "a document with no doctype, no title, and a frameset" do
      document = parse("<frameset id=f>")
      assert Document.doctype(document) == nil
      assert Document.title(document) == ""
      assert Document.compat_mode(document) == "BackCompat"
      assert Element.id(Document.body(document)) == "f"
    end

    test "the quirks of the doctype" do
      for {doctype, mode} <- [
            {"html", "CSS1Compat"},
            {"x", "BackCompat"},
            {"", "BackCompat"},
            {~s(html PUBLIC "HTML"), "BackCompat"},
            {~s(html PUBLIC "-//W3C//DTD HTML 3.2 Final//EN"), "BackCompat"},
            {~s(html SYSTEM "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd"),
             "BackCompat"},
            {~s(html PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN"), "BackCompat"},
            {~s(html PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN" "http://x"), "CSS1Compat"},
            {~s(html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "http://x"), "CSS1Compat"},
            {~s(html PUBLIC "x), "BackCompat"}
          ] do
        assert {doctype, Document.compat_mode(parse("<!DOCTYPE #{doctype}>"))} == {doctype, mode}
      end

      # Only quirks mode puts a table in a paragraph.
      assert body("<p><table></table>") == "<p><table></table></p>"
      assert body("<!DOCTYPE html><p><table></table>") == "<p></p><table></table>"
    end
  end

  describe "Element" do
    test "names and attributes" do
      document =
        parse(
          ~s(<div ID=a Class=" x y x " data-A=1 a></div><svg viewbox=2 xlink:href=b><linearGradient id=g /></svg>)
        )

      div = Document.query_selector(document, "div")
      svg = Document.query_selector(document, "svg")
      gradient = Document.get_element_by_id(document, "g")

      assert {Element.tag_name(div), Element.local_name(div), Element.id(div)} ==
               {"DIV", "div", "a"}

      assert Element.class_name(div) == " x y x "
      assert Enum.to_list(Element.class_list(div)) == ["x", "y"]
      assert Enum.empty?(Element.class_list(svg))
      assert {Element.id(svg), Element.class_name(svg)} == {"", ""}

      assert Element.attributes(div) == [
               {"id", "a"},
               {"class", " x y x "},
               {"data-a", "1"},
               {"a", ""}
             ]

      assert Element.get_attribute_names(svg) == ["viewBox", "xlink:href"]
      assert Element.get_attribute(div, "DATA-A") == "1"
      assert Element.get_attribute(div, "b") == nil
      assert Element.get_attribute(svg, "viewBox") == "2"
      assert Element.get_attribute(svg, "viewbox") == nil
      assert Element.has_attribute(div, "a")
      refute Element.has_attribute(div, "b")
      assert Element.has_attributes(div)
      refute Element.has_attributes(Document.head(document))
      assert Element.tag_name(gradient) == "linearGradient"
      assert Element.namespace_uri(div) == "http://www.w3.org/1999/xhtml"
      assert Element.namespace_uri(svg) == "http://www.w3.org/2000/svg"
      math = Document.query_selector(parse("<math>"), "math")
      assert Element.namespace_uri(math) == "http://www.w3.org/1998/Math/MathML"
    end

    test "elements below and beside an element" do
      document =
        parse(
          "a<p id=a>b<i id=b class='x y'></i>c<I id=c class=y></I><!--d--></p>e<p id=d><svg id=e><clipPath id=f /></svg>"
        )

      a = Document.get_element_by_id(document, "a")
      b = Document.get_element_by_id(document, "b")

      assert ids(Element.children(a)) == ["b", "c"]
      assert Element.child_element_count(a) == 2
      assert ids([Element.first_element_child(a), Element.last_element_child(a)]) == ["b", "c"]
      assert ids([Element.first_element_child(b), Element.last_element_child(b)]) == [nil, nil]

      assert ids([Element.next_element_sibling(a), Element.previous_element_sibling(a)]) == [
               "d",
               nil
             ]

      assert ids([Element.next_element_sibling(b), Element.previous_element_sibling(b)]) == [
               "c",
               nil
             ]

      assert ids(Document.get_elements_by_tag_name(document, "I")) == ["b", "c"]
      assert ids(Document.get_elements_by_tag_name(document, "clipPath")) == ["f"]
      assert Document.get_elements_by_tag_name(document, "clippath") == []
      assert ids(Element.get_elements_by_tag_name(a, "*")) == ["b", "c"]
      assert ids(Element.get_elements_by_class_name(a, " y x ")) == ["b"]
      assert ids(Element.get_elements_by_class_name(a, " ")) == []
      # In quirks mode, the case of a class has no effect.
      assert ids(Document.get_elements_by_class_name(document, "Y")) == ["b", "c"]
      assert Document.get_elements_by_class_name(parse("<!DOCTYPE html><i class=y>"), "Y") == []

      assert Element.inner_html(Document.query_selector(parse("<br>"), "br")) == ""

      assert Element.inner_html(a) ==
               ~s(b<i id="b" class="x y"></i>c<i id="c" class="y"></i><!--d-->)
    end

    test "the selectors of an element" do
      document = parse("<div id=a><p id=b><i id=c></i></p></div>")
      c = Document.get_element_by_id(document, "c")
      assert Element.matches(c, "p > i")
      refute Element.matches(c, "p")

      assert ids([
               Element.closest(c, "i"),
               Element.closest(c, "div p, html"),
               Element.closest(c, "b")
             ]) == ["c", "b", nil]

      b = Element.closest(c, "p")
      assert ids(Element.query_selector_all(b, "div i")) == ["c"]
      assert Element.query_selector(b, ":scope > div") == nil
      assert ids([Element.query_selector(b, ":scope > i")]) == ["c"]
    end
  end

  describe "Node" do
    test "the nodes of each type" do
      document =
        parse(
          "<!DOCTYPE html><p>a<!--b--><?c d='e' f=\"&lt;&#65;&#x42;\"><i>g</i></p><template>h</template>"
        )

      p = Document.query_selector(document, "p")
      [text, comment, instruction, i] = DOMNode.child_nodes(p)
      doctype = Document.doctype(document)
      content = document |> Document.query_selector("template") |> HTMLTemplateElement.content()

      nodes = [p, text, instruction, comment, document, doctype, content]
      assert Enum.map(nodes, &DOMNode.node_type/1) == [1, 3, 7, 8, 9, 10, 11]
      assert {DOMNode.element_node(), DOMNode.text_node(), DOMNode.document_node()} == {1, 3, 9}

      assert Enum.map(nodes, &DOMNode.node_name/1) ==
               ["P", "#text", "c", "#comment", "#document", "html", "#document-fragment"]

      data = ~s(d='e' f="&lt;&#65;&#x42;")
      assert Enum.map(nodes, &DOMNode.node_value/1) == [nil, "a", data, "b", nil, nil, nil]
      assert Enum.map(nodes, &DOMNode.text_content/1) == ["ag", "a", data, "b", nil, nil, "h"]

      assert {Text.data(text), Comment.data(comment), ProcessingInstruction.data(instruction)} ==
               {"a", "b", data}

      assert ProcessingInstruction.target(instruction) == "c"
      assert ProcessingInstruction.get_attribute_names(instruction) == ["d", "f"]
      assert ProcessingInstruction.get_attribute(instruction, "f") == "<AB"
      assert ProcessingInstruction.has_attribute(instruction, "d")
      refute ProcessingInstruction.has_attribute(instruction, "x")
      assert ProcessingInstruction.has_attributes(instruction)

      for node <- [text, comment, instruction] do
        assert node.__struct__.next_element_sibling(node) == i
        assert node.__struct__.previous_element_sibling(node) == nil
      end

      assert DOMNode.parent_node(text) == p
      assert DOMNode.parent_element(text) == p
      assert DOMNode.parent_element(Document.document_element(document)) == nil
      assert DOMNode.parent_node(Document.document_element(document)) == document
      assert DOMNode.parent_node(document) == nil
      assert DOMNode.parent_element(document) == nil

      assert {DOMNode.first_child(p), DOMNode.last_child(p), DOMNode.first_child(text)} ==
               {text, i, nil}

      assert DOMNode.last_child(text) == nil
      assert DOMNode.has_child_nodes(p) and not DOMNode.has_child_nodes(text)
      assert {DOMNode.next_sibling(text), DOMNode.previous_sibling(comment)} == {comment, text}
      assert {DOMNode.next_sibling(i), DOMNode.previous_sibling(text)} == {nil, nil}
      assert {DOMNode.next_sibling(document), DOMNode.previous_sibling(document)} == {nil, nil}

      assert {DOMNode.owner_document(p), DOMNode.owner_document(document),
              DOMNode.owner_document(content)} == {document, nil, nil}

      assert {DOMNode.get_root_node(text), DOMNode.get_root_node(content)} == {document, content}
      assert DOMNode.connected?(text) and not DOMNode.connected?(content)
    end

    test "the attributes of a processing instruction" do
      for {data, names} <- [
            {"a='1' b = \"2\"  ", ["a", "b"]},
            {"", []},
            {"a", []},
            {"a=1", []},
            {"a='1'b='2'", []},
            {"a='1' a='2'", []},
            {"a='&x;'", []},
            {"a='&'", []},
            {"a='&#0;'", []},
            {"a='&#x110000;'", []}
          ] do
        node = parse("<?x #{data}>") |> DOMNode.first_child()
        assert {data, ProcessingInstruction.get_attribute_names(node)} == {data, names}
      end
    end

    test "two nodes" do
      document = parse("<p id=a class=b>x</p><p class=b id=a>x</p><p id=a class=b>y</p>")
      [a, b, c] = Document.query_selector_all(document, "p")
      text = DOMNode.first_child(a)
      other = parse("<p id=a class=b>x")

      assert DOMNode.is_same_node(a, a)
      refute DOMNode.is_same_node(a, b)
      refute DOMNode.is_same_node(a, nil)
      refute DOMNode.is_same_node(document, other)
      assert DOMNode.is_equal_node(a, b)
      assert DOMNode.is_equal_node(a, Document.query_selector(other, "p"))
      refute DOMNode.is_equal_node(a, c)
      refute DOMNode.is_equal_node(a, text)
      refute DOMNode.is_equal_node(a, nil)
      assert DOMNode.contains(a, text) and DOMNode.contains(a, a)
      refute DOMNode.contains(a, b) or DOMNode.contains(text, a) or DOMNode.contains(a, nil)
      refute DOMNode.contains(document, other)

      assert DOMNode.compare_document_position(a, a) == 0
      assert DOMNode.compare_document_position(a, b) == DOMNode.document_position_following()
      assert DOMNode.compare_document_position(b, a) == DOMNode.document_position_preceding()
      assert DOMNode.compare_document_position(a, text) == 20
      assert DOMNode.compare_document_position(text, a) == 10

      assert Enum.sort([
               DOMNode.compare_document_position(a, other),
               DOMNode.compare_document_position(other, a)
             ]) == [35, 37]
    end

    test "the contents of a template are not below it, also for is_equal_node/2" do
      [a, b, c] =
        Document.query_selector_all(
          parse("<template>x</template><template>x</template><template>y</template>"),
          "template"
        )

      assert DOMNode.is_equal_node(a, b)
      assert DOMNode.is_equal_node(a, c)

      refute DOMNode.is_equal_node(
               HTMLTemplateElement.content(a),
               HTMLTemplateElement.content(c)
             )

      assert DOMNode.text_content(a) == ""
      assert Element.outer_html(a) == "<template>x</template>"
    end
  end

  test "the contents of a template" do
    document = parse("<template><tr id=a><td>b</tr></template>")
    template = Document.query_selector(document, "template")
    content = HTMLTemplateElement.content(template)
    assert ids([DocumentFragment.get_element_by_id(content, "a")]) == ["a"]
    assert ids(DocumentFragment.children(content)) == ["a"]
    assert ids(DocumentFragment.query_selector_all(content, ":scope > tr")) == ["a"]
    assert DocumentFragment.query_selector(content, "tr:root") == nil
    assert DocumentFragment.child_element_count(content) == 1

    assert_raise Web.TypeError, ~r/is not a template/, fn ->
      HTMLTemplateElement.content(Document.body(document))
    end
  end

  test "the inspect text has the start of a node" do
    document =
      parse("<!DOCTYPE html><html lang=en><p id=a>b<!--c--><?d e><template><i>f</i></template>")

    [p] = Document.query_selector_all(document, "p")
    nodes = [document, Document.doctype(document), p | Enum.take(DOMNode.child_nodes(p), 3)]
    content = document |> Document.query_selector("template") |> HTMLTemplateElement.content()

    assert Enum.map(nodes ++ [content], &inspect/1) == [
             ~s(#Web.Document<<!DOCTYPE html><html lang="en">>),
             "#Web.DocumentType<<!DOCTYPE html>>",
             ~s(#Web.Element<<p id="a">>),
             "#Web.Text<b>",
             "#Web.Comment<<!--c-->>",
             "#Web.ProcessingInstruction<<?d e?>>",
             "#Web.DocumentFragment<<i>>"
           ]
  end

  test "tags at a place where a table or a template does not permit them" do
    assert content("<template><tbody></tbody><table></template>") == "<tbody></tbody>"
    assert content("<template><form><div></form>x</template>") == "<form><div></div></form>x"
    assert content("<template></form>x</template>") == "x"
    assert body("<p>a</body></template>b") == "<p>ab</p>"

    assert body("<table><caption><template></template>a<tr><td>b</table>") ==
             "<table><caption><template></template>a</caption><tbody><tr><td>b</td></tr></tbody></table>"
  end

  defp content(html, selector \\ "template"),
    do: html |> parse() |> Document.query_selector(selector) |> Element.inner_html()

  test "the steps between many siblings are not quadratic" do
    document = parse("<ul>" <> String.duplicate("<li>a<b>c</b></li>x", 20_000) <> "</ul>")
    list = Document.query_selector(document, "ul")
    steps = fn first, next -> first |> Stream.iterate(next) |> Enum.take_while(& &1) end

    assert length(steps.(DOMNode.last_child(list), &DOMNode.previous_sibling/1)) == 40_000
    assert length(steps.(DOMNode.first_child(list), &DOMNode.next_sibling/1)) == 40_000
    assert Element.child_element_count(list) == 20_000

    texts = list |> DOMNode.child_nodes() |> Enum.filter(&is_struct(&1, Text))
    assert texts |> List.last() |> Text.previous_element_sibling() |> Element.local_name() == "li"
  end

  test "an element with no element as a child" do
    for html <- ["<p></p>", "<p>a</p>", "<p><!--a-->b</p>"] do
      paragraph = html |> parse() |> Document.query_selector("p")
      assert Element.child_element_count(paragraph) == 0
      assert Element.first_element_child(paragraph) == nil
      assert Element.last_element_child(paragraph) == nil
    end
  end

  describe "a patch of the content" do
    test "a template gives its content to the place with its name" do
      assert body(
               ~s(<div><?start name="a">old<b>old</b><?end></div><template for=a>new<i>x</template>y)
             ) ==
               "<div>new<i>x</i></div>y"

      assert body(~s(<div>a<?marker name="a">b</div><template for=a><i>x</template>)) ==
               "<div>a<i>x</i>b</div>"

      assert body(~s(<div><?start name="a"><b>old</b></div><template for=a>new</template>)) ==
               "<div>new</div>"

      assert body(
               ~s(<p><?start name="a"><?start name="b"><?end><!--x--><?end>z</p><template for=a>new</template>)
             ) ==
               "<p>new<!--x-->z</p>" |> String.replace("<!--x-->", "")
    end

    test "the content has the namespace of the place" do
      document =
        parse(~s(<svg><?marker name="a"></svg><template for=a><circle /><p>x</p></template>))

      assert Element.inner_html(Document.query_selector(document, "svg")) == "<circle></circle>x"
      assert Element.namespace_uri(Document.query_selector(document, "circle")) =~ "svg"

      assert body(~s(<svg><desc><?marker name="a"></desc></svg><template for=a><p>x</template>)) ==
               "<svg><desc><p>x</p></desc></svg>"
    end

    test "a patch can remove the head and the body" do
      document = parse(~s(<html><?start name="a"><head><body>x<template for=a>y</template>z))
      assert html(document) == "<html>y</html>"
      assert {Document.head(document), Document.body(document)} == {nil, nil}
    end

    test "the name selects the place" do
      assert body(
               ~s(<p><?end><?marker name="b"?><?marker name="a"?></p><template for=a>x</template>)
             ) ==
               ~s(<p><?end ?><?marker name="b"?>x</p>)
    end

    test "a template with no place is a template" do
      for html <- [
            ~s(<template for="a">x</template>),
            ~s(<?marker name="a"?><template for="">x</template>),
            ~s(<?marker name="a"?><template for="b">x</template>),
            ~s(<?marker x="a"?><template for="a">x</template>),
            ~s(<math><mi><?marker name="a"?></mi></math><template for="a">x</template>),
            ~s(<template><p><?marker name="a"?></p></template><template for="a">x</template>)
          ] do
        assert body("<p></p>" <> html) == "<p></p>" <> html
      end
    end
  end

  describe "selectedcontent" do
    test "is not in a part that a patch removed" do
      assert body(
               ~s(<p><?start name="a"><select><selectedcontent></selectedcontent><option>b</select></p><template for=a>x</template>)
             ) ==
               "<p>x</p>"
    end

    defp selected(select, options),
      do:
        body(
          "<select #{select}><button><selectedcontent></selectedcontent></button>#{options}</select>"
        )
        |> content("selectedcontent")

    test "has a copy of the content of the option" do
      assert selected("", "<option>a<option>b") == "a"

      assert selected("", "<option>a<option selected>b <i id=x>c</i><script>1</script>") ==
               ~s(b <i id="x">c</i>)

      assert selected("", "<option selected>a<option selected>b") == "b"
      assert selected("", "<option disabled>a<option>b") == "b"
      assert selected("", "<optgroup disabled><option>a</optgroup><div><option>b</div>") == "b"
      assert selected("size=3", "<option>a") == ""
      assert selected("size=x", "<option>a") == "a"
      assert selected("", "") == ""
      assert selected("", " <template><option>c</template>x<option>a") == "a"

      assert selected(
               "",
               "<option>a<iframe></iframe><template><i>b</i><object></object></template>"
             ) ==
               "a<template><i>b</i></template>"

      assert selected("", "<option><svg><script>1</script><g></g></svg>") == "<svg><g></g></svg>"
      assert selected("", "<hr><option disabled>a") == ""
      assert selected("", "<svg><path/></svg><option>a") == "a"

      assert selected("", "<optgroup><svg><desc><optgroup><option>b</svg></optgroup><option>a") ==
               "a"
    end

    test "can come after the options" do
      assert "<select><option>a<template>b</template></option><selectedcontent></select>"
             |> body()
             |> content("selectedcontent") == "a<template>b</template>"
    end

    test "has each option of a select with many" do
      assert selected("multiple", "<option value=1>a<option>b") ==
               ~s(<option value="1">a</option><option>b</option>)
    end

    test "has no copy at another place" do
      for html <- [
            "<selectedcontent>x</selectedcontent><select><option>a</select>",
            "<select><option>a<selectedcontent>x</selectedcontent></select>",
            "<template><select><selectedcontent>x</selectedcontent><option>a</select></template>"
          ] do
        assert body("<p>" <> html) =~ "<selectedcontent>x</selectedcontent>"
      end
    end
  end

  describe "an XML document" do
    defp xml(text, type \\ "application/xml"),
      do: DOMParser.parse_from_string(DOMParser.new(), text, type)

    test "text that is not correct gives a document with the error" do
      document = xml("<a>\n<b></a>", "image/svg+xml")
      error = Document.document_element(document)
      assert Element.tag_name(error) == "parsererror"

      assert Element.namespace_uri(error) ==
               "http://www.mozilla.org/newlayout/xml/parsererror.xml"

      assert DOMNode.text_content(error) == "Line 2, column 6: the end tag of <b> is missing."
      assert Document.content_type(document) == "image/svg+xml"
    end

    test "the names have their case, and can have a prefix" do
      document =
        xml(
          "<Feed xmlns='urn:a' xmlns:B='urn:b'><B:Item Id='1' B:id='2' xml:lang='de'/><item/></Feed>"
        )

      item = Document.query_selector(document, "Item")

      assert Document.query_selector(document, "feed") == nil
      assert Document.query_selector(document, "[id]") == nil
      assert ids(Document.query_selector_all(document, "[Id], :lang(de)")) == [""]

      assert {Element.tag_name(item), Element.local_name(item), Element.prefix(item)} ==
               {"B:Item", "Item", "B"}

      assert DOMNode.node_name(item) == "B:Item"
      assert Element.prefix(Document.document_element(document)) == nil
      assert Element.namespace_uri(item) == "urn:b"
      assert {Element.get_attribute(item, "Id"), Element.get_attribute(item, "id")} == {"1", nil}
      assert Element.get_attribute(item, "B:id") == "2"
      assert Element.get_attribute_ns(item, "urn:b", "id") == "2"
      assert Element.get_attribute_ns(item, nil, "Id") == "1"
      assert Element.get_attribute_ns(item, "", "id") == nil
      assert Element.has_attribute_ns(item, "http://www.w3.org/XML/1998/namespace", "lang")
      refute Element.has_attribute_ns(item, "urn:a", "id")

      assert Document.get_elements_by_tag_name(document, "Item") == []
      assert Document.get_elements_by_tag_name(document, "B:Item") == [item]
      assert Document.get_elements_by_tag_name_ns(document, "urn:b", "*") == [item]
      assert Document.get_elements_by_tag_name_ns(document, "*", "Item") == [item]
      assert Document.get_elements_by_tag_name_ns(document, "urn:a", "Item") == []

      assert Element.get_elements_by_tag_name_ns(
               Document.document_element(document),
               "urn:a",
               "item"
             ) != []

      assert xml("<a/>") |> Document.get_elements_by_tag_name_ns("", "a") |> length() == 1
      assert inspect(item) == ~s(#Web.Element<<B:Item Id="1" B:id="2" xml:lang="de">>)
    end

    test "the namespaces of the prefixes" do
      document = xml("<!DOCTYPE a><a xmlns='u' xmlns:p='v'><p:b xmlns='' xmlns:q='w'>x</p:b></a>")
      a = Document.document_element(document)
      b = Element.first_element_child(a)
      text = DOMNode.first_child(b)

      for node <- [b, text] do
        assert DOMNode.lookup_namespace_uri(node, "p") == "v"
        assert DOMNode.lookup_namespace_uri(node, "q") == "w"
        assert DOMNode.lookup_namespace_uri(node, nil) == nil
        assert DOMNode.lookup_namespace_uri(node, "xmlns") == "http://www.w3.org/2000/xmlns/"
        assert DOMNode.is_default_namespace(node, "")
        assert DOMNode.lookup_prefix(node, "v") == "p"
        assert DOMNode.lookup_prefix(node, "w") == "q"
      end

      assert DOMNode.lookup_namespace_uri(document, "") == "u"
      assert DOMNode.lookup_namespace_uri(a, "q") == nil
      assert DOMNode.is_default_namespace(a, "u")

      assert {DOMNode.lookup_prefix(a, "v"), DOMNode.lookup_prefix(a, "u"),
              DOMNode.lookup_prefix(a, nil)} == {"p", nil, nil}

      # A doctype has a document as its parent, and not an element.
      assert DOMNode.lookup_namespace_uri(Document.doctype(document), "p") == nil
      assert DOMNode.lookup_prefix(Document.doctype(document), "v") == nil

      assert DOMNode.lookup_namespace_uri(parse("<svg xmlns:p=u>"), nil) ==
               "http://www.w3.org/1999/xhtml"

      fragment =
        HTMLTemplateElement.content(Document.query_selector(parse("<template>"), "template"))

      assert {DOMNode.lookup_namespace_uri(fragment, "p"), DOMNode.lookup_prefix(fragment, "u")} ==
               {nil, nil}

      # Only `xlink` is a prefix in an HTML document.
      svg =
        Document.query_selector(parse("<svg xmlns:xlink=x xmlns:p=u xmlns=v xml:space=a>"), "svg")

      assert {DOMNode.lookup_namespace_uri(svg, "xlink"), DOMNode.lookup_namespace_uri(svg, "p")} ==
               {"x", nil}

      assert DOMNode.lookup_prefix(svg, "x") == "xlink"
      assert Element.get_attribute_ns(svg, "http://www.w3.org/2000/xmlns/", "xmlns") == "v"
      assert Element.get_attribute_ns(svg, "http://www.w3.org/XML/1998/namespace", "space") == "a"
    end

    test "the contents of a template have the prefixes of their place" do
      document =
        xml(
          "<a xmlns:p='u'><template xmlns='http://www.w3.org/1999/xhtml'><b p:c='1'/></template></a>"
        )

      content = HTMLTemplateElement.content(Document.query_selector(document, "template"))
      b = DocumentFragment.query_selector(content, "b")
      assert Element.get_attribute_ns(b, "u", "c") == "1"
      assert DOMNode.lookup_namespace_uri(b, "p") == nil

      assert Element.outer_html(b) ==
               ~s(<b xmlns="http://www.w3.org/1999/xhtml" xmlns:p="u" p:c="1"></b>)
    end

    test "a CDATA section" do
      document = xml("<a><b/><![CDATA[<x>]]>y<c/></a>")
      [b, cdata, _text, c] = document |> Document.document_element() |> DOMNode.child_nodes()
      assert %CDATASection{} = cdata
      assert CDATASection.data(cdata) == "<x>"

      assert {DOMNode.node_type(cdata), DOMNode.node_name(cdata), DOMNode.node_value(cdata)} ==
               {4, "#cdata-section", "<x>"}

      assert {CDATASection.previous_element_sibling(cdata),
              CDATASection.next_element_sibling(cdata)} == {b, c}

      assert inspect(cdata) == "#Web.CDATASection<<![CDATA[<x>]]>>"
      assert DOMNode.text_content(Document.document_element(document)) == "<x>y"
    end

    test "the title, the head, and the body" do
      svg = xml("<svg xmlns='http://www.w3.org/2000/svg'><g/><title> a <b>c</b> d</title></svg>")
      assert {Document.title(svg), Document.head(svg), Document.body(svg)} == {"a d", nil, nil}
      assert Document.title(xml("<svg xmlns='http://www.w3.org/2000/svg'/>")) == ""

      xhtml =
        "<html xmlns='http://www.w3.org/1999/xhtml' lang='en'><head><title>a</title></head><body xml:lang='de'/></html>"

      document = xml(xhtml, "application/xhtml+xml")
      assert Document.title(document) == "a"
      assert document |> Document.head() |> Element.tag_name() == "head"
      assert document |> Document.query_selector(":lang(de)") == Document.body(document)
      assert Document.query_selector(document, "BODY") == nil
      assert Document.compat_mode(document) == "CSS1Compat"
      assert Document.query_selector(xml("<a href='x'/>"), ":link") == nil
    end

    test "two elements with different prefixes are not equal" do
      [a, b, c] =
        Document.query_selector_all(xml("<r xmlns:p='u' xmlns:q='u'><p:a/><q:a/><p:a/></r>"), "a")

      assert DOMNode.is_equal_node(a, c)
      refute DOMNode.is_equal_node(a, b)
    end
  end
end
