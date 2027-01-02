defmodule Web.Internal.XML.Parser do
  @moduledoc false
  # A parser of XML 1.0 (fifth edition) with Namespaces in XML 1.0, for
  # `Web.DOMParser`. It does not validate.
  #
  # `parse/1` gives the children of the document in the form of
  # `Web.Internal.DOM.Items`.
  #
  # ## The safety
  #
  #   * The parser never reads an external entity or an external DTD. An external
  #     entity in the content gives nothing, as in browsers.
  #   * A name is always a binary, never an atom.
  #   * The entities of a document can expand to 1 MiB, or to ten times its size
  #     if that is more. Thus the "billion laughs" document is an error.
  #   * 5,000 elements can be open at the same time.
  #
  # An entity with no declaration is always an error, as in browsers. XML permits
  # a parser to skip it when a part of the DTD is in a different file, but the
  # text would then be incomplete with no message.
  #
  # ## The functions
  #
  # Each function gets the text from its position, and returns the rest. A part
  # that is not correct throws `{:xml, message, rest}`. The state has the
  # declarations.

  alias Web.Internal.DOM.Items
  alias Web.Internal.HTML.Characters

  @xml "http://www.w3.org/XML/1998/namespace"
  @xmlns "http://www.w3.org/2000/xmlns/"

  @namespaces %{
    "http://www.w3.org/1999/xhtml" => :html,
    "http://www.w3.org/2000/svg" => :svg,
    "http://www.w3.org/1998/Math/MathML" => :math,
    "" => nil
  }

  # HTML Standard, section 14.2: the documents with these identifiers have the
  # entities of HTML, such as `&nbsp;`.
  @xhtml [
    "-//W3C//DTD XHTML 1.0 Transitional//EN",
    "-//W3C//DTD XHTML 1.1//EN",
    "-//W3C//DTD XHTML 1.0 Strict//EN",
    "-//W3C//DTD XHTML 1.0 Frameset//EN",
    "-//W3C//DTD XHTML Basic 1.0//EN",
    "-//W3C//DTD XHTML 1.1 plus MathML 2.0//EN",
    "-//W3C//DTD XHTML 1.1 plus MathML 2.0 plus SVG 1.1//EN",
    "-//W3C//DTD MathML 2.0//EN",
    "-//WAPFORUM//DTD XHTML Mobile 1.0//EN",
    "-//WAPFORUM//DTD XHTML Mobile 1.1//EN",
    "-//WAPFORUM//DTD XHTML Mobile 1.2//EN"
  ]

  @predefined %{"lt" => "<", "gt" => ">", "amp" => "&", "apos" => "'", "quot" => "\""}

  # entities    the general entities: name => {:internal, text} | :external | :unparsed
  # parameters  the parameter entities: name => {:internal, text} | :external
  # defaults    element => {the types of its attributes, [{attribute, default}], the size of these}
  # opened      the entities that are open, to find a recursion
  # xhtml       tells if the document has the entities of HTML
  # unread      tells if the parser did not read an external parameter entity
  # budget      the number of bytes that the entities can still give
  defstruct entities: %{},
            parameters: %{},
            defaults: %{},
            opened: [],
            xhtml: false,
            unread: false,
            budget: 0

  defguardp space?(c) when c in [?\s, ?\n, ?\t]

  defguardp start?(c)
            when c in ?a..?z or c in ?A..?Z or c in [?_, ?:] or c in 0xC0..0xD6 or
                   c in 0xD8..0xF6 or c in 0xF8..0x2FF or c in 0x370..0x37D or
                   c in 0x37F..0x1FFF or c in 0x200C..0x200D or c in 0x2070..0x218F or
                   c in 0x2C00..0x2FEF or c in 0x3001..0xD7FF or c in 0xF900..0xFDCF or
                   c in 0xFDF0..0xFFFD or c in 0x10000..0xEFFFF

  defguardp name?(c)
            when start?(c) or c in ?0..?9 or c in [?-, ?., 0xB7] or c in 0x300..0x36F or
                   c in 0x203F..0x2040

  @depth 5_000

  @doc "Parses a document. The message of an error has its line and its column."
  @spec parse(String.t()) :: {:ok, [tuple()]} | {:error, String.t()}
  def parse("\uFEFF" <> text), do: parse(text)

  def parse(text) do
    text = lines(text)
    limit = max(1_048_576, 10 * byte_size(text))

    try do
      characters(text)
      {:ok, text |> declaration() |> prolog([], :doctype, %__MODULE__{budget: limit})}
    catch
      {:xml, message, rest} -> {:error, place(text, rest) <> message}
    end
  end

  @doc """
  Parses the content of an element. `scope` has the namespaces of the prefixes
  around it, and of `nil` for the default namespace.
  """
  @spec parse_fragment(String.t(), map()) :: {:ok, [tuple()]} | {:error, String.t()}
  def parse_fragment(text, scope) do
    text = lines(text)
    limit = max(1_048_576, 10 * byte_size(text))

    try do
      characters(text)

      case content(text, [], scope, 0, %__MODULE__{budget: limit}) do
        {:end, children, _s} -> {:ok, children}
        {:close, rest, _children, _s} -> error("the end tag has no start tag.", rest)
      end
    catch
      {:xml, message, rest} -> {:error, place(text, rest) <> message}
    end
  end

  defp error(message, rest), do: throw({:xml, message, rest})

  # The text of an entity, and the value of an attribute, have no place.
  defp place(text, rest) do
    if String.ends_with?(text, rest) do
      before = binary_part(text, 0, byte_size(text) - byte_size(rest))
      [last | lines] = before |> String.split("\n") |> Enum.reverse()
      "Line #{length(lines) + 1}, column #{String.length(last) + 1}: "
    else
      "In an entity or an attribute: "
    end
  end

  # ---- The characters ----

  defp lines(text) do
    if String.contains?(text, "\r"),
      do: text |> String.replace("\r\n", "\n") |> String.replace("\r", "\n"),
      else: text
  end

  # Only some characters can be in a document. Most documents have long parts
  # with ASCII characters only.
  defp characters(<<a, b, c, d, rest::binary>>)
       when a in 0x20..0x7F and b in 0x20..0x7F and c in 0x20..0x7F and d in 0x20..0x7F,
       do: characters(rest)

  defp characters(<<c, rest::binary>>) when c >= 0x20 and c != 0xEF, do: characters(rest)
  defp characters(<<c, rest::binary>>) when space?(c), do: characters(rest)

  defp characters(<<c::utf8, rest::binary>>) when c >= 0x20 and c not in [0xFFFE, 0xFFFF],
    do: characters(rest)

  defp characters(<<>>), do: :ok
  defp characters(rest), do: error("this character is not possible in XML.", rest)

  defp space(<<c, rest::binary>>) when space?(c), do: space(rest)
  defp space(rest), do: rest

  # One space or more.
  defp space!(<<c, rest::binary>>) when space?(c), do: space(rest)
  defp space!(rest), do: error("a space is missing.", rest)

  defp expect(text, word) do
    size = byte_size(word)

    case text do
      <<^word::binary-size(^size), rest::binary>> -> rest
      _ -> error("\"#{word}\" is missing.", text)
    end
  end

  # The text up to a word, and the rest after the word.
  defp up_to(text, word) do
    case :binary.split(text, word) do
      [part, rest] -> {part, rest}
      [_] -> error("\"#{word}\" is missing.", text)
    end
  end

  # ---- Names ----

  defp name(text) do
    case name_size(text) do
      0 ->
        error("a name is missing.", text)

      size ->
        <<name::binary-size(^size), rest::binary>> = text
        {name, rest}
    end
  end

  # The number of the bytes of a name at the start of a text, or 0.
  defp name_size(<<c, rest::binary>>) when c in ?a..?z or c in ?A..?Z, do: name_size(rest, 1)

  defp name_size(<<c::utf8, rest::binary>>) when start?(c),
    do: name_size(rest, byte_size(<<c::utf8>>))

  defp name_size(_text), do: 0

  defp name_size(<<c, rest::binary>>, size)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?:, ?-, ?_, ?.],
       do: name_size(rest, size + 1)

  defp name_size(<<c::utf8, rest::binary>>, size) when c > 0x7F and name?(c),
    do: name_size(rest, size + byte_size(<<c::utf8>>))

  defp name_size(_rest, size), do: size

  defp colon?(<<?:, _::binary>>), do: true
  defp colon?(<<_, rest::binary>>), do: colon?(rest)
  defp colon?(<<>>), do: false

  # A name with no prefix.
  defp plain_name(text) do
    {name, rest} = name(text)
    if colon?(name), do: error("the name has a colon.", text), else: {name, rest}
  end

  # A name with or without a prefix: `{prefix | nil, name}`.
  defp qualified(name, text), do: if(colon?(name), do: prefixed(name, text), else: {nil, name})

  defp prefixed(name, text) do
    case :binary.split(name, ":", [:global]) do
      [prefix, <<c::utf8, _::binary>> = name] when prefix != "" and start?(c) -> {prefix, name}
      _ -> error("the name has a colon at a wrong place.", text)
    end
  end

  # A text between two quotation marks.
  defp quoted(<<quote, rest::binary>>) when quote in [?", ?'] do
    size = quoted(rest, quote, 0)

    case rest do
      <<value::binary-size(^size), _, rest::binary>> -> {value, rest}
      _ -> error("\"#{<<quote>>}\" is missing.", rest)
    end
  end

  defp quoted(text), do: error("a quotation mark is missing.", text)

  defp quoted(<<c, rest::binary>>, quote, size) when c != quote, do: quoted(rest, quote, size + 1)
  defp quoted(_rest, _quote, size), do: size

  # ---- The prolog, and the end of the document ----

  # The text after the XML declaration.
  defp declaration(<<"<?xml", c, _::binary>> = text) when space?(c) do
    encoding = ~S{(?:"[A-Za-z][A-Za-z0-9._-]*"|'[A-Za-z][A-Za-z0-9._-]*')}
    equal = "[ \t\n]*=[ \t\n]*"

    form =
      ~r/\A<\?xml[ \t\n]+version#{equal}(?:"1\.[0-9]+"|'1\.[0-9]+')(?:[ \t\n]+encoding#{equal}#{encoding})?(?:[ \t\n]+standalone#{equal}(?:"(?:yes|no)"|'(?:yes|no)'))?[ \t\n]*\?>/

    case Regex.run(form, text) do
      [all] -> text |> binary_part(byte_size(text), byte_size(all) - byte_size(text)) |> space()
      nil -> error("the XML declaration is not correct.", text)
    end
  end

  defp declaration(text), do: space(text)

  # The children of the document: the last one is the first item. `step` tells
  # what can come.
  defp prolog("<!--" <> rest, children, step, s) do
    {data, rest} = comment(rest)
    prolog(space(rest), [{:comment, data} | children], step, s)
  end

  defp prolog("<?" <> rest, children, step, s) do
    {node, rest} = instruction(rest)
    prolog(space(rest), [node | children], step, s)
  end

  defp prolog("<!DOCTYPE" <> rest, children, :doctype, s) do
    {node, rest, s} = doctype(rest, s)
    prolog(space(rest), [node | children], :element, s)
  end

  defp prolog("", children, :end, _s), do: children

  defp prolog("<" <> rest, children, step, s) when step != :end do
    {node, rest, s} = element(rest, %{"xml" => @xml}, 0, s)
    prolog(space(rest), [node | children], :end, s)
  end

  defp prolog("", _children, _step, _s), do: error("the document has no element.", "")
  defp prolog(text, _, _, _), do: error("this is not possible outside of the element.", text)

  defp comment(text) do
    {data, rest} = up_to(text, "--")
    {data, expect(rest, ">")}
  end

  defp instruction(text) do
    {target, rest} = plain_name(text)

    if String.downcase(target, :ascii) == "xml",
      do: error("the XML declaration is only possible at the start.", text)

    case rest do
      "?>" <> rest ->
        {{:processing_instruction, target, ""}, rest}

      rest ->
        {data, rest} = rest |> space!() |> up_to("?>")
        {{:processing_instruction, target, data}, rest}
    end
  end

  # ---- Elements ----

  # `text` starts after the "<". `scope` has the namespaces of the prefixes, and
  # of `nil` for the default namespace. `depth` is the number of open elements.
  defp element(text, _scope, depth, _s) when depth >= @depth,
    do: error("more than #{@depth} elements are open.", text)

  defp element(text, scope, depth, s) do
    {name, rest} = name(text)
    {attributes, rest, s} = attributes(rest, [], s)
    {attributes, s} = defaults(attributes, name, text, s)
    scope = Enum.reduce(attributes, scope, &declare(&1, &2, text))

    {prefix, local} = qualified(name, text)
    namespace = namespace(prefix, scope, text)
    unique(attributes, scope, text)

    {children, rest, s} =
      case rest do
        "/>" <> rest -> {[], rest, s}
        ">" <> rest -> element_content(rest, name, scope, depth + 1, s)
      end

    name = if prefix, do: {prefix, local}, else: local

    case Map.get(@namespaces, namespace, namespace) do
      :html when local == "template" ->
        {Items.template(name, scope, attributes, children), rest, s}

      namespace ->
        {Items.element(name, namespace, attributes, children), rest, s}
    end
  end

  defp element_content(text, name, scope, depth, s) do
    size = byte_size(name)

    case content(text, [], scope, depth, s) do
      {:close, <<^name::binary-size(^size), ?>, rest::binary>>, children, s} ->
        {children, rest, s}

      {:close, rest, children, s} ->
        {close, after_name} = name(rest)
        if close != name, do: error("the end tag of <#{name}> is missing.", rest)
        {children, after_name |> space() |> expect(">"), s}

      {:end, _children, _s} ->
        error("the end tag of <#{name}> is missing.", "")
    end
  end

  # Returns the attributes in the sequence of the tag, the rest from the end of
  # the tag, and the state.
  defp attributes(<<?>, _::binary>> = text, [], s), do: {[], text, s}

  defp attributes(text, attributes, s) do
    case {text, space(text)} do
      {_, <<c, _::binary>> = rest} when c in [?>, ?/] ->
        if c == ?/ and not String.starts_with?(rest, "/>"), do: error("\"/>\" is missing.", rest)

        if once?(attributes),
          do: {Enum.reverse(attributes), rest, s},
          else: error("an attribute comes two times.", text)

      {same, same} ->
        error("a space or the end of the tag is missing.", same)

      {_, text} ->
        {name, rest} = name(text)
        {value, rest} = rest |> space() |> expect("=") |> space() |> quoted()

        {value, s} = value(value, s)
        attributes(rest, [{name, value} | attributes], s)
    end
  end

  # The attributes with a default in the DTD, and the types of the others. Each
  # default uses the budget, because a tag with no attribute can get many.
  defp defaults(attributes, name, text, s) when is_map_key(s.defaults, name) do
    {types, defaults, size} = Map.fetch!(s.defaults, name)
    s = spend(s, size, text)

    given =
      for {name, value} <- attributes,
          do: {name, if(types[name] == :tokens, do: tokens(value), else: value)}

    names = Map.new(given)
    missing = for {name, _} = default <- defaults, not is_map_key(names, name), do: default
    {given ++ Enum.reverse(missing), s}
  end

  defp defaults(attributes, _name, _text, s), do: {attributes, s}

  # ---- Namespaces ----

  defp declare({"xmlns", value}, scope, text) do
    if value in [@xml, @xmlns], do: error("this namespace cannot be the default one.", text)
    Map.put(scope, nil, value)
  end

  defp declare({"xmlns:" <> prefix, value}, scope, text) do
    if value in ["", @xmlns] or prefix == "xmlns" or prefix == "xml" != (value == @xml),
      do: error("the prefix #{prefix} cannot have the namespace \"#{value}\".", text)

    Map.put(scope, prefix, value)
  end

  defp declare(_attribute, scope, _text), do: scope

  defp namespace(nil, scope, _text), do: Map.get(scope, nil, "")

  defp namespace(prefix, scope, text) do
    case scope do
      %{^prefix => namespace} -> namespace
      _ -> error("the prefix #{prefix} has no namespace.", text)
    end
  end

  # Two attributes with two prefixes can have the same namespace.
  defp unique([], _scope, _text), do: :ok

  defp unique(attributes, scope, text) do
    names =
      for {name, value} <- attributes, {prefix, local} = qualified(name, text), prefix != nil do
        namespace = if prefix == "xmlns", do: @xmlns, else: namespace(prefix, scope, text)
        {{namespace, local}, value}
      end

    if once?(names), do: :ok, else: error("an attribute comes two times.", text)
  end

  # Tells if each name comes one time.
  defp once?([]), do: true
  defp once?([_]), do: true
  defp once?(attributes), do: map_size(Map.new(attributes)) == length(attributes)

  # ---- Content ----

  # Returns `{:close, rest, children, s}` after "</", or `{:end, children, s}`
  # at the end of the text.
  defp content("", children, _scope, _depth, s), do: {:end, children, s}

  defp content("</" <> rest, children, _scope, _depth, s), do: {:close, rest, children, s}

  defp content("<!--" <> rest, children, scope, depth, s) do
    {data, rest} = comment(rest)
    content(rest, [{:comment, data} | children], scope, depth, s)
  end

  defp content("<![CDATA[" <> rest, children, scope, depth, s) do
    {data, rest} = up_to(rest, "]]>")
    content(rest, [{:cdata, data} | children], scope, depth, s)
  end

  defp content("<?" <> rest, children, scope, depth, s) do
    {node, rest} = instruction(rest)
    content(rest, [node | children], scope, depth, s)
  end

  defp content("<" <> rest, children, scope, depth, s) do
    {node, rest, s} = element(rest, scope, depth, s)
    content(rest, [node | children], scope, depth, s)
  end

  defp content("&#" <> rest, children, scope, depth, s) do
    {character, rest} = character(rest)
    content(rest, join(children, character), scope, depth, s)
  end

  defp content("&" <> rest = text, children, scope, depth, s) do
    {name, rest} = reference(rest)

    case entity(name, text, s) do
      {:text, characters} ->
        content(rest, join(children, characters), scope, depth, s)

      {:internal, value, inner} ->
        case content(value, children, scope, depth, inner) do
          {:end, children, inner} ->
            content(rest, children, scope, depth, %{inner | opened: s.opened})

          {:close, _, _, _} ->
            error("the entity #{name} has an end tag of a tag before it.", text)
        end

      :nothing ->
        content(rest, children, scope, depth, s)

      :unparsed ->
        error("the entity #{name} is not a text.", text)
    end
  end

  defp content(text, children, scope, depth, s) do
    size = run(text, 0)
    <<data::binary-size(^size), rest::binary>> = text
    content(rest, join(children, data), scope, depth, s)
  end

  defp run(<<c, rest::binary>>, size) when c not in [?<, ?&, ?]], do: run(rest, size + 1)
  defp run("]]>" <> _ = rest, _size), do: error("\"]]>\" is not possible in a text.", rest)
  defp run("]" <> rest, size), do: run(rest, size + 1)
  defp run(_rest, size), do: size

  defp join([{:text, old} | children], text), do: [{:text, old <> text} | children]
  defp join(children, text), do: [{:text, text} | children]

  # ---- References ----

  # The name of `&name;`, and the rest.
  defp reference(text) do
    {name, rest} = name(text)
    {name, expect(rest, ";")}
  end

  # `text` starts after "&#".
  defp character(text) do
    {base, digits} =
      case text do
        "x" <> rest -> {16, rest}
        rest -> {10, rest}
      end

    case Integer.parse(digits, base) do
      {n, ";" <> rest}
      when n in [0x9, 0xA, 0xD] or n in 0x20..0xD7FF or n in 0xE000..0xFFFD or
             n in 0x10000..0x10FFFF ->
        if binary_part(digits, 0, 1) in ["+", "-"], do: error("a number is missing.", text)
        {<<n::utf8>>, rest}

      _ ->
        error("the character reference is not correct.", text)
    end
  end

  # What a general entity gives.
  defp entity(name, _text, _s) when is_map_key(@predefined, name),
    do: {:text, Map.fetch!(@predefined, name)}

  defp entity(name, text, s) do
    cond do
      is_map_key(s.entities, name) -> declared(Map.fetch!(s.entities, name), name, text, s)
      characters = s.xhtml && Characters.entity(name) -> {:text, characters}
      true -> error("the entity #{name} has no declaration.", text)
    end
  end

  defp declared({:internal, value}, name, text, s), do: open(name, value, text, s)
  defp declared(:external, _name, _text, _s), do: :nothing
  defp declared(:unparsed, _name, _text, _s), do: :unparsed

  defp open(name, value, text, s) do
    if name in s.opened, do: error("the entity #{inspect(name)} contains itself.", text)
    {:internal, value, spend(%{s | opened: [name | s.opened]}, byte_size(value), text)}
  end

  defp spend(s, size, text) do
    if size > s.budget, do: error("the entities and the defaults are too large.", text)
    %{s | budget: s.budget - size}
  end

  # ---- The value of an attribute ----

  # Most values have no reference and no space to change.
  defp value(text, s) do
    if value_run(text, 0) == byte_size(text) do
      {text, s}
    else
      {value, s} = value(text, [], s)
      {IO.iodata_to_binary(value), s}
    end
  end

  defp value(text, acc, s) do
    size = value_run(text, 0)
    <<part::binary-size(^size), rest::binary>> = text
    acc = if size == 0, do: acc, else: [acc | part]

    case rest do
      "" ->
        {acc, s}

      # Only an entity can give U+000D.
      <<c, rest::binary>> when space?(c) or c == ?\r ->
        value(rest, [acc | " "], s)

      "&#" <> rest ->
        {character, rest} = character(rest)
        value(rest, [acc | character], s)

      "&" <> name ->
        {name, after_name} = reference(name)
        {acc, s} = value_entity(name, rest, acc, s)
        value(after_name, acc, s)

      rest ->
        error("\"<\" is not possible in the value of an attribute.", rest)
    end
  end

  defp value_entity(name, text, acc, s) do
    case entity(name, text, s) do
      {:text, characters} ->
        {[acc | characters], s}

      {:internal, value, inner} ->
        {acc, inner} = value(value, acc, inner)
        {acc, %{inner | opened: s.opened}}

      :nothing ->
        error("the external entity #{name} is not possible in a value.", text)

      :unparsed ->
        error("the entity #{name} is not a text.", text)
    end
  end

  defp value_run(<<c, rest::binary>>, size) when c not in [?<, ?&, ?\n, ?\t, ?\r],
    do: value_run(rest, size + 1)

  defp value_run(_rest, size), do: size

  # The value of an attribute that is not of the type CDATA.
  defp tokens(value), do: value |> String.split(" ", trim: true) |> Enum.join(" ")

  # ---- The document type declaration ----

  defp doctype(text, s) do
    {name, rest} = text |> space!() |> name()
    qualified(name, rest)

    {public, system, rest} =
      case {rest, space(rest)} do
        {same, same} -> {nil, nil, rest}
        {_, <<c, _::binary>> = rest} when c in [?[, ?>] -> {nil, nil, rest}
        {_, rest} -> external(rest, true)
      end

    s = %{s | xhtml: public in @xhtml}

    {rest, s} =
      case space(rest) do
        "[" <> rest -> declarations(rest, :subset, s)
        rest -> {rest, s}
      end

    node = {:doctype, name, public || "", system || ""}
    {node, rest |> space() |> expect(">"), s}
  end

  # An external identifier. Only a notation can have no system identifier.
  defp external("SYSTEM" <> rest, _system?) do
    {system, rest} = rest |> space!() |> quoted()
    {nil, system, rest}
  end

  defp external("PUBLIC" <> rest, system?) do
    {public, rest} = rest |> space!() |> quoted()

    if public =~ ~r/[^- \n\ra-zA-Z0-9'()+,.\/:=?;!*#@$_%]/,
      do: error("the public identifier has a character that is not possible.", rest)

    case {system?, space(rest)} do
      {false, <<c, _::binary>> = rest} when c not in [?", ?'] ->
        {public, nil, rest}

      _ ->
        {system, rest} = rest |> space!() |> quoted()
        {public, system, rest}
    end
  end

  defp external(text, _system?), do: error("SYSTEM or PUBLIC is missing.", text)

  # The declarations of the internal subset up to "]", or those of a parameter
  # entity up to its end.
  defp declarations(text, kind, s) do
    case {space(text), kind} do
      {"]" <> rest, :subset} -> {rest, s}
      {"", :entity} -> {"", s}
      {"%" <> rest, _} -> parameter(rest, kind, s)
      {"<!--" <> rest, _} -> rest |> comment() |> elem(1) |> declarations(kind, s)
      {"<?" <> rest, _} -> rest |> instruction() |> elem(1) |> declarations(kind, s)
      {rest, _} -> markup(rest, kind, s)
    end
  end

  defp markup("<!ENTITY" <> rest, kind, s), do: rest |> space!() |> declare_entity(kind, s)
  defp markup("<!ATTLIST" <> rest, kind, s), do: rest |> space!() |> declare_attributes(kind, s)
  defp markup("<!ELEMENT" <> rest, kind, s), do: rest |> space!() |> declare_element(kind, s)
  defp markup("<!NOTATION" <> rest, kind, s), do: rest |> space!() |> declare_notation(kind, s)
  defp markup(rest, _kind, _s), do: error("this is not a declaration.", rest)

  # After a parameter entity that it does not read, a parser must not use the
  # declarations.
  defp parameter(text, kind, s) do
    {name, rest} = reference(text)

    case s.parameters do
      %{^name => {:internal, value}} ->
        {:internal, value, inner} = open({:parameter, name}, value, text, s)
        {"", inner} = declarations(value, :entity, inner)
        declarations(rest, kind, %{inner | opened: s.opened})

      %{^name => :external} ->
        declarations(rest, kind, %{s | unread: true})

      _ ->
        error("the entity #{name} has no declaration.", text)
    end
  end

  defp close(text, kind, s), do: text |> space() |> expect(">") |> declarations(kind, s)

  defp declare_entity("%" <> rest, kind, s) do
    {name, rest} = rest |> space!() |> plain_name()
    {entity, rest} = rest |> space!() |> entity_value()
    close(rest, kind, add(s, :parameters, name, entity))
  end

  defp declare_entity(text, kind, s) do
    {name, rest} = plain_name(text)
    {entity, rest} = rest |> space!() |> entity_value()

    {entity, rest} =
      case {entity, rest, space(rest)} do
        {:external, same, "NDATA" <> _ = same} ->
          error("a space is missing.", rest)

        {:external, _, "NDATA" <> rest} ->
          {_notation, rest} = rest |> space!() |> plain_name()
          {:unparsed, rest}

        _ ->
          {entity, rest}
      end

    close(rest, kind, add(s, :entities, name, entity))
  end

  # The first declaration of a name is the one that counts.
  defp add(%{unread: true} = s, _field, _name, _entity), do: s

  defp add(s, field, name, entity),
    do: Map.update!(s, field, &Map.put_new(&1, name, entity))

  defp entity_value(<<c, _::binary>> = text) when c in [?", ?'] do
    {value, rest} = quoted(text)
    {{:internal, value |> literal([]) |> IO.iodata_to_binary()}, rest}
  end

  defp entity_value(text) do
    {_public, _system, rest} = external(text, true)
    {:external, rest}
  end

  # A character reference has its effect in the declaration, and a reference to
  # an entity at the place of the entity.
  defp literal(text, acc) do
    case :binary.match(text, ["&", "%"]) do
      :nomatch ->
        [acc | text]

      {at, 1} ->
        <<part::binary-size(^at), rest::binary>> = text
        acc = [acc | part]

        case rest do
          "&#" <> rest ->
            {character, rest} = character(rest)
            literal(rest, [acc | character])

          "&" <> name ->
            {name, rest} = reference(name)
            literal(rest, [acc, "&", name | ";"])

          rest ->
            error("\"%\" is not possible in the value of an entity.", rest)
        end
    end
  end

  # ---- <!ATTLIST> ----

  defp declare_attributes(text, kind, s) do
    {element, rest} = name(text)
    qualified(element, text)
    attribute_declarations(rest, element, kind, s)
  end

  defp attribute_declarations(text, element, kind, s) do
    case space(text) do
      ">" <> rest ->
        declarations(rest, kind, s)

      _ ->
        {name, rest} = text |> space!() |> name()
        qualified(name, text)
        {type, rest} = rest |> space!() |> type()
        {default, rest, s} = rest |> space!() |> default(type, s)

        attribute_declarations(
          rest,
          element,
          kind,
          add_default(s, element, {name, type, default})
        )
    end
  end

  defp add_default(%{unread: true} = s, _element, _attribute), do: s

  defp add_default(s, element, {name, type, default}) do
    {types, defaults, size} = Map.get(s.defaults, element, {%{}, [], 0})

    cond do
      is_map_key(types, name) ->
        s

      default == nil ->
        put_defaults(s, element, {Map.put(types, name, type), defaults, size})

      true ->
        size = size + byte_size(name) + byte_size(default)
        put_defaults(s, element, {Map.put(types, name, type), [{name, default} | defaults], size})
    end
  end

  defp put_defaults(s, element, attributes),
    do: %{s | defaults: Map.put(s.defaults, element, attributes)}

  defp type("(" <> rest), do: {:tokens, choices(rest, &name_token/1)}

  defp type(text) do
    case name(text) do
      {"CDATA", rest} ->
        {:cdata, rest}

      {"NOTATION", rest} ->
        {:tokens, rest |> space!() |> expect("(") |> choices(&plain_name/1)}

      {name, rest}
      when name in ~w(ID IDREF IDREFS ENTITY ENTITIES NMTOKEN NMTOKENS) ->
        {:tokens, rest}

      _ ->
        error("the type of the attribute is not correct.", text)
    end
  end

  # "a | b | c)".
  defp choices(text, item) do
    {_name, rest} = text |> space() |> item.()

    case space(rest) do
      "|" <> rest -> choices(rest, item)
      rest -> expect(rest, ")")
    end
  end

  defp name_token(text) do
    case name_size(text, 0) do
      0 -> error("a name is missing.", text)
      size -> {nil, binary_part(text, size, byte_size(text) - size)}
    end
  end

  defp default("#REQUIRED" <> rest, _type, s), do: {nil, rest, s}
  defp default("#IMPLIED" <> rest, _type, s), do: {nil, rest, s}
  defp default("#FIXED" <> rest, type, s), do: rest |> space!() |> default_value(type, s)
  defp default(text, type, s), do: default_value(text, type, s)

  defp default_value(text, type, s) do
    {value, rest} = quoted(text)
    {value, s} = value(value, s)
    {if(type == :tokens, do: tokens(value), else: value), rest, s}
  end

  # ---- <!ELEMENT> and <!NOTATION> ----
  #
  # A parser that does not validate only examines their form.

  defp declare_element(text, kind, s) do
    {name, rest} = name(text)
    qualified(name, text)

    rest =
      case space!(rest) do
        "EMPTY" <> rest -> rest
        "ANY" <> rest -> rest
        "(" <> rest -> model(rest)
        rest -> error("the content of the element is not correct.", rest)
      end

    close(rest, kind, s)
  end

  defp model(text) do
    case space(text) do
      "#PCDATA" <> rest -> mixed(space(rest), false)
      rest -> rest |> particles(nil) |> repeat()
    end
  end

  # "(#PCDATA | a | b)*".
  defp mixed("|" <> rest, _names?) do
    {name, rest} = rest |> space() |> name()
    qualified(name, rest)
    mixed(space(rest), true)
  end

  defp mixed(")*" <> rest, _names?), do: rest
  defp mixed(")" <> rest, false), do: rest
  defp mixed(text, _names?), do: error("\")*\" is missing.", text)

  # "(a, (b | c)*, d?)": one group has only one kind of separator.
  defp particles(text, separator) do
    rest =
      case space(text) do
        "(" <> rest ->
          rest |> particles(nil) |> repeat()

        text ->
          {name, rest} = name(text)
          qualified(name, text)
          repeat(rest)
      end

    case space(rest) do
      ")" <> rest -> rest
      <<c, rest::binary>> when c in [?,, ?|] and separator in [nil, c] -> particles(rest, c)
      rest -> error("the content of the element is not correct.", rest)
    end
  end

  defp repeat(<<c, rest::binary>>) when c in [??, ?*, ?+], do: rest
  defp repeat(rest), do: rest

  defp declare_notation(text, kind, s) do
    {_name, rest} = plain_name(text)
    {_public, _system, rest} = rest |> space!() |> external(false)
    close(rest, kind, s)
  end
end
