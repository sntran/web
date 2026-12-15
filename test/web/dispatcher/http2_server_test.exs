defmodule Web.Dispatcher.HTTP.HTTP2ServerTest do
  # The connection of HTTP/2 of the HTTP client with a server of HTTP/2:
  # Bandit, with TLS (the protocol `h2` of ALPN) and with no TLS (prior
  # knowledge). The test process owns the socket, and gives each message
  # of the socket to the connection.
  use ExUnit.Case, async: true

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Socket.Transport
  alias Web.Test.BanditServer

  @ssl_directory Path.expand("../../support/ssl", __DIR__)

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    def call(conn, options) do
      {:ok, body, conn} = read_body(conn, length: 100_000_000)
      route(conn.request_path, conn, body, options)
    end

    defp route("/version", conn, _body, _options),
      do: send_resp(conn, 200, Atom.to_string(get_http_protocol(conn)))

    defp route("/size", conn, body, _options), do: send_resp(conn, 200, "#{byte_size(body)}")
    defp route("/echo", conn, body, _options), do: send_resp(conn, 200, body)

    defp route("/big", conn, _body, _options),
      do: send_resp(conn, 200, :binary.copy("x", 12_000_000))

    defp route("/empty", conn, _body, _options), do: send_resp(conn, 204, "")
    defp route("/not-modified", conn, _body, _options), do: send_resp(conn, 304, "")

    defp route("/fields", conn, _body, _options) do
      text = "#{conn.host}|#{conn.scheme}|" <> Enum.join(get_req_header(conn, "x-test"), ",")
      conn |> put_resp_header("x-answer", "yes") |> send_resp(200, text)
    end

    defp route("/path/" <> name, conn, _body, _options), do: send_resp(conn, 200, name)

    # The handler waits until the test releases it. The test gets the error
    # of a response that the server cannot send.
    defp route("/hold", conn, _body, options) do
      test = Keyword.fetch!(options, :test)
      send(test, {:held, self()})

      receive do
        :release -> :ok
      end

      try do
        send_resp(conn, 200, "held")
      rescue
        error ->
          send(test, {:refused, error.__struct__})
          reraise error, __STACKTRACE__
      end
    end
  end

  defp start_server(scheme, options \\ []) do
    tls =
      if scheme == :https do
        [
          certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
          keyfile: Path.join(@ssl_directory, "test_server_key.pem")
        ]
      else
        []
      end

    options =
      [plug: {Server, test: self()}, scheme: scheme, port: 0, startup_log: false] ++
        tls ++ options

    {:ok, server} = start_supervised({BanditServer, options}, id: make_ref())
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    port
  end

  # A connection in the active mode. With TLS, ALPN selects HTTP/2. With
  # no TLS, the client starts HTTP/2 at once (RFC 9113, section 3.3).
  defp connect(scheme, port) do
    options =
      if scheme == :https do
        tls_options = [cacertfile: Path.join(@ssl_directory, "test_ca.pem")]
        [tls: true, host: "localhost", alpn: ["h2"], tls_options: tls_options]
      else
        []
      end

    {:ok, socket, _times} = Transport.connect("localhost", port, options)
    if scheme == :https, do: assert(Transport.alpn(socket) == "h2")
    {:ok, conn} = HTTP2.initiate(scheme, socket, "localhost", port, [])
    conn
  end

  # Gives the messages of the socket to the connection until `done?` is
  # true for the events.
  defp run(conn, done?, events \\ []) do
    if done?.(events) do
      {conn, events}
    else
      receive do
        {tag, _socket, _data} = message when tag in [:tcp, :ssl] ->
          assert {:ok, conn, more} = HTTP2.stream(conn, message)
          run(conn, done?, events ++ more)
      after
        5_000 -> flunk("the server sent no message: #{inspect(events, limit: 20)}")
      end
    end
  end

  # The responses of the requests: the status, the header fields, and the
  # body of each one.
  defp responses(conn, refs) do
    {conn, events} = run(conn, fn events -> Enum.all?(refs, &({:done, &1} in events)) end)

    responses =
      for ref <- refs do
        [status] = for {:status, ^ref, status} <- events, do: status
        [headers] = for {:headers, ^ref, headers} <- events, do: headers
        body = for({:data, ^ref, data} <- events, do: data) |> IO.iodata_to_binary()
        {status, headers, body}
      end

    {conn, responses}
  end

  defp response(conn, ref) do
    {conn, [response]} = responses(conn, [ref])
    {conn, response}
  end

  # Sends a request body from a stream in the windows of flow control, as
  # the HTTP client does: a part that is larger than a window waits for a
  # WINDOW_UPDATE frame of the server.
  defp upload(conn, ref, "") do
    {:ok, conn} = HTTP2.stream_request_body(conn, ref, :eof)
    conn
  end

  defp upload(conn, ref, data) do
    window =
      Enum.min([
        byte_size(data),
        HTTP2.get_window_size(conn, :connection),
        HTTP2.get_window_size(conn, {:request, ref})
      ])

    if window == 0 do
      receive do
        {tag, _socket, _data} = message when tag in [:tcp, :ssl] ->
          assert {:ok, conn, []} = HTTP2.stream(conn, message)
          upload(conn, ref, data)
      after
        5_000 -> flunk("the server sent no WINDOW_UPDATE frame")
      end
    else
      {now, rest} = :erlang.split_binary(data, window)
      {:ok, conn} = HTTP2.stream_request_body(conn, ref, now)
      upload(conn, ref, rest)
    end
  end

  for scheme <- [:https, :http] do
    name = if scheme == :https, do: "TLS and ALPN", else: "no TLS and prior knowledge"

    describe "a server of HTTP/2 with #{name}" do
      setup do
        scheme = unquote(scheme)
        port = start_server(scheme)
        %{scheme: scheme, port: port, conn: connect(scheme, port)}
      end

      test "answers a request", %{conn: conn} do
        {:ok, conn, ref} = HTTP2.request(conn, "GET", "/version", [], nil)
        {conn, {status, headers, body}} = response(conn, ref)
        assert {status, body} == {200, "HTTP/2"}
        assert {"content-length", "6"} in headers
        assert conn.state == :open
        assert HTTP2.open_request_count(conn) == 0
        assert {:ok, _conn} = HTTP2.close(conn)
      end

      test "gets the fields of a request", %{conn: conn, scheme: scheme} do
        headers = [{"X-Test", "one"}, {"x-test", "two"}, {"Connection", "keep-alive"}]
        {:ok, conn, ref} = HTTP2.request(conn, "GET", "/fields", headers, nil)
        {conn, {200, headers, body}} = response(conn, ref)
        assert body == "localhost|#{scheme}|one,two"
        assert {"x-answer", "yes"} in headers

        # The header `host` of the caller is the authority of the request.
        {:ok, conn, ref} = HTTP2.request(conn, "GET", "/fields", [{"host", "other.example"}], nil)
        {_conn, {200, _headers, body}} = response(conn, ref)
        assert body == "other.example|#{scheme}|"
      end

      test "gets a request body from memory", %{conn: conn} do
        body = :binary.copy("b", 50_000)
        {:ok, conn, ref} = HTTP2.request(conn, "POST", "/echo", [], body)
        {_conn, {200, _headers, echo}} = response(conn, ref)
        assert echo == body
      end

      test "gets a request body from a stream that is larger than the windows", %{conn: conn} do
        # The settings of the server came: its window for a stream is known.
        {:ok, conn, []} = wait_for_settings(conn)
        body = :crypto.strong_rand_bytes(300_000)
        assert byte_size(body) > HTTP2.get_window_size(conn, :connection)

        {:ok, conn, ref} = HTTP2.request(conn, "POST", "/echo", [], :stream)
        conn = upload(conn, ref, body)
        {_conn, {200, _headers, echo}} = response(conn, ref)
        assert echo == body
      end

      test "sends a body that is larger than the windows of the client", %{conn: conn} do
        {:ok, conn, ref} = HTTP2.request(conn, "GET", "/big", [], nil)
        {conn, {200, _headers, body}} = response(conn, ref)
        # The body is larger than the window of a stream (4 MiB), and
        # larger than the half of the window of the connection (8 MiB): the
        # server got its windows back.
        assert byte_size(body) == 12_000_000
        assert body == :binary.copy("x", 12_000_000)
        assert conn.receive_window > 8_388_608
      end

      test "answers 50 requests on one connection", %{conn: conn} do
        {conn, refs} =
          Enum.reduce(1..50, {conn, []}, fn index, {conn, refs} ->
            {:ok, conn, ref} = HTTP2.request(conn, "GET", "/path/#{index}", [], nil)
            {conn, refs ++ [ref]}
          end)

        {conn, responses} = responses(conn, refs)
        assert for({200, _headers, body} <- responses, do: body) == Enum.map(1..50, &"#{&1}")
        assert HTTP2.open_request_count(conn) == 0
      end

      test "answers a request with no body in the response", %{conn: conn} do
        {:ok, conn, ref} = HTTP2.request(conn, "HEAD", "/version", [], nil)
        {conn, {200, headers, ""}} = response(conn, ref)
        assert {"content-length", "6"} in headers

        {:ok, conn, ref} = HTTP2.request(conn, "GET", "/empty", [], nil)
        {conn, {204, _headers, ""}} = response(conn, ref)

        {:ok, conn, ref} = HTTP2.request(conn, "GET", "/not-modified", [], nil)
        {_conn, {304, _headers, ""}} = response(conn, ref)
      end

      test "stops a request that the client cancels, and continues", %{conn: conn} do
        {:ok, conn, held} = HTTP2.request(conn, "GET", "/hold", [], nil)
        assert_receive {:held, handler}, 5_000
        monitor = Process.monitor(handler)
        assert {:ok, conn} = HTTP2.cancel_request(conn, held)
        assert HTTP2.open_request_count(conn) == 0

        {:ok, conn, ref} = HTTP2.request(conn, "GET", "/version", [], nil)
        {conn, {200, _headers, "HTTP/2"}} = response(conn, ref)

        # The server got the RST_STREAM frame: the handler cannot send its
        # response, and stops. The client gets no frame for the stream.
        send(handler, :release)
        assert_receive {:refused, Bandit.TransportError}, 5_000
        assert_receive {:DOWN, ^monitor, :process, ^handler, _reason}, 5_000
        {:ok, conn, ping} = HTTP2.ping(conn, "12345678")
        {_conn, events} = run(conn, &({:pong, ping} in &1))
        assert events == [{:pong, ping}]
      end

      test "answers a PING frame", %{conn: conn} do
        {:ok, conn, ref} = HTTP2.ping(conn, "12345678")
        {_conn, events} = run(conn, &({:pong, ref} in &1))
        assert events == [{:pong, ref}]
      end
    end
  end

  # The first message of the server has its SETTINGS frame.
  defp wait_for_settings(%{state: :open} = conn), do: {:ok, conn, []}

  defp wait_for_settings(conn) do
    receive do
      {tag, _socket, _data} = message when tag in [:tcp, :ssl] ->
        with {:ok, conn, []} <- HTTP2.stream(conn, message), do: wait_for_settings(conn)
    after
      5_000 -> flunk("the server sent no SETTINGS frame")
    end
  end

  describe "a server of HTTP/2 that closes the connection" do
    test "sends a GOAWAY frame, and the connection takes no new request" do
      # Bandit writes no line in the log for the request that it refuses.
      options = [http_2_options: [max_requests: 1], http_options: [log_protocol_errors: false]]
      port = start_server(:http, options)
      conn = connect(:http, port)
      {:ok, conn, ref} = HTTP2.request(conn, "GET", "/version", [], nil)
      {conn, {200, _headers, "HTTP/2"}} = response(conn, ref)

      # Bandit refuses the second request with a GOAWAY frame.
      {:ok, conn, ref} = HTTP2.request(conn, "GET", "/version", [], nil)
      result = go_away(conn)

      assert {:error, conn, {:http2, {:server_closed_connection, :refused_stream, _debug}},
              events} = result

      assert events == [{:error, ref, {:http2, :unprocessed}}]
      refute HTTP2.open?(conn)

      assert {:error, _conn, {:http2, :closed_for_writing}} =
               HTTP2.request(conn, "GET", "/", [], nil)
    end
  end

  # Reads the messages of the socket until the result has more than an
  # empty list of events.
  defp go_away(conn) do
    receive do
      {tag, _socket, _data} = message when tag in [:tcp, :ssl] ->
        with {:ok, conn, []} <- HTTP2.stream(conn, message), do: go_away(conn)
    after
      5_000 -> flunk("the server sent no GOAWAY frame")
    end
  end
end
