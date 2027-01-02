defmodule Web.Internal.HTML.Selector do
  @moduledoc false
  # The selectors of CSS: Selectors Level 4.
  #
  # `parse/1` is for a stream, as in Cloudflare Workers. A start tag must be
  # enough to know if an element matches. Thus it refuses siblings (`+`, `~`),
  # `:last-child`, `:has()`, and the others. `parse_all/1` is for a tree, and
  # `Web.Internal.DOM.Query` finds its elements.
  #
  # `parse/1` gives a list of the alternatives ("a, b"). An alternative is
  # `{compound, rest}`, where `rest` is a list of `{combinator, compound}` and
  # a combinator is `:child` or `:descendant`. A compound is `{tag, tests}`: a
  # name in lower case, `:any` or `:none`, and a list of:
  #
  #     {:id, value}  {:class, value}  {:has, name}
  #     {:attribute, operator, name, value, case}
  #     {:nth_child, a, b}  {:nth_of_type, a, b}  {:not, [compound]}
  #
  # The case of an attribute is `:exact`, `:ignore`, or `:html`: the HTML
  # Standard ignores the case of some attributes of HTML elements.
  #
  # In the result of `parse_all/1`, the last compound of an alternative is the
  # first one, a name with an upper case letter is
  # `{name, name in lower case}`, and there are more
  # combinators (`:next`, `:subsequent`) and tests:
  #
  #     {:nth_child, a, b, alternatives | nil}  {:nth_last_child, a, b, ...}
  #     {:nth_last_of_type, a, b}  {:not, alternatives}  {:is, alternatives}
  #     {:relative, [[{combinator, compound}]]}  {:lang, [range]}
  #     {:pseudo, name}
  #     :never  :pseudo_element
  #
  # An alternative of `:has()` is a list of steps from the left to the right.

  alias Web.DOMException
  alias Web.TypeError

  @type compound :: {String.t() | :any | :none, [tuple()]}
  @type t :: {compound(), [{:child | :descendant, compound()}]}

  # HTML Standard, section 4.16.1 "Case-sensitivity of the class attribute...".
  @ignore_case ~w(accept accept-charset align alink axis bgcolor charset checked clear
    codetype color compact declare defer dir direction disabled enctype face frame hreflang
    http-equiv lang language link media method multiple nohref noresize noshade nowrap readonly
    rel rev rules scope scrolling selected shape target text type valign valuetype vlink)

  @operators %{
    ?~ => :includes,
    ?| => :dash,
    ?^ => :prefix,
    ?$ => :suffix,
    ?* => :substring
  }

  defguardp space?(c) when c in [?\s, ?\t, ?\n, ?\r, ?\f]
  defguardp digit?(c) when c in ?0..?9
  defguardp hex?(c) when c in ?0..?9 or c in ?a..?f or c in ?A..?F
  defguardp start?(c) when c in ?a..?z or c in ?A..?Z or c == ?_ or c >= 0x80

  # Pseudo-classes that need only the element and its tree.
  @pseudo ~w(root scope empty only-child only-of-type link any-link checked disabled enabled
    required optional open defined)
  # Pseudo-classes of a state that no element of the library has.
  @states ~w(hover active focus focus-visible focus-within visited target current past future
    popover-open modal fullscreen picture-in-picture user-valid user-invalid autofill host)
  @not_supported ~w(valid invalid in-range out-of-range default indeterminate placeholder-shown
    read-only read-write playing paused seeking buffering stalled muted volume-locked dir)
  @pseudo_elements ~w(before after first-line first-letter marker placeholder selection backdrop
    file-selector-button details-content cue target-text search-text spelling-error grammar-error
    view-transition picker-icon checkmark)

  @doc """
  Reads the selector list of a stream. Raises `Web.TypeError` for a selector
  that is not correct, or that a stream cannot match.
  """
  @spec parse(String.t()) :: [t()]
  def parse(selector) do
    selector |> read() |> Enum.map(&stream/1)
  catch
    {:selector, message} ->
      raise TypeError, "The selector #{inspect(selector)} is not correct: #{message}"
  end

  @doc "Reads the selector list of a tree. Raises `Web.DOMException`."
  @spec parse_all(String.t()) :: [tuple()]
  def parse_all(selector) do
    selector |> read() |> Enum.map(&from_right/1)
  catch
    {:selector, message} ->
      raise DOMException,
        name: "SyntaxError",
        message: "The selector #{inspect(selector)} is not correct: #{message}"
  end

  defp read(selector) do
    case list(selector, [], &complex/1) do
      {selectors, ""} -> selectors
      {_selectors, rest} -> error(rest)
    end
  end

  # ---- The two results ----

  # The parser gives the compounds from the left to the right.
  defp from_right({first, parts}) do
    first = tree(first)
    parts = for {combinator, compound} <- parts, do: {combinator, tree(compound)}

    {last, rest} =
      Enum.reduce(parts, {first, []}, fn {combinator, compound}, {left, rest} ->
        {compound, [{combinator, left} | rest]}
      end)

    {last, rest}
  end

  defp tree({tag, tests}) do
    tag = if is_atom(tag), do: tag, else: tree_name(tag)
    {tag, Enum.map(tests, &tree_test/1)}
  end

  defp tree_test({:has, name}), do: {:has, tree_name(name)}

  defp tree_test({:attribute, operator, name, value, flag}),
    do: {:attribute, operator, tree_name(name), value, flag}

  defp tree_test({:relative, alternatives}) do
    steps = fn {:anchor, parts} ->
      for {combinator, compound} <- parts, do: {combinator, tree(compound)}
    end

    {:relative, Enum.map(alternatives, steps)}
  end

  defp tree_test({kind, alternatives}) when kind in [:not, :is],
    do: {kind, Enum.map(alternatives, &from_right/1)}

  defp tree_test({kind, a, b, [_ | _] = alternatives}),
    do: {kind, a, b, Enum.map(alternatives, &from_right/1)}

  defp tree_test(test), do: test

  defp tree_name(name) do
    lower = down(name)
    if lower == name, do: name, else: {name, lower}
  end

  defp stream({first, parts}), do: {stream_compound(first), Enum.map(parts, &stream_part/1)}

  defp stream_part({combinator, compound}) when combinator in [:child, :descendant],
    do: {combinator, stream_compound(compound)}

  defp stream_part({:next, _}), do: error("the combinator + is not supported", nil)
  defp stream_part({:subsequent, _}), do: error("the combinator ~ is not supported", nil)

  defp stream_compound({tag, tests}) do
    tag = if is_atom(tag), do: tag, else: down(tag)
    {tag, Enum.map(tests, &stream_test/1)}
  end

  defp stream_test({:has, name}), do: {:has, down(name)}

  defp stream_test({:attribute, operator, name, value, flag}),
    do: {:attribute, operator, down(name), value, flag}

  defp stream_test({:nth_child, a, b, nil}), do: {:nth_child, a, b}

  defp stream_test({:not, alternatives}) do
    compounds =
      for {compound, rest} <- alternatives do
        if rest != [], do: error("a combinator in :not() is not supported", nil)
        stream_compound(compound)
      end

    {:not, compounds}
  end

  defp stream_test({kind, _} = test) when kind in [:id, :class], do: test
  defp stream_test({:nth_of_type, _, _} = test), do: test
  defp stream_test(:pseudo_element), do: error("a pseudo-element is not supported", nil)
  defp stream_test(:never), do: error("the state of an element is not supported", nil)
  defp stream_test({:pseudo, name}), do: error(":#{name} is not supported", nil)

  defp stream_test(test) do
    name =
      case elem(test, 0) do
        :nth_child -> "nth-child(of)"
        :relative -> "has"
        kind -> kind |> Atom.to_string() |> String.replace("_", "-")
      end

    error(":#{name} is not supported", nil)
  end

  # ---- A list with commas ----

  defp list(text, items, item) do
    {value, rest} = text |> space() |> item.()

    case space(rest) do
      "," <> rest -> list(rest, [value | items], item)
      rest -> {Enum.reverse([value | items]), rest}
    end
  end

  # The list of a pseudo-class, up to its ")". The end of the selector closes
  # each part that is open.
  defp arguments(text, item) do
    case list(text, [], item) do
      {items, ")" <> rest} -> {items, rest}
      {items, ""} -> {items, ""}
      {_items, rest} -> error(rest)
    end
  end

  defp complex(text) do
    {first, rest} = compound(text)
    complex(rest, first, [])
  end

  # A selector of ":has()", which can start with a combinator.
  defp relative(text) do
    {combinator, rest} =
      case text do
        ">" <> rest -> {:child, space(rest)}
        "+" <> rest -> {:next, space(rest)}
        "~" <> rest -> {:subsequent, space(rest)}
        rest -> {:descendant, rest}
      end

    {{first, parts}, rest} = complex(rest)
    {{:anchor, [{combinator, first} | parts]}, rest}
  end

  defp complex(text, first, parts) do
    case {text, space(text)} do
      {_, <<c, rest::binary>>} when c in [?>, ?+, ?~] ->
        {part, rest} = rest |> space() |> compound()
        combinator = %{?> => :child, ?+ => :next, ?~ => :subsequent}[c]
        complex(rest, first, [{combinator, part} | parts])

      {_, <<c, _::binary>> = rest} when c in [?,, ?)] ->
        {{first, Enum.reverse(parts)}, rest}

      {_, ""} ->
        {{first, Enum.reverse(parts)}, ""}

      {same, same} ->
        error(same)

      {_, rest} ->
        {part, rest} = compound(rest)
        complex(rest, first, [{:descendant, part} | parts])
    end
  end

  # ---- A compound: "a#id.class[name]:not(b)" ----

  defp compound(text) do
    {tag, rest} = type(text)
    {tests, rest} = tests(rest, [])
    if tag == nil and tests == [], do: error(text)
    {{tag || :any, tests}, rest}
  end

  defp type("*|*" <> rest), do: {:any, rest}
  defp type("*|" <> rest), do: ident!(rest)
  defp type("|*" <> rest), do: {:none, rest}
  defp type("|" <> rest), do: {:none, rest |> ident!() |> elem(1)}
  defp type("*" <> rest), do: {:any, rest}

  defp type(text) do
    case ident(text) do
      nil -> {nil, text}
      {_name, "|" <> _rest} -> error("a namespace is not supported", nil)
      {name, rest} -> {name, rest}
    end
  end

  defp tests("#" <> rest, tests) do
    {name, rest} = ident!(rest)
    tests(rest, [{:id, name} | tests])
  end

  defp tests("." <> rest, tests) do
    {name, rest} = ident!(rest)
    tests(rest, [{:class, name} | tests])
  end

  defp tests("[" <> rest, tests) do
    {test, rest} = rest |> space() |> attribute()
    tests(rest, [test | tests])
  end

  # No element of a tree is a pseudo-element. It is the end of its compound.
  defp tests("::" <> rest, tests) do
    {name, rest} = ident!(rest)
    name = down(name)

    if name in @pseudo_elements or String.starts_with?(name, "-webkit-"),
      do: pseudo_element(rest, tests),
      else: error("::#{name} is not known", nil)
  end

  defp tests(":" <> rest, tests) do
    {name, rest} = ident!(rest)

    case down(name) do
      name when name in ["before", "after", "first-line", "first-letter"] ->
        pseudo_element(rest, tests)

      name ->
        {test, rest} = pseudo(name, rest)
        tests(rest, [test | tests])
    end
  end

  defp tests("/*" <> _ = text, tests) do
    # A comment is not a space.
    case :binary.split(text, "*/") do
      [_, rest] -> tests(rest, tests)
      [_] -> {Enum.reverse(tests), ""}
    end
  end

  defp tests(rest, tests), do: {Enum.reverse(tests), rest}

  defp pseudo_element(rest, tests) do
    case space(rest) do
      <<c, _::binary>> when c not in [?,, ?)] -> error(rest)
      _ -> {Enum.reverse([:pseudo_element | tests]), rest}
    end
  end

  # ---- An attribute: "[name operator value case]" ----

  defp attribute("*|" <> rest), do: attribute(rest)
  defp attribute("|" <> rest) when binary_part(rest, 0, 1) != "=", do: attribute(rest)

  defp attribute(text) do
    {name, rest} = ident!(text)

    case space(rest) do
      "]" <> rest -> {{:has, name}, rest}
      "" -> {{:has, name}, ""}
      "=" <> rest -> value(:equal, name, rest)
      <<c, ?=, rest::binary>> when is_map_key(@operators, c) -> value(@operators[c], name, rest)
      "|" <> _rest -> error("a namespace is not supported", nil)
      rest -> error(rest)
    end
  end

  defp value(operator, name, text) do
    {value, rest} =
      case space(text) do
        <<quote, rest::binary>> when quote in [?", ?'] -> string(rest, quote, "")
        rest -> ident!(rest)
      end

    {flag, rest} = rest |> space() |> flag(name)

    case rest do
      "]" <> rest -> {{:attribute, operator, name, value, flag}, rest}
      "" -> {{:attribute, operator, name, value, flag}, ""}
      rest -> error(rest)
    end
  end

  defp flag(<<c, rest::binary>>, _name) when c in [?i, ?I], do: {:ignore, space(rest)}
  defp flag(<<c, rest::binary>>, _name) when c in [?s, ?S], do: {:exact, space(rest)}
  defp flag(rest, name), do: {if(down(name) in @ignore_case, do: :html, else: :exact), rest}

  # ---- A pseudo-class ----

  defp pseudo("first-child", rest), do: {{:nth_child, 0, 1, nil}, rest}
  defp pseudo("last-child", rest), do: {{:nth_last_child, 0, 1, nil}, rest}
  defp pseudo("first-of-type", rest), do: {{:nth_of_type, 0, 1}, rest}
  defp pseudo("last-of-type", rest), do: {{:nth_last_of_type, 0, 1}, rest}

  defp pseudo("nth-child", "(" <> rest), do: nth(:nth_child, rest)
  defp pseudo("nth-last-child", "(" <> rest), do: nth(:nth_last_child, rest)

  defp pseudo("nth-of-type", "(" <> rest) do
    {{a, b}, rest} = nth(rest)
    {{:nth_of_type, a, b}, rest}
  end

  defp pseudo("nth-last-of-type", "(" <> rest) do
    {{a, b}, rest} = nth(rest)
    {{:nth_last_of_type, a, b}, rest}
  end

  defp pseudo("not", "(" <> rest) do
    {alternatives, rest} = arguments(rest, &complex/1)
    {{:not, no_pseudo_element(alternatives)}, rest}
  end

  defp pseudo("has", "(" <> rest) do
    {alternatives, rest} = arguments(rest, &relative/1)
    {{:relative, alternatives |> no_pseudo_element() |> Enum.map(&no_relative/1)}, rest}
  end

  # A list that forgives: a selector that is not correct matches nothing.
  defp pseudo(name, "(" <> rest) when name in ["is", "where"] do
    {texts, rest} = split(rest, 0, "", [])

    alternatives =
      Enum.flat_map(texts, fn text ->
        forgive(fn -> text |> read() |> Enum.reject(&pseudo_element?/1) end)
      end)

    {{:is, alternatives}, rest}
  end

  defp pseudo("lang", "(" <> rest) do
    {ranges, rest} =
      arguments(rest, fn
        <<quote, rest::binary>> when quote in [?", ?'] -> string(rest, quote, "")
        rest -> range(rest)
      end)

    {{:lang, ranges}, rest}
  end

  defp pseudo(name, "(" <> rest) when name in ["state", "host", "host-context"] do
    {_texts, rest} = split(rest, 0, "", [])
    {:never, rest}
  end

  defp pseudo(name, rest) when name in @pseudo,
    do: {{:pseudo, name}, no_arguments(name, rest)}

  defp pseudo(name, rest) when name in @states, do: {:never, no_arguments(name, rest)}

  defp pseudo(name, _rest) when name in @not_supported,
    do: error(":#{name} is not supported", nil)

  defp pseudo(name, _rest), do: error(":#{name} is not known", nil)

  defp no_arguments(name, "(" <> _), do: error(":#{name} has no argument", nil)
  defp no_arguments(_name, rest), do: rest

  defp no_pseudo_element(alternatives) do
    if Enum.any?(alternatives, &pseudo_element?/1),
      do: error("a pseudo-element is not possible here", nil),
      else: alternatives
  end

  # A `:has()` in a `:has()` is an error, and `:is()` forgives it.
  defp no_relative({first, parts}) do
    parts = for {combinator, compound} <- parts, do: {combinator, no_relative_compound(compound)}
    {no_relative_compound(first), parts}
  end

  defp no_relative_compound(:anchor), do: :anchor

  defp no_relative_compound({tag, tests}) do
    tests =
      Enum.map(tests, fn
        {:relative, _} ->
          error(":has() in :has()", nil)

        {:is, alternatives} ->
          {:is, Enum.flat_map(alternatives, &forgive(fn -> [no_relative(&1)] end))}

        {:not, alternatives} ->
          {:not, Enum.map(alternatives, &no_relative/1)}

        {kind, a, b, [_ | _] = alternatives} ->
          {kind, a, b, Enum.map(alternatives, &no_relative/1)}

        test ->
          test
      end)

    {tag, tests}
  end

  defp forgive(read) do
    read.()
  catch
    {:selector, _message} -> []
  end

  # The last compound has the pseudo-element, if there is one.
  defp pseudo_element?({first, parts}) do
    {_combinator, {_tag, tests}} = List.last(parts, {nil, first})
    :pseudo_element in tests
  end

  # "*-CH" or "en" with no quotes.
  defp range("*" <> rest) do
    case ident(rest) do
      nil -> {"*", rest}
      {name, rest} -> {"*" <> name, rest}
    end
  end

  defp range(rest), do: ident!(rest)

  # The parts of an argument between its commas, up to its ")".
  defp split(text, depth, part, parts) do
    case text do
      "" ->
        {[part | parts], ""}

      ")" <> rest when depth == 0 ->
        {[part | parts], rest}

      "," <> rest when depth == 0 ->
        split(rest, 0, "", [part | parts])

      <<?\\, c, rest::binary>> ->
        split(rest, depth, <<part::binary, ?\\, c>>, parts)

      <<c, rest::binary>> when c in [?(, ?[] ->
        split(rest, depth + 1, <<part::binary, c>>, parts)

      <<c, rest::binary>> when c in [?), ?]] ->
        split(rest, depth - 1, <<part::binary, c>>, parts)

      <<quote, rest::binary>> when quote in [?", ?'] ->
        split_string(rest, quote, depth, part, parts)

      <<c, rest::binary>> ->
        split(rest, depth, <<part::binary, c>>, parts)
    end
  end

  defp split_string(text, quote, depth, part, parts) do
    {_value, rest} = string(text, quote, "")
    size = byte_size(text) - byte_size(rest)
    split(rest, depth, <<part::binary, quote, binary_part(text, 0, size)::binary>>, parts)
  end

  # "An+B of S".
  defp nth(kind, text) do
    case Regex.run(~r/\A([^()"']*?\s)of(?=[\s.#:*\[])/i, text) do
      [all, formula] ->
        {a, b} = formula |> space() |> String.trim_trailing() |> down() |> formula()
        rest = binary_part(text, byte_size(text), byte_size(all) - byte_size(text))
        {alternatives, rest} = arguments(rest, &complex/1)
        {{kind, a, b, alternatives}, rest}

      nil ->
        {{a, b}, rest} = nth(text)
        {{kind, a, b, nil}, rest}
    end
  end

  defp nth(text) do
    {formula, rest} =
      case :binary.split(text, ")") do
        [formula, rest] -> {formula, rest}
        [formula] -> {formula, ""}
      end

    {formula |> space() |> String.trim_trailing() |> down() |> formula(), rest}
  end

  # "An+B", "odd" or "even".
  defp formula("odd"), do: {2, 1}
  defp formula("even"), do: {2, 0}

  defp formula(text) do
    {sign, rest} = sign(text)
    {digits, rest} = digits(rest, "")

    case rest do
      "" when digits != "" -> {0, sign * String.to_integer(digits)}
      "n" -> {sign * number(digits), 0}
      "n" <> rest -> {sign * number(digits), offset(space(rest))}
      _ -> error("the formula #{inspect(text)} is not correct", nil)
    end
  end

  defp offset(<<c, rest::binary>>) when c in [?+, ?-] do
    case rest |> space() |> digits("") do
      {digits, ""} when digits != "" -> if(c == ?-, do: -1, else: 1) * String.to_integer(digits)
      _ -> error("the formula is not correct", nil)
    end
  end

  defp offset(_rest), do: error("the formula is not correct", nil)

  defp sign("-" <> rest), do: {-1, rest}
  defp sign("+" <> rest), do: {1, rest}
  defp sign(rest), do: {1, rest}

  defp number(""), do: 1
  defp number(digits), do: String.to_integer(digits)

  defp digits(<<c, rest::binary>>, digits) when digit?(c), do: digits(rest, <<digits::binary, c>>)
  defp digits(rest, digits), do: {digits, rest}

  # ---- The tokens of CSS ----

  defp space(<<c, rest::binary>>) when space?(c), do: space(rest)

  defp space("/*" <> rest) do
    case :binary.split(rest, "*/") do
      [_, rest] -> space(rest)
      [_] -> ""
    end
  end

  defp space(rest), do: rest

  defp ident!(text), do: ident(text) || error(text)

  defp ident("--" <> rest), do: ident(rest, "--")
  defp ident(<<?-, c, _::binary>> = text) when start?(c) or c == ?\\, do: ident(text, "")
  defp ident(<<c, _::binary>> = text) when start?(c), do: ident(text, "")
  defp ident(<<?\\, c, _::binary>> = text) when c != ?\n, do: ident(text, "")
  defp ident(_text), do: nil

  defp ident(<<c, rest::binary>>, acc) when start?(c) or digit?(c) or c == ?-,
    do: ident(rest, <<acc::binary, c>>)

  defp ident(<<?\\, c, _::binary>> = text, acc) when c != ?\n do
    "\\" <> rest = text
    {character, rest} = escape(rest)
    ident(rest, acc <> character)
  end

  defp ident(rest, acc), do: {acc, rest}

  defp string("", _quote, acc), do: {acc, ""}
  defp string(<<quote, rest::binary>>, quote, acc), do: {acc, rest}
  defp string(<<"\\\n", rest::binary>>, quote, acc), do: string(rest, quote, acc)

  defp string(<<?\\, rest::binary>>, quote, acc) when rest != "" do
    {character, rest} = escape(rest)
    string(rest, quote, acc <> character)
  end

  defp string(<<c, rest::binary>>, quote, acc) when c not in [?\n, ?\\],
    do: string(rest, quote, <<acc::binary, c>>)

  defp string(_rest, _quote, _acc), do: error("a string has no end", nil)

  # An escape has one to six hexadecimal digits and one space, or a character.
  defp escape(<<c, _::binary>> = text) when hex?(c) do
    {digits, rest} = hex(text, "")

    rest =
      case rest do
        "\r\n" <> rest -> rest
        <<c, rest::binary>> when space?(c) -> rest
        rest -> rest
      end

    case String.to_integer(digits, 16) do
      n when n == 0 or n > 0x10FFFF or n in 0xD800..0xDFFF -> {"\u{FFFD}", rest}
      n -> {<<n::utf8>>, rest}
    end
  end

  defp escape(<<character::utf8, rest::binary>>), do: {<<character::utf8>>, rest}
  defp escape(rest), do: error(rest)

  defp hex(<<c, rest::binary>>, digits) when hex?(c) and byte_size(digits) < 6,
    do: hex(rest, <<digits::binary, c>>)

  defp hex(rest, digits), do: {digits, rest}

  defp down(name), do: String.downcase(name, :ascii)

  @spec error(String.t()) :: no_return()
  defp error(""), do: error("it ends too early", nil)
  defp error(rest), do: error("#{inspect(rest)} is not expected", nil)
  defp error(message, nil), do: throw({:selector, message})

  # ---- The match of an element ----

  @doc """
  Tells if an element passes all the tests of a compound. `element` is
  `{value, html?, index, type_index}`: a function that gives the value of an
  attribute or `nil`, if the element is an HTML element, and its place, from 1,
  between its siblings and between its siblings of the same type.
  """
  @spec tests?([tuple()], String.t(), tuple()) :: boolean()
  def tests?([test | rest], name, element),
    do: test?(test, name, element) and tests?(rest, name, element)

  def tests?([], _name, _element), do: true

  defp test?({:id, id}, _name, {value, _, _, _}), do: value.("id") == id

  defp test?({:class, class}, _name, {value, _, _, _}), do: word?(value.("class"), class)

  defp test?({:has, attribute}, _name, {value, _, _, _}), do: value.(attribute) != nil

  defp test?({:attribute, operator, attribute, expected, flag}, _name, {value, html, _, _}) do
    case value.(attribute) do
      nil -> false
      actual -> compare(operator, actual, expected, flag == :ignore or (flag == :html and html))
    end
  end

  defp test?({:nth_child, a, b}, _name, {_, _, index, _}), do: nth?(index - b, a)
  defp test?({:nth_of_type, a, b}, _name, {_, _, _, index}), do: nth?(index - b, a)

  defp test?({:not, compounds}, name, element) do
    not Enum.any?(compounds, fn {tag, tests} ->
      (tag == :any or tag == name) and tests?(tests, name, element)
    end)
  end

  @doc "Tells if there is an n >= 0 with a * n == distance."
  @spec nth?(integer(), integer()) :: boolean()
  def nth?(distance, 0), do: distance == 0
  def nth?(distance, a), do: rem(distance, a) == 0 and div(distance, a) >= 0

  @doc "Compares the value of an attribute. The last argument tells to ignore the case."
  @spec compare(atom(), String.t(), String.t(), boolean()) :: boolean()
  def compare(operator, actual, expected, true),
    do: compare(operator, down(actual), down(expected), false)

  def compare(:equal, actual, expected, _), do: actual == expected

  def compare(:dash, actual, expected, _),
    do: actual == expected or String.starts_with?(actual, expected <> "-")

  # An empty value matches nothing with the other operators.
  def compare(_operator, _actual, "", _), do: false
  def compare(:includes, actual, expected, _), do: word?(actual, expected)
  def compare(:prefix, actual, expected, _), do: String.starts_with?(actual, expected)
  def compare(:suffix, actual, expected, _), do: String.ends_with?(actual, expected)
  def compare(:substring, actual, expected, _), do: :binary.match(actual, expected) != :nomatch

  @doc "Tells if a list of words with spaces has the word. A word with a space is not a word."
  @spec word?(String.t() | nil, String.t()) :: boolean()
  def word?(nil, _word), do: false
  def word?(list, word), do: not spaced?(word) and word_at?(list, word, byte_size(word))

  defp word_at?(list, word, size) do
    case list do
      <<^word::binary-size(^size)>> -> true
      <<^word::binary-size(^size), c, _::binary>> when space?(c) -> true
      _ -> next_word?(list, word, size)
    end
  end

  defp next_word?(<<c, rest::binary>>, word, size) when space?(c), do: word_at?(rest, word, size)
  defp next_word?(<<_, rest::binary>>, word, size), do: next_word?(rest, word, size)
  defp next_word?(<<>>, _word, _size), do: false

  defp spaced?(<<c, _::binary>>) when space?(c), do: true
  defp spaced?(<<_, rest::binary>>), do: spaced?(rest)
  defp spaced?(<<>>), do: false
end
