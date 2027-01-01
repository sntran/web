defmodule Web.Internal.HTML.Selector do
  @moduledoc false
  # CSS selectors: a part of Selectors Level 4 that a stream can match, as in
  # Cloudflare Workers. A start tag must be enough to know if an element
  # matches. Thus there are no siblings (`+`, `~`), no `:last-child`, and no
  # `:has()`.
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

  @doc "Reads a selector list. Raises `Web.TypeError` for a selector that is not supported."
  @spec parse(String.t()) :: [t()]
  def parse(selector) do
    case list(selector, [], &complex/1) do
      {selectors, ""} -> selectors
      {_selectors, rest} -> error(rest)
    end
  catch
    {:selector, message} ->
      raise TypeError, "The selector #{inspect(selector)} is not correct: #{message}"
  end

  # A list with commas.
  defp list(text, items, item) do
    {value, rest} = text |> space() |> item.()

    case space(rest) do
      "," <> rest -> list(rest, [value | items], item)
      rest -> {Enum.reverse([value | items]), rest}
    end
  end

  defp complex(text) do
    {first, rest} = compound(text)
    complex(rest, first, [])
  end

  defp complex(text, first, parts) do
    case {text, space(text)} do
      {_, ">" <> rest} ->
        {part, rest} = rest |> space() |> compound()
        complex(rest, first, [{:child, part} | parts])

      {_, <<c, _::binary>>} when c in [?+, ?~] ->
        error("the combinator #{<<c>>} is not supported", nil)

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
  defp type("*|" <> rest), do: name(rest)
  defp type("|*" <> rest), do: {:none, rest}
  defp type("|" <> rest), do: {:none, rest |> name() |> elem(1)}
  defp type("*" <> rest), do: {:any, rest}

  defp type(text) do
    case ident(text) do
      nil -> {nil, text}
      {_name, "|" <> _rest} -> error("a namespace is not supported", nil)
      {name, rest} -> {down(name), rest}
    end
  end

  defp name(text) do
    {name, rest} = ident!(text)
    {down(name), rest}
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

  defp tests("::" <> _rest, _tests), do: error("a pseudo-element is not supported", nil)

  defp tests(":" <> rest, tests) do
    {name, rest} = ident!(rest)
    {test, rest} = pseudo(down(name), rest)
    tests(rest, [test | tests])
  end

  defp tests("/*" <> _ = text, tests) do
    # A comment is not a space.
    case :binary.split(text, "*/") do
      [_, rest] -> tests(rest, tests)
      [_] -> {Enum.reverse(tests), ""}
    end
  end

  defp tests(rest, tests), do: {Enum.reverse(tests), rest}

  # ---- An attribute: "[name operator value case]" ----

  defp attribute("*|" <> rest), do: attribute(rest)
  defp attribute("|" <> rest) when binary_part(rest, 0, 1) != "=", do: attribute(rest)

  defp attribute(text) do
    {name, rest} = ident!(text)
    name = down(name)

    case space(rest) do
      "]" <> rest -> {{:has, name}, rest}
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

    default = if name in @ignore_case, do: :html, else: :exact

    {flag, rest} =
      case space(rest) do
        <<c, rest::binary>> when c in [?i, ?I] -> {:ignore, space(rest)}
        <<c, rest::binary>> when c in [?s, ?S] -> {:exact, space(rest)}
        rest -> {default, rest}
      end

    case rest do
      "]" <> rest -> {{:attribute, operator, name, value, flag}, rest}
      rest -> error(rest)
    end
  end

  # ---- A pseudo-class ----

  defp pseudo("first-child", rest), do: {{:nth_child, 0, 1}, rest}
  defp pseudo("first-of-type", rest), do: {{:nth_of_type, 0, 1}, rest}
  defp pseudo("nth-child", "(" <> rest), do: nth(:nth_child, rest)
  defp pseudo("nth-of-type", "(" <> rest), do: nth(:nth_of_type, rest)

  defp pseudo("not", "(" <> rest) do
    case list(rest, [], &simple/1) do
      {compounds, ")" <> rest} -> {{:not, compounds}, rest}
      {_compounds, rest} -> error(rest)
    end
  end

  defp pseudo(name, _rest), do: error(":#{name} is not supported", nil)

  # In ":not()", a selector has no combinator.
  defp simple(text) do
    case complex(text) do
      {{compound, []}, rest} -> {compound, rest}
      _ -> error("a combinator in :not() is not supported", nil)
    end
  end

  defp nth(kind, text) do
    case :binary.split(text, ")") do
      [formula, rest] ->
        {a, b} = formula |> space() |> String.trim_trailing() |> down() |> formula()
        {{kind, a, b}, rest}

      [_] ->
        error("a \")\" is missing", nil)
    end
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

  # Tells if there is an n >= 0 with a * n == distance.
  defp nth?(distance, 0), do: distance == 0
  defp nth?(distance, a), do: rem(distance, a) == 0 and div(distance, a) >= 0

  defp compare(operator, actual, expected, true),
    do: compare(operator, down(actual), down(expected), false)

  defp compare(:equal, actual, expected, _), do: actual == expected

  defp compare(:dash, actual, expected, _),
    do: actual == expected or String.starts_with?(actual, expected <> "-")

  # An empty value matches nothing with the other operators.
  defp compare(_operator, _actual, "", _), do: false
  defp compare(:includes, actual, expected, _), do: word?(actual, expected)
  defp compare(:prefix, actual, expected, _), do: String.starts_with?(actual, expected)
  defp compare(:suffix, actual, expected, _), do: String.ends_with?(actual, expected)
  defp compare(:substring, actual, expected, _), do: :binary.match(actual, expected) != :nomatch

  # Tells if a list of words with spaces has the word. A word with a space
  # is not a word.
  defp word?(nil, _word), do: false
  defp word?(list, word), do: not spaced?(word) and word_at?(list, word, byte_size(word))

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
