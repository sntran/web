defmodule Web.DOMParser do
  @moduledoc """
  Makes a document from a string, as `DOMParser` of the HTML Standard.

      use Web

      document = DOMParser.parse_from_string(DOMParser.new(), html, "text/html")

      for link <- Document.query_selector_all(document, "nav a[href]") do
        {Element.get_attribute(link, "href"), Web.Node.text_content(link)}
      end

  The parser is in Elixir. It makes the same tree as a browser, also from HTML
  that is not correct: it adds a missing `<tbody>`, and it closes a `<p>` that
  has no end tag. Scripts do not run, and a `<noscript>` has its elements.

  ## The tree

  The functions are in these modules:

    * `Web.Node` has the functions for each node, for example
      `Web.Node.text_content/1` and `Web.Node.parent_node/1`. `use Web` gives it
      no alias: the alias would hide the `Node` of Elixir.
    * `Web.Document`, `Web.Element`, and `Web.DocumentFragment` have the
      functions to find elements.
    * `Web.Text`, `Web.Comment`, `Web.ProcessingInstruction`, and
      `Web.DocumentType` are the other nodes.

  A tree does not change, and there is no function to change it. Thus a list of
  nodes, such as the result of `Web.Node.child_nodes/1`, is a list of Elixir.
  To change the HTML of a response, use `Web.HTMLRewriter`.

  Each node has its whole document. A message with one node thus copies the
  document to the other process.

  ## The selectors

  The selectors are those of Selectors Level 4, for example `a + b`,
  `li:nth-last-child(2)`, and `tr:has(> td.total)`. A state that only a browser
  has, such as `:hover`, finds no element. A selector that is not correct raises
  a `Web.DOMException` with the name `"SyntaxError"`. So do `:dir()` and the
  pseudo-classes that need the validation of a form or a media player, such as
  `:valid` and `:paused`: the library does not support them.

  ## A document from a source that you do not trust

  As in a browser, a small document can make a large tree. To set a limit, parse
  the document in its own process with the flag `:max_heap_size`.
  """
  alias Web.DOMException
  alias Web.Internal.{Bytes, DOM}

  defstruct []

  @type t :: %__MODULE__{}

  @xml ["text/xml", "application/xml", "application/xhtml+xml", "image/svg+xml"]

  @doc "Makes a parser."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Parses a string. The type is `"text/html"`.

  The types of XML of the Standard raise a `Web.DOMException` with the name
  `"NotSupportedError"`: the library has no parser for XML. Each other type
  raises a `Web.TypeError`.

  ## Examples

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<p>Hi <b>you", "text/html")
      iex> Web.Element.outer_html(Web.Document.body(document))
      "<body><p>Hi <b>you</b></p></body>"
  """
  @spec parse_from_string(t(), String.t(), String.t()) :: Web.Document.t()
  def parse_from_string(%__MODULE__{}, string, "text/html"),
    do: string |> to_string() |> Bytes.usv_string() |> DOM.parse() |> DOM.node(0)

  def parse_from_string(%__MODULE__{}, _string, type) when type in @xml do
    raise DOMException,
      name: "NotSupportedError",
      message: "A DOMParser cannot parse the type #{inspect(type)}."
  end

  def parse_from_string(%__MODULE__{}, _string, type),
    do: raise(Web.TypeError, "#{inspect(type)} is not a type of DOMParser.")
end
