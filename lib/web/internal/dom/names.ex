defmodule Web.Internal.DOM.Names do
  @moduledoc false
  # The names of elements and attributes that a program can give: the DOM Standard,
  # sections 1.3 and 1.4.

  alias Web.DOMException

  @xml "http://www.w3.org/XML/1998/namespace"
  @xmlns "http://www.w3.org/2000/xmlns/"

  defguardp space?(c) when c in [?\t, ?\n, ?\f, ?\r, ?\s]
  defguardp alpha?(c) when c in ?a..?z or c in ?A..?Z

  @doc "The name of an element. Raises for a name that is not valid."
  @spec element!(String.t()) :: String.t()
  def element!(name), do: if(element?(name), do: name, else: invalid!(name))

  @doc "The name of an attribute. Raises for a name that is not valid."
  @spec attribute!(String.t()) :: String.t()
  def attribute!(name), do: if(attribute?(name), do: name, else: invalid!(name))

  # "A valid element local name": any name that the parser can make, and the names
  # of XML.
  defp element?(<<c, rest::binary>>) when alpha?(c), do: not has?(rest, [0, ?/, ?>])

  defp element?(<<c::utf8, rest::binary>>) when c in [?:, ?_] or c >= 0x80,
    do: for(<<c::utf8 <- rest>>, not rest?(c), do: c) == []

  defp element?(_name), do: false

  defp rest?(c), do: alpha?(c) or c in ?0..?9 or c in [?-, ?., ?:, ?_] or c >= 0x80

  defp attribute?(name), do: name != "" and not has?(name, [0, ?/, ?=, ?>])
  defp prefix?(name), do: name != "" and not has?(name, [0, ?/, ?>])

  # Tells if a name has a space or one of the characters.
  defp has?(name, characters), do: for(<<c <- name>>, space?(c) or c in characters, do: c) != []

  @doc """
  "Validate and extract" a namespace and a name. Returns
  `{namespace, prefix, local name}`. The Standard ignores what comes after a second
  colon.
  """
  @spec extract!(String.t() | nil, String.t(), :element | :attribute) ::
          {String.t() | nil, String.t() | nil, String.t()}
  def extract!(namespace, name, kind) do
    namespace = if namespace == "", do: nil, else: namespace

    {prefix, local} =
      case String.split(name, ":") do
        [local] -> {nil, local}
        [prefix, local | _] -> {prefix, if(prefix?(prefix), do: local, else: invalid!(name))}
      end

    if kind == :element, do: element!(local), else: attribute!(local)
    declares = name == "xmlns" or prefix == "xmlns"

    if declares != (namespace == @xmlns) or not possible?(prefix, namespace) do
      raise DOMException,
        name: "NamespaceError",
        message: "The name #{inspect(name)} cannot have the namespace #{inspect(namespace)}."
    end

    {namespace, prefix, local}
  end

  defp possible?(nil, _namespace), do: true
  defp possible?("xml", namespace), do: namespace == @xml
  defp possible?(_prefix, namespace), do: namespace != nil

  # XML 1.0, the production `Name`.
  @doc "The target of a processing instruction. Raises for a target that is not valid."
  @spec target!(String.t()) :: String.t()
  def target!(<<c::utf8, rest::binary>> = name) do
    if start?(c) and for(<<c::utf8 <- rest>>, not name?(c), do: c) == [],
      do: name,
      else: invalid!(name)
  end

  def target!(name), do: invalid!(name)

  @start [0xC0..0xD6, 0xD8..0xF6, 0xF8..0x2FF, 0x370..0x37D, 0x37F..0x1FFF, 0x200C..0x200D] ++
           [0x2070..0x218F, 0x2C00..0x2FEF, 0x3001..0xD7FF, 0xF900..0xFDCF, 0xFDF0..0xFFFD] ++
           [0x10000..0xEFFFF]

  defp start?(c) when alpha?(c) or c in [?:, ?_], do: true
  defp start?(c), do: Enum.any?(@start, &(c in &1))

  defp name?(c),
    do:
      start?(c) or c in [?-, ?., 0xB7] or c in ?0..?9 or c in 0x300..0x36F or c in 0x203F..0x2040

  @doc "Raises the error for a name or a text with a character that is not possible."
  @spec invalid!(String.t()) :: no_return()
  def invalid!(name) do
    raise DOMException,
      name: "InvalidCharacterError",
      message: "#{inspect(name)} has a character that is not possible here."
  end
end
