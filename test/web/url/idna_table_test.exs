defmodule Web.URL.IDNATableTest do
  # `Web.URL.IDNA` against the tables of the package `idna`, which is the
  # reference here. The two have the data of Unicode 18.0.0. After an update
  # of the package to a later version, make `idna.txt` again.
  use ExUnit.Case, async: true

  alias Web.URL.IDNA

  @parts 8

  # The scalar values, in parts: the tests of the parts run one after the
  # other, and each one has a short time.
  for part <- 0..(@parts - 1) do
    test "each code point has the properties of the reference (#{part + 1} of #{@parts})" do
      size = div(0x110000, @parts)
      first = unquote(part) * size

      for code_point <- first..(first + size - 1), code_point not in 0xD800..0xDFFF do
        status = IDNA.status(code_point)
        expected = reference_status(code_point)

        if status != expected or
             (status == :valid and properties(code_point) != reference(code_point)) do
          flunk("U+#{Integer.to_string(code_point, 16)}: #{inspect({status, expected})}")
        end
      end
    end
  end

  test "a deviation character is valid, and a mapping can have more than one code point" do
    assert IDNA.status(0xDF) == :valid
    assert IDNA.status(0x3C2) == :valid
    assert IDNA.status(?A) == {:mapped, ~c"a"}
    assert IDNA.status(0xA8) == {:mapped, [0x20, 0x308]}
    assert IDNA.status(0xAD) == :ignored
    assert IDNA.status(0x80) == :disallowed
    assert IDNA.status(0x10FFFF) == :disallowed
  end

  test "the properties of a code point" do
    # HEBREW LETTER ALEF, ARABIC LETTER BEH, DEVANAGARI SIGN VIRAMA, and
    # COMBINING GRAVE ACCENT.
    assert properties(0x5D0) == {:R, :U, false, false}
    assert properties(0x628) == {:AL, :D, false, false}
    assert properties(0x94D) == {:NSM, :T, true, true}
    assert properties(0x300) == {:NSM, :T, true, false}
  end

  defp properties(code_point) do
    {IDNA.bidi_class(code_point), IDNA.joining_type(code_point), IDNA.mark?(code_point),
     IDNA.virama?(code_point)}
  end

  defp reference_status(code_point) do
    case :idna_mapping.uts46_map(code_point) do
      :V -> :valid
      {:D, _replacement} -> :valid
      {:M, replacement} -> {:mapped, replacement}
      :I -> :ignored
      :X -> :disallowed
    end
  end

  defp reference(code_point) do
    # The large ranges of letters, such as the CJK ideographs, have no entry.
    category =
      case :idna_data.lookup(code_point) do
        {category, _bidi_class} -> List.to_string(category)
        false -> "Lo"
      end

    {code_point |> :idna_data.bidirectional() |> List.to_atom(),
     joining_type(:idna_data.joining_types(code_point), category),
     String.starts_with?(category, "M"), :idna_data.ccc(code_point) == 9}
  end

  # The table of the package has the explicit types only. The Unicode
  # Standard gives the type T to each other character of the category Mn,
  # Me, or Cf.
  defp joining_type(:undefined, category) when category in ["Mn", "Me", "Cf"], do: :T
  defp joining_type(type, _category) when type in [:undefined, ~c"C"], do: :U
  defp joining_type(type, _category), do: List.to_atom(type)
end
