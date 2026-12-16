defmodule Web.PerformanceServerTiming do
  @moduledoc """
  One metric of the header `Server-Timing` of a response, as
  `PerformanceServerTiming` of the Server Timing Standard.

  The field `server_timing` of a `Web.PerformanceResourceTiming` has the
  metrics of its response, in the sequence of the header:

      Server-Timing: db;dur=53.2;desc="Query", cache;desc=hit

      [%Web.PerformanceServerTiming{name: "db", duration: 53.2, description: "Query"},
       %Web.PerformanceServerTiming{name: "cache", duration: 0.0, description: "hit"}]

  The fields are the attributes of the Standard, in snake_case:

    * `name` - the name of the metric;
    * `duration` - the parameter `dur` as a number, or `0.0`;
    * `description` - the parameter `desc`, or the empty string.

  A server runtime has no secure context: each response gives its
  metrics, as the Fetch Standard permits ("The user agent may decide to
  expose `Server-Timing` headers to non-secure contexts requests as
  well").
  """

  alias Web.Internal.Ascii

  defstruct name: "", duration: 0.0, description: ""

  @typedoc "A metric. The fields are the attributes: see above."
  @type t :: %__MODULE__{name: String.t(), duration: float(), description: String.t()}

  @doc """
  Returns the data of `toJSON()`: a map with the attributes.

  ## Examples

      iex> metric = %Web.PerformanceServerTiming{name: "db", duration: 53.2, description: "Query"}
      iex> Web.PerformanceServerTiming.to_json(metric)
      %{"name" => "db", "duration" => 53.2, "description" => "Query"}
  """
  @spec to_json(t()) :: %{String.t() => term()}
  def to_json(%__MODULE__{} = metric) do
    %{"name" => metric.name, "duration" => metric.duration, "description" => metric.description}
  end

  @doc false
  # The steps of the getter `serverTiming`: each field of the server-timing
  # headers of the timing info gives a metric, or nothing. A field is a
  # value of "get, decode, and split `Server-Timing`".
  #
  # The algorithm "parse a server-timing header field" of the Standard
  # takes the text before the first ";" as the name, and the text up to the
  # next ";" as a value that is not quoted. Its section 2 gives the syntax
  # (a name and a value are tokens) and tells the user agent to ignore the
  # extraneous characters after a name or a value. The tests of WPT
  # (`server-timing/server_timing_header-parsing.https.html`) and the
  # browsers follow section 2: for `metric;desc=d1 d2` the description is
  # `d1`, and `[` gives no metric. This function follows section 2.
  @spec __parse__([String.t()]) :: [t()]
  def __parse__(fields) do
    for field <- fields, metric = parse(field), metric != nil, do: metric
  end

  defp parse(field) do
    case token(skip_space(field)) do
      {"", _rest} ->
        nil

      {name, rest} ->
        params = rest |> skip_extraneous() |> params(%{})

        %__MODULE__{
          name: name,
          duration: duration(Map.get(params, "dur")),
          description: Map.get(params, "desc", "")
        }
    end
  end

  # The parameters after the name. A name that comes a second time is
  # ignored: the first one counts. A parameter with no "=" has the empty
  # string as its value.
  defp params(";" <> rest, params) do
    case token(skip_space(rest)) do
      {"", _rest} ->
        params

      {name, rest} ->
        {value, rest} = value(skip_space(rest))
        name = Ascii.downcase(name)
        params = Map.put_new(params, name, value)
        params(skip_space(rest), params)
    end
  end

  defp params(_rest, params), do: params

  defp value("=" <> rest) do
    rest = skip_space(rest)

    {value, rest} =
      case rest do
        "\"" <> quoted -> quoted(quoted, "")
        _token -> token(rest)
      end

    {value, skip_extraneous(rest)}
  end

  defp value(rest), do: {"", rest}

  # An HTTP quoted string. A string with no end quote is not a value: the
  # value is the empty string.
  defp quoted("\"" <> rest, acc), do: {acc, rest}
  defp quoted("\\" <> <<char::utf8, rest::binary>>, acc), do: quoted(rest, acc <> <<char::utf8>>)

  defp quoted(<<char::utf8, rest::binary>>, acc) when char != ?\\,
    do: quoted(rest, acc <> <<char::utf8>>)

  defp quoted(_rest, _acc), do: {"", ""}

  # The characters after a name or a value, before the next ";", are
  # ignored.
  defp skip_extraneous(text) do
    case :binary.match(text, ";") do
      {at, _length} -> binary_part(text, at, byte_size(text) - at)
      :nomatch -> ""
    end
  end

  defp token(text), do: token(text, 0)

  defp token(text, size) do
    case text do
      <<_prefix::binary-size(^size), char, _rest::binary>> when char in ~c"!#$%&'*+-.^_`|~" ->
        token(text, size + 1)

      <<_prefix::binary-size(^size), char, _rest::binary>>
      when char in ?0..?9 or char in ?a..?z or char in ?A..?Z ->
        token(text, size + 1)

      <<prefix::binary-size(^size), rest::binary>> ->
        {prefix, rest}
    end
  end

  defp skip_space(<<char, rest::binary>>) when char in [?\s, ?\t], do: skip_space(rest)
  defp skip_space(text), do: text

  # The steps of the getter `duration`: the rules for parsing
  # floating-point number values of the HTML Standard, or 0.
  defp duration(nil), do: 0.0

  defp duration(value) do
    case parse_float(value) do
      {:ok, number} -> number
      :error -> 0.0
    end
  end

  # The rules for parsing floating-point number values: optional white
  # space, a sign, the digits, a fraction, and an exponent. The characters
  # after the number are ignored. A value that is too large is an error.
  defp parse_float(text) do
    case sign(skip_ascii_space(text)) do
      {_sign, ""} ->
        :error

      {sign, "." <> <<digit, _rest::binary>> = rest} when digit in ?0..?9 ->
        mantissa(sign, "", rest)

      {sign, <<digit, _rest::binary>> = rest} when digit in ?0..?9 ->
        mantissa(sign, rest)

      {_sign, _rest} ->
        :error
    end
  end

  defp sign("-" <> rest), do: {-1, rest}
  defp sign("+" <> rest), do: {1, rest}
  defp sign(rest), do: {1, rest}

  defp mantissa(sign, text) do
    {integer, rest} = digits(text)
    mantissa(sign, integer, rest)
  end

  defp mantissa(sign, integer, "." <> rest) do
    {fraction, rest} = digits(rest)
    convert(sign, integer, fraction, exponent(rest))
  end

  defp mantissa(sign, integer, rest), do: convert(sign, integer, "", exponent(rest))

  defp exponent(<<e, rest::binary>>) when e in [?e, ?E] do
    {sign, rest} =
      case rest do
        "-" <> rest -> {-1, rest}
        "+" <> rest -> {1, rest}
        rest -> {1, rest}
      end

    case digits(rest) do
      {"", _rest} -> 0
      {digits, _rest} -> sign * exponent_value(String.trim_leading(digits, "0"))
    end
  end

  # An exponent of more than 9 digits is 10^9 here. The result is the same:
  # a header has much fewer than 10^9 digits, thus the value is out of the
  # range of a double in each case. A long exponent from the server then
  # costs no conversion of a large integer.
  defp exponent_value(digits) when byte_size(digits) > 9, do: 1_000_000_000
  defp exponent_value(""), do: 0
  defp exponent_value(digits), do: String.to_integer(digits)

  defp exponent(_rest), do: 0

  defp digits(text) do
    size = count_digits(text, 0)
    <<digits::binary-size(^size), rest::binary>> = text
    {digits, rest}
  end

  defp count_digits(text, size) do
    case text do
      <<_prefix::binary-size(^size), digit, _rest::binary>> when digit in ?0..?9 ->
        count_digits(text, size + 1)

      _end ->
        size
    end
  end

  # The steps "conversion": the nearest double. The value is the digits
  # times ten to the power of the exponent.
  defp convert(sign, integer, fraction, exponent) do
    case String.trim_leading(integer <> fraction, "0") do
      "" ->
        {:ok, 0.0}

      digits ->
        # The exponent of the first digit.
        power = exponent - byte_size(fraction) + byte_size(digits) - 1

        cond do
          power > 400 -> :error
          power < -400 -> {:ok, 0.0}
          true -> to_float(sign, digits, power)
        end
    end
  end

  defp to_float(sign, <<first, rest::binary>>, power) do
    rest = if rest == "", do: "0", else: rest
    value = :erlang.binary_to_float(<<first, ?., rest::binary, ?e>> <> Integer.to_string(power))

    # A value that is too small is 0, with no sign: the set of the
    # conversion has no -0.
    if value == 0.0, do: {:ok, 0.0}, else: {:ok, sign * value}
  rescue
    # The value is larger than the largest double.
    ArgumentError -> :error
  end

  defp skip_ascii_space(<<char, rest::binary>>) when char in [?\s, ?\t, ?\n, ?\f, ?\r],
    do: skip_ascii_space(rest)

  defp skip_ascii_space(text), do: text
end
