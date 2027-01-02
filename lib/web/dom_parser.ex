defmodule Web.DOMParser do
  @moduledoc """
  Makes a document from HTML or XML, as `DOMParser` of the HTML Standard.

      use Web

      document = DOMParser.parse_from_string(DOMParser.new(), html, "text/html")

      for link <- Document.query_selector_all(document, "nav a[href]") do
        {Element.get_attribute(link, "href"), Web.Node.text_content(link)}
      end

  The parsers are in Elixir. The one for HTML makes the same tree as a browser,
  also from HTML that is not correct: it adds a missing `<tbody>`, and it closes a
  `<p>` that has no end tag. Scripts do not run, and a `<noscript>` has its elements.

  ## The tree

  The functions are in these modules:

    * `Web.Node` has the functions for each node, for example
      `Web.Node.text_content/1` and `Web.Node.parent_node/1`. `use Web` gives it
      no alias: the alias would hide the `Node` of Elixir.
    * `Web.Document`, `Web.Element`, and `Web.DocumentFragment` have the
      functions to find elements.
    * `Web.Text`, `Web.CDATASection`, `Web.Comment`, `Web.ProcessingInstruction`,
      and `Web.DocumentType` are the other nodes.

  A list of nodes, such as the result of `Web.Node.child_nodes/1`, is a list of
  Elixir: it does not change with the document.

  ## Changes

  A document is live, as in a browser. A node is a reference to its place in the
  document, and not a copy. Thus each process that has a node sees a change:

      document = DOMParser.parse_from_string(DOMParser.new(), "<ul><li>a</ul>", "text/html")
      list = Document.query_selector(document, "ul")

      item = Document.create_element(document, "li")
      Web.Node.text_content(item, "b")
      Element.append(list, item)

      Element.inner_html(list)
      # "<li>a</li><li>b</li>"

  A function that gives nothing in the Standard returns its node here, so a pipe is
  possible. `Web.Node.clone_node/2` makes a copy, which has its own changes.

  The parser gives a value with no process. Each node has its whole document, so a
  message with one node copies the document to the other process. The first change
  moves the document to a process, and from then on, a node is small, and each
  function sends a message to that process:

    * The process belongs to the process that parsed the document, and it stops with
      it. An operation on the document then raises a `Web.DOMException` with the name
      `"InvalidStateError"`. When the owner stopped before the first change, the
      process belongs to the process that does the first change.
    * One function is one step: a different process sees all of a change, or nothing.
    * A node can go from one document to another when the two documents have the same
      owner, or when one of them did not change. Else the function raises a
      `Web.DOMException` with the name `"WrongDocumentError"`. Use
      `Web.Document.import_node/3` to make a copy for the other document.

  There are no events and no `MutationObserver`, and a script or a style in the
  document has no effect. To change the HTML of a response while it goes through,
  use `Web.HTMLRewriter`.

  ## The selectors

  The selectors are those of Selectors Level 4, for example `a + b`,
  `li:nth-last-child(2)`, and `tr:has(> td.total)`. A state that only a browser
  has, such as `:hover`, finds no element. A selector that is not correct raises
  a `Web.DOMException` with the name `"SyntaxError"`. So do `:dir()` and the
  pseudo-classes that need the validation of a form or a media player, such as
  `:valid` and `:paused`: the library does not support them.

  ## XML

  The parser of XML is for XML 1.0 with namespaces. It does not validate. As in a
  browser, text that is not correct raises no exception. The result is a document
  with the element `<parsererror>`, which has the place and the cause:

      feed = DOMParser.parse_from_string(DOMParser.new(), xml, "application/xml")
      error = Document.query_selector(feed, "parsererror")
      if error, do: raise(Web.Node.text_content(error))

  The names have their case. The functions with the suffix `_ns`, such as
  `Web.Element.get_elements_by_tag_name_ns/3`, find a name in a namespace, and
  `Web.XMLSerializer` writes a document as XML.

  The parser uses the entities and the defaults of the attributes that the
  document itself declares. It never reads a file or a URL: an external entity
  gives no text. The entities of a document can expand to 1 MiB, or to ten times
  the size of the document if that is more. A document over this limit is not
  correct.

  ## A document from a source that you do not trust

  As in a browser, a small document can make a large tree. To set a limit, parse
  the document in its own process with the flag `:max_heap_size`.
  """
  alias Web.Internal.{Bytes, DOM}
  alias Web.Internal.DOM.Handle

  defstruct []

  @type t :: %__MODULE__{}

  @xml ["text/xml", "application/xml", "application/xhtml+xml", "image/svg+xml"]

  @doc "Makes a parser."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Parses a string.

  The type is `"text/html"`, or one of the types of XML: `"text/xml"`,
  `"application/xml"`, `"application/xhtml+xml"`, and `"image/svg+xml"`. Each
  other type raises a `Web.TypeError`.

  ## Examples

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<p>Hi <b>you", "text/html")
      iex> Web.Element.outer_html(Web.Document.body(document))
      "<body><p>Hi <b>you</b></p></body>"

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<a><b/>", "text/xml")
      iex> document |> Web.Document.document_element() |> Web.Element.tag_name()
      "parsererror"
  """
  @spec parse_from_string(t(), String.t(), String.t()) :: Web.Document.t()
  def parse_from_string(%__MODULE__{}, string, "text/html"),
    do: string |> text() |> DOM.parse() |> Handle.node(0)

  def parse_from_string(%__MODULE__{}, string, type) when type in @xml,
    do: string |> text() |> DOM.parse(type) |> Handle.node(0)

  def parse_from_string(%__MODULE__{}, _string, type),
    do: raise(Web.TypeError, "#{inspect(type)} is not a type of DOMParser.")

  defp text(string), do: string |> to_string() |> Bytes.usv_string()
end
