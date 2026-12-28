defmodule Web.Dispatcher.HTTP.Fields do
  @moduledoc false

  # The rules for the header fields that the caller of `Web.fetch/2` gives.
  # The rules are the rules of undici, the `fetch` of Node.js.
  #
  # The Fetch Standard forbids these names in a browser (a "forbidden
  # request-header"), and its step "HTTP-network-or-cache fetch" sets
  # `Content-Length` from the body. A server runtime has no guard for the
  # forbidden names: see `Web.Headers`. But a field that changes the
  # framing of a request can make the server read the bytes of the body as a
  # second request on a connection of the pool (request smuggling, RFC 9112,
  # section 11.2). Thus `Web.Dispatcher.HTTP.Exchange` applies these rules
  # before it makes a connection:
  #
  #   * `Content-Length`: each value is a decimal number, and the values are
  #     the same. A body of known length must have that length: the encoder
  #     then sends one field with the length. A request with no body can
  #     have only the value 0. A body from a stream with a value goes with
  #     no chunked coding, and the request counts its bytes: see
  #     `check/2`.
  #   * `Transfer-Encoding`, `Keep-Alive`, `Upgrade`, and `Expect`: refused.
  #     The client frames the body itself, and it does not wait for a
  #     100 (Continue) response.
  #   * `Connection`: only `close` and `keep-alive`. With `close`, the
  #     connection closes at the end of the response.
  #   * `Host`: one value at most, and the value is a host with an
  #     optional port (RFC 9112, section 3.2, and RFC 9110, section 7.2).
  #     A server and a proxy in front of it can take different values of
  #     two fields, or read a value such as `a.com/x` in different ways:
  #     the two then route the request to different hosts. undici does
  #     not have this rule.
  #
  # An error is the cause of the `Web.TypeError` of the fetch:
  # `{:invalid_request_header, name}`, or `:content_length_mismatch` for a
  # body that does not have the length of its `Content-Length`.
  #
  # The encoders of HTTP/1.1 and HTTP/2 do not apply these rules: the opening
  # handshake of a WebSocket and the `CONNECT` of a proxy need the fields
  # `Connection` and `Upgrade`. With these rules, the encoder of HTTP/1.1
  # gets a header list with no `Transfer-Encoding`, and with a
  # `Content-Length` only for a body from a stream or for a request with no
  # body. Thus its rules for the framing of the caller do not apply to a
  # fetch.

  alias Web.Internal.Ascii

  @refused ~w(expect keep-alive transfer-encoding upgrade)
  @connection_values ["close", "keep-alive"]

  # The largest number of digits of a `Content-Length`, as for a response.
  @max_digits 19

  @typedoc "The body of a request: see `Web.Dispatcher.HTTP.Exchange`."
  @type body :: nil | {:data, iodata()} | {:stream, term()}

  @typedoc """
  The framing of the request: `length` is the `Content-Length` of a body
  from a stream (or `nil`), and `close?` tells if the caller gave
  `Connection: close`.
  """
  @type framing :: %{length: non_neg_integer() | nil, close?: boolean()}

  @doc """
  Applies the rules to a header list with the names in lower case. Returns
  the header list for the encoder, or the cause of the error.
  """
  @spec check([{String.t(), String.t()}], body()) ::
          {:ok, [{String.t(), String.t()}], framing()} | {:error, term()}
  def check(fields, body) do
    with :ok <- refuse(fields),
         :ok <- host(fields),
         {:ok, close?} <- connection(fields),
         {:ok, fields, length} <- content_length(fields, body) do
      {:ok, fields, %{length: length, close?: close?}}
    end
  end

  defp refuse(fields) do
    case Enum.find(fields, fn {name, _value} -> name in @refused end) do
      nil -> :ok
      {name, _value} -> {:error, {:invalid_request_header, name}}
    end
  end

  defp host(fields) do
    case for({"host", value} <- fields, do: value) do
      [] -> :ok
      [value] -> if host_value?(value), do: :ok, else: {:error, {:invalid_request_header, "host"}}
      _values -> {:error, {:invalid_request_header, "host"}}
    end
  end

  # `uri-host [ ":" port ]`: the host of RFC 3986, section 3.2.2, is an
  # IP literal in brackets, an IPv4 address, or a registered name. The
  # characters of a registered name include the digits and the dots of an
  # IPv4 address. The port is zero or more digits.
  defp host_value?("[" <> rest) do
    case :binary.split(rest, "]") do
      [literal, port] -> ip_literal?(literal) and port?(port)
      [_no_end] -> false
    end
  end

  defp host_value?(value) do
    case :binary.split(value, ":") do
      [name] -> reg_name?(name)
      [name, port] -> reg_name?(name) and port?(":" <> port)
    end
  end

  defp port?(""), do: true
  defp port?(":" <> digits), do: digits == "" or Ascii.digits?(digits)
  defp port?(_other), do: false

  # `IPv6address` or `IPvFuture`. An IPv6 address of RFC 3986 has no zone
  # (`%`).
  defp ip_literal?("v" <> future) do
    case :binary.split(future, ".") do
      [version, text] when version != "" and text != "" ->
        Ascii.hex_digits?(version) and
          all?(text, &(unreserved?(&1) or sub_delim?(&1) or &1 == ?:))

      _other ->
        false
    end
  end

  defp ip_literal?(address) do
    not String.contains?(address, "%") and
      match?({:ok, _address}, :inet.parse_ipv6strict_address(:binary.bin_to_list(address)))
  end

  # `*( unreserved / pct-encoded / sub-delims )`.
  defp reg_name?(<<?%, high, low, rest::binary>>),
    do: Ascii.hex_digits?(<<high, low>>) and reg_name?(rest)

  defp reg_name?(<<char, rest::binary>>) when char != ?%,
    do: (unreserved?(char) or sub_delim?(char)) and reg_name?(rest)

  defp reg_name?(<<>>), do: true
  defp reg_name?(_rest), do: false

  defp all?(text, fun), do: text |> :binary.bin_to_list() |> Enum.all?(fun)

  defp unreserved?(char),
    do: char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in ~c"-._~"

  defp sub_delim?(char), do: char in ~c"!$&'()*+,;="

  # The values of `Connection`, with no change of the case of a letter.
  defp connection(fields) do
    values = for {"connection", value} <- fields, do: Ascii.downcase(value)

    if Enum.all?(values, &(&1 in @connection_values)),
      do: {:ok, "close" in values},
      else: {:error, {:invalid_request_header, "connection"}}
  end

  defp content_length(fields, body) do
    case for({"content-length", value} <- fields, do: decimal(value)) |> Enum.uniq() do
      [] -> {:ok, fields, nil}
      [length] when is_integer(length) -> framing(fields, length, body)
      _not_valid_or_not_same -> {:error, {:invalid_request_header, "content-length"}}
    end
  end

  defp decimal(value) do
    if byte_size(value) <= @max_digits and Ascii.digits?(value),
      do: String.to_integer(value),
      else: :error
  end

  # A request with no body: a larger value makes the server wait for bytes
  # of the next request.
  defp framing(fields, 0, nil), do: {:ok, one_length(fields, 0), nil}
  defp framing(_fields, _length, nil), do: {:error, :content_length_mismatch}

  # A body of known length: the encoder sends the field with the length.
  defp framing(fields, length, {:data, data}) do
    if IO.iodata_length(data) == length,
      do: {:ok, without_length(fields), nil},
      else: {:error, :content_length_mismatch}
  end

  # A body from a stream: the request counts its bytes.
  defp framing(fields, length, {:stream, _enumerable}),
    do: {:ok, one_length(fields, length), length}

  defp one_length(fields, length),
    do: [{"content-length", Integer.to_string(length)} | without_length(fields)]

  defp without_length(fields), do: Enum.reject(fields, &match?({"content-length", _value}, &1))
end
