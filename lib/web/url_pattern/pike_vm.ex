defmodule Web.URLPattern.PikeVM do
  @moduledoc false

  # A Pike VM: the matcher of a regular expression as a Thompson NFA, with
  # the groups of ECMAScript. The VM reads each code point of the input one
  # time, and keeps a list of threads in the sequence of their priority. At
  # each position, a thread that comes to a state that a thread of higher
  # priority has already reached stops: from the same state, the two threads
  # have the same future. Thus each position costs a time that is linear in
  # the size of the program, and the match costs linear time in the length
  # of the input. A backtracking matcher can cost exponential time.
  #
  # The priority of the threads is the priority of a backtracking matcher:
  # the first alternative before the next, more iterations of a greedy
  # quantifier before fewer, and fewer iterations of a lazy quantifier
  # before more. Thus the groups are the groups of ECMAScript
  # ("leftmost-first"). Two rules of RepeatMatcher of ECMAScript are
  # instructions of the program:
  #
  #   * `:reset` clears the groups of the atom at the start of each
  #     iteration.
  #   * `:enter` and `:check` make an iteration fail when it matches the
  #     empty string and the minimum of iterations is done. The VM counts
  #     the iterations that started at the current position (`fresh`): a
  #     thread that reads a code point sets the count to 0. A `:check` with
  #     a count that is not 0 stops the thread. The state of a thread is its
  #     instruction and its count.
  #
  # The VM counts its steps. A step is one state at one position: a state of
  # the program that a thread comes to. A program with many states, for
  # example `a*a*a*` with 500 quantifiers, can have a thread at each of them
  # for each character. The count of the steps is then the size of the
  # program multiplied by the length of the input, and it can be billions.
  # Nested quantifiers also multiply the states by their depth. Thus `run/3`
  # has a limit for the steps.
  #
  # The VM does not match a backreference or a lookaround: these need a
  # backtracking matcher. `compile/2` gives `nil` for a program that is too
  # large, for example after the expansion of `a{1000}{1000}`.
  #
  # An instruction is one of:
  #
  #   * `{:char, predicate}`: read one code point that the predicate
  #     accepts;
  #   * `{:split, first, second}`: continue at the two addresses, the first
  #     with the higher priority;
  #   * `{:jmp, address}`;
  #   * `{:save, slot}`: keep the position in the slot. The group n has the
  #     slots 2n (start) and 2n + 1 (end);
  #   * `{:reset, slots}`;
  #   * `:enter` and `:check`;
  #   * `{:assert, kind}`;
  #   * `:match`.
  #
  # A predicate is `{:eq, code_point}`, or `{:set, ascii, other}`: `ascii`
  # has 128 bytes, 1 for each ASCII code point of the set and 0 for the
  # others, and `other` is `{:ranges, tuple}` or `{:re, regex}` for the code
  # points that are not ASCII.

  import Bitwise

  @max_code_point 0x10FFFF

  # The code points that have no other case. With the flag `i`, a set of
  # these code points (or the complement of such a set) does not change.
  @caseless_ranges [
    {0x00, 0x40},
    {0x5B, 0x60},
    {0x7B, 0x7F},
    {0xA0, 0xA0},
    {0x1680, 0x1680},
    {0x2000, 0x200A},
    {0x2028, 0x2029},
    {0x202F, 0x202F},
    {0x205F, 0x205F},
    {0x3000, 0x3000},
    {0xFEFF, 0xFEFF}
  ]

  # The size of a program is 1,000 instructions, and 4 instructions for
  # each node of the tree, at most. A larger program comes from a large
  # count of a quantifier, and the cost of each position grows with it.
  @base_size 1_000
  @size_for_each_node 4

  @typedoc """
  A compiled program. `safe` is true when no quantifier repeats a group,
  and no quantifier with an optional iteration repeats an atom that can
  match the empty string.
  """
  @type program :: %{
          code: tuple(),
          width: pos_integer(),
          anchored: boolean(),
          groups: non_neg_integer(),
          safe: boolean()
        }

  # ---------------------------------------------------------------------------
  # Compile
  # ---------------------------------------------------------------------------

  @doc false
  # Compiles a tree of `Web.URLPattern.RegExp` with `groups` groups. Returns
  # `nil` when the program is too large. The cost is linear in the size of
  # the program.
  @spec compile(term(), non_neg_integer()) :: program() | nil
  def compile(tree, groups) do
    {tree, {size, _nullable?, depth, nodes, _captures?, safe?}} = prepare(tree)

    if size + 3 > @base_size + @size_for_each_node * nodes do
      nil
    else
      {_pc, code} = emit(tree, 1, [{:save, 0}])

      {code, _cache} =
        Enum.map_reduce(Enum.reverse([:match, {:save, 1} | code]), %{}, &predicate/2)

      %{
        code: List.to_tuple(code),
        width: depth + 1,
        anchored: anchored?(tree),
        groups: groups,
        safe: safe?
      }
    end
  end

  @doc false
  # The complement of a list of ranges of code points.
  @spec complement([{non_neg_integer(), non_neg_integer()}]) :: [
          {non_neg_integer(), non_neg_integer()}
        ]
  def complement(ranges) do
    {acc, next} =
      ranges
      |> normalize()
      |> Enum.reduce({[], 0}, fn {low, high}, {acc, next} ->
        acc = if low > next, do: [{next, low - 1} | acc], else: acc
        {acc, high + 1}
      end)

    Enum.reverse(if next <= @max_code_point, do: [{next, @max_code_point} | acc], else: acc)
  end

  # Sorts the ranges, and joins the ranges that touch.
  defp normalize(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {low, high}, [{last_low, last_high} | acc] when low <= last_high + 1 ->
        [{last_low, max(high, last_high)} | acc]

      range, acc ->
        [range | acc]
    end)
    |> Enum.reverse()
  end

  # Gives each node its data, from the leaves to the root, in one pass:
  #
  #     {size, nullable?, depth, nodes, captures?, safe?}
  #
  # `size` is the count of the instructions. `nullable?` is true when the
  # node can match the empty string. `depth` is the largest count of
  # `:enter` instructions that contain one another. `nodes` is the count of
  # the nodes, with one copy of each repeated node. `captures?` is true when
  # the node contains a group. The alternatives and the repeats keep the
  # sizes for `emit/3`.
  defp prepare({:seq, nodes}) do
    {nodes, data} = nodes |> Enum.map(&prepare/1) |> Enum.unzip()
    {{:seq, nodes}, Enum.reduce(data, {0, true, 0, 1, false, true}, &join(&1, &2, :seq))}
  end

  defp prepare({:alt, nodes}) do
    {nodes, data} = nodes |> Enum.map(&prepare/1) |> Enum.unzip()

    {size, _, _, _, _, _} =
      joined = Enum.reduce(data, {-2, false, 0, 1, false, true}, &join(&1, &2, :alt))

    {{:alt, Enum.zip(nodes, Enum.map(data, &elem(&1, 0))), size}, joined}
  end

  defp prepare({:capture, index, node}) do
    {node, {size, nullable?, depth, count, _captures?, safe?}} = prepare(node)
    {{:capture, index, node}, {size + 2, nullable?, depth, count + 1, true, safe?}}
  end

  defp prepare({:repeat, node, min, max, greedy?, first, last}) do
    {node, {body, nullable?, depth, count, captures?, safe?}} = prepare(node)
    reset = if first <= last, do: [{:reset, Enum.to_list((2 * first)..(2 * last + 1))}], else: []
    checked? = max != min and nullable?
    safe? = safe? and not checked? and not (captures? and repeats?(max))

    {{:repeat, node, min, max, greedy?, reset, nullable?, body},
     {repeat_size(min, max, length(reset), nullable?, body), min == 0 or nullable?,
      if(checked?, do: depth + 1, else: depth), count + 1, captures?, safe?}}
  end

  defp prepare({:char, _text, _set, _ignore_case} = node),
    do: {node, {1, false, 0, 1, false, true}}

  defp prepare({:assert, _kind} = node), do: {node, {1, true, 0, 1, false, true}}

  # True when the quantifier can repeat its atom.
  defp repeats?(nil), do: true
  defp repeats?(max), do: max > 1

  # The size of a repeat: `min` copies of the atom, then a loop or the
  # optional iterations. An iteration has a `:reset`, and an `:enter` and a
  # `:check` when the atom can match the empty string.
  defp repeat_size(min, max, reset, nullable?, body) do
    iteration = reset + if(nullable?, do: 2, else: 0) + body

    case max do
      nil -> min * (reset + body) + 2 + iteration
      max -> min * (reset + body) + (max - min) * (1 + iteration)
    end
  end

  # The data of a sequence or of an alternation, with the data of one more
  # node. An alternation adds a `:split` and a `:jmp` for each node but the
  # last.
  defp join(
         {size, nullable?, depth, count, captures?, safe?},
         {acc_size, acc_nullable?, acc_depth, acc_count, acc_captures?, acc_safe?},
         kind
       ) do
    {size, nullable?} =
      if kind == :seq,
        do: {acc_size + size, acc_nullable? and nullable?},
        else: {acc_size + size + 2, acc_nullable? or nullable?}

    {size, nullable?, max(acc_depth, depth), acc_count + count, acc_captures? or captures?,
     acc_safe? and safe?}
  end

  # True when the tree starts with `^` without the flag `m`: a match can
  # start at the index 0 only.
  defp anchored?({:seq, [first | _rest]}), do: anchored?(first)
  defp anchored?({:assert, :bol}), do: true
  defp anchored?(_node), do: false

  # Adds the instructions of a node at the address `pc`. `code` has the
  # instructions before `pc`, the last first.
  defp emit({:seq, nodes}, pc, code),
    do: Enum.reduce(nodes, {pc, code}, fn node, {pc, code} -> emit(node, pc, code) end)

  defp emit({:alt, nodes, size}, pc, code) do
    stop = pc + size
    {{last, _size}, others} = List.pop_at(nodes, -1)

    {pc, code} =
      Enum.reduce(others, {pc, code}, fn {node, size}, {pc, code} ->
        {pc, code} = emit(node, pc + 1, [{:split, pc + 1, pc + 1 + size + 1} | code])
        {pc + 1, [{:jmp, stop} | code]}
      end)

    emit(last, pc, code)
  end

  defp emit({:capture, index, node}, pc, code) do
    {pc, code} = emit(node, pc + 1, [{:save, 2 * index} | code])
    {pc + 1, [{:save, 2 * index + 1} | code]}
  end

  defp emit({:repeat, node, min, max, greedy?, reset, checked?, body}, pc, code) do
    {pc, code} =
      Enum.reduce(1..min//1, {pc, code}, fn _copy, {pc, code} ->
        emit(node, pc + length(reset), Enum.reverse(reset, code))
      end)

    iteration = length(reset) + if(checked?, do: 2, else: 0) + body

    if max == nil do
      loop(node, reset, checked?, greedy?, iteration, pc, code)
    else
      stop = pc + (max - min) * (1 + iteration)
      optional(max - min, node, reset, checked?, greedy?, stop, pc, code)
    end
  end

  defp emit({:char, _text, _set, _ignore_case} = node, pc, code), do: {pc + 1, [node | code]}
  defp emit({:assert, _kind} = node, pc, code), do: {pc + 1, [node | code]}

  # `L: split body, exit; body: [reset] [enter] node [check] jmp L; exit:`
  defp loop(node, reset, checked?, greedy?, iteration, pc, code) do
    stop = pc + 2 + iteration
    head = if greedy?, do: {:split, pc + 1, stop}, else: {:split, stop, pc + 1}
    {after_body, code} = iteration(node, reset, checked?, pc + 1, [head | code])
    {after_body + 1, [{:jmp, pc} | code]}
  end

  # `split body, stop; body: [reset] [enter] node [check]`, for each
  # optional iteration.
  defp optional(0, _node, _reset, _checked?, _greedy?, _stop, pc, code), do: {pc, code}

  defp optional(count, node, reset, checked?, greedy?, stop, pc, code) do
    head = if greedy?, do: {:split, pc + 1, stop}, else: {:split, stop, pc + 1}
    {pc, code} = iteration(node, reset, checked?, pc + 1, [head | code])
    optional(count - 1, node, reset, checked?, greedy?, stop, pc, code)
  end

  defp iteration(node, reset, checked?, pc, code) do
    {pc, code} = {pc + length(reset), Enum.reverse(reset, code)}
    {pc, code} = if checked?, do: {pc + 1, [:enter | code]}, else: {pc, code}
    {pc, code} = emit(node, pc, code)
    if checked?, do: {pc + 1, [:check | code]}, else: {pc, code}
  end

  # ---------------------------------------------------------------------------
  # Predicates
  # ---------------------------------------------------------------------------

  # Gives the predicate of a `:char` instruction. The cache keeps one
  # predicate for each text, also when the pattern repeats it.
  defp predicate({:char, text, set, ignore_case}, cache) do
    key = {IO.iodata_to_binary(text), ignore_case}

    case cache do
      %{^key => predicate} ->
        {{:char, predicate}, cache}

      %{} ->
        predicate = new_predicate(key, set, ignore_case)
        {{:char, predicate}, Map.put(cache, key, predicate)}
    end
  end

  defp predicate(instruction, cache), do: {instruction, cache}

  defp new_predicate({text, ignore_case}, nil, _ignore_case), do: re_predicate(text, ignore_case)

  defp new_predicate(_key, {false, [{code_point, code_point}]}, ignore_case)
       when not ignore_case or
              (code_point < 0x80 and code_point not in ?a..?z and code_point not in ?A..?Z),
       do: {:eq, code_point}

  # The other cases of an ASCII letter, as the simple case folding of
  # Unicode gives them.
  defp new_predicate(_key, {false, [{letter, letter}]}, true) when letter < 0x80 do
    lower = letter ||| 0x20
    upper = letter &&& 0xDF

    other =
      case lower do
        ?k -> [{0x212A, 0x212A}]
        ?s -> [{0x17F, 0x17F}]
        _other -> []
      end

    ranges_predicate([{upper, upper}, {lower, lower} | other])
  end

  defp new_predicate({text, true}, {_negated?, ranges} = set, true) do
    if Enum.all?(ranges, &caseless?/1),
      do: new_predicate({text, false}, set, false),
      else: re_predicate(text, true)
  end

  defp new_predicate(_key, {negated?, ranges}, false),
    do: ranges_predicate(if negated?, do: complement(ranges), else: ranges)

  defp caseless?({low, high}),
    do: Enum.any?(@caseless_ranges, fn {first, last} -> low >= first and high <= last end)

  defp ranges_predicate(ranges) do
    ranges = normalize(ranges)
    {:set, ascii(ranges, 0, []), {:ranges, List.to_tuple(ranges)}}
  end

  # The 128 bytes of the ASCII code points, from the sorted ranges: 1 for a
  # code point in a range, else 0.
  defp ascii([{low, high} | ranges], next, acc) when low < 128 do
    high = min(high, 127)
    acc = [acc, :binary.copy(<<0>>, low - next), :binary.copy(<<1>>, high - low + 1)]
    if high == 127, do: IO.iodata_to_binary(acc), else: ascii(ranges, high + 1, acc)
  end

  defp ascii(_ranges, next, acc), do: IO.iodata_to_binary([acc, :binary.copy(<<0>>, 128 - next)])

  # A predicate that `:re` gives: the text of one atom that reads one code
  # point.
  defp re_predicate(text, ignore_case) do
    options = [:unicode] ++ if(ignore_case, do: [:caseless], else: [])
    {:ok, regex} = :re.compile(["\\A(?:", text, ")"], options)
    ascii = for code_point <- 0..127, into: <<>>, do: <<bool_byte(re_match?(regex, code_point))>>
    {:set, ascii, {:re, regex}}
  end

  defp bool_byte(true), do: 1
  defp bool_byte(false), do: 0

  defp re_match?(regex, code_point),
    do: :re.run(<<code_point::utf8>>, regex, [{:capture, :none}]) == :match

  defp in_ranges?(ranges, code_point), do: search(ranges, code_point, 0, tuple_size(ranges) - 1)

  # A binary search in a tuple of sorted ranges.
  defp search(_ranges, _code_point, low, high) when low > high, do: false

  defp search(ranges, code_point, low, high) do
    middle = div(low + high, 2)

    case elem(ranges, middle) do
      {first, _last} when code_point < first -> search(ranges, code_point, low, middle - 1)
      {_first, last} when code_point > last -> search(ranges, code_point, middle + 1, high)
      _range -> true
    end
  end

  defp accepts?({:eq, expected}, code_point), do: expected == code_point

  defp accepts?({:set, ascii, _other}, code_point) when code_point < 128,
    do: :binary.at(ascii, code_point) == 1

  defp accepts?({:set, _ascii, {:ranges, ranges}}, code_point), do: in_ranges?(ranges, code_point)
  defp accepts?({:set, _ascii, {:re, regex}}, code_point), do: re_match?(regex, code_point)

  # ---------------------------------------------------------------------------
  # Run
  # ---------------------------------------------------------------------------

  @doc false
  # Matches the program from the index 0 of the input, as RegExpBuiltinExec
  # with `lastIndex` 0. Returns the start and the length (in bytes) of the
  # match and of each group, with `{-1, 0}` for a group that does not take
  # part in the match. Gives `:limit` for a match that needs more steps than
  # `limit`.
  @spec run(program(), String.t(), pos_integer()) ::
          {:match, [{integer(), non_neg_integer()}]} | :nomatch | :limit
  def run(%{code: code, width: width, anchored: anchored, groups: groups}, input, limit) do
    vm = {code, width, limit}
    {visited, threads} = add(vm, 0, %{}, 0, {0, nil, first_code_point(input)}, {%{}, []})

    case step(count(vm, visited), anchored, input, 0, Enum.reverse(threads), nil) do
      nil -> :nomatch
      captures -> {:match, for(group <- 0..groups, do: capture(captures, group))}
    end
  catch
    {__MODULE__, :limit} -> :limit
  end

  # Takes the steps of a position from the steps that the match can use. Each
  # visited state is one step.
  defp count({code, width, left}, visited), do: {code, width, left - map_size(visited)}

  defp first_code_point(<<code_point::utf8, _rest::binary>>), do: code_point
  defp first_code_point(<<>>), do: nil

  defp capture(captures, group) do
    start = 2 * group
    stop = start + 1

    case captures do
      %{^start => first, ^stop => last} -> {first, last - first}
      %{} -> {-1, 0}
    end
  end

  # One position of the input: `rest` starts at the byte `pos`, and
  # `threads` are the threads at it, in the sequence of their priority.
  # `matched` is the captures of the best match so far.
  defp step(vm, anchored, rest, pos, threads, matched) do
    case rest do
      <<code_point::utf8, after_char::binary>> ->
        at =
          {pos + byte_size(rest) - byte_size(after_char), code_point,
           first_code_point(after_char)}

        {visited, next_threads, matched} = advance(vm, threads, at, {%{}, []}, matched)
        vm = count(vm, visited)

        {vm, next_threads} =
          if anchored or matched != nil,
            do: {vm, next_threads},
            else: restart(vm, at, next_threads)

        if next_threads == [] and (anchored or matched != nil),
          do: matched,
          else: step(vm, anchored, after_char, elem(at, 0), next_threads, matched)

      <<>> ->
        final(vm, threads, matched)
    end
  end

  # The threads of the lowest priority that start a match at the position.
  # A started thread can be at the state of a thread before it: the next
  # step keeps only the first of the two.
  defp restart(vm, at, threads) do
    {visited, started} = add(vm, 0, %{}, 0, at, {%{}, []})
    {count(vm, visited), threads ++ Enum.reverse(started)}
  end

  # Moves each thread over the code point before the position `at`. A
  # thread at `:match` is a match at the position before: the threads after
  # it have a lower priority, and stop.
  defp advance(_vm, [], _at, {visited, acc}, matched),
    do: {visited, Enum.reverse(acc), matched}

  defp advance(vm, [{pc, captures, _fresh} | threads], at, {visited, acc} = found, matched) do
    case elem(elem(vm, 0), pc) do
      :match ->
        {visited, Enum.reverse(acc), captures}

      {:char, predicate} ->
        if accepts?(predicate, elem(at, 1)),
          do: advance(vm, threads, at, add(vm, pc + 1, captures, 0, at, found), matched),
          else: advance(vm, threads, at, found, matched)
    end
  end

  # At the end of the input, the first thread at `:match` is the match.
  defp final(_vm, [], matched), do: matched

  defp final({code, _width, _left} = vm, [{pc, captures, _fresh} | threads], matched) do
    case elem(code, pc) do
      :match -> captures
      {:char, _predicate} -> final(vm, threads, matched)
    end
  end

  # Adds the thread at `pc`, and follows each instruction that reads no
  # code point. `at` is `{pos, prev, next}`: the position, and the code
  # points before and after it (`nil` at an end). `found` is the visited
  # states, and the new threads with the last first. The count of the visited
  # states has its limit here, because one position can have millions of them.
  defp add({code, width, left} = vm, pc, captures, fresh, at, {visited, acc} = found) do
    key = pc * width + fresh

    cond do
      is_map_key(visited, key) ->
        found

      map_size(visited) < left ->
        follow(elem(code, pc), vm, pc, captures, fresh, at, {Map.put(visited, key, []), acc})

      true ->
        throw({__MODULE__, :limit})
    end
  end

  defp follow({:jmp, to}, vm, _pc, captures, fresh, at, found),
    do: add(vm, to, captures, fresh, at, found)

  defp follow({:split, first, second}, vm, _pc, captures, fresh, at, found),
    do: add(vm, second, captures, fresh, at, add(vm, first, captures, fresh, at, found))

  defp follow({:save, slot}, vm, pc, captures, fresh, {pos, _prev, _next} = at, found),
    do: add(vm, pc + 1, Map.put(captures, slot, pos), fresh, at, found)

  defp follow({:reset, slots}, vm, pc, captures, fresh, at, found),
    do: add(vm, pc + 1, Map.drop(captures, slots), fresh, at, found)

  defp follow(:enter, vm, pc, captures, fresh, at, found),
    do: add(vm, pc + 1, captures, fresh + 1, at, found)

  defp follow(:check, vm, pc, captures, 0, at, found), do: add(vm, pc + 1, captures, 0, at, found)
  defp follow(:check, _vm, _pc, _captures, _fresh, _at, found), do: found

  defp follow({:assert, kind}, vm, pc, captures, fresh, {_pos, prev, next} = at, found) do
    if assert?(kind, prev, next), do: add(vm, pc + 1, captures, fresh, at, found), else: found
  end

  # A `:char` or a `:match` waits for the next step.
  defp follow(_instruction, _vm, pc, captures, fresh, _at, {visited, acc}),
    do: {visited, [{pc, captures, fresh} | acc]}

  defp assert?(:bol, prev, _next), do: prev == nil
  defp assert?(:eol, _prev, next), do: next == nil
  defp assert?(:bol_m, prev, _next), do: prev == nil or line_terminator?(prev)
  defp assert?(:eol_m, _prev, next), do: next == nil or line_terminator?(next)
  defp assert?(:word, prev, next), do: word?(prev) != word?(next)
  defp assert?(:not_word, prev, next), do: word?(prev) == word?(next)

  defp line_terminator?(code_point), do: code_point in [?\n, ?\r, 0x2028, 0x2029]

  # `\b` of PCRE2 with no Unicode properties: the ASCII word characters.
  defp word?(code_point),
    do:
      code_point != nil and
        (code_point in ?a..?z or code_point in ?A..?Z or code_point in ?0..?9 or code_point == ?_)
end
