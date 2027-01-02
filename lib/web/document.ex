defmodule Web.Document do
  @moduledoc """
  A document, as `Document` of the DOM Standard. `Web.DOMParser` makes it.

      iex> parser = Web.DOMParser.new()
      iex> document = Web.DOMParser.parse_from_string(parser, "<title>A page</title><p id=a>Hi", "text/html")
      iex> Web.Document.title(document)
      "A page"
      iex> document |> Web.Document.get_element_by_id("a") |> Web.Element.outer_html()
      ~s(<p id="a">Hi</p>)

  `Web.Node` has the functions for each node.
  """
  use Web.Internal.DOM.ParentNode

  alias Web.DOMException
  alias Web.Internal.DOM.{Items, Names}

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A document. The fields are private."
  @type t :: %__MODULE__{}

  @xhtml "http://www.w3.org/1999/xhtml"

  @doc "Makes an empty XML document. `Web.DOMParser` makes an HTML document."
  @spec new() :: t()
  def new do
    {:document, []}
    |> DOM.make(%{type: "application/xml", quirks: :no})
    |> Handle.node(0)
  end

  @doc "The element at the top, `<html>` in an HTML document, or `nil`."
  @spec document_element(t()) :: Web.Element.t() | nil
  def document_element(%__MODULE__{} = document), do: first_element_child(document)

  @doc "The element `<head>`, or `nil`."
  @spec head(t()) :: Web.Element.t() | nil
  def head(%__MODULE__{} = document), do: Handle.one(document, &DOM.section/3, [["head"]])

  @doc "The element `<body>` or `<frameset>`, or `nil`."
  @spec body(t()) :: Web.Element.t() | nil
  def body(%__MODULE__{} = document),
    do: Handle.one(document, &DOM.section/3, [["body", "frameset"]])

  @doc "The doctype, or `nil`."
  @spec doctype(t()) :: Web.DocumentType.t() | nil
  def doctype(%__MODULE__{} = document), do: Handle.one(document, &DOM.doctype/2)

  @doc """
  The text of the first `<title>`, with one space between two words, or `""`. In
  an SVG document, the title is a child of `<svg>`.
  """
  @spec title(t()) :: String.t()
  def title(%__MODULE__{} = document), do: Handle.value(document, &DOM.title_text/2)

  @doc """
  `"CSS1Compat"`, or `"BackCompat"` for a document in quirks mode: a document
  with no doctype, or with an old one.
  """
  @spec compat_mode(t()) :: String.t()
  def compat_mode(%__MODULE__{tree: tree}),
    do: if(tree.quirks == :quirks, do: "BackCompat", else: "CSS1Compat")

  @doc "The type of the document, for example `\"text/html\"`."
  @spec content_type(t()) :: String.t()
  def content_type(%__MODULE__{tree: tree}), do: tree.type

  @doc "The name of the character encoding: `\"UTF-8\"`."
  @spec character_set(t()) :: String.t()
  def character_set(%__MODULE__{}), do: "UTF-8"

  @doc "The first element with this `id`, or `nil`."
  @spec get_element_by_id(t(), String.t()) :: Web.Element.t() | nil
  def get_element_by_id(%__MODULE__{} = document, id),
    do: Handle.one(document, &DOM.by_id/3, [id])

  @doc "The elements with this tag name. `\"*\"` is for each element."
  @spec get_elements_by_tag_name(t(), String.t()) :: [Web.Element.t()]
  def get_elements_by_tag_name(%__MODULE__{} = document, name),
    do: Handle.many(document, &DOM.by_tag_name/3, [name])

  @doc """
  The elements with this namespace and this local name. `"*"` is for each
  namespace, or for each name.
  """
  @spec get_elements_by_tag_name_ns(t(), String.t() | nil, String.t()) :: [Web.Element.t()]
  def get_elements_by_tag_name_ns(%__MODULE__{} = document, namespace, name),
    do: Handle.many(document, &DOM.by_tag_name_ns/4, [namespace, name])

  @doc "The elements that have each class of a list with spaces."
  @spec get_elements_by_class_name(t(), String.t()) :: [Web.Element.t()]
  def get_elements_by_class_name(%__MODULE__{} = document, names),
    do: Handle.many(document, &DOM.by_class_name/3, [names])

  @doc "The HTML elements with this value of the attribute `name`."
  @spec get_elements_by_name(t(), String.t()) :: [Web.Element.t()]
  def get_elements_by_name(%__MODULE__{} = document, name),
    do: Handle.many(document, &DOM.by_name/3, [name])

  @doc "The elements `<form>`."
  @spec forms(t()) :: [Web.Element.t()]
  def forms(%__MODULE__{} = document), do: html(document, ["form"])

  @doc "The elements `<img>`."
  @spec images(t()) :: [Web.Element.t()]
  def images(%__MODULE__{} = document), do: html(document, ["img"])

  @doc "The elements `<a>` and `<area>` with an attribute `href`."
  @spec links(t()) :: [Web.Element.t()]
  def links(%__MODULE__{} = document),
    do: html(document, ["a", "area"], "href")

  @doc "The elements `<script>`."
  @spec scripts(t()) :: [Web.Element.t()]
  def scripts(%__MODULE__{} = document), do: html(document, ["script"])

  # ---- New nodes ----

  @doc """
  Makes an element with no parent. In an HTML document, the name is in lower case. A name
  that is not possible raises a `Web.DOMException` with the name
  `"InvalidCharacterError"`.

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<p>a", "text/html")
      iex> link = document |> Web.Document.create_element("a") |> Web.Element.set_attribute("href", "/b")
      iex> document |> Web.Document.query_selector("p") |> Web.Element.append([link, "!"])
      iex> Web.Element.outer_html(Web.Document.body(document))
      ~s(<body><p>a<a href="/b"></a>!</p></body>)
  """
  @spec create_element(t(), String.t()) :: Web.Element.t()
  def create_element(%__MODULE__{tree: tree} = document, name) do
    name = name |> to_string() |> Names.element!()
    name = if tree.type == "text/html", do: DOM.down(name), else: name
    namespace = if tree.type in ["text/html", "application/xhtml+xml"], do: :html
    Handle.make(document, Items.element(name, namespace, [], []))
  end

  @doc """
  Makes an element with a namespace. `name` can have a prefix. A name that cannot have the
  namespace raises a `Web.DOMException` with the name `"NamespaceError"`.
  """
  @spec create_element_ns(t(), String.t() | nil, String.t()) :: Web.Element.t()
  def create_element_ns(%__MODULE__{} = document, namespace, name) do
    {namespace, prefix, local} = Names.extract!(namespace, name, :element)
    name = if prefix, do: {prefix, local}, else: local

    if namespace == @xhtml and local == "template",
      do: Handle.make(document, Items.template(name, %{}, [], [])),
      else: Handle.make(document, Items.element(name, DOM.namespace(namespace), [], []))
  end

  @doc "Makes a text with no parent."
  @spec create_text_node(t(), String.t()) :: Web.Text.t()
  def create_text_node(%__MODULE__{} = document, data),
    do: Handle.make(document, {:text, to_string(data)})

  @doc "Makes a comment with no parent."
  @spec create_comment(t(), String.t()) :: Web.Comment.t()
  def create_comment(%__MODULE__{} = document, data),
    do: Handle.make(document, {:comment, to_string(data)})

  @doc """
  Makes a CDATA section with no parent. An HTML document raises a `Web.DOMException` with
  the name `"NotSupportedError"`, and data with `"]]>"` one with the name
  `"InvalidCharacterError"`.
  """
  @spec create_cdata_section(t(), String.t()) :: Web.CDATASection.t()
  def create_cdata_section(%__MODULE__{tree: tree} = document, data) do
    if tree.type == "text/html",
      do:
        raise(DOMException,
          name: "NotSupportedError",
          message: "An HTML document has no CDATA section."
        )

    if String.contains?(data, "]]>"), do: Names.invalid!(data)
    Handle.make(document, {:cdata, data})
  end

  @doc """
  Makes a processing instruction with no parent. A target that is not a name of XML, or data
  with `"?>"`, raises a `Web.DOMException` with the name `"InvalidCharacterError"`.
  """
  @spec create_processing_instruction(t(), String.t(), String.t()) ::
          Web.ProcessingInstruction.t()
  def create_processing_instruction(%__MODULE__{} = document, target, data) do
    if String.contains?(data, "?>"), do: Names.invalid!(data)
    Handle.make(document, {:processing_instruction, Names.target!(target), data})
  end

  @doc "Makes an empty fragment."
  @spec create_document_fragment(t()) :: Web.DocumentFragment.t()
  def create_document_fragment(%__MODULE__{} = document),
    do: Handle.make(document, {:fragment, []})

  @doc """
  A copy of a node of a different document, for this document. `deep` tells to copy also
  the nodes below it. A document raises a `Web.DOMException` with the name
  `"NotSupportedError"`.
  """
  @spec import_node(t(), node, boolean()) :: node when node: Web.Node.t()
  def import_node(document, node, deep \\ false)

  def import_node(%__MODULE__{}, %__MODULE__{}, _deep),
    do:
      raise(DOMException,
        name: "NotSupportedError",
        message: "A document cannot go to a different document."
      )

  def import_node(%__MODULE__{} = document, %{} = node, deep),
    do: Handle.copy(node, deep, document)

  @doc """
  Removes a node from its parent, and makes this document its document. Returns the node. The
  error is that of `import_node/3`.
  """
  @spec adopt_node(t(), node) :: node when node: Web.Node.t()
  def adopt_node(%__MODULE__{} = document, %{} = node),
    do: Handle.change(document, :adopt_node, [node])

  # ---- Changes ----

  @doc "Sets the text of the `<title>`, and adds a `<title>` if there is none. Returns the document."
  @spec title(t(), String.t()) :: t()
  def title(%__MODULE__{} = document, title),
    do: Handle.update(document, :set_title, [to_string(title)])

  @doc """
  Puts a `<body>` or a `<frameset>` in the place of the one of the document. Returns the
  document. A different node raises a `Web.DOMException` with the name
  `"HierarchyRequestError"`.
  """
  @spec body(t(), Web.Element.t()) :: t()
  def body(%__MODULE__{} = document, %Web.Element{} = body),
    do: Handle.update(document, :set_body, [body])

  defp html(document, names, attribute \\ nil),
    do: Handle.many(document, &DOM.html_elements/4, [names, attribute])
end
