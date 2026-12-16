defmodule Web.URL.EncodingTest do
  use ExUnit.Case, async: false

  use Web.Platform.Test,
    urls: [
      "https://raw.githubusercontent.com/web-platform-tests/wpt/master/url/resources/toascii.json",
      "https://raw.githubusercontent.com/web-platform-tests/wpt/master/url/resources/percent-encoding.json"
    ],
    prefix: "URL Encoding WPT compliance"

  use ExUnitProperties

  alias Web.Test.Cost
  alias Web.URL.{Encoding, IP}

  @impl Web.Platform.Test
  def web_platform_test(%{"input" => input, "output" => output} = test_case)
      when is_map(output) do
    run_percent_encoding_test!(test_case, input, output)
  end

  def web_platform_test(%{"input" => input, "output" => output} = test_case)
      when is_binary(output) or is_nil(output) do
    run_host_ascii_test!(test_case, input, output)
  end

  def web_platform_test(test_case) when is_binary(test_case) do
    run_simple_encoding_test!(test_case)
  end

  def web_platform_test(_test_case), do: :ok

  defp run_simple_encoding_test!(_test_case), do: :ok

  defp run_host_ascii_test!(test_case, input, expected_output) do
    if String.contains?(Map.get(test_case, "comment", ""), "(ignored)") do
      :ok
    else
      failure = Map.get(test_case, "failure", false)

      actual =
        if IP.valid_host?(input, "https:") do
          IP.normalize_host(input, "https:")
        else
          nil
        end

      cond do
        failure and is_nil(actual) ->
          :ok

        failure ->
          raise ExUnit.AssertionError,
            message:
              "Expected host parsing to fail for #{inspect(input)}, but got #{inspect(actual)}"

        actual == expected_output ->
          :ok

        true ->
          raise ExUnit.AssertionError,
            message:
              "Host ASCII mismatch for #{inspect(input)}: expected #{inspect(expected_output)}, got #{inspect(actual)}"
      end
    end
  end

  defp run_percent_encoding_test!(_test_case, input, outputs) do
    case Map.get(outputs, "utf-8") do
      nil ->
        :ok

      expected ->
        actual = Encoding.percent_encode_utf8(input)

        if actual == expected do
          :ok
        else
          raise ExUnit.AssertionError,
            message:
              "UTF-8 percent-encoding mismatch for #{inspect(input)}: expected #{inspect(expected)}, got #{inspect(actual)}"
        end
    end
  end

  test "encoding preserves percent escapes and encodes unicode bytes" do
    assert Encoding.percent_encode_non_ascii("%2F☃") == "%2F%E2%98%83"
    assert Encoding.percent_encode_utf8("%2F \u007F") == "%2F%20%7F"
    assert Encoding.percent_encode_non_ascii("abc") == "abc"

    assert Encoding.normalize_special_path_separators("a\\b?c\\d#e\\f", true) ==
             "a/b?c\\d#e\\f"
  end

  test "a \"%\" with no two hex digits after it stays, and the code points after it encode" do
    # The URL Standard does not give "%" a special meaning when it encodes.
    # Before, a "%" and one hex digit kept the next code point.
    assert Encoding.percent_encode_non_ascii("%1é") == "%1%C3%A9"
    assert Encoding.percent_encode_utf8("%1é") == "%1%C3%A9"
    assert Encoding.percent_encode_utf8("%1 %") == "%1%20%"
    assert Encoding.encode_path_component("%zé%") == "%z%C3%A9%"
  end

  # The URL Standard encodes each code point in the set, and keeps each
  # other code point. "%" is in no set.
  defp reference_encode(input, set?) do
    for <<char::utf8 <- input>>, into: "" do
      if set?.(char), do: encode_bytes(<<char::utf8>>), else: <<char::utf8>>
    end
  end

  defp encode_bytes(bytes),
    do: for(<<byte <- bytes>>, into: "", do: "%" <> Base.encode16(<<byte>>))

  property "percent_encode_utf8/1 and percent_encode_non_ascii/1 encode each code point of the set" do
    check all(input <- string([?%, ?a, ?F, ?1, ?\s, 0x7F, 0x00..0x05, ?é, ?☃, 0x1F600])) do
      assert Encoding.percent_encode_utf8(input) ==
               reference_encode(input, &(&1 <= 0x20 or &1 >= 0x7F))

      assert Encoding.percent_encode_non_ascii(input) == reference_encode(input, &(&1 > 0x7F))
    end
  end

  test "the encoding of an input with many \"%\" costs linear time" do
    small = String.duplicate("%é", 20_000)
    large = String.duplicate("%é", 40_000)

    for encode <- [
          &Encoding.percent_encode_utf8/1,
          &Encoding.percent_encode_non_ascii/1,
          &Encoding.encode_path_component/1
        ] do
      small_cost = Cost.reductions(fn -> encode.(small) end)
      large_cost = Cost.reductions(fn -> encode.(large) end)
      assert large_cost < 2.5 * small_cost, "#{small_cost}, #{large_cost}"
    end
  end
end
