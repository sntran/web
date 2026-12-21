defmodule Web.Dispatcher.HTTP.HTTP1ConnectionTest do
  # The connection of HTTP/1.1 of the HTTP client, the selection of the
  # protocol, and the options of the socket and of TLS. The test process
  # is the server: it reads and writes the bytes of a socket.
  use ExUnit.Case, async: true

  # The handshakes that fail write notices of `:ssl` to the log.
  @moduletag :capture_log

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Socket.TLS
  alias Web.Socket.Transport

  @ssl_directory Path.expand("../../support/ssl", __DIR__)
  @cacertfile Path.join(@ssl_directory, "test_ca.pem")

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port}
  end

  defp open(context, options \\ []) do
    options = Keyword.merge([hostname: "localhost", protocols: [:http1], mode: :passive], options)
    {:ok, conn} = Conn.connect(:http, {127, 0, 0, 1}, context.port, options)
    {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
    {conn, server}
  end

  # The next message of the socket of a connection in the passive mode.
  defp next(conn) do
    socket = HTTP1.get_socket(conn)
    :ok = :inet.setopts(socket, active: :once)

    receive do
      {tag, ^socket, _data} = message when tag in [:tcp, :tcp_error] ->
        HTTP1.stream(conn, message)

      {:tcp_closed, ^socket} = message ->
        HTTP1.stream(conn, message)
    after
      1_000 -> flunk("no message of the socket")
    end
  end

  # The given number of bytes that the server gets.
  defp bytes(server, size, acc \\ "") do
    if byte_size(acc) >= size do
      acc
    else
      {:ok, data} = :gen_tcp.recv(server, 0, 1_000)
      bytes(server, size, acc <> data)
    end
  end

  # The bytes that the server gets, up to the end of a head.
  defp head(server, acc \\ "") do
    if String.ends_with?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, data} = :gen_tcp.recv(server, 0, 1_000)
      head(server, acc <> data)
    end
  end

  describe "a request and its response" do
    test "gives the events, and the connection waits for the next request", context do
      {conn, server} = open(context)
      {:ok, conn, ref} = HTTP1.request(conn, "GET", "/a", [{"x-a", "\x01é\x7F"}], nil)

      assert head(server) ==
               "GET /a HTTP/1.1\r\nhost: localhost:#{context.port}\r\n" <>
                 "user-agent: #{Web.Dispatcher.HTTP.user_agent()}\r\nx-a: \x01é\x7F\r\n\r\n"

      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok")

      assert {:ok, conn, events} = next(conn)

      assert events == [
               {:status, ref, 200},
               {:headers, ref, [{"content-length", "2"}]},
               {:data, ref, "ok"},
               {:done, ref}
             ]

      assert HTTP1.open?(conn) and HTTP1.open?(conn, :read)

      {:ok, conn, ref} = HTTP1.request(conn, "HEAD", "/b", [], nil)
      assert head(server) =~ "HEAD /b HTTP/1.1\r\n"
      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\n")

      assert {:ok, conn, [{:status, ^ref, 200}, {:headers, ^ref, _headers}, {:done, ^ref}]} =
               next(conn)

      assert HTTP1.open?(conn)
    end

    test "sends a body from a stream, and its end", context do
      {conn, server} = open(context)
      {:ok, conn, ref} = HTTP1.request(conn, "POST", "/", [], :stream)
      {:ok, conn} = HTTP1.stream_request_body(conn, ref, "abc")
      {:ok, conn} = HTTP1.stream_request_body(conn, ref, "")
      {:ok, conn} = HTTP1.stream_request_body(conn, ref, :eof)
      assert conn.streaming == nil

      expected =
        "POST / HTTP/1.1\r\ntransfer-encoding: chunked\r\nhost: localhost:#{context.port}\r\n" <>
          "user-agent: #{Web.Dispatcher.HTTP.user_agent()}\r\n\r\n3\r\nabc\r\n0\r\n\r\n"

      assert bytes(server, byte_size(expected)) == expected

      # The length of the header list: the pieces go with no framing.
      :ok = :gen_tcp.send(server, "HTTP/1.1 204 No Content\r\n\r\n")
      {:ok, conn, _events} = next(conn)
      {:ok, conn, ref} = HTTP1.request(conn, "POST", "/", [{"content-length", "2"}], :stream)
      {:ok, conn} = HTTP1.stream_request_body(conn, ref, "xy")
      {:ok, _conn} = HTTP1.stream_request_body(conn, ref, :eof)

      expected =
        "POST / HTTP/1.1\r\nhost: localhost:#{context.port}\r\n" <>
          "user-agent: #{Web.Dispatcher.HTTP.user_agent()}\r\ncontent-length: 2\r\n\r\nxy"

      assert bytes(server, byte_size(expected)) == expected
    end

    test "closes after a response that does not keep the connection", context do
      {conn, server} = open(context)
      {:ok, conn, _ref} = HTTP1.request(conn, "GET", "/", [], nil)
      _head = head(server)

      :ok =
        :gen_tcp.send(
          server,
          "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 0\r\n\r\nx"
        )

      assert {:ok, conn, [_status, _headers, _done]} = next(conn)
      refute HTTP1.open?(conn)
      assert {:error, :closed} = :gen_tcp.recv(server, 0, 1_000)
    end

    test "ends a body with no length at the close", context do
      {conn, server} = open(context)
      {:ok, conn, ref} = HTTP1.request(conn, "GET", "/", [], nil)
      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\n\r\nab")
      assert {:ok, conn, [_status, _headers, {:data, ^ref, "ab"}]} = next(conn)
      :gen_tcp.close(server)
      assert {:ok, conn, [{:done, ^ref}]} = next(conn)
      refute HTTP1.open?(conn)
    end

    test "a close before the end of the response is an error", context do
      {conn, server} = open(context)
      {:ok, conn, _ref} = HTTP1.request(conn, "GET", "/", [], nil)
      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\na")
      assert {:ok, conn, [_status, _headers, _data]} = next(conn)
      :gen_tcp.close(server)

      assert {:error, conn, :closed, []} = next(conn)
      refute HTTP1.open?(conn)
    end

    test "an invalid response is an error, and the connection closes", context do
      {conn, server} = open(context)
      {:ok, conn, ref} = HTTP1.request(conn, "GET", "/", [], nil)
      _head = head(server)
      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\nx-a: b\rc\r\n\r\n")

      assert {:error, conn, error, [{:status, ^ref, 200}]} = next(conn)
      assert error == {:http1, :invalid_header}
      refute HTTP1.open?(conn)
      assert {:error, :closed} = :gen_tcp.recv(server, 0, 1_000)
    end

    test "an HTTP/1.0 interim response with a transfer coding closes the connection", context do
      {conn, server} = open(context)
      {:ok, conn, _ref} = HTTP1.request(conn, "GET", "/", [], nil)
      :ok = :gen_tcp.send(server, "HTTP/1.0 100 Continue\r\ntransfer-encoding: chunked\r\n\r\n")

      assert {:error, conn, :closed, [_status, _headers]} =
               next(conn)

      refute HTTP1.open?(conn)
    end

    test "bytes after the response, or with no request, are an error", context do
      {conn, server} = open(context)
      {:ok, conn, ref} = HTTP1.request(conn, "GET", "/", [], nil)
      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\nHTTP")

      assert {:error, conn, error, [_status, _headers, {:done, ^ref}]} = next(conn)
      assert error == {:http1, {:unexpected_data, "HTTP"}}
      refute HTTP1.open?(conn)

      # An idle connection in the active mode.
      {conn, server} = open(context)
      {:ok, conn} = HTTP1.set_mode(conn, :active)
      socket = HTTP1.get_socket(conn)
      :ok = :gen_tcp.send(server, "x")
      assert_receive {:tcp, ^socket, "x"} = message, 1_000

      assert {:error, conn, {:http1, {:unexpected_data, "x"}}, []} =
               HTTP1.stream(conn, message)

      refute HTTP1.open?(conn)
    end

    test "a close with no request is an error", context do
      {conn, server} = open(context)
      :gen_tcp.close(server)
      assert {:error, conn, :closed, []} = next(conn)
      refute HTTP1.open?(conn)
    end

    test "gives an error of the socket, and is :unknown for another message", context do
      {conn, _server} = open(context)
      socket = HTTP1.get_socket(conn)
      assert HTTP1.stream(conn, {:tcp, make_ref(), "x"}) == :unknown
      assert HTTP1.stream(conn, :other) == :unknown

      assert {:error, conn, :econnreset, []} =
               HTTP1.stream(conn, {:tcp_error, socket, :econnreset})

      refute HTTP1.open?(conn)
    end

    test "in the active mode, the socket gives the next message", context do
      {conn, server} = open(context, mode: :active)
      socket = HTTP1.get_socket(conn)
      {:ok, conn, ref} = HTTP1.request(conn, "GET", "/", [], nil)
      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n")
      assert_receive {:tcp, ^socket, _data} = message, 1_000
      assert {:ok, conn, [_status, _headers]} = HTTP1.stream(conn, message)
      :ok = :gen_tcp.send(server, "ok")
      assert_receive {:tcp, ^socket, "ok"} = message, 1_000
      assert {:ok, _conn, [{:data, ^ref, "ok"}, {:done, ^ref}]} = HTTP1.stream(conn, message)
    end

    test "a socket that closed before the next message is an error", context do
      {conn, server} = open(context, mode: :active)
      socket = HTTP1.get_socket(conn)
      {:ok, conn, _ref} = HTTP1.request(conn, "GET", "/", [], nil)
      :ok = :gen_tcp.send(server, "HTTP/1.1 200 OK\r\n")
      assert_receive {:tcp, ^socket, _data} = message, 1_000
      :ok = :gen_tcp.close(socket)

      assert {:error, conn, :einval, [_status]} =
               HTTP1.stream(conn, message)

      refute HTTP1.open?(conn)
    end
  end

  describe "the errors of a request" do
    test "a request that is not valid is not sent, and the connection stays open", context do
      {conn, server} = open(context)

      assert {:error, conn, error} = HTTP1.request(conn, "GET", "/", [{"x-a", "b\r\nc"}], nil)

      assert error == {:http1, {:invalid_header_value, "x-a", "b\r\nc"}}

      assert HTTP1.open?(conn)
      assert {:error, :timeout} = :gen_tcp.recv(server, 0, 0)
    end

    test "a closed connection sends nothing", context do
      {conn, _server} = open(context)
      {:ok, conn, ref} = HTTP1.request(conn, "POST", "/", [], :stream)
      {:ok, conn} = HTTP1.close(conn)
      {:ok, conn} = HTTP1.close(conn)

      assert {:error, ^conn, {:http1, :closed}} = HTTP1.request(conn, "GET", "/", [], nil)
      assert {:error, ^conn, {:http1, :closed}} = HTTP1.stream_request_body(conn, ref, "x")
    end

    test "an error of the socket closes the connection", context do
      {conn, _server} = open(context)
      :ok = :gen_tcp.close(HTTP1.get_socket(conn))

      assert {:error, conn, :closed} =
               HTTP1.request(conn, "GET", "/", [], nil)

      refute HTTP1.open?(conn)

      {conn, _server} = open(context)
      {:ok, conn, ref} = HTTP1.request(conn, "POST", "/", [], :stream)
      :ok = :gen_tcp.close(HTTP1.get_socket(conn))

      assert {:error, conn, :closed} =
               HTTP1.stream_request_body(conn, ref, "x")

      refute HTTP1.open?(conn)
    end
  end

  describe "the cause of an error" do
    test "has the protocol when the error is of the protocol" do
      assert Conn.error(:http1, :invalid_status_line) == {:http1, :invalid_status_line}
      assert Conn.error(:http2, :unprocessed) == {:http2, :unprocessed}
      refute Conn.socket_error?({:http1, :closed})
      refute Conn.socket_error?({:http2, :closed})
    end

    test "is the reason of Erlang/OTP when the error is of the socket" do
      assert Conn.socket_error?(:closed)
      assert Conn.socket_error?(:timeout)
      assert Conn.socket_error?({:tls_alert, {:unknown_ca, ~c"text"}})
    end
  end

  describe "the socket" do
    test "goes to another process with its messages", context do
      {conn, server} = open(context)
      parent = self()

      pid =
        spawn_link(fn ->
          receive do
            {:take, conn} -> send(parent, {:next, next(conn)})
          end
        end)

      {:ok, conn, ref} = HTTP1.request(conn, "GET", "/", [], nil)
      assert {:ok, conn} = HTTP1.controlling_process(conn, pid)
      :ok = :gen_tcp.send(server, "HTTP/1.1 204 No Content\r\n\r\n")
      send(pid, {:take, conn})
      assert_receive {:next, {:ok, _conn, [_status, _headers, {:done, ^ref}]}}, 1_000

      :ok = :gen_tcp.close(HTTP1.get_socket(conn))

      assert {:error, :closed} =
               HTTP1.controlling_process(conn, pid)

      assert {:error, :einval} = HTTP1.set_mode(conn, :active)
    end

    test "has the buffer of the system, or closes when it cannot start", context do
      {conn, _server} = open(context)
      socket = HTTP1.get_socket(conn)
      {:ok, [buffer: buffer, recbuf: recbuf]} = :inet.getopts(socket, [:buffer, :recbuf])
      assert buffer >= min(recbuf, 262_144)

      :ok = :gen_tcp.close(socket)

      assert HTTP1.initiate(:http, socket, "localhost", 80, []) ==
               {:error, :einval}
    end

    # The send buffer of the system on the loopback interface is
    # approximately 4 MB: a buffer of this size for each idle connection of
    # a pool uses much memory. The buffer of a read is the receive buffer of
    # the system, 256 KiB at most.
    test "has a buffer for its reads of the receive buffer, 256 KiB at most", context do
      for {options, expected} <- [
            {[recbuf: 1_048_576, sndbuf: 4_194_304, buffer: 1_460], 262_144},
            {[recbuf: 8_192, sndbuf: 4_194_304, buffer: 1_460], :recbuf},
            {[recbuf: 8_192, buffer: 131_072], 131_072}
          ] do
        {:ok, socket} =
          :gen_tcp.connect({127, 0, 0, 1}, context.port, [:binary, active: false] ++ options)

        {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
        {:ok, [recbuf: recbuf]} = :inet.getopts(socket, [:recbuf])

        assert {:ok, _conn} =
                 HTTP1.initiate(:http, socket, "localhost", context.port, mode: :passive)

        assert {:ok, [buffer: buffer]} = :inet.getopts(socket, [:buffer])
        assert buffer == if(expected == :recbuf, do: recbuf, else: expected)

        :ok = :gen_tcp.close(socket)
        :ok = :gen_tcp.close(server)
      end
    end

    test "has the private data of the HTTP client", context do
      {conn, _server} = open(context)
      assert HTTP1.get_private(conn, :a) == nil
      assert HTTP1.get_private(conn, :a, 1) == 1
      conn = HTTP1.put_private(conn, :a, 2)
      assert Conn.get_private(conn, :a) == 2
    end

    test "has the header Host of the URL", context do
      for {hostname, port, host} <- [
            {"::1", 80, "[::1]"},
            {"fe80::1%eth0", 8080, "[fe80::1]:8080"},
            {"example.com", 443, "example.com:443"},
            {"127.0.0.1", 80, "127.0.0.1"}
          ] do
        {:ok, socket} = :gen_tcp.connect(~c"localhost", context.port, [:binary, active: false])
        {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
        {:ok, conn} = HTTP1.initiate(:http, socket, hostname, port, mode: :passive)
        {:ok, _conn, _ref} = HTTP1.request(conn, "GET", "/", [], nil)
        assert head(server) =~ "\r\nhost: #{host}\r\n"
      end
    end
  end

  describe "the protocol" do
    setup do
      start_tls = fn alpn ->
        options = [
          certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
          keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        ]

        options = if alpn, do: [alpn_preferred_protocols: alpn] ++ options, else: options
        {:ok, listener} = :ssl.listen(0, options)
        {:ok, {_address, port}} = :ssl.sockname(listener)

        spawn_link(fn ->
          {:ok, socket} = :ssl.transport_accept(listener)
          _result = :ssl.handshake(socket, 2_000)

          # The socket stays open until the end of the test.
          receive do
            :stop -> :ok
          end
        end)

        port
      end

      %{start_tls: start_tls}
    end

    defp tls_connect(port, protocols) do
      options = [
        hostname: "localhost",
        protocols: protocols,
        mode: :passive,
        transport_opts: [cacertfile: @cacertfile]
      ]

      Conn.connect(:https, {127, 0, 0, 1}, port, options)
    end

    test "is the protocol that ALPN selects", %{start_tls: start_tls} do
      assert {:ok, %HTTP1{transport: :ssl} = conn} =
               tls_connect(start_tls.(["http/1.1"]), [:http1, :http2])

      assert Conn.protocol(conn) == :http1

      assert {:ok, %HTTP1{}} = tls_connect(start_tls.(nil), [:http2, :http1])
      assert {:ok, %HTTP1{}} = tls_connect(start_tls.(["h2"]), [:http1])

      assert {:ok, %HTTP2{} = conn} =
               tls_connect(start_tls.(["h2", "http/1.1"]), [:http1, :http2])

      assert Conn.protocol(conn) == :http2
      assert {:ok, %HTTP2{}} = tls_connect(start_tls.(["h2"]), [:http2])

      # With [:http2], the client offers only "h2": a server that prefers
      # HTTP/1.1 selects HTTP/2.
      assert {:ok, %HTTP2{}} = tls_connect(start_tls.(["http/1.1", "h2"]), [:http2])
    end

    test "gives a TLS socket and its messages to another process" do
      {:ok, listener} =
        :ssl.listen(0,
          certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
          keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
          active: false,
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        )

      {:ok, {_address, port}} = :ssl.sockname(listener)
      test = self()

      spawn_link(fn ->
        {:ok, socket} = :ssl.transport_accept(listener)
        {:ok, socket} = :ssl.handshake(socket, 2_000)
        {:ok, _head} = :ssl.recv(socket, 0, 1_000)
        :ok = :ssl.send(socket, "HTTP/1.1 204 No Content\r\n\r\n")

        receive do
          :stop -> :ok
        end
      end)

      options = [
        hostname: "localhost",
        protocols: [:http1],
        transport_opts: [cacertfile: @cacertfile]
      ]

      {:ok, conn} = Conn.connect(:https, {127, 0, 0, 1}, port, options)
      socket = HTTP1.get_socket(conn)
      {:ok, conn, ref} = HTTP1.request(conn, "GET", "/", [], nil)

      # The message of the response is in the mailbox before the change.
      receive do
        {:ssl, ^socket, _data} = message -> send(self(), message)
      after
        1_000 -> flunk("no message of the socket")
      end

      pid =
        spawn_link(fn ->
          receive do
            {:take, conn} ->
              receive do
                {:ssl, ^socket, _data} = message ->
                  {:ok, conn, events} = HTTP1.stream(conn, message)
                  # The socket closes at the exit of its owner.
                  {:ok, conn} = HTTP1.controlling_process(conn, test)
                  send(test, {:next, conn, events})
              end
          end
        end)

      assert {:ok, conn} = HTTP1.controlling_process(conn, pid)
      send(pid, {:take, conn})
      assert_receive {:next, conn, [_status, _headers, {:done, ^ref}]}, 1_000

      # An error or a close of the socket in the mailbox stops the change.
      send(self(), {:ssl_error, socket, :econnreset})

      assert HTTP1.controlling_process(conn, self()) ==
               {:error, :econnreset}

      send(self(), {:ssl_closed, socket})

      assert HTTP1.controlling_process(conn, self()) ==
               {:error, :closed}

      :ssl.close(socket)
      assert {:error, reason} = HTTP1.controlling_process(conn, self())
      assert Conn.socket_error?(reason)
    end

    test "is an error when HTTP/2 has no ALPN with TLS", %{start_tls: start_tls} do
      assert tls_connect(start_tls.(nil), [:http2]) ==
               {:error, :protocol_not_negotiated}
    end

    test "closes the socket when HTTP/2 has no ALPN with TLS" do
      {:ok, listener} =
        :ssl.listen(0,
          certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
          keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
          active: false,
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        )

      {:ok, {_address, port}} = :ssl.sockname(listener)
      test = self()

      spawn_link(fn ->
        {:ok, socket} = :ssl.transport_accept(listener)
        {:ok, socket} = :ssl.handshake(socket, 2_000)
        send(test, {:server, :ssl.recv(socket, 0, 2_000)})
      end)

      assert tls_connect(port, [:http2]) == {:error, :protocol_not_negotiated}
      assert_receive {:server, {:error, :closed}}, 3_000
    end

    test "is HTTP/2 with prior knowledge only for [:http2] with no TLS", context do
      options = [hostname: "localhost", mode: :passive]

      assert {:ok, %HTTP1{transport: :gen_tcp}} =
               Conn.connect(
                 :http,
                 {127, 0, 0, 1},
                 context.port,
                 [protocols: [:http1, :http2]] ++ options
               )

      assert {:ok, %HTTP2{}} =
               Conn.connect(:http, {127, 0, 0, 1}, context.port, [protocols: [:http2]] ++ options)
    end

    test "gives a socket that sends each write at once, unless the caller sets nodelay off",
         context do
      for protocols <- [[:http1], [:http2]] do
        options = [hostname: "localhost", mode: :passive, protocols: protocols]
        assert {:ok, conn} = Conn.connect(:http, {127, 0, 0, 1}, context.port, options)
        assert Transport.getopts(Conn.get_socket(conn), [:nodelay]) == {:ok, [nodelay: true]}
        Conn.close(conn)

        options = [transport_opts: [nodelay: false, timeout: 1_000]] ++ options
        assert {:ok, conn} = Conn.connect(:http, {127, 0, 0, 1}, context.port, options)
        assert Transport.getopts(Conn.get_socket(conn), [:nodelay]) == {:ok, [nodelay: false]}
        Conn.close(conn)
      end
    end

    test "gives the error of the socket", context do
      :gen_tcp.close(context.listener)

      assert Conn.connect(:http, {127, 0, 0, 1}, context.port, hostname: "localhost") ==
               {:error, :econnrefused}
    end
  end

  describe "the options of TLS" do
    # The options of `:ssl.connect/4`, as a trace of the calls gives them.
    # A process cannot trace its calls to itself: an other process does
    # the connect. Before the connect, the process makes its options: on a
    # busy machine, the first read of the certificates can take more than
    # 1 second. The time limit is only for a library that does not connect.
    defp ssl_options(fun) do
      session = :trace.session_create(:tls_options, self(), [])

      pid =
        spawn_link(fn ->
          receive do
            :go -> fun.()
          end
        end)

      1 = :trace.process(session, pid, true, [:call])
      1 = :trace.function(session, {:ssl, :connect, 4}, true, [:local])
      send(pid, :go)

      try do
        receive do
          {:trace, ^pid, :call, {:ssl, :connect, [_address, _port, options, _timeout]}} ->
            options
        after
          10_000 -> flunk("no call of :ssl.connect/4")
        end
      after
        :trace.session_destroy(session)
      end
    end

    defp compare(context, transport) do
      mint =
        ssl_options(fn ->
          Mint.HTTP.connect(:https, "127.0.0.1", context.port,
            hostname: "localhost",
            protocols: [:http1],
            transport_opts: transport
          )
        end)

      library =
        ssl_options(fn ->
          Conn.connect(:https, {127, 0, 0, 1}, context.port,
            hostname: "localhost",
            protocols: [:http1],
            transport_opts: transport
          )
        end)

      functions = [:partial_chain, :customize_hostname_check]

      # Mint 1.12 gives `:ssl` the address family of an IP address: the
      # option `:inet`. The library connects to the address tuple, and
      # `:gen_tcp` finds the family from the tuple.
      assert :inet in mint
      mint = List.delete(mint, :inet)

      # The library gives no cipher suites: the connect uses the default
      # suites of Erlang/OTP. Mint gives each suite of the versions. A
      # caller that gives the option `:ciphers` gets it with no change. An
      # offer with HTTP/2 has the default suites that RFC 9113 permits: see
      # `Web.Socket.TLS`.
      ciphers =
        if "h2" in Keyword.get(transport, :alpn_advertised_protocols, []) do
          Enum.filter(:ssl.cipher_suites(:default, :"tlsv1.3"), &TLS.http2_cipher?/1)
        else
          Keyword.get(transport, :ciphers)
        end

      assert Keyword.get(library, :ciphers) == ciphers
      mint = if transport[:ciphers], do: mint, else: Keyword.delete(mint, :ciphers)
      library = if transport[:ciphers], do: library, else: Keyword.delete(library, :ciphers)

      # The library gives the buffer and `nodelay: true` to its sockets,
      # unless the caller gives the option: see `Web.Socket.Transport`.
      # Each option is one time in the options.
      assert Keyword.get(library, :buffer) == 65_536
      assert Keyword.get(library, :nodelay) == Keyword.get(transport, :nodelay, true)
      assert Keyword.keys(library) == Enum.uniq(Keyword.keys(library))
      socket = if Keyword.has_key?(transport, :nodelay), do: [:buffer], else: [:buffer, :nodelay]

      # The time limit of a send is the setting `:send_timeout`, with
      # `send_timeout_close: true`. Mint 1.12 has the same defaults, and
      # sets them with `:ssl.setopts/2` after the connect: they are not in
      # the options of the connect.
      assert Keyword.take(library, [:send_timeout, :send_timeout_close]) ==
               [send_timeout: 30_000, send_timeout_close: true]

      refute Keyword.has_key?(mint, :send_timeout)
      socket = socket ++ [:send_timeout, :send_timeout_close]

      # The library gives no versions, and no options of the renegotiation
      # and of the reuse of sessions: the connect uses the defaults of
      # Erlang/OTP, which are the values that Mint gives. A caller that
      # gives the option `:versions` gets it with no change.
      assert Keyword.get(library, :versions) == Keyword.get(transport, :versions)
      refute Keyword.has_key?(library, :secure_renegotiate)
      refute Keyword.has_key?(library, :reuse_sessions)
      defaults = [:secure_renegotiate, :reuse_sessions]
      defaults = if transport[:versions], do: defaults, else: [:versions | defaults]

      assert Enum.sort(Keyword.drop(library, socket ++ functions)) ==
               Enum.sort(Keyword.drop(mint, functions ++ defaults))

      {library, mint}
    end

    test "are the options of Mint, with the buffer and nodelay of the library", context do
      # The server closes each connection: the options are the result.
      spawn_link(fn -> close_each(context.listener) end)

      der = @cacertfile |> File.read!() |> :public_key.pem_decode() |> hd() |> elem(1)

      for transport <- [
            [],
            [cacertfile: @cacertfile],
            [cacerts: [der]],
            [verify: :verify_none],
            [versions: [:"tlsv1.3"]],
            [versions: [:"tlsv1.2"]],
            [versions: [:"tlsv1.2"], ciphers: :ssl.cipher_suites(:default, :"tlsv1.2")],
            [alpn_advertised_protocols: ["h2"], depth: 2, timeout: 1_000],
            [server_name_indication: ~c"example.com"],
            [nodelay: false],
            [partial_chain: &Function.identity/1, customize_hostname_check: []]
          ] do
        {library, mint} = compare(context, transport)

        for key <- [:partial_chain, :customize_hostname_check] do
          assert Keyword.has_key?(library, key) == Keyword.has_key?(mint, key)
        end

        if transport[:partial_chain] do
          assert library[:partial_chain] == transport[:partial_chain]
        end
      end

      # The functions give the same results. `:ssl` gives the chain from
      # the root end: the certificate of the server is the last one. A
      # certificate of a server in the trust store is not a trust anchor.
      [server, authority] = for {:Certificate, der, _} <- server_chain(), do: der
      ^der = authority

      for {transport, chain, expected} <- [
            {[cacertfile: @cacertfile], [authority, server], {:trusted_ca, authority}},
            {[cacerts: [authority]], [authority, server], {:trusted_ca, authority}},
            {[], [authority, server], :unknown_ca},
            {[cacerts: [authority]], [server, authority], :unknown_ca},
            {[cacerts: [server]], [server, authority], :unknown_ca}
          ] do
        {library, mint} = compare(context, transport)
        assert library[:partial_chain].(chain) == expected
        assert mint[:partial_chain].(chain) == expected
      end

      {library, mint} = compare(context, cacertfile: @cacertfile)

      match = library[:customize_hostname_check][:match_fun]
      mint_match = mint[:customize_hostname_check][:match_fun]

      # The function of the library is `Web.Socket.TLS.match_fun/2`. It
      # gives the answer of the function of Mint for these identifiers.
      # `:ssl` gives an IP address as `{:ip, address}`: the library does
      # not accept the text of an IP address as a DNS name, and Mint
      # does. See the tests of `Web.Socket.TLS`.
      #
      # `:default` asks for the answer of `:public_key`: for a DNS name,
      # the same name in an entry `dNSName`, with no case of the ASCII
      # letters.
      final = fn
        :default, {:dns_id, name}, {:dNSName, presented} ->
          :string.lowercase(name) == :string.lowercase(presented)

        :default, {:dns_id, _name}, {:iPAddress, _bytes} ->
          false

        answer, _reference, _presented ->
          answer
      end

      for {reference, presented} <- [
            {{:dns_id, ~c"a.example.com"}, {:dNSName, ~c"*.example.com"}},
            {{:dns_id, ~c"A.EXAMPLE.com"}, {:dNSName, ~c"*.example.COM"}},
            {{:dns_id, ~c"a.b.example.com"}, {:dNSName, ~c"*.example.com"}},
            {{:dns_id, ~c"example"}, {:dNSName, ~c"*.example"}},
            {{:dns_id, ~c"127.0.0.1"}, {:iPAddress, [127, 0, 0, 2]}},
            {{:dns_id, ~c"localhost"}, {:iPAddress, [127, 0, 0, 1]}},
            {{:dns_id, ~c"localhost"}, {:dNSName, ~c"localhost"}},
            {{:ip, {127, 0, 0, 1}}, {:iPAddress, [127, 0, 0, 1]}}
          ] do
        assert final.(match.(reference, presented), reference, presented) ==
                 final.(mint_match.(reference, presented), reference, presented)
      end

      assert mint_match.({:dns_id, ~c"127.0.0.1"}, {:iPAddress, [127, 0, 0, 1]})
      refute match.({:dns_id, ~c"127.0.0.1"}, {:iPAddress, [127, 0, 0, 1]})
    end

    test "check the certificate of the server" do
      {:ok, server} =
        :ssl.listen(0,
          certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
          keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        )

      {:ok, {_address, port}} = :ssl.sockname(server)

      spawn_link(fn ->
        for _index <- 1..3 do
          {:ok, socket} = :ssl.transport_accept(server)
          _result = :ssl.handshake(socket, 2_000)
        end

        receive do
          :stop -> :ok
        end
      end)

      connect = fn hostname, options ->
        options = [hostname: hostname, protocols: [:http1], transport_opts: options]
        Conn.connect(:https, {127, 0, 0, 1}, port, options)
      end

      assert {:ok, conn} = connect.("localhost", cacertfile: @cacertfile)
      Conn.close(conn)

      # The CA of the test is not a CA of the system.
      assert {:error, {:tls_alert, {:unknown_ca, _text}}} =
               connect.("localhost", [])

      assert {:error, {:tls_alert, {:bad_certificate, _text}}} =
               connect.("example.com", cacertfile: @cacertfile)
    end
  end

  describe "partial_chain/2" do
    defp root(name, validity) do
      options = [validity: validity, key: {:namedCurve, :secp256r1}]
      %{cert: der} = :public_key.pkix_test_root_cert(~c"#{name}", options)
      der
    end

    # The certificate of a server: `:ssl` gives it as the last certificate
    # of the chain.
    defp peer, do: root("Peer", {{2001, 1, 1}, {2049, 1, 1}})

    test "starts the chain at the first certificate with the key of a trusted CA" do
      year = Date.utc_today().year
      valid = {{year - 1, 1, 1}, {year + 1, 1, 1}}
      trusted = root("Trusted", valid)
      other = root("Other", valid)
      expired = root("Expired", {{2001, 1, 1}, {2002, 1, 1}})
      peer = peer()

      assert TLS.partial_chain({:cacerts, [trusted]}, [other, trusted, peer]) ==
               {:trusted_ca, trusted}

      assert TLS.partial_chain({:cacerts, [trusted]}, [other, peer]) == :unknown_ca

      # An expired certificate at the start of the chain does not count.
      assert TLS.partial_chain({:cacerts, [expired]}, [expired, peer]) == :unknown_ca

      assert TLS.partial_chain({:cacerts, [trusted]}, [expired, trusted, peer]) ==
               {:trusted_ca, trusted}

      # The certificate of the peer is never the trust anchor.
      assert TLS.partial_chain({:cacerts, [trusted]}, [other, trusted]) == :unknown_ca

      # The entries of the CA certificates of the system.
      entries = [{:cert, trusted, :public_key.pkix_decode_cert(trusted, :otp)}]
      options = TLS.options("localhost", tls_options: [cacerts: entries])
      assert options[:partial_chain].([trusted, peer]) == {:trusted_ca, trusted}

      # A file of CA certificates.
      [{:Certificate, ca, :not_encrypted}] = :public_key.pem_decode(File.read!(@cacertfile))
      assert TLS.partial_chain({:file, @cacertfile}, [ca, peer]) == {:trusted_ca, ca}
    end

    test "reads the years of UTCTime and GeneralizedTime (RFC 5280, section 4.1.2.5)" do
      peer = peer()

      # 1990 is a UTCTime "90", and 2049 a GeneralizedTime.
      old = root("Old", {{1990, 1, 1}, {2049, 1, 1}})
      assert TLS.partial_chain({:cacerts, [old]}, [old, peer]) == {:trusted_ca, old}

      # 1950 is a UTCTime "50": the first year of the UTCTime.
      first = root("First", {{1950, 1, 1}, {2049, 1, 1}})
      assert TLS.partial_chain({:cacerts, [first]}, [first, peer]) == {:trusted_ca, first}

      # 2051 to 2060: the certificate is not valid yet.
      later = root("Later", {{2051, 1, 1}, {2060, 1, 1}})
      assert TLS.partial_chain({:cacerts, [later]}, [later, peer]) == :unknown_ca
    end
  end

  # The connect has no option `:ciphers`: `:ssl` then offers its default
  # suites, which have only AEAD ciphers. A server that has only the other
  # suites of TLS 1.2 (for example with a CBC cipher) gets no connection,
  # unless the caller gives these suites.
  test "a TLS connection offers only the default cipher suites of Erlang/OTP" do
    refute Keyword.has_key?(TLS.options("localhost"), :ciphers)

    all = :ssl.filter_cipher_suites(:ssl.cipher_suites(:all, :"tlsv1.2"), [])
    old = all -- :ssl.cipher_suites(:default, :"tlsv1.2")
    assert Enum.any?(old, &(&1.cipher == :aes_256_cbc))

    {:ok, listener} =
      :ssl.listen(0,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
        versions: [:"tlsv1.2"],
        ciphers: old,
        mode: :binary,
        active: false,
        ip: {127, 0, 0, 1}
      )

    {:ok, {_address, port}} = :ssl.sockname(listener)
    spawn_link(fn -> handshake_each(listener) end)
    options = [cacertfile: @cacertfile, versions: [:"tlsv1.2"]]

    connect = fn options ->
      options = [hostname: "localhost", protocols: [:http1], transport_opts: options]
      Conn.connect(:https, {127, 0, 0, 1}, port, options)
    end

    assert {:error, {:tls_alert, {alert, _text}}} =
             connect.(options)

    assert alert in [:insufficient_security, :handshake_failure]

    assert {:ok, conn} = connect.([ciphers: old] ++ options)

    assert {:ok, [selected_cipher_suite: suite]} =
             :ssl.connection_information(Conn.get_socket(conn), [:selected_cipher_suite])

    assert suite in old
    Conn.close(conn)
    :ssl.close(listener)
  end

  defp handshake_each(listener) do
    case :ssl.transport_accept(listener) do
      {:ok, socket} ->
        _result = :ssl.handshake(socket)
        handshake_each(listener)

      {:error, _reason} ->
        :ok
    end
  end

  defp close_each(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        close_each(listener)

      {:error, _reason} ->
        :ok
    end
  end

  # The certificate of the server and the certificate of its CA.
  defp server_chain do
    Enum.flat_map(["test_server_cert.pem", "test_ca.pem"], fn file ->
      @ssl_directory |> Path.join(file) |> File.read!() |> :public_key.pem_decode()
    end)
  end
end
