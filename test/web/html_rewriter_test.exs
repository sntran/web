defmodule Web.HTMLRewriterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  doctest Web.HTMLRewriter

  alias Web.HTMLRewriter
  alias Web.HTMLRewriter.{Comment, Doctype, DocumentEnd, Element, EndTag, Text}
  alias Web.{Promise, ReadableStream, Response}

  # For a handler that changes nothing.
  defp tell(pid, message) do
    send(pid, message)
    :ok
  end

  defp text(response), do: response |> Response.text() |> Web.await()

  defp rewrite(html, selector, handlers),
    do:
      HTMLRewriter.new()
      |> HTMLRewriter.on(selector, handlers)
      |> HTMLRewriter.transform(Response.new(html))
      |> text()

  # A response whose chunks come when the test sends them.
  defp slow_response do
    test = self()

    stream =
      ReadableStream.new(%{
        pull: fn controller ->
          send(test, {:pull, self()})

          receive do
            {:chunk, chunk} -> Web.ReadableStreamDefaultController.enqueue(controller, chunk)
            :close -> Web.ReadableStreamDefaultController.close(controller)
          end
        end
      })

    Response.new(stream)
  end

  test "changes an element" do
    html = ~s(<p>Hi <a href="/x?a=1&amp;b=2" class=k>the <b>link</b></a><a name=x>no</a></p>)

    handler = fn el ->
      assert Element.tag_name(el) == "a"
      assert Element.attributes(el) == [{"href", "/x?a=1&b=2"}, {"class", "k"}]
      assert Element.get_attribute(el, "HREF") == "/x?a=1&b=2"
      refute Element.has_attribute(el, "name")

      el
      |> Element.set_attribute("rel", ~s(a"b))
      |> Element.append(" <ok>")
      |> Element.before("<i></i>", html: true)
    end

    # An attribute with no change keeps its bytes.
    assert rewrite(html, "a[href]", element: handler) ==
             ~s(<p>Hi <i></i><a href="/x?a=1&amp;b=2" class=k rel="a&quot;b">the <b>link</b> &lt;ok&gt;</a><a name=x>no</a></p>)
  end

  test "the value of an attribute is as in the DOM" do
    html = ~s(<a href="?a&amp;b&copy=1&lt" title='&nbsp;&#x41;"' alt="a\r\nb\0" k>x</a>)

    handler = fn el ->
      assert Element.attributes(el) == [
               {"href", "?a&b&copy=1<"},
               {"title", "\u00A0A\""},
               {"alt", "a\nb\uFFFD"},
               {"k", ""}
             ]

      # A value that a handler sets is the value that the next handler gets.
      el = Element.set_attribute(el, "href", "?a&amp;b\u00A0é<>\"'")
      assert Element.get_attribute(el, "href") == "?a&amp;b\u00A0é<>\"'"
      Element.set_attribute(el, "k", "€ ¢")
    end

    assert rewrite(html, "a", element: handler) ==
             ~s(<a href="?a&amp;amp;b&nbsp;é&lt;&gt;&quot;'" title='&nbsp;&#x41;"' ) <>
               ~s(alt="a\r\nb\0" k="€ ¢">x</a>)
  end

  property "a value that a handler sets comes back from the document" do
    part = one_of([string(:printable), member_of(~w(& &amp; &lt &#38; " ' < > \u00A0 Â))])

    # The tokenizer changes U+000D to U+000A, as the HTML Standard specifies.
    check all(parts <- list_of(part), value = parts |> Enum.join() |> String.replace("\r", "")) do
      html = rewrite("<p>", "p", element: &Element.set_attribute(&1, "a", value))
      test = self()
      get = &send(test, {:value, Element.get_attribute(&1, "a")})
      assert rewrite(html, "p", element: fn el -> get.(el) && :ok end) == html
      assert_received {:value, ^value}
    end
  end

  test "the handlers of one element run in their sequence, and see the change before" do
    test = self()

    rewriter =
      HTMLRewriter.new()
      |> HTMLRewriter.on("p", element: &Element.set_attribute(&1, "a", "1"))
      |> HTMLRewriter.on("*",
        element: fn el ->
          send(test, Element.attributes(el))
          :ok
        end
      )

    assert rewriter |> HTMLRewriter.transform(Response.new("<p>x</p>")) |> text() ==
             ~s(<p a="1">x</p>)

    assert_received [{"a", "1"}]
  end

  test "an element, its content and its tags go away" do
    assert rewrite("a<p>b<b>c</b></p>d", "p", element: &Element.remove/1) == "ad"

    assert rewrite("a<p>b<b>c</b></p>d", "p", element: &Element.remove_and_keep_content/1) ==
             "ab<b>c</b>d"

    assert rewrite("a<p>b</p>d", "p", element: &Element.set_inner_content(&1, "x")) ==
             "a<p>x</p>d"

    assert rewrite("a<p>b</p>d", "p", element: &Element.replace(&1, "<x>")) == "a&lt;x&gt;d"
    assert rewrite("a<p>b</p>d", "p", element: &Element.tag_name(&1, "q")) == "a<q>b</q>d"

    assert rewrite("a<br>d", "br", element: &(&1 |> Element.after("x") |> Element.append("no"))) ==
             "a<br>xd"
  end

  test "the texts, the comments, the doctype and the end" do
    test = self()

    rewriter =
      HTMLRewriter.new()
      |> HTMLRewriter.on("p",
        text: fn t ->
          if Text.last_in_text_node?(t),
            do: Text.after(t, "!"),
            else: Text.replace(t, String.upcase(Text.text(t)))
        end,
        comments: &Comment.text(&1, "new")
      )
      |> HTMLRewriter.on_document(
        doctype: fn d ->
          send(test, {Doctype.name(d), Doctype.public_id(d), Doctype.system_id(d)})
          :ok
        end,
        end: &DocumentEnd.append(&1, "<end>", html: true)
      )

    html = ~s(<!doctype html PUBLIC "-//X"><p>hä<!-- c --></p>no)

    assert rewriter |> HTMLRewriter.transform(Response.new(html)) |> text() ==
             ~s(<!doctype html PUBLIC "-//X"><p>HÄ!<!--new--></p>no<end>)

    assert_received {"html", "-//X", nil}
  end

  test "the end tag has its own handler" do
    handler = fn el ->
      Element.on_end_tag(el, fn tag ->
        assert EndTag.name(tag) == "p"
        Promise.resolve(EndTag.before(tag, "?"))
      end)
    end

    assert rewrite("<p>a</P >b", "p", element: handler) == "<p>a?</P >b"
  end

  test "a handler can wait: the bytes before it go to the reader first" do
    test = self()

    handler = fn el ->
      Promise.new(fn resolve, _reject ->
        send(test, {:handler, self()})
        receive do: (:go -> resolve.(Element.set_inner_content(el, "new")))
      end)
    end

    response =
      HTMLRewriter.new()
      |> HTMLRewriter.on("b", element: handler)
      |> HTMLRewriter.transform(Response.new("one <b>two</b> three"))

    reader = ReadableStream.get_reader(response.body)
    first = Web.ReadableStreamDefaultReader.read(reader) |> Web.await()
    assert to_string(first.value) == "one "
    assert_receive {:handler, pid}, 5_000
    send(pid, :go)

    rest =
      Stream.repeatedly(fn -> Web.ReadableStreamDefaultReader.read(reader) |> Web.await() end)
      |> Enum.take_while(&(not &1.done))

    assert Enum.map_join(rest, &to_string(&1.value)) == "<b>new</b> three"
  end

  test "the output does not wait for the end of the document" do
    response = slow_response()

    out =
      HTMLRewriter.new()
      |> HTMLRewriter.on("p", element: &Element.before(&1, "-"))
      |> HTMLRewriter.transform(response)

    reader = ReadableStream.get_reader(out.body)
    read = Web.ReadableStreamDefaultReader.read(reader)
    assert_receive {:pull, pid}, 5_000
    send(pid, {:chunk, "a<p>b"})
    assert to_string(Web.await(read).value) == "a-<p>b"
    send(pid, :close)
  end

  test "content from a stream and from a response" do
    stream = ReadableStream.from(["a<", "b"])

    assert rewrite("<p>x</p>", "p", element: &Element.set_inner_content(&1, stream)) ==
             "<p>a&lt;b</p>"

    assert rewrite("<p>x</p>", "p",
             element: &Element.replace(&1, Response.new("<i>"), html: true)
           ) == "<i>"
  end

  test "the headers and a response with no body" do
    rewriter = HTMLRewriter.new() |> HTMLRewriter.on("p", element: &Element.remove/1)

    response =
      Response.new("<p>x</p>y", status: 404, headers: %{"content-length" => "9", "x-a" => "1"})

    out = HTMLRewriter.transform(rewriter, response)
    assert {out.status, Web.Headers.get(out.headers, "x-a")} == {404, "1"}
    refute Web.Headers.has(out.headers, "content-length")
    assert text(out) == "y"
    assert HTMLRewriter.transform(rewriter, Response.new(nil, status: 204)).body == nil
  end

  test "errors" do
    assert_raise Web.TypeError, fn -> rewrite("", "p:hover(", element: & &1) end
    assert_raise Web.TypeError, fn -> HTMLRewriter.on(HTMLRewriter.new(), "p", elements: & &1) end

    assert %RuntimeError{message: "no"} =
             catch_exit(rewrite("<p>", "p", element: fn _ -> raise "no" end))

    assert %RuntimeError{message: "no"} =
             catch_exit(
               rewrite("<p>", "p",
                 element: fn _ -> Promise.reject(RuntimeError.exception("no")) end
               )
             )

    assert %Web.TypeError{message: "A handler must return" <> _} =
             catch_exit(rewrite("<p>", "p", element: fn _ -> 1 end))
  end

  test "one end tag closes many elements, and a name can be long" do
    deep = "<p>" <> String.duplicate("<b>", 70_000) <> "x</p>"
    assert rewrite(deep, "b", element: &Element.append(&1, "")) == deep
    name = String.duplicate("a", 70_000)

    assert rewrite("<#{name}>", "*", element: &Element.set_attribute(&1, "b", "")) ==
             "<#{name} b=\"\">"
  end

  # The names of the elements that a handler for "*" gets.
  defp names(html) do
    test = self()
    ref = make_ref()
    rewrite(html, "*", element: fn el -> tell(test, {ref, Element.tag_name(el)}) end)
    names(ref, [])
  end

  defp names(ref, names) do
    receive do: ({^ref, name} -> names(ref, [name | names])),
            after: (0 -> names |> Enum.reverse() |> Enum.join(" "))
  end

  test "the text elements of HTML have no elements" do
    for name <- ~w(script style title textarea xmp iframe noembed noframes noscript) do
      assert names("<#{name}><i></i></#{name}><u>") == "#{name} u"
    end

    assert names("<plaintext><i></i></plaintext><u>") == "plaintext"
    # The Standard has no special rules for <select> now.
    assert names("<select><xmp><i></i></xmp></select>") == "select xmp"
  end

  test "SVG and MathML" do
    assert names("<svg><style><i></i></style></svg><style><u></u></style>") == "svg style i style"
    # <i> closes the SVG, and then <style> is text.
    assert names("<svg><svg><g><i></i></g></svg><style><u></u></style>") == "svg svg g i style"
    # A handler for a closed <svg> does not bring its rules back.
    closed = "<svg><svg id=1><i></i></svg><style><u></u></style>"

    assert rewrite(closed, "svg", element: &Element.append(&1, "!")) ==
             "<svg><svg id=1><i></i>!</svg><style><u></u></style>"

    assert rewrite(closed, "#\\31 , u", element: &Element.append(&1, "!")) ==
             "<svg><svg id=1><i></i>!</svg><style><u></u></style>"

    assert names("<svg><g></p></g><style><u></u></style>") == "svg g style"
    assert names("<svg/><style><u></u></style>") == "svg style"

    assert names("<svg><desc><style><u></u></style></desc><style><a></a></style></svg>") ==
             "svg desc style style a"

    assert names("<svg><title><a></a></title><desc/><style><a></a></style></svg>") ==
             "svg title a desc style a"

    assert names("<svg><font><style><a></a></style></svg>") == "svg font style a"
    assert names("<svg><font size=1><style><a></a></style></svg>") == "svg font style"

    assert names("<math><mi><style><a></a></style></mi><style><a></a></style></math>") ==
             "math mi style style a"

    assert names("<math><annotation-xml encoding='text/HTML'><style><a></a></style></math>") ==
             "math annotation-xml style"

    assert names("<math><annotation-xml><style><a></a></style></math>") ==
             "math annotation-xml style a"

    test = self()
    text = fn t -> tell(test, Text.text(t)) end

    assert rewrite("<svg><![CDATA[<i>]]></svg><![CDATA[x]]>", "svg", text: text) ==
             "<svg><![CDATA[<i>]]></svg><![CDATA[x]]>"

    assert_received "<i>"

    # <title> has HTML content in SVG, and not in MathML.
    assert names("<math><svg><title><style><a></a></style></title></svg></math>") ==
             "math svg title style a"

    assert names("<math><annotation-xml><svg><title><style><a></a></style></title></svg>") ==
             "math annotation-xml svg title style"

    uri = fn el -> tell(test, Element.namespace_uri(el)) end
    rewrite("<svg></svg><math></math><p>", "*", element: uri)
    assert_received "http://www.w3.org/2000/svg"
    assert_received "http://www.w3.org/1998/Math/MathML"
    assert_received "http://www.w3.org/1999/xhtml"
  end

  test "a page with frames" do
    assert names("<frameset><frame><noframes><i></i></noframes></frameset>") ==
             "frameset frame noframes"

    assert %Web.TypeError{message: "Parser error: <style>" <> _} =
             catch_exit(names("<frameset><style><i></style>"))
  end

  test "an end tag closes the elements in it, also in a deep document" do
    handler = &Element.append(&1, "!")

    assert rewrite("<div><p><b>x</div>y</b></p>", "div", element: handler) ==
             "<div><p><b>x!</div>y</b></p>"

    assert rewrite("a</p>", "p", element: handler) == "a</p>"

    for depth <- [31, 32, 33, 100] do
      open = Enum.map_join(1..depth, &"<i#{rem(&1, 3)}>")
      html = "<p>" <> open <> "</b></i1></p><p></p>"
      assert rewrite(html, "p", element: handler) == "<p>" <> open <> "</b></i1>!</p><p>!</p>"
      assert rewrite(html, "i2", element: & &1) == html
    end

    # The names of a deep document come and go.
    names = Enum.map(1..60, &"x#{&1}")

    html =
      "<p>" <>
        Enum.map_join(names, &"<#{&1}>") <>
        Enum.map_join(Enum.reverse(names), &"</#{&1}>") <> "</p>"

    assert rewrite(html <> "</x1>", "p", element: handler) ==
             String.replace(html, "</p>", "!</p></x1>")
  end

  # Many end tags with no start tag must not read the whole stack: the work
  # for a document of two times the size is not much more than two times.
  test "the cost of end tags with no start tag is linear" do
    work = fn count ->
      html = String.duplicate("<b>", count) <> String.duplicate("</i>", count)
      engine = Web.Internal.HTMLRewriter.new([{"p", %{element: & &1}}])
      {:reductions, before} = Process.info(self(), :reductions)

      engine
      |> Web.Internal.HTMLRewriter.write(html, & &1)
      |> Web.Internal.HTMLRewriter.finish(& &1)

      {:reductions, later} = Process.info(self(), :reductions)
      later - before
    end

    work.(1_000)
    assert work.(40_000) < 3 * work.(20_000)
  end

  test "a text handler gets correct UTF-8 when a chunk ends in a character" do
    test = self()
    html = "<p>a€<b>😀</b>\xFFz\xE2\x82</p>\xE2"
    handler = fn t -> tell(test, {:text, Text.text(t)}) end

    for size <- 1..8 do
      chunks = for <<chunk::binary-size(^size) <- html>>, do: chunk
      rest = binary_part(html, byte_size(html), -rem(byte_size(html), size))

      response =
        (chunks ++ [rest]) |> Enum.reject(&(&1 == "")) |> ReadableStream.from() |> Response.new()

      rewriter = HTMLRewriter.on_document(HTMLRewriter.new(), text: handler)
      bytes = rewriter |> HTMLRewriter.transform(response) |> Response.bytes() |> Web.await()
      assert to_string(bytes) == html
      assert texts("") == "a€😀\u{FFFD}z\u{FFFD}\u{FFFD}"
    end

    # A change replaces the bytes.
    upper = fn t -> Text.replace(t, String.upcase(Text.text(t))) end
    assert rewrite("<p>a\xFFb\xE2</p>", "p", text: upper) == "<p>A\u{FFFD}B\u{FFFD}</p>"
  end

  defp texts(text) do
    receive do: ({:text, part} -> texts(text <> part)), after: (0 -> text)
  end

  test "comments and processing instructions" do
    handler = &Comment.text(&1, "c")

    assert rewrite("<p><!x><?a b?><?xml?></ ><!--\xFF\xE2--></p><!--n-->", "p", comments: handler) ==
             "<p><!--c--><?a b?><!--c--><!--c--><!--c--></p><!--n-->"

    assert rewrite("<p><!--\xFF-->", "p", comments: fn _ -> :ok end) =~ "<!--"

    assert rewrite("<p><!--a\xE2-->", "p", comments: &Comment.after(&1, Comment.text(&1))) =~
             "a\u{FFFD}"
  end

  test "each handler of an end tag runs, and removed content has its handlers" do
    handler = fn el ->
      el
      |> Element.on_end_tag(&EndTag.before(&1, "1"))
      |> Element.on_end_tag(&(&1 |> EndTag.before("2") |> EndTag.name("q")))
    end

    assert rewrite("<p>x</p>", "p", element: handler) == "<p>x12</q>"

    test = self()

    rewriter =
      HTMLRewriter.new()
      |> HTMLRewriter.on("p", element: &Element.remove/1)
      |> HTMLRewriter.on("b",
        element: fn el -> send(test, Element.removed?(el)) && Element.before(el, "no") end
      )

    assert rewriter |> HTMLRewriter.transform(Response.new("a<p>x<b>y</b></p>z")) |> text() ==
             "az"

    assert_received true
  end

  test "the handlers of the document wait for a promise too" do
    rewriter =
      HTMLRewriter.on_document(HTMLRewriter.new(),
        doctype: fn _ -> Promise.resolve(:ok) end,
        text: fn t -> Promise.resolve(Text.before(t, ".")) end,
        end: fn e -> Promise.resolve(DocumentEnd.append(e, "!")) end
      )

    assert rewriter |> HTMLRewriter.transform(Response.new("<!doctype html>a<p>b")) |> text() ==
             "<!doctype html>.a.<p>.b.!"
  end

  test "the functions of an element" do
    change = fn html, fun -> rewrite(html, "*", element: fun) end

    assert change.("<A B=1 c d='2'/>", &Element.remove_attribute(&1, "C")) == "<A B=1 d='2' />"
    assert change.("<a b/>", &Element.remove_attribute(&1, "b")) == "<a/>"
    assert change.("<a b>", &Element.remove_attribute(&1, "c")) == "<a b>"

    twice = &(&1 |> Element.set_attribute("DATA", "1") |> Element.set_attribute("data", "2"))
    assert change.("<a Data=0>", twice) == ~s(<a Data="2">)

    assert change.("<br b>", &(&1 |> Element.prepend("x") |> Element.set_inner_content("y"))) ==
             "<br b>"

    assert change.("<br>x", &Element.remove/1) == "x"
    assert change.("<br>x", &Element.remove_and_keep_content/1) == "x"

    assert change.("<p>x</p>", &(&1 |> Element.prepend("&") |> Element.after("<", %{html: true}))) ==
             "<p>&amp;x</p><"

    assert change.("<p>x</p>", fn el ->
             el = Element.tag_name(el, "Q")
             assert Element.tag_name(el) == "q"
             assert Element.get_attribute(el, "a") == nil
             assert inspect(el) == "#Web.HTMLRewriter.Element<<Q>>"

             Element.on_end_tag(el, fn tag ->
               assert EndTag.name(tag) == "q"
               tag |> EndTag.after("!") |> EndTag.remove()
             end)
           end) == "<Q>x!"

    for fun <- [
          &Element.tag_name(&1, "1"),
          &Element.set_attribute(&1, "a b", ""),
          &Element.on_end_tag(&1, fn t -> t end)
        ] do
      assert %Web.TypeError{} = catch_exit(change.("<br>", fun))
    end

    empty = Response.new(nil, status: 204)
    assert change.("<p>x</p>", &Element.set_inner_content(&1, empty)) == "<p></p>"
  end

  test "the functions of a text and of a comment" do
    assert rewrite("<p>x</p>", "p", text: &Text.remove/1) == "<p></p>"

    handler = fn c ->
      refute Comment.removed?(c)
      c = Comment.replace(c, "r")
      assert Comment.removed?(c)
      c |> Comment.before("b") |> Comment.after("a")
    end

    assert rewrite("<p><!--x-->", "p", comments: handler) == "<p>bra"
    assert rewrite("<p><!--x-->", "p", comments: &Comment.remove/1) == "<p>"

    assert %Web.TypeError{} =
             catch_exit(rewrite("<p><!--x-->", "p", comments: &Comment.text(&1, "-->")))

    handler = fn t ->
      refute Text.removed?(t)
      t
    end

    assert rewrite("<p>x", "p", text: handler) == "<p>x"
  end

  @html ~S|<!DOCTYPE html><p class='a'>Hi <a href="/x?a=1&amp;b=2">the <b>link€</b></a><br><!-- c --></p><script>if (a < b) {}</script>|
  @out ~S|<!DOCTYPE html><p class='a'>Hi <a href="/x?a=1&amp;b=2" rel="n">the <b>link€</b>+</a><br><!--x--></p>|

  property "the borders of the chunks do not change the output" do
    check all(cuts <- list_of(integer(0..byte_size(@html)), max_length: 6)) do
      cuts = Enum.sort(cuts) ++ [byte_size(@html)]
      {chunks, _} = Enum.map_reduce(cuts, 0, &{binary_part(@html, &2, &1 - &2), &1})

      response = chunks |> Enum.reject(&(&1 == "")) |> ReadableStream.from() |> Response.new()

      out =
        HTMLRewriter.new()
        |> HTMLRewriter.on("a[href]",
          element: &(&1 |> Element.set_attribute("rel", "n") |> Element.append("+"))
        )
        |> HTMLRewriter.on("p", comments: &Comment.text(&1, "x"))
        |> HTMLRewriter.on("script", element: &Element.remove/1)
        |> HTMLRewriter.transform(response)

      assert text(out) == @out
    end
  end
end
