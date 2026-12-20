defmodule Web.URL.IP do
  @moduledoc false

  # The host parser of the URL Standard ("3.5. Host parsing"), and the
  # serialization of a host.
  #
  # The input of `parse_host/2` is the host as the URL has it: an IPv6
  # address has its brackets. Only an input that starts with "[" is an
  # IPv6 address. Thus a percent-encoded address, such as "%3A%3A1", is a
  # domain, and its ":" makes it a failure. An IPv6 address in the result
  # has no brackets: `Web.URL.hostname/1` adds them.

  import Bitwise

  alias Web.Internal.Ascii
  alias Web.URL.{Encoding, Punycode}

  defguardp hex?(char) when char in ?0..?9 or char in ?a..?f or char in ?A..?F

  @default_ports %{"ftp" => "21", "http" => "80", "https" => "443", "ws" => "80", "wss" => "443"}

  # The host and the port of the value of the setter `host`. The host keeps
  # the brackets of an IPv6 address: the host parser needs them.
  @spec split_host_and_port(String.t()) :: {String.t(), String.t()}
  def split_host_and_port(host_port) do
    host_port
    |> host_port_value()
    |> split_host_port_value()
  end

  @doc false
  # The host parser of the URL Standard, for a URL with the scheme of
  # `protocol`. A special scheme gives a domain, an IPv4 address, or an
  # IPv6 address. Each other scheme gives an opaque host or an IPv6
  # address. For a file URL, the host "localhost" is the empty host, as
  # the file host state specifies. The empty input gives the empty host:
  # the caller decides if a URL can have it.
  @spec parse_host(String.t(), String.t()) :: {:ok, String.t()} | :error
  def parse_host("", _protocol), do: {:ok, ""}

  def parse_host("[" <> rest, _protocol) do
    with true <- String.ends_with?(rest, "]"),
         {:ok, address} <- parse_ipv6(binary_part(rest, 0, byte_size(rest) - 1)) do
      {:ok, serialize_ipv6(address)}
    else
      _failure -> :error
    end
  end

  def parse_host(input, "file:") do
    case parse_domain_host(input) do
      {:ok, "localhost"} -> {:ok, ""}
      result -> result
    end
  end

  def parse_host(input, protocol) do
    if special_protocol?(protocol),
      do: parse_domain_host(input),
      else: parse_opaque_host(input)
  end

  @spec default_port(String.t()) :: String.t() | nil
  def default_port(protocol) do
    protocol
    |> to_string()
    |> String.trim_trailing(":")
    |> Ascii.downcase()
    |> then(&Map.get(@default_ports, &1))
  end

  defp host_port_value(host_port) do
    host_port
    |> Encoding.strip_ascii_tab_and_newline()
    |> String.split(["/", "?", "#"], parts: 2)
    |> hd()
  end

  defp split_host_port_value("[" <> _ = value), do: split_bracketed_host_port(value)
  defp split_host_port_value(value), do: split_regular_host_port(value)

  # "[", one or more characters that are not "]", "]", then the end or ":"
  # and a port.
  defp split_bracketed_host_port("[" <> rest = value) do
    case :binary.split(rest, "]") do
      [host, ""] when host != "" -> {"[" <> host <> "]", ""}
      [host, ":" <> port] when host != "" -> {"[" <> host <> "]", port}
      _other -> {value, ""}
    end
  end

  defp split_regular_host_port(value) do
    case String.split(value, ":", parts: 2) do
      [host] -> {host, ""}
      [host, port] -> {host, port}
    end
  end

  # The steps of the host parser after the steps for an IPv6 address: the
  # percent-decode, the UTF-8 decode, the domain to ASCII, and the IPv4
  # parser for a domain that ends in a number. A byte sequence that is not
  # valid UTF-8 decodes to U+FFFD, which the domain to ASCII does not
  # accept: thus such a sequence is a failure.
  defp parse_domain_host(input) do
    domain = percent_decode(input)

    with true <- String.valid?(domain),
         {:ok, ascii} <- Punycode.to_ascii(domain) do
      if ends_in_number?(ascii), do: parse_ipv4(ascii), else: {:ok, ascii}
    else
      _failure -> :error
    end
  end

  # The opaque-host parser: a forbidden host code point is a failure. The
  # other code points get the C0 control percent-encode set.
  defp parse_opaque_host(input) do
    if has_byte?(input, &forbidden_host_byte?/1),
      do: :error,
      else: {:ok, Encoding.percent_encode_c0_control(input)}
  end

  # The forbidden host code points of the URL Standard.
  defp forbidden_host_byte?(char),
    do: char in [0x00, 0x09, 0x0A, 0x0D, 0x20, ?#, ?/, ?:, ?<, ?>, ??, ?@, ?[, ?\\, ?], ?^, ?|]

  defp has_byte?(<<char, rest::binary>>, member?),
    do: member?.(char) or has_byte?(rest, member?)

  defp has_byte?(<<>>, _member?), do: false

  # The percent-decode of the URL Standard: "%" and two hex digits is one
  # byte. Each other byte stays.
  defp percent_decode(input) do
    if :binary.match(input, "%") == :nomatch,
      do: input,
      else: percent_decode(input, [])
  end

  defp percent_decode(<<?%, high, low, rest::binary>>, acc) when hex?(high) and hex?(low),
    do: percent_decode(rest, [acc, hex_value(high) <<< 4 ||| hex_value(low)])

  defp percent_decode(<<byte, rest::binary>>, acc), do: percent_decode(rest, [acc, byte])
  defp percent_decode(<<>>, acc), do: IO.iodata_to_binary(acc)

  defp hex_value(char) when char in ?0..?9, do: char - ?0
  defp hex_value(char) when char in ?a..?f, do: char - ?a + 10
  defp hex_value(char), do: char - ?A + 10

  # The IPv6 parser. A zone identifier ("%") is not in the syntax of the URL
  # Standard, thus only hex digits, ":", and "." go to the parser of
  # Erlang/OTP.
  defp parse_ipv6(input) do
    if ipv6_text?(input),
      do: :inet.parse_ipv6strict_address(String.to_charlist(input)),
      else: :error
  end

  defp ipv6_text?(<<char, rest::binary>>) when hex?(char) or char in [?:, ?.],
    do: ipv6_text?(rest)

  defp ipv6_text?(<<>>), do: true
  defp ipv6_text?(_input), do: false

  # The IPv4 parser. The result is the serialization of the address.
  defp parse_ipv4(host) do
    parts = host |> String.split(".", trim: false) |> trim_single_trailing_empty_ipv4_part()

    with true <- length(parts) <= 4,
         {:ok, numbers} <- parse_ipv4_numbers(parts),
         true <- valid_ipv4_number_list?(numbers) do
      <<a::8, b::8, c::8, d::8>> = <<ipv4_numbers_to_integer(numbers)::32>>
      {:ok, "#{a}.#{b}.#{c}.#{d}"}
    else
      _failure -> :error
    end
  end

  defp parse_ipv4_numbers(parts) do
    parts
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case parse_ipv4_part(part) do
        {:ok, num} -> {:cont, {:ok, [num | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      :error -> :error
    end
  end

  # A part of an IPv4 address: "0x" and hexadecimal digits, "0" and octal
  # digits, or decimal digits. A number that is more than 2^32 - 1 is a
  # failure of the IPv4 parser: thus a part with more digits gives the
  # value 2^32, and not a conversion of all its digits.
  defp parse_ipv4_part(<<?0, x, digits::binary>>) when x in [?x, ?X] do
    if Ascii.hex_digits?(digits), do: ipv4_number(digits, 16, 8), else: :error
  end

  defp parse_ipv4_part(<<?0, _next, _rest::binary>> = part) do
    if Ascii.octal_digits?(part), do: ipv4_number(part, 8, 11), else: :error
  end

  defp parse_ipv4_part(part) do
    if Ascii.digits?(part), do: ipv4_number(part, 10, 10), else: :error
  end

  defp ipv4_number(digits, base, size) do
    case Ascii.bounded_integer(digits, base, size) do
      :overflow -> {:ok, 0x1_0000_0000}
      number -> {:ok, number}
    end
  end

  defp valid_ipv4_number_list?(numbers) do
    last_index = length(numbers) - 1

    Enum.with_index(numbers)
    |> Enum.all?(fn {part, idx} ->
      if idx < last_index do
        part <= 255
      else
        max_last = trunc(:math.pow(256, 5 - length(numbers))) - 1
        part <= max_last
      end
    end)
  end

  defp ipv4_numbers_to_integer(numbers) do
    last = List.last(numbers)

    prefix =
      numbers
      |> Enum.drop(-1)
      |> Enum.with_index()
      |> Enum.reduce(0, fn {part, idx}, acc ->
        acc + (part <<< (8 * (3 - idx)))
      end)

    prefix + last
  end

  defp serialize_ipv6(address) do
    segments = Tuple.to_list(address)
    {run_start, run_length} = longest_zero_run(segments)

    if run_length >= 2 do
      left = segments |> Enum.take(run_start) |> Enum.map_join(":", &hex_segment/1)

      right =
        segments
        |> Enum.drop(run_start + run_length)
        |> Enum.map_join(":", &hex_segment/1)

      left <> "::" <> right
    else
      Enum.map_join(segments, ":", &hex_segment/1)
    end
  end

  defp longest_zero_run(segments) do
    segments
    |> Enum.with_index()
    |> Enum.reduce({0, 0, nil, 0}, fn {segment, index},
                                      {best_start, best_len, current_start, current_len} ->
      cond do
        segment == 0 and is_nil(current_start) ->
          {best_start, best_len, index, 1}

        segment == 0 ->
          {best_start, best_len, current_start, current_len + 1}

        current_len > best_len ->
          {current_start, current_len, nil, 0}

        true ->
          {best_start, best_len, nil, 0}
      end
    end)
    |> case do
      {_best_start, best_len, current_start, current_len} when current_len > best_len ->
        {current_start, current_len}

      {best_start, best_len, _current_start, _current_len} ->
        {best_start, best_len}
    end
  end

  defp hex_segment(segment) do
    segment
    |> Integer.to_string(16)
    |> Ascii.downcase()
  end

  # The ends in a number checker. The input is ASCII.
  defp ends_in_number?(host) do
    last =
      host
      |> String.split(".", trim: false)
      |> trim_single_trailing_empty_ipv4_part()
      |> List.last()

    Ascii.digits?(last) or match?({:ok, _}, parse_ipv4_part(last))
  end

  defp trim_single_trailing_empty_ipv4_part(parts) do
    if List.last(parts) == "" and length(parts) > 1 do
      Enum.drop(parts, -1)
    else
      parts
    end
  end

  defp special_protocol?(protocol),
    do: Map.has_key?(@default_ports, String.trim_trailing(protocol, ":"))
end
