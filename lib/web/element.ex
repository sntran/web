defmodule Web.Element do
  @moduledoc """
  An element of a document, as `Element` of the DOM Standard. See
  `Web.DOMParser`.

      iex> parser = Web.DOMParser.new()
      iex> document = Web.DOMParser.parse_from_string(parser, ~s(<a href="?a&amp;b" class="x y">Hi</a>), "text/html")
      iex> a = Web.Document.query_selector(document, "a.x")
      iex> Web.Element.get_attribute(a, "href")
      "?a&b"
      iex> Web.Element.class_list(a)
      ["x", "y"]
      iex> Web.Element.closest(a, "body") |> Web.Element.tag_name()
      "BODY"

  `Web.Node` has the functions for each node, for example
  `Web.Node.text_content/1`. The functions of `Web.HTMLRewriter` have a different
  element: `Web.HTMLRewriter.Element`.
  """
  use Web.Internal.DOM.ParentNode

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "An element. The fields are private."
  @type t :: %__MODULE__{}

  @doc """
  The name of the tag, with its prefix. In an HTML document, the name of an HTML
  element is in upper case: `"DIV"`.
  """
  @spec tag_name(t()) :: String.t()
  def tag_name(%__MODULE__{tree: tree, index: index}), do: DOM.tag_name(tree, index)

  @doc "The name of the element with no prefix, for example `\"div\"`."
  @spec local_name(t()) :: String.t()
  def local_name(%__MODULE__{} = element), do: element |> item() |> elem(3)

  @doc "The prefix of the name, or `nil`. Only an element of an XML document can have one."
  @spec prefix(t()) :: String.t() | nil
  def prefix(%__MODULE__{tree: tree, index: index}), do: tree.prefixes[index]

  @doc "The URL of the namespace, or `nil`."
  @spec namespace_uri(t()) :: String.t() | nil
  def namespace_uri(%__MODULE__{} = element),
    do: element |> item() |> elem(4) |> DOM.namespace_uri()

  @doc "The value of the attribute `id`, or `\"\"`."
  @spec id(t()) :: String.t()
  def id(%__MODULE__{} = element), do: get_attribute(element, "id") || ""

  @doc "The value of the attribute `class`, or `\"\"`."
  @spec class_name(t()) :: String.t()
  def class_name(%__MODULE__{} = element), do: get_attribute(element, "class") || ""

  @doc "The classes, each one time."
  @spec class_list(t()) :: [String.t()]
  def class_list(%__MODULE__{} = element), do: element |> get_attribute("class") |> DOM.words()

  @doc """
  The names and the values of the attributes, in the sequence of the tag. A value
  has no character reference: `&amp;` in the HTML is `&` in the value.
  """
  @spec attributes(t()) :: [{String.t(), String.t()}]
  def attributes(%__MODULE__{} = element), do: element |> item() |> elem(5)

  @doc "The names of the attributes."
  @spec get_attribute_names(t()) :: [String.t()]
  def get_attribute_names(%__MODULE__{} = element),
    do: for({name, _value} <- attributes(element), do: name)

  @doc "The value of an attribute, or `nil`."
  @spec get_attribute(t(), String.t()) :: String.t() | nil
  def get_attribute(%__MODULE__{tree: tree} = element, name) do
    item = item(element)
    DOM.attribute(item, if(DOM.html?(tree, item), do: DOM.down(name), else: name))
  end

  @doc """
  The value of the attribute with this namespace and this local name, or `nil`.
  The namespace `nil` is for an attribute with no prefix.
  """
  @spec get_attribute_ns(t(), String.t() | nil, String.t()) :: String.t() | nil
  def get_attribute_ns(%__MODULE__{tree: tree, index: index}, namespace, name),
    do: DOM.attribute_ns(tree, index, namespace, name)

  @doc "Tells if the element has the attribute with this namespace and this local name."
  @spec has_attribute_ns(t(), String.t() | nil, String.t()) :: boolean()
  def has_attribute_ns(%__MODULE__{} = element, namespace, name),
    do: get_attribute_ns(element, namespace, name) != nil

  @doc "Tells if the element has the attribute."
  @spec has_attribute(t(), String.t()) :: boolean()
  def has_attribute(%__MODULE__{} = element, name), do: get_attribute(element, name) != nil

  @doc "Tells if the element has an attribute."
  @spec has_attributes(t()) :: boolean()
  def has_attributes(%__MODULE__{} = element), do: attributes(element) != []

  @doc "The HTML of the content of the element, or the XML in an XML document."
  @spec inner_html(t()) :: String.t()
  def inner_html(%__MODULE__{tree: tree, index: index}),
    do: tree |> DOM.inner_html(index) |> IO.iodata_to_binary()

  @doc "The HTML of the element, or the XML in an XML document."
  @spec outer_html(t()) :: String.t()
  def outer_html(%__MODULE__{tree: tree, index: index}),
    do: tree |> DOM.outer_html(index) |> IO.iodata_to_binary()

  @doc "Tells if the CSS selector finds the element. The errors are those of `query_selector/2`."
  @spec matches(t(), String.t()) :: boolean()
  def matches(%__MODULE__{tree: tree, index: index}, selectors),
    do: Query.matches?(tree, index, to_string(selectors))

  @doc """
  The element, or its first ancestor, that the CSS selector finds, or `nil`. The
  errors are those of `query_selector/2`.
  """
  @spec closest(t(), String.t()) :: t() | nil
  def closest(%__MODULE__{tree: tree, index: index}, selectors),
    do: DOM.node(tree, Query.closest(tree, index, to_string(selectors)))

  @doc "The elements below this element with this tag name. `\"*\"` is for each element."
  @spec get_elements_by_tag_name(t(), String.t()) :: [t()]
  def get_elements_by_tag_name(%__MODULE__{tree: tree, index: index}, name),
    do: DOM.nodes(tree, DOM.by_tag_name(tree, index, name))

  @doc """
  The elements below this element with this namespace and this local name. `"*"` is
  for each namespace, or for each name.
  """
  @spec get_elements_by_tag_name_ns(t(), String.t() | nil, String.t()) :: [t()]
  def get_elements_by_tag_name_ns(%__MODULE__{tree: tree, index: index}, namespace, name),
    do: DOM.nodes(tree, DOM.by_tag_name_ns(tree, index, namespace, name))

  @doc "The elements below this element that have each class of a list with spaces."
  @spec get_elements_by_class_name(t(), String.t()) :: [t()]
  def get_elements_by_class_name(%__MODULE__{tree: tree, index: index}, names),
    do: DOM.nodes(tree, DOM.by_class_name(tree, index, names))

  @doc "The element before this element, with the same parent, or `nil`."
  @spec previous_element_sibling(t()) :: t() | nil
  def previous_element_sibling(%__MODULE__{tree: tree, index: index}),
    do: DOM.node(tree, DOM.previous_element(tree, index))

  @doc "The element after this element, with the same parent, or `nil`."
  @spec next_element_sibling(t()) :: t() | nil
  def next_element_sibling(%__MODULE__{tree: tree, index: index}),
    do: DOM.node(tree, DOM.next_element(tree, index))

  defp item(%{tree: tree, index: index}), do: DOM.item(tree, index)
end
