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

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A document. The fields are private."
  @type t :: %__MODULE__{}

  @doc "The element at the top: `<html>` in an HTML document."
  @spec document_element(t()) :: Web.Element.t()
  def document_element(%__MODULE__{} = document), do: first_element_child(document)

  @doc "The element `<head>`, or `nil`."
  @spec head(t()) :: Web.Element.t() | nil
  def head(%__MODULE__{} = document), do: child(document, ["head"])

  @doc "The element `<body>` or `<frameset>`, or `nil`."
  @spec body(t()) :: Web.Element.t() | nil
  def body(%__MODULE__{} = document), do: child(document, ["body", "frameset"])

  @doc "The doctype, or `nil`."
  @spec doctype(t()) :: Web.DocumentType.t() | nil
  def doctype(%__MODULE__{tree: tree}) do
    index = tree |> DOM.children(0) |> Enum.find(&(elem(DOM.item(tree, &1), 0) == :doctype))
    DOM.node(tree, index)
  end

  @doc """
  The text of the first `<title>`, with one space between two words, or `""`. In
  an SVG document, the title is a child of `<svg>`.
  """
  @spec title(t()) :: String.t()
  def title(%__MODULE__{tree: tree} = document) do
    %{index: top} = document_element(document)

    title =
      case DOM.item(tree, top) do
        {:element, _, _, "svg", :svg, _, _, _} ->
          tree
          |> DOM.elements(top)
          |> Enum.find(&match?({:element, _, _, "title", :svg, _, _, _}, DOM.item(tree, &1)))

        _ ->
          DOM.find(tree, 0, fn item, _ -> html?(item, ["title"]) end)
      end

    if title, do: tree |> DOM.child_text(title) |> DOM.collapse(), else: ""
  end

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
  def get_element_by_id(%__MODULE__{tree: tree}, id), do: DOM.node(tree, DOM.by_id(tree, id))

  @doc "The elements with this tag name. `\"*\"` is for each element."
  @spec get_elements_by_tag_name(t(), String.t()) :: [Web.Element.t()]
  def get_elements_by_tag_name(%__MODULE__{tree: tree, index: index}, name),
    do: DOM.nodes(tree, DOM.by_tag_name(tree, index, name))

  @doc """
  The elements with this namespace and this local name. `"*"` is for each
  namespace, or for each name.
  """
  @spec get_elements_by_tag_name_ns(t(), String.t() | nil, String.t()) :: [Web.Element.t()]
  def get_elements_by_tag_name_ns(%__MODULE__{tree: tree, index: index}, namespace, name),
    do: DOM.nodes(tree, DOM.by_tag_name_ns(tree, index, namespace, name))

  @doc "The elements that have each class of a list with spaces."
  @spec get_elements_by_class_name(t(), String.t()) :: [Web.Element.t()]
  def get_elements_by_class_name(%__MODULE__{tree: tree, index: index}, names),
    do: DOM.nodes(tree, DOM.by_class_name(tree, index, names))

  @doc "The HTML elements with this value of the attribute `name`."
  @spec get_elements_by_name(t(), String.t()) :: [Web.Element.t()]
  def get_elements_by_name(%__MODULE__{} = document, name),
    do: all(document, &(elem(&1, 4) == :html and DOM.attribute(&1, "name") == name))

  @doc "The elements `<form>`."
  @spec forms(t()) :: [Web.Element.t()]
  def forms(%__MODULE__{} = document), do: all(document, &html?(&1, ["form"]))

  @doc "The elements `<img>`."
  @spec images(t()) :: [Web.Element.t()]
  def images(%__MODULE__{} = document), do: all(document, &html?(&1, ["img"]))

  @doc "The elements `<a>` and `<area>` with an attribute `href`."
  @spec links(t()) :: [Web.Element.t()]
  def links(%__MODULE__{} = document),
    do: all(document, &(html?(&1, ["a", "area"]) and DOM.attribute(&1, "href") != nil))

  @doc "The elements `<script>`."
  @spec scripts(t()) :: [Web.Element.t()]
  def scripts(%__MODULE__{} = document), do: all(document, &html?(&1, ["script"]))

  defp all(%{tree: tree}, test),
    do: DOM.nodes(tree, DOM.find_all(tree, 0, fn item, _ -> test.(item) end))

  defp html?({:element, _, _, name, namespace, _, _, _}, names),
    do: namespace == :html and name in names

  # A child of `<html>`. An XML document can have a different element at the top.
  defp child(%{tree: tree} = document, names) do
    %{index: top} = document_element(document)
    children = if html?(DOM.item(tree, top), ["html"]), do: DOM.elements(tree, top), else: []
    DOM.node(tree, Enum.find(children, &html?(DOM.item(tree, &1), names)))
  end
end
