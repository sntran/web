defmodule Web.Dispatcher.HTTP.HTTP1.Request do
  @moduledoc false

  # The encoder of a request of HTTP/1.1 (RFC 9112, sections 3, 5, 6, and
  # 7): the request line, the header fields, and the framing of the body.
  #
  # For a request that Mint 1.x accepts, the bytes are the bytes that
  # `Mint.HTTP1` sends: the names in lower case, and the header fields in
  # this sequence:
  #
  #   1. `content-length` (a body of known length) or `transfer-encoding`
  #      (a body from a stream), when the header list does not have it,
  #   2. `host`, when the header list does not have it,
  #   3. `user-agent`, when the header list does not have it,
  #   4. the header list, in its sequence.
  #
  # The difference is the check of a header value. Mint sends only the
  # bytes 0x09, 0x20 to 0x7E. The Fetch Standard permits each byte except
  # NUL, CR, and LF in a header value, and RFC 9110 (section 5.5) makes
  # only these three bytes dangerous. Thus each other byte goes with no
  # change, and a value with one of the three bytes gives an error: a
  # request with it is not sent.

  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Internal.Ascii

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
    headers = Enum.map(headers, fn {name, value} -> {Ascii.downcase(name), value} end)

    with :ok <- check_method(method),
         :ok <- check_target(target),
         headers = put_new(headers, "user-agent", user_agent),
         headers = put_new(headers, "host", host),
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
  # no further check, as `Mint.HTTP1` does with `skip_target_validation`:
  # for example, a path can have `|`.
  defp check_target(""), do: {:error, {:invalid_request_target, ""}}
  defp check_target(target), do: check_target(target, target)

  defp check_target(<<char, rest::binary>>, target) when char in 0x21..0x7E,
    do: check_target(rest, target)

  defp check_target(<<>>, _target), do: :ok
  defp check_target(_rest, target), do: {:error, {:invalid_request_target, target}}

  defp put_new(headers, name, value) do
    if List.keymember?(headers, name, 0), do: headers, else: [{name, value} | headers]
  end

  # A body of known length has the header `Content-Length`. A body from a
  # stream has the chunked framing, unless the header list gives the
  # framing: a `Content-Length`, or a `Transfer-Encoding` with `chunked` or
  # `identity`. Another transfer coding gets `chunked` as its last coding.
  defp framing(headers, nil), do: {:ok, headers, :identity}

  defp framing(headers, :stream) do
    cond do
      List.keymember?(headers, "content-length", 0) ->
        {:ok, headers, :identity}

      found = List.keyfind(headers, "transfer-encoding", 0) ->
        {_name, value} = found
        with {:ok, codings} <- HTTP1.Response.tokens(value), do: codings(headers, value, codings)

      true ->
        {:ok, [{"transfer-encoding", "chunked"} | headers], :chunked}
    end
  end

  defp framing(headers, body) do
    if List.keymember?(headers, "content-length", 0),
      do: {:ok, headers, :identity},
      else:
        {:ok, [{"content-length", Integer.to_string(IO.iodata_length(body))} | headers],
         :identity}
  end

  defp codings(headers, value, codings) do
    if "chunked" in codings or "identity" in codings do
      {:ok, headers, :identity}
    else
      entry = {"transfer-encoding", value <> ",chunked"}
      {:ok, List.keyreplace(headers, "transfer-encoding", 0, entry), :chunked}
    end
  end

  # A name is a token (RFC 9110, section 5.1), and a value has no NUL, CR,
  # or LF.
  defp lines([{name, value} | rest], pattern, acc) do
    cond do
      not Ascii.token?(name) -> {:error, {:invalid_header_name, name}}
      :binary.match(value, pattern) != :nomatch -> {:error, {:invalid_header_value, name, value}}
      true -> lines(rest, pattern, [acc, name, ": ", value, "\r\n"])
    end
  end

  defp lines([], _pattern, acc), do: {:ok, acc}
end
