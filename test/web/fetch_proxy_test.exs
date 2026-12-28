defmodule Web.FetchProxyTest do
  # The setting `:proxy` for `Web.fetch/2` and `Web.connect/2`: the
  # requests through `Web.TestProxy`. The tests change the settings and
  # start the connection pools again, thus they do not run at the same time
  # as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Performance
  alias Web.ReadableStreamDefaultReader
  alias Web.Socket
  alias Web.Socket.Proxy
  alias Web.Test.BanditServer
  alias Web.TestProxy
  alias Web.WritableStreamDefaultWriter

  @moduletag :capture_log

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # Gives the method, the target, and the host of the request, and the
    # HTTP version.
    def call(%{request_path: "/407"} = conn, _options) do
      conn
      |> put_resp_header("proxy-authenticate", "Basic realm=\"test\"")
      |> send_resp(407, "the body of 407")
    end

    def call(conn, _options) do
      {:ok, body, conn} = read_body(conn)

      conn
      |> put_resp_header("x-http-version", to_string(get_http_protocol(conn)))
      |> send_resp(200, "#{conn.method} #{conn.request_path}?#{conn.query_string} #{body}")
    end
  end

  @ssl_directory Path.expand("../support/ssl", __DIR__)

  setup_all do
    {:ok, server} =
      BanditServer.start_link(plug: Server, ip: {127, 0, 0, 1}, port: 0, startup_log: false)

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    {:ok, tls_server} =
      BanditServer.start_link(
        plug: Server,
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: 0,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
        startup_log: false
      )

    {:ok, {_address, tls_port}} = ThousandIsland.listener_info(tls_server)
    %{port: port, tls_port: tls_port}
  end

  setup do
    # The functions for the end of a test run in the opposite sequence.
    # This one runs last: it starts the pools after the settings are
    # restored. Thus no connection of a test stays for the next test.
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:http_protocols, [:http1])
    set_env(:proxy, nil)
    restart_pools()
    Performance.clear_resource_timings()
    :ok
  end

  defp set_env(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, key, previous)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  defp use_protocols(protocols) do
    Application.put_env(:web, :http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # The body, the HTTP version, and the entry of Resource Timing of a
  # fetch.
  defp fetch_text(url, init \\ []) do
    response = await(fetch(url, init))
    body = await(Response.text(response))
    entry = List.last(Performance.get_entries_by_type("resource"))
    {body, Headers.get(response.headers, "x-http-version"), entry}
  end

  defp connect_head(authority),
    do: "CONNECT #{authority} HTTP/1.1\r\nHost: #{authority}\r\n\r\n"

  defp failure(promise) do
    assert %TypeError{cause: cause} = error = catch_exit(await(promise))
    {error, cause}
  end

  describe "http: with HTTP/1.1" do
    test "sends each request to the proxy in the absolute form, with the credentials",
         %{port: port} do
      authority = "origin.test:#{port}"
      # The library does not look up the name: the proxy does.
      routes = %{authority => {{127, 0, 0, 1}, port}}
      proxy = TestProxy.start(credentials: "user:pa ss", routes: routes)
      set_env(:proxy, "http://user:pa%20ss@127.0.0.1:#{proxy.port}")
      url = "http://#{authority}/path?query=1"

      assert {"GET /path?query=1 ", "HTTP/1.1", entry} = fetch_text(url)
      assert entry.next_hop_protocol == "http/1.1"

      assert {"POST /path?query=1 body", _version, _entry} =
               fetch_text(url, method: "POST", body: "body")

      # Each request has the credentials.
      credentials = "Proxy-Authorization: Basic #{Base.encode64("user:pa ss")}\r\n"
      assert [first, second] = TestProxy.heads(proxy)
      assert first =~ ~r"\AGET http://origin\.test:\d+/path\?query=1 HTTP/1\.1\r\n"
      assert second =~ ~r"\APOST http://origin\.test:\d+/path\?query=1 HTTP/1\.1\r\n"
      assert first =~ "\r\nHost: #{authority}\r\n"

      for head <- [first, second] do
        assert head =~ credentials
        assert length(String.split(head, "Proxy-Authorization")) == 2
      end

      # A header `Proxy-Authorization` of the caller replaces the one of the
      # setting. The proxy answers 407: a network error.
      promise = fetch(url, headers: [{"Proxy-Authorization", "Basic d3Jvbmc="}])
      assert {_error, {:proxy, {:status, 407}}} = failure(promise)
      last = List.last(TestProxy.heads(proxy))
      assert last =~ "\r\nProxy-Authorization: Basic d3Jvbmc=\r\n"
      refute last =~ credentials
    end

    test "each request of one connection has the credentials" do
      # The test is the proxy.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      set_env(:proxy, "http://user:password@127.0.0.1:#{port}")
      options = [hostname: "origin.test", protocols: [:http1], mode: :passive]

      {:ok, conn} = Conn.connect(:http, "origin.test", 80, options)
      {:ok, server} = :gen_tcp.accept(listener, 1_000)
      credentials = "Proxy-Authorization: Basic #{Base.encode64("user:password")}\r\n"

      conn =
        Enum.reduce(["/a", "/b?c"], conn, fn target, conn ->
          {:ok, conn, ref} = Conn.request(conn, "GET", target, [], nil)
          head = head(server, "")
          assert head =~ ~r"\AGET http://origin\.test#{Regex.escape(target)} HTTP/1\.1\r\n"
          assert head =~ "\r\nHost: origin.test\r\n"
          assert head =~ credentials
          :ok = :gen_tcp.send(server, "HTTP/1.1 204 No Content\r\n\r\n")
          assert {:ok, conn, [{:status, ^ref, 204} | _events]} = next(conn)
          conn
        end)

      Conn.close(conn)
    end

    test "gives the absolute form with no credentials for a proxy with no user", %{port: port} do
      proxy = TestProxy.start()
      set_env(:proxy, "127.0.0.1:#{proxy.port}")

      assert {"GET /?a ", "HTTP/1.1", _entry} = fetch_text("http://localhost:#{port}?a")
      assert [head] = TestProxy.heads(proxy)
      assert head =~ "GET http://localhost:#{port}/?a HTTP/1.1\r\n"
      refute head =~ "proxy-authorization"
    end
  end

  describe "a tunnel" do
    test "https: with HTTP/1.1, and the times of the connect", %{tls_port: tls_port} do
      proxy = TestProxy.start(credentials: "user:password")
      set_env(:proxy, "http://user:password@127.0.0.1:#{proxy.port}")
      url = "https://localhost:#{tls_port}/a?b"

      assert {"GET /a?b ", "HTTP/1.1", entry} = fetch_text(url)

      assert TestProxy.heads(proxy) == [
               "CONNECT localhost:#{tls_port} HTTP/1.1\r\nHost: localhost:#{tls_port}\r\n" <>
                 "Proxy-Authorization: Basic #{Base.encode64("user:password")}\r\n\r\n"
             ]

      # The connect includes the proxy. The TLS handshake starts after the
      # answer of the proxy.
      assert entry.next_hop_protocol == "http/1.1"
      assert entry.connect_start >= entry.domain_lookup_end
      assert entry.secure_connection_start > entry.connect_start
      assert entry.connect_end > entry.secure_connection_start
      assert entry.request_start >= entry.connect_end
    end

    test "https: with HTTP/2 from ALPN", %{tls_port: tls_port} do
      use_protocols([:http1, :http2])
      proxy = TestProxy.start()
      set_env(:proxy, proxy.url)

      assert {"GET /? ", "HTTP/2", entry} = fetch_text("https://localhost:#{tls_port}/")
      assert entry.next_hop_protocol == "h2"
      assert entry.secure_connection_start > entry.connect_start
      assert TestProxy.heads(proxy) == [connect_head("localhost:#{tls_port}")]
    end

    # The connection through the proxy becomes the shared connection of
    # the origin, as a direct connection does.
    test "https: with HTTP/2 from ALPN, the requests to an origin share the first tunnel",
         %{tls_port: tls_port} do
      use_protocols([:http1, :http2])
      proxy = TestProxy.start()
      set_env(:proxy, proxy.url)
      url = "https://localhost:#{tls_port}/"

      assert {"GET /1? ", "HTTP/2", _entry} = fetch_text(url <> "1")
      responses = [fetch(url <> "2"), fetch(url <> "3")] |> Promise.all() |> await()
      assert Enum.map(responses, &await(Response.text(&1))) == ["GET /2? ", "GET /3? "]
      assert TestProxy.heads(proxy) == [connect_head("localhost:#{tls_port}")]
    end

    test "the shared HTTP/2 connection has one tunnel for the requests to an origin",
         %{tls_port: tls_port} do
      use_protocols([:http2])
      proxy = TestProxy.start()
      set_env(:proxy, proxy.url)
      url = "https://localhost:#{tls_port}/"

      responses = [fetch(url <> "1"), fetch(url <> "2")] |> Promise.all() |> await()
      texts = Enum.map(responses, &await(Response.text(&1)))
      assert texts == ["GET /1? ", "GET /2? "]
      assert {"GET /3? ", "HTTP/2", _entry} = fetch_text(url <> "3")
      assert TestProxy.heads(proxy) == [connect_head("localhost:#{tls_port}")]
    end

    test "http: with HTTP/2 uses a tunnel, and HTTP/2 with no TLS", %{port: port} do
      use_protocols([:http2])
      authority = "origin.test:#{port}"
      proxy = TestProxy.start(routes: %{authority => {{127, 0, 0, 1}, port}})
      set_env(:proxy, proxy.url)

      assert {"GET /? ", "HTTP/2", entry} = fetch_text("http://#{authority}/")
      assert entry.next_hop_protocol == "h2c"
      assert entry.secure_connection_start == 0.0
      assert TestProxy.heads(proxy) == [connect_head(authority)]
    end

    test "the kind tcp is the proxy of Web.connect/2" do
      {port, listener} = tcp_server(fn socket -> echo(socket) end)
      authority = "origin.test:#{port}"
      proxy = TestProxy.start(routes: %{authority => listener})
      # The setting for each kind of connection: `http:` has no proxy.
      set_env(:proxy, tcp: proxy.url)

      socket = Web.connect(authority)
      assert read_after_write(socket, "ping") == "ping"
      assert TestProxy.heads(proxy) == [connect_head(authority)]
      Socket.close(socket)
    end
  end

  describe "Web.connect/2" do
    test "opens a tunnel, and opened gives the address of the call" do
      {port, listener} = tcp_server(fn socket -> echo(socket) end)
      authority = "origin.test:#{port}"
      proxy = TestProxy.start(routes: %{authority => listener})
      set_env(:proxy, proxy.url)

      socket = Web.connect(authority)
      info = await(socket.opened)
      # The proxy connects to the host: the socket does not know its
      # address.
      assert info.remote_address == authority
      assert info.local_address =~ ~r/\A127\.0\.0\.1:\d+\z/
      refute info.local_address =~ ":#{port}"

      assert read_after_write(socket, "ping") == "ping"
      assert TestProxy.heads(proxy) == [connect_head(authority)]
      Socket.close(socket)
    end

    test "keeps the bytes of a peer that sends first, in the packet of the answer" do
      {port, listener} = tcp_server(fn socket -> :gen_tcp.send(socket, "220 ready\r\n") end)
      authority = "origin.test:#{port}"
      proxy = TestProxy.start(greeting: true, routes: %{authority => listener})
      set_env(:proxy, proxy.url)

      socket = Web.connect(authority)
      reader = Web.ReadableStream.get_reader(socket.readable)
      assert read_all(reader, "") == "220 ready\r\n"
    end

    test "secure_transport on: the TLS handshake with the host is in the tunnel" do
      port = tls_server(fn socket -> :ssl.send(socket, "secure") end)
      proxy = TestProxy.start()
      set_env(:proxy, proxy.url)

      socket = Web.connect("localhost:#{port}", secure_transport: "on")
      assert %{remote_address: remote} = await(socket.opened)
      assert remote == "localhost:#{port}"
      assert read_all(Web.ReadableStream.get_reader(socket.readable), "") == "secure"
      assert TestProxy.heads(proxy) == [connect_head("localhost:#{port}")]
    end

    test "start_tls in the tunnel" do
      test = self()

      {port, _listener} =
        tcp_server(fn socket ->
          :ok = :gen_tcp.send(socket, "220 ready\r\n")
          {:ok, "STARTTLS\r\n"} = :gen_tcp.recv(socket, 0, 5_000)
          :ok = :gen_tcp.send(socket, "220 go\r\n")
          {:ok, tls} = :ssl.handshake(socket, server_tls_options(), 5_000)
          {:ok, data} = :ssl.recv(tls, 0, 5_000)
          send(test, {:secure_data, data})
          :ssl.send(tls, "250 secure\r\n")
        end)

      proxy = TestProxy.start()
      set_env(:proxy, proxy.url)

      socket = Web.connect("localhost:#{port}", secure_transport: "starttls")
      reader = Web.ReadableStream.get_reader(socket.readable)
      writer = Web.WritableStream.get_writer(socket.writable)
      assert read_line(reader) == "220 ready\r\n"
      assert :ok = await(WritableStreamDefaultWriter.write(writer, "STARTTLS\r\n"))
      assert read_line(reader) == "220 go\r\n"

      upgraded = Socket.start_tls(socket)
      assert %{remote_address: remote} = await(upgraded.opened)
      assert remote == "localhost:#{port}"
      upgraded_writer = Web.WritableStream.get_writer(upgraded.writable)
      assert :ok = await(WritableStreamDefaultWriter.write(upgraded_writer, "EHLO\r\n"))
      assert_receive {:secure_data, "EHLO\r\n"}, 5_000
      upgraded_reader = Web.ReadableStream.get_reader(upgraded.readable)
      assert read_all(upgraded_reader, "") == "250 secure\r\n"
      assert TestProxy.heads(proxy) == [connect_head("localhost:#{port}")]
    end

    # Audit M-4: a host with CR and LF put header lines and a second
    # request in the request `CONNECT`, before the credentials of the
    # proxy.
    test "refuses a host that the URL parser refuses, in each form of the address" do
      proxy = TestProxy.start(refuse: true)
      set_env(:proxy, tcp: "http://user:secret@127.0.0.1:#{proxy.port}")
      injected = "x HTTP/1.1\r\nX-Injected yes\r\n\r\nGET /admin HTTP/1.1\r\nY"

      for host <- [injected, "a\nb", "a\rb", "a\0b", "a b", "a/b", "a@b", "[a]", "a%0d%0ab", ""],
          address <- [
            "#{host}:80",
            %{hostname: host, port: 80},
            [hostname: host, port: 80],
            %{"hostname" => host, "port" => 80}
          ] do
        assert_raise TypeError, ~r/SocketError: invalid address/, fn -> Web.connect(address) end
      end

      assert TestProxy.heads(proxy) == []
    end

    test "sends the host that the URL parser gives" do
      proxy = TestProxy.start(refuse: true)
      set_env(:proxy, tcp: proxy.url)

      for {address, authority} <- [
            {"Example.COM:80", "example.com:80"},
            {"0x7f.1:80", "127.0.0.1:80"},
            {"[0:0::1]:80", "[::1]:80"},
            {%{hostname: "::1", port: 80}, "[::1]:80"},
            {[hostname: "ex%61mple.test", port: 7], "example.test:7"}
          ] do
        socket = Web.connect(address)

        assert {:rejected, %TypeError{cause: {:proxy, {:status, 403}}}} =
                 Promise.wait(socket.opened)

        assert List.last(TestProxy.heads(proxy)) == connect_head(authority)
      end
    end

    property "the request CONNECT has one line for the host, and a host of the URL parser" do
      proxy = TestProxy.start(refuse: true)
      set_env(:proxy, tcp: proxy.url)
      chars = ~c"aZ09.-_:@/[]% \r\n\0\t#?\\"

      check all(
              host <- string(chars, max_length: 12),
              form <- member_of([:text, :map, :keyword]),
              max_runs: 200
            ) do
        address =
          case form do
            :text -> "#{host}:80"
            :map -> %{hostname: host, port: 80}
            :keyword -> [hostname: host, port: 80]
          end

        heads = TestProxy.heads(proxy)

        try do
          Web.connect(address)
        rescue
          error in TypeError -> assert error.message == "SocketError: invalid address"
        else
          socket ->
            assert {:rejected, _error} = Promise.wait(socket.opened)
            assert [head] = TestProxy.heads(proxy) -- heads

            assert ["CONNECT " <> request_line, "Host: " <> authority, "", ""] =
                     String.split(head, "\r\n")

            assert request_line == authority <> " HTTP/1.1"
            name = String.replace_suffix(authority, ":80", "")
            refute String.contains?(name, ["\r", "\n", "\0", " ", "/", "@"])
            assert Web.URL.hostname(Web.URL.new("http://#{name}/")) == name
        end
      end
    end
  end

  describe "the setting" do
    test "is read when a connection opens: a connection that is open keeps its path",
         %{tls_port: tls_port} do
      # The shared HTTP/2 connection stays open after its request.
      use_protocols([:http2])
      first = TestProxy.start()
      second = TestProxy.start()
      url = "https://localhost:#{tls_port}/"

      set_env(:proxy, first.url)
      assert {"GET /? ", _version, _entry} = fetch_text(url)

      # The connection stays open, and goes through the first proxy.
      Application.put_env(:web, :proxy, second.url)
      assert {"GET /? ", _version, entry} = fetch_text(url)
      assert entry.connect_start == entry.fetch_start
      assert {length(TestProxy.heads(first)), TestProxy.heads(second)} == {1, []}

      # A new connection reads the setting.
      restart_pools()
      assert {"GET /? ", _version, _entry} = fetch_text(url)
      assert {length(TestProxy.heads(first)), length(TestProxy.heads(second))} == {1, 1}

      Application.put_env(:web, :proxy, nil)
      restart_pools()
      assert {"GET /? ", _version, _entry} = fetch_text(url)
      assert {length(TestProxy.heads(first)), length(TestProxy.heads(second))} == {1, 1}
    end

    test "no_proxy of a keyword list gives the hosts with no proxy", %{tls_port: tls_port} do
      proxy = TestProxy.start()
      url = "https://localhost:#{tls_port}/"

      for no_proxy <- ["localhost", ["other.test", "LOCALHOST:#{tls_port}"], " * "] do
        restart_pools()
        Application.put_env(:web, :proxy, https: proxy.url, no_proxy: no_proxy)
        assert {"GET /? ", _version, _entry} = fetch_text(url)
      end

      assert TestProxy.heads(proxy) == []

      # The port of an entry is not the port of the host, a name is not an
      # address, and a name with a dot at its start is for the subdomains.
      for no_proxy <- ["localhost:1", "127.0.0.1", ".localhost"] do
        restart_pools()
        Application.put_env(:web, :proxy, https: proxy.url, no_proxy: no_proxy)
        assert {"GET /? ", _version, _entry} = fetch_text(url)
      end

      assert length(TestProxy.heads(proxy)) == 3
    end

    test ":system, the default, never uses a proxy for a host of the machine",
         %{port: port, tls_port: tls_port} do
      Application.delete_env(:web, :proxy)
      assert Application.get_env(:web, :proxy, :system) == :system

      env = System.get_env()

      for kind <- [:http, :https, :tcp] do
        for host <- ["localhost", "127.0.0.1", "a.localhost"] do
          assert Proxy.route(kind, host, port) == nil
        end

        assert Proxy.route(kind, "example.com", 443) ==
                 Proxy.route(:system, kind, "example.com", 443, env)
      end

      # The variables of the machine can give a proxy for `https:`.
      assert {"GET /? ", _version, _entry} = fetch_text("http://localhost:#{port}/")
      assert {"GET /? ", _version, _entry} = fetch_text("https://localhost:#{tls_port}/")
    end
  end

  describe "a response with the status 407" do
    test "of the proxy is a network error, with the opaque entry" do
      proxy = TestProxy.start(credentials: "user:password")
      set_env(:proxy, "http://user:other@127.0.0.1:#{proxy.port}")

      for method <- ["GET", "HEAD", "POST"] do
        promise = fetch("http://origin.test/", method: method)
        assert {_error, {:proxy, {:status, 407}}} = failure(promise)
      end

      assert [_get, _head, _post] = TestProxy.heads(proxy)
      assert [_get, _head, _post] = entries = Performance.get_entries_by_type("resource")

      for entry <- entries do
        assert entry.response_status == 0
        assert entry.next_hop_protocol == ""
      end
    end

    test "closes the connection at once: the process does not read the body" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      set_env(:proxy, "127.0.0.1:#{port}")
      promise = fetch("http://origin.test/")
      {:ok, server} = :gen_tcp.accept(listener, 1_000)
      _head = head(server, "")

      :ok =
        :gen_tcp.send(
          server,
          "HTTP/1.1 407 Proxy Authentication Required\r\ncontent-length: 100\r\n\r\nten bytes."
        )

      assert {_error, {:proxy, {:status, 407}}} = failure(promise)
      # The process keeps its promise for some time after the response:
      # the connection does not stay open for that time.
      assert {:error, :closed} = :gen_tcp.recv(server, 0, 1_000)
    end

    test "of the server is a network error, and the next request has a connection",
         %{port: port} do
      for protocols <- [[:http1], [:http2]] do
        use_protocols(protocols)
        url = "http://127.0.0.1:#{port}/407"

        for method <- ["GET", "HEAD"] do
          assert {_error, {:proxy, {:status, 407}}} = failure(fetch(url, method: method))
        end

        assert {"GET /? ", _version, entry} = fetch_text("http://127.0.0.1:#{port}/")
        assert entry.response_status == 200
      end
    end
  end

  describe "a failure before the tunnel is open" do
    # The proxy sends an interim answer, and then no final answer. The
    # setting `connect_timeout` is 30 seconds: the setting
    # `headers_timeout` stops the wait from the send of CONNECT.
    test "the answer has the time of headers_timeout", %{tls_port: tls_port} do
      set_env(:headers_timeout, 100)
      set_env(:connect_timeout, 30_000)
      proxy = TestProxy.start(answer: "HTTP/1.1 100 Continue\r\n\r\n")
      set_env(:proxy, proxy.url)

      assert {%TypeError{}, {:proxy, :headers_timeout}} =
               failure(fetch("https://localhost:#{tls_port}/"))

      socket = Web.connect("localhost:#{tls_port}")

      assert {%TypeError{message: "SocketError: connection failed: " <> text},
              {:proxy, :headers_timeout}} = failure(socket.opened)

      assert text == "the proxy did not answer in time"

      assert TestProxy.heads(proxy) == [
               connect_head("localhost:#{tls_port}"),
               connect_head("localhost:#{tls_port}")
             ]
    end

    test "a value of headers_timeout that is not valid fails before the connect to the proxy" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      set_env(:proxy, "http://127.0.0.1:#{port}")
      set_env(:headers_timeout, :none)

      socket = Web.connect("localhost:7")
      assert {%TypeError{}, %ArgumentError{message: message}} = failure(socket.opened)
      assert message =~ ":headers_timeout"
      assert :gen_tcp.accept(listener, 0) == {:error, :timeout}
      :gen_tcp.close(listener)
    end

    test "is a network error with the cause {:proxy, reason}", %{tls_port: tls_port} do
      url = "https://localhost:#{tls_port}/"
      {_address, closed} = closed()

      set_env(:proxy, "127.0.0.1:#{closed}")
      assert {_error, {:proxy, :econnrefused}} = failure(fetch(url))

      proxy = TestProxy.start(credentials: "user:password")
      set_env(:proxy, proxy.url)
      assert {_error, {:proxy, {:status, 407}}} = failure(fetch(url))

      set_env(:proxy, TestProxy.start(refuse: true).url)
      assert {_error, {:proxy, {:status, 403}}} = failure(fetch(url))

      set_env(:proxy, TestProxy.start(answer: "nonsense\r\n").url)
      assert {_error, {:proxy, {:http_error, "nonsense\r\n"}}} = failure(fetch(url))

      set_env(:proxy, "socks5://127.0.0.1:1080")
      assert {_error, {:proxy, {:unsupported_scheme, "socks5"}}} = failure(fetch(url))

      set_env(:proxy, :not_a_setting)
      assert {_error, {:proxy, :invalid_setting}} = failure(fetch(url))

      set_env(:proxy, TestProxy.start(refuse: true).url)
      socket = Web.connect("localhost:7")

      assert {%TypeError{message: "SocketError: connection failed: " <> text},
              {:proxy, {:status, 403}}} = failure(socket.opened)

      assert text == "the proxy answered with the status 403"
    end

    test "does not show the password of the proxy", %{tls_port: tls_port} do
      password = "pass-word-123"
      proxy = TestProxy.start(credentials: "user:other")
      url = "http://user:#{password}@127.0.0.1:#{proxy.port}"
      set_env(:proxy, url)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {error, {:proxy, {:status, 407}}} =
                   failure(fetch("https://localhost:#{tls_port}/"))

          refute inspect(error) =~ password

          socket = Web.connect("localhost:7")
          {error, _cause} = failure(socket.opened)
          refute inspect(error) =~ password
        end)

      refute log =~ password
      refute log =~ Base.encode64("user:#{password}")
    end
  end

  # ---------------------------------------------------------------------------
  # The servers and the reads
  # ---------------------------------------------------------------------------

  defp closed do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    {{127, 0, 0, 1}, port}
  end

  # A TCP server for one connection: the handler gets the socket. Returns
  # the port, and the place of the server for the routes of the proxy.
  defp tcp_server(handler) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    pid =
      spawn_link(fn ->
        with {:ok, socket} <- :gen_tcp.accept(listener) do
          handler.(socket)
          :gen_tcp.shutdown(socket, :write)
          drain(socket)
        end
      end)

    :ok = :gen_tcp.controlling_process(listener, pid)
    {port, {{127, 0, 0, 1}, port}}
  end

  # A TLS server for the name `localhost`, for one connection.
  defp tls_server(handler) do
    options = [ip: {127, 0, 0, 1}] ++ server_tls_options()
    {:ok, listener} = :ssl.listen(0, options)
    {:ok, {_address, port}} = :ssl.sockname(listener)

    pid =
      spawn_link(fn ->
        with {:ok, socket} <- :ssl.transport_accept(listener),
             {:ok, socket} <- :ssl.handshake(socket, 5_000) do
          handler.(socket)
          :ssl.close(socket)
        end
      end)

    :ok = :ssl.controlling_process(listener, pid)
    port
  end

  defp server_tls_options do
    [
      certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
      keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
      mode: :binary,
      active: false
    ]
  end

  # Sends back each byte, until the client sends the end of its data.
  defp echo(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} ->
        :gen_tcp.send(socket, data)
        echo(socket)

      {:error, _closed} ->
        :ok
    end
  end

  defp drain(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _data} -> drain(socket)
      {:error, _closed} -> :gen_tcp.close(socket)
    end
  end

  # The bytes that the server gets, up to the end of a head.
  defp head(server, acc) do
    if String.ends_with?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, data} = :gen_tcp.recv(server, 0, 1_000)
      head(server, acc <> data)
    end
  end

  # The next events of a connection in the passive mode.
  defp next(conn) do
    socket = Conn.get_socket(conn)
    :ok = :inet.setopts(socket, active: :once)

    receive do
      {:tcp, ^socket, _data} = message -> Conn.stream(conn, message)
    after
      1_000 -> flunk("no message of the socket")
    end
  end

  defp read_after_write(socket, data) do
    writer = Web.WritableStream.get_writer(socket.writable)
    assert :ok = await(WritableStreamDefaultWriter.write(writer, data))
    reader = Web.ReadableStream.get_reader(socket.readable)
    read_line(reader, byte_size(data))
  end

  defp read_line(reader, size \\ nil, acc \\ "") do
    %{value: value} = await(ReadableStreamDefaultReader.read(reader))
    acc = acc <> to_string(value)

    if (size == nil and String.ends_with?(acc, "\r\n")) or byte_size(acc) == size,
      do: acc,
      else: read_line(reader, size, acc)
  end

  defp read_all(reader, acc) do
    case await(ReadableStreamDefaultReader.read(reader)) do
      %{done: true} -> acc
      %{value: value} -> read_all(reader, acc <> to_string(value))
    end
  end
end
