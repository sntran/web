defmodule Web.Dispatcher.HTTP.HTTP1.Request do
  @moduledoc false

  # The encoder of a request of HTTP/1.1 (RFC 9112, sections 3, 5, 6, and
  # 7): the request line, the header fields, and the framing of the body.
  #
  # The names of the header fields go in the case of the header list, as
  # the Fetch Standard specifies, and the header fields in this sequence:
  #
  #   1. `Content-Length` (a body of known length) or `Transfer-Encoding`
  #      (a body from a stream), when the header list does not have it,
  #   2. `Host`, when the header list does not have it,
  #   3. `User-Agent`, when the header list does not have it,
  #   4. the header list, in its sequence.
  #
  # The functions below use each field as `{lower_name, name, value}`: a
  # name is not case-sensitive (RFC 9110, section 5.1).
  #
  # The Fetch Standard permits each byte except NUL, CR, and LF in a
  # header value, and RFC 9110 (section 5.5) makes only these three bytes
  # dangerous. Thus each other byte goes with no change, and a value with
  # one of the three bytes gives an error: a request with it is not sent.

  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Internal.Ascii

  require Ascii

  @typedoc "The framing of a request body from a stream."
  @type framing :: :identity | :chunked

  @doc """
  Encodes the head of a request, and the body when it is iodata. `host`
  and `user_agent` are the values of the headers `Host` and `User-Agent`
  for a header list that does not have them. The body is `nil` (no body),
  iodata, or `:stream` (the body comes later in pieces: see `chunk/2`).

  Returns the bytes, and the framing of a body from a stream. An invalid
  method, request target, header name, or header value gives an error.
  """
  @spec encode(
          String.t(),
          String.t(),
          [{String.t(), String.t()}],
          String.t(),
          String.t(),
          nil | iodata() | :stream
        ) :: {:ok, iodata(), framing()} | {:error, term()}
  def encode(method, target, headers, host, user_agent, body) do
    headers = Enum.map(headers, fn {name, value} -> {Ascii.downcase(name), name, value} end)

    with :ok <- check_method(method),
         :ok <- check_target(target),
         headers = put_new(headers, "user-agent", "User-Agent", user_agent),
         headers = put_new(headers, "host", "Host", host),
         {:ok, headers, framing} <- framing(headers, body),
         {:ok, lines} <- lines(headers, HTTP1.pattern(), []) do
      {:ok, [method, ?\s, target, " HTTP/1.1\r\n", lines, "\r\n", content(body)], framing}
    end
  end

  @doc """
  The bytes of a piece of a request body from a stream, or of its end
  (`:eof`). The chunked framing (RFC 9112, section 7.1) has no chunk for
  an empty piece: a chunk of size 0 is the end of the body.
  """
  @spec chunk(framing(), iodata() | :eof) :: iodata()
  def chunk(:identity, :eof), do: []
  def chunk(:identity, data), do: data
  def chunk(:chunked, :eof), do: "0\r\n\r\n"

  def chunk(:chunked, data) do
    case IO.iodata_length(data) do
      0 -> []
      size -> [Integer.to_string(size, 16), "\r\n", data, "\r\n"]
    end
  end

  defp content(body) when body in [nil, :stream], do: ""
  defp content(body), do: body

  # A method is a token (RFC 9110, section 9.1).
  defp check_method(method) do
    if Ascii.token?(method), do: :ok, else: {:error, {:invalid_request_method, method}}
  end

  # The URL parser makes the request target, and it encodes each byte that
  # is not visible ASCII (RFC 3986, section 2). Each other byte goes with
  # no further check: for example, a path can have `|`.
  defp check_target(""), do: {:error, {:invalid_request_target, ""}}
  defp check_target(target), do: check_target(target, target)

  defp check_target(<<char, rest::binary>>, target) when char in 0x21..0x7E,
    do: check_target(rest, target)

  defp check_target(<<>>, _target), do: :ok
  defp check_target(_rest, target), do: {:error, {:invalid_request_target, target}}

  defp put_new(headers, lower_name, name, value) do
    if List.keymember?(headers, lower_name, 0),
      do: headers,
      else: [{lower_name, name, value} | headers]
  end

  # A body of known length has the header `Content-Length`. A body from a
  # stream has the chunked framing, unless the header list gives the
  # framing: a `Content-Length`, or a `Transfer-Encoding` with `chunked` or
  # `identity`. Another transfer coding gets `chunked` as its last coding.
  # A body of known length whose last transfer coding is `chunked` has its
  # framing from the caller: a message with `Transfer-Encoding` has no
  # `Content-Length` (RFC 9112, section 6.2).
  defp framing(headers, nil), do: {:ok, headers, :identity}

  defp framing(headers, :stream) do
    cond do
      List.keymember?(headers, "content-length", 0) ->
        {:ok, headers, :identity}

      List.keymember?(headers, "transfer-encoding", 0) ->
        with {:ok, codings} <- transfer_codings(headers), do: stream_framing(headers, codings)

      true ->
        {:ok, put_new(headers, "transfer-encoding", "Transfer-Encoding", "chunked"), :chunked}
    end
  end

  defp framing(headers, body) do
    if chunked_last?(headers) do
      {:ok, headers, :identity}
    else
      length = Integer.to_string(IO.iodata_length(body))
      {:ok, put_new(headers, "content-length", "Content-Length", length), :identity}
    end
  end

  defp stream_framing(headers, codings) do
    if "chunked" in codings or "identity" in codings,
      do: {:ok, headers, :identity},
      else: {:ok, put_chunked(headers), :chunked}
  end

  defp chunked_last?(headers) do
    case transfer_codings(headers) do
      {:ok, codings} -> List.last(codings) == "chunked"
      {:error, _reason} -> false
    end
  end

  # `chunked` goes after the codings of the last field. A last field with
  # no coding gets the value `chunked`.
  defp put_chunked(headers) do
    reversed = Enum.reverse(headers)
    {lower_name, name, value} = List.keyfind(reversed, "transfer-encoding", 0)
    value = if codings(value, []) == {:ok, []}, do: "chunked", else: value <> ",chunked"

    reversed
    |> List.keyreplace(lower_name, 0, {lower_name, name, value})
    |> Enum.reverse()
  end

  # The names of the transfer codings of the fields `Transfer-Encoding`.
  # The field lines become one value, with ", " between them (RFC 9110,
  # section 5.3): thus a quoted string can continue in the next line. A
  # transfer coding is a token with parameters (RFC 9110, section 10.1.4),
  # and `chunked` has no parameter (RFC 9112, section 7.1). The list can
  # have no element (RFC 9110, section 5.6.1).
  defp transfer_codings(headers) do
    value =
      headers
      |> Enum.flat_map(fn {lower_name, _name, value} ->
        if lower_name == "transfer-encoding", do: [value], else: []
      end)
      |> Enum.join(", ")

    with :error <- codings(value, []), do: {:error, {:invalid_token_list, value}}
  end

  defp codings(<<>>, acc), do: {:ok, :lists.reverse(acc)}

  defp codings(<<char, rest::binary>>, acc) when char in [?\s, ?\t, ?,],
    do: codings(rest, acc)

  defp codings(<<char, _rest::binary>> = value, acc) when Ascii.tchar?(char) do
    {coding, rest} = token(value, "")
    parameters(skip_space(rest), [Ascii.downcase(coding) | acc])
  end

  defp codings(_value, _acc), do: :error

  # The parameters of the last coding, and then the next coding.
  defp parameters(<<>>, acc), do: {:ok, :lists.reverse(acc)}
  defp parameters(<<?,, rest::binary>>, acc), do: codings(rest, acc)

  defp parameters(<<?;, rest::binary>>, [coding | _codings] = acc) when coding != "chunked" do
    with {:ok, rest} <- parameter(skip_space(rest)), do: parameters(skip_space(rest), acc)
  end

  defp parameters(_value, _acc), do: :error

  defp parameter(<<char, _rest::binary>> = value) when Ascii.tchar?(char) do
    {_name, rest} = token(value, "")

    case skip_space(rest) do
      <<?=, rest::binary>> -> parameter_value(skip_space(rest))
      _value -> :error
    end
  end

  defp parameter(_value), do: :error

  defp parameter_value(<<?", rest::binary>>), do: quoted(rest)

  defp parameter_value(<<char, _rest::binary>> = value) when Ascii.tchar?(char),
    do: {:ok, value |> token("") |> elem(1)}

  defp parameter_value(_value), do: :error

  # The rest of a quoted string after its first quote (RFC 9110, section
  # 5.6.4): qdtext and quoted-pair.
  defp quoted(<<?", rest::binary>>), do: {:ok, rest}

  defp quoted(<<?\\, char, rest::binary>>) when char == ?\t or char in 0x20..0x7E or char >= 0x80,
    do: quoted(rest)

  defp quoted(<<char, rest::binary>>)
       when char in [?\t, ?\s, ?!] or char in 0x23..0x5B or char in 0x5D..0x7E or char >= 0x80,
       do: quoted(rest)

  defp quoted(_value), do: :error

  defp token(<<char, rest::binary>>, acc) when Ascii.tchar?(char),
    do: token(rest, <<acc::binary, char>>)

  defp token(rest, acc), do: {acc, rest}

  defp skip_space(<<char, rest::binary>>) when char in [?\s, ?\t], do: skip_space(rest)
  defp skip_space(value), do: value

  # A name is a token (RFC 9110, section 5.1), and a value has no NUL, CR,
  # or LF.
  defp lines([{_lower_name, name, value} | rest], pattern, acc) do
    cond do
      not Ascii.token?(name) -> {:error, {:invalid_header_name, name}}
      :binary.match(value, pattern) != :nomatch -> {:error, {:invalid_header_value, name, value}}
      true -> lines(rest, pattern, [acc, name, ": ", value, "\r\n"])
    end
  end

  defp lines([], _pattern, acc), do: {:ok, acc}
end
