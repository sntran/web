defmodule Web.Dispatcher.HTTP.HTTP2TunnelTest do
  # The extended CONNECT of RFC 8441 on the connection of HTTP/2 of the
  # HTTP client: `HTTP2.tunnel/4`. The test process is the server: it gives
  # the bytes of its frames to the connection as messages of the socket,
  # and it reads the frames of the client from the other end of the socket.
  use ExUnit.Case, async: true

  alias Web.Dispatcher.HTTP
  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Socket.Transport

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port}
  end

  # A connection in the passive mode, and the socket of the server. The
  # server read the preface and the first frames of the client.
  defp open(context, options \\ []) do
    {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
    {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
    options = Keyword.merge([mode: :passive], options)
    {:ok, conn} = HTTP2.initiate(:http, socket, "localhost", context.port, options)
    assert :gen_tcp.recv(server, 24, 1_000) == {:ok, @preface}
    assert [{:settings, _settings}, {:window_update, 0, _increment}] = sent(server, 2)
    {conn, server}
  end

  # A connection after the SETTINGS frame of the server, with the extended
  # CONNECT, and after the acknowledgement of the SETTINGS frame of the
  # client.
  defp ready(context, settings \\ [enable_connect_protocol: true], options \\ []) do
    {conn, server} = open(context, options)
    assert {:ok, conn, []} = push(conn, [{:settings, settings}, :settings_ack])
    assert sent(server, 1) == [:settings_ack]
    {conn, server}
  end

  defp push(conn, frames) do
    bytes = frames |> Enum.map(&Frame.encode/1) |> IO.iodata_to_binary()
    HTTP2.stream(conn, {:tcp, conn.socket, bytes})
  end

  defp sent(server, count) do
    for _index <- 1..count//1 do
      {:ok, <<length::24, _rest::binary>> = header} = :gen_tcp.recv(server, 9, 1_000)
      {:ok, payload} = if length == 0, do: {:ok, ""}, else: :gen_tcp.recv(server, length, 1_000)
      {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
      frame
    end
  end

  # The client sent no frame: the next frame that the server reads is the
  # PING of this check.
  defp sent_nothing(conn, server) do
    assert {:ok, conn, _ref} = HTTP2.ping(conn, "the mark")
    assert sent(server, 1) == [{:ping, false, "the mark"}]
    conn
  end

  defp block(fields) do
    {block, encoder} = HPACK.encode(fields, Process.get(:encoder) || HPACK.encoder())
    Process.put(:encoder, encoder)
    IO.iodata_to_binary(block)
  end

  defp fields(block) do
    decoder = Process.get(:decoder) || HPACK.decoder()
    {:ok, fields, decoder} = HPACK.decode(IO.iodata_to_binary(block), decoder)
    Process.put(:decoder, decoder)
    fields
  end

  defp head(id, fields, end_stream? \\ false),
    do: {:headers, id, block(fields), end_stream?, true, nil, nil}

  defp status(id, status, end_stream? \\ false),
    do: head(id, [{":status", Integer.to_string(status)}], end_stream?)

  # A tunnel, and the fields of its HEADERS frame. The frame has no
  # END_STREAM flag.
  defp tunnel(conn, server, target \\ "/chat", headers \\ []) do
    assert {:ok, conn, ref} = HTTP2.tunnel(conn, "websocket", target, headers)
    assert [{:headers, id, block, false, true, nil, nil}] = sent(server, 1)
    {conn, ref, id, fields(block)}
  end

  # A tunnel that the server opened with the status 200.
  defp opened(conn, server) do
    {conn, ref, id, _fields} = tunnel(conn, server)

    assert {:ok, conn, [{:status, ^ref, 200}, {:headers, ^ref, []}]} =
             push(conn, [status(id, 200)])

    {conn, ref, id}
  end

  defp connection_error(conn, frames, server, code) do
    assert {:error, conn, {:http2, {^code, text}}, _events} = push(conn, frames)
    assert [{:goaway, 0, ^code, ^text}] = sent(server, 1)
    assert conn.state == :closed
    text
  end

  defp stream_error(conn, frames, server, ref, id, code) do
    assert {:ok, conn, events} = push(conn, frames)
    assert {:error, ^ref, {:http2, {^code, text}}} = List.last(events)
    assert sent(server, 1) == [{:rst_stream, id, code}]
    assert HTTP2.open_request_count(conn) == 0
    {conn, text}
  end

  describe "the setting SETTINGS_ENABLE_CONNECT_PROTOCOL (RFC 8441, section 3)" do
    test "is unknown before the first SETTINGS frame of the server", context do
      {conn, server} = open(context)
      assert HTTP2.extended_connect(conn) == nil
      assert {:ok, conn, []} = push(conn, [{:settings, []}])
      assert sent(server, 1) == [:settings_ack]
      assert HTTP2.extended_connect(conn) == false
    end

    test "with the value 1 permits the extended CONNECT", context do
      {conn, _server} = ready(context)
      assert HTTP2.extended_connect(conn) == true
    end

    test "can change from 0 to 1", context do
      {conn, server} = ready(context, enable_connect_protocol: false)
      assert HTTP2.extended_connect(conn) == false
      assert {:ok, conn, []} = push(conn, [{:settings, [enable_connect_protocol: true]}])
      assert sent(server, 1) == [:settings_ack]
      assert HTTP2.extended_connect(conn) == true
    end

    test "with the value 0 after the value 1 is a connection error", context do
      {conn, server} = ready(context)
      frames = [{:settings, [enable_connect_protocol: false]}]
      text = connection_error(conn, frames, server, :protocol_error)
      assert text == "the server sent SETTINGS_ENABLE_CONNECT_PROTOCOL of 0 after the value 1"
    end

    test "with a value that is not 0 or 1 is a connection error", context do
      {conn, server} = open(context)
      connection_error(conn, [{:settings, [{0x8, 2}]}], server, :protocol_error)
    end

    test "with the value 1 two times has no effect", context do
      {conn, server} = ready(context)
      assert {:ok, conn, []} = push(conn, [{:settings, [enable_connect_protocol: true]}])
      assert sent(server, 1) == [:settings_ack]
      assert HTTP2.extended_connect(conn) == true
    end
  end

  describe "the extended CONNECT (RFC 8441, section 4)" do
    test "sends the pseudo-header fields and the fields of the caller", context do
      {conn, server} = ready(context)
      headers = [{"Sec-WebSocket-Version", "13"}, {"connection", "upgrade"}, {"upgrade", "x"}]
      {conn, _ref, 1, fields} = tunnel(conn, server, "/chat?room=1", headers)

      assert fields == [
               {":method", "CONNECT"},
               {":protocol", "websocket"},
               {":scheme", "http"},
               {":authority", "localhost:#{context.port}"},
               {":path", "/chat?room=1"},
               {"user-agent", HTTP.user_agent()},
               {"sec-websocket-version", "13"}
             ]

      assert HTTP2.open_request_count(conn) == 1
    end

    test "takes the authority from the field host, and keeps a user agent", context do
      {conn, server} = ready(context)
      headers = [{"host", "example.com"}, {"user-agent", "mine"}]
      {_conn, _ref, 1, fields} = tunnel(conn, server, "/", headers)
      assert {":authority", "example.com"} in fields
      assert {"user-agent", "mine"} in fields
      refute List.keymember?(fields, "host", 0)
    end

    test "is an error when the server did not send the value 1", context do
      for settings <- [[], [enable_connect_protocol: false]] do
        {conn, server} = ready(context, settings)
        error = {:http2, :no_extended_connect}
        assert HTTP2.tunnel(conn, "websocket", "/", []) == {:error, conn, error}
        sent_nothing(conn, server)
      end
    end

    test "is an error before the first SETTINGS frame of the server", context do
      {conn, server} = open(context)
      error = {:http2, :no_extended_connect}
      assert HTTP2.tunnel(conn, "websocket", "/", []) == {:error, conn, error}
      sent_nothing(conn, server)
    end

    test "is an error with a protocol that is not a token", context do
      {conn, server} = ready(context)

      for protocol <- ["", "web socket", "chat/1"] do
        error = {:http2, {:invalid_protocol, protocol}}
        assert HTTP2.tunnel(conn, protocol, "/", []) == {:error, conn, error}
      end

      error = {:http2, {:invalid_request_target, "/a b"}}
      assert HTTP2.tunnel(conn, "websocket", "/a b", []) == {:error, conn, error}
      error = {:http2, {:invalid_header_name, "a b"}}
      assert HTTP2.tunnel(conn, "websocket", "/", [{"a b", "1"}]) == {:error, conn, error}
      sent_nothing(conn, server)
    end

    test "is an error above the limit of the streams of the server", context do
      {conn, server} = ready(context, enable_connect_protocol: true, max_concurrent_streams: 1)
      {conn, _ref, 1, _fields} = tunnel(conn, server)
      error = {:http2, :too_many_concurrent_requests}
      assert HTTP2.tunnel(conn, "websocket", "/", []) == {:error, conn, error}
    end

    test "is an error above the limit of the header list of the server", context do
      {conn, server} = ready(context, enable_connect_protocol: true, max_header_list_size: 100)
      headers = [{"x", String.duplicate("v", 100)}]

      assert {:error, ^conn, {:http2, {:max_header_list_size_exceeded, _size, 100}}} =
               HTTP2.tunnel(conn, "websocket", "/", headers)

      sent_nothing(conn, server)
    end

    test "is an error after a GOAWAY frame, and after the close", context do
      {conn, _server} = ready(context)
      assert {:ok, conn, []} = push(conn, [{:goaway, 0, :no_error, ""}])
      error = {:http2, :closed_for_writing}
      assert HTTP2.tunnel(conn, "websocket", "/", []) == {:error, conn, error}

      {:ok, conn} = HTTP2.close(conn)
      assert HTTP2.tunnel(conn, "websocket", "/", []) == {:error, conn, {:http2, :closed}}
    end

    test "closes the connection when the socket fails", context do
      {conn, _server} = ready(context)
      :ok = :gen_tcp.close(conn.socket)
      assert {:error, conn, _reason} = HTTP2.tunnel(conn, "websocket", "/", [])
      assert conn.state == :closed
    end
  end

  describe "the response to the extended CONNECT (RFC 8441, section 5)" do
    test "with a 2xx status opens the tunnel, with data in the two directions", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = tunnel(conn, server)

      # The client ignores `content-length` in a 2xx response to CONNECT.
      frames = [
        head(1, [{":status", "200"}, {"content-length", "1"}]),
        {:data, 1, "abc", false, nil}
      ]

      assert {:ok, conn, events} = push(conn, frames)

      assert events == [
               {:status, ref, 200},
               {:headers, ref, [{"content-length", "1"}]},
               {:data, ref, "abc"}
             ]

      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, "hello")
      assert sent(server, 1) == [{:data, 1, "hello", false, nil}]
      assert HTTP2.open_request_count(conn) == 1
    end

    test "with an interim status and then a 2xx status opens the tunnel", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = tunnel(conn, server)
      frames = [status(1, 103), status(1, 200)]

      assert {:ok, _conn, events} = push(conn, frames)

      assert events == [
               {:status, ref, 103},
               {:headers, ref, []},
               {:status, ref, 200},
               {:headers, ref, []}
             ]
    end

    test "with a different status closes the stream, with no body", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = tunnel(conn, server)
      frames = [status(1, 404), {:data, 1, "not found", false, nil}]

      assert {:ok, conn, events} = push(conn, frames)
      assert events == [{:status, ref, 404}, {:headers, ref, []}, {:done, ref}]
      assert sent(server, 1) == [{:rst_stream, 1, :cancel}]
      assert HTTP2.open_request_count(conn) == 0

      # The server ended the stream: the side of the client stops with no
      # error.
      {conn, ref, 3, _fields} = tunnel(conn, server)
      assert {:ok, conn, events} = push(conn, [status(3, 400, true)])
      assert events == [{:status, ref, 400}, {:headers, ref, []}, {:done, ref}]
      assert sent(server, 1) == [{:rst_stream, 3, :no_error}]
      assert HTTP2.open_request_count(conn) == 0
    end

    test "with the status 101 is a stream error", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = tunnel(conn, server)
      stream_error(conn, [status(1, 101)], server, ref, 1, :protocol_error)
    end

    test "is a stream error after a DATA frame", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = tunnel(conn, server)
      frames = [{:data, 1, "early", false, nil}]
      {_conn, text} = stream_error(conn, frames, server, ref, 1, :protocol_error)
      assert text == "a DATA frame came before the header section of the response"
    end
  end

  describe "the tunnel (RFC 9113, section 8.5)" do
    test "ends the side of the server, and the client continues to send", context do
      {conn, server} = ready(context)
      {conn, ref, 1} = opened(conn, server)

      assert {:ok, conn, [{:data, ^ref, "bye"}, {:done, ^ref}]} =
               push(conn, [{:data, 1, "bye", true, nil}])

      assert HTTP2.open_request_count(conn) == 1

      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, "more")
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      assert sent(server, 2) == [{:data, 1, "more", false, nil}, {:data, 1, "", true, nil}]
      assert HTTP2.open_request_count(conn) == 0
    end

    test "with a 2xx status and END_STREAM ends the side of the server", context do
      {conn, server} = ready(context)
      {conn, ref, 1, _fields} = tunnel(conn, server)
      events = [{:status, ref, 200}, {:headers, ref, []}, {:done, ref}]
      assert {:ok, conn, ^events} = push(conn, [status(1, 200, true)])
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      assert sent(server, 1) == [{:data, 1, "", true, nil}]
      assert HTTP2.open_request_count(conn) == 0
    end

    test "ends the side of the client, and the server continues to send", context do
      {conn, server} = ready(context)
      {conn, ref, 1} = opened(conn, server)
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      assert sent(server, 1) == [{:data, 1, "", true, nil}]

      error = {:error, conn, {:http2, :request_is_not_streaming}}
      assert HTTP2.stream_request_body(conn, ref, "late") == error

      assert {:ok, conn, [{:data, ^ref, "a"}]} = push(conn, [{:data, 1, "a", false, nil}])

      assert {:ok, conn, [{:data, ^ref, ""}, {:done, ^ref}]} =
               push(conn, [{:data, 1, "", true, nil}])

      assert HTTP2.open_request_count(conn) == 0
      sent_nothing(conn, server)
    end

    test "has a stream error for a DATA frame after the end of the server", context do
      {conn, server} = ready(context)
      {conn, ref, 1} = opened(conn, server)

      assert {:ok, conn, [{:data, ^ref, ""}, {:done, ^ref}]} =
               push(conn, [{:data, 1, "", true, nil}])

      frames = [{:data, 1, "x", false, nil}]
      {_conn, text} = stream_error(conn, frames, server, ref, 1, :stream_closed)
      assert text == "a DATA frame came after the end of the stream"
    end

    test "has a stream error for a HEADERS frame after the end of the server", context do
      {conn, server} = ready(context)
      {conn, ref, 1} = opened(conn, server)

      assert {:ok, conn, [{:data, ^ref, ""}, {:done, ^ref}]} =
               push(conn, [{:data, 1, "", true, nil}])

      frames = [head(1, [{"x", "1"}], true)]
      {_conn, text} = stream_error(conn, frames, server, ref, 1, :stream_closed)
      assert text == "a HEADERS frame came after the end of the stream"
    end

    test "has a stream error for a HEADERS frame after the response", context do
      {conn, server} = ready(context)
      {conn, ref, 1} = opened(conn, server)
      frames = [head(1, [{"x", "1"}], true)]
      {_conn, text} = stream_error(conn, frames, server, ref, 1, :protocol_error)
      assert text == "a HEADERS frame came after the response of a tunnel"
    end

    test "ends with an error at a RST_STREAM frame, also with NO_ERROR", context do
      {conn, server} = ready(context)
      {conn, ref, 1} = opened(conn, server)
      error = {:http2, {:server_closed_request, :no_error}}
      assert {:ok, conn, [{:error, ^ref, ^error}]} = push(conn, [{:rst_stream, 1, :no_error}])
      assert HTTP2.open_request_count(conn) == 0
      sent_nothing(conn, server)
    end

    test "with the flow by credit gives the window back only for a credit", context do
      {conn, server} = ready(context, [enable_connect_protocol: true], flow: :credit)
      {conn, ref, 1} = opened(conn, server)
      assert {:ok, conn, [{:data, ^ref, "abc"}]} = push(conn, [{:data, 1, "abc", false, nil}])
      conn = sent_nothing(conn, server)
      assert {:ok, conn} = HTTP2.credit(conn, ref, 3)
      assert sent(server, 1) == [{:window_update, 1, 3}]

      # The server ended its side: it sends no more data, and a credit has
      # no effect.
      assert {:ok, conn, [{:data, ^ref, ""}, {:done, ^ref}]} =
               push(conn, [{:data, 1, "", true, nil}])

      assert {:ok, conn} = HTTP2.credit(conn, ref, 3)
      sent_nothing(conn, server)
    end

    test "is open until the two sides ended", context do
      {conn, server} = ready(context, enable_connect_protocol: true, max_concurrent_streams: 1)
      {conn, ref, 1} = opened(conn, server)

      assert {:ok, conn, [{:data, ^ref, ""}, {:done, ^ref}]} =
               push(conn, [{:data, 1, "", true, nil}])

      error = {:http2, :too_many_concurrent_requests}
      assert HTTP2.tunnel(conn, "websocket", "/", []) == {:error, conn, error}
      assert {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
      assert sent(server, 1) == [{:data, 1, "", true, nil}]
      {_conn, _ref, 3, _fields} = tunnel(conn, server)
    end

    test "closes the connection when the socket fails at the end of the client", context do
      {conn, server} = ready(context)
      {conn, ref, 1} = opened(conn, server)

      assert {:ok, conn, [{:data, ^ref, ""}, {:done, ^ref}]} =
               push(conn, [{:data, 1, "", true, nil}])

      :ok = :gen_tcp.close(conn.socket)
      assert {:error, conn, _reason} = HTTP2.stream_request_body(conn, ref, :eof)
      assert conn.state == :closed
    end
  end
end
