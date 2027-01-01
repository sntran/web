defmodule Web.Internal.DOM.Query do
  @moduledoc false
  # The match of the selectors of `Web.Internal.HTML.Selector.parse_all/1` with
  # the elements of a `Web.Internal.DOM`: from the last compound of a selector
  # to the first one, as browsers do it.

  alias Web.Internal.DOM
  alias Web.Internal.HTML.{Selector, TreeBuilder}

  @buttons ~w(hidden range color submit image reset button)

  # The context: the tree, the element of `:scope`, and the element of `:has()`.
  defstruct [:tree, :scope, :anchor]

  @doc "The elements below a node that a selector finds, in tree order."
  @spec all(DOM.t(), DOM.index(), String.t()) :: [DOM.index()]
  def all(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)
    DOM.find_all(tree, index, &any?(x, &2, &1, selectors))
  end

  @doc "The first element below a node that a selector finds, or `nil`."
  @spec first(DOM.t(), DOM.index(), String.t()) :: DOM.index() | nil
  def first(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)
    DOM.find(tree, index, &any?(x, &2, &1, selectors))
  end

  @doc "Tells if a selector finds the element."
  @spec matches?(DOM.t(), DOM.index(), String.t()) :: boolean()
  def matches?(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)
    any?(x, index, DOM.item(tree, index), selectors)
  end

  @doc "The element, or its first ancestor, that a selector finds, or `nil`."
  @spec closest(DOM.t(), DOM.index(), String.t()) :: DOM.index() | nil
  def closest(tree, index, selector) do
    {x, selectors} = context(tree, index, selector)

    tree
    |> line(index)
    |> Enum.find(&(DOM.element?(tree, &1) and any?(x, &1, DOM.item(tree, &1), selectors)))
  end

  # In a document, `:scope` is the document element.
  defp context(tree, index, selector) do
    selectors = Selector.parse_all(selector)

    scope =
      if elem(DOM.item(tree, index), 0) == :document,
        do: tree |> DOM.elements(index) |> List.first(),
        else: index

    {%__MODULE__{tree: tree, scope: scope}, selectors}
  end

  # A node and its ancestors.
  defp line(_tree, nil), do: []
  defp line(tree, index), do: [index | line(tree, DOM.parent(tree, index))]

  defp ancestors(tree, index), do: tree |> line(index) |> tl()

  defp any?(x, index, item, selectors),
    do:
      Enum.any?(selectors, fn {last, rest} ->
        compound?(x, index, item, last) and rest?(x, index, rest)
      end)

  # ---- The combinators ----

  defp rest?(_x, _index, []), do: true

  defp rest?(x, index, [{:child, compound} | rest]) do
    parent = DOM.parent(x.tree, index)
    node?(x, parent, compound) and rest?(x, parent, rest)
  end

  defp rest?(x, index, [{:descendant, compound} | rest]) do
    x.tree
    |> ancestors(index)
    |> Enum.any?(&(node?(x, &1, compound) and rest?(x, &1, rest)))
  end

  defp rest?(x, index, [{:next, compound} | rest]) do
    previous = DOM.previous_element(x.tree, index)
    previous != nil and node?(x, previous, compound) and rest?(x, previous, rest)
  end

  defp rest?(x, index, [{:subsequent, compound} | rest] = all) do
    case DOM.previous_element(x.tree, index) do
      nil ->
        false

      previous ->
        (node?(x, previous, compound) and rest?(x, previous, rest)) or rest?(x, previous, all)
    end
  end

  # The fragment of a template is no element, but it can be `:scope`.
  defp node?(x, index, :anchor), do: index == x.anchor

  defp node?(x, index, compound) do
    case DOM.item(x.tree, index) do
      item when elem(item, 0) == :element -> compound?(x, index, item, compound)
      _ -> index == x.scope and compound == {:any, [{:pseudo, "scope"}]}
    end
  end

  # ---- A compound ----

  defp compound?(x, index, item, {tag, tests}),
    do: type?(tag, item) and Enum.all?(tests, &test?(&1, x, index, item))

  defp type?(:any, _item), do: true
  defp type?(:none, _item), do: false
  defp type?({_, name}, {:element, _, _, name, :html, _, _, _}), do: true
  defp type?({name, _}, {:element, _, _, name, namespace, _, _, _}), do: namespace != :html
  defp type?(_tag, _item), do: false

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

  defp test?({:has, name}, _x, _index, item), do: value(item, name) != nil

  defp test?({:attribute, operator, name, expected, flag}, _x, _index, item) do
    case value(item, name) do
      nil ->
        false

      value ->
        Selector.compare(
          operator,
          value,
          expected,
          flag == :ignore or (flag == :html and html?(item))
        )
    end
  end

  defp test?({:nth_child, a, b, nil}, _x, _index, item), do: Selector.nth?(elem(item, 7) - b, a)

  defp test?({:nth_child, a, b, selectors}, x, index, item) do
    any?(x, index, item, selectors) and
      Selector.nth?(
        count(x.tree, index, &DOM.previous_element/2, &any?(x, &1, &2, selectors)) - b,
        a
      )
  end

  defp test?({:nth_last_child, a, b, nil}, x, index, _item),
    do: Selector.nth?(count(x.tree, index, &DOM.next_element/2, fn _, _ -> true end) - b, a)

  defp test?({:nth_last_child, a, b, selectors}, x, index, item) do
    any?(x, index, item, selectors) and
      Selector.nth?(count(x.tree, index, &DOM.next_element/2, &any?(x, &1, &2, selectors)) - b, a)
  end

  defp test?({:nth_of_type, a, b}, x, index, item),
    do:
      Selector.nth?(
        count(x.tree, index, &DOM.previous_element/2, &same_type?(&2, item, &1)) - b,
        a
      )

  defp test?({:nth_last_of_type, a, b}, x, index, item),
    do: Selector.nth?(count(x.tree, index, &DOM.next_element/2, &same_type?(&2, item, &1)) - b, a)

  defp test?({:not, selectors}, x, index, item), do: not any?(x, index, item, selectors)
  defp test?({:is, selectors}, x, index, item), do: any?(x, index, item, selectors)

  defp test?({:relative, selectors}, x, index, _item),
    do: Enum.any?(selectors, &relative?(&1, %{x | anchor: index}, index))

  defp test?({:lang, ranges}, x, index, _item) do
    case language(x.tree, index) do
      nil -> false
      language -> Enum.any?(ranges, &language?(language, &1))
    end
  end

  defp test?({:pseudo, name}, x, index, item), do: pseudo?(name, x, index, item)
  defp test?(test, _x, _index, _item) when test in [:never, :pseudo_element], do: false

  defp html?({:element, _, _, _, namespace, _, _, _}), do: namespace == :html

  # The names of the attributes of an HTML element are in lower case.
  defp value(item, {name, lower}), do: DOM.attribute(item, if(html?(item), do: lower, else: name))

  defp same_type?({:element, _, _, name, namespace, _, _, _}, item, _index),
    do: elem(item, 3) == name and elem(item, 4) == namespace

  # The number of siblings in one direction, with the element, that pass a test.
  defp count(tree, index, next, test), do: count(tree, index, next, test, 0)

  defp count(_tree, nil, _next, _test, count), do: count

  defp count(tree, index, next, test, count) do
    count = if test.(index, DOM.item(tree, index)), do: count + 1, else: count
    count(tree, next.(tree, index), next, test, count)
  end

  # ---- `:has()` ----

  # The elements that can be the last one of the selector are below the
  # element, or they are its next siblings and the elements below them.
  defp relative?({last, rest} = selector, x, index) do
    {combinator, :anchor} = List.last(rest)
    selectors = [selector]

    if combinator in [:child, :descendant] do
      DOM.find(x.tree, index, &any?(x, &2, &1, selectors)) != nil
    else
      x.tree
      |> DOM.next_element(index)
      |> Stream.iterate(&DOM.next_element(x.tree, &1))
      |> Stream.take_while(& &1)
      |> Enum.any?(fn next ->
        (compound?(x, next, DOM.item(x.tree, next), last) and rest?(x, next, rest)) or
          DOM.find(x.tree, next, &any?(x, &2, &1, selectors)) != nil
      end)
    end
  end

  # ---- `:lang()` ----

  defp language(tree, index) do
    Enum.find_value(line(tree, index), fn index ->
      case DOM.item(tree, index) do
        {:element, _, _, _, :html, _, _, _} = item ->
          DOM.attribute(item, "lang")

        {:element, _, _, _, _, _, _, _} = item ->
          DOM.attribute(item, "xml:lang") || DOM.attribute(item, "lang")

        _ ->
          nil
      end
    end)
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

  defp pseudo?("root", x, index, _item),
    do: x.tree |> DOM.item(DOM.parent(x.tree, index)) |> elem(0) == :document

  defp pseudo?("scope", x, index, _item), do: index == x.scope

  defp pseudo?("empty", x, index, _item) do
    x.tree
    |> DOM.children(index)
    |> Enum.all?(&(elem(DOM.item(x.tree, &1), 0) in [:comment, :processing_instruction]))
  end

  defp pseudo?("only-child", x, index, item),
    do: elem(item, 7) == 1 and DOM.next_element(x.tree, index) == nil

  defp pseudo?("only-of-type", x, index, item) do
    test = &same_type?(&2, item, &1)

    count(x.tree, index, &DOM.previous_element/2, test) == 1 and
      count(x.tree, index, &DOM.next_element/2, test) == 1
  end

  defp pseudo?(name, _x, _index, {:element, _, _, tag, namespace, _, _, _} = item)
       when name in ["link", "any-link"] do
    case namespace do
      :html ->
        tag in ["a", "area"] and DOM.attribute(item, "href") != nil

      :svg ->
        tag == "a" and (DOM.attribute(item, "href") || DOM.attribute(item, "xlink:href")) != nil

      :math ->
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
      case type(item) do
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

  @reserved ~w(annotation-xml color-profile font-face font-face-src font-face-uri font-face-format
    font-face-name missing-glyph)

  defp custom?(<<c, _::binary>> = name),
    do: c in ?a..?z and String.contains?(name, "-") and name not in @reserved

  defp control?(tag), do: tag in ["input", "select", "textarea"]

  defp type(item), do: item |> DOM.attribute("type") |> Kernel.||("") |> DOM.down()

  defp required?(tag, item) do
    DOM.attribute(item, "required") != nil and not (tag == "input" and type(item) in @buttons)
  end

  defp can_disable?(tag),
    do: tag in ~w(button input select textarea fieldset optgroup option)

  defp disabled?("option", tree, index, item) do
    DOM.attribute(item, "disabled") != nil or
      tree |> DOM.parent(index) |> then(&disabled_group?(tree, &1, DOM.item(tree, &1)))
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
  defp disabled_group?(_tree, _index, {:element, _, _, "optgroup", :html, _, _, _} = item),
    do: DOM.attribute(item, "disabled") != nil

  defp disabled_group?(_tree, _index, {:element, _, _, name, :html, _, _, _})
       when name in ~w(select hr datalist option),
       do: false

  defp disabled_group?(tree, index, _item) do
    case DOM.parent(tree, index) do
      nil -> false
      parent -> disabled_group?(tree, parent, DOM.item(tree, parent))
    end
  end

  defp in_legend?(tree, fieldset, index) do
    legend =
      tree
      |> DOM.elements(fieldset)
      |> Enum.find(&match?({:element, _, _, "legend", :html, _, _, _}, DOM.item(tree, &1)))

    legend != nil and index in legend..DOM.last(tree, legend)
  end

  # The last button of a group that is checked when the document comes is the
  # one that stays checked.
  defp last_of_group?(tree, index, item) do
    name = DOM.attribute(item, "name")
    form = form(tree, index, item)

    name in [nil, ""] or
      DOM.find(tree, 0, fn other, at ->
        at > index and match?({:element, _, _, "input", :html, _, _, _}, other) and
          type(other) == "radio" and DOM.attribute(other, "checked") != nil and
          DOM.attribute(other, "name") == name and form(tree, at, other) == form
      end) == nil
  end

  defp form(tree, index, item) do
    form? = &match?({:element, _, _, "form", :html, _, _, _}, &1)

    case DOM.attribute(item, "form") do
      nil ->
        tree |> ancestors(index) |> Enum.find(&form?.(DOM.item(tree, &1)))

      id ->
        found = DOM.find(tree, 0, fn item, _ -> DOM.attribute(item, "id") == id end)
        if found && form?.(DOM.item(tree, found)), do: found
    end
  end

  # "The nearest ancestor select" of an option.
  defp select(tree, index), do: select(tree, DOM.parent(tree, index), false)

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

      {kind, _, _} when kind in [:document, :fragment] ->
        nil

      item ->
        select(tree, elem(item, 1), group)
    end
  end

  # The selectedness setting algorithm.
  defp selected?(tree, select, index, item) do
    attributes = DOM.item(tree, select)
    selected = DOM.attribute(item, "selected") != nil

    if DOM.attribute(attributes, "multiple") != nil do
      selected
    else
      options =
        DOM.find_all(tree, select, fn item, at ->
          match?({:element, _, _, "option", :html, _, _, _}, item) and select(tree, at) == select
        end)

      case Enum.filter(options, &(DOM.attribute(DOM.item(tree, &1), "selected") != nil)) do
        [] ->
          TreeBuilder.size(DOM.attribute(attributes, "size")) == 1 and
            index == Enum.find(options, &(not disabled?("option", tree, &1, DOM.item(tree, &1))))

        selected ->
          index == List.last(selected)
      end
    end
  end
end
