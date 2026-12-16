defmodule Web.PerformanceServerTimingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.ResourceTiming
  alias Web.PerformanceServerTiming

  doctest Web.PerformanceServerTiming

  # The metrics of a response with the given values of `Server-Timing`.
  # The HTTP client removes the white space at the start and at the end of
  # a value, as HTTP specifies.
  defp metrics(values) do
    headers = for value <- values, do: {"server-timing", String.trim(value, " ")}

    headers
    |> Enum.map(fn {name, value} -> {name, String.trim(value, "\t")} end)
    |> ResourceTiming.get_decode_split("server-timing")
    |> PerformanceServerTiming.__parse__()
    |> Enum.map(&{&1.name, &1.duration, &1.description})
  end

  # The 85 cases of `server-timing/server_timing_header-parsing.https.html`
  # of WPT: the number of the case, the values of the header, and the
  # metrics (name, duration, description).
  @cases [
    {0, [" "], []},
    {1, [" metric"], [{"metric", 0.0, ""}]},
    {2, [" metric;dur=123.4"], [{"metric", 123.4, ""}]},
    {3, [" metric;dur=\"123.4\""], [{"metric", 123.4, ""}]},
    {4, [" metric;desc=description"], [{"metric", 0.0, "description"}]},
    {5, [" metric;desc=\"description\""], [{"metric", 0.0, "description"}]},
    {6, [" metric;dur=123.4;desc=description"], [{"metric", 123.4, "description"}]},
    {7, [" metric;desc=description;dur=123.4"], [{"metric", 123.4, "description"}]},
    {8, [" aB3!#$%&'*+-.^_`|~"], [{"aB3!#$%&'*+-.^_`|~", 0.0, ""}]},
    {9, [" metric;desc=\"descr;,=iption\";dur=123.4"], [{"metric", 123.4, "descr;,=iption"}]},
    {10, [" metric ; "], [{"metric", 0.0, ""}]},
    {11, [" metric , "], [{"metric", 0.0, ""}]},
    {12, [" metric ; dur = 123.4 ; desc = description"], [{"metric", 123.4, "description"}]},
    {13, [" metric ; desc = description ; dur = 123.4"], [{"metric", 123.4, "description"}]},
    {14, [" metric;desc = \"description\""], [{"metric", 0.0, "description"}]},
    {15,
     [
       " metric1;dur=12.3;desc=description1,metric2;dur=45.6;desc=description2,metric3;dur=78.9;desc=description3"
     ],
     [
       {"metric1", 12.3, "description1"},
       {"metric2", 45.6, "description2"},
       {"metric3", 78.9, "description3"}
     ]},
    {16, [" metric1,metric2 ,metric3, metric4 , metric5"],
     [
       {"metric1", 0.0, ""},
       {"metric2", 0.0, ""},
       {"metric3", 0.0, ""},
       {"metric4", 0.0, ""},
       {"metric5", 0.0, ""}
     ]},
    {17, [" metric;desc=\"description\""], [{"metric", 0.0, "description"}]},
    {18, [" metric;desc=\"\t description \t\""], [{"metric", 0.0, "\t description \t"}]},
    {19, [" metric;desc=\"descr\\\"iption\""], [{"metric", 0.0, "descr\"iption"}]},
    {20, [" metric;desc=\\"], [{"metric", 0.0, ""}]},
    {21, [" metric;desc=\""], [{"metric", 0.0, ""}]},
    {22, [" metric;desc=\\\\"], [{"metric", 0.0, ""}]},
    {23, [" metric;desc=\\\""], [{"metric", 0.0, ""}]},
    {24, [" metric;desc=\"\\"], [{"metric", 0.0, ""}]},
    {25, [" metric;desc=\"\""], [{"metric", 0.0, ""}]},
    {26, [" metric;desc=\\\\\\"], [{"metric", 0.0, ""}]},
    {27, [" metric;desc=\\\\\""], [{"metric", 0.0, ""}]},
    {28, [" metric;desc=\\\"\\"], [{"metric", 0.0, ""}]},
    {29, [" metric;desc=\\\"\""], [{"metric", 0.0, ""}]},
    {30, [" metric;desc=\"\\\\"], [{"metric", 0.0, ""}]},
    {31, [" metric;desc=\"\\\""], [{"metric", 0.0, ""}]},
    {32, [" metric;desc=\"\"\\"], [{"metric", 0.0, ""}]},
    {33, [" metric;desc=\"\"\""], [{"metric", 0.0, ""}]},
    {34, [" metric;desc=\\\\\\\\"], [{"metric", 0.0, ""}]},
    {35, [" metric;desc=\\\\\\\""], [{"metric", 0.0, ""}]},
    {36, [" metric;desc=\\\\\"\\"], [{"metric", 0.0, ""}]},
    {37, [" metric;desc=\\\\\"\""], [{"metric", 0.0, ""}]},
    {38, [" metric;desc=\\\"\\\\"], [{"metric", 0.0, ""}]},
    {39, [" metric;desc=\\\"\\\""], [{"metric", 0.0, ""}]},
    {40, [" metric;desc=\\\"\"\\"], [{"metric", 0.0, ""}]},
    {41, [" metric;desc=\\\"\"\""], [{"metric", 0.0, ""}]},
    {42, [" metric;desc=\"\\\\\\"], [{"metric", 0.0, ""}]},
    {43, [" metric;desc=\"\\\\\""], [{"metric", 0.0, "\\"}]},
    {44, [" metric;desc=\"\\\"\\"], [{"metric", 0.0, ""}]},
    {45, [" metric;desc=\"\\\"\""], [{"metric", 0.0, "\""}]},
    {46, [" metric;desc=\"\"\\\\"], [{"metric", 0.0, ""}]},
    {47, [" metric;desc=\"\"\\\""], [{"metric", 0.0, ""}]},
    {48, [" metric;desc=\"\"\"\\"], [{"metric", 0.0, ""}]},
    {49, [" metric;desc=\"\"\"\""], [{"metric", 0.0, ""}]},
    {50, [" metric;dur=12.3;desc=description1,metric;dur=45.6;desc=description2"],
     [{"metric", 12.3, "description1"}, {"metric", 45.6, "description2"}]},
    {51, [" metric;DuR=123.4;DeSc=description"], [{"metric", 123.4, "description"}]},
    {52, [" MeTrIc;desc=DeScRiPtIoN"], [{"MeTrIc", 0.0, "DeScRiPtIoN"}]},
    {53, [" metric;dur=foo"], [{"metric", 0.0, ""}]},
    {54, [" metric;dur=\"foo\""], [{"metric", 0.0, ""}]},
    {55, [" metric1;foo=bar;desc=description;foo=bar;dur=123.4;foo=bar,metric2"],
     [{"metric1", 123.4, "description"}, {"metric2", 0.0, ""}]},
    {56, [" metric;dur=123.4;dur=567.8"], [{"metric", 123.4, ""}]},
    {57, [" metric;dur=foo;dur=567.8"], [{"metric", 0.0, ""}]},
    {58, [" metric;desc=description1;desc=description2"], [{"metric", 0.0, "description1"}]},
    {59, [" metric;dur;dur=123.4;desc=description"], [{"metric", 0.0, "description"}]},
    {60, [" metric;dur=;dur=123.4;desc=description"], [{"metric", 0.0, "description"}]},
    {61, [" metric;desc;desc=description;dur=123.4"], [{"metric", 123.4, ""}]},
    {62, [" metric;desc=;desc=description;dur=123.4"], [{"metric", 123.4, ""}]},
    {63, [" metric;desc=d1 d2;dur=123.4"], [{"metric", 123.4, "d1"}]},
    {64, [" metric1;desc=d1 d2,metric2"], [{"metric1", 0.0, "d1"}, {"metric2", 0.0, ""}]},
    {65, [" metric;desc=\"d1\" d2;dur=123.4"], [{"metric", 123.4, "d1"}]},
    {66, [" metric1;desc=\"d1\" d2,metric2"], [{"metric1", 0.0, "d1"}, {"metric2", 0.0, ""}]},
    {67, [" metric==   \"\"foo;dur=123.4"], [{"metric", 123.4, ""}]},
    {68, [" metric1==   \"\"foo,metric2"], [{"metric1", 0.0, ""}, {"metric2", 0.0, ""}]},
    {69, [" metric;dur foo=12"], [{"metric", 0.0, ""}]},
    {70, [" metric;foo dur=12"], [{"metric", 0.0, ""}]},
    {71, ["  "], []},
    {72, [" ="], []},
    {73, [" ["], []},
    {74, [" ]"], []},
    {75, [" ;"], []},
    {76, [" ,"], []},
    {77, [" =;"], []},
    {78, [" ;="], []},
    {79, [" =,"], []},
    {80, [" ,="], []},
    {81, [" ;,"], []},
    {82, [" ,;"], []},
    {83, [" =;,"], []},
    {84, [" metric;\tdesc=\ttabs-should-get-trimmed\t;dur=\t42\t"],
     [{"metric", 42.0, "tabs-should-get-trimmed"}]}
  ]

  describe "the parse of the header" do
    test "gives the metrics of each case of WPT" do
      for {number, values, expected} <- @cases do
        assert {number, metrics(values)} == {number, expected}
      end
    end

    test "gives each byte of a value as one code point" do
      assert metrics(["m;desc=\"\xE9\""]) == [{"m", 0.0, "é"}]
    end

    test "gives a metric for each value of a header that comes more than one time" do
      assert metrics(["a;dur=1", "b;desc=x, c"]) ==
               [{"a", 1.0, ""}, {"b", 0.0, "x"}, {"c", 0.0, ""}]
    end

    # A header value is bytes: the description has the code point of each
    # byte (isomorphic decode). The test uses ASCII.
    property "gives the name, the duration, and the description of a valid metric" do
      check all(
              name <- token(),
              duration <- float(min: 0.0, max: 1.0e12),
              description <- string(Enum.concat([[?\t], 0x20..0x7E]), max_length: 20)
            ) do
        value = "#{name};dur=#{Float.to_string(duration)};desc=#{quote_string(description)}"
        assert metrics([value]) == [{name, duration, description}]
      end
    end

    property "never raises, and gives each name as a token" do
      check all(value <- string(Enum.concat([0x20..0x7E, [?\t], 0x80..0xFF]), max_length: 30)) do
        for {name, duration, description} <- metrics([value]) do
          assert name =~ ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
          assert is_float(duration)
          assert is_binary(description)
        end
      end
    end
  end

  describe "the duration" do
    # The rules for parsing floating-point number values of the HTML
    # Standard.
    defp duration(text) do
      [%PerformanceServerTiming{duration: duration}] =
        PerformanceServerTiming.__parse__(["m;dur=\"#{text}\""])

      duration
    end

    test "follows the rules for parsing floating-point number values" do
      for {text, expected} <- [
            {"1", 1.0},
            {"+1.5", 1.5},
            {"-2.25", -2.25},
            {" \n1", 1.0},
            {".5", 0.5},
            {"-.5", -0.5},
            {"1.", 1.0},
            {"1e3", 1000.0},
            {"1E-3", 0.001},
            {"1e+2", 100.0},
            {"1e", 1.0},
            {"1e-", 1.0},
            {"1e+", 1.0},
            {"1ex", 1.0},
            {"12abc", 12.0},
            {"007.50", 7.5},
            {"0", 0.0},
            {"-0", 0.0},
            {"0.000", 0.0},
            {"1e-400", 0.0},
            {"-1e-400", 0.0},
            {"1e-500", 0.0},
            {"4.9e-324", 4.9e-324},
            {"1.7976931348623157e308", 1.797_693_134_862_315_7e308},
            {"", 0.0},
            {"-", 0.0},
            {"+", 0.0},
            {".", 0.0},
            {".e1", 0.0},
            {"abc", 0.0},
            {"--1", 0.0},
            {"1e309", 0.0},
            {"1e500", 0.0},
            {"1.8e308", 0.0},
            {"1e0000000003", 1000.0},
            {"5e000", 5.0},
            {"5e-0", 5.0},
            {"1e1000000000", 0.0},
            {"1e-1000000000", 0.0},
            {"1e" <> String.duplicate("9", 100_000), 0.0},
            {"1e-" <> String.duplicate("9", 100_000), 0.0},
            {"0." <> String.duplicate("0", 2000) <> "1e2003", 100.0}
          ] do
        # The comparison is strict: -0.0 is not 0.0.
        assert {text, duration(text)} === {text, expected}
      end
    end

    property "gives each float of `Float.to_string/1`" do
      check all(number <- float()) do
        expected = if number == 0.0, do: 0.0, else: number
        assert duration(Float.to_string(number)) == expected
      end
    end

    property "gives each integer as a float" do
      check all(number <- integer(-1_000_000_000..1_000_000_000)) do
        assert duration(Integer.to_string(number)) == number * 1.0
      end
    end
  end

  test "to_json gives the attributes" do
    metric = %PerformanceServerTiming{name: "a", duration: 1.5, description: "b"}

    assert PerformanceServerTiming.to_json(metric) ==
             %{"name" => "a", "duration" => 1.5, "description" => "b"}

    assert PerformanceServerTiming.to_json(%PerformanceServerTiming{}) ==
             %{"name" => "", "duration" => 0.0, "description" => ""}
  end

  defp token do
    string(Enum.concat([~c"!#$%&'*+-.^_`|~", ?0..?9, ?a..?z, ?A..?Z]), min_length: 1)
  end

  # An HTTP quoted string.
  defp quote_string(text) do
    "\"" <> String.replace(text, ["\\", "\""], &("\\" <> &1)) <> "\""
  end
end
