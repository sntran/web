defmodule Web.URL.Punycode do
  @moduledoc false

  # The "domain to ASCII" operation of the URL Standard.
  #
  # A domain that is all ASCII changes only to lowercase. For each other
  # domain, the operation is ToASCII of Unicode Technical Standard #46, with these
  # settings: CheckHyphens false, CheckBidi true, CheckJoiners true,
  # UseSTD3ASCIIRules false, Transitional_Processing false, VerifyDnsLength
  # false, and IgnoreInvalidPunycode false.
  #
  # The properties of the code points come from `Web.URL.IDNA`.

  import Bitwise

  alias Web.Internal.Ascii
  alias Web.URL.IDNA

  @right_to_left_classes [:R, :AL, :AN]

  # The classes that the Bidi rule permits in a label that starts with a
  # character of the class R or AL, and in a label that starts with L.
  @right_to_left_label [:R, :AL, :AN, :EN, :ES, :CS, :ET, :ON, :BN, :NSM]
  @left_to_right_label [:L, :EN, :ES, :CS, :ET, :ON, :BN, :NSM]

  # The forbidden domain code points of the URL Standard that are ASCII.
  defguardp forbidden_domain_byte?(char)
            when char <= 0x20 or char == 0x7F or
                   char in [?#, ?%, ?/, ?:, ?<, ?>, ??, ?@, ?[, ?\\, ?], ?^, ?|]

  # The conjoining jamo, and the syllables of Hangul.
  defguardp hangul?(code_point) when code_point in 0x1100..0x11FF or code_point in 0xAC00..0xD7A3

  @doc false
  # The domain parser of the URL Standard with beStrict false: the ASCII
  # domain, or `:error`. `domain` is valid UTF-8.
  #
  # The Standard gives a domain that is all ASCII in lowercase, whatever
  # the result of Unicode ToASCII is, "due to web compatibility". Thus a
  # label with the prefix "xn--" that is not valid Punycode, such as
  # "xn--a", is a valid domain. WPT has these results (`toascii.json` and
  # `urltestdata.json`).
  @spec to_ascii(String.t()) :: {:ok, String.t()} | :error
  def to_ascii(domain) do
    result =
      if Ascii.ascii?(domain),
        do: {:ok, Ascii.downcase(domain)},
        else: unicode_to_ascii(domain)

    case result do
      {:ok, ascii} when ascii != "" -> if forbidden_domain_text?(ascii), do: :error, else: result
      _failure -> :error
    end
  end

  @doc false
  # The Punycode form of `label`, with no prefix "xn--". The result is
  # `:error` when a number of the encoder is more than 2^32 - 1.
  @spec encode(String.t()) :: {:ok, String.t()} | :error
  def encode(label) do
    with {:ok, encoded} <- label |> String.to_charlist() |> punycode_encode() do
      {:ok, List.to_string(encoded)}
    end
  end

  @doc false
  # The label that the Punycode text `encoded` gives, or `:error` for text
  # that is not valid Punycode.
  @spec decode(String.t()) :: {:ok, String.t()} | :error
  def decode(encoded) do
    with {:ok, decoded} <- encoded |> String.to_charlist() |> punycode_decode() do
      {:ok, List.to_string(decoded)}
    end
  end

  defp forbidden_domain_text?(<<char, _rest::binary>>) when forbidden_domain_byte?(char),
    do: true

  defp forbidden_domain_text?(<<_char, rest::binary>>), do: forbidden_domain_text?(rest)
  defp forbidden_domain_text?(<<>>), do: false

  defp unicode_to_ascii(domain) do
    with {:ok, mapped} <- map_code_points(String.to_charlist(domain), []),
         {:ok, labels} <- mapped |> normalize() |> split_labels([], []) |> decode_labels([]),
         true <- valid_labels?(labels),
         {:ok, ascii} <- labels_to_ascii(labels, []) do
      {:ok, ascii}
    else
      _ -> :error
    end
  end

  # ---------------------------------------------------------------------------
  # UTS #46 processing, step 1: map
  # ---------------------------------------------------------------------------

  defp map_code_points([], acc), do: {:ok, Enum.reverse(acc)}

  defp map_code_points([code_point | rest], acc) do
    case IDNA.status(code_point) do
      :valid -> map_code_points(rest, [code_point | acc])
      {:mapped, replacement} -> map_code_points(rest, Enum.reverse(replacement, acc))
      :ignored -> map_code_points(rest, acc)
      :disallowed -> :error
    end
  end

  # ---------------------------------------------------------------------------
  # UTS #46 processing, step 2: normalize
  # ---------------------------------------------------------------------------

  @doc false
  # The Normalization Form C of a list of code points.
  #
  # The function composes Hangul itself, with the arithmetic of the Unicode
  # Standard (section 3.12), and `:unicode` gets only the parts between Hangul.
  # `:unicode` is not correct for Hangul in some releases of Erlang/OTP 28 and
  # 29. For example, it removes U+11A7 after a syllable with no final consonant:
  # a domain then gets the ASCII form of a different domain. It also keeps a
  # syllable decomposed after a different initial consonant.
  #
  # Each Hangul code point has the combining class 0, and composes only with
  # Hangul. Thus a part is complete at a Hangul code point.
  #
  # The Unicode version of Erlang/OTP can be lower than the version of
  # `Web.URL.IDNA`. The combining marks that `:unicode` does not know then keep
  # their sequence. This makes no two different domains equal.
  @spec normalize([non_neg_integer()]) :: [non_neg_integer()]
  def normalize(code_points), do: normalize(code_points, [], [])

  # `part` has the code points after the last Hangul code point, and `done` has
  # the result. Both are in reverse sequence.
  defp normalize([], part, done), do: part |> normalize_part(done) |> Enum.reverse()

  defp normalize([code_point | rest], part, done) when hangul?(code_point),
    do: normalize(rest, [], compose(code_point, normalize_part(part, done)))

  defp normalize([code_point | rest], part, done), do: normalize(rest, [code_point | part], done)

  defp normalize_part([], done), do: done

  defp normalize_part(part, done),
    do: part |> Enum.reverse() |> :unicode.characters_to_nfc_list() |> Enum.reverse(done)

  # An initial consonant and a vowel, or a syllable with no final consonant and
  # a final consonant.
  defp compose(vowel, [initial | done])
       when initial in 0x1100..0x1112 and vowel in 0x1161..0x1175,
       do: [0xAC00 + ((initial - 0x1100) * 21 + vowel - 0x1161) * 28 | done]

  defp compose(final, [syllable | done])
       when syllable in 0xAC00..0xD7A3 and rem(syllable - 0xAC00, 28) == 0 and
              final in 0x11A8..0x11C2,
       do: [syllable + final - 0x11A7 | done]

  defp compose(code_point, done), do: [code_point | done]

  # ---------------------------------------------------------------------------
  # UTS #46 processing, step 3: break into labels
  # ---------------------------------------------------------------------------

  defp split_labels([], label, labels) do
    Enum.reverse([Enum.reverse(label) | labels])
  end

  defp split_labels([?. | rest], label, labels) do
    split_labels(rest, [], [Enum.reverse(label) | labels])
  end

  defp split_labels([code_point | rest], label, labels) do
    split_labels(rest, [code_point | label], labels)
  end

  # ---------------------------------------------------------------------------
  # UTS #46 processing, step 4: convert and validate
  # ---------------------------------------------------------------------------

  defp decode_labels([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_labels([label | rest], acc) do
    case decode_label(label) do
      {:ok, decoded} -> decode_labels(rest, [decoded | acc])
      :error -> :error
    end
  end

  # A label with the prefix "xn--" must be ASCII, must contain valid Punycode,
  # and must decode to a label that has a character that is not ASCII. The
  # decoded label must be in the mapped and normalized form.
  defp decode_label([?x, ?n, ?-, ?- | encoded] = label) do
    with true <- ascii?(label),
         {:ok, decoded} <- punycode_decode(encoded),
         false <- decoded == [] or ascii?(decoded),
         true <- Enum.all?(decoded, &(IDNA.status(&1) == :valid)),
         true <- normalize(decoded) == decoded do
      {:ok, decoded}
    else
      _ -> :error
    end
  end

  defp decode_label(label), do: {:ok, label}

  defp valid_labels?(labels) do
    bidi_domain? = Enum.any?(labels, &right_to_left?/1)
    Enum.all?(labels, &valid_label?(&1, bidi_domain?))
  end

  # VerifyDnsLength is false, thus an empty label is permitted.
  defp valid_label?([], _bidi_domain?), do: true

  defp valid_label?([first | _] = label, bidi_domain?) do
    not match?([?x, ?n, ?-, ?- | _], label) and
      not IDNA.mark?(first) and
      valid_joiners?(label) and
      (not bidi_domain? or valid_bidi?(label))
  end

  # The ContextJ rules of RFC 5892, appendix A.1 and A.2.
  #
  # U+200D ZERO WIDTH JOINER must follow a virama.
  #
  # U+200C ZERO WIDTH NON-JOINER must follow a virama, or it must be between
  # a character that joins to the left and a character that joins to the
  # right. Transparent characters between them have no effect.
  defp valid_joiners?(label) do
    valid_joiners?([], label)
  end

  defp valid_joiners?(_before, []), do: true

  defp valid_joiners?(before, [0x200D | rest]) do
    after_virama?(before) and valid_joiners?([0x200D | before], rest)
  end

  defp valid_joiners?(before, [0x200C | rest]) do
    (after_virama?(before) or
       (joining_type_after_transparent(before) in [:L, :D] and
          joining_type_after_transparent(rest) in [:R, :D])) and
      valid_joiners?([0x200C | before], rest)
  end

  defp valid_joiners?(before, [code_point | rest]) do
    valid_joiners?([code_point | before], rest)
  end

  # `before` has the previous code points, the nearest one first.
  defp after_virama?([previous | _]), do: IDNA.virama?(previous)
  defp after_virama?([]), do: false

  defp joining_type_after_transparent([]), do: nil

  defp joining_type_after_transparent([code_point | rest]) do
    case IDNA.joining_type(code_point) do
      :T -> joining_type_after_transparent(rest)
      type -> type
    end
  end

  defp right_to_left?(label),
    do: Enum.any?(label, &(IDNA.bidi_class(&1) in @right_to_left_classes))

  # The Bidi rule of RFC 5893, section 2. In a Bidi domain name, the rule
  # applies to each label. The six conditions are: the class of the first
  # character, the classes that a label permits (2 and 5), the class of the
  # last character that is not NSM (3 and 6), and no label with EN and AN (4).
  defp valid_bidi?(label) do
    [first | _] = classes = Enum.map(label, &IDNA.bidi_class/1)
    last = classes |> Enum.reverse() |> Enum.find(&(&1 != :NSM))

    case first do
      :L ->
        last in [:L, :EN] and Enum.all?(classes, &(&1 in @left_to_right_label))

      first when first in [:R, :AL] ->
        last in [:R, :AL, :EN, :AN] and
          Enum.all?(classes, &(&1 in @right_to_left_label)) and
          not (:EN in classes and :AN in classes)

      _other ->
        false
    end
  end

  # ---------------------------------------------------------------------------
  # UTS #46 ToASCII
  # ---------------------------------------------------------------------------

  defp labels_to_ascii([], acc), do: {:ok, acc |> Enum.reverse() |> Enum.join(".")}

  defp labels_to_ascii([label | rest], acc) do
    if ascii?(label) do
      labels_to_ascii(rest, [List.to_string(label) | acc])
    else
      with {:ok, encoded} <- punycode_encode(label) do
        labels_to_ascii(rest, ["xn--" <> List.to_string(encoded) | acc])
      end
    end
  end

  defp ascii?(code_points), do: Enum.all?(code_points, &(&1 < 0x80))

  # ---------------------------------------------------------------------------
  # Punycode (RFC 3492)
  # ---------------------------------------------------------------------------
  #
  # The encoder and the decoder of the `idna` package cost quadratic time in
  # the length of a label: the encoder reads all the label for each
  # different code point, and the decoder inserts each code point in a
  # list. The URL Standard does not limit the length of a label
  # (VerifyDnsLength is false), thus a long host was a large cost.
  #
  # The functions below give the same results with a cost of O(n log n) for
  # a label of n code points. Each step uses a Fenwick tree (a binary
  # indexed tree) in an `:atomics` array: a count of the code points before
  # a position, and a search for the position of the k-th free slot, cost
  # O(log n) each.

  @base 36
  @tmin 1
  @tmax 26
  @skew 38
  @damp 700
  @initial_bias 72
  @initial_n 128
  @maxint 0xFFFF_FFFF

  # The encoder sends the code points that are not ASCII in the sequence of
  # their values, and of their positions for equal values. For each one,
  # the decoder inserts it in the output at an index: the count of the code
  # points at a position before it that are ASCII or that the encoder sent
  # before. The Fenwick tree has a 1 at the position of each such code
  # point.
  defp punycode_encode(code_points) do
    size = length(code_points)
    tree = :atomics.new(max(size, 1), signed: false)
    {basic, others} = classify(code_points, 1, size, tree, [], [])
    count = length(basic)
    output = if count > 0, do: [?- | basic], else: []
    state = {@initial_n, 0, @initial_bias, count}
    others |> Enum.sort() |> encode_deltas(tree, size, count, state, output)
  end

  # The ASCII code points in reverse sequence, and the other code points
  # with their positions.
  defp classify([], _position, _size, _tree, basic, others), do: {basic, others}

  defp classify([code_point | rest], position, size, tree, basic, others)
       when code_point < @initial_n do
    tree_add(tree, position, size, 1)
    classify(rest, position + 1, size, tree, [code_point | basic], others)
  end

  defp classify([code_point | rest], position, size, tree, basic, others) do
    classify(rest, position + 1, size, tree, basic, [{code_point, position} | others])
  end

  # The state is the code point and the index of the decoder after the
  # last insertion, the bias, and the count of the code points in the
  # output of the decoder. The output is in reverse sequence.
  defp encode_deltas([], _tree, _size, _count, _state, output),
    do: {:ok, Enum.reverse(output)}

  defp encode_deltas([{code_point, position} | rest], tree, size, count, state, output) do
    {n, i, bias, length} = state
    index = tree_sum(tree, position - 1, 0)
    delta = (code_point - n) * (length + 1) + index - i

    if delta > @maxint do
      :error
    else
      output = encode_integer(delta, bias, @base, output)
      bias = adapt(delta, length + 1, length == count)
      tree_add(tree, position, size, 1)
      encode_deltas(rest, tree, size, count, {code_point, index + 1, bias, length + 1}, output)
    end
  end

  # A variable-length integer with the digits in reverse sequence.
  defp encode_integer(q, bias, k, output) do
    t = threshold(k, bias)

    if q < t do
      [digit_char(q) | output]
    else
      digit = digit_char(t + rem(q - t, @base - t))
      encode_integer(div(q - t, @base - t), bias, k + @base, [digit | output])
    end
  end

  defp digit_char(value) when value < 26, do: ?a + value
  defp digit_char(value), do: ?0 + value - 26

  # The decoder finds the index of each insertion, and then puts the code
  # points in their final positions. The last insertion is at its index.
  # Each other insertion goes to the slot that is the (index + 1)-th free
  # slot after the later insertions. The ASCII code points go to the slots
  # that stay free.
  defp punycode_decode(encoded) do
    {basic, digits} = split_basic(encoded)

    with true <- Enum.all?(basic, &(&1 < @initial_n)),
         count = length(basic),
         {:ok, inserts, size} <-
           decode_deltas(digits, {@initial_n, 0, @initial_bias}, count, []) do
      {:ok, place(inserts, basic, size)}
    else
      _error -> :error
    end
  end

  # The code points before the last "-" are ASCII code points of the output.
  # A "-" at the start is a digit, thus not valid.
  defp split_basic(encoded) do
    case :string.split(encoded, ~c"-", :trailing) do
      [[_first | _rest] = basic, digits] -> {basic, digits}
      _other -> {[], encoded}
    end
  end

  # The insertions in reverse sequence, each one with its code point and
  # index, and the length of the output.
  defp decode_deltas([], _state, length, inserts), do: {:ok, inserts, length}

  defp decode_deltas(digits, {n, i, bias}, length, inserts) do
    points = length + 1

    # RFC 3492 checks n + i div points for overflow. A value that is more
    # than 2^32 - 1 is also more than U+10FFFF, thus the check of the code
    # point is sufficient.
    with {:ok, next_i, rest} <- decode_integer(digits, i, 1, @base, bias),
         code_point = n + div(next_i, points),
         true <- code_point <= 0x10FFFF and code_point not in 0xD800..0xDFFF do
      index = rem(next_i, points)
      bias = adapt(next_i - i, points, i == 0)
      inserts = [{code_point, index} | inserts]
      decode_deltas(rest, {code_point, index + 1, bias}, points, inserts)
    end
  end

  # RFC 3492 also checks the weight for overflow. With the parameters of
  # Punycode, that check cannot fail: the bias is never more than 204, thus
  # a weight of more than (2^32 - 1) / 35 needs a digit of 26 or more, and
  # the check of the digit fails first.
  defp decode_integer([], _i, _weight, _k, _bias), do: :error

  defp decode_integer([char | rest], i, weight, k, bias) do
    with {:ok, digit} <- digit_value(char),
         true <- digit <= div(@maxint - i, weight) do
      i = i + digit * weight
      t = threshold(k, bias)

      if digit < t,
        do: {:ok, i, rest},
        else: decode_integer(rest, i, weight * (@base - t), k + @base, bias)
    end
  end

  defp digit_value(char) when char in ?0..?9, do: {:ok, char - ?0 + 26}
  defp digit_value(char) when char in ?A..?Z, do: {:ok, char - ?A}
  defp digit_value(char) when char in ?a..?z, do: {:ok, char - ?a}
  defp digit_value(_char), do: :error

  # The Fenwick tree starts with a 1 for each free slot. The slots array
  # has the code point plus 1 at each slot that has a code point.
  defp place(inserts, basic, size) do
    tree = :atomics.new(max(size, 1), signed: true)
    Enum.each(1..size//1, &:atomics.put(tree, &1, &1 &&& -&1))
    slots = :atomics.new(max(size, 1), signed: false)
    step = if size > 0, do: 1 <<< (bit_length(size) - 1), else: 0

    Enum.each(inserts, fn {code_point, index} ->
      slot = tree_find(tree, size, step, index + 1, 0)
      tree_add(tree, slot, size, -1)
      :atomics.put(slots, slot, code_point + 1)
    end)

    fill(slots, 1, size, basic, [])
  end

  defp fill(_slots, slot, size, _basic, output) when slot > size, do: Enum.reverse(output)

  defp fill(slots, slot, size, basic, output) do
    case {:atomics.get(slots, slot), basic} do
      {0, [code_point | rest]} -> fill(slots, slot + 1, size, rest, [code_point | output])
      {value, _basic} -> fill(slots, slot + 1, size, basic, [value - 1 | output])
    end
  end

  defp bit_length(value), do: bit_length(value, 0)
  defp bit_length(0, bits), do: bits
  defp bit_length(value, bits), do: bit_length(value >>> 1, bits + 1)

  defp tree_add(tree, index, size, value) when index <= size do
    :atomics.add(tree, index, value)
    tree_add(tree, index + (index &&& -index), size, value)
  end

  defp tree_add(_tree, _index, _size, _value), do: :ok

  # The sum of the values at the positions 1 to `index`.
  defp tree_sum(_tree, 0, sum), do: sum

  defp tree_sum(tree, index, sum),
    do: tree_sum(tree, index - (index &&& -index), sum + :atomics.get(tree, index))

  # The first position where the sum of the values at the positions 1 to
  # that position is `rank`.
  defp tree_find(_tree, _size, 0, _rank, position), do: position + 1

  defp tree_find(tree, size, step, rank, position) do
    next = position + step

    if next <= size and :atomics.get(tree, next) < rank do
      tree_find(tree, size, step >>> 1, rank - :atomics.get(tree, next), next)
    else
      tree_find(tree, size, step >>> 1, rank, position)
    end
  end

  defp threshold(k, bias) when k <= bias, do: @tmin
  defp threshold(k, bias) when k >= bias + @tmax, do: @tmax
  defp threshold(k, bias), do: k - bias

  defp adapt(delta, points, first?) do
    delta = if first?, do: div(delta, @damp), else: div(delta, 2)
    adapt_bias(delta + div(delta, points), 0)
  end

  defp adapt_bias(delta, k) when delta > div((@base - @tmin) * @tmax, 2),
    do: adapt_bias(div(delta, @base - @tmin), k + @base)

  defp adapt_bias(delta, k), do: k + div((@base - @tmin + 1) * delta, delta + @skew)
end
