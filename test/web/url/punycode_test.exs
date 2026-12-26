defmodule Web.URL.PunycodeTest do
  use ExUnit.Case, async: false

  alias Web.Test.Cost
  alias Web.URL.Punycode

  defp encoded(label) do
    {:ok, text} = Punycode.encode(label)
    text
  end

  test "encode/1 gives the Punycode form of a label" do
    assert Punycode.encode("bücher") == {:ok, "bcher-kva"}
    assert Punycode.encode("") == {:ok, ""}
    assert Punycode.encode("abc") == {:ok, "abc-"}
  end

  # The samples of RFC 3492, section 7.1.
  @samples [
    {[
       0x644,
       0x64A,
       0x647,
       0x645,
       0x627,
       0x628,
       0x62A,
       0x643,
       0x644,
       0x645,
       0x648,
       0x634,
       0x639,
       0x631,
       0x628,
       0x64A,
       0x61F
     ], "egbpdaj6bu4bxfgehfvwxn"},
    {[0x4ED6, 0x4EEC, 0x4E3A, 0x4EC0, 0x4E48, 0x4E0D, 0x8BF4, 0x4E2D, 0x6587],
     "ihqwcrb4cv8a8dqg056pqjye"},
    {[0x33, 0x5E74, 0x42, 0x7D44, 0x91D1, 0x516B, 0x5148, 0x751F], "3B-ww4c5e180e575a65lsy2b"},
    {[0x2D, 0x3E, 0x20, 0x24, 0x31, 0x2E, 0x30, 0x30, 0x20, 0x3C, 0x2D], "-> $1.00 <--"}
  ]

  test "encode/1 and decode/1 give the samples of RFC 3492" do
    for {code_points, text} <- @samples do
      label = List.to_string(code_points)
      assert Punycode.encode(label) == {:ok, text}
      assert Punycode.decode(text) == {:ok, label}
    end
  end

  test "decode/1 gives an error for text that is not valid Punycode" do
    # A digit that is not valid, and a "-" at the start.
    assert Punycode.decode("a!") == :error
    assert Punycode.decode("-a") == :error
    # A code point before the last "-" that is not ASCII.
    assert Punycode.decode("é-a") == :error
    # The text ends in a number.
    assert Punycode.decode("b") == :error
    # The code point is U+DCC1, a surrogate, or U+1C65146E, more than
    # U+10FFFF.
    assert Punycode.decode("999b") == :error
    assert Punycode.decode("0000000b") == :error
    # A number is more than 2^32 - 1. After 100,000 code points, the value
    # gives a valid code point, but RFC 3492 refuses it.
    assert Punycode.decode("99999999999") == :error
    long = String.duplicate("a", 100_000) <> "-99999999a"
    assert Punycode.decode(long) == :error
    assert catch_exit(:punycode.decode(String.to_charlist(long))) == :overflow
  end

  test "encode/1 gives an error when a number is more than 2^32 - 1" do
    # The first delta is (0x2B740 - 0x80) * 30,001, which is more than
    # 2^32 - 1.
    label = String.duplicate("a", 30_000) <> <<0x2B740::utf8>>
    assert Punycode.encode(label) == :error
    assert {:ok, _text} = Punycode.encode(String.duplicate("a", 20_000) <> <<0x2B740::utf8>>)

    # The URL Standard: a failure of domain to ASCII is a host that is not
    # valid.
    assert valid_host?(<<0x2B740::utf8>>)
    refute valid_host?(label)
    assert Web.URL.parse("http://" <> label <> "/") == nil
  end

  test "encode/1 and decode/1 of a long label give the results of the idna package" do
    code_points =
      for index <- 1..3_000, do: Enum.at([?a, 0xE9, 0x4E00 + rem(index * 31, 500)], rem(index, 3))

    label = List.to_string(code_points)
    expected = code_points |> :punycode.encode() |> List.to_string()

    assert Punycode.encode(label) == {:ok, expected}
    assert Punycode.decode(expected) == {:ok, label}
  end

  # A label of `count` different code points.
  defp long_label(count) do
    for index <- 1..count, into: "", do: <<0x4E00 + rem(index * 7919, 20_000)::utf8>>
  end

  test "encode/1 and decode/1 cost O(n log n) time for a label of n code points" do
    small = long_label(10_000)
    large = long_label(20_000)
    small_text = encoded(small)
    large_text = encoded(large)

    small_cost = Cost.reductions(fn -> Punycode.encode(small) end)
    large_cost = Cost.reductions(fn -> Punycode.encode(large) end)
    assert large_cost < 2.5 * small_cost, "encode: #{small_cost}, #{large_cost}"

    small_cost = Cost.reductions(fn -> Punycode.decode(small_text) end)
    large_cost = Cost.reductions(fn -> Punycode.decode(large_text) end)
    assert large_cost < 2.5 * small_cost, "decode: #{small_cost}, #{large_cost}"

    # A host with a label "xn--" and a label that is not ASCII decodes the
    # Punycode.
    small_cost = Cost.reductions(fn -> valid_host?("é.xn--" <> small_text) end)
    large_cost = Cost.reductions(fn -> valid_host?("é.xn--" <> large_text) end)
    assert large_cost < 2.5 * small_cost, "to_ascii: #{small_cost}, #{large_cost}"
  end

  test "to_ascii/1 converts a domain to its ASCII form" do
    assert host_to_ascii("Example。Com") == "example.com"
    assert host_to_ascii("bücher.example.") == "xn--bcher-kva.example."
    assert host_to_ascii("faß.de") == "xn--fa-hia.de"
    assert host_to_ascii("☃.com") == "xn--n3h.com"
    assert host_to_ascii("ab\u00AD.com") == "ab.com"
    assert host_to_ascii("l·l.com") == "xn--ll-0ea.com"
    assert host_to_ascii("a·b.com") == "xn--ab-0ea.com"
  end

  test "to_ascii/1 keeps an empty label" do
    assert host_to_ascii("bücher..example") == "xn--bcher-kva..example"
    assert valid_host?("bücher..example")
  end

  test "to_ascii/1 gives an error for a domain that is not valid" do
    # A forbidden domain code point, and an empty result.
    assert Punycode.to_ascii("Foo Bar") == :error
    assert Punycode.to_ascii("") == :error
    assert Punycode.to_ascii(<<0xAD::utf8>>) == :error
  end

  # `:unicode.characters_to_nfc_list/1` of some releases of Erlang/OTP is not
  # correct for Hangul. For example, it removes U+11A7 after a syllable with no
  # final consonant: two different domains then had one ASCII form.
  describe "a domain with Hangul" do
    @first_syllable 0xAC00
    # The vowel U+11A7, the first and the last final consonant, and the code
    # point after them.
    @jamo [0x11A7, 0x11A8, 0x11C2, 0x11C3]

    test "composes only a final consonant with a syllable that has none" do
      for syllable <- @first_syllable..0xD7A3, jamo <- @jamo do
        open? = rem(syllable - @first_syllable, 28) == 0

        expected =
          if open? and jamo in 0x11A8..0x11C2,
            do: [syllable + jamo - 0x11A7],
            else: [syllable, jamo]

        assert Punycode.normalize([syllable, jamo]) == expected
      end
    end

    test "composes each initial consonant and each vowel" do
      for {initial, i} <- Enum.with_index(0x1100..0x1112),
          {vowel, v} <- Enum.with_index(0x1161..0x1175) do
        assert Punycode.normalize([initial, vowel]) == [@first_syllable + (i * 21 + v) * 28]
      end

      # The code points before and after the ranges.
      for {initial, vowel} <- [{0x1113, 0x1161}, {0x1100, 0x1160}, {0x1100, 0x1176}],
          do: assert(Punycode.normalize([initial, vowel]) == [initial, vowel])
    end

    # The leads of the issue 11889 of Erlang/OTP: each one is in a grapheme
    # cluster with the syllable.
    test "keeps a syllable after a code point of the same grapheme cluster" do
      for lead <- [0x1100, 0x1113, 0x115E, 0xA960, 0xA97C, 0x600, 0xD4E, 0x110CD, 0x111C2],
          do: assert(Punycode.normalize([lead, 0xB3A0]) == [lead, 0xB3A0])
    end

    test "normalizes the parts between Hangul" do
      assert Punycode.normalize(~c"e\u0301가\u0323\u0301\u11A8e\u0301") ==
               ~c"é가\u0323\u0301\u11A8é"

      # KANNADA VOWEL SIGN OO has a decomposition.
      assert Punycode.normalize([0xAC00, 0xCCA]) == [0xAC00, 0xCCA]
    end

    test "gives a different ASCII form to a domain with U+11A7" do
      assert Punycode.to_ascii("가.example") == {:ok, "xn--o39a.example"}
      assert Punycode.to_ascii("가\u11A7.example") == {:ok, "xn--qud9310f.example"}
      assert Punycode.to_ascii("\u1100\u1161\u11A7.example") == {:ok, "xn--qud9310f.example"}
      # The label with the prefix xn-- is in the normalized form.
      assert Punycode.to_ascii("xn--qud9310f.ü") == {:ok, "xn--qud9310f.xn--tda"}
    end
  end

  test "to_ascii/1 applies the rules for joiners" do
    # A joiner after a virama is valid.
    assert valid_host?(<<0x915::utf8, 0x94D::utf8, 0x200D::utf8, ".com">>)
    assert valid_host?(<<0x915::utf8, 0x94D::utf8, 0x200C::utf8, ".com">>)

    # U+200C between two Arabic letters that join is valid. A transparent
    # mark between them has no effect.
    assert valid_host?(<<0x644::utf8, 0x670::utf8, 0x200C::utf8, 0x6EF::utf8>>)

    refute valid_host?(<<0x644::utf8, 0x200C::utf8>>)
    refute valid_host?(<<0x200D::utf8, "a.com">>)
  end

  test "to_ascii/1 applies the Bidi rule to each label of a Bidi domain" do
    assert valid_host?(<<0x5D0::utf8, ".example">>)
    refute valid_host?(<<0x5D0::utf8, ".1example">>)
  end

  test "to_ascii/1 accepts each ASCII host, also with a label that is not valid Punycode" do
    # The URL Standard gives an ASCII domain in lowercase, and does not use
    # the result of Unicode ToASCII, because browsers accept these hosts.
    for host <- [
          "xn--",
          "xn--0",
          "xn--a",
          "a.xn--",
          # The decoded label is U+200C, which CheckJoiners does not accept.
          "xn--1ug",
          # The decoded label is ASCII only.
          "xn--ascii-",
          # The decoded label starts with a combining mark.
          "xn--" <> encoded(<<0x301::utf8, "a">>),
          # The decoded label is not in the mapped form.
          "xn--" <> encoded(<<0xFF41::utf8, 0xE9::utf8>>),
          # The decoded label has a value that is not a Unicode code point.
          "xn--0000000b"
        ] do
      assert valid_host?(host)
      assert host_to_ascii(String.upcase(host)) == host
    end
  end

  test "to_ascii/1 rejects a label with the prefix xn-- in a host that is not ASCII" do
    # The label contains a character that is not ASCII.
    refute valid_host?(<<"xn--a", 0xE9::utf8>>)
    # The first label is not valid Punycode, and the second label is not ASCII.
    refute valid_host?(<<"xn--0000000b.", 0xE9::utf8>>)
    # The first label decodes to a label that is not in the mapped form.
    refute valid_host?("xn--" <> encoded(<<0xFF41::utf8, 0xE9::utf8>>) <> <<".", 0xE9::utf8>>)
  end

  test "to_ascii/1 rejects an ASCII host with a forbidden code point" do
    for host <- ["foo bar", "a%b", "a|b", "xn--a<b", "a\\b"] do
      refute valid_host?(host)
    end
  end

  test "to_ascii/1 accepts a valid host" do
    assert valid_host?("☃.com")
    assert valid_host?("l·l.com")
  end

  test "to_ascii/1 rejects a host that is not valid" do
    refute valid_host?("xn--mañana.com")
    refute valid_host?("foo bar")
    refute valid_host?("́a.com")
    refute valid_host?("a\u200Cb.com")
    refute valid_host?("a\u200Db.com")
    refute valid_host?("a\u00A0b.com")
    refute valid_host?("abcא.com")
    refute valid_host?("�.com")
  end

  test "a file in the working directory does not change the result" do
    tmp_dir = Path.join(System.tmp_dir!(), "web-punycode-#{System.unique_integer([:positive])}")
    fixture_dir = Path.join([tmp_dir, "tmp", "wpt_cache"])
    File.mkdir_p!(fixture_dir)

    File.write!(
      Path.join(fixture_dir, "toascii.json"),
      JSON.encode!([%{"input" => "fixture.example", "output" => "mapped.example"}])
    )

    try do
      File.cd!(tmp_dir, fn ->
        assert host_to_ascii("fixture.example") == "fixture.example"
      end)
    after
      File.rm_rf!(tmp_dir)
    end
  end

  defp valid_host?(domain), do: match?({:ok, _ascii}, Punycode.to_ascii(domain))

  defp host_to_ascii(domain) do
    {:ok, ascii} = Punycode.to_ascii(domain)
    ascii
  end
end
