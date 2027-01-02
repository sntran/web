defmodule Web.Internal.XML.ParserTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.DOM
  alias Web.Internal.XML.{Parser, Serializer}

  defp read(xml) do
    assert {:ok, _} = Parser.parse(xml)
    xml |> DOM.parse("text/xml") |> write()
  end

  defp write(tree), do: tree |> Serializer.to_iodata(0) |> IO.iodata_to_binary()

  defp message(xml) do
    assert {:error, message} = Parser.parse(xml)
    message
  end

  # {the document, the document that the serializer writes}
  for {xml, result} <- [
        # The parts of a document.
        {"<a/>", "<a/>"},
        {"\uFEFF<a></a >\n", "<a/>"},
        {"<?xml version='1.0' encoding=\"utf-8\" standalone = 'yes' ?>\n<a/>", "<a/>"},
        {"<!--x--><?p?><?q  r ?><a/><!----><?p?>", "<!--x--><?p ?><?q r ?><a/><!----><?p ?>"},
        {"<é:b2 xmlns:é='u'/>", "<é:b2 xmlns:é=\"u\"/>"},
        # Texts.
        {"<a>x\r\ny\rz]]<b/> ]></a>", "<a>x\ny\nz]]<b/> ]&gt;</a>"},
        {"<a>&lt;&gt;&amp;&apos;&quot;&#65;&#x42;&#13;</a>", "<a>&lt;&gt;&amp;'\"AB\r</a>"},
        {"<a>1<![CDATA[<&]]]>2<![CDATA[]]></a>", "<a>1<![CDATA[<&]]]>2<![CDATA[]]></a>"},
        {"<a>1<!--x-->2<?p q?>3</a>", "<a>1<!--x-->2<?p q?>3</a>"},
        # Attributes.
        {"<a b = '\"\t\n&#9;&#10;' c=\"'>\"/>", "<a b=\"&quot;  &#9;&#xA;\" c=\"'&gt;\"/>"},
        # Namespaces.
        {"<a xmlns='u' xmlns:p='v'><p:b p:c='1' c='2'/></a>",
         "<a xmlns=\"u\" xmlns:p=\"v\"><p:b p:c=\"1\" c=\"2\"/></a>"},
        {"<a xmlns:xml='http://www.w3.org/XML/1998/namespace' xml:lang='en'/>",
         "<a xml:lang=\"en\"/>"},
        # Entities.
        {"<!DOCTYPE a [<!ENTITY b 'x<c>&d;</c>'><!ENTITY d \"&#60;y&#38;#60;\">]><a e='1'>&b;</a>",
         :error},
        {"<!DOCTYPE a [<!ENTITY b 'x<c>&d;</c>'><!ENTITY d \"y&#38;#60;\">]><a>&b;&b;</a>",
         "<!DOCTYPE a><a>x<c>y&lt;</c>x<c>y&lt;</c></a>"},
        {"<!DOCTYPE a [<!ENTITY b '&#13;&#10;z'><!ENTITY b 'no'>]><a c='&b;&b;'/>",
         "<!DOCTYPE a><a c=\"  z  z\"/>"},
        {"<!DOCTYPE a [<!ENTITY b SYSTEM 'file:///etc/passwd'>]><a>1&b;2</a>",
         "<!DOCTYPE a><a>12</a>"},
        {"<!DOCTYPE a [<!ENTITY % p '<!ENTITY b \"1\">'> %p; <!ENTITY b '2'>]><a>&b;</a>",
         "<!DOCTYPE a><a>1</a>"},
        {"<!DOCTYPE a [<!ENTITY b '1'><!ENTITY % p SYSTEM 'x'> %p; <!ENTITY c '2'><!ATTLIST a d CDATA '3'>]><a>&b;</a>",
         "<!DOCTYPE a><a>1</a>"},
        {"<!DOCTYPE a PUBLIC '-//W3C//DTD XHTML 1.1//EN' 'x'><a b='&copy;'>&nbsp;</a>",
         "<!DOCTYPE a PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"x\"><a b=\"©\">\u00A0</a>"},
        # Declarations of attributes.
        {"<!DOCTYPE a [<!ATTLIST a b CDATA ' 1 ' c NMTOKENS ' 1  2 ' d CDATA #IMPLIED e (x|y) #REQUIRED f CDATA #FIXED \"&#38;\" b CDATA '2'><!ATTLIST z y ID #IMPLIED>]><a d=' 3 ' e=' x '/>",
         "<!DOCTYPE a><a d=\" 3 \" e=\"x\" b=\" 1 \" c=\"1 2\" f=\"&amp;\"/>"},
        {"<!DOCTYPE a [<!ATTLIST a b NOTATION (x | y) 'x' xmlns:p CDATA 'u'>]><a><p:c xmlns:p='u'/></a>",
         "<!DOCTYPE a><a b=\"x\" xmlns:p=\"u\"><p:c/></a>"},
        # Declarations that have no effect.
        {"<!DOCTYPE a:b SYSTEM \"x\" [ <!-- c --> <?d e?> <!ELEMENT a EMPTY><!ELEMENT a ANY>
          <!ELEMENT a (#PCDATA)><!ELEMENT a ( #PCDATA | b | c )*><!ELEMENT a (b, (c | d)+, e?)*><!ELEMENT a ((b))>
          <!NOTATION n SYSTEM 'x'><!NOTATION n PUBLIC 'x'><!NOTATION n PUBLIC 'x' 'y'>
          <!ENTITY e PUBLIC 'x' 'y' NDATA n> ] ><a/>", "<!DOCTYPE a:b SYSTEM \"x\"><a/>"}
      ] do
    test "the document #{inspect(xml)}" do
      if unquote(result) == :error,
        do: assert({:error, _} = Parser.parse(unquote(xml))),
        else: assert(read(unquote(xml)) == unquote(result))
    end
  end

  for {xml, message} <- [
        {"", "Line 1, column 1: the document has no element."},
        {"<!--a-->\n x", "Line 2, column 2: this is not possible outside of the element."},
        {"<a/><b/>", "outside of the element"},
        {"<a/><!DOCTYPE a>", "outside of the element"},
        {" <?xml version='1.0'?><a/>", "only possible at the start"},
        {"<?xml version='2.0'?><a/>", "the XML declaration is not correct"},
        {"<a>\u0001</a>", "Line 1, column 4: this character is not possible in XML."},
        {"<a>\uFFFF</a>", "this character is not possible"},
        {"<a>é\uFFFD<b></a>", "the end tag of <b> is missing"},
        {"<a>\n<b></b>", "Line 2, column 8: the end tag of <a> is missing."},
        {"<a", "a space or the end of the tag is missing"},
        {"<a b='1'c='2'/>", "a space or the end of the tag is missing"},
        {"<a / >", "\"/>\" is missing"},
        {"<a b/>", "\"=\" is missing"},
        {"<a b=c/>", "a quotation mark is missing"},
        {"<a b='c/>", "\"'\" is missing"},
        {"<a b='<'/>", "\"<\" is not possible in the value"},
        {"<a b='1' b='2'/>", "an attribute comes two times"},
        {"<a xmlns:p='u' xmlns:q='u' p:b='1' q:b='2'/>", "an attribute comes two times"},
        {"<a p:b='1'/>", "the prefix p has no namespace"},
        {"<p:a/>", "the prefix p has no namespace"},
        {"<a:b:c/>", "a colon at a wrong place"},
        {"<:a/>", "a colon at a wrong place"},
        {"<a:1/>", "a colon at a wrong place"},
        {"<a xmlns:p=''/>", "the prefix p cannot have the namespace"},
        {"<a xmlns:xml='u'/>", "the prefix xml cannot"},
        {"<a xmlns:p='http://www.w3.org/XML/1998/namespace'/>", "the prefix p cannot"},
        {"<a xmlns:xmlns='u'/>", "the prefix xmlns cannot"},
        {"<a xmlns='http://www.w3.org/2000/xmlns/'/>", "cannot be the default one"},
        {"<1/>", "a name is missing"},
        {"<a>]]></a>", "\"]]>\" is not possible in a text"},
        {"<a><!-- -- --></a>", "\">\" is missing"},
        {"<a><![CDATA[</a>", "\"]]>\" is missing"},
        {"<a><?p:q?></a>", "the name has a colon"},
        {"<a>&b;</a>", "the entity b has no declaration"},
        {"<a b='&b;'/>", "the entity b has no declaration"},
        {"<a>&b</a>", "\";\" is missing"},
        {"<a>&#0;</a>", "the character reference is not correct"},
        {"<a>&#x;</a>", "the character reference is not correct"},
        {"<a>&#+65;</a>", "a number is missing"},
        {"<!DOCTYPE a [<!ENTITY b '</a>'>]><a>&b;</a>", "has an end tag of a tag before it"},
        {"<!DOCTYPE a [<!ENTITY b '<c>'>]><a>&b;</c></a>", "the end tag of <c> is missing"},
        {"<!DOCTYPE a [<!ENTITY b '&c;'><!ENTITY c '&b;'>]><a>&b;</a>", "contains itself"},
        {"<!DOCTYPE a [<!ENTITY b '&b;'>]><a c='&b;'/>", "contains itself"},
        {"<!DOCTYPE a [<!ENTITY b '<'>]><a c='&b;'/>", "\"<\" is not possible in the value"},
        {"<!DOCTYPE a [<!ENTITY b SYSTEM 'x'>]><a c='&b;'/>", "the external entity b"},
        {"<!DOCTYPE a [<!ENTITY b SYSTEM 'x' NDATA n>]><a>&b;</a>", "the entity b is not a text"},
        {"<!DOCTYPE a [<!ENTITY b SYSTEM 'x' NDATA n>]><a c='&b;'/>",
         "the entity b is not a text"},
        {"<!DOCTYPE a [<!ENTITY b SYSTEM 'x'NDATA n>]><a/>", "a space is missing"},
        {"<!DOCTYPE a [<!ENTITY b '%c;'>]><a/>", "\"%\" is not possible"},
        {"<!DOCTYPE a [%b;]><a/>", "the entity b has no declaration"},
        {"<!DOCTYPE a [<!ENTITY % b '%b;'>]><a/>", "\"%\" is not possible"},
        {"<!DOCTYPE a [<!ENTITY % b '&#37;b;'>%b;]><a/>", "contains itself"},
        {"<!DOCTYPE a [<!ENTITY b 'x' c]><a/>", "\">\" is missing"},
        {"<!DOCTYPE a [x]><a/>", "this is not a declaration"},
        {"<!DOCTYPE a><!DOCTYPE a><a/>", "a name is missing"},
        {"<!DOCTYPEa><a/>", "a space is missing"},
        {"<!DOCTYPE a PUBLIC 'x'><a/>", "a space is missing"},
        {"<!DOCTYPE a PUBLIC '{' 'x'><a/>", "the public identifier has a character"},
        {"<!DOCTYPE a x><a/>", "SYSTEM or PUBLIC is missing"},
        {"<!DOCTYPE a [<!ATTLIST a b X 'c'>]><a/>", "the type of the attribute"},
        {"<!DOCTYPE a [<!ATTLIST a b (|c) 'c'>]><a/>", "a name is missing"},
        {"<!DOCTYPE a [<!ELEMENT a b>]><a/>", "the content of the element"},
        {"<!DOCTYPE a [<!ELEMENT a (b,c|d)>]><a/>", "the content of the element"},
        {"<!DOCTYPE a [<!ELEMENT a (#PCDATA|b)>]><a/>", "\")*\" is missing"}
      ] do
    test "the document #{inspect(xml)} is not correct" do
      assert message(unquote(xml)) =~ unquote(message)
    end
  end

  test "the entities and the defaults of the attributes have a limit" do
    entities =
      for n <- 1..9, do: "<!ENTITY a#{n} \"#{String.duplicate("&a#{n - 1};", 10)}\">"

    bomb = "<!DOCTYPE a [<!ENTITY a0 'aaaaaaaaaa'>#{entities}]>"
    assert message(bomb <> "<a>&a9;</a>") =~ "too large"
    assert message(bomb <> "<a b='&a9;'/>") =~ "too large"
    assert {:ok, _} = Parser.parse(bomb <> "<a>&a3;</a>")

    default = String.duplicate("a", 10_000)
    defaults = "<!DOCTYPE a [<!ATTLIST b c CDATA '#{default}'>]>"
    assert message("#{defaults}<a>#{String.duplicate("<b/>", 1_000)}</a>") =~ "too large"
  end

  test "5,000 elements can be open" do
    deep = &(String.duplicate("<a>", &1) <> String.duplicate("</a>", &1))
    assert {:ok, _} = Parser.parse(deep.(5_000))
    assert message(deep.(5_001)) =~ "more than 5000 elements are open"
  end

  # A random document, and the same one after it was written and read again.
  property "the serializer writes a document that has the same content" do
    namespace =
      member_of(["u", "v", "http://www.w3.org/1999/xhtml", "http://www.w3.org/2000/svg"])

    declaration =
      map({member_of(["", ":p", ":q"]), namespace}, fn {p, n} -> {"xmlns" <> p, n} end)

    name = map({member_of(["", "", "p:", "q:"]), member_of(~w(a b br))}, fn {p, n} -> p <> n end)
    text = map(string([?a, ?\s, ?&, ?<, ?>, ?", ?\n, ?é]), &escape/1)

    element =
      tree(text, fn child ->
        map(
          {name, list_of(declaration, max_length: 2), list_of({name, text}, max_length: 2),
           list_of(child, max_length: 3)},
          fn {name, declarations, attributes, children} ->
            attributes =
              (declarations ++ attributes)
              |> Enum.uniq_by(&elem(&1, 0))
              |> Enum.map(fn {name, value} -> " #{name}=\"#{value}\"" end)

            "<#{name}#{attributes}>#{children}</#{name}>"
          end
        )
      end)

    check all(content <- element) do
      xml = "<r xmlns:p=\"u\" xmlns:q=\"v\">#{content}</r>"

      case Parser.parse(xml) do
        {:ok, _} ->
          tree = DOM.parse(xml, "text/xml")
          assert tree |> write() |> DOM.parse("text/xml") |> names() == names(tree)

        {:error, message} ->
          assert message =~ "an attribute comes two times"
      end
    end
  end

  defp escape(text) do
    for <<c::utf8 <- text>>, into: "" do
      case c do
        ?& -> "&amp;"
        ?< -> "&lt;"
        ?" -> "&quot;"
        c -> <<c::utf8>>
      end
    end
  end

  # The nodes with the namespaces, but with no prefix and no declaration.
  defp names(tree),
    do:
      for(index <- 1..(tuple_size(tree.nodes) - 1), do: names(tree, index, DOM.item(tree, index)))

  defp names(tree, index, {:element, parent, _, name, namespace, attributes, _, _}) do
    attributes =
      for {_, value} = attribute <- attributes,
          {namespace, _, name} = DOM.attribute_name(tree, index, attribute),
          namespace != "http://www.w3.org/2000/xmlns/",
          do: {namespace, name, value}

    {parent, name, namespace, attributes}
  end

  defp names(_tree, _index, item), do: item
end
