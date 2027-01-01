defmodule Web.XMLSerializerTest do
  use ExUnit.Case, async: true
  use Web

  doctest Web.XMLSerializer

  defp parse(text, type \\ "text/xml"),
    do: DOMParser.parse_from_string(DOMParser.new(), text, type)

  defp write(node), do: XMLSerializer.serialize_to_string(XMLSerializer.new(), node)

  # The tests of web-platform-tests that need no change of the document.
  test "a declaration that has no effect is not in the result" do
    assert write(parse("<root><child xmlns=''/></root>")) == "<root><child/></root>"
    assert write(parse("<root xmlns=''><child xmlns=''/></root>")) == "<root><child/></root>"

    assert write(parse("<root xmlns='u1'><child xmlns='u1'/></root>")) ==
             ~s(<root xmlns="u1"><child/></root>)

    assert write(parse("<root xmlns:p='u1'><p:child xmlns:p='u1'/></root>")) ==
             ~s(<root xmlns:p="u1"><p:child/></root>)
  end

  test "an element can go back to no namespace" do
    xml = ~s(<root xmlns="urn:bar"><outer xmlns=""><inner>value1</inner></outer></root>)
    assert write(parse(xml)) == xml

    xml = ~s(<p:a xmlns:p="u" xmlns=""><b/><p:c xmlns="v"><d/></p:c></p:a>)
    assert write(parse(xml)) == xml
  end

  test "the default namespace comes before a prefix" do
    assert write(parse("<root xmlns='u1'><p:child xmlns:p='u1'/></root>")) ==
             ~s(<root xmlns="u1"><child xmlns:p="u1"/></root>)

    xml = ~s(<root xmlns:x="uri1"><table xmlns="uri1"/></root>)
    assert write(parse(xml)) == xml
  end

  test "an element below a prefix with a new namespace keeps its namespace" do
    xml = ~s(<a xmlns="u" xmlns:p="u"><p:b><c xmlns:p="v"/></p:b></a>)
    assert write(parse(xml)) == ~s(<a xmlns="u" xmlns:p="u"><b><c xmlns:p="v"/></b></a>)

    document =
      parse(~s(<p:a xmlns:p="u" xmlns="u"><b xmlns:p="v" xmlns="w"><c xmlns="u"/></b></p:a>))

    c = Document.query_selector(document, "c")
    assert write(c) == ~s(<c xmlns="u"/>)
    assert write(document) =~ ~s(<b xmlns:p="v" xmlns="w"><c xmlns="u"/></b>)
  end

  test "a node alone has the declarations that it needs" do
    document = parse("<a xmlns='u' xmlns:p='v'><p:b p:c='1'><d/></p:b></a>")
    b = Document.query_selector(document, "b")
    assert write(b) == ~s(<p:b xmlns:p="v" p:c="1"><d xmlns="u"/></p:b>)
    assert Element.outer_html(b) == write(b)
    assert Element.inner_html(b) == ~s(<d xmlns="u"/>)
    assert Element.inner_html(Document.document_element(document)) == write(b)

    attribute = Document.document_element(parse("<a xmlns:p='v'><b p:c='1'/></a>"))
    assert write(Element.first_element_child(attribute)) == ~s(<b xmlns:p="v" p:c="1"/>)
  end

  test "an HTML document as XML" do
    document =
      parse(
        "<!DOCTYPE html><svg viewbox=1 xlink:href=a><g/></svg><br><p id=a></p><template><i>a</template>",
        "text/html"
      )

    assert document |> Document.body() |> Element.query_selector_all("*") |> Enum.map(&write/1) ==
             [
               ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="1" xmlns:xlink="http://www.w3.org/1999/xlink" xlink:href="a"><g/></svg>),
               ~s(<g xmlns="http://www.w3.org/2000/svg"/>),
               ~s(<br xmlns="http://www.w3.org/1999/xhtml" />),
               ~s(<p xmlns="http://www.w3.org/1999/xhtml" id="a"></p>),
               ~s(<template xmlns="http://www.w3.org/1999/xhtml"><i>a</i></template>)
             ]

    assert document
           |> write()
           |> parse("application/xhtml+xml")
           |> Document.query_selector("template")
           |> Element.inner_html() ==
             ~s(<i xmlns="http://www.w3.org/1999/xhtml">a</i>)

    # The prefix has a wrong namespace, so the serializer makes a new one.
    wrong = parse("<svg xmlns:xlink=u xlink:href=a xlink:title=b xml:lang=en>", "text/html")

    assert write(Document.query_selector(wrong, "svg")) ==
             ~s(<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="u" xmlns:ns1="http://www.w3.org/1999/xlink" ns1:href="a" ns1:title="b" xml:lang="en"/>)
  end

  test "the doctypes" do
    for doctype <- ["a", ~s(a SYSTEM "s"), ~s(a PUBLIC "p" "s")] do
      assert write(parse("<!DOCTYPE #{doctype}><a/>")) == "<!DOCTYPE #{doctype}><a/>"
    end

    assert write(parse(~s(<!DOCTYPE a PUBLIC "p" ""><a/>))) == ~s(<!DOCTYPE a PUBLIC "p"><a/>)
  end

  test "the characters of an attribute and of a text" do
    assert write(parse("<a b='&lt;>&amp;&quot;&apos;&#9;&#10;&#13;'>&lt;>&amp;\"</a>")) ==
             ~s(<a b="&lt;&gt;&amp;&quot;'&#9;&#xA;&#xD;">&lt;&gt;&amp;"</a>)
  end

  test "an element of the namespace of XML" do
    assert write(parse("<r><xml:a><xml:b/></xml:a></r>")) == "<r><xml:a><xml:b/></xml:a></r>"
  end
end
