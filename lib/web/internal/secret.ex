defmodule Web.Internal.Secret do
  @moduledoc false

  # The secrets of the library in the reports of its processes and in the
  # text of its errors: the password of a URL, and the values of the header
  # fields with credentials (`Authorization`, `Proxy-Authorization`,
  # `Cookie`, and `Set-Cookie`). The fixed text `"[REDACTED]"` takes their
  # place, as in the `Inspect` of `Web.Headers`. The user name of a URL
  # stays: it helps to find a defect.
  #
  # The credentials of a proxy are in a function (see
  # `Web.Socket.Proxy.credentials/1`): a report shows the name of the
  # function, and not its values.
  #
  # ## The reports
  #
  # `format_status/1` is the callback `format_status/1` of a `gen_server`
  # that keeps a secret. Erlang/OTP calls it for the report of a crash (the
  # state, the last message, and the reason), for `:sys.get_status/1`, and
  # for `:observer`. The function examines each term of the status, also
  # in a struct, a map, a list, or a tuple. The work occurs only for a
  # report, thus it costs nothing while the process runs.
  #
  # A report has more parts that the callback does not see:
  #
  #   * the stacktrace of an exception. For a `FunctionClauseError` and for
  #     a failed BIF, its first entry has the arguments of the call. The
  #     report of `gen_server` gives the stacktrace with no call of the
  #     callback;
  #   * the crash report of `proc_lib` (a SASL report): the process
  #     dictionary and the messages in the mailbox. Elixir shows it only
  #     with `handle_sasl_reports: true`, and shows the dictionary and the
  #     messages only at the level `:debug`.
  #
  # ## The Inspect output and the errors
  #
  # The `Inspect` of `Web.URL`, `Web.WebSocket`, `Web.WebSocketStream`, and
  # `Web.EventSource` uses `url/1` and `term/1`: a log or the crash report
  # of a process of the application that keeps such a value shows no
  # password. The message of an error uses `text/1` for a URL, `field_value/2`
  # for a header value, and `shown/1` for an input of a wrong type.

  alias Web.Internal.Ascii

  @hidden "[REDACTED]"
  @fields ["authorization", "cookie", "proxy-authorization", "set-cookie"]

  @doc """
  The callback `format_status/1` of a `gen_server`: each value of the
  status with no secret. See `term/1`.
  """
  @spec format_status(map()) :: map()
  def format_status(status) when is_map(status) do
    Map.new(status, fn {key, value} -> {key, term(value)} end)
  end

  @doc """
  A copy of a term with no secret: the password of each `Web.URL`, the
  password in the URL of each `Web.WebSocket`, `Web.WebSocketStream`, and
  `Web.EventSource`, and the value of each header field with credentials
  (a pair of a name and a value, or a name and a list of values, as in
  `Web.Headers`).
  """
  @spec term(term()) :: term()
  def term(%Web.URL{} = url), do: url(url)

  def term(%Web.WebSocket{url: href} = socket) when is_binary(href),
    do: %{socket | url: href(href)}

  def term(%Web.WebSocketStream{url: href} = stream) when is_binary(href),
    do: %{stream | url: href(href)}

  def term(%Web.EventSource{url: href} = source) when is_binary(href),
    do: %{source | url: href(href)}

  def term(map) when is_map(map), do: map |> :maps.to_list() |> list() |> :maps.from_list()
  def term(list) when is_list(list), do: list(list)

  # The longest name of a field with credentials has 19 bytes: a longer
  # binary needs no change of case.
  def term({name, value}) when is_binary(name) and byte_size(name) <= 19 do
    if (is_binary(value) or is_list(value)) and Ascii.downcase(name) in @fields,
      do: {name, hide(value)},
      else: {name, term(value)}
  end

  def term(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> list() |> List.to_tuple()
  def term(other), do: other

  # A list can be improper: its tail is a term.
  defp list([head | tail]), do: [term(head) | list(tail)]
  defp list([]), do: []
  defp list(tail), do: term(tail)

  defp hide(value) when is_binary(value), do: @hidden
  defp hide(values), do: Enum.map(values, fn _value -> @hidden end)

  @doc """
  The text of a value of a header field for the message of an error: the
  fixed text for a field with credentials, and `shown/1` for a value that is
  not a string. `name` is in lower case.
  """
  @spec field_value(String.t(), term()) :: String.t()
  def field_value(name, value) when is_binary(name) do
    cond do
      name in @fields -> inspect(@hidden)
      is_binary(value) -> inspect(value)
      true -> shown(value)
    end
  end

  @doc """
  The text of an input of a wrong type for the message of an error: a
  number, an atom, a pid, a reference, a port, or a function as `inspect/1`
  gives it, and the type of each other term. A charlist, a `URI`, a map, or
  a tuple can have a password or a header value with credentials.
  """
  @spec shown(term()) :: String.t()
  def shown(%module{}), do: "a struct " <> inspect(module)
  def shown(term) when is_bitstring(term), do: "a bitstring"
  def shown(term) when is_list(term), do: "a list"
  def shown(term) when is_map(term), do: "a map"
  def shown(term) when is_tuple(term), do: "a tuple"
  def shown(term), do: inspect(term)

  @doc "The URL with the fixed text in the place of its password."
  @spec url(Web.URL.t()) :: Web.URL.t()
  def url(%Web.URL{password: ""} = url), do: url
  def url(%Web.URL{} = url), do: %{url | password: @hidden}

  @doc """
  A serialized URL with the fixed text in the place of its password. A
  text that is not a valid URL gets the steps of `text/1`.
  """
  @spec href(String.t()) :: String.t()
  def href(href) when is_binary(href) do
    case Web.URL.parse(href) do
      %Web.URL{} = url -> Web.URL.href(url(url))
      nil -> text(href)
    end
  end

  @doc """
  The text of a URL that can be not valid, with the fixed text in the place
  of its password, for the message of an error. The text has the steps of
  the URL parser for the authority: the whitespace at the start, the
  scheme, the slashes, and the authority up to `/`, `\\`, `?`, or `#`. The
  user name and the password are before the last `@` of the authority, and
  the password is after their first `:`.
  """
  @spec text(String.t()) :: String.t()
  def text(text) when is_binary(text) do
    start = slashes(text, scheme(text, blank(text, 0)))
    <<prefix::binary-size(^start), rest::binary>> = text
    size = authority(rest, 0)
    <<authority::binary-size(^size), tail::binary>> = rest

    with [_at | _more] = matches <- :binary.matches(authority, "@"),
         {at, 1} = List.last(matches),
         <<userinfo::binary-size(^at), host::binary>> = authority,
         [user, _password] <- :binary.split(userinfo, ":") do
      prefix <> user <> ":" <> @hidden <> host <> tail
    else
      _no_password -> text
    end
  end

  # The C0 control bytes and the spaces at the start.
  defp blank(text, index) do
    case text do
      <<_skip::binary-size(^index), char, _rest::binary>> when char <= 0x20 ->
        blank(text, index + 1)

      _other ->
        index
    end
  end

  # A scheme: a letter, then letters, digits, `+`, `-`, and `.`, then `:`.
  defp scheme(text, index) do
    case text do
      <<_skip::binary-size(^index), char, _rest::binary>>
      when char in ?a..?z or char in ?A..?Z ->
        scheme_end(text, index + 1, index)

      _no_scheme ->
        index
    end
  end

  defp scheme_end(text, index, start) do
    case text do
      <<_skip::binary-size(^index), ?:, _rest::binary>> ->
        index + 1

      <<_skip::binary-size(^index), char, _rest::binary>>
      when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?+, ?-, ?.] ->
        scheme_end(text, index + 1, start)

      _no_scheme ->
        start
    end
  end

  defp slashes(text, index) do
    case text do
      <<_skip::binary-size(^index), char, _rest::binary>> when char in [?/, ?\\] ->
        slashes(text, index + 1)

      _other ->
        index
    end
  end

  defp authority(<<char, _rest::binary>>, size) when char in [?/, ?\\, ??, ?#], do: size
  defp authority(<<_char, rest::binary>>, size), do: authority(rest, size + 1)
  defp authority(<<>>, size), do: size
end
