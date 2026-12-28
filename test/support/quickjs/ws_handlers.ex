defmodule Web.Test.QuickJS.WebSocketHandlers do
  @moduledoc false

  # The WebSocket handlers of WPT (`websockets/handlers/*_wsh.py`) that the
  # runner uses, in Elixir. The WebSocket ports of the server call them:
  # see `Web.Test.QuickJS.Server.WebSocket`. The path of a handler is the
  # name of its file with no `_wsh.py`, as `dispatch.py` of `pywebsocket3`
  # makes it: `/echo` is `echo_wsh.py`.
  #
  # Each handler has the three functions of a file of Python, with the same
  # steps:
  #
  #   * `do_extra_handshake/2` (`web_socket_do_extra_handshake`) changes the
  #     request before the response 101: the subprotocol, the extensions,
  #     and the extra headers;
  #   * `transfer_data/2` (`web_socket_transfer_data`) sends and receives
  #     the messages;
  #   * `passive_closing_handshake/2`
  #     (`web_socket_passive_closing_handshake`) gives the code and the
  #     reason of the answer to the close frame of the client. The default
  #     of `dispatch.py` is the code 1000 with no reason.
  #
  # Each function takes the request and returns the request. A message is
  # `{:text, text}` or `{:binary, bytes}`, as a `str` or a `bytes` of Python.
  #
  # Not here:
  #
  #   * `echo-cookie_wsh.py`, `set-cookie_wsh.py`, `set-cookie_http_wsh.py`,
  #     `set-cookie-secure_wsh.py`, and `set-cookies-samesite_wsh.py`: the
  #     files that use them need a cookie store and a document;
  #   * `msg_channel_wsh.py`, `stash_responder_wsh.py`, and
  #     `stash_responder_blocking_wsh.py`: no file of `websockets/` uses
  #     them.

  alias Web.Test.QuickJS.Server.Substitution
  alias Web.Test.QuickJS.Server.WebSocket

  @handlers [
    "/basic_auth",
    "/delayed-passive-close",
    "/echo",
    "/echo-query",
    "/echo-query_v13",
    "/echo_close_data",
    "/echo_exit",
    "/echo_raw",
    "/empty-message",
    "/handshake_no_extensions",
    "/handshake_no_protocol",
    "/handshake_protocol",
    "/handshake_sleep_2",
    "/invalid",
    "/origin",
    "/passive-close-abort",
    "/protocol",
    "/protocol_array",
    "/receive-backpressure",
    "/receive-many-with-backpressure",
    "/referrer",
    "/remote-close",
    "/send-backpressure",
    "/simple_handshake",
    "/sleep_10_v13",
    "/wrong_accept_key"
  ]

  @doc "The paths of the handlers."
  def handlers, do: @handlers

  @doc "True when the path has a handler."
  def handler?(path), do: path in @handlers

  # ---------------------------------------------------------------------------
  # web_socket_do_extra_handshake
  # ---------------------------------------------------------------------------

  @doc "`web_socket_do_extra_handshake` of the handler of `path`."
  def do_extra_handshake(path, request)

  # basic_auth_wsh.py: the credentials `foo:bar`, or the status 401 and the
  # end of the connection.
  def do_extra_handshake("/basic_auth", request) do
    if WebSocket.header(request, "authorization") != "Basic Zm9vOmJhcg==" do
      request
      |> WebSocket.write(
        "HTTP/1.1 401 Unauthorized\r\n" <>
          "Content-Length: 0\r\n" <>
          "WWW-Authenticate: Basic realm=\"camelot\"\r\n" <>
          "\r\n"
      )
      |> WebSocket.abort("Abort the connection")
    else
      request
    end
  end

  # echo_wsh.py: the subprotocol "echo" when the client asks for it.
  def do_extra_handshake("/echo", request) do
    if request.ws_requested_protocols not in [nil, []] and
         "echo" in request.ws_requested_protocols,
       do: %{request | ws_protocol: "echo"},
       else: request
  end

  # handshake_no_extensions_wsh.py, receive-backpressure_wsh.py,
  # receive-many-with-backpressure_wsh.py, and send-backpressure_wsh.py: no
  # extension, thus no compression.
  def do_extra_handshake(path, request)
      when path in [
             "/handshake_no_extensions",
             "/receive-backpressure",
             "/receive-many-with-backpressure",
             "/send-backpressure"
           ],
      do: %{request | ws_extension_processors: []}

  # handshake_no_protocol_wsh.py: the server acts as if the client asked
  # for no subprotocol.
  def do_extra_handshake("/handshake_no_protocol", request),
    do: %{request | ws_requested_protocols: nil}

  # handshake_protocol_wsh.py
  def do_extra_handshake("/handshake_protocol", request),
    do: %{request | ws_protocol: "foobar"}

  # handshake_sleep_2_wsh.py
  def do_extra_handshake("/handshake_sleep_2", request), do: WebSocket.sleep(request, 2000)

  # invalid_wsh.py: a line that is not a status line, before the response.
  def do_extra_handshake("/invalid", request),
    do: WebSocket.write(request, "FOO BAR BAZ\r\n\r\n")

  # protocol_wsh.py: the value of the header, as the subprotocol.
  def do_extra_handshake("/protocol", request),
    do: %{request | ws_protocol: WebSocket.header(request, "sec-websocket-protocol")}

  # protocol_array_wsh.py: the first protocol of the header.
  def do_extra_handshake("/protocol_array", request) do
    case WebSocket.header(request, "sec-websocket-protocol") do
      line when line in [nil, ""] ->
        request

      line ->
        %{request | ws_protocol: line |> String.split(",", parts: 2) |> hd()}
    end
  end

  # simple_handshake_wsh.py: a response that the handler writes, with a
  # close frame (1001, "PASS") in the same write. The handler reads the
  # close frame of the client (the frame and its mask), then stops the
  # connection.
  def do_extra_handshake("/simple_handshake", request) do
    key = WebSocket.header(request, "Sec-WebSocket-Key")
    close_frame = <<0x88, 6, 1001::16, "PASS">>

    request
    |> WebSocket.write([
      "HTTP/1.1 101 Switching Protocols:\r\n",
      "Connection: Upgrade\r\n",
      "Upgrade: WebSocket\r\n",
      "Set-Cookie: ws_test=test\r\n",
      "Sec-WebSocket-Origin: #{origin!(request)}\r\n",
      "Sec-WebSocket-Accept: #{WebSocket.compute_accept(key)}\r\n\r\n",
      close_frame
    ])
    |> WebSocket.read(byte_size(close_frame) + 4)
    |> elem(1)
    |> WebSocket.abort("Abort the connection")
  end

  # sleep_10_v13_wsh.py
  def do_extra_handshake("/sleep_10_v13", request), do: WebSocket.sleep(request, 10_000)

  # wrong_accept_key_wsh.py: a response with a wrong accept key, before the
  # response of the server.
  def do_extra_handshake("/wrong_accept_key", request) do
    WebSocket.write(request, [
      "HTTP/1.1 101 Switching Protocols:\r\n",
      "Connection: Upgrade\r\n",
      "Upgrade: WebSocket\r\n",
      "Sec-WebSocket-Origin: #{origin!(request)}\r\n",
      "Sec-WebSocket-Accept: thisisawrongacceptkey\r\n\r\n"
    ])
  end

  # The other handlers accept each request.
  def do_extra_handshake(_path, request), do: request

  # ---------------------------------------------------------------------------
  # web_socket_transfer_data
  # ---------------------------------------------------------------------------

  @doc "`web_socket_transfer_data` of the handler of `path`."
  def transfer_data(path, request)

  # delayed-passive-close_wsh.py: wait for the close frame.
  def transfer_data("/delayed-passive-close", request),
    do: request |> WebSocket.receive_message() |> elem(1)

  # echo_wsh.py: each message back, with its type. "Goodbye" ends the
  # handler after its echo.
  def transfer_data("/echo", request) do
    case WebSocket.receive_message(request) do
      {nil, request} ->
        request

      {{:text, line} = message, request} ->
        request = WebSocket.send_message(request, message, false)
        if line == "Goodbye", do: request, else: transfer_data("/echo", request)

      {message, request} ->
        request = WebSocket.send_message(request, message, true)
        transfer_data("/echo", request)
    end
  end

  # echo-query_wsh.py: the query of the request (an error with no query).
  def transfer_data("/echo-query", request) do
    [_path, query] = String.split(request.unparsed_uri, "?", parts: 2)
    WebSocket.send_message(request, {:text, query}, false)
  end

  # echo-query_v13_wsh.py: the text between the first and the second "?".
  def transfer_data("/echo-query_v13", request) do
    [_path, query | _rest] = String.split(request.unparsed_uri, "?")
    WebSocket.send_message(request, {:text, query}, false)
  end

  # echo_close_data_wsh.py and echo_exit_wsh.py: receive until the close
  # frame or the text "Goodbye". The handlers send nothing.
  def transfer_data(path, request) when path in ["/echo_close_data", "/echo_exit"] do
    case WebSocket.receive_message(request) do
      {nil, request} -> request
      {{:text, "Goodbye"}, request} -> request
      {_message, request} -> transfer_data(path, request)
    end
  end

  # echo_raw_wsh.py: the bytes of each message with no frame. The binary
  # message "exit" ends the handler. A text message is an error: Python
  # cannot write a `str` to the socket.
  def transfer_data("/echo_raw", request) do
    case WebSocket.receive_message(request) do
      {{:binary, "exit"}, request} ->
        request

      {nil, request} ->
        transfer_data("/echo_raw", request)

      {{:binary, line}, request} ->
        request |> WebSocket.write(line) |> then(&transfer_data("/echo_raw", &1))

      {{:text, _line}, _request} ->
        raise ArgumentError, "a bytes-like object is required, not 'str'"
    end
  end

  # empty-message_wsh.py: "pass" for an empty text message, else "fail".
  def transfer_data("/empty-message", request) do
    {line, request} = WebSocket.receive_message(request)
    answer = if line == {:text, ""}, do: "pass", else: "fail"
    WebSocket.send_message(request, {:text, answer}, false)
  end

  # origin_wsh.py: the header `Origin` (an error with no header).
  def transfer_data("/origin", request),
    do: WebSocket.send_message(request, text(request.ws_origin), false)

  # passive-close-abort_wsh.py: receive until the close frame.
  def transfer_data("/passive-close-abort", request) do
    case WebSocket.receive_message(request) do
      {nil, request} -> request
      {_message, request} -> transfer_data("/passive-close-abort", request)
    end
  end

  # protocol_wsh.py: the subprotocol (an error with no subprotocol).
  def transfer_data("/protocol", request),
    do: WebSocket.send_message(request, text(request.ws_protocol), false)

  # protocol_array_wsh.py: the subprotocol, or an empty text.
  def transfer_data("/protocol_array", request),
    do: WebSocket.send_message(request, {:text, request.ws_protocol || ""}, false)

  # receive-backpressure_wsh.py: wait 2 seconds, then receive one message.
  def transfer_data("/receive-backpressure", request) do
    request |> WebSocket.sleep(2000) |> WebSocket.receive_message() |> elem(1)
  end

  # receive-many-with-backpressure_wsh.py: wait 100 ms before each message,
  # and send back its length: the characters of a text, or the bytes.
  def transfer_data("/receive-many-with-backpressure", request) do
    request = WebSocket.sleep(request, 100)

    case WebSocket.receive_message(request) do
      {nil, request} ->
        request

      {line, request} ->
        length =
          case line do
            {:text, text} -> text |> String.to_charlist() |> length()
            {:binary, bytes} -> byte_size(bytes)
          end

        request
        |> WebSocket.send_message({:text, Integer.to_string(length)}, false)
        |> then(&transfer_data("/receive-many-with-backpressure", &1))
    end
  end

  # referrer_wsh.py: the header `Referer`.
  def transfer_data("/referrer", request) do
    referrer = WebSocket.header(request, "referer") || "MISSING AS PER FETCH"
    WebSocket.send_message(request, {:text, referrer}, false)
  end

  # remote-close_wsh.py: the close of the server, with the code and the
  # reason of the query. With `abrupt`, a ping, then the end of the
  # connection with no close frame.
  def transfer_data("/remote-close", request) do
    parameters = parse_qs(request.unparsed_uri)

    if Map.has_key?(parameters, "abrupt") do
      request |> WebSocket.send_ping("ping") |> WebSocket.abort("Abort the connection")
    else
      {code, reason} =
        case parameters do
          %{"code" => [code | _rest]} ->
            {int!(code), parameters |> Map.get("reason", [""]) |> hd()}

          _no_code ->
            {nil, nil}
        end

      WebSocket.close_connection(request, code, reason)
    end
  end

  # send-backpressure_wsh.py: an empty message, then 16 messages of 1 MiB,
  # then the time in seconds that the large messages took.
  def transfer_data("/send-backpressure", request) do
    request = WebSocket.send_message(request, {:binary, ""}, true)
    start = System.monotonic_time()
    large = :binary.copy(" ", 1024 * 1024)

    request =
      Enum.reduce(1..16, request, fn _index, acc ->
        WebSocket.send_message(acc, {:binary, large}, true)
      end)

    seconds = System.convert_time_unit(System.monotonic_time() - start, :native, :microsecond)
    WebSocket.send_message(request, {:text, Float.to_string(seconds / 1_000_000)}, false)
  end

  # sleep_10_v13_wsh.py: each message back as text, until "Goodbye".
  def transfer_data("/sleep_10_v13", request) do
    case WebSocket.receive_message(request) do
      {{:text, "Goodbye"}, request} ->
        request

      {line, request} ->
        request
        |> WebSocket.send_message(text(line), false)
        |> then(&transfer_data("/sleep_10_v13", &1))
    end
  end

  # wrong_accept_key_wsh.py
  def transfer_data("/wrong_accept_key", request),
    do: WebSocket.send_message(request, {:text, "test"}, false)

  # The other handlers send nothing (`pass`).
  def transfer_data(_path, request), do: request

  # ---------------------------------------------------------------------------
  # web_socket_passive_closing_handshake
  # ---------------------------------------------------------------------------

  @doc """
  `web_socket_passive_closing_handshake` of the handler of `path`:
  `{code, reason, request}`. The code `nil` is a close frame with no body.
  """
  def passive_closing_handshake(path, request)

  # delayed-passive-close_wsh.py: the code and the reason of the client,
  # after 1 second.
  def passive_closing_handshake("/delayed-passive-close", request) do
    {code, reason} = echo_close(request)
    {code, reason, WebSocket.sleep(request, 1000)}
  end

  # echo_wsh.py: the code and the reason of the client.
  def passive_closing_handshake("/echo", request) do
    {code, reason} = echo_close(request)
    {code, reason, request}
  end

  # passive-close-abort_wsh.py: no answer, the end of the connection.
  def passive_closing_handshake("/passive-close-abort", request),
    do: WebSocket.abort(request, "abrupt close")

  def passive_closing_handshake(_path, request), do: {1000, "", request}

  # A close frame with no code (1005) gets an answer with no code.
  defp echo_close(%{ws_close_code: 1005} = request), do: {nil, request.ws_close_reason}
  defp echo_close(request), do: {request.ws_close_code, request.ws_close_reason}

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # A value of Python that the handler sends as text: `None` and `bytes`
  # have no `encode`, thus they are errors of `send_message`.
  defp text(value) when is_binary(value), do: {:text, value}
  defp text(value), do: value

  # `request.ws_origin.encode('UTF-8')`: an error with no header `Origin`.
  defp origin!(%{ws_origin: nil}),
    do: raise(ArgumentError, "'NoneType' has no attribute 'encode'")

  defp origin!(%{ws_origin: origin}), do: origin

  # `int()` of Python for a text.
  defp int!(text) do
    case Integer.parse(String.trim(text)) do
      {value, ""} -> value
      _other -> raise ArgumentError, "invalid literal for int(): #{inspect(text)}"
    end
  end

  # `urllib.parse.parse_qs` of the query of a URI: a map of each name to its
  # values. A parameter with no `=` or with an empty value is not in the
  # map, and the decode of UTF-8 replaces each byte that is not valid.
  defp parse_qs(uri) do
    query =
      case uri |> String.split("#", parts: 2) |> hd() |> String.split("?", parts: 2) do
        [_path, query] -> query
        [_path] -> ""
      end

    for pair <- String.split(query, "&"),
        [name, value] <- [String.split(pair, "=", parts: 2)],
        value != "",
        reduce: %{} do
      acc ->
        Map.update(acc, unquote_plus(name), [unquote_plus(value)], &(&1 ++ [unquote_plus(value)]))
    end
  end

  defp unquote_plus(text) do
    text |> String.replace("+", " ") |> Substitution.percent_decode() |> String.replace_invalid()
  end
end
