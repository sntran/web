defmodule Web.HTMLRewriter.Element do
  @moduledoc """
  An element that a selector of a `Web.HTMLRewriter` found.

  A handler gets the element before the bytes of its start tag go to the
  output. Each function that changes the element returns a new struct, and
  the handler returns the last one:

      fn element ->
        element
        |> Element.set_attribute("rel", "nofollow")
        |> Element.append(" (external)")
      end

  The content for `before/3`, `after/3`, `prepend/3`, `append/3`, `replace/3`
  and `set_inner_content/3` is a string, a `Web.ReadableStream` or a
  `Web.Response`. The rewriter escapes it as text, or adds it as it is with
  the option `html: true`.
  """
  alias Web.Internal.HTML.Characters
  alias Web.Internal.HTMLContent
  alias Web.TypeError

  # raw          the bytes of the start tag
  # source       {attributes, start}: the attributes as the tokenizer gives
  #              them, and the start of the tag
  # list         {name in lower case, value, bytes of the attribute or nil}
  # name         the new name, or nil
  # start, stop  the content around the start tag and the end tag
  # empty        true when the content of the element goes away
  @enforce_keys [:raw, :name_length, :source]
  defstruct [
    :raw,
    :name_length,
    :source,
    :list,
    :name,
    namespace: :html,
    content: true,
    self_closing: false,
    changed: false,
    start: %HTMLContent{},
    stop: nil,
    empty: false,
    on_end_tag: []
  ]

  @type t :: %__MODULE__{}
  @type content :: String.t() | Web.ReadableStream.t() | Web.Response.t()
  @type options :: [html: boolean()] | %{optional(:html) => boolean()}

  @doc "The name of the tag, in lower case."
  @spec tag_name(t()) :: String.t()
  def tag_name(%{name: nil} = el),
    do: el.raw |> binary_part(1, el.name_length) |> Characters.name()

  def tag_name(%{name: name}), do: down(name)

  @doc "Changes the name of the start tag and of the end tag."
  @spec tag_name(t(), String.t()) :: t()
  def tag_name(el, name) do
    unless name =~ ~r/\A[A-Za-z][^ \n\r\t\f\/>]*\z/,
      do: raise(TypeError, "#{inspect(name)} is not a correct tag name.")

    %{el | name: name, changed: true}
  end

  @doc "The namespace of the element, for example `\"http://www.w3.org/1999/xhtml\"`."
  @spec namespace_uri(t()) :: String.t()
  def namespace_uri(%{namespace: :svg}), do: "http://www.w3.org/2000/svg"
  def namespace_uri(%{namespace: :math}), do: "http://www.w3.org/1998/Math/MathML"
  def namespace_uri(_el), do: "http://www.w3.org/1999/xhtml"

  @doc "Tells if a handler removed or replaced the element."
  @spec removed?(t()) :: boolean()
  def removed?(el), do: el.start.removed

  @doc """
  The names and the values of the attributes, in the sequence of the tag. The
  values are as in the DOM: `&amp;` in the document is `&` in the value.
  """
  @spec attributes(t()) :: [{String.t(), String.t()}]
  def attributes(el), do: for({name, value, _raw} <- list(el), do: {name, value})

  @doc """
  The value of an attribute, or `nil`. The value is as in the DOM: `&amp;` in
  the document is `&` in the value.
  """
  @spec get_attribute(t(), String.t()) :: String.t() | nil
  def get_attribute(el, name) do
    case List.keyfind(list(el), down(name), 0) do
      {_name, value, _raw} -> value
      nil -> nil
    end
  end

  @doc "Tells if the element has the attribute."
  @spec has_attribute(t(), String.t()) :: boolean()
  def has_attribute(el, name), do: List.keymember?(list(el), down(name), 0)

  @doc """
  Sets an attribute. The value is the value of the DOM, and the document gets
  its special characters as character references: `&` becomes `&amp;`.
  """
  @spec set_attribute(t(), String.t(), String.t()) :: t()
  def set_attribute(el, name, value) do
    unless name != "" and attribute_name?(name),
      do: raise(TypeError, "#{inspect(name)} is not a correct attribute name.")

    list = list(el)
    key = down(name)
    value = to_string(value)

    # The name of an attribute of the document keeps its case.
    shown =
      case List.keyfind(list, key, 0) do
        {_key, _value, {:set, shown}} -> shown
        {_key, _value, raw} -> binary_part(raw, 0, byte_size(key))
        nil -> key
      end

    put(el, List.keystore(list, key, 0, {key, value, {:set, shown}}))
  end

  @doc "Removes an attribute."
  @spec remove_attribute(t(), String.t()) :: t()
  def remove_attribute(el, name) do
    list = list(el)
    key = down(name)

    if List.keymember?(list, key, 0),
      do: put(el, Enum.reject(list, &(elem(&1, 0) == key))),
      else: el
  end

  @doc "Adds content before the element."
  @spec before(t(), content(), options()) :: t()
  def before(el, content, options \\ []), do: start(el, &HTMLContent.before(&1, content, options))

  @doc "Adds content after the element."
  @spec unquote(:after)(t(), content(), options()) :: t()
  def unquote(:after)(el, content, options \\ [])

  def unquote(:after)(%{content: true} = el, content, options),
    do: stop(el, &HTMLContent.after_(&1, content, options))

  def unquote(:after)(el, content, options),
    do: start(el, &HTMLContent.after_(&1, content, options))

  @doc "Adds content at the start of the content of the element."
  @spec prepend(t(), content(), options()) :: t()
  def prepend(el, content, options \\ [])
  def prepend(%{content: false} = el, _content, _options), do: el

  def prepend(el, content, options),
    do: start(%{el | self_closing: false}, &HTMLContent.after_(&1, content, options))

  @doc "Adds content at the end of the content of the element."
  @spec append(t(), content(), options()) :: t()
  def append(el, content, options \\ [])
  def append(%{content: false} = el, _content, _options), do: el

  def append(el, content, options),
    do: stop(%{el | self_closing: false}, &HTMLContent.before(&1, content, options))

  @doc "Puts content in the place of the content of the element."
  @spec set_inner_content(t(), content(), options()) :: t()
  def set_inner_content(el, content, options \\ [])
  def set_inner_content(%{content: false} = el, _content, _options), do: el

  def set_inner_content(el, content, options),
    do: %{el | self_closing: false} |> empty() |> start(&HTMLContent.after_(&1, content, options))

  @doc "Puts content in the place of the element with its content."
  @spec replace(t(), content(), options()) :: t()
  def replace(el, content, options \\ []),
    do: el |> start(&HTMLContent.replace(&1, content, options)) |> remove_rest()

  @doc "Removes the element with its content."
  @spec remove(t()) :: t()
  def remove(el), do: el |> start(&HTMLContent.remove/1) |> remove_rest()

  @doc "Removes the start tag and the end tag, and keeps the content."
  @spec remove_and_keep_content(t()) :: t()
  def remove_and_keep_content(%{content: true} = el),
    do: el |> start(&HTMLContent.remove/1) |> stop(&HTMLContent.remove/1)

  def remove_and_keep_content(el), do: start(el, &HTMLContent.remove/1)

  @doc """
  Adds a handler for the end tag. It gets a `Web.HTMLRewriter.EndTag`, and
  it can return a promise, as the other handlers. The handlers of an element
  run in the sequence of the calls.

  Raises `Web.TypeError` for an element that has no end tag, such as `br`.
  """
  @spec on_end_tag(t(), (Web.HTMLRewriter.EndTag.t() -> term())) :: t()
  def on_end_tag(%{content: false} = el, _handler),
    do: raise(TypeError, "The element #{tag_name(el)} has no end tag.")

  def on_end_tag(el, handler) when is_function(handler, 1),
    do: %{el | on_end_tag: el.on_end_tag ++ [handler]}

  # The bytes of the start tag, as lol_html writes them: a tag with no
  # change, and an attribute with no change, keep their bytes. The result is
  # iodata.
  @doc false
  def __bytes__(%{changed: false} = el), do: el.raw

  def __bytes__(el) do
    attributes = for {_, value, raw} <- list(el), do: [" " | attribute(raw, value)]

    close =
      cond do
        not el.self_closing -> ">"
        attributes == [] -> "/>"
        true -> " />"
      end

    ["<", el.name || binary_part(el.raw, 1, el.name_length), attributes, close]
  end

  defp attribute({:set, name}, value),
    do: [name, "=\"", HTMLContent.attribute(value), "\""]

  defp attribute(raw, _value), do: raw

  defp put(el, list), do: %{el | list: list, changed: true}
  defp start(el, change), do: %{el | start: change.(el.start)}
  defp stop(el, change), do: %{el | stop: change.(el.stop || %HTMLContent{})}

  defp remove_rest(%{content: false} = el), do: el
  defp remove_rest(el), do: el |> empty() |> stop(&HTMLContent.remove/1)

  defp empty(el) do
    stop = el.stop && %{el.stop | before: []}
    %{el | empty: true, start: %{el.start | after: []}, stop: stop}
  end

  defp list(%{list: nil} = el), do: decode(el.source, el.raw)
  defp list(%{list: list}), do: list

  # The HTML Standard drops an attribute whose name came before.
  defp decode({attributes, at}, raw),
    do: attributes |> Enum.map(&decode(&1, at, raw)) |> Enum.uniq_by(&elem(&1, 0))

  defp decode({name, length, value, size}, at, raw) do
    name = name - at
    key = raw |> binary_part(name, length) |> Characters.name()

    if value do
      value = value - at
      stop = if :binary.at(raw, value - 1) in [?", ?'], do: value + size + 1, else: value + size
      decoded = raw |> binary_part(value, size) |> Characters.text(:attribute)
      {key, decoded, binary_part(raw, name, stop - name)}
    else
      {key, "", binary_part(raw, name, length)}
    end
  end

  defp attribute_name?(<<char, _::binary>>) when char in ~c" \n\r\t\f/>=", do: false
  defp attribute_name?(<<_, rest::binary>>), do: attribute_name?(rest)
  defp attribute_name?(<<>>), do: true

  # Most names are in lower case, and then they need no copy.
  defp down(name), do: if(lower?(name), do: name, else: String.downcase(name, :ascii))

  defp lower?(<<char, _::binary>>) when char in ?A..?Z, do: false
  defp lower?(<<_, rest::binary>>), do: lower?(rest)
  defp lower?(<<>>), do: true
end

defimpl Inspect, for: Web.HTMLRewriter.Element do
  def inspect(el, _opts),
    do: "#Web.HTMLRewriter.Element<#{Web.HTMLRewriter.Element.__bytes__(el)}>"
end
