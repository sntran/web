defmodule Web.Internal.HTML.TreeBuilder do
  @moduledoc false
  # The tree construction stage of the HTML Standard, section 13.2.6, of
  # January 2027: a handler of `Web.Internal.HTML.Tokenizer`. Scripting is
  # disabled, as for a `DOMParser`.
  #
  # `parse/1` returns the children of the document, in the form of
  # `Web.Internal.DOM.Items`, and the quirks mode.
  #
  # A rule can change an element that is open. Such an element has a number, and
  # the document is 0:
  #
  #     {kind, name, namespace, attributes, parent, children}
  #
  # The last child is the first item of `children`, and an element there is its
  # number. When the element closes, it takes the place of its number in the
  # children of its parent, in the form of `Web.Internal.DOM.Items`. The parser
  # then has no large map of nodes, and the garbage collector does not copy it.
  #
  # An element that closes keeps its number in these cases:
  #
  #   * It is not the last child of the element below it in the stack.
  #   * It is the `<head>`: a tag after the `</head>` opens it again.
  #   * `keep` is true: the document has a marker of a patch
  #     (`<?start name="x">`) or a `<selectedcontent>`, and their rules look for
  #     elements. A marker has a number, and the kind `:processing_instruction`
  #     with the data in the place of the attributes.
  #
  # ## The stack of open elements
  #
  # The current node is the first item. An item is:
  #
  #     {id, key, namespace, point, p?, depth}
  #
  #   * `key` is an atom for an HTML element that the Standard names, else the
  #     name in lower case. Thus an atom is always an HTML element.
  #   * `namespace` is the "parser namespace": `:html`, `:svg` or `:math`.
  #   * `point` is `:html` for an HTML integration point, `:text` for a MathML
  #     text integration point, and `:annotation` for another `annotation-xml`.
  #     These elements are also the foreign elements that are "special" and that
  #     are the border of a scope.
  #   * `p?` tells if the stack has a `<p>` in button scope here. Each start tag
  #     of a block asks for it.
  #
  # `open` has the nodes of the current node and of elements below it, in the
  # sequence of the stack. The other nodes with a number are in the map `nodes`.
  # A rule that changes another part of the tree calls `sync/1` first: `open` is
  # then empty.
  #
  # Thus only the last node of `open` can have a child with a number that is not
  # open, and that node goes to `nodes` when it closes. An element in the form of
  # `Web.Internal.DOM.Items` has no number in it.
  #
  # An element deeper than 512 has no children: its content comes after it.
  # Browsers also have such a limit. Without it, a small document with many open
  # elements needs quadratic time.

  @behaviour Web.Internal.HTML.Tokenizer

  alias Web.Internal.DOM.Items
  alias Web.Internal.HTML.{Characters, Tokenizer}

  @limit 512

  # Each tag changes the state, and a change copies it. Thus the fields that
  # change seldom are in `rare`.
  #
  # `pending` is the text in a table, as iodata, or `:newline` when a newline at
  # the start of the next text has no effect.
  defstruct next: 1,
            stack: [],
            open: [],
            keep: false,
            formatting: [],
            mode: :initial,
            frameset_ok: true,
            foster: false,
            pending: nil,
            rare: %{
              nodes: %{0 => {:document, nil, nil, [], nil, []}},
              html: nil,
              head: nil,
              body: nil,
              form: nil,
              quirks: :no,
              original: nil,
              context: nil,
              templates: [],
              markers: [],
              patches: %{},
              selectedcontents: []
            }

  @formatting ~w(a b big code em font i nobr s small strike strong tt u)a
  @headings ~w(h1 h2 h3 h4 h5 h6)a
  @void_in_body ~w(area br embed img keygen wbr)a
  @blocks ~w(address article aside blockquote center details dialog dir div dl fieldset
    figcaption figure footer header hgroup main menu nav ol p search section summary ul)a
  @block_ends ~w(address article aside blockquote button center details dialog dir div dl fieldset
    figcaption figure footer header hgroup listing main menu nav ol pre search section select
    summary ul)a
  @in_head ~w(base basefont bgsound link meta noframes script style template title)a
  @void_in_head ~w(base basefont bgsound link meta)a
  @objects ~w(applet marquee object)a
  @table_parts ~w(caption col colgroup tbody td tfoot th thead tr)a
  @bodies ~w(tbody tfoot thead)a
  @cells ~w(td th)a
  @special ~w(address applet area article aside base basefont bgsound blockquote body br button
    caption center col colgroup dd details dir div dl dt embed fieldset figcaption figure footer
    form frame frameset h1 h2 h3 h4 h5 h6 head header hgroup hr html iframe img input keygen li
    link listing main marquee menu meta nav noembed noframes noscript object ol p param plaintext
    pre script search section select source style summary table tbody td template textarea tfoot th
    thead title tr track ul wbr xmp)a
  @implied ~w(dd dt li optgroup option p rb rp rt rtc)a
  @thorough @implied ++ ~w(caption colgroup tbody td tfoot th thead tr)a
  @scope ~w(applet caption html table td th marquee object select template)a
  @breakout ~w(b big blockquote body br center code dd div dl dt em embed h1 h2 h3 h4 h5 h6 head hr
    i img li listing menu meta nobr ol p pre ruby s small span strong strike sub sup table tt u ul
    var)a

  @names Enum.uniq(
           @special ++
             @formatting ++
             @implied ++
             @breakout ++
             ~w(dialog iframe image math mglyph malignmark ruby selectedcontent svg)a
         )
  @keys Map.new(@names, &{Atom.to_string(&1), {&1, Atom.to_string(&1)}})

  @svg_names ~w(altGlyph altGlyphDef altGlyphItem animateColor animateMotion animateTransform
    clipPath feBlend feColorMatrix feComponentTransfer feComposite feConvolveMatrix
    feDiffuseLighting feDisplacementMap feDistantLight feDropShadow feFlood feFuncA feFuncB
    feFuncG feFuncR feGaussianBlur feImage feMerge feMergeNode feMorphology feOffset fePointLight
    feSpecularLighting feSpotLight feTile feTurbulence foreignObject glyphRef linearGradient
    radialGradient textPath) |> Map.new(&{String.downcase(&1), &1})
  @svg_attributes ~w(attributeName attributeType baseFrequency baseProfile calcMode clipPathUnits
    diffuseConstant edgeMode filterUnits glyphRef gradientTransform gradientUnits kernelMatrix
    kernelUnitLength keyPoints keySplines keyTimes lengthAdjust limitingConeAngle markerHeight
    markerUnits markerWidth maskContentUnits maskUnits numOctaves pathLength patternContentUnits
    patternTransform patternUnits pointsAtX pointsAtY pointsAtZ preserveAlpha preserveAspectRatio
    primitiveUnits refX refY repeatCount repeatDur requiredExtensions requiredFeatures
    specularConstant specularExponent spreadMethod startOffset stdDeviation stitchTiles
    surfaceScale systemLanguage tableValues targetX targetY textLength viewBox viewTarget
    xChannelSelector yChannelSelector zoomAndPan) |> Map.new(&{String.downcase(&1), &1})

  @quirks_ids [
    "-//w3o//dtd w3 html strict 3.0//en//",
    "-/w3c/dtd html 4.0 transitional/en",
    "html"
  ]
  @quirks_prefixes [
    "+//silmaril//dtd html pro v0r11 19970101//",
    "-//as//dtd html 3.0 aswedit + extensions//",
    "-//advasoft ltd//dtd html 3.0 aswedit + extensions//",
    "-//ietf//dtd html 2.0 level 1//",
    "-//ietf//dtd html 2.0 level 2//",
    "-//ietf//dtd html 2.0 strict level 1//",
    "-//ietf//dtd html 2.0 strict level 2//",
    "-//ietf//dtd html 2.0 strict//",
    "-//ietf//dtd html 2.0//",
    "-//ietf//dtd html 2.1e//",
    "-//ietf//dtd html 3.0//",
    "-//ietf//dtd html 3.2 final//",
    "-//ietf//dtd html 3.2//",
    "-//ietf//dtd html 3//",
    "-//ietf//dtd html level 0//",
    "-//ietf//dtd html level 1//",
    "-//ietf//dtd html level 2//",
    "-//ietf//dtd html level 3//",
    "-//ietf//dtd html strict level 0//",
    "-//ietf//dtd html strict level 1//",
    "-//ietf//dtd html strict level 2//",
    "-//ietf//dtd html strict level 3//",
    "-//ietf//dtd html strict//",
    "-//ietf//dtd html//",
    "-//metrius//dtd metrius presentational//",
    "-//microsoft//dtd internet explorer 2.0 html strict//",
    "-//microsoft//dtd internet explorer 2.0 html//",
    "-//microsoft//dtd internet explorer 2.0 tables//",
    "-//microsoft//dtd internet explorer 3.0 html strict//",
    "-//microsoft//dtd internet explorer 3.0 html//",
    "-//microsoft//dtd internet explorer 3.0 tables//",
    "-//netscape comm. corp.//dtd html//",
    "-//netscape comm. corp.//dtd strict html//",
    "-//o'reilly and associates//dtd html 2.0//",
    "-//o'reilly and associates//dtd html extended 1.0//",
    "-//o'reilly and associates//dtd html extended relaxed 1.0//",
    "-//sq//dtd html 2.0 hotmetal + extensions//",
    "-//softquad software//dtd hotmetal pro 6.0::19990601::extensions to html 4.0//",
    "-//softquad//dtd hotmetal pro 4.0::19971010::extensions to html 4.0//",
    "-//spyglass//dtd html 2.0 extended//",
    "-//sun microsystems corp.//dtd hotjava html//",
    "-//sun microsystems corp.//dtd hotjava strict html//",
    "-//w3c//dtd html 3 1995-03-24//",
    "-//w3c//dtd html 3.2 draft//",
    "-//w3c//dtd html 3.2 final//",
    "-//w3c//dtd html 3.2//",
    "-//w3c//dtd html 3.2s draft//",
    "-//w3c//dtd html 4.0 frameset//",
    "-//w3c//dtd html 4.0 transitional//",
    "-//w3c//dtd html experimental 19960712//",
    "-//w3c//dtd html experimental 970421//",
    "-//w3c//dtd w3 html//",
    "-//w3o//dtd w3 html 3.0//",
    "-//webtechs//dtd mozilla html 2.0//",
    "-//webtechs//dtd mozilla html//"
  ]
  @html_401 [
    "-//w3c//dtd html 4.01 frameset//",
    "-//w3c//dtd html 4.01 transitional//"
  ]
  @limited_prefixes [
    "-//w3c//dtd xhtml 1.0 frameset//",
    "-//w3c//dtd xhtml 1.0 transitional//"
  ]

  @ibm "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd"

  @modes %{
    td: :in_cell,
    th: :in_cell,
    tr: :in_row,
    tbody: :in_table_body,
    thead: :in_table_body,
    tfoot: :in_table_body,
    caption: :in_caption,
    colgroup: :in_column_group,
    table: :in_table,
    head: :in_head,
    body: :in_body,
    html: :after_head
  }

  defguardp space?(c) when c in [?\s, ?\n, ?\t, ?\f, ?\r]
  # The HTML rules apply to a text at an integration point.
  defguardp foreign_text?(namespace, point)
            when namespace != :html and point not in [:html, :text]

  # An element that is the border of each scope, except the scope of a table.
  defguardp border?(key, point) when key in @scope or point != nil

  @doc "Parses a document."
  @spec parse(String.t()) :: {children :: [tuple()], quirks :: :no | :limited | :quirks}
  def parse(html) do
    s = __MODULE__ |> Tokenizer.new(%__MODULE__{}) |> Tokenizer.write(html) |> Tokenizer.finish()
    s = sync(eof(s.mode, flush(s)))
    s = s.rare.selectedcontents |> Enum.reverse() |> Enum.reduce(s, &selectedcontent/2)
    {s |> children(0) |> close(s), s.rare.quirks}
  end

  # Changes a field of `rare`.
  defp put(s, key, value), do: %{s | rare: %{s.rare | key => value}}

  # Changes a node with a number.
  defp put_node(s, id, node), do: put(s, :nodes, Map.put(s.rare.nodes, id, node))

  @doc """
  Parses the HTML for the content of an element: "the HTML fragment parsing
  algorithm". `context` has the name, the namespace, and the attributes of the
  element, and the quirks mode of its document. `form` tells if the element is a
  `<form>` or is in one. Returns the nodes as `parse/1`.
  """
  @spec parse_fragment(String.t(), map()) :: [tuple()]
  def parse_fragment(html, %{name: name, namespace: namespace} = context) do
    key = if namespace == :html, do: name |> key() |> elem(0), else: nil
    lower = if namespace == :html, do: name, else: Characters.name(name)
    point = point(namespace, lower, context.attributes)

    # The root has the namespace of the context: the rules for foreign content ask
    # for it.
    s = %__MODULE__{next: 2, stack: [{1, :html, namespace, point, false, 1}]}
    root = {:element, "html", :html, [], 0, []}
    nodes = %{0 => {:document, nil, nil, [], nil, [1]}, 1 => root}
    s = %{s | rare: %{s.rare | nodes: nodes, html: 1, quirks: context.quirks, context: {key}}}
    s = if key == :template, do: put(s, :templates, [:in_template]), else: s

    # No element of the stack has the number 0.
    s = if context.form, do: put(s, :form, 0), else: s

    s =
      __MODULE__
      |> Tokenizer.new(reset(s), first_mode(key, namespace))
      |> Tokenizer.write(html)
      |> Tokenizer.finish()

    s = sync(eof(s.mode, flush(s)))
    s = s.rare.selectedcontents |> Enum.reverse() |> Enum.reduce(s, &selectedcontent/2)
    s |> children(1) |> close(s)
  end

  # No end tag can end the text of the context, and no byte of UTF-8 is 0xFF.
  defp first_mode(key, _namespace) when key in [:title, :textarea], do: {:rcdata, <<0xFF>>}

  defp first_mode(key, _namespace)
       when key in [:style, :xmp, :iframe, :noembed, :noframes, :script, :plaintext],
       do: :plaintext

  defp first_mode(_key, :html), do: :html
  defp first_mode(_key, _namespace), do: :foreign

  defp children(s, id), do: elem(Map.fetch!(s.rare.nodes, id), 5)

  # Puts each element in the place of its number.
  defp close(children, s) do
    Enum.map(children, fn
      id when is_integer(id) -> close_node(Map.fetch!(s.rare.nodes, id), s)
      node -> node
    end)
  end

  defp close_node({:processing_instruction, target, _, data, _, _}, _s),
    do: {:processing_instruction, target, data}

  defp close_node({:element, name, namespace, attributes, _, children}, s),
    do: Items.element(name, namespace, attributes, close(children, s))

  # ---- The tokens ----

  @impl true
  def stop(_stop, _source, s), do: s

  @impl true
  def token({:text, start, stop, kind}, source, s) do
    text = source |> Tokenizer.slice(start, stop - start) |> Characters.text(kind)

    case s do
      %{pending: :newline} -> text |> newline() |> characters(%{s | pending: nil})
      _ -> characters(text, s)
    end
  end

  def token({:comment, _, _, from, to}, source, s) do
    text = source |> Tokenizer.slice(from, to - from) |> Characters.text(:rawtext)
    s = ready(s)
    add(s, place(s), {:comment, text})
  end

  def token({:processing_instruction, start, _, length, from, to}, source, s) do
    target = Tokenizer.slice(source, start + 2, length)
    data = source |> Tokenizer.slice(from, to - from) |> Characters.text(:cdata)
    s = ready(s)
    processing_instruction(target, data, place(s), s)
  end

  def token({:doctype, _, _, name, public, system, force_quirks}, source, s) do
    s = ready(s)

    if s.mode == :initial do
      text = fn part -> part && Tokenizer.slice(source, elem(part, 0), elem(part, 1)) end
      name = Characters.name(text.(name) || "")
      public = public && Characters.text(text.(public), :rawtext)
      system = system && Characters.text(text.(system), :rawtext)
      quirks = if force_quirks, do: :quirks, else: quirks(name, public, system)

      %{s | mode: :before_html}
      |> put(:quirks, quirks)
      |> add({0, nil}, {:doctype, name, public || "", system || ""})
    else
      s
    end
  end

  def token({:markup, _, _}, _source, s), do: s

  @impl true
  def tag({:start_tag, start, _, length, attributes, closing}, source, s) do
    {key, name} = source |> Tokenizer.slice(start + 1, length) |> key()
    tag = {key, name, attributes(attributes, source), closing}

    s = start_tag(tag, ready(s))
    {mode(s.stack, s.mode), s}
  end

  def tag({:end_tag, start, _, length}, source, s) do
    {key, name} = source |> Tokenizer.slice(start + 2, length) |> key()
    s = end_tag(key, name, ready(s))
    {mode(s.stack, s.mode), s}
  end

  # The mode of the tokenizer. Only foreign content has CDATA sections.
  defp mode([{_, _, namespace, _, _, _} | _], _mode) when namespace != :html, do: :foreign

  defp mode([{_, key, _, _, _, _} | _], :text) do
    case key do
      :script -> {:script, "script"}
      key when key in [:textarea, :title] -> {:rcdata, Atom.to_string(key)}
      key -> {:rawtext, Atom.to_string(key)}
    end
  end

  defp mode([{_, :plaintext, _, _, _, _} | _], _mode), do: :plaintext
  defp mode(_stack, _mode), do: :html

  # Most tags have their name in lower case.
  defp key(part) do
    case @keys do
      %{^part => key} -> key
      _ -> part |> Characters.name() |> then(&Map.get(@keys, &1, {&1, &1}))
    end
  end

  # The Standard drops an attribute whose name came before.
  defp attributes([], _source), do: []
  defp attributes([attribute], source), do: [attribute(attribute, source)]

  defp attributes([_, _, _, _, _, _, _, _ | _] = attributes, source),
    do: attributes |> Enum.map(&attribute(&1, source)) |> Enum.uniq_by(&elem(&1, 0))

  defp attributes(attributes, source), do: unique(attributes, source, [])

  # For some attributes, a search in a list is faster than a map.
  defp unique([attribute | rest], source, attributes) do
    {name, _} = attribute = attribute(attribute, source)

    if :lists.keymember(name, 1, attributes),
      do: unique(rest, source, attributes),
      else: unique(rest, source, [attribute | attributes])
  end

  defp unique([], _source, attributes), do: :lists.reverse(attributes)

  defp attribute({name, length, value, size}, source) do
    value = if value, do: source |> Tokenizer.slice(value, size) |> Characters.text(:attribute)
    {source |> Tokenizer.slice(name, length) |> Characters.name(), value || ""}
  end

  # Each token that is not a text ends the text in a table.
  defp ready(%{pending: nil} = s), do: s
  defp ready(s), do: flush(s)

  defp flush(%{pending: pending} = s) when pending in [nil, :newline], do: %{s | pending: nil}

  defp flush(%{pending: pending} = s) do
    text = IO.iodata_to_binary(pending)
    s = %{s | pending: nil}
    if spaces?(text), do: insert_text(text, s), else: foster(s, &body_text(text, &1))
  end

  # The place of a comment and of a processing instruction.
  defp place(%{stack: [{id, _, namespace, _, _, _} = top | _]} = s) when namespace != :html,
    do: if(is_map_key(s.rare.patches, id), do: appropriate(s, top), else: :current)

  defp place(%{mode: mode})
       when mode in [:initial, :before_html, :after_after_body, :after_after_frameset],
       do: {0, nil}

  defp place(%{mode: :after_body} = s), do: {s.rare.html, nil}
  defp place(s), do: appropriate(s)

  # ---- Texts ----

  defp characters("", s), do: s
  defp characters(text, %{mode: :text} = s), do: insert_text(text, s)

  defp characters(text, %{stack: [{_, _, namespace, point, _, _} | _]} = s)
       when foreign_text?(namespace, point) do
    ok = s.frameset_ok and text |> drop_null() |> spaces?()
    text |> String.replace("\0", "\uFFFD") |> insert_text(%{s | frameset_ok: ok})
  end

  defp characters(text, s), do: text(s.mode, text, s)

  defp text(mode, text, s) when mode in [:in_body, :in_cell, :in_caption, :in_template],
    do: body_text(text, s)

  defp text(mode, text, s) when mode in [:in_table, :in_table_body, :in_row] do
    case s.stack do
      [{_, key, _, _, _, _} | _] when key in [:table, :tbody, :template, :tfoot, :thead, :tr] ->
        %{s | pending: [s.pending || "", drop_null(text)]}

      _ ->
        foster(s, &body_text(text, &1))
    end
  end

  defp text(mode, text, s) when mode in [:initial, :before_html, :before_head] do
    case split(text, 0) do
      {_, ""} -> s
      {_, text} -> s |> leave() |> then(&text(&1.mode, text, &1))
    end
  end

  defp text(mode, text, s) when mode in [:in_head, :in_head_noscript, :after_head] do
    {spaces, text} = split(text, 0)
    s = insert_text(spaces, s)
    if text == "", do: s, else: s |> leave() |> then(&text(&1.mode, text, &1))
  end

  defp text(:in_column_group, text, %{stack: [{_, :colgroup, _, _, _, _} | _]} = s) do
    {spaces, text} = split(text, 0)
    s = insert_text(spaces, s)
    if text == "", do: s, else: text(:in_table, text, %{pop(s) | mode: :in_table})
  end

  defp text(mode, text, s) when mode in [:in_column_group, :in_frameset, :after_frameset],
    do: text |> only_spaces() |> insert_text(s)

  defp text(:after_after_frameset, text, s), do: text |> only_spaces() |> body_text(s)

  # After the body.
  defp text(_mode, text, s),
    do: if(spaces?(text), do: body_text(text, s), else: body_text(text, %{s | mode: :in_body}))

  defp body_text(text, s) do
    case drop_null(text) do
      "" ->
        s

      text ->
        s = insert_text(text, reconstruct(s))
        if s.frameset_ok and not spaces?(text), do: %{s | frameset_ok: false}, else: s
    end
  end

  # Most texts have no U+0000.
  defp drop_null(text) do
    if null?(text), do: String.replace(text, "\0", ""), else: text
  end

  defp null?(<<a, b, c, d, rest::binary>>) when a != 0 and b != 0 and c != 0 and d != 0,
    do: null?(rest)

  defp null?(<<0, _::binary>>), do: true
  defp null?(<<_, rest::binary>>), do: null?(rest)
  defp null?(<<>>), do: false

  defp insert_text("", s), do: s

  defp insert_text(text, s) do
    case appropriate(s) do
      :current ->
        %{open: [{a, b, c, d, e, children} | open]} = s = load(s)
        %{s | open: [{a, b, c, d, e, join(children, text)} | open]}

      {parent, before} ->
        s = sync(s)
        {a, b, c, d, e, children} = Map.fetch!(s.rare.nodes, parent)
        {newer, children} = split_children(children, before)
        children = newer ++ join(children, text)
        put_node(s, parent, {a, b, c, d, e, children})
    end
  end

  # The children after the place, and the children before it. The last child is
  # the first one.
  defp split_children(children, nil), do: {[], children}

  defp split_children(children, before) do
    {newer, [^before | older]} = Enum.split_while(children, &(&1 != before))
    {newer ++ [before], older}
  end

  defp join([{:text, old} | children], text), do: [{:text, old <> text} | children]
  defp join(children, text), do: [{:text, text} | children]

  defp newline("\n" <> text), do: text
  defp newline(text), do: text

  defp spaces?(<<c, rest::binary>>) when space?(c), do: spaces?(rest)
  defp spaces?(rest), do: rest == ""

  # The white space at the start of a text, and the rest.
  defp split(text, size) do
    case text do
      <<_::binary-size(^size), c, _::binary>> when space?(c) -> split(text, size + 1)
      <<spaces::binary-size(^size), rest::binary>> -> {spaces, rest}
    end
  end

  defp only_spaces(text), do: for(<<c <- text>>, space?(c), into: "", do: <<c>>)

  # ---- The tree ----

  # A place is `:current`, the end of the current node, or `{parent, before}`:
  # `before` is the child that comes after the new node, or `nil`.

  # Adds a child.
  defp add(s, :current, child) do
    %{open: [{a, b, c, d, e, children} | open]} = s = load(s)
    %{s | open: [{a, b, c, d, e, [child | children]} | open]}
  end

  defp add(s, {parent, before}, child) do
    s = sync(s)
    {a, b, c, d, e, children} = Map.fetch!(s.rare.nodes, parent)
    {newer, older} = split_children(children, before)
    put_node(s, parent, {a, b, c, d, e, newer ++ [child | older]})
  end

  # Puts the nodes of the open elements in `nodes`.
  defp sync(%{open: []} = s), do: s

  defp sync(s) do
    nodes =
      s.stack
      |> Enum.zip(s.open)
      |> Enum.reduce(s.rare.nodes, fn {entry, node}, nodes ->
        Map.put(nodes, elem(entry, 0), node)
      end)

    put(%{s | open: []}, :nodes, nodes)
  end

  # Gets the current node in `open`.
  defp load(%{open: [_ | _]} = s), do: s

  defp load(%{stack: [{id, _, _, _, _, _} | _]} = s),
    do: %{s | open: [Map.fetch!(s.rare.nodes, id)]}

  # The number of the parent at a place.
  defp parent_at(:current, %{stack: [{id, _, _, _, _, _} | _]}), do: id
  defp parent_at({parent, _}, _s), do: parent

  # Makes an element with no child, and adds it to the tree. Returns its number.
  defp create(s, place, name, namespace, attributes) do
    id = s.next
    element = {:element, name, namespace, attributes, parent_at(place, s), []}
    {id, %{s | next: id + 1} |> put_node(id, element) |> add(place, id)}
  end

  # Makes an element at the appropriate place, and makes it the current node.
  defp create_open(s, name, namespace, attributes, {key, parser_namespace, point}) do
    id = s.next
    place = appropriate(s)
    element = {:element, name, namespace, attributes, parent_at(place, s), []}
    entry = entry({id, key, parser_namespace, point}, s.stack)

    case {place, s.open} do
      {:current, [{a, b, c, d, e, children} | open]} ->
        open = [element, {a, b, c, d, e, [id | children]} | open]
        %{s | next: id + 1, stack: [entry | s.stack], open: open}

      _ ->
        # With no open node, the other nodes of the stack are in `nodes`.
        s = add(%{s | next: id + 1}, place, id)
        %{s | stack: [entry | s.stack], open: [element | s.open]}
    end
  end

  # An element with no parent.
  defp create(s, name, namespace, attributes) do
    element = {:element, name, namespace, attributes, nil, []}
    {s.next, put_node(%{s | next: s.next + 1}, s.next, element)}
  end

  defp parent(s, id), do: elem(Map.fetch!(s.rare.nodes, id), 4)

  defp parent(s, id, parent),
    do: put_node(s, id, put_elem(Map.fetch!(s.rare.nodes, id), 4, parent))

  defp remove(s, id) do
    case parent(s, id) do
      nil ->
        s

      parent ->
        nodes = Map.update!(s.rare.nodes, parent, &put_elem(&1, 5, List.delete(elem(&1, 5), id)))
        s |> put(:nodes, nodes) |> parent(id, nil)
    end
  end

  defp move(s, id, {parent, _} = place),
    do: s |> remove(id) |> add(place, id) |> parent(id, parent)

  # "The appropriate place for inserting a node."
  defp appropriate(%{stack: [{id, _, _, _, _, _} = top | _]} = s),
    do:
      if(s.foster or (s.keep and is_map_key(s.rare.patches, id)),
        do: appropriate(s, top),
        else: :current
      )

  defp appropriate(%{foster: true} = s, {_, key, _, _, _, _})
       when key in [:table, :tbody, :tfoot, :thead, :tr] do
    # A table always has a parent: only a script can remove it. A fragment can have
    # no table: the root is then the place.
    case Enum.find(s.stack, &(elem(&1, 1) in [:table, :template])) do
      {_, :template, _, _, _, _} = entry -> appropriate(s, entry)
      {id, _, _, _, _, _} -> {parent(sync(s), id), id}
      nil -> {1, nil}
    end
  end

  defp appropriate(s, {id, :template, _, _, _, _}) do
    case s.rare.patches do
      %{^id => {parent, _start, stop}} ->
        {parent, if(stop && parent(sync(s), stop) == parent, do: stop)}

      _ ->
        {id, nil}
    end
  end

  defp appropriate(_s, {id, _, _, _, _, _}), do: {id, nil}

  defp foster(s, rules), do: %{rules.(%{s | foster: true}) | foster: false}

  # ---- The stack of open elements ----

  # Inserts an HTML element, and makes it the current node.
  defp open(s, {key, name, attributes, _}),
    do: create_open(s, name, :html, attributes, {key, :html, nil})

  defp open(s, key) when is_atom(key), do: open(s, {key, Atom.to_string(key), [], false})

  # As `open/2`, with the limit of the depth.
  defp nest(s, tag), do: if(deep?(s), do: void(s, tag), else: open(s, tag))

  defp deep?(%{stack: [{_, _, _, _, _, depth} | _]}), do: depth >= @limit

  defp void(s, {_, name, attributes, _}),
    do: add(s, appropriate(s), Items.element(name, :html, attributes, []))

  # Pushes an element whose node is in `nodes`.
  defp push(s, entry) do
    s = sync(s)
    %{s | stack: [entry(entry, s.stack) | s.stack]}
  end

  defp entry({id, key, namespace, point}, []), do: {id, key, namespace, point, false, 1}

  defp entry({id, key, namespace, point}, [{_, _, _, _, p, depth} | _]) do
    p =
      cond do
        key == :p -> true
        key == :button or border?(key, point) -> false
        true -> p
      end

    {id, key, namespace, point, p, depth + 1}
  end

  defp pop(%{stack: [_ | stack], open: []} = s), do: %{s | stack: stack}

  defp pop(%{stack: [{id, key, _, _, _, _} | stack], open: [node | open]} = s) do
    {_, name, namespace, attributes, _, children} = node

    case open do
      [{a, b, c, d, e, [^id | siblings]} | open] when key != :head and not s.keep ->
        element = Items.element(name, namespace, attributes, children)
        %{s | stack: stack, open: [{a, b, c, d, e, [element | siblings]} | open]}

      _ ->
        put_node(%{s | stack: stack, open: open}, id, node)
    end
  end

  # Pops the elements up to the first one with a key of the list.
  defp pop_until(%{stack: [{_, key, _, _, _, _} | _]} = s, keys),
    do: if(key in keys, do: pop(s), else: s |> pop() |> pop_until(keys))

  # Pops the elements up to the one with this number.
  defp pop_through(%{stack: [{id, _, _, _, _, _} | _]} = s, id), do: pop(s)
  defp pop_through(s, id), do: s |> pop() |> pop_through(id)

  # Pops the elements before the first one with a key of the list.
  defp clear_to(%{stack: [{_, key, _, _, _, _} | _]} = s, keys),
    do: if(key in keys, do: s, else: s |> pop() |> clear_to(keys))

  # Removes an element from the stack. It can be at each place, or absent.
  defp drop(%{stack: [{id, _, _, _, _, _} | _]} = s, id), do: pop(s)

  defp drop(s, id) do
    s = sync(s)
    %{s | stack: List.keydelete(s.stack, id, 0)}
  end

  defp current?(%{stack: [{_, key, _, _, _, _} | _]}, keys), do: key in keys

  defp imply(%{stack: [{_, key, _, _, _, _} | _]} = s, except)
       when key in @implied and key != except,
       do: s |> pop() |> imply(except)

  defp imply(s, _except), do: s

  defp imply_thoroughly(%{stack: [{_, key, _, _, _, _} | _]} = s) when key in @thorough,
    do: s |> pop() |> imply_thoroughly()

  defp imply_thoroughly(s), do: s

  defp scope?([{_, key, _, point, _, _} | stack], keys),
    do: key in keys or (not border?(key, point) and scope?(stack, keys))

  defp list_scope?([{_, :li, _, _, _, _} | _]), do: true
  defp list_scope?([{_, key, _, _, _, _} | _]) when key in [:ol, :ul], do: false

  defp list_scope?([{_, key, _, point, _, _} | stack]),
    do: not border?(key, point) and list_scope?(stack)

  defp table_scope?([{_, key, _, _, _, _} | stack], keys),
    do: key in keys or (key not in [:html, :table, :template] and table_scope?(stack, keys))

  # Tells if the element with this number is in scope.
  defp id_scope?([{id, _, _, _, _, _} | _], id), do: true

  defp id_scope?([{_, key, _, point, _, _} | stack], id),
    do: not border?(key, point) and id_scope?(stack, id)

  defp close_p(%{stack: [{_, _, _, _, true, _} | _]} = s), do: s |> imply(:p) |> pop_until([:p])
  defp close_p(s), do: s

  defp special?(key, point), do: key in @special or point != nil

  # ---- The list of active formatting elements ----
  #
  # The last item is the first one. An item is `{id, key, name, attributes}` or
  # `:marker`.

  defp open_formatting(s, {key, name, attributes, _} = tag) do
    if deep?(s) do
      void(s, tag)
    else
      %{stack: [{id, _, _, _, _, _} | _]} = s = open(s, tag)
      %{s | formatting: [{id, key, name, attributes} | ark(s.formatting, key, attributes)]}
    end
  end

  # Keeps three equal elements or fewer after the last marker.
  defp ark(formatting, key, attributes) do
    equal =
      for {id, ^key, _, other} <- Enum.take_while(formatting, &(&1 != :marker)),
          other == attributes or Enum.sort(other) == Enum.sort(attributes),
          do: id

    case equal do
      [_, _, _ | _] -> List.keydelete(formatting, List.last(equal), 0)
      _ -> formatting
    end
  end

  defp reconstruct(%{formatting: [{id, _, _, _} | _], stack: [{id, _, _, _, _, _} | _]} = s),
    do: s

  defp reconstruct(%{formatting: [{id, _, _, _} | _], stack: stack} = s) do
    if List.keymember?(stack, id, 0) or deep?(s), do: s, else: reopen(s)
  end

  defp reconstruct(s), do: s

  defp reopen(%{stack: stack} = s) do
    {closed, rest} =
      Enum.split_while(s.formatting, fn item ->
        item != :marker and not List.keymember?(stack, elem(item, 0), 0)
      end)

    closed
    |> Enum.reverse()
    |> Enum.reduce(%{s | formatting: rest}, fn {_, key, name, attributes}, s ->
      %{stack: [{id, _, _, _, _, _} | _]} = s = open(s, {key, name, attributes, false})
      %{s | formatting: [{id, key, name, attributes} | s.formatting]}
    end)
  end

  defp marker(s), do: %{s | formatting: [:marker | s.formatting]}

  defp clear_formatting(s) do
    [:marker | formatting] = Enum.drop_while(s.formatting, &(&1 != :marker))
    %{s | formatting: formatting}
  end

  # ---- The adoption agency algorithm ----

  # Most end tags close the current node, and it is the last item of the list.
  defp adopt(
         %{stack: [{id, key, _, _, _, _} | _], formatting: [{id, _, _, _} | rest]} = s,
         key,
         _
       ),
       do: pop(%{s | formatting: rest})

  defp adopt(%{stack: [{id, key, _, _, _, _} | _]} = s, key, name) do
    if List.keymember?(s.formatting, id, 0), do: adopt(s, key, name, 8), else: pop(s)
  end

  defp adopt(s, key, name), do: adopt(s, key, name, 8)

  defp adopt(s, _key, _name, 0), do: s

  defp adopt(s, key, name, count) do
    case s.formatting |> Enum.take_while(&(&1 != :marker)) |> List.keyfind(key, 1) do
      nil -> any_end_tag(key, name, s)
      {id, _, _, _} = element -> adopt_element(s, element, List.keymember?(s.stack, id, 0), count)
    end
  end

  defp adopt_element(s, {id, _, _, _}, false, _count),
    do: %{s | formatting: List.keydelete(s.formatting, id, 0)}

  defp adopt_element(s, {id, key, name, attributes} = element, true, count) do
    {upper, [_ | rest]} = Enum.split_while(s.stack, &(elem(&1, 0) != id))

    cond do
      not id_scope?(s.stack, id) ->
        s

      furthest = upper |> Enum.reverse() |> Enum.find(&special?(elem(&1, 1), elem(&1, 3))) ->
        {block, _, _, _, p, depth} = furthest
        {above, [_ | between]} = Enum.split_while(upper, &(&1 != furthest))
        s = sync(s)
        loop = %{last: block, bookmark: id, between: []}
        {loop, s} = Enum.reduce(Enum.with_index(between, 1), {loop, s}, &adopt_between/2)
        s = move(s, loop.last, appropriate(s, hd(rest)))
        {new, s} = adopt_children(s, block, element)

        # The new element goes to the place of the bookmark.
        formatting = List.keyreplace(s.formatting, id, 0, {new, key, name, attributes})

        formatting =
          if loop.bookmark == id do
            formatting
          else
            item = List.keyfind(formatting, new, 0)
            formatting |> List.delete(item) |> insert_before(loop.bookmark, item)
          end

        new = {new, key, :html, nil, p, depth}
        stack = above ++ [new, furthest | Enum.reverse(loop.between, rest)]
        adopt(%{s | formatting: formatting, stack: stack}, key, name, count - 1)

      true ->
        s = pop_through(s, id)
        %{s | formatting: List.keydelete(s.formatting, id, 0)}
    end
  end

  # An element between the furthest block and the formatting element: the
  # inner loop of the algorithm.
  defp adopt_between({{id, key, _, _, p, depth}, count}, {loop, s}) do
    case List.keyfind(s.formatting, id, 0) do
      nil ->
        {loop, s}

      _ when count > 3 ->
        {loop, %{s | formatting: List.keydelete(s.formatting, id, 0)}}

      {_, _, name, attributes} ->
        {new, s} = create(s, name, :html, attributes)
        item = {new, key, name, attributes}

        s =
          move(
            %{s | formatting: List.keyreplace(s.formatting, id, 0, item)},
            loop.last,
            {new, nil}
          )

        # The bookmark moves one time, after the first new element.
        bookmark = if loop.between == [], do: new, else: loop.bookmark
        entry = {new, key, :html, nil, p, depth}
        {%{loop | last: new, bookmark: bookmark, between: [entry | loop.between]}, s}
    end
  end

  # Puts all children of the block in a new element, the only child of the
  # block.
  defp adopt_children(s, block, {_, _, name, attributes}) do
    {new, s} = create(s, name, :html, attributes)
    {a, b, c, d, e, children} = Map.fetch!(s.rare.nodes, block)
    nodes = Map.put(s.rare.nodes, block, {a, b, c, d, e, [new]})
    nodes = Map.put(nodes, new, {:element, name, :html, attributes, block, children})

    {new,
     children
     |> Enum.filter(&is_integer/1)
     |> Enum.reduce(put(s, :nodes, nodes), &parent(&2, &1, new))}
  end

  defp insert_before([{id, _, _, _} | _] = items, id, item), do: [item | items]
  defp insert_before([first | items], id, item), do: [first | insert_before(items, id, item)]

  # ---- 13.2.6: the dispatcher ----

  defp start_tag({key, _, _, _} = tag, %{stack: [{_, _, namespace, point, _, _} | _]} = s)
       when namespace != :html and point != :html and
              not (point == :text and key not in [:mglyph, :malignmark]) and
              not (point == :annotation and key == :svg),
       do: foreign_start(key, tag, s)

  defp start_tag({key, _, _, _} = tag, s), do: start(s.mode, key, tag, s)

  defp end_tag(key, name, %{stack: [{_, _, namespace, _, _, _} | _]} = s) when namespace != :html,
    do: foreign_end(key, name, s)

  defp end_tag(key, name, s), do: finish(s.mode, key, name, s)

  # What "anything else" does in the modes before the body: it makes the
  # element that the document does not have.
  defp leave(%{mode: :initial} = s), do: put(%{s | mode: :before_html}, :quirks, :quirks)
  defp leave(%{mode: :before_html} = s), do: open_html(s, [])

  defp leave(%{mode: :before_head} = s), do: open_head(s, {:head, "head", [], false})
  defp leave(%{mode: :in_head} = s), do: %{pop(s) | mode: :after_head}
  defp leave(%{mode: :in_head_noscript} = s), do: %{pop(s) | mode: :in_head}

  defp leave(%{mode: :after_head} = s),
    do: %{open_body(s, {:body, "body", [], false}) | frameset_ok: true}

  defp open_html(s, attributes) do
    {id, s} = create(s, {0, nil}, "html", :html, attributes)
    push(put(%{s | mode: :before_head}, :html, id), {id, :html, :html, nil})
  end

  defp open_head(s, tag) do
    %{stack: [{id, _, _, _, _, _} | _]} = s = open(s, tag)
    put(%{s | mode: :in_head}, :head, id)
  end

  defp open_body(s, tag) do
    %{stack: [{id, _, _, _, _, _} | _]} = s = open(s, tag)
    put(%{s | mode: :in_body}, :body, id)
  end

  # ---- Start tags ----

  defp start(:initial, key, tag, s), do: start(:before_html, key, tag, leave(s))

  defp start(:before_html, :html, {_, _, attributes, _}, s), do: open_html(s, attributes)

  defp start(mode, :html, tag, s) when mode not in [:before_html, :in_template],
    do: body_start(:html, tag, s)

  defp start(:before_head, :head, tag, s), do: open_head(s, tag)

  defp start(mode, key, tag, s) when mode in [:before_html, :before_head],
    do: s |> leave() |> then(&start(&1.mode, key, tag, &1))

  defp start(:in_head, :head, _tag, s), do: s

  defp start(:in_head, :noscript, tag, s), do: %{open(s, tag) | mode: :in_head_noscript}

  defp start(:in_head, key, tag, s) when key in @in_head, do: head_start(key, tag, s)

  defp start(:in_head_noscript, key, _tag, s) when key in [:head, :noscript], do: s

  defp start(:in_head_noscript, key, tag, s)
       when key in [:basefont, :bgsound, :link, :meta, :noframes, :style],
       do: head_start(key, tag, s)

  defp start(:after_head, :head, _tag, s), do: s

  defp start(:after_head, :body, tag, s), do: %{open_body(s, tag) | frameset_ok: false}

  defp start(:after_head, :frameset, tag, s), do: %{open(s, tag) | mode: :in_frameset}

  defp start(:after_head, key, tag, s) when key in @in_head do
    key |> head_start(tag, push(s, {s.rare.head, :head, :html, nil})) |> drop(s.rare.head)
  end

  defp start(mode, key, tag, s) when mode in [:in_head, :in_head_noscript, :after_head],
    do: s |> leave() |> then(&start(&1.mode, key, tag, &1))

  defp start(:in_body, key, tag, s), do: body_start(key, tag, s)
  defp start(:in_table, key, tag, s), do: table_start(key, tag, s)

  defp start(:in_caption, key, tag, s) when key in @table_parts do
    if table_scope?(s.stack, [:caption]),
      do: start(:in_table, key, tag, close_caption(s)),
      else: s
  end

  defp start(:in_caption, key, tag, s), do: body_start(key, tag, s)

  defp start(:in_column_group, :col, tag, s), do: void(s, tag)
  defp start(:in_column_group, :template, tag, s), do: head_start(:template, tag, s)

  defp start(:in_column_group, key, tag, s) do
    if current?(s, [:colgroup]),
      do: start(:in_table, key, tag, %{pop(s) | mode: :in_table}),
      else: s
  end

  defp start(:in_table_body, :tr, tag, s),
    do: %{(s |> clear_to([:html, :template | @bodies]) |> open(tag)) | mode: :in_row}

  defp start(:in_table_body, key, tag, s) when key in @cells do
    s = s |> clear_to([:html, :template | @bodies]) |> open(:tr)
    start(:in_row, key, tag, %{s | mode: :in_row})
  end

  defp start(:in_table_body, key, tag, s) when key in @table_parts do
    if table_scope?(s.stack, @bodies),
      do: start(:in_table, key, tag, close_table_body(s)),
      else: s
  end

  defp start(:in_row, key, tag, s) when key in @cells,
    do: marker(%{(s |> clear_to([:html, :template, :tr]) |> open(tag)) | mode: :in_cell})

  defp start(:in_row, key, tag, s) when key in @table_parts do
    if table_scope?(s.stack, [:tr]), do: start(:in_table_body, key, tag, close_row(s)), else: s
  end

  defp start(mode, key, tag, s) when mode in [:in_table_body, :in_row],
    do: table_start(key, tag, s)

  defp start(:in_cell, key, tag, s) when key in @table_parts,
    do: start(:in_row, key, tag, close_cell(s))

  defp start(:in_cell, key, tag, s), do: body_start(key, tag, s)

  defp start(:in_template, key, tag, s) when key in @in_head, do: head_start(key, tag, s)

  defp start(:in_template, key, tag, s) do
    mode =
      cond do
        key == :col -> :in_column_group
        key == :tr -> :in_table_body
        key in @cells -> :in_row
        key in @table_parts -> :in_table
        true -> :in_body
      end

    start(mode, key, tag, put(%{s | mode: mode}, :templates, [mode | tl(s.rare.templates)]))
  end

  defp start(:in_frameset, :frameset, tag, s), do: open(s, tag)
  defp start(:in_frameset, :frame, tag, s), do: void(s, tag)

  defp start(mode, key, tag, s)
       when mode in [:in_frameset, :after_frameset, :after_after_frameset],
       do: if(key == :noframes, do: head_start(key, tag, s), else: s)

  defp start(mode, key, tag, s) when mode in [:after_body, :after_after_body],
    do: body_start(key, tag, %{s | mode: :in_body})

  # ---- 13.2.6.4.4: start tags "in head" ----

  defp head_start(key, tag, s) when key in @void_in_head, do: void(s, tag)
  defp head_start(:title, tag, s), do: raw(s, tag)
  defp head_start(:script, tag, s), do: raw(s, tag)

  defp head_start(:template, {_, name, attributes, _}, s) do
    place = appropriate(s)
    s = %{marker(s) | frameset_ok: false}

    case patch(s, place, List.keyfind(attributes, "for", 0)) do
      nil ->
        s = create_open(s, name, :html, attributes, {:template, :html, nil})
        put(%{s | mode: :in_template}, :templates, [:in_template | s.rare.templates])

      {namespace, patch, s} ->
        {id, s} = create(s, name, :html, attributes)
        s |> put(:patches, Map.put(s.rare.patches, id, patch)) |> template(id, namespace)
    end
  end

  # `<style>` and `<noframes>`.
  defp head_start(_key, tag, s), do: raw(s, tag)

  # An element with text only.
  defp raw(s, tag), do: put(%{open(s, tag) | mode: :text}, :original, s.mode)

  defp template(s, id, namespace) do
    mode = if namespace == :html, do: :in_template, else: :in_body
    s = put(%{s | mode: mode}, :templates, [mode | s.rare.templates])
    push(s, {id, :template, namespace, nil})
  end

  # ---- 13.2.6.4.7: start tags "in body" ----

  defp body_start(:html, {_, _, attributes, _}, s),
    do: if(s.rare.templates == [], do: merge(s, s.rare.html, attributes), else: s)

  defp body_start(key, tag, s) when key in @in_head, do: head_start(key, tag, s)

  defp body_start(:body, {_, _, attributes, _}, s) do
    if s.rare.body && s.rare.templates == [],
      do: merge(%{s | frameset_ok: false}, s.rare.body, attributes),
      else: s
  end

  defp body_start(:frameset, tag, s) do
    if s.rare.body && s.frameset_ok do
      s = s |> sync() |> remove(s.rare.body) |> clear_to([:html])
      put(%{open(s, tag) | mode: :in_frameset}, :body, nil)
    else
      s
    end
  end

  defp body_start(key, tag, s) when key in @blocks, do: s |> close_p() |> nest(tag)

  defp body_start(key, tag, s) when key in @headings do
    s = close_p(s)
    s = if current?(s, @headings), do: pop(s), else: s
    nest(s, tag)
  end

  defp body_start(key, tag, s) when key in [:pre, :listing],
    do: %{(s |> close_p() |> nest(tag)) | pending: :newline, frameset_ok: false}

  defp body_start(:form, tag, s) do
    cond do
      s.rare.templates != [] -> s |> close_p() |> nest(tag)
      s.rare.form -> s
      true -> s |> close_p() |> open(tag) |> then(&put(&1, :form, &1.stack |> hd() |> elem(0)))
    end
  end

  defp body_start(:li, tag, s),
    do: %{s | frameset_ok: false} |> close_item(s.stack, [:li]) |> close_p() |> nest(tag)

  defp body_start(key, tag, s) when key in [:dd, :dt],
    do: %{s | frameset_ok: false} |> close_item(s.stack, [:dd, :dt]) |> close_p() |> nest(tag)

  defp body_start(:plaintext, tag, s), do: s |> close_p() |> open(tag)

  defp body_start(:button, tag, s) do
    s = if scope?(s.stack, [:button]), do: s |> imply(nil) |> pop_until([:button]), else: s
    %{(s |> reconstruct() |> nest(tag)) | frameset_ok: false}
  end

  defp body_start(:a, tag, s) do
    case s.formatting |> Enum.take_while(&(&1 != :marker)) |> List.keyfind(:a, 1) do
      nil ->
        s

      {id, _, _, _} ->
        s = adopt(s, :a, "a")
        s = %{s | formatting: List.keydelete(s.formatting, id, 0)}
        if List.keymember?(s.stack, id, 0), do: drop(s, id), else: s
    end
    |> reconstruct()
    |> open_formatting(tag)
  end

  defp body_start(:nobr, tag, s) do
    s = reconstruct(s)
    s = if scope?(s.stack, [:nobr]), do: s |> adopt(:nobr, "nobr") |> reconstruct(), else: s
    open_formatting(s, tag)
  end

  defp body_start(key, tag, s) when key in @formatting,
    do: s |> reconstruct() |> open_formatting(tag)

  defp body_start(key, tag, s) when key in @objects,
    do: marker(%{(s |> reconstruct() |> open(tag)) | frameset_ok: false})

  defp body_start(:table, tag, s) do
    s = if s.rare.quirks == :quirks, do: s, else: close_p(s)
    %{open(s, tag) | frameset_ok: false, mode: :in_table}
  end

  defp body_start(key, tag, s) when key in @void_in_body,
    do: %{(s |> reconstruct() |> void(tag)) | frameset_ok: false}

  # These two end a `<select>`, and the element of a fragment cannot end.
  defp body_start(key, _tag, %{rare: %{context: {:select}}} = s) when key in [:input, :select],
    do: s

  defp body_start(:input, tag, s) do
    s = if scope?(s.stack, [:select]), do: pop_until(s, [:select]), else: s
    s = s |> reconstruct() |> void(tag)
    if hidden?(tag), do: s, else: %{s | frameset_ok: false}
  end

  defp body_start(key, tag, s) when key in [:param, :source, :track], do: void(s, tag)

  defp body_start(:hr, tag, s) do
    s = close_p(s)
    s = if scope?(s.stack, [:select]), do: imply(s, nil), else: s
    %{void(s, tag) | frameset_ok: false}
  end

  defp body_start(:image, {_, _, attributes, closing}, s),
    do: body_start(:img, {:img, "img", attributes, closing}, s)

  defp body_start(:textarea, tag, s),
    do: %{raw(s, tag) | pending: :newline, frameset_ok: false}

  defp body_start(:xmp, tag, s),
    do: %{(s |> close_p() |> reconstruct() |> raw(tag)) | frameset_ok: false}

  defp body_start(:iframe, tag, s),
    do: %{raw(s, tag) | frameset_ok: false}

  defp body_start(:noembed, tag, s), do: raw(s, tag)

  defp body_start(:select, tag, s) do
    if scope?(s.stack, [:select]),
      do: pop_until(s, [:select]),
      else: %{(s |> reconstruct() |> open(tag)) | frameset_ok: false}
  end

  defp body_start(key, tag, s) when key in [:option, :optgroup] do
    s =
      cond do
        scope?(s.stack, [:select]) -> imply(s, if(key == :option, do: :optgroup))
        current?(s, [:option]) -> pop(s)
        true -> s
      end

    s |> reconstruct() |> nest(tag)
  end

  defp body_start(key, tag, s) when key in [:rb, :rtc],
    do: s |> imply_in_ruby(nil) |> nest(tag)

  defp body_start(key, tag, s) when key in [:rp, :rt],
    do: s |> imply_in_ruby(:rtc) |> nest(tag)

  defp body_start(key, tag, s) when key in [:math, :svg],
    do: s |> reconstruct() |> open_foreign(tag, key)

  defp body_start(:selectedcontent, tag, s) do
    s = reconstruct(s)

    if deep?(s),
      do: void(s, tag),
      else:
        %{s | keep: true}
        |> put(:selectedcontents, [s.next | s.rare.selectedcontents])
        |> open(tag)
  end

  defp body_start(key, _tag, s) when key in @table_parts or key in [:frame, :head], do: s
  defp body_start(_key, tag, s), do: s |> reconstruct() |> nest(tag)

  # Adds the attributes that the element does not have.
  defp merge(s, id, attributes) do
    s = sync(s)

    nodes =
      Map.update!(s.rare.nodes, id, fn {a, b, c, old, e, f} ->
        new = Enum.reject(attributes, &List.keymember?(old, elem(&1, 0), 0))
        {a, b, c, old ++ new, e, f}
      end)

    put(s, :nodes, nodes)
  end

  # Closes the item of a list that is open: the loop of `<li>`, `<dd>` and `<dt>`.
  defp close_item(s, [{_, key, _, point, _, _} | stack], keys) do
    cond do
      key in keys -> s |> imply(key) |> pop_until([key])
      special?(key, point) and key not in [:address, :div, :p] -> s
      true -> close_item(s, stack, keys)
    end
  end

  defp imply_in_ruby(s, except), do: if(scope?(s.stack, [:ruby]), do: imply(s, except), else: s)

  defp hidden?({_, _, attributes, _}) do
    case List.keyfind(attributes, "type", 0) do
      {_, type} -> String.downcase(type, :ascii) == "hidden"
      nil -> false
    end
  end

  # ---- 13.2.6.4.9: start tags "in table" ----

  defp table_start(:caption, tag, s),
    do: %{
      (s
       |> clear_to([:html, :table, :template])
       |> marker()
       |> open(tag))
      | mode: :in_caption
    }

  defp table_start(:colgroup, tag, s),
    do: %{(s |> clear_to([:html, :table, :template]) |> open(tag)) | mode: :in_column_group}

  defp table_start(:col, tag, s) do
    s = s |> clear_to([:html, :table, :template]) |> open(:colgroup)
    void(%{s | mode: :in_column_group}, tag)
  end

  defp table_start(key, tag, s) when key in @bodies,
    do: %{(s |> clear_to([:html, :table, :template]) |> open(tag)) | mode: :in_table_body}

  defp table_start(key, tag, s) when key in [:td, :th, :tr] do
    s = s |> clear_to([:html, :table, :template]) |> open(:tbody)
    start(:in_table_body, key, tag, %{s | mode: :in_table_body})
  end

  defp table_start(:table, tag, s) do
    if table_scope?(s.stack, [:table]),
      do: s |> pop_until([:table]) |> reset() |> then(&start(&1.mode, :table, tag, &1)),
      else: s
  end

  defp table_start(key, tag, s) when key in [:style, :script, :template],
    do: head_start(key, tag, s)

  defp table_start(:form, tag, s) do
    cond do
      s.rare.templates != [] -> void(s, tag)
      s.rare.form -> s
      # No element of the stack has the number 0.
      true -> s |> void(tag) |> put(:form, 0)
    end
  end

  defp table_start(key, tag, s) do
    if key == :input and hidden?(tag),
      do: void(s, tag),
      else: foster(s, &body_start(key, tag, &1))
  end

  # ---- End tags ----

  defp finish(mode, key, name, s)
       when mode in [:initial, :before_html, :before_head] and key in [:head, :body, :html, :br],
       do: s |> leave() |> then(&finish(&1.mode, key, name, &1))

  # No element is open, so the end tag has no effect.
  defp finish(:initial, _key, _name, s), do: leave(s)
  defp finish(mode, _key, _name, s) when mode in [:before_html, :before_head], do: s

  defp finish(:text, _key, _name, s), do: %{pop(s) | mode: s.rare.original}

  defp finish(:in_head, :head, _name, s), do: leave(s)
  defp finish(:in_head_noscript, :noscript, _name, s), do: leave(s)

  defp finish(mode, key, name, s)
       when (mode in [:in_head, :after_head] and key in [:body, :html, :br]) or
              (mode == :in_head_noscript and key == :br),
       do: s |> leave() |> then(&finish(&1.mode, key, name, &1))

  defp finish(:in_head_noscript, _key, _name, s), do: s

  defp finish(mode, :template, _name, s)
       when mode not in [:after_body, :after_after_body, :in_frameset, :after_frameset] and
              mode != :after_after_frameset,
       do: end_template(s)

  defp finish(mode, _key, _name, s) when mode in [:in_head, :after_head, :in_template], do: s

  defp finish(:in_body, key, name, s), do: body_end(key, name, s)
  defp finish(:in_table, key, name, s), do: table_end(key, name, s)

  defp finish(:in_caption, key, name, s) when key in [:caption, :table] do
    cond do
      not table_scope?(s.stack, [:caption]) -> s
      key == :caption -> close_caption(s)
      true -> table_end(:table, name, close_caption(s))
    end
  end

  defp finish(:in_caption, key, _name, s) when key in @table_parts or key in [:body, :html], do: s
  defp finish(:in_caption, key, name, s), do: body_end(key, name, s)

  defp finish(:in_column_group, :col, _name, s), do: s

  defp finish(:in_column_group, key, name, s) do
    cond do
      not current?(s, [:colgroup]) -> s
      key == :colgroup -> %{pop(s) | mode: :in_table}
      true -> table_end(key, name, %{pop(s) | mode: :in_table})
    end
  end

  defp finish(:in_table_body, key, _name, s) when key in @bodies,
    do: if(table_scope?(s.stack, [key]), do: close_table_body(s), else: s)

  defp finish(:in_table_body, :table, name, s) do
    if table_scope?(s.stack, @bodies),
      do: table_end(:table, name, close_table_body(s)),
      else: s
  end

  defp finish(:in_row, :tr, _name, s),
    do: if(table_scope?(s.stack, [:tr]), do: close_row(s), else: s)

  defp finish(:in_row, key, name, s) when key == :table or key in @bodies do
    if (key == :table or table_scope?(s.stack, [key])) and table_scope?(s.stack, [:tr]),
      do: finish(:in_table_body, key, name, close_row(s)),
      else: s
  end

  # `table_end/3` ignores the other end tags of the parts of a table.
  defp finish(mode, key, name, s) when mode in [:in_table_body, :in_row],
    do: table_end(key, name, s)

  defp finish(:in_cell, key, _name, s) when key in @cells,
    do: if(table_scope?(s.stack, [key]), do: close_cell(s, [key]), else: s)

  defp finish(:in_cell, key, _name, s) when key in [:body, :caption, :col, :colgroup, :html],
    do: s

  defp finish(:in_cell, key, name, s) when key in [:table, :tr | @bodies] do
    if table_scope?(s.stack, [key]), do: finish(:in_row, key, name, close_cell(s)), else: s
  end

  defp finish(:in_cell, key, name, s), do: body_end(key, name, s)

  defp finish(:after_body, :html, _name, s),
    do: if(s.rare.context, do: s, else: %{s | mode: :after_after_body})

  defp finish(mode, key, name, s) when mode in [:after_body, :after_after_body],
    do: body_end(key, name, %{s | mode: :in_body})

  defp finish(:in_frameset, :frameset, _name, %{stack: [_, _ | _]} = s) do
    s = pop(s)

    if current?(s, [:frameset]) or s.rare.context != nil,
      do: s,
      else: %{s | mode: :after_frameset}
  end

  defp finish(:after_frameset, :html, _name, s), do: %{s | mode: :after_after_frameset}
  defp finish(_frameset, _key, _name, s), do: s

  defp close_caption(s) do
    s = s |> imply(nil) |> pop_until([:caption]) |> clear_formatting()
    %{s | mode: :in_table}
  end

  defp close_table_body(s),
    do: %{(s |> clear_to([:html, :template | @bodies]) |> pop()) | mode: :in_table}

  defp close_row(s),
    do: %{(s |> clear_to([:html, :template, :tr]) |> pop()) | mode: :in_table_body}

  defp close_cell(s, keys \\ @cells) do
    s = s |> imply(nil) |> pop_until(keys) |> clear_formatting()
    %{s | mode: :in_row}
  end

  defp end_template(s), do: if(template?(s), do: close_template(s), else: s)

  # The element of a fragment can be a template, and it is not in the stack.
  defp template?(s),
    do: s.rare.templates != [] and List.keymember?(s.stack, :template, 1)

  defp close_template(s) do
    s = imply_thoroughly(s)
    {id, _, _, _, _, _} = List.keyfind(s.stack, :template, 1)

    case s.rare.patches do
      %{^id => {_parent, start, stop}} ->
        s = s |> sync() |> remove(start)
        s = if stop, do: remove(s, stop), else: s
        s |> put(:patches, Map.delete(s.rare.patches, id)) |> pop_template()

      _ ->
        pop_template(s)
    end
  end

  defp pop_template(s) do
    s = s |> pop_until([:template]) |> clear_formatting()
    s |> put(:templates, tl(s.rare.templates)) |> reset()
  end

  # ---- 13.2.6.4.7: end tags "in body" ----

  defp body_end(:template, _name, s), do: end_template(s)

  defp body_end(:body, _name, s),
    do: if(scope?(s.stack, [:body]), do: %{s | mode: :after_body}, else: s)

  defp body_end(:html, _name, s),
    do:
      if(scope?(s.stack, [:body]),
        do: %{s | mode: if(s.rare.context, do: :after_body, else: :after_after_body)},
        else: s
      )

  defp body_end(key, _name, s) when key in @block_ends,
    do: if(scope?(s.stack, [key]), do: s |> imply(nil) |> pop_until([key]), else: s)

  defp body_end(:form, _name, %{rare: %{templates: []}} = s) do
    form = s.rare.form
    s = put(s, :form, nil)

    if form && id_scope?(s.stack, form), do: s |> imply(nil) |> drop(form), else: s
  end

  defp body_end(:form, _name, s),
    do: if(scope?(s.stack, [:form]), do: s |> imply(nil) |> pop_until([:form]), else: s)

  defp body_end(:p, _name, %{stack: [{_, _, _, _, p, _} | _]} = s),
    do: if(p, do: close_p(s), else: void(s, {:p, "p", [], false}))

  defp body_end(:li, _name, s),
    do: if(list_scope?(s.stack), do: s |> imply(:li) |> pop_until([:li]), else: s)

  defp body_end(key, _name, s) when key in [:dd, :dt],
    do: if(scope?(s.stack, [key]), do: s |> imply(key) |> pop_until([key]), else: s)

  defp body_end(key, _name, s) when key in @headings,
    do: if(scope?(s.stack, @headings), do: s |> imply(nil) |> pop_until(@headings), else: s)

  defp body_end(key, name, s) when key in @formatting, do: adopt(s, key, name)

  defp body_end(key, _name, s) when key in @objects do
    if scope?(s.stack, [key]),
      do: s |> imply(nil) |> pop_until([key]) |> clear_formatting(),
      else: s
  end

  defp body_end(:br, _name, s), do: body_start(:br, {:br, "br", [], false}, s)
  defp body_end(key, name, s), do: any_end_tag(key, name, s)

  defp any_end_tag(key, name, s), do: any_end_tag(s.stack, key, name, s)

  defp any_end_tag([{id, node, namespace, point, _, _} | stack], key, name, s) do
    cond do
      node == key and namespace == :html -> s |> imply(key) |> pop_through(id)
      special?(node, point) -> s
      true -> any_end_tag(stack, key, name, s)
    end
  end

  # ---- 13.2.6.4.9: end tags "in table" ----

  defp table_end(:table, _name, s) do
    if table_scope?(s.stack, [:table]), do: s |> pop_until([:table]) |> reset(), else: s
  end

  defp table_end(key, _name, s) when key in @table_parts or key in [:body, :html], do: s
  defp table_end(key, name, s), do: foster(s, &body_end(key, name, &1))

  # "Reset the insertion mode appropriately." Only a fragment can have no
  # `<head>` here.
  defp reset(s), do: %{s | mode: reset(s.stack, s)}

  defp reset([_root], %{rare: %{context: {key}}} = s) do
    cond do
      key == :template -> hd(s.rare.templates)
      key == :html -> if s.rare.head, do: :after_head, else: :before_head
      key == :frameset -> :in_frameset
      key in [:head, :td, :th] -> :in_body
      true -> Map.get(@modes, key, :in_body)
    end
  end

  defp reset([{_, :template, _, _, _, _} | _], s), do: hd(s.rare.templates)

  defp reset([{_, key, _, _, _, _} | _], _s) when is_map_key(@modes, key),
    do: Map.fetch!(@modes, key)

  defp reset([_ | stack], s), do: reset(stack, s)

  # ---- The end of the document ----

  defp eof(:text, s), do: %{pop(s) | mode: s.rare.original} |> then(&eof(&1.mode, &1))

  defp eof(mode, s)
       when mode in [
              :initial,
              :before_html,
              :before_head,
              :in_head,
              :in_head_noscript,
              :after_head
            ],
       do: s |> leave() |> then(&eof(&1.mode, &1))

  defp eof(mode, s)
       when mode in [:after_body, :after_after_body, :in_frameset, :after_frameset] or
              mode == :after_after_frameset or s.rare.templates == [],
       do: s

  defp eof(_mode, s),
    do: if(template?(s), do: s |> pop_template() |> then(&eof(&1.mode, &1)), else: s)

  # ---- 13.2.6.5: foreign content ----

  defp foreign_start(key, {_, _, attributes, _} = tag, s) do
    if key in @breakout or
         (key == :font and Enum.any?(attributes, &(elem(&1, 0) in ["color", "face", "size"]))) do
      break_out(s, &start(&1.mode, key, tag, &1))
    else
      [{_, _, namespace, _, _, _} | _] = s.stack
      open_foreign(s, tag, namespace)
    end
  end

  defp foreign_end(key, name, s) when key in [:br, :p],
    do: break_out(s, &finish(&1.mode, key, name, &1))

  defp foreign_end(key, name, s), do: foreign_end(s.stack, key, name, s)

  defp foreign_end([{_, :template, _, _, _, _} | _], key, _name, s),
    do: if(key == :template, do: end_template(s), else: s)

  # The root of a fragment.
  defp foreign_end([{_, :html, _, _, _, _}], _key, _name, s), do: s
  defp foreign_end([{_, _, :html, _, _, _} | _], key, name, s), do: finish(s.mode, key, name, s)
  defp foreign_end([{id, name, _, _, _, _} | _], _key, name, s), do: pop_through(s, id)
  defp foreign_end([_ | stack], key, name, s), do: foreign_end(stack, key, name, s)

  # An HTML tag that ends the foreign content. In the template of a patch for
  # foreign content, it has no effect.
  defp break_out(s, rules) do
    {id, key, namespace, _, _, _} =
      Enum.find(s.stack, fn {_, key, namespace, point, _, _} ->
        namespace == :html or key in [:html, :template] or point in [:html, :text]
      end)

    if key == :template and namespace != :html, do: s, else: s |> pop_to(id) |> rules.()
  end

  defp pop_to(%{stack: [{id, _, _, _, _, _} | _]} = s, id), do: s
  defp pop_to(s, id), do: s |> pop() |> pop_to(id)

  # The key in the stack is the name of the tag, in lower case.
  defp open_foreign(s, {_, name, attributes, closing}, namespace) do
    shown = if namespace == :svg, do: Map.get(@svg_names, name, name), else: name
    attributes = for {name, value} <- attributes, do: {adjust(namespace, name), value}

    if closing or deep?(s) do
      add(s, appropriate(s), Items.element(shown, namespace, attributes, []))
    else
      entry = {name, namespace, point(namespace, name, attributes)}
      create_open(s, shown, namespace, attributes, entry)
    end
  end

  defp adjust(:svg, name), do: Map.get(@svg_attributes, name, name)
  defp adjust(:math, "definitionurl"), do: "definitionURL"
  defp adjust(_namespace, name), do: name

  defp point(:svg, name, _) when name in ["foreignobject", "desc", "title"], do: :html
  defp point(:math, name, _) when name in ["mi", "mo", "mn", "ms", "mtext"], do: :text

  defp point(:math, "annotation-xml", attributes) do
    {_, encoding} = List.keyfind(attributes, "encoding", 0, {"", ""})

    if String.downcase(encoding, :ascii) in ["text/html", "application/xhtml+xml"],
      do: :html,
      else: :annotation
  end

  defp point(_namespace, _name, _attributes), do: nil

  # ---- 4.10.17: `<selectedcontent>` ----
  #
  # The element has a copy of the content of the option that is selected, or a
  # copy of each option of a `<select multiple>`. The Standard makes the copy
  # while the options come. Here it is one step at the end of the document.

  defp selectedcontent(id, s) do
    with {select, multiple} <- select(s, parent(s, id), nil),
         [_ | _] = copies <- copies(s, select, multiple) do
      put_node(s, id, put_elem(Map.fetch!(s.rare.nodes, id), 5, copies))
    else
      _ -> s
    end
  end

  # The `<select>` of a `<selectedcontent>` in the document, or `nil`.
  defp select(_s, 0, found), do: found
  defp select(_s, nil, _found), do: nil

  defp select(s, id, found) do
    case Map.fetch!(s.rare.nodes, id) do
      {_, name, :html, _, _, _} when name in ["option", "selectedcontent", "template"] ->
        nil

      {_, "select", :html, attributes, parent, _} ->
        if found == nil, do: select(s, parent, {id, List.keymember?(attributes, "multiple", 0)})

      {_, _, _, _, parent, _} ->
        select(s, parent, found)
    end
  end

  # The copies. The last one is the first item.
  defp copies(s, select, multiple) do
    {_, _, _, attributes, _, _} = node = Map.fetch!(s.rare.nodes, select)
    options = options(s, node, nil)

    cond do
      multiple -> options |> Enum.map(&elem(&1, 0)) |> Enum.reverse() |> copy(s)
      option = selected(options, attributes) -> option |> elem(5) |> copy(s)
      true -> []
    end
  end

  # An element of a list of children, or `nil`.
  defp element(s, id) when is_integer(id), do: element(s, Map.fetch!(s.rare.nodes, id))
  defp element(_s, {kind, _, _, _, _, _} = node) when kind != :processing_instruction, do: node
  defp element(_s, _node), do: nil

  # The list of options: `{node, selected?, disabled?}`. An `<optgroup>` in an
  # `<optgroup>` has no option of the list. `group` is `nil`, or tells if the
  # `<optgroup>` is disabled.
  defp options(s, {_, _, _, _, _, children}, group) do
    children
    |> Enum.reverse()
    |> Enum.flat_map(fn child ->
      case element(s, child) do
        {:element, "option", :html, attributes, _, _} = node ->
          disabled = group == true or List.keymember?(attributes, "disabled", 0)
          [{node, List.keymember?(attributes, "selected", 0), disabled}]

        {_, "optgroup", :html, _, _, _} when group != nil ->
          []

        {_, "optgroup", :html, attributes, _, _} = node ->
          options(s, node, List.keymember?(attributes, "disabled", 0))

        {:element, name, :html, _, _, _}
        when name in ["select", "hr", "datalist", "selectedcontent", "template"] ->
          []

        # A text, or a `<template>` that is closed.
        node when node == nil or elem(node, 0) == :template ->
          []

        node ->
          options(s, node, group)
      end
    end)
  end

  # The selectedness setting algorithm.
  defp selected(options, attributes) do
    {_, size} = List.keyfind(attributes, "size", 0, {nil, nil})

    case {for({id, true, _} <- options, do: id), for({id, _, false} <- options, do: id)} do
      {[_ | _] = selected, _} -> List.last(selected)
      {[], [first | _]} -> if(size(size) == 1, do: first)
      _ -> nil
    end
  end

  @doc "The display size of a `<select>` with no `multiple`, from its attribute `size`."
  @spec size(String.t() | nil) :: non_neg_integer()
  def size(value) do
    case Regex.run(~r/\A[ \t\n\f\r]*\+?([0-9]+)/, value || "") do
      [_, digits] -> String.to_integer(digits)
      nil -> 1
    end
  end

  # Copies nodes, without the elements that do something when a script puts them
  # in a document.
  defp copy(children, s),
    do: Enum.flat_map(children, &(s |> element(&1) |> copy_element(&1, s)))

  defp copy_element(nil, child, s), do: close([child], s)
  defp copy_element({_, "script", _, _, _, _}, _child, _s), do: []

  defp copy_element({_, name, :html, _, _, _}, _child, _s)
       when name in ~w(frame iframe embed object),
       do: []

  defp copy_element({:template, name, _, attributes, _, children}, _child, s),
    do: [Items.element(name, :html, attributes, copy(children, s))]

  defp copy_element({_, name, namespace, attributes, _, children}, _child, s),
    do: [Items.element(name, namespace, attributes, copy(children, s))]

  # ---- Content patching: `<template for="name">` ----

  defp processing_instruction(target, data, place, s)
       when target in ["marker", "start", "end"] do
    name = List.keyfind(pseudo_attributes(data), "name", 0)
    s = if name != nil and target != "end", do: marker(elem(name, 1), s), else: s

    if s.keep do
      id = s.next
      node = {:processing_instruction, target, nil, data, parent_at(place, s), []}
      %{s | next: id + 1} |> put_node(id, node) |> add(place, id)
    else
      add(s, place, {:processing_instruction, target, data})
    end
  end

  defp processing_instruction(target, data, place, s),
    do: add(s, place, {:processing_instruction, target, data})

  defp marker(name, s), do: put(%{s | keep: true}, :markers, [name | s.rare.markers])

  # "Prepare content patching". Returns `{namespace, patch, s}`, or `nil` when
  # the template is a template as each other.
  defp patch(_s, _place, nil), do: nil
  defp patch(_s, _place, {_, ""}), do: nil

  defp patch(s, place, {_, name}) do
    scope = parent_at(place, s)
    scope = if scope == s.rare.body, do: s.rare.html, else: scope
    s = if name in s.rare.markers, do: sync(s), else: s

    with true <- name in s.rare.markers,
         {start, stop} <- find_markers(s, scope, name),
         parent = parent(s, start),
         namespace when namespace != nil <- content_namespace(Map.fetch!(s.rare.nodes, parent)) do
      s = if stop == start, do: s, else: empty(s, parent, start, stop)
      {namespace, {parent, start, stop}, s}
    else
      _ -> nil
    end
  end

  # The namespace for the content of an element, or `nil` if it cannot have a
  # patch.
  defp content_namespace({:element, name, namespace, attributes, _, _}) do
    case point(namespace, String.downcase(name, :ascii), attributes) do
      :html -> if name != "annotation-xml", do: :html
      nil -> namespace
      _ -> nil
    end
  end

  # "Find markers", in tree order.
  defp find_markers(s, parent, name) do
    children = s.rare.nodes |> Map.fetch!(parent) |> elem(5) |> Enum.reverse()
    markers(children, s, name)
  end

  defp markers([id | rest], s, name) when is_integer(id) do
    case Map.fetch!(s.rare.nodes, id) do
      {:processing_instruction, target, _, data, _, _} ->
        named = List.keyfind(pseudo_attributes(data), "name", 0) == {"name", name}

        case target do
          "marker" when named -> {id, id}
          "start" when named -> {id, end_marker(rest, s, 0)}
          _ -> markers(rest, s, name)
        end

      {_, "template", :html, _, _, _} ->
        markers(rest, s, name)

      _ ->
        find_markers(s, id, name) || markers(rest, s, name)
    end
  end

  defp markers([_ | rest], s, name), do: markers(rest, s, name)
  defp markers([], _s, _name), do: nil

  # The `<?end>` of a `<?start>`, or `nil`.
  defp end_marker([id | rest], s, level) when is_integer(id) do
    case Map.fetch!(s.rare.nodes, id) do
      {:processing_instruction, "end", _, _, _, _} when level == 0 -> id
      {:processing_instruction, "end", _, _, _, _} -> end_marker(rest, s, level - 1)
      {:processing_instruction, "start", _, _, _, _} -> end_marker(rest, s, level + 1)
      _ -> end_marker(rest, s, level)
    end
  end

  defp end_marker([_ | rest], s, level), do: end_marker(rest, s, level)
  defp end_marker([], _s, _level), do: nil

  # Removes the nodes between the two markers.
  defp empty(s, parent, start, stop) do
    {a, b, c, d, e, children} = Map.fetch!(s.rare.nodes, parent)

    {newer, children} =
      if stop, do: Enum.split_while(children, &(&1 != stop)), else: {[], children}

    {removed, children} = Enum.split_while(children, &(&1 != start))
    removed = if stop, do: tl(removed), else: removed
    children = newer ++ if(stop, do: [stop | children], else: children)
    s = put_node(s, parent, {a, b, c, d, e, children})
    removed |> Enum.filter(&is_integer/1) |> Enum.reduce(s, &parent(&2, &1, nil))
  end

  @doc """
  The attributes of a processing instruction: "the rules for parsing
  pseudo-attributes from a string" of "Associating Style Sheets with XML
  documents". A string that is not correct has no attribute.
  """
  @spec pseudo_attributes(String.t()) :: [{String.t(), String.t()}]
  def pseudo_attributes(data), do: pseudo_attributes(data, [])

  defp pseudo_attributes(data, attributes) do
    if spaces?(data) do
      Enum.reverse(attributes)
    else
      with [all, name | value] <- Regex.run(pseudo_attribute(), data),
           rest = binary_part(data, byte_size(data), byte_size(all) - byte_size(data)),
           true <- rest == "" or space?(:binary.first(rest)),
           {:ok, value} <- references(List.last(value)),
           false <- List.keymember?(attributes, name, 0) do
        pseudo_attributes(rest, [{name, value} | attributes])
      else
        _ -> []
      end
    end
  end

  # The value has no "<", and it is between two quotation marks.
  defp pseudo_attribute do
    ~r/\A[ \t\r\n]*([^\s=<>&"'\/?!]+)[ \t\r\n]*=[ \t\r\n]*(?:"([^"<]*)"|'([^'<]*)')/u
  end

  defp references, do: ~r/&(?:#([0-9]+)|#x([0-9a-fA-F]+)|(amp|lt|gt|quot|apos));|&/

  # The references of XML.
  defp references(value) do
    {:ok, Regex.replace(references(), value, &reference/4)}
  catch
    :not_correct -> :error
  end

  @entities %{"amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'"}

  defp reference(_, "", "", name), do: Map.get(@entities, name) || throw(:not_correct)
  defp reference(_, decimal, "", _), do: character(String.to_integer(decimal))
  defp reference(_, "", hexadecimal, _), do: character(String.to_integer(hexadecimal, 16))

  defp character(n)
       when n in [0x9, 0xA, 0xD] or n in 0x20..0xD7FF or n in 0xE000..0xFFFD or
              n in 0x10000..0x10FFFF,
       do: <<n::utf8>>

  defp character(_n), do: throw(:not_correct)

  # ---- The quirks of a DOCTYPE ----

  defp quirks(name, public, system) do
    public = String.downcase(public || "", :ascii)
    system = String.downcase(system || "", :ascii)

    cond do
      name != "html" or system == @ibm or quirks?(public, system) -> :quirks
      String.starts_with?(public, @limited_prefixes ++ @html_401) -> :limited
      true -> :no
    end
  end

  defp quirks?(public, system) do
    public in @quirks_ids or String.starts_with?(public, @quirks_prefixes) or
      (system == "" and String.starts_with?(public, @html_401))
  end
end
