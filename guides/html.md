# HTML and XML

The library has two ways to work with HTML. Both follow the HTML Standard, and
neither needs a dependency.

| | `Web.DOMParser` | `Web.HTMLRewriter` |
| --- | --- | --- |
| Use it to | read, change, or make a document | change a response |
| Memory | the whole document | the tags that are open |
| Selectors | all of Selectors Level 4 | those that a start tag can match |
| The input | a string | a `Web.Response`, also a stream |

## Read a page

`Web.DOMParser.parse_from_string/3` makes a `Web.Document`:

```elixir
defmodule Links do
  use Web

  def of(url) do
    html = url |> fetch() |> await() |> Response.text() |> await()
    document = DOMParser.parse_from_string(DOMParser.new(), html, "text/html")

    for link <- Document.query_selector_all(document, "main a[href]") do
      {Element.get_attribute(link, "href"), Web.Node.text_content(link)}
    end
  end
end
```

`Web.Node` has the functions for each node, for example
`Web.Node.child_nodes/1`. It has no alias from `use Web`, because the alias would
hide the `Node` of Elixir.

The functions have the names of the DOM:

| JavaScript | Elixir |
| --- | --- |
| `document.querySelector("p")` | `Document.query_selector(document, "p")` |
| `element.getAttribute("id")` | `Element.get_attribute(element, "id")` |
| `element.closest("form")` | `Element.closest(element, "form")` |
| `element.outerHTML` | `Element.outer_html(element)` |
| `node.textContent` | `Web.Node.text_content(node)` |
| `template.content` | `HTMLTemplateElement.content(template)` |

Each function that gives more than one node gives a list.

The parser makes the tree of a browser with no scripts. It also does the
patches of a page: the content of `<template for="name">` goes to the place of
`<?marker name="name">`.

### Limits

* `:dir()`, and the pseudo-classes that need the validation of a form or a media
  player, such as `:valid`, raise a `Web.DOMException` with the name
  `"SyntaxError"`.
* An element deeper than 512 elements has no children. Its content comes after it.
* A small document can make a large tree, as in a browser. For a document from a
  source that you do not trust, parse it in its own process with the flag
  `:max_heap_size`.

## Change a document

A document is live, as in a browser: each node that you have sees a change.

```elixir
defmodule Outline do
  use Web

  # Adds a list of links to the headings of a page.
  def add(html) do
    document = DOMParser.parse_from_string(DOMParser.new(), html, "text/html")
    list = Document.create_element(document, "ol")

    for {heading, number} <- Enum.with_index(Document.query_selector_all(document, "h2"), 1) do
      if Element.id(heading) == "", do: Element.id(heading, "section-#{number}")

      link =
        document
        |> Document.create_element("a")
        |> Element.set_attribute("href", "#" <> Element.id(heading))
        |> Web.Node.text_content(Web.Node.text_content(heading))

      Element.append(list, Element.append(Document.create_element(document, "li"), link))
    end

    Element.prepend(Document.body(document), list)
    Element.outer_html(Document.document_element(document))
  end
end
```

A setter has the name of its getter, with one more argument. A function that gives
nothing in JavaScript returns the node that changed:

| JavaScript | Elixir |
| --- | --- |
| `element.id = "a"` | `Element.id(element, "a")` |
| `element.setAttribute("rel", "next")` | `Element.set_attribute(element, "rel", "next")` |
| `element.classList.add("a")` | `DOMTokenList.add(Element.class_list(element), "a")` |
| `element.innerHTML = "<b>x</b>"` | `Element.inner_html(element, "<b>x</b>")` |
| `node.textContent = "x"` | `Web.Node.text_content(node, "x")` |
| `element.append(node, "x")` | `Element.append(element, [node, "x"])` |
| `node.parentNode.insertBefore(a, node)` | `Web.Node.insert_before(Web.Node.parent_node(node), a, node)` |
| `document.importNode(node, true)` | `Document.import_node(document, node, true)` |

* A document has no process until its first change. Then a process has it, and a
  function that reads or changes it sends a message. The process stops with the
  process that parsed the document.
* A different process, such as a promise callback, can have a node and change the
  document. Each function is one step. For a change with more than one function that
  must be one step, make the nodes in a `DocumentFragment` first, and then add the
  fragment.
* An `AsyncContext.Variable` can have a document: each callback in its context has
  the same one.
* `Element.inner_html/2` does not remove scripts. Do not give it HTML from a source
  that you do not trust when a browser gets the result.

See `Web.DOMParser` for the owner of a document, and for two documents.

## Read and write XML

The same parser reads XML, for example a feed, a sitemap, or an SVG image. The type
is `"application/xml"`, `"text/xml"`, `"application/xhtml+xml"`, or
`"image/svg+xml"`:

```elixir
defmodule Feed do
  use Web

  @dublin_core "http://purl.org/dc/elements/1.1/"

  def read(xml) do
    document = DOMParser.parse_from_string(DOMParser.new(), xml, "application/xml")

    top = Document.document_element(document)

    if Element.tag_name(top) == "parsererror",
      do: {:error, Web.Node.text_content(top)},
      else: {:ok, document |> Document.query_selector_all("item") |> Enum.map(&item/1)}
  end

  defp item(item) do
    title = Element.query_selector(item, "title")
    creators = Element.get_elements_by_tag_name_ns(item, @dublin_core, "creator")
    {Web.Node.text_content(title), Enum.map(creators, &Web.Node.text_content/1)}
  end
end
```

* Text that is not correct raises no exception. The result is a document with the
  element `<parsererror>`, as in a browser. Its text has the line, the column, and
  the cause.
* The names have their case. A CSS selector finds a name in each namespace. The
  functions with the suffix `_ns` find a name in one namespace.
* `Web.XMLSerializer.serialize_to_string/2` writes a document or a node as XML. It
  also writes an HTML document as XML.

The parser is safe for a document from a source that you do not trust: it reads no
file and no URL, it makes no atoms from the names, and it has a limit for the
entities that expand. An entity with no declaration is an error.

## Change a response

`Web.HTMLRewriter` changes the HTML while it goes through. It does not keep the
document in memory:

```elixir
defmodule MyProxy do
  use Web

  alias Web.HTMLRewriter.Element, as: Tag

  @impl Web
  def fetch(request, _event) do
    HTMLRewriter.new()
    |> HTMLRewriter.on("a[href^='http:']", element: &secure/1)
    |> HTMLRewriter.transform(await(fetch(request)))
  end

  defp secure(link) do
    "http:" <> rest = Tag.get_attribute(link, "href")
    Tag.set_attribute(link, "href", "https:" <> rest)
  end
end
```

A handler can return a promise, and the rewriter waits for it. See
`Web.HTMLRewriter` for the handlers and the selectors.
