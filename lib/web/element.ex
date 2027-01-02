defmodule Web.Element do
  @moduledoc """
  An element of a document, as `Element` of the DOM Standard. See
  `Web.DOMParser`.

      iex> parser = Web.DOMParser.new()
      iex> document = Web.DOMParser.parse_from_string(parser, ~s(<a href="?a&amp;b" class="x y">Hi</a>), "text/html")
      iex> a = Web.Document.query_selector(document, "a.x")
      iex> Web.Element.get_attribute(a, "href")
      "?a&b"
      iex> Enum.to_list(Web.Element.class_list(a))
      ["x", "y"]
      iex> Web.Element.closest(a, "body") |> Web.Element.tag_name()
      "BODY"

  `Web.Node` has the functions for each node, for example
  `Web.Node.text_content/1`. The functions of `Web.HTMLRewriter` have a different
  element: `Web.HTMLRewriter.Element`.
  """
  use Web.Internal.DOM.ParentNode
  use Web.Internal.DOM.NonDocumentTypeChildNode

  alias Web.DOMException
  alias Web.DOMTokenList
  alias Web.Internal.Bytes
  alias Web.Internal.DOM.Names

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "An element. The fields are private."
  @type t :: %__MODULE__{}

  @doc """
  The name of the tag, with its prefix. In an HTML document, the name of an HTML
  element is in upper case: `"DIV"`.
  """
  @spec tag_name(t()) :: String.t()
  def tag_name(%__MODULE__{} = element), do: Handle.value(element, &DOM.tag_name/2)

  @doc "The name of the element with no prefix, for example `\"div\"`."
  @spec local_name(t()) :: String.t()
  def local_name(%__MODULE__{} = element), do: element |> item() |> elem(3)

  @doc "The prefix of the name, or `nil`. Only an element of an XML document can have one."
  @spec prefix(t()) :: String.t() | nil
  def prefix(%__MODULE__{} = element), do: Handle.value(element, &DOM.prefix/2)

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

  @doc "The classes, as a list that you can change."
  @spec class_list(t()) :: DOMTokenList.t()
  def class_list(%__MODULE__{} = element), do: %DOMTokenList{element: element, attribute: "class"}

  @doc """
  The names and the values of the attributes, in the sequence of the tag. A value
  has no character reference: `&amp;` in the HTML is `&` in the value.
  """
  @spec attributes(t()) :: [{String.t(), String.t()}]
  def attributes(%__MODULE__{} = element),
    do: for(attribute <- elem(item(element), 5), do: {elem(attribute, 0), elem(attribute, 1)})

  @doc "The names of the attributes."
  @spec get_attribute_names(t()) :: [String.t()]
  def get_attribute_names(%__MODULE__{} = element),
    do: for({name, _value} <- attributes(element), do: name)

  @doc "The value of an attribute, or `nil`."
  @spec get_attribute(t(), String.t()) :: String.t() | nil
  def get_attribute(%__MODULE__{} = element, name),
    do: Handle.value(element, &DOM.get_attribute/3, [name])

  @doc """
  The value of the attribute with this namespace and this local name, or `nil`.
  The namespace `nil` is for an attribute with no prefix.
  """
  @spec get_attribute_ns(t(), String.t() | nil, String.t()) :: String.t() | nil
  def get_attribute_ns(%__MODULE__{} = element, namespace, name),
    do: Handle.value(element, &DOM.attribute_ns/4, [namespace, name])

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
  def inner_html(%__MODULE__{} = element),
    do: element |> Handle.value(&DOM.inner_html/2) |> IO.iodata_to_binary()

  @doc "The HTML of the element, or the XML in an XML document."
  @spec outer_html(t()) :: String.t()
  def outer_html(%__MODULE__{} = element),
    do: element |> Handle.value(&DOM.outer_html/2) |> IO.iodata_to_binary()

  @doc "Tells if the CSS selector finds the element. The errors are those of `query_selector/2`."
  @spec matches(t(), String.t()) :: boolean()
  def matches(%__MODULE__{} = element, selectors),
    do: Handle.value(element, &Query.matches?/3, [to_string(selectors)])

  @doc """
  The element, or its first ancestor, that the CSS selector finds, or `nil`. The
  errors are those of `query_selector/2`.
  """
  @spec closest(t(), String.t()) :: t() | nil
  def closest(%__MODULE__{} = element, selectors),
    do: Handle.one(element, &Query.closest/3, [to_string(selectors)])

  @doc "The elements below this element with this tag name. `\"*\"` is for each element."
  @spec get_elements_by_tag_name(t(), String.t()) :: [t()]
  def get_elements_by_tag_name(%__MODULE__{} = element, name),
    do: Handle.many(element, &DOM.by_tag_name/3, [name])

  @doc """
  The elements below this element with this namespace and this local name. `"*"` is
  for each namespace, or for each name.
  """
  @spec get_elements_by_tag_name_ns(t(), String.t() | nil, String.t()) :: [t()]
  def get_elements_by_tag_name_ns(%__MODULE__{} = element, namespace, name),
    do: Handle.many(element, &DOM.by_tag_name_ns/4, [namespace, name])

  @doc "The elements below this element that have each class of a list with spaces."
  @spec get_elements_by_class_name(t(), String.t()) :: [t()]
  def get_elements_by_class_name(%__MODULE__{} = element, names),
    do: Handle.many(element, &DOM.by_class_name/3, [names])

  # ---- Changes ----

  @doc """
  Sets an attribute, and returns the element. In an HTML document, the name of an
  attribute of an HTML element is in lower case. A name with a character that is not
  possible raises a `Web.DOMException` with the name `"InvalidCharacterError"`.

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<a href=/>", "text/html")
      iex> a = Web.Document.query_selector(document, "a")
      iex> Web.Element.set_attribute(a, "rel", "nofollow")
      iex> Web.Element.outer_html(Web.Document.body(document))
      ~s(<body><a href="/" rel="nofollow"></a></body>)
  """
  @spec set_attribute(t(), String.t(), String.t()) :: t()
  def set_attribute(%__MODULE__{} = element, name, value) do
    name = name |> to_string() |> Names.attribute!()
    Handle.update(element, :set_attribute, [name, to_string(value)])
  end

  @doc """
  Sets the attribute with this namespace, and returns the element. `name` can have a
  prefix. A name that cannot have the namespace raises a `Web.DOMException` with the name
  `"NamespaceError"`.
  """
  @spec set_attribute_ns(t(), String.t() | nil, String.t(), String.t()) :: t()
  def set_attribute_ns(%__MODULE__{} = element, namespace, name, value) do
    parts = Names.extract!(namespace, name, :attribute)
    Handle.update(element, :set_attribute_ns, [to_string(value), parts])
  end

  @doc "Removes an attribute, and returns the element."
  @spec remove_attribute(t(), String.t()) :: t()
  def remove_attribute(%__MODULE__{} = element, name),
    do: Handle.update(element, :remove_attribute, [to_string(name)])

  @doc "Removes the attribute with this namespace and this local name, and returns the element."
  @spec remove_attribute_ns(t(), String.t() | nil, String.t()) :: t()
  def remove_attribute_ns(%__MODULE__{} = element, namespace, name) do
    namespace = if namespace == "", do: nil, else: namespace
    Handle.update(element, :remove_attribute_ns, [namespace, name])
  end

  @doc """
  Removes an attribute, or adds it with the value `""` when the element does not have
  it. Returns `true` when the element has the attribute after it. `force` tells to only
  add (`true`) or to only remove (`false`). The error is that of `set_attribute/3`.
  """
  @spec toggle_attribute(t(), String.t(), boolean() | nil) :: boolean()
  def toggle_attribute(%__MODULE__{} = element, name, force \\ nil),
    do: Handle.change(element, :toggle_attribute, [Names.attribute!(name), force])

  @doc "Sets the attribute `id`, and returns the element."
  @spec id(t(), String.t()) :: t()
  def id(%__MODULE__{} = element, id), do: set_attribute(element, "id", id)

  @doc "Sets the attribute `class`, and returns the element."
  @spec class_name(t(), String.t()) :: t()
  def class_name(%__MODULE__{} = element, name), do: set_attribute(element, "class", name)

  @doc "Sets the attribute `class`, and returns the element, as `class_name/2`."
  @spec class_list(t(), String.t()) :: t()
  def class_list(%__MODULE__{} = element, names), do: class_name(element, names)

  @doc """
  Parses HTML, or XML in an XML document, and replaces the content of the element with
  it. Returns the element. XML that is not correct raises a `Web.DOMException` with the
  name `"SyntaxError"`.

  The parser does not remove scripts and attributes such as `onclick`. Do not give it
  HTML from a source that you do not trust when a browser gets the result.

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<table>", "text/html")
      iex> table = Web.Document.query_selector(document, "table")
      iex> Web.Element.inner_html(table, "<tr><td>a")
      iex> Web.Element.outer_html(table)
      "<table><tbody><tr><td>a</td></tr></tbody></table>"
  """
  @spec inner_html(t(), String.t()) :: t()
  def inner_html(%__MODULE__{} = element, html) do
    children = parse(html, Handle.value(element, &DOM.context/2))
    target = Handle.content(element) || element
    Handle.change(target, :set_children, [{:parsed, children}])
    Handle.update(element, :nothing)
  end

  @doc """
  Parses HTML, or XML in an XML document, and puts it in the place of the element.
  Returns the element, which then has no parent. An element with no parent stays as it
  is, and the element at the top of a document raises a `Web.DOMException` with the name
  `"NoModificationAllowedError"`. See `inner_html/2`.
  """
  @spec outer_html(t(), String.t()) :: t()
  def outer_html(%__MODULE__{} = element, html) do
    case Handle.value(element, &DOM.outer_context/2) do
      nil ->
        element

      context ->
        Handle.update(element, :insert_parsed, [:replace, {:parsed, parse(html, context)}])
    end
  end

  @doc """
  Parses HTML, or XML in an XML document, and adds it at a position: `"beforebegin"`
  (before the element), `"afterbegin"` (before its first child), `"beforeend"` (after its
  last child), or `"afterend"` (after the element). Returns the element. See
  `inner_html/2`.

  A different position raises a `Web.DOMException` with the name `"SyntaxError"`, and an
  element with no parent, or at the top of a document, one with the name
  `"NoModificationAllowedError"`.
  """
  @spec insert_adjacent_html(t(), String.t(), String.t()) :: t()
  def insert_adjacent_html(%__MODULE__{} = element, position, html) do
    position = position!(position)
    context = Handle.value(element, &DOM.adjacent_context/3, [position])
    Handle.update(element, :insert_parsed, [position, {:parsed, parse(html, context)}])
  end

  @doc """
  Adds an element at a position, as `insert_adjacent_html/3`. Returns the new element, or
  `nil` for a position next to an element with no parent.
  """
  @spec insert_adjacent_element(t(), String.t(), t()) :: t() | nil
  def insert_adjacent_element(%__MODULE__{} = element, position, %__MODULE__{} = new),
    do: Handle.change(element, :insert_adjacent, [position!(position), new])

  @doc "Adds a text at a position, as `insert_adjacent_html/3`. Returns the element."
  @spec insert_adjacent_text(t(), String.t(), String.t()) :: t()
  def insert_adjacent_text(%__MODULE__{} = element, position, text),
    do: Handle.update(element, :insert_adjacent, [position!(position), to_string(text)])

  defp position!(position) do
    case DOM.down(position) do
      "beforebegin" ->
        :beforebegin

      "afterbegin" ->
        :afterbegin

      "beforeend" ->
        :beforeend

      "afterend" ->
        :afterend

      _ ->
        raise DOMException,
          name: "SyntaxError",
          message: "#{inspect(position)} is not a position."
    end
  end

  defp parse(text, context) do
    case text |> to_string() |> Bytes.usv_string() |> DOM.parse_content(context) do
      {:ok, children} -> children
      {:error, message} -> raise DOMException, name: "SyntaxError", message: message
    end
  end

  defp item(element), do: Handle.value(element, &DOM.item/2)
end
