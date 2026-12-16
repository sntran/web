defmodule Web.WPT.QuickJS.WebSocketServerTest do
  # The WebSocket ports of the server of WPT (`pywebsocket3` in `wptserve`):
  # the opening handshake, the frames, the close handshake, the extension
  # `permessage-deflate`, and TLS. See `Web.Test.QuickJS.Server.WebSocket`.
  # The handlers are in `Web.WPT.QuickJS.WebSocketHandlersTest`.
  #
  # The client is `Web.Test.QuickJS.Server.WebSocketClient`: it controls
  # each byte. The handler `/echo` sends back each message, and the code
  # and the reason of the close frame of the client.
  use ExUnit.Case, async: true

  alias Web.Test.QuickJS.Server
  alias Web.Test.QuickJS.Server.Certificate
  alias Web.Test.QuickJS.Server.WebSocket
  alias Web.Test.QuickJS.Server.WebSocketClient, as: Client

  defp start_server(options \\ [read: fn _path -> :error end]) do
    server = Server.start(options)
    on_exit(fn -> Server.stop(server) end)
    server
  end

  # The response to a request with the bytes of `head`, and all the bytes
  # until the server closes the connection.
  defp exchange(server, head, kind \\ :ws) do
    client = server |> Client.connect(kind) |> Client.send_raw(head)
    {response, client} = Client.read_head(client)
    Map.put(response, :body, Client.read_all(client))
  end

  defp handshake(server, path, extra) do
    head = [
      "GET #{path} HTTP/1.1\r\n",
      for({name, value} <- Client.headers(server, extra), do: [name, ": ", value, "\r\n"]),
      "\r\n"
    ]

    exchange(server, head)
  end

  # The client reads the close frame of the server, and sends its own close
  # frame. Then the server closes the connection.
  defp close(client, code, reason \\ "") do
    assert {{:close, <<^code::16, ^reason::binary>>}, client} = Client.read_message(client)
    client = Client.send_close(client, code)
    assert Client.read_all(client) == ""
  end

  # The client starts the close handshake with the code 1000.
  defp client_close(client) do
    client = Client.send_close(client, 1000)
    assert {{:close, <<1000::16>>}, client} = Client.read_message(client)
    assert Client.read_all(client) == ""
  end

  # The server sends a close frame and closes the connection: it does not
  # wait for the close frame of the client.
  defp close_now(client, code) do
    assert {{:close, <<^code::16>>}, client} = Client.read_message(client)
    assert Client.read_all(client) == ""
  end

  describe "the ports" do
    test "are in the configuration, and the substitution gives them" do
      server = start_server([])
      [ws] = server.ports["ws"]
      [wss] = server.ports["wss"]
      [https | _rest] = server.ports["https"]

      assert ws != wss
      assert server.ports["h2"] == [https]
      assert server.ports["websocket-h3-https"] == [https]
      assert server.config["ports"]["ws"] == [ws]

      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, hd(server.ports["http"]), [:binary, active: false])

      :ok =
        :gen_tcp.send(
          socket,
          "GET /websockets/constants.sub.js HTTP/1.1\r\nConnection: close\r\n\r\n"
        )

      client = %Client{transport: :gen_tcp, socket: socket}
      body = Client.read_all(client)

      assert body =~ ~s(__PORT = "#{ws}";)
      assert body =~ ~s(__PORT = "#{wss}";)
      assert body =~ ~s(__PORT = "#{https}";)
      assert body =~ ~s(const __SERVER__NAME = "web-platform.test";)
      assert body =~ "'www.not-web-platform.test'"
    end

    test "stop with the server, and the server stops their connections" do
      server = start_server()
      {%{status: 101}, client} = Client.open(server, "/echo")
      {%{status: 101}, tls} = Client.open(server, "/echo", [], :wss)

      Server.stop(server)

      assert Client.read_all(client) == ""
      assert Client.read_all(tls) == ""

      assert {:error, :econnrefused} =
               :gen_tcp.connect({127, 0, 0, 1}, hd(server.ports["ws"]), [])
    end
  end

  describe "the opening handshake" do
    test "gives the accept key of RFC 6455" do
      assert WebSocket.compute_accept("dGhlIHNhbXBsZSBub25jZQ==") ==
               "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    end

    test "answers with the status 101 and the headers of hybi.py" do
      server = start_server()
      {response, client} = Client.open(server, "/echo")

      assert response.status_line == "HTTP/1.1 101 Switching Protocols"

      assert response.headers == [
               {"upgrade", "websocket"},
               {"connection", "Upgrade"},
               {"sec-websocket-accept", WebSocket.compute_accept(response.key)}
             ]

      client = client |> Client.send_text("Hello") |> Client.send_close(1000)
      assert {{:text, "Hello"}, client} = Client.read_message(client)
      assert {{:close, <<1000::16>>}, client} = Client.read_message(client)
      assert Client.read_all(client) == ""
    end

    test "reads the frames that come with the head of the request" do
      server = start_server()
      client = Client.connect(server)

      head = [
        "GET /echo HTTP/1.1\r\n",
        Enum.map(Client.headers(server), fn {n, v} -> [n, ": ", v, "\r\n"] end),
        "\r\n"
      ]

      frame = [<<0x81, 0x85, 1, 2, 3, 4>>, Client.mask("Hello", <<1, 2, 3, 4>>)]
      client = Client.send_raw(client, [head, frame])

      assert {%{status: 101}, client} = Client.read_head(client)
      assert {{:text, "Hello"}, client} = Client.read_message(client)
      client_close(client)
    end

    test "accepts the values of the headers that RFC 6455 allows" do
      server = start_server()

      for extra <- [
            [{"Upgrade", "WebSocket"}],
            [{"Connection", "keep-alive, Upgrade"}],
            [{"connection", "UPGRADE"}],
            [{"Sec-WebSocket-Key", "AAAAAAAAAAAAAAAAAAAAAA=="}]
          ] do
        assert {%{status: 101}, client} = Client.open(server, "/echo?a=b", extra)
        Client.close(client)
      end
    end

    test "refuses a request that is not an opening handshake with the status 400" do
      server = start_server()

      for extra <- [
            [{"Upgrade", nil}],
            [{"Upgrade", "h2c"}],
            [{"Connection", nil}],
            [{"Connection", "keep-alive"}],
            [{"Connection", "Upgrade Upgrade"}],
            [{"Host", nil}],
            [{"Sec-WebSocket-Version", nil}],
            [{"Sec-WebSocket-Version", "13, 8"}],
            [{"Sec-WebSocket-Key", nil}],
            [{"Sec-WebSocket-Key", "AAAAAAAAAAAAAAAAAAAAAA="}],
            [{"Sec-WebSocket-Key", "AAAAAAAAAAAAAAAAAAAAAB=="}],
            [{"Sec-WebSocket-Key", "AAAAAAAAAAAAAAAAAAAAAA==, AAAAAAAAAAAAAAAAAAAAAA=="}],
            [{"Sec-WebSocket-Protocol", "a b"}],
            [{"Sec-WebSocket-Extensions", "permessage-deflate;"}],
            [{"Sec-WebSocket-Extensions", "permessage-deflate; a=\"b"}]
          ] do
        response = handshake(server, "/echo", extra)
        assert response.status_line == "HTTP/1.0 400 Bad Request", inspect(extra)
        assert response.body =~ "<p>Error code: 400</p>"
        assert Client.header(response, "connection") == "close"
        assert Client.header(response, "content-length") == "#{byte_size(response.body)}"
      end
    end

    test "refuses a method that is not GET, and a version that is not HTTP/1.1" do
      server = start_server()

      headers =
        Enum.map(Client.headers(server), fn {name, value} -> [name, ": ", value, "\r\n"] end)

      for {line, status_line} <- [
            {"POST /echo HTTP/1.1", "HTTP/1.0 400 Bad Request"},
            {"GET /echo HTTP/1.0", "HTTP/1.0 400 Bad Request"},
            {"GET /echo HTTP/01.1", "HTTP/1.0 400 Bad Request"},
            {"GET /echo extra HTTP/1.1",
             "HTTP/1.0 400 Bad request syntax ('GET /echo extra HTTP/1.1')"}
          ] do
        response = exchange(server, [line, "\r\n", headers, "\r\n"])
        assert response.status_line == status_line
      end
    end

    test "answers a request line with no valid version with no head, as HTTP/0.9" do
      server = start_server()

      headers =
        Enum.map(Client.headers(server), fn {name, value} -> [name, ": ", value, "\r\n"] end)

      for {line, message} <- [
            {"GET /echo HTTP/2.0",
             "Error code: 505</p>\n        <p>Message: Invalid HTTP version (2.0)."},
            {"GET /echo HTTP/x", "Message: Bad request version ('HTTP/x')."},
            {"GET /echo HTTP/1.1.1", "Message: Bad request version ('HTTP/1.1.1')."},
            {"GET /echo it's", ~s[Message: Bad request version ("it's").]},
            {"GET /echo a\x01\\", "Message: Bad request version ('a\\x01\\\\')."},
            {"GET /echo", "Message: Bad Request."},
            {"GET /x", "Message: File not found."},
            {"HEAD /echo", "Message: Bad HTTP/0.9 request type ('HEAD')."},
            {"/echo", "Message: Bad request syntax ('/echo')."}
          ] do
        client = server |> Client.connect() |> Client.send_raw([line, "\r\n", headers, "\r\n"])
        body = Client.read_all(client)
        assert String.starts_with?(body, "<!DOCTYPE HTML>"), line
        assert body =~ message
      end

      client = server |> Client.connect() |> Client.send_raw(" \r\n\r\n")
      assert Client.read_all(client) == ""
    end

    test "reads the headers as the parser of Python" do
      server = start_server()

      [host | headers] =
        Enum.map(Client.headers(server), fn {name, value} -> [name, ": ", value, "\r\n"] end)

      # A line that is not a header ends the headers.
      response =
        exchange(server, ["GET /echo HTTP/1.1\r\n", host, "No colon\r\n", headers, "\r\n"])

      assert response.status_line == "HTTP/1.0 400 Bad Request"

      # The headers continue after a line with no name, and after a line
      # that starts with "From ". A line that starts with a space continues
      # a value.
      head = [
        "GET /echo HTTP/1.1\r\n",
        " first\r\n",
        ": no name\r\n",
        "From someone\r\n",
        headers,
        "Sec-WebSocket-Protocol: a,\r\n",
        "\techo\r\n",
        host,
        "\r\n"
      ]

      client = server |> Client.connect() |> Client.send_raw(head)
      {response, client} = Client.read_head(client)
      assert response.status == 101
      assert Client.header(response, "sec-websocket-protocol") == "echo"
      client_close(client)
    end

    test "accepts a target with the scheme ws, and its host name and port" do
      server = start_server()

      for target <- ["ws://web-platform.test/echo", "WSS://a:1@b:65535/echo?x#", "ws://h:/echo"] do
        {response, client} = Client.open(server, target)
        assert response.status == 101, target
        Client.close(client)
      end

      for target <- [
            "ws:/echo",
            "ws://:1/echo",
            "ws://h:x/echo",
            "ws://h:65536/echo",
            "ws://h:+1/echo"
          ] do
        assert handshake(server, target, []).status_line == "HTTP/1.0 404 File not found", target
      end

      assert WebSocket.parse_uri("ws://h") == "/"
      assert WebSocket.parse_uri("ws://h/a?b#c") == "/a?b#c"
      assert WebSocket.parse_uri("ws://h/a?#") == "/a"
      assert WebSocket.parse_uri("http://h/a") == "http://h/a"
    end

    test "answers a version that is not 13 with the version of the server" do
      server = start_server()
      response = handshake(server, "/echo", [{"Sec-WebSocket-Version", "8"}])

      assert response.status_line == "HTTP/1.0 400 Bad Request"
      assert Client.header(response, "sec-websocket-version") == "13"
      assert Client.header(response, "content-length") == nil
      assert response.body == ""
    end

    test "gives the error 404 for a path with no handler, and 501 for a method that is not GET" do
      server = start_server()

      for path <- ["/", "/echo/", "/does-not-exist", "/404", "/websockets/handlers/echo_wsh.py"] do
        response = handshake(server, path, [])
        assert response.status_line == "HTTP/1.0 404 File not found"
        assert Client.header(response, "content-type") == "text/html;charset=utf-8"
        assert response.body =~ "<p>Message: File not found.</p>"
      end

      response = exchange(server, "HEAD /x HTTP/1.1\r\n\r\n")
      assert response.status_line == "HTTP/1.0 404 File not found"
      assert response.body == ""

      response = exchange(server, "POST /x HTTP/1.1\r\n\r\n")
      assert response.status_line == "HTTP/1.0 501 Unsupported method ('POST')"
      assert response.body =~ "<p>Message: Unsupported method ('POST').</p>"
    end

    test "refuses a fragment in the path of a handler" do
      server = start_server()

      assert handshake(server, "/echo#a", []).status_line == "HTTP/1.0 400 Bad Request"
      assert {%{status: 101}, client} = Client.open(server, "/echo#")
      Client.close(client)
    end

    test "closes the connection after a head of more than 64 KiB" do
      server = start_server()

      client =
        server
        |> Client.connect()
        |> Client.send_raw(["GET /echo HTTP/1.1\r\nX: ", :binary.copy("a", 70_000)])

      assert Client.read_all(client) == ""
    end
  end

  describe "the subprotocols" do
    test "a handler chooses one of the protocols of the client" do
      server = start_server()
      {response, client} = Client.open(server, "/echo", [{"Sec-WebSocket-Protocol", "a, echo"}])

      assert response.status == 101
      assert Client.header(response, "sec-websocket-protocol") == "echo"
      Client.close(client)
    end

    test "a handler must choose a protocol when the client asks for protocols" do
      server = start_server()
      response = handshake(server, "/echo", [{"Sec-WebSocket-Protocol", "a"}])
      assert response.status_line == "HTTP/1.0 400 Bad Request"
    end

    test "a handler must choose no protocol when the client asks for none" do
      server = start_server()
      response = handshake(server, "/handshake_protocol", [])
      assert response.status_line == "HTTP/1.0 400 Bad Request"
    end

    test "the protocol of a handler must be a token" do
      server = start_server()
      response = handshake(server, "/protocol", [{"Sec-WebSocket-Protocol", "a, b"}])
      assert response.status_line == "HTTP/1.0 400 Bad Request"
    end
  end

  describe "the extension permessage-deflate" do
    test "is accepted with the parameters of extensions.py" do
      server = start_server()

      for {offer, answer} <- [
            {"permessage-deflate", "permessage-deflate"},
            {"permessage-deflate; client_max_window_bits", "permessage-deflate"},
            {"permessage-deflate; server_max_window_bits=10; server_no_context_takeover",
             "permessage-deflate; server_max_window_bits=10; server_no_context_takeover"},
            {"permessage-deflate; server_max_window_bits=\"8\"",
             "permessage-deflate; server_max_window_bits=8"},
            {"x-webkit-deflate-frame, permessage-deflate; a=1, permessage-deflate; server_max_window_bits=15",
             "permessage-deflate; server_max_window_bits=15"},
            {"permessage-deflate; server_max_window_bits=08", nil},
            {"permessage-deflate; server_max_window_bits=16", nil},
            {"permessage-deflate; server_max_window_bits", nil},
            {"permessage-deflate; server_no_context_takeover=1", nil},
            {"permessage-deflate; client_max_window_bits=10", nil},
            {"x-webkit-deflate-frame", nil},
            {"", nil}
          ] do
        {response, client} = Client.open(server, "/echo", [{"Sec-WebSocket-Extensions", offer}])
        assert response.status == 101
        assert Client.header(response, "sec-websocket-extensions") == answer, offer
        Client.close(client)
      end
    end

    test "the parser of the header reads tokens and quoted strings" do
      assert WebSocket.parse_extensions("a; b=1 ,c;d=\"x\\\"y\" ; e") ==
               {:ok, [{"a", [{"b", "1"}]}, {"c", [{"d", "x\"y"}, {"e", nil}]}]}

      assert WebSocket.parse_extensions(",a,,") == {:ok, [{"a", []}]}

      for value <- [",", "a b", "a;", "a; =1", "a; b=", "a; b=\"x", "a; b=\"\x01\""] do
        assert WebSocket.parse_extensions(value) == :error, value
      end
    end

    test "compresses each message of the server, with one window for the connection" do
      server = start_server()

      {response, client} =
        Client.open(server, "/echo", [{"Sec-WebSocket-Extensions", "permessage-deflate"}])

      assert Client.header(response, "sec-websocket-extensions") == "permessage-deflate"

      text = String.duplicate("Hello, World! ", 10)
      client = client |> Client.send_text(text) |> Client.send_text(text)

      assert {%{rsv: 4, opcode: 1, payload: first}, client} = Client.read_frame(client)
      assert {%{rsv: 4, opcode: 1, payload: second}, client} = Client.read_frame(client)
      assert byte_size(first) < byte_size(text)
      # The second message refers to the first in the window.
      assert byte_size(second) < byte_size(first)

      assert {^text, client} = Client.inflate(client, first)
      assert {^text, client} = Client.inflate(client, second)

      client = client |> Client.send_binary(<<0, 1, 2>>) |> Client.send_text("")
      assert {{:binary, <<0, 1, 2>>}, client} = Client.read_message(client)
      assert {{:text, ""}, client} = Client.read_message(client)
      client_close(client)
    end

    test "with server_no_context_takeover, each message has a new window" do
      server = start_server()

      {_response, client} =
        Client.open(server, "/echo", [
          {"Sec-WebSocket-Extensions", "permessage-deflate; server_no_context_takeover"}
        ])

      text = String.duplicate("Hello, World! ", 10)
      client = client |> Client.send_text(text) |> Client.send_text(text)

      assert {%{rsv: 4, payload: first}, client} = Client.read_frame(client)
      assert {%{rsv: 4, payload: ^first}, client} = Client.read_frame(client)
      assert {^text, _client} = Client.inflate(client, first)
    end

    test "with server_max_window_bits=8, the window has 9 bits, as in util.py" do
      server = start_server()

      {response, client} =
        Client.open(server, "/echo", [
          {"Sec-WebSocket-Extensions", "permessage-deflate; server_max_window_bits=8"}
        ])

      assert Client.header(response, "sec-websocket-extensions") ==
               "permessage-deflate; server_max_window_bits=8"

      # With 9 bits, zlib refers back 250 bytes at most: the compressor
      # finds the repeat of `short` (200 bytes), but not the repeat of
      # `long` (600 bytes). Each character of hexadecimal takes 4 bits.
      short = Base.encode16(:crypto.strong_rand_bytes(100))
      long = Base.encode16(:crypto.strong_rand_bytes(300))
      text = short <> short <> long <> long
      client = Client.send_text(client, text)
      assert {%{payload: payload}, client} = Client.read_frame(client)
      assert byte_size(payload) in 650..900
      assert {^text, _client} = Client.inflate(client, payload)
    end

    test "inflates the messages of the client, with one window for the connection" do
      server = start_server()

      {_response, client} =
        Client.open(server, "/echo", [{"Sec-WebSocket-Extensions", "permessage-deflate"}])

      text = String.duplicate("Hello, World! ", 10)
      client = client |> Client.send_compressed(1, text) |> Client.send_compressed(1, text)
      client = Client.send_compressed(client, 2, <<1, 2, 3>>)
      assert {{:text, ^text}, client} = Client.read_message(client)
      assert {{:text, ^text}, client} = Client.read_message(client)
      assert {{:binary, <<1, 2, 3>>}, client} = Client.read_message(client)

      # A compressed message in two fragments: the bit RSV1 is on the first.
      deflater = :zlib.open()
      :ok = :zlib.deflateInit(deflater, :default, :deflated, -15, 8, :default)
      bytes = IO.iodata_to_binary(:zlib.deflate(deflater, "fragments", :sync))
      :zlib.close(deflater)
      <<first::binary-3, second::binary>> = binary_part(bytes, 0, byte_size(bytes) - 4)

      client =
        client
        |> Client.send_frame(1, first, fin: 0, rsv1: 1)
        |> Client.send_frame(0, second)

      assert {{:text, "fragments"}, client} = Client.read_message(client)

      # The bit RSV1 of a control frame is an error.
      client = Client.send_frame(client, 9, "", rsv1: 1)
      close(client, 1003)
    end
  end

  describe "the frames" do
    test "a message has the length in 7, 16, or 64 bits, and the server sends the shortest" do
      server = start_server()
      {_response, client} = Client.open(server, "/echo")

      medium = :binary.copy("m", 200)
      long = :binary.copy(<<7>>, 70_000)

      client =
        client
        |> Client.send_text(medium)
        |> Client.send_binary(long)
        |> Client.send_frame(1, "short", length: :long)
        |> Client.send_frame(1, "", length: :medium)

      assert {<<0x81, 126, 200::16>> <> ^medium, client} = Client.read(client, 204)
      assert {<<0x82, 127, 70_000::64>> <> ^long, client} = Client.read(client, 70_010)
      assert {<<0x81, 5, "short">>, client} = Client.read(client, 7)
      assert {<<0x81, 0>>, client} = Client.read(client, 2)
      client_close(client)
    end

    test "a message can have fragments, with control frames between them" do
      server = start_server()
      {_response, client} = Client.open(server, "/echo")

      client =
        client
        |> Client.send_frame(1, <<"caf", 0xC3>>, fin: 0)
        |> Client.send_frame(9, "ping")
        |> Client.send_frame(0, "", fin: 0)
        |> Client.send_frame(10, "unknown pong")
        |> Client.send_frame(0, <<0xA9, "!">>)
        |> Client.send_frame(2, "", fin: 0)
        |> Client.send_frame(0, <<1>>)

      assert {{:pong, "ping"}, client} = Client.read_message(client)
      assert {{:text, "café!"}, client} = Client.read_message(client)
      assert {{:binary, <<1>>}, client} = Client.read_message(client)
      client_close(client)
    end

    test "a frame with no mask, or with wrong fragments, is a protocol error (1002)" do
      server = start_server()

      for frames <- [
            [{1, "a", mask: false}],
            [{0, "a", []}],
            [{0, "a", fin: 0}],
            [{1, "a", fin: 0}, {1, "b", []}],
            [{1, "a", fin: 0}, {2, "b", fin: 0}],
            [{9, "a", fin: 0}],
            [{9, :binary.copy("a", 126), []}],
            [{8, "a", []}]
          ] do
        {_response, client} = Client.open(server, "/echo")

        client =
          Enum.reduce(frames, client, fn {opcode, payload, options}, acc ->
            Client.send_frame(acc, opcode, payload, options)
          end)

        close_now(client, 1002)
      end
    end

    test "a reserved bit or an unknown opcode is an error (1003)" do
      server = start_server()

      for {opcode, options} <- [{1, rsv: 1}, {1, rsv: 2}, {1, rsv1: 1}, {3, []}, {0xB, []}] do
        {_response, client} = Client.open(server, "/echo")
        client |> Client.send_frame(opcode, "a", options) |> close(1003)
      end
    end

    test "a text that is not UTF-8 is an error (1007)" do
      server = start_server()

      for payload <- [<<0xFF>>, <<0xED, 0xA0, 0x80>>, <<0xC3>>] do
        {_response, client} = Client.open(server, "/echo")
        client |> Client.send_frame(1, payload) |> close(1007)
      end
    end

    test "a ping gets a pong with the same payload" do
      server = start_server()
      {_response, client} = Client.open(server, "/echo")
      client = client |> Client.send_frame(9, "") |> Client.send_frame(9, :binary.copy("p", 125))
      assert {{:pong, ""}, client} = Client.read_message(client)
      assert {{:pong, payload}, client} = Client.read_message(client)
      assert payload == :binary.copy("p", 125)
      client_close(client)
    end
  end

  describe "the close handshake" do
    test "the server answers the close frame of the client" do
      server = start_server()

      for {code, reason, answer} <- [
            {3000, "bye", <<3000::16, "bye">>},
            {nil, "", ""},
            {1000, <<"a", 0xFF>>, <<1000::16, "a", 0xEF, 0xBF, 0xBD>>},
            # The handler gives back a code that the server cannot send.
            {1006, "", <<1011::16>>},
            {999, "", <<1011::16>>}
          ] do
        {_response, client} = Client.open(server, "/echo")
        client = Client.send_close(client, code, reason)
        assert {{:close, ^answer}, client} = Client.read_message(client)
        assert Client.read_all(client) == ""
      end
    end

    test "after the handler, the server sends the code 1000 and waits for the close frame" do
      server = start_server()
      {_response, client} = Client.open(server, "/echo")

      client = Client.send_text(client, "Goodbye")
      assert {{:text, "Goodbye"}, client} = Client.read_message(client)
      assert {{:close, <<1000::16>>}, client} = Client.read_message(client)

      # The server reads the frames of the client until its close frame.
      client = Client.send_frame(client, 9, "wait")
      assert {{:pong, "wait"}, client} = Client.read_message(client)
      client = Client.send_close(client, 1000)
      assert Client.read_all(client) == ""
    end

    test "a message in place of the close frame ends the connection" do
      server = start_server()
      {_response, client} = Client.open(server, "/echo")

      client = Client.send_text(client, "Goodbye")
      assert {{:text, "Goodbye"}, client} = Client.read_message(client)
      assert {{:close, <<1000::16>>}, client} = Client.read_message(client)
      client = Client.send_text(client, "late")
      assert Client.read_all(client) == ""
    end

    test "an error of the handler ends the connection with no close frame" do
      server = start_server()
      {_response, client} = Client.open(server, "/echo_raw")
      client = Client.send_text(client, "text")
      assert Client.read_all(client) == ""
    end
  end

  describe "the port wss" do
    test "has a certificate for each host name of WPT" do
      server = start_server()

      for name <- Server.host_names() do
        client = Client.connect(server, :wss, name)
        assert {:ok, _der} = :ssl.peercert(client.socket)
        Client.close(client)
      end

      {_response, client} = Client.open(server, "/echo", [], :wss)
      client = Client.send_text(client, "secure")
      assert {{:text, "secure"}, client} = Client.read_message(client)
      client_close(client)
    end

    test "a client that does not trust the authority, or that asks for an other name, cannot connect" do
      server = start_server()
      port = hd(server.ports["wss"])
      other = Web.TestCertificates.root("other")

      options = [
        :binary,
        active: false,
        verify: :verify_peer,
        cacerts: [other.cert],
        server_name_indication: ~c"web-platform.test",
        log_level: :none
      ]

      assert {:error, {:tls_alert, {:unknown_ca, _message}}} =
               :ssl.connect({127, 0, 0, 1}, port, options, 10_000)

      options = [:binary, active: false, log_level: :none] ++ Client.tls("example.test")

      assert {:error, {:tls_alert, {:bad_certificate, _message}}} =
               :ssl.connect({127, 0, 0, 1}, port, options, 10_000)

      # The connection of a TCP client with no TLS ends.
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "GET /echo HTTP/1.1\r\n\r\n")
      refute Client.read_all(%Client{transport: :gen_tcp, socket: socket}) =~ "HTTP"
    end

    # The options are a value of the setting `:tls_options` of the library,
    # which replaces the authorities of the system: with them, a run can
    # also download a file of WPT.
    test "the options of a client trust the authority of the port and the authorities of the system" do
      assert [_root | system] = Keyword.fetch!(Certificate.tls_options(), :cacerts)
      assert system != []
      assert system == :public_key.cacerts_get()
    end
  end

  describe "the state of the server" do
    test "the hold of the server holds the opening handshake" do
      server = start_server()
      :ok = Server.hold(server)

      client = Client.connect(server)
      client = Client.request(client, "GET /echo HTTP/1.1", Client.headers(server))

      Client.wait_until(fn -> :ets.match_object(server.stash, {{:held, :_}}) != [] end)
      refute Server.idle?(server)
      assert {:error, :timeout} = :gen_tcp.recv(client.socket, 0, 0)

      :ok = Server.release(server)
      assert {%{status: 101}, client} = Client.read_head(client)

      # The server is idle while it waits for the client.
      client = Client.send_text(client, "a")
      assert {{:text, "a"}, client} = Client.read_message(client)
      assert Server.idle?(server)
      client_close(client)
    end
  end
end
