defmodule Web.Internal.WebSocket.Handshake do
  @moduledoc false

  # The parts of the WebSockets Standard and of RFC 6455 that have no
  # process: the steps "get a URL record", the check of the subprotocols
  # of a constructor, the request of "establish a WebSocket connection",
  # and the checks of its response.
  #
  # ## The request
  #
  # The request is the request of the Standard (section 2.2) as `fetch`
  # of the library sends it on HTTP/1.1: the method `GET`, the path and the
  # query of the URL, `Host`, `User-Agent` (the default value of `fetch`),
  # the header fields of the Standard, and `Pragma: no-cache` and
  # `Cache-Control: no-cache` of the cache mode `"no-store"`. The library
  # has no document and no cookie store: the request has no `Origin` and
  # no `Cookie`. The response to the request has no body, thus the request
  # has no `Accept-Encoding`. The request of an authentication fetch has
  # the field `Authorization` also: see `Web.Internal.WebSocket.Connection`.
  #
  # ## The response
  #
  # The checks are the steps "processResponse" of the Standard, and steps
  # 1 to 6 of the last list of RFC 6455, section 4.1: the status 101 (a
  # redirect fails, because the redirect mode is "error"), `Upgrade`,
  # `Connection`, `Sec-WebSocket-Accept`, `Sec-WebSocket-Extensions` (see
  # `Web.Internal.WebSocket.Deflate`), and `Sec-WebSocket-Protocol`. Two
  # fields with the same name are one value with ", ", as in the Fetch
  # Standard.

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Dispatcher.HTTP.HTTP1.Request
  alias Web.Dispatcher.HTTP.HTTP1.Response
  alias Web.Internal.Ascii
  alias Web.Internal.Bytes
  alias Web.Internal.Secret
  alias Web.Internal.WebSocket.Deflate

  # RFC 6455, section 1.3.
  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  @typedoc "The result of a handshake: the subprotocol and the parameters of the extension."
  @type result :: %{protocol: String.t(), extensions: Deflate.params() | nil}

  # ---------------------------------------------------------------------------
  # The constructors
  # ---------------------------------------------------------------------------

  @doc """
  The steps "get a URL record" with no base URL: the URL must be absolute.
  `http:` becomes `ws:` and `https:` becomes `wss:`. Raises a
  `SyntaxError` for a URL that is not valid, a different scheme, and a
  fragment (also an empty fragment). The message of an error has no
  password: see `Web.Internal.Secret`.
  """
  @spec url!(term()) :: Web.URL.t()
  def url!(url) do
    url = parse!(url)

    url =
      case url.protocol do
        "http:" -> Web.URL.protocol(url, "ws")
        "https:" -> Web.URL.protocol(url, "wss")
        "ws:" -> url
        "wss:" -> url
        _scheme -> raise syntax_error("The URL scheme must be ws: or wss:: #{shown(url)}")
      end

    if url.fragment != nil,
      do: raise(syntax_error("The URL must have no fragment: #{shown(url)}")),
      else: url
  end

  defp shown(url), do: url |> Secret.url() |> Web.URL.href()

  defp parse!(%Web.URL{} = url), do: url
  defp parse!(nil), do: parse_string!("null")
  defp parse!(url), do: url |> to_string() |> Bytes.usv_string() |> parse_string!()

  defp parse_string!(url) do
    Web.URL.new(url)
  rescue
    Web.TypeError ->
      reraise syntax_error("The URL is not valid: #{inspect(Secret.text(url))}"), __STACKTRACE__
  end

  @doc """
  Checks the subprotocols of a constructor: each one is a token of HTTP
  (RFC 6455, section 4.1), and no two are the same. The check of two
  values ignores the case of ASCII letters, as the web-platform-tests
  expect. Raises a `SyntaxError`.
  """
  @spec protocols!([String.t()]) :: [String.t()]
  def protocols!(protocols) do
    _seen =
      Enum.reduce(protocols, MapSet.new(), fn protocol, seen ->
        key = Ascii.downcase(protocol)

        cond do
          not Ascii.token?(protocol) ->
            raise syntax_error("The subprotocol is not valid: #{inspect(protocol)}")

          MapSet.member?(seen, key) ->
            raise syntax_error("The subprotocol occurs more than once: #{inspect(protocol)}")

          true ->
            MapSet.put(seen, key)
        end
      end)

    protocols
  end

  @doc false
  @spec syntax_error(String.t()) :: Web.DOMException.t()
  def syntax_error(message), do: Web.DOMException.exception(name: "SyntaxError", message: message)

  # ---------------------------------------------------------------------------
  # The request
  # ---------------------------------------------------------------------------

  @doc "The scheme of the connection, the host, and the port of a URL record."
  @spec target(Web.URL.t()) :: {:http | :https, String.t(), :inet.port_number()}
  def target(%Web.URL{protocol: protocol, hostname: hostname, port: port}) do
    scheme = if protocol == "wss:", do: :https, else: :http
    {scheme, hostname, port(scheme, port)}
  end

  defp port(:http, ""), do: 80
  defp port(:https, ""), do: 443
  defp port(_scheme, port), do: String.to_integer(port)

  @doc "A new value of `Sec-WebSocket-Key`: 16 random bytes in base64."
  @spec key() :: String.t()
  def key, do: Base.encode64(:crypto.strong_rand_bytes(16))

  @doc "The value of `Sec-WebSocket-Accept` for a key (RFC 6455, section 4.2.2)."
  @spec accept(String.t()) :: String.t()
  def accept(key), do: Base.encode64(:crypto.hash(:sha, key <> @guid))

  @doc """
  The header fields of the Standard for the request, with no `Host` and no
  `User-Agent`.
  """
  @spec headers([String.t()], String.t()) :: [{String.t(), String.t()}]
  def headers(protocols, key) do
    [
      {"Upgrade", "websocket"},
      {"Connection", "Upgrade"},
      {"Sec-WebSocket-Key", key}
      | tunnel_headers(protocols, nil)
    ]
  end

  @doc """
  The header fields of the request on HTTP/2 (RFC 8441, section 5): the
  fields of `headers/2` with no `Upgrade`, no `Connection`, and no
  `Sec-WebSocket-Key`. The pseudo-header field `:protocol` takes the
  place of `Upgrade`. With the credentials of `Web.Socket.Proxy.credentials/1`,
  the fields have `Authorization` also.
  """
  @spec tunnel_headers([String.t()], (-> String.t()) | nil) :: [{String.t(), String.t()}]
  def tunnel_headers(protocols, credentials) do
    [{"Sec-WebSocket-Version", "13"}] ++
      if(protocols == [], do: [], else: [{"Sec-WebSocket-Protocol", Enum.join(protocols, ", ")}]) ++
      [
        {"Sec-WebSocket-Extensions", Deflate.offer()},
        {"Pragma", "no-cache"},
        {"Cache-Control", "no-cache"}
      ] ++ authorization(credentials)
  end

  # The function keeps the value out of the arguments: a crash report does
  # not show the password.
  defp authorization(nil), do: []
  defp authorization(credentials), do: [{"Authorization", credentials.()}]

  @doc "The target of the request: the path and the query of the URL."
  @spec path(Web.URL.t()) :: String.t()
  def path(url), do: url.pathname <> query(url)

  @doc """
  The bytes of the request on HTTP/1.1. With the credentials of
  `Web.Socket.Proxy.credentials/1`, the request has `Authorization` also.
  """
  @spec request(Web.URL.t(), [String.t()], String.t(), (-> String.t()) | nil) ::
          {:ok, iodata()} | {:error, term()}
  def request(url, protocols, key, credentials \\ nil) do
    {scheme, host, port} = target(url)
    path = path(url)
    headers = headers(protocols, key) ++ authorization(credentials)

    with {:ok, bytes, :identity} <-
           Request.encode(
             "GET",
             path,
             headers,
             HTTP1.host(scheme, host, port),
             HTTP.user_agent(),
             nil
           ),
         do: {:ok, bytes}
  end

  # The query of the request target, with its "?", as `fetch` sends it.
  defp query(url) do
    case Web.URL.__query__(url) do
      nil -> ""
      query -> "?" <> query
    end
  end

  # ---------------------------------------------------------------------------
  # The response
  # ---------------------------------------------------------------------------

  @doc """
  The status and the header fields of the final response in the events of
  `Web.Dispatcher.HTTP.HTTP1.Response`, or `nil` when they did not come.
  An interim response (1xx, but not 101) has no effect.
  """
  @spec final([Response.event()], non_neg_integer() | nil) ::
          {:final, non_neg_integer(), list()} | {:wait, non_neg_integer() | nil}
  def final([{:status, _ref, status} | rest], _status), do: final(rest, status)

  def final([{:headers, _ref, headers} | _rest], status) when status == 101 or status >= 200,
    do: {:final, status, headers}

  def final([_event | rest], status), do: final(rest, status)
  def final([], status), do: {:wait, status}

  @doc """
  Checks the response of HTTP/1.1. Returns the subprotocol and the
  parameters of the extension, or the reason of the failure.
  """
  @spec validate(non_neg_integer(), [{String.t(), String.t()}], String.t(), [String.t()]) ::
          {:ok, result()} | {:error, term()}
  def validate(101, headers, key, protocols) do
    with :ok <- check(value(headers, "upgrade"), &upgrade?/1, :upgrade),
         :ok <- check(value(headers, "connection"), &connection?/1, :connection),
         :ok <- check(value(headers, "sec-websocket-accept"), &(&1 == accept(key)), :accept) do
      validate_extensions(headers, protocols)
    end
  end

  def validate(status, _headers, _key, _protocols), do: {:error, {:status, status}}

  @doc """
  The checks of `Sec-WebSocket-Extensions` and `Sec-WebSocket-Protocol`.
  A response on HTTP/2 (RFC 8441) has these checks only.
  """
  @spec validate_extensions([{String.t(), String.t()}], [String.t()]) ::
          {:ok, result()} | {:error, term()}
  def validate_extensions(headers, protocols) do
    with {:ok, protocol} <- protocol(value(headers, "sec-websocket-protocol"), protocols),
         {:ok, params} <- extensions(value(headers, "sec-websocket-extensions")) do
      {:ok, %{protocol: protocol, extensions: params}}
    end
  end

  defp check(nil, _fun, reason), do: {:error, reason}
  defp check(value, fun, reason), do: if(fun.(value), do: :ok, else: {:error, reason})

  defp upgrade?(value), do: Ascii.downcase(value) == "websocket"

  defp connection?(value) do
    case Response.tokens(value) do
      {:ok, tokens} -> "upgrade" in tokens
      {:error, _reason} -> false
    end
  end

  # With subprotocols, the response must select one of them: the Standard
  # fails a response with no value or an empty value. With no
  # subprotocol, the response must have no field (RFC 6455, step 6).
  defp protocol(nil, []), do: {:ok, ""}
  defp protocol(_value, []), do: {:error, :protocol}

  defp protocol(value, protocols) do
    if value in protocols, do: {:ok, value}, else: {:error, :protocol}
  end

  defp extensions(value) do
    case Deflate.negotiate(value) do
      {:ok, params} -> {:ok, params}
      :error -> {:error, :extensions}
    end
  end

  # The values of the fields with the name, as one value.
  defp value(headers, name) do
    case for {^name, value} <- headers, do: value do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end
end
