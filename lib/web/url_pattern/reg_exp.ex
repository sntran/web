defmodule Web.URLPattern.RegExp do
  @moduledoc false

  # The URL Pattern Standard compiles each regular expression with
  # "RegExpCreate(regular expression string, flags)", and the flags are "v"
  # or "vi". This module reads the source text with the syntax of
  # ECMAScript for the flag `v`, and refuses the source text that ECMAScript
  # refuses. It gives two results:
  #
  #   * the same expression in the syntax of PCRE2 for `:re`;
  #   * a tree of the expression for `Web.URLPattern.PikeVM`.
  #
  # The two syntaxes are different, for example:
  #
  #   * `.` does not match a line terminator in ECMAScript. `\s` matches
  #     the white space and the line terminators of Unicode.
  #   * `\uFFFF`, `\u{1F600}`, and `\v` are escapes of ECMAScript. PCRE2
  #     writes `\x{FFFF}` and `\x{0B}`.
  #   * An escape such as `\H` or `\A`, a lone `{` or `}`, and a group such
  #     as `(?R)` are not valid in ECMAScript.
  #   * A class can contain classes, and can use the operators `&&`
  #     (intersection) and `--` (subtraction). This module writes these
  #     classes with lookaheads, for example `[[a-z]--[aeiou]]` becomes
  #     `(?:(?![aeiou])[a-z])`.
  #   * With the flag `m` of a modifier group, `^` and `$` find each line
  #     terminator of ECMAScript. This module writes them with lookarounds,
  #     because the newline setting of PCRE2 finds a line feed only.
  #
  # Each error raises `Web.TypeError`: the Standard catches the exception of
  # RegExpCreate and throws a `TypeError`. The message tells the reason and
  # the place: the character of the error, from 1, in code points.
  #
  # The match
  #
  # `:re` backtracks: a pattern such as `^/([^/]+?)\.([^/]+?)$` costs
  # quadratic time on a path of many dots, and `((?:a+)+)` costs
  # exponential time. Thus `exec/2` matches with the Pike VM of
  # `Web.URLPattern.PikeVM`, which costs linear time in the length of the
  # input. The Pike VM cannot match a backreference, a lookaround, or a
  # class with a string of more or less than one character, and it does
  # not take a program that is too large (a quantifier with a large count).
  # For such a pattern, `exec/2` uses `:re` with a step limit (the setting
  # `url_pattern_match_limit`), and raises `Web.RangeError` at the limit.
  # It never gives a wrong result.
  #
  # The Pike VM has the same limit: the time also grows with the count of the
  # states of the pattern, and the pattern can come from a different person
  # than the author of the program. A step of the Pike VM is one state at one
  # character, and it takes more time than a step of `:re`. A usual pattern
  # has some steps for each character, thus a long input, such as a `data:`
  # URL of megabytes, can always use some steps for each byte.
  #
  # A pattern where `:re` gives the same result as ECMAScript is "safe":
  # no quantifier repeats a group that captures, and no quantifier with an
  # optional iteration repeats an atom that can match the empty string.
  # For a safe pattern, `exec/2` uses `:re` first, with a small step limit,
  # because `:re` is faster on usual inputs. At this limit, the Pike VM
  # gives the result. Thus the cost of a match is linear time, and a
  # constant.

  import Bitwise

  alias Web.URLPattern.{Parser, PikeVM}

  @line_terminators [{?\n, ?\n}, {?\r, ?\r}, {0x2028, 0x2029}]
  @line_terminator_text "\\x{A}\\x{D}\\x{2028}\\x{2029}"

  # WhiteSpace and LineTerminator of ECMAScript, for `\s`.
  @white_space [
    {0x09, 0x0D},
    {0x20, 0x20},
    {0xA0, 0xA0},
    {0x1680, 0x1680},
    {0x2000, 0x200A},
    {0x2028, 0x2029},
    {0x202F, 0x202F},
    {0x205F, 0x205F},
    {0x3000, 0x3000},
    {0xFEFF, 0xFEFF}
  ]

  @digits [{?0, ?9}]
  @word_characters [{?0, ?9}, {?A, ?Z}, {?_, ?_}, {?a, ?z}]

  @syntax_characters ~c"^$\\.*+?()[]{}|"
  @class_syntax_characters ~c"()[]{}/-\\|"
  @class_reserved_punctuators ~c"&-!#%,:;<=>@`~"
  @class_double_punctuators ~c"&!#$%*+,.:;<=>?@^`~"

  # The step limit of `:re` for a safe pattern. At the limit, the Pike VM
  # gives the result. 10,000 steps take approximately 0.2 ms.
  @fast_match_limit 10_000

  # The default step limit of `:re` for a pattern that the Pike VM cannot
  # match. 1,000,000 steps take approximately 20 ms.
  @default_match_limit 1_000_000

  # The steps of the Pike VM that a match can use for each byte of the input,
  # when these are more than the limit.
  @steps_for_each_byte 32

  @general_categories %{
    "Cased_Letter" => "LC",
    "Close_Punctuation" => "Pe",
    "Connector_Punctuation" => "Pc",
    "Control" => "Cc",
    "Currency_Symbol" => "Sc",
    "Dash_Punctuation" => "Pd",
    "Decimal_Number" => "Nd",
    "Enclosing_Mark" => "Me",
    "Final_Punctuation" => "Pf",
    "Format" => "Cf",
    "Initial_Punctuation" => "Pi",
    "Letter" => "L",
    "Letter_Number" => "Nl",
    "Line_Separator" => "Zl",
    "Lowercase_Letter" => "Ll",
    "Mark" => "M",
    "Math_Symbol" => "Sm",
    "Modifier_Letter" => "Lm",
    "Modifier_Symbol" => "Sk",
    "Nonspacing_Mark" => "Mn",
    "Number" => "N",
    "Open_Punctuation" => "Ps",
    "Other" => "C",
    "Other_Letter" => "Lo",
    "Other_Number" => "No",
    "Other_Punctuation" => "Po",
    "Other_Symbol" => "So",
    "Paragraph_Separator" => "Zp",
    "Private_Use" => "Co",
    "Punctuation" => "P",
    "Separator" => "Z",
    "Space_Separator" => "Zs",
    "Spacing_Mark" => "Mc",
    "Surrogate" => "Cs",
    "Symbol" => "S",
    "Titlecase_Letter" => "Lt",
    "Unassigned" => "Cn",
    "Uppercase_Letter" => "Lu",
    "digit" => "Nd",
    "punct" => "P",
    "Combining_Mark" => "M"
  }

  @typedoc """
  A compiled regular expression: the PCRE2 expression, the program of the
  Pike VM (`nil` for a pattern that the Pike VM cannot match), `fast` (the
  pattern is safe for `:re` first), and the count of the groups.
  """
  @type t :: %{
          pcre: :re.mp(),
          program: PikeVM.program() | nil,
          fast: boolean(),
          groups: non_neg_integer()
        }

  @doc false
  # Compiles the source text of an ECMAScript regular expression with the
  # flag `v`, and the flag `i` when `ignore_case` is true.
  @spec compile!(String.t(), boolean()) :: t()
  def compile!(source, ignore_case) do
    case compile(source, ignore_case) do
      {:ok, regex} -> regex
      {:error, position, reason} -> raise Web.TypeError, message(source, position, reason)
    end
  end

  @doc false
  # Compiles as `compile!/2`, and returns `{:ok, regex}` or `{:error,
  # position, reason}`. The position is the index of the code point of the
  # error in the source text, or `nil`.
  @spec compile(String.t(), boolean()) ::
          {:ok, t()} | {:error, non_neg_integer() | nil, String.t()}
  def compile(source, ignore_case) do
    with {:ok, {text, tree, state}} <- parse(source, ignore_case, true),
         {:ok, pcre} <- pcre(text, ignore_case) do
      program = if state.backtrack, do: nil, else: PikeVM.compile(tree, state.groups)

      {:ok,
       %{
         pcre: pcre,
         program: program,
         fast: program != nil and program.safe,
         groups: state.groups
       }}
    end
  end

  # PCRE2 refuses some expressions that ECMAScript permits, for example a
  # lookbehind with no maximum length.
  defp pcre(text, ignore_case) do
    options = [:unicode, :dollar_endonly] ++ if(ignore_case, do: [:caseless], else: [])

    case :re.compile(text, options) do
      {:ok, pcre} -> {:ok, pcre}
      {:error, {reason, _position}} -> {:error, nil, "PCRE2 refuses it (#{reason})"}
    end
  end

  @doc false
  # The error of the source text of a part of a pattern, as `{position,
  # reason}`, or `nil`. It does not examine the references to the groups:
  # the regular expression of a part can refer to a group of another part.
  # Thus PCRE2 examines only a part with no reference.
  @spec part_error(String.t(), boolean()) :: {non_neg_integer() | nil, String.t()} | nil
  def part_error(source, ignore_case) do
    with {:ok, {text, _tree, state}} <- parse(source, ignore_case, false),
         true <- state.backreferences == [] and state.named_references == [],
         {:ok, _pcre} <- pcre(text, ignore_case) do
      nil
    else
      false -> nil
      {:error, position, reason} -> {position, reason}
    end
  end

  @doc false
  # The message of an error of a regular expression.
  @spec message(String.t(), non_neg_integer() | nil, String.t()) :: String.t()
  def message(source, position, reason),
    do:
      "The regular expression #{inspect(source)} is not valid" <>
        "#{Parser.place(source, position)}: #{reason}."

  @doc false
  # "RegExpBuiltinExec" from the index 0: returns the start and the length
  # (in bytes) of the match and of each group, with `{-1, 0}` for a group
  # that does not take part in the match. The list can end before the last
  # groups that do not take part. Raises `Web.RangeError` when the match
  # needs more steps than the setting `url_pattern_match_limit`.
  @spec exec(t(), String.t()) :: {:match, [{integer(), non_neg_integer()}]} | :nomatch
  def exec(%{program: nil, pcre: pcre}, input) do
    limit = match_limit()

    case :re.run(input, pcre, [:report_errors, {:match_limit, limit}, {:capture, :all, :index}]) do
      {:error, _limit} -> too_many_steps(limit)
      result -> result
    end
  end

  def exec(%{fast: true, pcre: pcre} = regex, input) do
    options = [:report_errors, {:match_limit, @fast_match_limit}, {:capture, :all, :index}]

    case :re.run(input, pcre, options) do
      {:error, _limit} -> pike(regex.program, input)
      result -> result
    end
  end

  def exec(%{program: program}, input), do: pike(program, input)

  defp pike(program, input) do
    limit = max(match_limit(), @steps_for_each_byte * byte_size(input))

    case PikeVM.run(program, input, limit) do
      :limit -> too_many_steps(limit)
      result -> result
    end
  end

  defp match_limit, do: Application.get_env(:web, :url_pattern_match_limit, @default_match_limit)

  defp too_many_steps(limit) do
    raise Web.RangeError,
          "The regular expression needs more than #{limit} steps for this input " <>
            "(the setting url_pattern_match_limit)."
  end

  @doc false
  # Returns the PCRE2 source text of an ECMAScript regular expression.
  @spec translate!(String.t()) :: String.t()
  def translate!(source) when is_binary(source) do
    case parse(source, false, true) do
      {:ok, {text, _tree, _state}} -> text
      {:error, position, reason} -> raise Web.TypeError, message(source, position, reason)
    end
  end

  defp parse(source, ignore_case, references?) do
    state = %{
      groups: 0,
      names: MapSet.new(),
      backreferences: [],
      named_references: [],
      dot_all: false,
      ignore_case: ignore_case,
      multiline: false,
      backtrack: false
    }

    {output, tree, _rest, state} = disjunction(source, state, 0)
    if references?, do: check_references(state)
    {:ok, {IO.iodata_to_binary(output), tree, state}}
  catch
    {__MODULE__, left, reason} -> {:error, position(source, left), reason}
  end

  # A backreference needs its group: `\2` needs two groups, and `\k<name>`
  # needs a group with the name. A reference is `{number_or_name, left}`.
  defp check_references(state) do
    case Enum.find(state.backreferences, fn {number, _left} -> number > state.groups end) do
      nil -> :ok
      {_number, left} -> invalid(left, "the expression has no group for this backreference")
    end

    case Enum.find(state.named_references, &(not MapSet.member?(state.names, elem(&1, 0)))) do
      nil -> :ok
      {name, left} -> invalid(left, "the expression has no group with the name #{inspect(name)}")
    end
  end

  # An error at a place of the source text. The place is the text after it,
  # or the size of that text in bytes: `left`. The error is a throw, which
  # `parse/3` catches. Each error of `parse/3` has a place.
  defp invalid(rest, reason) when is_binary(rest), do: invalid(byte_size(rest), reason)
  defp invalid(left, reason), do: throw({__MODULE__, left, reason})

  defp position(source, left),
    do: source |> binary_part(0, byte_size(source) - left) |> String.to_charlist() |> length()

  # ---------------------------------------------------------------------------
  # The tree
  #
  # A node is one of:
  #
  #   * `{:seq, [node]}` and `{:alt, [node]}`;
  #   * `{:char, text, set, ignore_case}`: one code point. `text` is the
  #     PCRE2 text of the atom. `set` is `{negated?, ranges}` when the atom
  #     is a set of ranges of code points, else `nil`;
  #   * `{:assert, kind}`: `:bol`, `:eol`, `:bol_m`, `:eol_m` (with the flag
  #     `m`), `:word`, and `:not_word`;
  #   * `{:capture, index, node}`;
  #   * `{:repeat, node, min, max, greedy?, first_group, last_group}`: `max`
  #     is `nil` for no limit, and the node contains the groups from
  #     `first_group` to `last_group`;
  #   * `:backtrack`: a part that only `:re` can match.
  # ---------------------------------------------------------------------------

  # Reads terms until the end of the source, or until the ")" of the group
  # at the depth. Returns the rest after the ")".
  defp disjunction(source, state, depth), do: disjunction(source, [], [], [], state, depth)

  defp disjunction(<<>>, output, alternatives, nodes, state, 0),
    do: {output, alternation(alternatives, nodes), <<>>, state}

  defp disjunction(<<>>, _output, _alternatives, _nodes, _state, _depth),
    do: invalid(<<>>, ~s|a "(" has no ")"|)

  defp disjunction(<<?), rest::binary>>, output, alternatives, nodes, state, depth)
       when depth > 0,
       do: {output, alternation(alternatives, nodes), rest, state}

  defp disjunction(<<?), _rest::binary>> = source, _output, _alternatives, _nodes, _state, 0),
    do: invalid(source, ~s|a ")" has no "("|)

  defp disjunction(<<?|, rest::binary>>, output, alternatives, nodes, state, depth),
    do: disjunction(rest, [output, ?|], [Enum.reverse(nodes) | alternatives], [], state, depth)

  defp disjunction(source, output, alternatives, nodes, state, depth) do
    first_group = state.groups + 1
    {kind, term, node, after_term, state} = term(source, state)
    {quantifier, bounds, rest} = quantifier(after_term)

    if quantifier != "" and kind != :atom,
      do: invalid(after_term, "an assertion cannot have a quantifier")

    node =
      case bounds do
        nil -> node
        {min, max, greedy?} -> {:repeat, node, min, max, greedy?, first_group, state.groups}
      end

    disjunction(rest, [output, term, quantifier], alternatives, [node | nodes], state, depth)
  end

  defp alternation([], nodes), do: {:seq, Enum.reverse(nodes)}

  defp alternation(alternatives, nodes),
    do: {:alt, Enum.map(Enum.reverse([Enum.reverse(nodes) | alternatives]), &{:seq, &1})}

  defp term(<<?^, rest::binary>>, %{multiline: false} = state),
    do: {:assertion, "^", {:assert, :bol}, rest, state}

  defp term(<<?$, rest::binary>>, %{multiline: false} = state),
    do: {:assertion, "$", {:assert, :eol}, rest, state}

  # The flag `m`: after a line terminator or at the start, and before a
  # line terminator or at the end.
  defp term(<<?^, rest::binary>>, state),
    do: {:assertion, ["(?<![^", @line_terminator_text, "])"], {:assert, :bol_m}, rest, state}

  defp term(<<?$, rest::binary>>, state),
    do: {:assertion, ["(?![^", @line_terminator_text, "])"], {:assert, :eol_m}, rest, state}

  defp term(<<?\\, ?b, rest::binary>>, state),
    do: {:assertion, "\\b", {:assert, :word}, rest, state}

  defp term(<<?\\, ?B, rest::binary>>, state),
    do: {:assertion, "\\B", {:assert, :not_word}, rest, state}

  defp term(<<"(?=", rest::binary>>, state), do: lookaround("(?=", rest, state)
  defp term(<<"(?!", rest::binary>>, state), do: lookaround("(?!", rest, state)
  defp term(<<"(?<=", rest::binary>>, state), do: lookaround("(?<=", rest, state)
  defp term(<<"(?<!", rest::binary>>, state), do: lookaround("(?<!", rest, state)
  defp term(<<"(?:", rest::binary>>, state), do: group("(?:", rest, state, nil)

  defp term(<<"(?<", source::binary>>, state) do
    case :binary.split(source, ">") do
      [name, rest] ->
        if not group_name?(name),
          do: invalid(source, "the group name #{inspect(name)} is not valid")

        if MapSet.member?(state.names, name),
          do: invalid(source, "the expression has the group name #{inspect(name)} two times")

        index = state.groups + 1
        state = %{state | groups: index, names: MapSet.put(state.names, name)}
        group(["(?<", name, ">"], rest, state, index)

      [_no_end] ->
        invalid(source, ~s|the group name has no ">"|)
    end
  end

  defp term(<<"(?", rest::binary>>, state), do: modifiers_group(rest, state)

  defp term(<<?(, rest::binary>>, state),
    do: group("(", rest, %{state | groups: state.groups + 1}, state.groups + 1)

  defp term(<<?., rest::binary>>, state) do
    if state.dot_all,
      do: {:atom, "[\\s\\S]", char_node("[\\s\\S]", {true, []}, state), rest, state},
      else: atom(negated_set(@line_terminators), {true, @line_terminators}, rest, state)
  end

  defp term(<<?[, rest::binary>>, state) do
    {class, rest} = class(rest)
    text = emit_class(class)

    if single_characters?(class),
      do: {:atom, text, char_node(text, class_set(class), state), rest, state},
      else: {:atom, text, :backtrack, rest, %{state | backtrack: true}}
  end

  defp term(<<?\\, rest::binary>>, state), do: atom_escape(rest, state)

  defp term(<<char, _rest::binary>> = source, _state) when char in @syntax_characters,
    do: invalid(source, syntax_reason(char))

  defp term(<<code_point::utf8, rest::binary>>, state),
    do: atom(literal(code_point), {false, [{code_point, code_point}]}, rest, state)

  # A syntax character that is not in its place.
  defp syntax_reason(char) when char in ~c"*+?{",
    do:
      ~s|the quantifier "#{<<char>>}" has no atom before it: use "\\#{<<char>>}" for the character|

  defp syntax_reason(char), do: ~s|the character "#{<<char>>}" needs a "\\" before it|

  defp atom(text, set, rest, state), do: {:atom, text, char_node(text, set, state), rest, state}

  defp char_node(text, set, state), do: {:char, text, set, state.ignore_case}

  # A lookaround needs `:re`. ECMAScript does not permit a quantifier after
  # it with the flag `v`.
  defp lookaround(open, rest, state) do
    {:atom, output, _node, rest, state} = group(open, rest, state, nil)
    {:assertion, output, :backtrack, rest, %{state | backtrack: true}}
  end

  defp group(open, rest, state, index) do
    {body, node, rest, inner} = disjunction(rest, state, 1)
    node = if index, do: {:capture, index, node}, else: node
    {:atom, [open, body, ?)], node, rest, restore_flags(inner, state)}
  end

  defp restore_flags(inner, outer),
    do: %{
      inner
      | dot_all: outer.dot_all,
        ignore_case: outer.ignore_case,
        multiline: outer.multiline
    }

  # "(?ims-ims:" of the modifiers of ECMAScript 2025.
  defp modifiers_group(rest, state) do
    with [flags, body] <- :binary.split(rest, ":"),
         {add, remove} <- split_flags(flags),
         true <- valid_flags?(add, remove) do
      inner = %{
        state
        | dot_all: flag(?s, add, remove, state.dot_all),
          ignore_case: flag(?i, add, remove, state.ignore_case),
          multiline: flag(?m, add, remove, state.multiline)
      }

      {kind, output, node, rest, inner} = group(["(?", flags, ":"], body, inner, nil)
      {kind, output, node, rest, restore_flags(inner, state)}
    else
      _other -> invalid(rest, "the modifiers of the group are not valid")
    end
  end

  defp flag(char, add, remove, current) do
    cond do
      char in remove -> false
      char in add -> true
      true -> current
    end
  end

  defp split_flags(flags) do
    case :binary.split(flags, "-") do
      [add] -> {String.to_charlist(add), []}
      [add, remove] when remove != "" -> {String.to_charlist(add), String.to_charlist(remove)}
      _other -> :error
    end
  end

  defp valid_flags?(add, remove) do
    all = add ++ remove

    all != [] and Enum.all?(all, &(&1 in ~c"ims")) and Enum.uniq(all) == all
  end

  # A group name of ASCII characters: the tokenizer of the Standard gives
  # only ASCII characters in a regular expression.
  defp group_name?(name), do: Regex.match?(~r/\A[A-Za-z_$][A-Za-z0-9_$]*\z/, name)

  # ---------------------------------------------------------------------------
  # Quantifiers
  # ---------------------------------------------------------------------------

  # Returns the text of the quantifier, `{min, max, greedy?}` (`nil` when
  # there is no quantifier), and the rest.
  defp quantifier(<<?*, rest::binary>>), do: lazy("*", {0, nil}, rest)
  defp quantifier(<<?+, rest::binary>>), do: lazy("+", {1, nil}, rest)
  defp quantifier(<<??, rest::binary>>), do: lazy("?", {0, 1}, rest)

  defp quantifier(<<?{, rest::binary>>) do
    left = byte_size(rest) + 1

    case Regex.run(~r/\A(\d+)(?:(,)(\d*))?\}/, rest) do
      [whole, min | more] ->
        max =
          case more do
            [",", ""] -> nil
            [",", max] -> max
            [] -> min
          end

        lazy(
          <<?{, whole::binary>>,
          {bound!(min, left), max && bound!(max, left)},
          binary_part(rest, byte_size(whole), byte_size(rest) - byte_size(whole))
        )

      nil ->
        invalid(left, ~s|the "{" is not a quantifier: use "\\{" for the character|)
    end
  end

  defp quantifier(rest), do: {"", nil, rest}

  defp lazy(text, {min, max}, rest) when max != nil and max < min,
    do:
      invalid(byte_size(text) + byte_size(rest), "the numbers of the quantifier are not in order")

  defp lazy(text, {min, max}, <<??, rest::binary>>), do: {text <> "?", {min, max, false}, rest}
  defp lazy(text, {min, max}, rest), do: {text, {min, max, true}, rest}

  # A bound of a quantifier. PCRE2 refuses a bound of more than 65,535, thus
  # the conversion stops after 5 digits that are not leading zeros.
  defp bound!(digits, left) do
    case trim_zeros(digits) do
      "" -> 0
      digits when byte_size(digits) <= 5 -> String.to_integer(digits)
      _more -> invalid(left, "a number of the quantifier is too large")
    end
  end

  defp trim_zeros(<<?0, rest::binary>>), do: trim_zeros(rest)
  defp trim_zeros(digits), do: digits

  # ---------------------------------------------------------------------------
  # Escapes
  # ---------------------------------------------------------------------------

  defp atom_escape(<<?d, rest::binary>>, state), do: atom("\\d", {false, @digits}, rest, state)
  defp atom_escape(<<?D, rest::binary>>, state), do: atom("\\D", {true, @digits}, rest, state)

  defp atom_escape(<<?w, rest::binary>>, state),
    do: atom("\\w", {false, @word_characters}, rest, state)

  defp atom_escape(<<?W, rest::binary>>, state),
    do: atom("\\W", {true, @word_characters}, rest, state)

  defp atom_escape(<<?s, rest::binary>>, state),
    do: atom(set(@white_space), {false, @white_space}, rest, state)

  defp atom_escape(<<?S, rest::binary>>, state),
    do: atom(negated_set(@white_space), {true, @white_space}, rest, state)

  defp atom_escape(<<char, ?{, rest::binary>>, state) when char in ~c"pP" do
    {escape, rest} = property(char, rest)
    atom(escape, nil, rest, state)
  end

  defp atom_escape(<<?k, ?<, source::binary>>, state) do
    left = byte_size(source) + 3

    case :binary.split(source, ">") do
      [name, rest] ->
        if not group_name?(name),
          do: invalid(source, "the group name #{inspect(name)} is not valid")

        {:atom, ["\\k<", name, ">"], :backtrack, rest,
         %{state | named_references: [{name, left} | state.named_references], backtrack: true}}

      [_no_end] ->
        invalid(left, ~s|the "\\k<" has no ">"|)
    end
  end

  defp atom_escape(<<digit, _rest::binary>> = source, state) when digit in ?1..?9 do
    [digits] = Regex.run(~r/\A\d+/, source)
    rest = binary_part(source, byte_size(digits), byte_size(source) - byte_size(digits))

    # A number of more than 9 digits is more than the count of the groups.
    number = if byte_size(digits) <= 9, do: String.to_integer(digits), else: 1_000_000_000

    {:atom, ["\\g{", digits, "}"], :backtrack, rest,
     %{
       state
       | backreferences: [{number, byte_size(source) + 1} | state.backreferences],
         backtrack: true
     }}
  end

  defp atom_escape(source, state) do
    case character_escape(source, false) do
      {:surrogate, rest} ->
        atom("(?!)", {false, []}, rest, state)

      {code_point, rest} ->
        atom(literal(code_point), {false, [{code_point, code_point}]}, rest, state)
    end
  end

  # "CharacterEscape" with the flag `u`: returns `{code_point, rest}`, or
  # `{:surrogate, rest}` for a lone surrogate, which no text of Elixir can
  # have.
  defp character_escape(<<?f, rest::binary>>, _class?), do: {?\f, rest}
  defp character_escape(<<?n, rest::binary>>, _class?), do: {?\n, rest}
  defp character_escape(<<?r, rest::binary>>, _class?), do: {?\r, rest}
  defp character_escape(<<?t, rest::binary>>, _class?), do: {?\t, rest}
  defp character_escape(<<?v, rest::binary>>, _class?), do: {?\v, rest}

  defp character_escape(<<?c, letter, rest::binary>>, _class?)
       when letter in ?a..?z or letter in ?A..?Z,
       do: {rem(letter, 32), rest}

  defp character_escape(<<?0, digit, _rest::binary>> = source, _class?) when digit in ?0..?9,
    do: invalid(byte_size(source) + 1, ~s|the escape "\\0" cannot have a digit after it|)

  defp character_escape(<<?0, rest::binary>>, _class?), do: {0, rest}

  defp character_escape(<<?x, high, low, rest::binary>> = source, _class?) do
    if hex?(high) and hex?(low),
      do: {String.to_integer(<<high, low>>, 16), rest},
      else: invalid(byte_size(source) + 1, ~s|the escape "\\x" needs two hex digits|)
  end

  # The value of `\u{...}` is 0x10FFFF at most: 6 hex digits after the
  # leading zeros. The conversion stops there.
  defp character_escape(<<?u, ?{, rest::binary>> = source, _class?) do
    left = byte_size(source) + 1
    reason = ~s|the escape "\\u{...}" needs hex digits of a code point, 10FFFF or less, and a "}"|

    case :binary.split(rest, "}") do
      [hex, rest] when hex != "" ->
        if not Enum.all?(String.to_charlist(hex), &hex?/1), do: invalid(left, reason)

        code_point =
          case trim_zeros(hex) do
            "" -> 0
            hex when byte_size(hex) <= 6 -> String.to_integer(hex, 16)
            _more -> invalid(left, reason)
          end

        if code_point > 0x10FFFF, do: invalid(left, reason)
        surrogate_or(code_point, rest)

      _other ->
        invalid(left, reason)
    end
  end

  defp character_escape(<<?u, a, b, c, d, rest::binary>> = source, _class?) do
    if not Enum.all?([a, b, c, d], &hex?/1),
      do: invalid(byte_size(source) + 1, ~s|the escape "\\u" needs four hex digits|)

    lead = String.to_integer(<<a, b, c, d>>, 16)

    with true <- lead in 0xD800..0xDBFF,
         <<?\\, ?u, e, f, g, h, after_trail::binary>> <- rest,
         true <- Enum.all?([e, f, g, h], &hex?/1),
         trail when trail in 0xDC00..0xDFFF <- String.to_integer(<<e, f, g, h>>, 16) do
      {0x10000 + ((lead - 0xD800) <<< 10) + (trail - 0xDC00), after_trail}
    else
      _no_pair -> surrogate_or(lead, rest)
    end
  end

  defp character_escape(<<char, rest::binary>>, _class?)
       when char in @syntax_characters or char == ?/,
       do: {char, rest}

  defp character_escape(<<char, rest::binary>>, true) when char in @class_reserved_punctuators,
    do: {char, rest}

  defp character_escape(<<?b, rest::binary>>, true), do: {?\b, rest}

  defp character_escape(source, _class?),
    do: invalid(byte_size(source) + 1, escape_reason(source))

  defp escape_reason(<<>>), do: ~s|the "\\" has no character after it|

  defp escape_reason(<<code_point::utf8, _rest::binary>>),
    do: ~s|the escape "\\#{<<code_point::utf8>>}" is not valid|

  defp surrogate_or(code_point, rest) when code_point in 0xD800..0xDFFF, do: {:surrogate, rest}
  defp surrogate_or(code_point, rest), do: {code_point, rest}

  # `\p{...}` and `\P{...}`. ECMAScript writes the general categories with
  # long names, and with "General_Category=" or "gc=" before them.
  defp property(char, source) do
    left = byte_size(source) + 3

    case :binary.split(source, "}") do
      [name, rest] when name != "" ->
        if not Regex.match?(~r/\A[A-Za-z0-9_]+(=[A-Za-z0-9_]+)?\z/, name),
          do: invalid(left, "the property #{inspect(name)} is not valid")

        {[?\\, char, ?{, property_name(name, left), ?}], rest}

      _other ->
        invalid(left, ~s|the escape "\\#{<<char>>}{" needs a name and a "}"|)
    end
  end

  defp property_name(name, left) do
    case String.split(name, "=") do
      [category] ->
        Map.get(@general_categories, category, category)

      [key, value] when key in ["General_Category", "gc"] ->
        Map.get(@general_categories, value, value)

      [key, value] when key in ["Script", "sc"] ->
        "sc=" <> value

      [key, value] when key in ["Script_Extensions", "scx"] ->
        "scx=" <> value

      _other ->
        invalid(left, "the property #{inspect(name)} is not valid")
    end
  end

  defp hex?(char), do: char in ?0..?9 or char in ?a..?f or char in ?A..?F

  # ---------------------------------------------------------------------------
  # Classes of the flag `v`
  #
  # A class is `{:class, negated?, operator, operands}`. The operator is
  # `:union`, `:intersection`, or `:subtraction`. An operand is
  # `{:range, low, high}`, `{:escape, pcre}` for an escape such as `\d`,
  # `{:strings, [String.t()]}` for `\q{...}`, or a class.
  # ---------------------------------------------------------------------------

  defp class(<<?^, rest::binary>>), do: class_contents(rest, true)
  defp class(rest), do: class_contents(rest, false)

  defp class_contents(<<?], rest::binary>>, negated?), do: {{:class, negated?, :union, []}, rest}

  defp class_contents(source, negated?) do
    {first, rest} = class_item(source, true)

    case rest do
      <<"&&", rest::binary>> ->
        class_operation(rest, negated?, :intersection, "&&", [operand!(first, source)])

      <<"--", rest::binary>> ->
        class_operation(rest, negated?, :subtraction, "--", [operand!(first, source)])

      _union ->
        class_union(rest, negated?, [first])
    end
  end

  defp class_union(<<?], rest::binary>>, negated?, items),
    do: {{:class, negated?, :union, Enum.reverse(items)}, rest}

  defp class_union(<<operator::binary-size(2), _rest::binary>> = source, _negated?, _items)
       when operator in ["&&", "--"],
       do:
         invalid(
           source,
           ~s|a class cannot have "#{operator}" after two or more items: | <>
             ~s|put the items in a class, as in "[[ab]#{operator}c]"|
         )

  defp class_union(source, negated?, items) do
    {item, rest} = class_item(source, true)
    class_union(rest, negated?, [item | items])
  end

  defp class_operation(<<?], _rest::binary>> = source, _negated?, _operator, token, _operands),
    do: invalid(source, ~s|the "#{token}" has no operand after it|)

  defp class_operation(source, negated?, operator, token, operands) do
    {item, rest} = class_item(source, false)
    operands = [item | operands]

    case rest do
      <<?], rest::binary>> ->
        {{:class, negated?, operator, Enum.reverse(operands)}, rest}

      <<^token::binary-size(2), rest::binary>> ->
        class_operation(rest, negated?, operator, token, operands)

      _other ->
        invalid(rest, ~s|a class with "#{token}" needs "#{token}" or "]" after each operand|)
    end
  end

  # A range is not an operand of `&&` or `--`.
  defp operand!({:range, low, high}, source) when low != high,
    do:
      invalid(
        source,
        ~s|a range cannot be an operand of "&&" or "--": put it in a class, as in "[[a-z]--b]"|
      )

  defp operand!(item, _source), do: item

  # One item of a class: a range or a character when `range?` is true, a
  # class, or an escape.
  defp class_item(<<?[, rest::binary>>, _range?), do: class(rest)

  defp class_item(<<?\\, ?q, ?{, rest::binary>>, _range?) do
    case :binary.split(rest, "}") do
      [body, after_body] ->
        {{:strings, class_strings(body, byte_size(after_body) + 1)}, after_body}

      [_no_end] ->
        invalid(byte_size(rest) + 3, ~s|the "\\q{" has no "}"|)
    end
  end

  defp class_item(<<?\\, char, rest::binary>>, _range?) when char in ~c"dDwW",
    do: {{:escape, <<?\\, char>>}, rest}

  defp class_item(<<?\\, ?s, rest::binary>>, _range?),
    do: {{:class, false, :union, ranges(@white_space)}, rest}

  defp class_item(<<?\\, ?S, rest::binary>>, _range?),
    do: {{:class, true, :union, ranges(@white_space)}, rest}

  defp class_item(<<?\\, char, ?{, rest::binary>>, _range?) when char in ~c"pP" do
    {escape, rest} = property(char, rest)
    {{:escape, IO.iodata_to_binary(escape)}, rest}
  end

  defp class_item(source, range?) do
    {low, rest} = class_character(source)

    case rest do
      <<?-, next, _more::binary>> when range? and next not in [?-, ?]] ->
        <<?-, after_dash::binary>> = rest
        {high, rest} = class_character(after_dash)
        range(low, high, rest, source)

      _single ->
        range(low, low, rest, source)
    end
  end

  defp range(:surrogate, :surrogate, rest, _source), do: {{:class, false, :union, []}, rest}

  defp range(low, high, _rest, source) when not is_integer(low) or not is_integer(high),
    do: invalid(source, "a range of a class cannot have a lone surrogate")

  defp range(low, high, _rest, source) when low > high,
    do: invalid(source, "the characters of the range are not in order")

  defp range(low, high, rest, _source), do: {{:range, low, high}, rest}

  defp ranges(pairs), do: Enum.map(pairs, fn {low, high} -> {:range, low, high} end)

  # "ClassSetCharacter".
  defp class_character(<<?\\, rest::binary>>), do: character_escape(rest, true)

  defp class_character(<<char, char, _rest::binary>> = source)
       when char in @class_double_punctuators,
       do:
         invalid(
           source,
           ~s|the characters "#{<<char, char>>}" are reserved in a class: use "\\#{<<char>>}"|
         )

  defp class_character(<<char, _rest::binary>> = source) when char in @class_syntax_characters,
    do: invalid(source, ~s|a "#{<<char>>}" in a class needs a "\\" before it|)

  defp class_character(<<code_point::utf8, rest::binary>>), do: {code_point, rest}
  defp class_character(<<>>), do: invalid(<<>>, ~s|a "[" has no "]"|)

  # The strings of `\q{...}`, with the longest strings first, as ECMAScript
  # tries them.
  #
  # Each string is a part of the source text: `after_string` is the size of
  # the source text after the string, for the place of an error. `tail` is
  # the size of the source text after the body.
  defp class_strings(body, tail) do
    body
    |> :binary.split("|", [:global])
    |> Enum.map_reduce(byte_size(body) + tail, fn string, left ->
      after_string = left - byte_size(string)
      {class_string(string, [], after_string), after_string - 1}
    end)
    |> elem(0)
    |> Enum.sort_by(&(-length(&1)))
  end

  defp class_string(<<>>, acc, _after_string), do: Enum.reverse(acc)

  defp class_string(source, acc, after_string) do
    case string_character(source, after_string) do
      {:surrogate, _rest} ->
        invalid(
          byte_size(source) + after_string,
          "a string of a class cannot have a lone surrogate"
        )

      {code_point, rest} ->
        class_string(rest, [code_point | acc], after_string)
    end
  end

  # A character of a string: the place of an error is in the source text.
  defp string_character(source, after_string) do
    class_character(source)
  catch
    {__MODULE__, left, reason} -> invalid(left + after_string, reason)
  end

  # True when each string of the class has one code point: the class then
  # matches one code point.
  defp single_characters?({:class, _negated?, _operator, items}),
    do: Enum.all?(items, &single_characters?/1)

  defp single_characters?({:strings, strings}), do: Enum.all?(strings, &match?([_one], &1))
  defp single_characters?(_item), do: true

  # The set of a class as `{negated?, ranges}`, for a union of ranges and of
  # the escapes `\d`, `\D`, `\w`, and `\W`. Each other class is `nil`: the
  # Pike VM asks `:re` for it.
  defp class_set({:class, negated?, :union, items}) do
    items
    |> Enum.reduce_while([], fn item, acc ->
      case item_ranges(item) do
        nil -> {:halt, nil}
        ranges -> {:cont, ranges ++ acc}
      end
    end)
    |> case do
      nil -> nil
      ranges -> {negated?, ranges}
    end
  end

  defp class_set(_class), do: nil

  defp item_ranges({:range, low, high}), do: [{low, high}]
  defp item_ranges({:escape, "\\d"}), do: @digits
  defp item_ranges({:escape, "\\D"}), do: PikeVM.complement(@digits)
  defp item_ranges({:escape, "\\w"}), do: @word_characters
  defp item_ranges({:escape, "\\W"}), do: PikeVM.complement(@word_characters)

  defp item_ranges({:class, _negated?, :union, _items} = class) do
    case class_set(class) do
      nil -> nil
      {false, ranges} -> ranges
      {true, ranges} -> PikeVM.complement(ranges)
    end
  end

  defp item_ranges(_item), do: nil

  # ---------------------------------------------------------------------------
  # The output of a class
  # ---------------------------------------------------------------------------

  defp emit_class({:class, negated?, :union, items} = class) do
    cond do
      simple?(class) -> bracket(negated?, items)
      negated? -> ["(?:(?!", emit_class({:class, false, :union, items}), ")[\\s\\S])"]
      true -> union(items)
    end
  end

  # `A&&B&&C` is `(?=A)(?=B)C`, and `A--B--C` is `(?!B)(?!C)A`.
  defp emit_class({:class, negated?, operator, operands}) do
    body =
      case operator do
        :intersection ->
          [
            Enum.map(Enum.drop(operands, -1), &["(?=", emit_operand(&1), ")"]),
            emit_operand(List.last(operands))
          ]

        :subtraction ->
          [first | others] = operands
          [Enum.map(others, &["(?!", emit_operand(&1), ")"]), emit_operand(first)]
      end

    if negated?, do: ["(?:(?!", body, ")[\\s\\S])"], else: ["(?:", body, ")"]
  end

  defp simple?({:class, _negated?, :union, items}), do: Enum.all?(items, &simple_item?/1)

  defp simple_item?({:range, _low, _high}), do: true
  defp simple_item?({:escape, _escape}), do: true
  defp simple_item?(_item), do: false

  defp bracket(false, []), do: "(?!)"
  defp bracket(true, []), do: "[\\s\\S]"

  defp bracket(negated?, items),
    do: ["[", if(negated?, do: "^", else: ""), Enum.map(items, &bracket_item/1), "]"]

  defp bracket_item({:range, code_point, code_point}), do: hex(code_point)
  defp bracket_item({:range, low, high}), do: [hex(low), ?-, hex(high)]
  defp bracket_item({:escape, escape}), do: escape

  defp union(items) do
    {simple, others} = Enum.split_with(items, &simple_item?/1)
    strings = for {:strings, list} <- others, string <- list, do: string
    classes = for {:class, _, _, _} = class <- others, do: emit_class(class)

    alternatives =
      Enum.map(strings, fn code_points -> Enum.map(code_points, &literal/1) end) ++
        classes ++ if(simple == [], do: [], else: [bracket(false, simple)])

    # A union of this kind has a class or a string: one alternative or more.
    ["(?:", Enum.intersperse(alternatives, ?|), ")"]
  end

  defp emit_operand({:range, low, high}), do: bracket(false, [{:range, low, high}])
  defp emit_operand({:escape, escape}), do: escape
  defp emit_operand({:strings, list}), do: union([{:strings, list}])
  defp emit_operand({:class, _, _, _} = class), do: emit_class(class)

  defp set(pairs), do: bracket(false, ranges(pairs))
  defp negated_set(pairs), do: bracket(true, ranges(pairs))

  # A literal code point. PCRE2 reads `\x{...}` in each context.
  defp literal(code_point)
       when code_point in ?a..?z or code_point in ?A..?Z or code_point in ?0..?9,
       do: <<code_point>>

  defp literal(code_point), do: hex(code_point)

  defp hex(code_point), do: ["\\x{", Integer.to_string(code_point, 16), "}"]
end
