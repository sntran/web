defmodule Web.Internal.HTTPDateTest do
  # The dates of RFC 9110, section 5.6.7.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.HTTPDate

  # 1994-11-06 08:49:37 GMT, the example of the RFC.
  @example 784_111_777
  # 2026-01-01 00:00:00 GMT.
  @now 1_767_225_600

  test "reads the three formats" do
    for date <- [
          "Sun, 06 Nov 1994 08:49:37 GMT",
          "Sunday, 06-Nov-94 08:49:37 GMT",
          "Sun Nov  6 08:49:37 1994",
          "Sun Nov 06 08:49:37 1994"
        ],
        do: assert(HTTPDate.parse(date, @now) == @example)
  end

  test "ignores the case, the spaces around the date, and the name of the day" do
    for date <- [
          "sun, 06 nov 1994 08:49:37 gmt",
          "SUN, 06 NOV 1994 08:49:37 GMT",
          "  Sun, 06 Nov 1994 08:49:37 GMT\t",
          "Mon, 06 Nov 1994 08:49:37 GMT"
        ],
        do: assert(HTTPDate.parse(date, @now) == @example)
  end

  test "a year of two digits is at most 50 years in the future" do
    year = fn digits ->
      seconds = HTTPDate.parse("Sunday, 01-Jan-#{digits} 00:00:00 GMT", @now)
      DateTime.from_unix!(seconds).year
    end

    assert year.("26") == 2026
    assert year.("75") == 2075
    assert year.("76") == 2076
    assert year.("77") == 1977
    assert year.("99") == 1999
    assert year.("00") == 2000
  end

  test "reads a leap second, and a leap day" do
    assert HTTPDate.parse("Sat, 31 Dec 2016 23:59:60 GMT", @now) == 1_483_228_800
    assert HTTPDate.parse("Thu, 29 Feb 2024 00:00:00 GMT", @now) == 1_709_164_800
    assert HTTPDate.parse("Wed, 29 Feb 2023 00:00:00 GMT", @now) == nil
  end

  test "gives nil for a value that is not a date" do
    for value <- [
          "",
          "0",
          "-1",
          "yesterday",
          "Sun, 06 Nov 1994 08:49:37",
          "Sun, 06 Nov 1994 08:49:37 UTC",
          "Sun, 06 Nov 1994 08:49:37 +0000",
          "Sun, 06 Nov 1994 8:49:37 GMT",
          "Sun, 6 Nov 1994 08:49:37 GMT",
          "Sun, 06 Abc 1994 08:49:37 GMT",
          "Sun, 32 Nov 1994 08:49:37 GMT",
          "Sun, 00 Nov 1994 08:49:37 GMT",
          "Sun, 06 Nov 19x4 08:49:37 GMT",
          "Sun, +6 Nov 1994 08:49:37 GMT",
          "Sun, 06 Nov 1994 24:49:37 GMT",
          "Sun, 06 Nov 1994 08:60:37 GMT",
          "Sun, 06 Nov 1994 08:49:61 GMT",
          "Sun, 06 Nov 1994 08:49:-7 GMT",
          "Sun, 06 Nov 1994 08-49-37 GMT",
          "Sunday, 06-Nov-9x 08:49:37 GMT",
          "Sunday, 06-Nov-94 08:49:37 UTC",
          "Sunday, 06-Nov-1994 08:49:37 GMT",
          "a, b, c",
          "Sun Nov  6 08:49:37 199x",
          "Sun Nov    08:49:37 1994",
          <<"Sun, 06 Nov 1994 08:49:", 0xFF, 0xFE, " GMT">>
        ],
        do: assert({value, HTTPDate.parse(value, @now)} == {value, nil})
  end

  property "reads each date that a server writes" do
    check all(seconds <- integer(0..4_102_444_799)) do
      date = DateTime.from_unix!(seconds)
      fixdate = Calendar.strftime(date, "%a, %d %b %Y %H:%M:%S GMT")
      asctime = Calendar.strftime(date, "%a %b %d %H:%M:%S %Y")

      assert HTTPDate.parse(fixdate, @now) == seconds
      assert HTTPDate.parse(asctime, @now) == seconds
    end
  end

  property "gives a time or nil for each value" do
    check all(value <- binary(max_length: 40)) do
      time = HTTPDate.parse(value, @now)
      assert time == nil or is_integer(time)
    end
  end
end
