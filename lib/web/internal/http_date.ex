defmodule Web.Internal.HTTPDate do
  @moduledoc false

  # The dates of HTTP: "Date/Time Formats" of RFC 9110, section 5.6.7. A
  # recipient must accept the three formats:
  #
  #     Sun, 06 Nov 1994 08:49:37 GMT    ; IMF-fixdate
  #     Sunday, 06-Nov-94 08:49:37 GMT   ; the format of RFC 850
  #     Sun Nov  6 08:49:37 1994         ; the format of asctime()
  #
  # RFC 9111 (section 4.2): a cache ignores the case of the letters, and a date
  # with a time zone that is not "GMT" is not valid. The name of the day has no
  # effect.

  @epoch :calendar.datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}})
  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)

  @doc """
  The Unix time in seconds of a date, or `nil` for a value that is not a date.
  `now` is the Unix time for the two digits of the year of RFC 850: a date that
  is more than 50 years in the future is in the past.
  """
  @spec parse(String.t(), integer()) :: integer() | nil
  def parse(value, now) when is_binary(value) and is_integer(now) do
    case value |> String.trim() |> String.downcase(:ascii) do
      <<_name::binary-size(3), ", ", day::binary-size(2), " ", month::binary-size(3), " ",
        year::binary-size(4), " ", time::binary-size(8), " gmt">> ->
        unix(number(year), month, number(day), time)

      <<_name::binary-size(3), " ", month::binary-size(3), " ", day::binary-size(2), " ",
        time::binary-size(8), " ", year::binary-size(4)>> ->
        unix(number(year), month, day |> String.trim_leading() |> number(), time)

      value ->
        rfc850(String.split(value, ", "), now)
    end
  end

  # The year is the last one with the two digits that is not more than 50 years
  # in the future.
  defp rfc850(
         [
           _name,
           <<day::binary-size(2), "-", month::binary-size(3), "-", year::binary-size(2), " ",
             time::binary-size(8), " gmt">>
         ],
         now
       ) do
    {{this_year, _month, _day}, _time} = :calendar.gregorian_seconds_to_datetime(now + @epoch)

    with year when year != nil <- number(year) do
      unix(this_year + 50 - Integer.mod(this_year + 50 - year, 100), month, number(day), time)
    end
  end

  defp rfc850(_parts, _now), do: nil

  # The second 60 is a leap second.
  defp unix(
         year,
         month,
         day,
         <<hour::binary-size(2), ":", minute::binary-size(2), ":", s::binary>>
       ) do
    date = {year, month(month), day}
    {hour, minute, second} = {number(hour), number(minute), number(s)}

    if valid_date?(date) and hour < 24 and minute < 60 and second <= 60 do
      days = :calendar.date_to_gregorian_days(date)
      days * 86_400 + hour * 3_600 + minute * 60 + second - @epoch
    end
  end

  defp unix(_year, _month, _day, _time), do: nil

  defp month(name),
    do: Enum.find_value(Enum.with_index(@months, 1), &(elem(&1, 0) == name && elem(&1, 1)))

  # `nil` is more than each integer in the term order.
  defp valid_date?({year, month, day}),
    do:
      is_integer(year) and is_integer(month) and is_integer(day) and
        :calendar.valid_date({year, month, day})

  # Digits only: `String.to_integer/1` also takes a sign.
  defp number(digits), do: if(digits?(digits), do: String.to_integer(digits))

  defp digits?(<<digit>>), do: digit in ?0..?9
  defp digits?(<<digit, rest::binary>>), do: digit in ?0..?9 and digits?(rest)
  defp digits?(""), do: false
end
