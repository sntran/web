defmodule Web.WPT.QuickJS.WebSocketHandlersTest do
  # The handlers of WPT `websockets/handlers/*_wsh.py` in Elixir: see
  # `Web.Test.QuickJS.WebSocketHandlers`. Each test compares a handler with
  # the steps of its file of Python at the pinned commit. Some handlers
  # sleep in the server, as in Python: the tests measure the time, and do
  # not sleep.
  use ExUnit.Case, async: true

  alias Web.Platform.Test, as: WPT
  alias Web.Test.QuickJS.Server
  alias Web.Test.QuickJS.Server.WebSocket
  alias Web.Test.QuickJS.Server.WebSocketClient, as: Client
  alias Web.Test.QuickJS.WebSocketHandlers, as: Handlers

  @origin [{"Origin", "http://web-platform.test:8000"}]

  defp start_server do
    server = Server.start(read: fn _path -> :error end)
    on_exit(fn -> Server.stop(server) end)
    server
  end

  # Opens a connection to `path`, and checks the status 101.
  defp open!(server, path, extra \\ []) do
    {response, client} = Client.open(server, path, extra)
    assert response.status == 101, inspect(response)
    {response, client}
  end

  # The server sends a close frame with `body`, and waits for the close
  # frame of the client.
  defp close(client, body \\ <<1000::16>>) do
    assert {{:close, ^body}, client} = Client.read_message(client)
    client = Client.send_frame(client, 8, body)
    assert Client.read_all(client) == ""
  end

  # The client starts the close handshake, and the server answers with
  # `body`.
  defp client_close(client, code, reason, body) do
    client = Client.send_close(client, code, reason)
    assert {{:close, ^body}, client} = Client.read_message(client)
    assert Client.read_all(client) == ""
  end

  # The server ends the connection with no close frame.
  defp ended(client), do: assert(Client.read_all(client) == "")

  defp milliseconds(start), do: System.monotonic_time(:millisecond) - start

  # The processes of the connections of the port `ws`.
  defp connections(server) do
    {:links, links} = Process.info(Enum.at(server.acceptors, 3), :links)
    Enum.filter(links, &is_pid/1)
  end

  test "each handler of the list has a file of Python at the pinned commit" do
    for path <- Handlers.handlers() do
      file = "websockets/handlers" <> path <> "_wsh.py"
      local = WPT.tree_file(file)
      assert local != nil, file
      assert File.read!(local) =~ "def web_socket_transfer_data(request):"
    end

    refute Handlers.handler?("/echo-cookie")
  end

  test "/basic_auth asks for the credentials foo:bar" do
    server = start_server()

    for extra <- [[], [{"Authorization", "Basic Zm9vOmJheg=="}]] do
      {response, client} = Client.open(server, "/basic_auth", extra)
      assert response.status_line == "HTTP/1.1 401 Unauthorized"

      assert response.headers == [
               {"content-length", "0"},
               {"www-authenticate", "Basic realm=\"camelot\""}
             ]

      ended(client)
    end

    {_response, client} = open!(server, "/basic_auth", [{"Authorization", "Basic Zm9vOmJhcg=="}])
    close(client)
  end

  test "/delayed-passive-close answers the close frame after 1 second" do
    server = start_server()
    {_response, client} = open!(server, "/delayed-passive-close")

    start = System.monotonic_time(:millisecond)
    client_close(client, 4000, "later", <<4000::16, "later">>)
    assert milliseconds(start) >= 1000

    {_response, client} = open!(server, "/delayed-passive-close")
    client_close(client, nil, "", "")

    # A message ends the handler: the server starts the close handshake.
    {_response, client} = open!(server, "/delayed-passive-close")
    client |> Client.send_text("a") |> close()
  end

  test "/echo sends back each message, and the close frame" do
    server = start_server()
    {response, client} = open!(server, "/echo", [{"Sec-WebSocket-Protocol", "echo"}])
    assert Client.header(response, "sec-websocket-protocol") == "echo"

    client = client |> Client.send_text("a") |> Client.send_binary("b")
    assert {{:text, "a"}, client} = Client.read_message(client)
    assert {{:binary, "b"}, client} = Client.read_message(client)
    client_close(client, 3001, "c", <<3001::16, "c">>)

    {_response, client} = open!(server, "/echo")
    client = Client.send_text(client, "Goodbye")
    assert {{:text, "Goodbye"}, client} = Client.read_message(client)
    close(client)
  end

  test "/echo-query sends the query" do
    server = start_server()

    for {path, query} <- [{"/echo-query?a=b&c?d", "a=b&c?d"}, {"/echo-query?", ""}] do
      {_response, client} = open!(server, path)
      assert {{:text, ^query}, client} = Client.read_message(client)
      close(client)
    end

    {_response, client} = open!(server, "/echo-query")
    ended(client)
  end

  test "/echo-query_v13 sends the text between the first and the second question mark" do
    server = start_server()
    {_response, client} = open!(server, "/echo-query_v13?a=b?c")
    assert {{:text, "a=b"}, client} = Client.read_message(client)
    close(client)

    {_response, client} = open!(server, "/echo-query_v13")
    ended(client)
  end

  test "/echo_close_data and /echo_exit receive until Goodbye, and send nothing" do
    server = start_server()

    for path <- ["/echo_close_data", "/echo_exit"] do
      {_response, client} = open!(server, path)

      client
      |> Client.send_text("a")
      |> Client.send_binary("Goodbye")
      |> Client.send_text("Goodbye")
      |> close()

      {_response, client} = open!(server, path)
      client_close(client, 3000, "x", <<1000::16>>)
    end
  end

  test "/echo_raw writes the bytes of each binary message with no frame" do
    server = start_server()
    {_response, client} = open!(server, "/echo_raw")

    client = Client.send_binary(client, <<0x81, 2, "hi">>)
    assert {{:text, "hi"}, client} = Client.read_message(client)
    client |> Client.send_binary("exit") |> close()

    # After the close frame, the handler reads again: that is an error, but
    # the server sent its close frame.
    {_response, client} = open!(server, "/echo_raw")
    client_close(client, 1000, "", <<1000::16>>)

    # Python cannot write a text to the socket.
    {_response, client} = open!(server, "/echo_raw")
    client |> Client.send_text("text") |> ended()
  end

  test "/empty-message sends pass for an empty text, and fail for each other message" do
    server = start_server()

    for {opcode, payload, answer} <- [
          {1, "", "pass"},
          {1, "a", "fail"},
          {2, "", "fail"},
          {8, "", "fail"}
        ] do
      {_response, client} = open!(server, "/empty-message")
      client = Client.send_frame(client, opcode, payload)

      if opcode == 8 do
        # The answer to the close frame, then an error of the handler: it
        # sends after the close frame.
        assert {{:close, <<1000::16>>}, client} = Client.read_message(client)
        ended(client)
      else
        assert {{:text, ^answer}, client} = Client.read_message(client)
        close(client)
      end
    end
  end

  test "/handshake_no_extensions accepts no extension" do
    server = start_server()

    {response, client} =
      open!(server, "/handshake_no_extensions", [
        {"Sec-WebSocket-Extensions", "permessage-deflate"}
      ])

    assert Client.header(response, "sec-websocket-extensions") == nil
    close(client)
  end

  test "/handshake_no_protocol chooses no protocol" do
    server = start_server()

    {response, client} =
      open!(server, "/handshake_no_protocol", [{"Sec-WebSocket-Protocol", "foobar"}])

    assert Client.header(response, "sec-websocket-protocol") == nil
    close(client)
  end

  test "/handshake_protocol chooses the protocol foobar" do
    server = start_server()

    for requested <- ["foobar", "a"] do
      {response, client} =
        open!(server, "/handshake_protocol", [{"Sec-WebSocket-Protocol", requested}])

      assert Client.header(response, "sec-websocket-protocol") == "foobar"
      close(client)
    end

    assert {%{status: 400}, _client} = Client.open(server, "/handshake_protocol")
  end

  test "/handshake_sleep_2 answers after 2 seconds" do
    server = start_server()
    start = System.monotonic_time(:millisecond)
    {_response, client} = open!(server, "/handshake_sleep_2")
    assert milliseconds(start) >= 2000
    close(client)
  end

  test "/invalid writes a line that is not a status line before the response" do
    server = start_server()
    client = Client.connect(server)
    client = Client.request(client, "GET /invalid HTTP/1.1", Client.headers(server))

    assert {"FOO BAR BAZ\r\n\r\n", client} = Client.read(client, 15)
    assert {%{status: 101}, client} = Client.read_head(client)
    close(client)
  end

  test "/origin sends the header Origin" do
    server = start_server()
    {_response, client} = open!(server, "/origin", @origin)
    assert {{:text, "http://web-platform.test:8000"}, client} = Client.read_message(client)
    close(client)

    {_response, client} = open!(server, "/origin")
    ended(client)
  end

  test "/passive-close-abort ends the connection after the close frame of the client" do
    server = start_server()
    {_response, client} = open!(server, "/passive-close-abort")

    client
    |> Client.send_text("a")
    |> Client.send_close(1000)
    |> ended()
  end

  test "/protocol chooses and sends the value of the header" do
    server = start_server()
    {response, client} = open!(server, "/protocol", [{"Sec-WebSocket-Protocol", "foobar"}])
    assert Client.header(response, "sec-websocket-protocol") == "foobar"
    assert {{:text, "foobar"}, client} = Client.read_message(client)
    close(client)

    {response, client} = open!(server, "/protocol")
    assert Client.header(response, "sec-websocket-protocol") == nil
    ended(client)
  end

  test "/protocol_array chooses and sends the first protocol" do
    server = start_server()
    {response, client} = open!(server, "/protocol_array", [{"Sec-WebSocket-Protocol", "a,b"}])
    assert Client.header(response, "sec-websocket-protocol") == "a"
    assert {{:text, "a"}, client} = Client.read_message(client)
    close(client)

    {_response, client} = open!(server, "/protocol_array")
    assert {{:text, ""}, client} = Client.read_message(client)
    close(client)
  end

  test "/receive-backpressure waits 2 seconds, then receives one message" do
    server = start_server()
    # The handler starts its wait after it sends the response: a time from
    # the end of the handshake can be less than the wait. Thus the time
    # starts before the request.
    start = System.monotonic_time(:millisecond)

    {response, client} =
      open!(server, "/receive-backpressure", [{"Sec-WebSocket-Extensions", "permessage-deflate"}])

    assert Client.header(response, "sec-websocket-extensions") == nil

    # The connection is a request in progress of the server while the
    # handler sleeps.
    [pid] = connections(server)

    Client.wait_until(fn ->
      Process.info(pid, :current_function) == {:current_function, {Process, :sleep, 1}}
    end)

    refute Server.idle?(server)

    client = Client.send_text(client, "a")
    assert {{:close, <<1000::16>>}, client} = Client.read_message(client)
    assert milliseconds(start) >= 2000
    assert Server.idle?(server)
    client |> Client.send_close(1000) |> ended()
  end

  test "/receive-many-with-backpressure sends the length of each message" do
    server = start_server()
    # The first wait of the handler starts after the response: the time
    # starts before the request, see the test of `/receive-backpressure`.
    start = System.monotonic_time(:millisecond)

    {response, client} =
      open!(server, "/receive-many-with-backpressure", [
        {"Sec-WebSocket-Extensions", "permessage-deflate"}
      ])

    assert Client.header(response, "sec-websocket-extensions") == nil
    client = client |> Client.send_text("héllo") |> Client.send_binary("héllo")
    assert {{:text, "5"}, client} = Client.read_message(client)
    assert {{:text, "6"}, client} = Client.read_message(client)
    assert milliseconds(start) >= 200
    client_close(client, 1000, "", <<1000::16>>)
  end

  test "/referrer sends the header Referer" do
    server = start_server()
    {_response, client} = open!(server, "/referrer", [{"Referer", "http://web-platform.test/a"}])
    assert {{:text, "http://web-platform.test/a"}, client} = Client.read_message(client)
    close(client)

    {_response, client} = open!(server, "/referrer")
    assert {{:text, "MISSING AS PER FETCH"}, client} = Client.read_message(client)
    close(client)
  end

  test "/remote-close closes with the code and the reason of the query" do
    server = start_server()

    for {query, body} <- [
          {"?code=1000", <<1000::16>>},
          {"", ""},
          {"?code=", ""},
          {"?reason=a", ""},
          {"?code=4000&reason=robot", <<4000::16, "robot">>},
          {"?code=+4000&reason=%E2%9C%94+a&reason=b", <<4000::16, "✔ a">>},
          {"?code=1000&reason=%FF", <<1000::16, 0xEF, 0xBF, 0xBD>>},
          {"?code=5000", <<1011::16>>},
          {"?code=1005", <<1011::16>>},
          {"?code=1000&reason=" <> String.duplicate("a", 124), <<1011::16>>}
        ] do
      {_response, client} = open!(server, "/remote-close" <> query)
      close(client, body)
    end

    # The codes 1001 and 1002 do not wait for the close frame of the client.
    {_response, client} = open!(server, "/remote-close?code=1001")
    assert {{:close, <<1001::16>>}, client} = Client.read_message(client)
    ended(client)

    {_response, client} = open!(server, "/remote-close?code=x")
    ended(client)
  end

  test "/remote-close with abrupt sends a ping, then ends the connection" do
    server = start_server()
    {_response, client} = open!(server, "/remote-close?abrupt=1")
    assert {{:ping, "ping"}, client} = Client.read_message(client)
    ended(client)
  end

  test "/send-backpressure sends an empty message, 16 messages of 1 MiB, and the time" do
    server = start_server()

    {response, client} =
      open!(server, "/send-backpressure", [{"Sec-WebSocket-Extensions", "permessage-deflate"}])

    assert Client.header(response, "sec-websocket-extensions") == nil
    assert {{:binary, ""}, client} = Client.read_message(client)
    large = :binary.copy(" ", 1024 * 1024)

    client =
      Enum.reduce(1..16, client, fn _index, acc ->
        assert {{:binary, ^large}, acc} = Client.read_message(acc)
        acc
      end)

    assert {{:text, seconds}, client} = Client.read_message(client)
    assert {value, ""} = Float.parse(seconds)
    assert value >= 0
    close(client)
  end

  test "/simple_handshake writes its own response and a close frame, and ends after the close frame of the client" do
    server = start_server()
    {response, client} = Client.open(server, "/simple_handshake", @origin)

    assert response.status_line == "HTTP/1.1 101 Switching Protocols:"

    assert response.headers == [
             {"connection", "Upgrade"},
             {"upgrade", "WebSocket"},
             {"set-cookie", "ws_test=test"},
             {"sec-websocket-origin", "http://web-platform.test:8000"},
             {"sec-websocket-accept", WebSocket.compute_accept(response.key)}
           ]

    assert {{:close, <<1001::16, "PASS">>}, client} = Client.read_message(client)
    client |> Client.send_close(1001, "PASS") |> ended()

    # The handler reads fewer bytes when the client ends the connection.
    {_response, client} = Client.open(server, "/simple_handshake", @origin)
    :ok = :gen_tcp.shutdown(client.socket, :write)
    assert {{:close, <<1001::16, "PASS">>}, client} = Client.read_message(client)
    ended(client)

    {response, client} = Client.open(server, "/simple_handshake")
    assert response.status_line == "HTTP/1.0 403 Forbidden"
    assert Client.read_all(client) =~ "<p>Error code: 403</p>"
  end

  test "/sleep_10_v13 answers after 10 seconds, then sends back each text until Goodbye" do
    server = start_server()
    start = System.monotonic_time(:millisecond)

    # Three connections wait at the same time.
    [first, second, third] =
      for _index <- 1..3 do
        server
        |> Client.connect()
        |> Client.request("GET /sleep_10_v13 HTTP/1.1", Client.headers(server))
      end

    [first, second, third] =
      for client <- [first, second, third] do
        assert {%{status: 101}, client} = Client.read_head(client)
        client
      end

    assert milliseconds(start) >= 10_000

    first = Client.send_text(first, "a")
    assert {{:text, "a"}, first} = Client.read_message(first)
    first |> Client.send_text("Goodbye") |> close()

    # A binary message, and the end of the messages, are errors of Python.
    second |> Client.send_binary("b") |> ended()
    client_close(third, 1000, "", <<1000::16>>)
  end

  test "/wrong_accept_key writes a response with a wrong accept key before the response of the server" do
    server = start_server()
    {response, client} = Client.open(server, "/wrong_accept_key", @origin)

    assert response.status_line == "HTTP/1.1 101 Switching Protocols:"
    assert Client.header(response, "sec-websocket-accept") == "thisisawrongacceptkey"
    assert Client.header(response, "sec-websocket-origin") == "http://web-platform.test:8000"

    assert {%{status_line: "HTTP/1.1 101 Switching Protocols"}, client} = Client.read_head(client)
    assert {{:text, "test"}, client} = Client.read_message(client)
    close(client)

    assert {%{status: 403}, _client} = Client.open(server, "/wrong_accept_key")
  end
end
