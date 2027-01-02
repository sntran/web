defmodule Web.Internal.DOM.Query do
  @moduledoc false
  # The match of the selectors of `Web.Internal.HTML.Selector.parse_all/1` with
  # the elements of a `Web.Internal.DOM`: from the last compound of a selector
  # to the first one, as browsers do it.
  #
  # Each search needs linear time, also in a document that somebody made to be
  # slow. Two rules make this possible:
  #
  #   * `line?/3` stops when no ancestor can match, and not only this one.
  #   * What is the same for all siblings, or for all elements above a node, is in
  #     `memo/2` for the time of one search. An example is the number of the
  #     siblings of a type for `:nth-last-of-type()`.

  alias Web.Internal.DOM
  alias Web.Internal.HTML.{Selector, TreeBuilder}

  @buttons ~w(hidden range color submit image reset button)

  # A node with more descendants than this has the result of `:has()` in the memo.
  @small 16

  # The context: the tree, and the element of `:scope`.
  defstruct [:tree, :scope]

  @doc "The elements below a node that a selector finds, in tree order."
  @spec all(DOM.t(), DOM.index(), String.t()) :: [DOM.index()]
  def all(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)

    with_memo(fn ->
      case DOM.range(tree, index) do
        {first, last} -> all(tree.nodes, first, last, x, selectors)
        nil -> DOM.find_all(tree, index, &any?(x, &2, &1, selectors))
      end
    end)
  end

  defp all(_nodes, index, last, _x, _selectors) when index > last, do: []

  defp all(nodes, index, last, x, selectors) do
    item = elem(nodes, index)

    if elem(item, 0) == :element and any?(x, index, item, selectors),
      do: [index | all(nodes, index + 1, last, x, selectors)],
      else: all(nodes, index + 1, last, x, selectors)
  end

  @doc "The first element below a node that a selector finds, or `nil`."
  @spec first(DOM.t(), DOM.index(), String.t()) :: DOM.index() | nil
  def first(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)
    with_memo(fn -> DOM.find(tree, index, &any?(x, &2, &1, selectors)) end)
  end

  @doc "Tells if a selector finds the element."
  @spec matches?(DOM.t(), DOM.index(), String.t()) :: boolean()
  def matches?(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)
    with_memo(fn -> any?(x, index, DOM.item(tree, index), selectors) end)
  end

  @doc "The element, or its first ancestor, that a selector finds, or `nil`."
  @spec closest(DOM.t(), DOM.index(), String.t()) :: DOM.index() | nil
  def closest(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)

    with_memo(fn ->
      tree
      |> line(index)
      |> Enum.find(&(DOM.element?(tree, &1) and any?(x, &1, DOM.item(tree, &1), selectors)))
    end)
  end

  # In a document, `:scope` is the document element.
  defp context(tree, index, selector) do
    selectors = Selector.parse_all(selector)

    scope =
      if DOM.kind(tree, index) == :document,
        do: DOM.first_element(tree, index),
        else: index

    {%__MODULE__{tree: tree, scope: scope}, selectors}
  end

  # ---- The memo of one search ----

  defp with_memo(search) do
    Process.put(__MODULE__, %{})
    result = search.()
    Process.delete(__MODULE__)
    result
  end

  # The value of a key. The function gives it the first time.
  defp memo(key, fun) do
    case Process.get(__MODULE__) do
      %{^key => value} ->
        value

      _ ->
        value = fun.()
        Process.put(__MODULE__, Map.put(Process.get(__MODULE__), key, value))
        value
    end
  end

  # A node and its ancestors.
  defp line(_tree, nil), do: []
  defp line(tree, index), do: [index | line(tree, DOM.parent(tree, index))]

  defp ancestors(tree, index), do: tree |> line(index) |> tl()

  defp any?(x, index, item, [{last, rest} | selectors]) do
    (compound?(x, index, item, last) and line?(x, index, rest) == true) or
      any?(x, index, item, selectors)
  end

  defp any?(_x, _index, _item, []), do: false

  # ---- The combinators ----

  # Tells if the nodes around an element match the rest of a selector. The result
  # `:never` tells that it is also false for each ancestor of the element: the
  # selector needs an ancestor that does not exist.
  defp line?(_x, _index, []), do: true

  defp line?(x, index, [{:child, compound} | rest]) do
    case DOM.parent(x.tree, index) do
      nil -> :never
      parent -> node?(x, parent, compound) and line?(x, parent, rest)
    end
  end

  defp line?(x, index, [{:descendant, compound} | rest]),
    do: above?(x, DOM.parent(x.tree, index), compound, rest)

  defp line?(x, index, [{:next, compound} | rest]) do
    previous = DOM.previous_element(x.tree, index)
    previous != nil and node?(x, previous, compound) and line?(x, previous, rest)
  end

  # The first sibling that matches is the same for all siblings.
  defp line?(x, index, [{:subsequent, compound} | rest] = all) do
    first =
      memo({:before, level(x, index), all}, fn ->
        Enum.find(
          DOM.same_level(x.tree, index),
          &(node?(x, &1, compound) and line?(x, &1, rest) == true)
        )
      end)

    first != nil and place(x, first) < place(x, index)
  end

  defp above?(_x, nil, _compound, _rest), do: :never

  defp above?(x, index, compound, rest) do
    case node?(x, index, compound) and line?(x, index, rest) do
      false -> above?(x, DOM.parent(x.tree, index), compound, rest)
      result -> result
    end
  end

  # The fragment of a template is no element, but it can be `:scope`.
  defp node?(x, index, compound) do
    case DOM.item(x.tree, index) do
      item when elem(item, 0) == :element -> compound?(x, index, item, compound)
      _ -> index == x.scope and compound == {:any, [{:pseudo, "scope"}]}
    end
  end

  # ---- A compound ----

  defp compound?(x, index, item, {tag, tests}),
    do: type?(x, tag, item) and tests?(x, index, item, tests)

  defp tests?(x, index, item, [test | tests]),
    do: test?(test, x, index, item) and tests?(x, index, item, tests)

  defp tests?(_x, _index, _item, []), do: true

  defp type?(_x, name, item) when is_binary(name), do: elem(item, 3) == name
  defp type?(_x, :any, _item), do: true
  defp type?(_x, :none, _item), do: false
  defp type?(x, name, item), do: elem(item, 3) == written(x, name, item)

  # The names of an HTML element in an HTML document are in lower case.
  defp written(x, {name, lower}, item), do: if(DOM.html?(x.tree, item), do: lower, else: name)

  defp value(_x, item, name) when is_binary(name), do: DOM.attribute(item, name)
  defp value(x, item, name), do: DOM.attribute(item, written(x, name, item))

  defp test?({:id, id}, x, _index, item) do
    case DOM.attribute(item, "id") do
      nil -> false
      value -> Selector.compare(:equal, value, id, x.tree.quirks == :quirks)
    end
  end

  defp test?({:class, class}, x, _index, item) do
    case {DOM.attribute(item, "class"), x.tree.quirks} do
      {nil, _} -> false
      {value, :quirks} -> Selector.word?(DOM.down(value), DOM.down(class))
      {value, _} -> Selector.word?(value, class)
    end
  end

  defp test?({:has, name}, x, _index, item), do: value(x, item, name) != nil

  defp test?({:attribute, operator, name, expected, flag}, x, _index, item) do
    case value(x, item, name) do
      nil ->
        false

      value ->
        Selector.compare(
          operator,
          value,
          expected,
          flag == :ignore or (flag == :html and DOM.html?(x.tree, item))
        )
    end
  end

  defp test?({:nth_child, a, b, nil}, x, index, _item), do: Selector.nth?(place(x, index) - b, a)

  defp test?({:nth_last_child, a, b, nil}, x, index, _item) do
    count = memo({:elements, level(x, index)}, fn -> length(DOM.same_level(x.tree, index)) end)
    Selector.nth?(count + 1 - place(x, index) - b, a)
  end

  defp test?({kind, a, b, selectors}, x, index, _item) do
    {places, counts} =
      memo({:places, level(x, index), selectors}, fn ->
        places(x.tree, index, &any?(x, &1, &2, selectors))
      end)

    case {places, kind} do
      {%{^index => place}, :nth_child} -> Selector.nth?(place - b, a)
      {%{^index => place}, _last} -> Selector.nth?(counts[true] + 1 - place - b, a)
      _ -> false
    end
  end

  defp test?({:nth_of_type, a, b}, x, index, _item) do
    {places, _counts} = types(x, index)
    Selector.nth?(Map.fetch!(places, index) - b, a)
  end

  defp test?({:nth_last_of_type, a, b}, x, index, item) do
    {places, counts} = types(x, index)
    Selector.nth?(Map.fetch!(counts, type(item)) + 1 - Map.fetch!(places, index) - b, a)
  end

  defp test?({:not, selectors}, x, index, item), do: not any?(x, index, item, selectors)
  defp test?({:is, selectors}, x, index, item), do: any?(x, index, item, selectors)

  defp test?({:relative, selectors}, x, index, _item),
    do: Enum.any?(selectors, &has?(x, index, &1))

  defp test?({:lang, ranges}, x, index, _item) do
    case language(x.tree, index) do
      nil -> false
      language -> Enum.any?(ranges, &language?(language, &1))
    end
  end

  defp test?({:pseudo, name}, x, index, item), do: pseudo?(name, x, index, item)
  defp test?(test, _x, _index, _item) when test in [:never, :pseudo_element], do: false

  # ---- The places between the siblings ----

  # The key for all siblings of an element. An element with no parent has none.
  defp level(x, index), do: DOM.parent(x.tree, index) || {:root, index}

  # The place of an element between its siblings, from 1.
  defp place(x, index) do
    case DOM.link(x.tree, index) do
      nil ->
        elem(DOM.item(x.tree, index), 7)

      _ ->
        {places, _} = memo({:order, level(x, index)}, fn -> places(x.tree, index, &any/2) end)
        Map.fetch!(places, index)
    end
  end

  defp any(_index, _item), do: true

  # The places of an element between its siblings with the same type.
  defp types(x, index) do
    memo({:types, level(x, index)}, fn ->
      places(x.tree, index, fn _index, item -> type(item) end)
    end)
  end

  defp type({:element, _, _, name, namespace, _, _, _}), do: {name, namespace}

  # Divides an element and its siblings into groups, and gives the place of each
  # element in its group, and the number of the elements of each group. The group
  # `false` has no places.
  defp places(tree, index, group) do
    tree
    |> DOM.same_level(index)
    |> Enum.reduce({%{}, %{}}, fn index, {places, counts} ->
      case group.(index, DOM.item(tree, index)) do
        false ->
          {places, counts}

        group ->
          place = Map.get(counts, group, 0) + 1
          {Map.put(places, index, place), Map.put(counts, group, place)}
      end
    end)
  end

  # ---- `:has()` ----

  # Tells if an element has the nodes of the steps, from the left to the right.
  defp has?(_x, _index, []), do: true

  defp has?(x, index, [{:next, compound} | steps]) do
    next = DOM.next_element(x.tree, index)
    next != nil and step?(x, next, compound, steps)
  end

  # The last sibling that matches is the same for all siblings.
  defp has?(x, index, [{:subsequent, compound} | rest] = steps) do
    last =
      memo({:after, level(x, index), steps}, fn ->
        last_step(x, List.last(DOM.same_level(x.tree, index)), compound, rest)
      end)

    last != nil and place(x, last) > place(x, index)
  end

  defp has?(x, index, steps) do
    case DOM.range(x.tree, index) do
      {first, last} when last - first < @small -> below?(x, index, steps)
      _ -> memo({:below, index, steps}, fn -> below?(x, index, steps) end)
    end
  end

  defp below?(x, index, [{:child, compound} | steps]),
    do: x.tree |> DOM.elements(index) |> Enum.any?(&step?(x, &1, compound, steps))

  defp below?(x, index, [{:descendant, compound} | steps]),
    do: DOM.find(x.tree, index, fn _item, at -> step?(x, at, compound, steps) end) != nil

  defp step?(x, index, compound, steps),
    do: compound?(x, index, DOM.item(x.tree, index), compound) and has?(x, index, steps)

  defp last_step(_x, nil, _compound, _steps), do: nil

  defp last_step(x, index, compound, steps) do
    if step?(x, index, compound, steps),
      do: index,
      else: last_step(x, DOM.previous_element(x.tree, index), compound, steps)
  end

  # ---- `:lang()` ----

  defp language(tree, index) do
    Enum.find_value(line(tree, index), fn index ->
      item = DOM.item(tree, index)
      if elem(item, 0) == :element, do: own_language(tree, item)
    end)
  end

  defp own_language(tree, item) do
    xml = if not DOM.html?(tree, item), do: DOM.attribute(item, "xml:lang")
    xml || if(elem(item, 4) in [:html, :svg], do: DOM.attribute(item, "lang"))
  end

  # The extended filtering of RFC 4647, section 3.3.2.
  defp language?("", range), do: range == ""
  defp language?(_language, ""), do: false

  defp language?(language, range) do
    [first | tags] = language |> DOM.down() |> String.split("-")
    [range | ranges] = range |> DOM.down() |> String.split("-")
    range in ["*", first] and subtags?(tags, ranges)
  end

  defp subtags?(_tags, []), do: true
  defp subtags?(tags, ["*" | ranges]), do: subtags?(tags, ranges)
  defp subtags?([], _ranges), do: false
  defp subtags?([tag | tags], [tag | ranges]), do: subtags?(tags, ranges)
  defp subtags?([<<_>> | _], _ranges), do: false
  defp subtags?([_ | tags], ranges), do: subtags?(tags, ranges)

  # ---- The other pseudo-classes ----

  defp pseudo?("root", x, index, _item) do
    parent = DOM.parent(x.tree, index)
    parent != nil and DOM.kind(x.tree, parent) == :document
  end

  defp pseudo?("scope", x, index, _item), do: index == x.scope

  defp pseudo?("empty", x, index, _item), do: empty?(x.tree, DOM.first_child(x.tree, index))

  defp pseudo?("only-child", x, index, _item),
    do: DOM.previous_element(x.tree, index) == nil and DOM.next_element(x.tree, index) == nil

  defp pseudo?("only-of-type", x, index, item) do
    {_places, counts} = types(x, index)
    Map.fetch!(counts, type(item)) == 1
  end

  defp pseudo?(name, _x, _index, {:element, _, _, tag, namespace, _, _, _} = item)
       when name in ["link", "any-link"] do
    case namespace do
      :html ->
        tag in ["a", "area"] and DOM.attribute(item, "href") != nil

      :svg ->
        tag == "a" and (DOM.attribute(item, "href") || DOM.attribute(item, "xlink:href")) != nil

      _ ->
        false
    end
  end

  # An element with the name of a custom element has no definition.
  defp pseudo?("defined", _x, _index, {:element, _, _, name, namespace, _, _, _} = item),
    do: namespace != :html or not (custom?(name) or DOM.attribute(item, "is") != nil)

  defp pseudo?(name, x, index, {:element, _, _, tag, :html, _, _, _} = item),
    do: html_pseudo?(name, tag, x, index, item)

  defp pseudo?(_name, _x, _index, _item), do: false

  defp html_pseudo?("open", tag, _x, _index, item),
    do: tag in ["details", "dialog"] and DOM.attribute(item, "open") != nil

  defp html_pseudo?("required", tag, _x, _index, item), do: control?(tag) and required?(tag, item)

  defp html_pseudo?("optional", tag, _x, _index, item),
    do: control?(tag) and not required?(tag, item)

  defp html_pseudo?("disabled", tag, x, index, item),
    do: can_disable?(tag) and disabled?(tag, x.tree, index, item)

  defp html_pseudo?("enabled", tag, x, index, item),
    do: can_disable?(tag) and not disabled?(tag, x.tree, index, item)

  defp html_pseudo?("checked", "input", x, index, item) do
    DOM.attribute(item, "checked") != nil and
      case input_type(item) do
        "checkbox" -> true
        "radio" -> last_of_group?(x.tree, index, item)
        _ -> false
      end
  end

  defp html_pseudo?("checked", "option", x, index, item) do
    case select(x.tree, index) do
      nil -> DOM.attribute(item, "selected") != nil
      select -> selected?(x.tree, select, index, item)
    end
  end

  defp html_pseudo?("checked", _tag, _x, _index, _item), do: false

  # Only comments, processing instructions, and texts with no character.
  defp empty?(_tree, nil), do: true

  defp empty?(tree, index),
    do: nothing?(DOM.item(tree, index)) and empty?(tree, DOM.next(tree, index))

  defp nothing?({kind, _, _, data}) when kind in [:text, :cdata], do: data == ""
  defp nothing?(item), do: elem(item, 0) in [:comment, :processing_instruction]

  @reserved ~w(annotation-xml color-profile font-face font-face-src font-face-uri font-face-format
    font-face-name missing-glyph)

  defp custom?(<<c, _::binary>> = name),
    do: c in ?a..?z and String.contains?(name, "-") and name not in @reserved

  defp control?(tag), do: tag in ["input", "select", "textarea"]

  defp input_type(item), do: item |> DOM.attribute("type") |> Kernel.||("") |> DOM.down()

  defp required?(tag, item) do
    DOM.attribute(item, "required") != nil and
      not (tag == "input" and input_type(item) in @buttons)
  end

  defp can_disable?(tag),
    do: tag in ~w(button input select textarea fieldset optgroup option)

  defp disabled?("option", tree, index, item) do
    DOM.attribute(item, "disabled") != nil or
      disabled_group?(tree, DOM.parent(tree, index))
  end

  defp disabled?("optgroup", _tree, _index, item), do: DOM.attribute(item, "disabled") != nil

  # A `<fieldset>` disables each control below it, but not those in its first
  # `<legend>`.
  defp disabled?(_tag, tree, index, item) do
    DOM.attribute(item, "disabled") != nil or
      tree
      |> ancestors(index)
      |> Enum.any?(fn ancestor ->
        case DOM.item(tree, ancestor) do
          {:element, _, _, "fieldset", :html, _, _, _} = fieldset ->
            DOM.attribute(fieldset, "disabled") != nil and not in_legend?(tree, ancestor, index)

          _ ->
            false
        end
      end)
  end

  # Tells if the first `<optgroup>` above an option is disabled.
  defp disabled_group?(_tree, nil), do: false

  defp disabled_group?(tree, index) do
    case DOM.item(tree, index) do
      {:element, _, _, "optgroup", :html, _, _, _} = item ->
        DOM.attribute(item, "disabled") != nil

      {:element, _, _, name, :html, _, _, _} when name in ~w(select hr datalist option) ->
        false

      _ ->
        disabled_group?(tree, DOM.parent(tree, index))
    end
  end

  defp in_legend?(tree, fieldset, index) do
    legend =
      memo({:legend, fieldset}, fn ->
        tree
        |> DOM.elements(fieldset)
        |> Enum.find(&match?({:element, _, _, "legend", :html, _, _, _}, DOM.item(tree, &1)))
      end)

    legend != nil and DOM.contains?(tree, legend, index)
  end

  # The last button of a group that is checked when the document comes is the
  # one that stays checked.
  defp last_of_group?(tree, index, item) do
    name = DOM.attribute(item, "name")
    name in [nil, ""] or Map.fetch!(radios(tree, index), {form(tree, index, item), name}) == index
  end

  # The last radio button of each group that is checked.
  defp radios(tree, index) do
    root = DOM.root(tree, index)

    memo({:radios, root}, fn ->
      [root | DOM.find_all(tree, root, fn _item, _index -> true end)]
      |> Enum.filter(&checked_radio?(DOM.item(tree, &1)))
      |> Map.new(fn index ->
        item = DOM.item(tree, index)
        {{form(tree, index, item), DOM.attribute(item, "name")}, index}
      end)
    end)
  end

  defp checked_radio?({:element, _, _, "input", :html, _, _, _} = item),
    do: input_type(item) == "radio" and DOM.attribute(item, "checked") != nil

  defp checked_radio?(_item), do: false

  defp form(tree, index, item) do
    form? = &match?({:element, _, _, "form", :html, _, _, _}, &1)

    case DOM.attribute(item, "form") do
      nil ->
        tree |> ancestors(index) |> Enum.find(&form?.(DOM.item(tree, &1)))

      id ->
        found = memo({:id, id}, fn -> DOM.by_id(tree, DOM.root(tree, index), id) end)
        if found && form?.(DOM.item(tree, found)), do: found
    end
  end

  # "The nearest ancestor select" of an option.
  defp select(tree, index), do: select(tree, DOM.parent(tree, index), false)

  defp select(_tree, nil, _group), do: nil

  defp select(tree, index, group) do
    case DOM.item(tree, index) do
      {:element, _, _, "select", :html, _, _, _} ->
        index

      {:element, _, _, "optgroup", :html, _, _, _} when group ->
        nil

      {:element, _, _, "optgroup", :html, _, _, _} ->
        select(tree, DOM.parent(tree, index), true)

      {:element, _, _, name, :html, _, _, _}
      when name in ~w(datalist hr option selectedcontent) ->
        nil

      _ ->
        select(tree, DOM.parent(tree, index), group)
    end
  end

  # The selectedness setting algorithm.
  defp selected?(tree, select, index, item) do
    if DOM.attribute(DOM.item(tree, select), "multiple") != nil,
      do: DOM.attribute(item, "selected") != nil,
      else: memo({:selected, select}, fn -> selected(tree, select) end) == index
  end

  defp selected(tree, select) do
    options =
      DOM.find_all(tree, select, fn item, at ->
        match?({:element, _, _, "option", :html, _, _, _}, item) and select(tree, at) == select
      end)

    case Enum.filter(options, &(DOM.attribute(DOM.item(tree, &1), "selected") != nil)) do
      [] ->
        if TreeBuilder.size(DOM.attribute(DOM.item(tree, select), "size")) == 1,
          do: Enum.find(options, &(not disabled?("option", tree, &1, DOM.item(tree, &1))))

      selected ->
        List.last(selected)
    end
  end
end
