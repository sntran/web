# HTML

The library has two ways to work with HTML. Both follow the HTML Standard, and
neither needs a dependency.

| | `Web.DOMParser` | `Web.HTMLRewriter` |
| --- | --- | --- |
| Use it to | read a page | change a response |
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

A document does not change. Thus each function that gives more than one node
gives a list.

The parser makes the tree of a browser with no scripts. It also does the
patches of a page: the content of `<template for="name">` goes to the place of
`<?marker name="name">`.

### Limits

* There is no parser for XML. The types of XML raise a `Web.DOMException` with the
  name `"NotSupportedError"`.
* `:dir()`, and the pseudo-classes that need the validation of a form or a media
  player, such as `:valid`, raise a `Web.DOMException` with the name
  `"SyntaxError"`.
* An element deeper than 512 elements has no children. Its content comes after it.
* A small document can make a large tree, as in a browser. For a document from a
  source that you do not trust, parse it in its own process with the flag
  `:max_heap_size`.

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
