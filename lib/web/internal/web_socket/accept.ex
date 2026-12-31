defmodule Web.Internal.WebSocket.Accept do
  @moduledoc false

  # The opening handshake of a WebSocket on the server (RFC 6455, section
  # 4.2), for the constructors `Web.WebSocket.new/2` and
  # `Web.WebSocketStream.new/2` with the request of a handler. This module
  # has no process: it has the checks of the request, and the choice of the
  # subprotocol.
  #
  # ## The checks
  #
  #   * The request came from a server: `Web.Internal.PlugExchange` sets its
  #     field `upgrade`. A clone, and a request that is made from it, keep
  #     the field.
  #   * The request asks for the upgrade: HTTP/1.1, the method `GET`,
  #     `Upgrade: websocket`, and `Connection: Upgrade`.
  #   * `Sec-WebSocket-Version` is 13, and `Sec-WebSocket-Key` has 16 bytes.
  #     The server makes `Sec-WebSocket-Accept` from the key.
  #   * `Sec-WebSocket-Protocol` and `Sec-WebSocket-Extensions` have the
  #     correct syntax. The library uses no extension, but RFC 6455 tells the
  #     server to refuse a request with a field that is not valid (section
  #     4.2.1).
  #   * The origin is permitted: see "The origin".
  #
  # The holder of the socket is the process of the handler, also when a
  # different process, such as the process of a promise, calls the
  # constructor: the socket stays until its connection closed.
  #
  # A check that fails raises. When the handler does not rescue the error,
  # the client is at fault, and it gets the status of `refusal/1`, not 500.
  #
  # ## The origin
  #
  # The same-origin policy has no effect on a WebSocket: a browser opens a
  # WebSocket to each server for a page of each origin, and sends the
  # cookies of that server. Thus a different site can use the session of a
  # user (cross-site WebSocket hijacking). RFC 6455 tells a server that is
  # not for each site to check the field `Origin` (section 10.2).
  #
  # The origin of the page must have the host and the port of the request,
  # or be in the setting `:web_socket_origins`, or in the option of the plug
  # with this name: see `Web.Application.web_socket/2`. A request with no `Origin`
  # does not come from a page: it passes. A proxy can end the TLS
  # connection: then the page has the scheme `https:`, and the server gets
  # `http:`. This passes. A page with the scheme `http:` and a request with
  # `https:` does not pass: a person in the network can change such a page.

  alias Web.Dispatcher.HTTP.HTTP1.Response
  alias Web.DOMException
  alias Web.Headers
  alias Web.Internal.Ascii
  alias Web.Internal.WebSocket.Deflate
  alias Web.Request
  alias Web.TypeError
  alias Web.URL

  @no_server "The request did not come from a server: a WebSocket needs the request that the " <>
               "plug Web gave to the handler."

  @no_upgrade "The request does not ask for a WebSocket: it has no fields " <>
                "`Connection: Upgrade` and `Upgrade: websocket` of HTTP/1.1."

  @version "The request asks for a version of the WebSocket protocol that is not 13."
  @key "The field Sec-WebSocket-Key of the request is not valid."
  @protocols "The field Sec-WebSocket-Protocol of the request is not valid."
  @extensions "The field Sec-WebSocket-Extensions of the request is not valid."

  @origin "The page with the WebSocket has a different origin than the server. The setting " <>
            ":web_socket_origins of :web, or the option of the plug with this name, permits " <>
            "an origin."

  @upgrade [{"connection", "Upgrade"}, {"upgrade", "websocket"}]

  @typedoc """
  The exchange of the request, the process of the handler, the options of the
  plug for the WebSockets, and the subprotocol, or an empty string.
  """
  @type handshake :: %{
          exchange: reference(),
          holder: pid(),
          options: keyword(),
          protocol: String.t()
        }

  @doc """
  Checks the request, and selects the subprotocol: the first one of the
  client that is in `supported`. Raises `Web.TypeError`, or a
  `Web.DOMException` with the name `"SecurityError"` for the origin.
  """
  @spec handshake!(Request.t(), [String.t()]) :: handshake()
  def handshake!(%Request{upgrade: nil}, _supported), do: raise(TypeError, @no_server)

  def handshake!(%Request{upgrade: {exchange, version, holder, options}} = request, supported) do
    field = &Headers.get(request.headers, &1)

    unless version == :"HTTP/1.1" and request.method == "GET" and
             token?(field.("connection"), "upgrade") and token?(field.("upgrade"), "websocket"),
           do: refuse!(:upgrade, @no_upgrade)

    unless field.("sec-websocket-version") == "13", do: refuse!(:version, @version)
    unless key?(field.("sec-websocket-key")), do: refuse!(:key, @key)
    offered = protocols!(field.("sec-websocket-protocol"))
    extensions!(field.("sec-websocket-extensions"))
    origin!(request.url, field.("origin"), options)
    protocol = Enum.find(offered, "", &(&1 in supported))
    %{exchange: exchange, holder: holder, options: options, protocol: protocol}
  end

  defp refuse!(reason, message),
    do: raise(TypeError, message: message, cause: {:web_socket, reason})

  defp token?(nil, _token), do: false

  defp token?(value, token) do
    case Response.tokens(value) do
      {:ok, tokens} -> token in tokens
      {:error, _reason} -> false
    end
  end

  defp key?(nil), do: false

  defp key?(key) do
    case Base.decode64(key) do
      {:ok, bytes} -> byte_size(bytes) == 16
      :error -> false
    end
  end

  # The names of the subprotocols keep their case. An empty element of a
  # list has no effect (RFC 9110, section 5.6.1).
  defp protocols!(nil), do: []

  defp protocols!(value) do
    names =
      for name <- :binary.split(value, ",", [:global]), name = trim(name), name != "", do: name

    if Enum.all?(names, &Ascii.token?/1), do: names, else: refuse!(:protocols, @protocols)
  end

  defp extensions!(value) do
    unless value == nil or Deflate.valid_offer?(value), do: refuse!(:extensions, @extensions)
  end

  defp trim(value) do
    value
    |> Ascii.trim_leading(&(&1 in [?\s, ?\t]))
    |> Ascii.trim_trailing(&(&1 in [?\s, ?\t]))
  end

  defp origin!(url, origin, options) do
    permitted = Web.Application.web_socket(:web_socket_origins, options)

    unless origin == nil or permitted == :all or origin in permitted or same_host?(origin, url),
      do: raise(DOMException, name: "SecurityError", message: @origin)
  end

  # The browser sends the origin in its serialized form: a different form is
  # not an origin. The origin "null" is not a URL.
  defp same_host?(origin, url) do
    case URL.parse(origin) do
      nil ->
        false

      page ->
        URL.origin(page) == origin and page.hostname == url.hostname and same_port?(page, url)
    end
  end

  # The port is "" for the port of the scheme. A proxy that ends the TLS
  # connection can send `Host: name:443`.
  defp same_port?(%{protocol: protocol, port: port}, %{protocol: protocol, port: port}), do: true

  defp same_port?(%{protocol: "https:", port: page}, %{protocol: "http:", port: port}),
    do: page == port or (page == "" and port == "443")

  defp same_port?(_page, _url), do: false

  @doc """
  The response to a request that `handshake!/2` refused: the status, the
  fields, and the text, or `nil` for a different error.
  """
  @spec refusal(term()) :: {400..426, [{String.t(), String.t()}], String.t()} | nil
  def refusal(%TypeError{cause: {:web_socket, reason}, message: message}) do
    case reason do
      :upgrade -> {426, @upgrade, message}
      :version -> {426, [{"sec-websocket-version", "13"} | @upgrade], message}
      _bad_request -> {400, [], message}
    end
  end

  # The text for the client does not tell the setting.
  def refusal(%DOMException{name: "SecurityError", message: @origin}),
    do: {403, [], "The origin of the page is not permitted."}

  def refusal(_error), do: nil
end
