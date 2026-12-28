defmodule Web.Internal.Secret do
  @moduledoc false

  # The secrets of the library in the reports of its processes and in the
  # text of its errors: the password of a URL, the values of the header
  # fields with credentials (`Authorization`, `Proxy-Authorization`,
  # `Cookie`, and `Set-Cookie`, and the usual fields of an API key:
  # `X-API-Key`, `API-Key`, and `X-Auth-Token`), and the body of a request
  # or of a response. The fixed text `"[REDACTED]"` takes their place, as
  # in the `Inspect` of `Web.Headers`. The user name of a URL stays: it
  # helps to find a defect. The values of the header fields `Location`,
  # `Content-Location`, and `Referer` are URLs: the fixed text takes the
  # place of their passwords. A body can have a password or a key, for
  # example a form to log in: the fixed text takes the place of its source
  # and of the bytes of its stream.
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
  # `Web.EventSource` uses `url/1` and `term/1`, the `Inspect` of
  # `Web.Request` and `Web.Response` uses `request/1` and `response/1`, and
  # the `Inspect` of `Web.Headers` uses `term/1` for each name and its
  # values: a log or the crash report of a process of the application that
  # keeps such a value shows no password. The message of an error uses
  # `text/1` for a URL, `field_value/2` for a header value, and `shown/1`
  # for an input of a wrong type.

  alias Web.Internal.Ascii
  alias Web.Internal.LazyStream

  @hidden "[REDACTED]"
  @fields [
    "api-key",
    "authorization",
    "cookie",
    "proxy-authorization",
    "set-cookie",
    "x-api-key",
    "x-auth-token"
  ]
  @url_fields ["content-location", "location", "referer"]
  @special_schemes ["file", "ftp", "http", "https", "ws", "wss"]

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
  `Web.EventSource`, the password in the referrer of each `Web.Request` and
  in the URL of each `Web.Response`, the value of each header field with
  credentials, and the password in each value of `location`,
  `content-location`, and `referer` (a pair of a name and a value, or a
  name and a list of values, as in `Web.Headers`).
  """
  @spec term(term()) :: term()
  def term(%Web.URL{} = url), do: url(url)

  def term(%Web.WebSocket{url: href} = socket) when is_binary(href),
    do: %{socket | url: href(href)}

  def term(%Web.WebSocketStream{url: href} = stream) when is_binary(href),
    do: %{stream | url: href(href)}

  def term(%Web.EventSource{url: href} = source) when is_binary(href),
    do: %{source | url: href(href)}

  # The other fields of a request and of a response, for example their
  # headers, get the steps of a map.
  def term(%Web.Request{} = request), do: request |> request() |> map()
  def term(%Web.Response{} = response), do: response |> response() |> map()
  def term(map) when is_map(map), do: map(map)
  def term(list) when is_list(list), do: list(list)

  # The longest name of a field with credentials or with a URL has 19
  # bytes: a longer binary needs no change of case.
  def term({name, value}) when is_binary(name) and byte_size(name) <= 19 do
    lower = Ascii.downcase(name)

    cond do
      (is_binary(value) or is_list(value)) and lower in @fields -> {name, hide(value)}
      lower in @url_fields -> {name, urls(value)}
      true -> {name, term(value)}
    end
  end

  def term(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> list() |> List.to_tuple()
  def term(other), do: other

  defp map(map), do: map |> :maps.to_list() |> list() |> :maps.from_list()

  # A list can be improper: its tail is a term.
  defp list([head | tail]), do: [term(head) | list(tail)]
  defp list([]), do: []
  defp list(tail), do: term(tail)

  # The value of a header field with a URL, or its list of values.
  defp urls(value) when is_binary(value), do: href(value)
  defp urls([head | tail]), do: [urls(head) | urls(tail)]
  defp urls(other), do: term(other)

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
  valid URL with no password stays as it is. A text that is not a valid
  URL, for example a relative URL, gets the steps of `text/1`.
  """
  @spec href(String.t()) :: String.t()
  def href(href) when is_binary(href) do
    case Web.URL.parse(href) do
      %Web.URL{password: ""} -> href
      %Web.URL{} = url -> Web.URL.href(url(url))
      nil -> text(href)
    end
  end

  @doc """
  A request with the fixed text in the place of the password of its
  referrer (the field `referrer` and the option `:referrer`), of the source
  of its body, and of the bytes of its body. The URL and the headers of
  the request have their own `Inspect`.
  """
  @spec request(Web.Request.t()) :: Web.Request.t()
  def request(%Web.Request{referrer: referrer, options: options} = request) do
    %{
      request
      | referrer: url_text(referrer),
        options: referrer_option(options),
        body: body(request.body),
        body_source: body_source(request.body_source)
    }
  end

  defp referrer_option(options) when is_list(options) do
    Enum.map(options, fn
      {:referrer, referrer} -> {:referrer, url_text(referrer)}
      option -> option
    end)
  end

  defp referrer_option(options), do: options

  @doc """
  A response with the fixed text in the place of the password of its URL,
  and of the bytes of its body. The headers of the response have their
  own `Inspect`.
  """
  @spec response(Web.Response.t()) :: Web.Response.t()
  def response(%Web.Response{url: url} = response),
    do: %{response | url: url_text(url), body: body(response.body)}

  # A stream with no process can have all the bytes of a body in its
  # struct, or the enumerable of `ReadableStream.from/1`. A stream with a
  # process has them in the process.
  defp body(%Web.ReadableStream{lazy: %LazyStream{source: {kind, _bytes}} = lazy} = stream)
       when kind in [:bytes, :chunk, :view, :enumerable, :byte_enumerable],
       do: %{stream | lazy: %{lazy | source: {kind, @hidden}}}

  defp body(body), do: body

  defp body_source(nil), do: nil
  defp body_source(_source), do: @hidden

  defp url_text(text) when is_binary(text), do: href(text)
  defp url_text(other), do: other

  @doc """
  The text of a URL that can be not valid, with the fixed text in the place
  of its password, for the message of an error. The text has the steps of
  the URL parser for the authority: the whitespace at the start, the
  scheme, the slashes, and the authority up to `/`, `?`, or `#`, and also
  up to `\\` after a special scheme. The user name and the password are
  before the last `@` of the authority, and the password is after their
  first `:`. The URL parser removes each tab and newline: the steps skip
  them in the scheme and in the slashes.

  A text with no scheme is a relative URL. Its base can have a scheme
  that is not special: thus its authority also goes past `\\`. A longer
  authority hides more text, and never less of the password.
  """
  @spec text(String.t()) :: String.t()
  def text(text) when is_binary(text) do
    {start, special} = scheme(text, blank(text, 0))
    start = slashes(text, start)
    <<prefix::binary-size(^start), rest::binary>> = text
    size = authority(rest, 0, special)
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
  # The result is the index after the scheme, and `true` for a special
  # scheme.
  defp scheme(text, index) do
    case text do
      <<_skip::binary-size(^index), char, _rest::binary>>
      when char in ?a..?z or char in ?A..?Z ->
        scheme_end(text, index + 1, index, [Ascii.downcase(<<char>>)])

      _no_scheme ->
        {index, false}
    end
  end

  defp scheme_end(text, index, start, name) do
    case text do
      <<_skip::binary-size(^index), ?:, _rest::binary>> ->
        {index + 1, IO.iodata_to_binary(Enum.reverse(name)) in @special_schemes}

      <<_skip::binary-size(^index), char, _rest::binary>>
      when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?+, ?-, ?.] ->
        scheme_end(text, index + 1, start, [Ascii.downcase(<<char>>) | name])

      <<_skip::binary-size(^index), char, _rest::binary>> when char in [?\t, ?\n, ?\r] ->
        scheme_end(text, index + 1, start, name)

      _no_scheme ->
        {start, false}
    end
  end

  defp slashes(text, index) do
    case text do
      <<_skip::binary-size(^index), char, _rest::binary>>
      when char in [?/, ?\\, ?\t, ?\n, ?\r] ->
        slashes(text, index + 1)

      _other ->
        index
    end
  end

  defp authority(<<char, _rest::binary>>, size, _special) when char in [?/, ??, ?#], do: size
  defp authority(<<?\\, _rest::binary>>, size, true), do: size
  defp authority(<<_char, rest::binary>>, size, special), do: authority(rest, size + 1, special)
  defp authority(<<>>, size, _special), do: size
end
