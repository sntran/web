defmodule Web.Socket.ProxyTest do
  # The HTTP proxy of the connections of the library, alone: the setting,
  # the environment variables, the list `no_proxy`, the proxy URL, and the
  # connect through a proxy. The tests give the setting and the variables
  # as arguments: they do not change the setting of the application or
  # the environment of the operating system, thus they run at the same
  # time as other tests.
  use ExUnit.Case, async: true
  use ExUnitProperties

  # The handshakes that fail write notices of `:ssl` to the log.
  @moduletag :capture_log

  alias Web.Socket.Proxy
  alias Web.Socket.Transport
  alias Web.Test.Cost
  alias Web.TestCertificates
  alias Web.TestProxy

  setup_all do
    root = TestCertificates.root("Proxy Test CA")
    origin = TestCertificates.server(root, names: ["origin.test"])
    address = TestCertificates.server(root, addresses: [{10, 9, 8, 7}])
    proxy_address = TestCertificates.server(root, addresses: [{127, 0, 0, 1}])

    %{
      trust: [cacerts: [root.cert]],
      origin: origin,
      address: address,
      proxy_address: proxy_address
    }
  end

  defp route(setting, kind, host, port \\ 443, env \\ %{}),
    do: Proxy.route(setting, kind, host, port, env)

  defp proxy_host(%{host: host, port: port}), do: {host, port}
  defp proxy_host(other), do: other

  describe "the setting" do
    test "nil gives no proxy, and a URL is the proxy of each connection" do
      for kind <- [:http, :https, :tcp] do
        assert route(nil, kind, "example.com") == nil
        assert route("", kind, "example.com") == nil

        assert proxy_host(route("http://proxy.test:3128", kind, "example.com")) ==
                 {"proxy.test", 3128}

        # The rule of the hosts of the machine is only for `:system`.
        assert proxy_host(route("proxy.test:3128", kind, "localhost")) == {"proxy.test", 3128}
      end
    end

    test "a keyword list gives the proxy of each kind of connection, and no_proxy" do
      setting = [http: "a.test:1", https: "b.test:2", tcp: "c.test:3", no_proxy: "skip.test"]
      assert proxy_host(route(setting, :http, "example.com")) == {"a.test", 1}
      assert proxy_host(route(setting, :https, "example.com")) == {"b.test", 2}
      assert proxy_host(route(setting, :tcp, "example.com")) == {"c.test", 3}
      assert route(setting, :https, "skip.test") == nil
      assert route(setting, :https, "www.skip.test") == nil

      # A kind with no URL, or with an empty URL, has no proxy.
      assert route([https: "b.test:2"], :http, "example.com") == nil
      assert route([http: nil, https: ""], :https, "example.com") == nil

      # `no_proxy` can be a list of texts.
      setting = [https: "b.test:2", no_proxy: ["one.test", "two.test, three.test"]]
      assert route(setting, :https, "three.test") == nil
      assert proxy_host(route(setting, :https, "four.test")) == {"b.test", 2}
    end

    test "a setting that is not correct gives an error" do
      for setting <- [
            42,
            :other,
            %{https: "b.test:2"},
            [ftp: "b.test:2"],
            [https: 2],
            [no_proxy: 1],
            [no_proxy: ["a.test", 1]],
            ["b.test"]
          ] do
        assert route(setting, :https, "example.com") == {:error, :invalid_setting}
      end
    end
  end

  describe "the environment variables" do
    test "http_proxy has only its name in lower case" do
      assert route(:system, :http, "example.com", 80, %{"HTTP_PROXY" => "a.test:1"}) == nil

      env = %{"http_proxy" => "a.test:1", "HTTP_PROXY" => "b.test:2"}
      assert proxy_host(route(:system, :http, "example.com", 80, env)) == {"a.test", 1}
    end

    test "https_proxy comes before HTTPS_PROXY, and all_proxy is for a kind with no variable" do
      env = %{"https_proxy" => "a.test:1", "HTTPS_PROXY" => "b.test:2", "all_proxy" => "c.test:3"}
      assert proxy_host(route(:system, :https, "example.com", 443, env)) == {"a.test", 1}

      env = Map.delete(env, "https_proxy")
      assert proxy_host(route(:system, :https, "example.com", 443, env)) == {"b.test", 2}

      env = %{"all_proxy" => "c.test:3", "ALL_PROXY" => "d.test:4"}
      assert proxy_host(route(:system, :https, "example.com", 443, env)) == {"c.test", 3}
      assert proxy_host(route(:system, :http, "example.com", 80, env)) == {"c.test", 3}
      assert proxy_host(route(:system, :tcp, "example.com", 25, env)) == {"c.test", 3}

      env = %{"ALL_PROXY" => "d.test:4", "https_proxy" => "a.test:1"}
      assert proxy_host(route(:system, :tcp, "example.com", 25, env)) == {"d.test", 4}

      # A variable with no value is not set.
      env = %{"https_proxy" => "", "HTTPS_PROXY" => "b.test:2", "all_proxy" => ""}
      assert proxy_host(route(:system, :https, "example.com", 443, env)) == {"b.test", 2}
      assert route(:system, :tcp, "example.com", 25, env) == nil
      assert route(:system, :https, "example.com", 443, %{}) == nil
    end

    test "no_proxy comes before NO_PROXY" do
      env = %{"all_proxy" => "c.test:3", "no_proxy" => "a.test", "NO_PROXY" => "b.test"}
      assert route(:system, :tcp, "a.test", 25, env) == nil
      assert proxy_host(route(:system, :tcp, "b.test", 25, env)) == {"c.test", 3}

      env = Map.delete(env, "no_proxy")
      assert route(:system, :tcp, "b.test", 25, env) == nil
      assert proxy_host(route(:system, :tcp, "a.test", 25, env)) == {"c.test", 3}
    end

    test "a host of the machine never uses a proxy" do
      env = %{"all_proxy" => "c.test:3"}

      for host <- [
            "localhost",
            "LOCALHOST",
            "app.localhost",
            "127.0.0.1",
            "127.200.1.2",
            "[::1]",
            "::1",
            {127, 0, 0, 1},
            {0, 0, 0, 0, 0, 0, 0, 1}
          ] do
        assert route(:system, :tcp, host, 25, env) == nil
      end

      for host <- ["localhost.test", "127.test", "128.0.0.1", "[::2]", {10, 0, 0, 1}, "::"] do
        assert proxy_host(route(:system, :tcp, host, 25, env)) == {"c.test", 3}
      end
    end

    # A name with a dot at its end is the same host as the name with no dot.
    test "a host of the machine with a dot at its end never uses a proxy" do
      env = %{"all_proxy" => "c.test:3"}

      for host <- ["localhost.", "LOCALHOST.", "app.localhost."] do
        assert route(:system, :tcp, host, 25, env) == nil
      end

      assert proxy_host(route(:system, :tcp, "localhost.test.", 25, env)) == {"c.test", 3}
    end

    test "the default setting :system reads the environment of the operating system" do
      # The test reads the environment, and does not change it.
      env = System.get_env()

      for kind <- [:http, :https, :tcp], host <- ["localhost", "example.com"] do
        assert Proxy.route(:system, kind, host, 443, :os) ==
                 Proxy.route(:system, kind, host, 443, env)
      end
    end
  end

  describe "no_proxy" do
    test "gives the entries of the list" do
      text =
        " Example.COM , .sub.test,*.star.test, * ,10.0.0.0/8,10.1.2.3:8080, ::1 ,[fd00::/8]:443," <>
          "[::2],fd00::/129,10.0.0.0/x,10.0.0.0/-1,host:port,host:99999,[::1,:80,,host:443"

      assert Proxy.no_proxy(text) == [
               {:name, ".example.com", "example.com", nil},
               {:name, ".sub.test", nil, nil},
               {:name, ".star.test", nil, nil},
               {:all, nil},
               {:block, {10, 0, 0, 0}, 8, nil},
               {:block, {10, 1, 2, 3}, 32, 8080},
               {:block, {0, 0, 0, 0, 0, 0, 0, 1}, 128, nil},
               {:block, {0xFD00, 0, 0, 0, 0, 0, 0, 0}, 8, 443},
               {:block, {0, 0, 0, 0, 0, 0, 0, 2}, 128, nil},
               # An entry that is not a block is a name. It matches no host.
               {:name, ".fd00::/129", "fd00::/129", nil},
               {:name, ".10.0.0.0/x", "10.0.0.0/x", nil},
               {:name, ".10.0.0.0/-1", "10.0.0.0/-1", nil},
               {:name, ".host", "host", 443}
             ]
    end

    test "a dot at the end of an entry or of a host has no effect" do
      assert Proxy.no_proxy("b.test., .sub.test., *.star.test.:80") == [
               {:name, ".b.test", "b.test", nil},
               {:name, ".sub.test", nil, nil},
               {:name, ".star.test", nil, 80}
             ]

      env = %{"all_proxy" => "c.test:3", "no_proxy" => "a.test,.sub.test.,b.test."}

      for host <- ["a.test.", "A.TEST.", "x.a.test.", "x.sub.test", "x.sub.test.", "b.test"] do
        assert route(:system, :https, host, 443, env) == nil
      end

      for host <- ["sub.test.", "c.test.", "a.test.x."] do
        assert proxy_host(route(:system, :https, host, 443, env)) == {"c.test", 3}
      end
    end

    test "the entry \".\" is the root of DNS, and matches no host" do
      assert Proxy.no_proxy(".,*.") == []

      env = %{"all_proxy" => "c.test:3", "no_proxy" => "."}
      assert proxy_host(route(:system, :https, "example.com.", 443, env)) == {"c.test", 3}
    end

    property "a dot at the end of the name of an entry or of the host has no effect" do
      check all(
              name <- domain(),
              host <- one_of([constant(name), map(label(), &(&1 <> "." <> name)), domain()]),
              entry_dot <- member_of(["", "."]),
              host_dot <- member_of(["", "."])
            ) do
        env = %{"all_proxy" => "c.test:3", "no_proxy" => name <> entry_dot}
        expected = route(:system, :https, host, 443, %{env | "no_proxy" => name})

        assert route(:system, :https, host <> host_dot, 443, env) == expected
      end
    end

    property "a name matches the host with the name, each subdomain, and no other host" do
      check all(
              name <- domain(),
              label <- label(),
              other <- domain(),
              other != name
            ) do
        entries = Proxy.no_proxy(name)
        assert Proxy.no_proxy_match?(entries, name, 443)
        assert Proxy.no_proxy_match?(entries, label <> "." <> name, 443)
        refute Proxy.no_proxy_match?(entries, label <> name, 443)

        assert Proxy.no_proxy_match?(entries, other, 443) ==
                 String.ends_with?(other, "." <> name)
      end
    end

    property "a name with a dot or with *. at its start matches only the subdomains" do
      check all(
              name <- domain(),
              label <- label(),
              prefix <- member_of([".", "*."])
            ) do
        entries = Proxy.no_proxy(prefix <> name)
        refute Proxy.no_proxy_match?(entries, name, 443)
        assert Proxy.no_proxy_match?(entries, label <> "." <> name, 443)
        refute Proxy.no_proxy_match?(entries, label <> name, 443)
      end
    end

    property "* matches each host" do
      check all(
              host <- one_of([domain(), map(ipv4(), &text/1), map(ipv6(), &text/1)]),
              port <- integer(0..65_535)
            ) do
        assert Proxy.no_proxy_match?(Proxy.no_proxy("*"), host, port)
      end
    end

    property "a block matches each address with the same first bits, and no name" do
      check all({network, address, size} <- block()) do
        expected = prefix(network, size) == prefix(address, size)
        entries = Proxy.no_proxy(text(network) <> "/#{size}")
        assert Proxy.no_proxy_match?(entries, text(address), 443) == expected

        # An address with no size is a block of each bit.
        assert Proxy.no_proxy_match?(Proxy.no_proxy(text(network)), text(address), 443) ==
                 (network == address)

        refute Proxy.no_proxy_match?(entries, "example.com", 443)
      end
    end

    property "a port limits an entry to that port" do
      check all(
              {entry, host} <-
                one_of([
                  map(domain(), &{&1, &1}),
                  map(ipv4(), &{text(&1), text(&1)}),
                  map(ipv6(), &{"[" <> text(&1) <> "]", text(&1)}),
                  constant({"*", "example.com"})
                ]),
              port <- integer(0..65_535),
              other <- integer(0..65_535),
              other != port
            ) do
        entries = Proxy.no_proxy("#{entry}:#{port}")
        assert Proxy.no_proxy_match?(entries, host, port)
        refute Proxy.no_proxy_match?(entries, host, other)
      end
    end

    property "the case of a letter, the spaces, and the empty entries have no effect" do
      check all(
              names <- list_of(domain(), min_length: 1, max_length: 4),
              host <- one_of([member_of(names), domain()]),
              spaces <- list_of(member_of(["", " ", "\t", " ,"]), length: length(names))
            ) do
        clean = Proxy.no_proxy(Enum.join(names, ","))

        noisy =
          names
          |> Enum.zip(spaces)
          |> Enum.map_join(",", fn {name, space} -> space <> String.upcase(name) <> space end)

        assert Proxy.no_proxy_match?(Proxy.no_proxy(noisy), host, 443) ==
                 Proxy.no_proxy_match?(clean, host, 443)

        assert Proxy.no_proxy_match?(clean, host, 443) ==
                 Enum.any?(names, &(host == &1 or String.ends_with?(host, "." <> &1)))
      end
    end
  end

  describe "the proxy URL" do
    test "has the scheme http: and the port 80 when it has none" do
      assert %{host: "proxy.test", port: 80, authorization: nil} = Proxy.parse("proxy.test")
      assert %{host: "proxy.test", port: 8080} = Proxy.parse("http://proxy.test:8080/path")
      assert %{host: "::1", port: 3128} = Proxy.parse("[::1]:3128")
      assert %{host: "10.0.0.1", port: 80} = Proxy.parse("http://10.0.0.1")
    end

    test "gives the header Proxy-Authorization with the user and the password" do
      proxy = Proxy.parse("http://us%65r%40x:pa%3as%zzs@proxy.test")
      assert Proxy.authorization(proxy) == "Basic " <> Base.encode64("user@x:pa:s%zzs")

      proxy = Proxy.parse("user@proxy.test")
      assert Proxy.authorization(proxy) == "Basic " <> Base.encode64("user:")

      assert Proxy.authorization(Proxy.parse("proxy.test")) == nil
    end

    test "gives an error for a different scheme, and for a URL that is not valid" do
      assert Proxy.parse("https://user:secret@proxy.test") ==
               {:error, {:unsupported_scheme, "https"}}

      assert Proxy.parse("socks5://user:secret@proxy.test:1080") ==
               {:error, {:unsupported_scheme, "socks5"}}

      assert Proxy.parse("http://user:secret@[proxy") == {:error, :invalid_url}
      assert Proxy.parse("http://user:secret@:3128") == {:error, :invalid_url}

      assert route("socks5://proxy.test", :tcp, "example.com") ==
               {:error, {:unsupported_scheme, "socks5"}}
    end

    test "does not show the password" do
      proxy = route("http://user:s3cret@proxy.test:3128", :https, "example.com")
      text = inspect(proxy, limit: :infinity, printable_limit: :infinity)
      refute text =~ "s3cret"
      refute text =~ Base.encode64("user:s3cret")
      assert Proxy.authorization(proxy) == "Basic " <> Base.encode64("user:s3cret")
    end

    test "a new text of the setting gives its new proxy, also after many texts" do
      for port <- 1..40 do
        assert proxy_host(route("proxy.test:#{port}", :tcp, "example.com")) ==
                 {"proxy.test", port}

        entries = "a#{port}.test"
        assert route([tcp: "proxy.test:1", no_proxy: entries], :tcp, "a#{port}.test") == nil
      end

      # The first texts are in the cache no more: their parse gives the same.
      assert proxy_host(route("proxy.test:1", :tcp, "example.com")) == {"proxy.test", 1}
    end
  end

  describe "credentials/1" do
    # The percent-decode of the URL Standard, with a regular expression: a
    # `%` and two hex digits become one byte, and each other byte stays.
    defp percent_decode(text),
      do:
        Regex.replace(~r/%([0-9A-Fa-f]{2})/, text, fn _match, hex ->
          <<String.to_integer(hex, 16)>>
        end)

    defp userinfo do
      ["%", "4", "1", "e", "F", "g", "a", " ", ":", "@", "\u20AC"]
      |> member_of()
      |> list_of(max_length: 12)
      |> map(&Enum.join/1)
    end

    property "the value has the user and the password, percent-decoded" do
      check all(user <- userinfo(), password <- userinfo()) do
        url = "http://h/" |> Web.URL.new() |> Web.URL.username(user) |> Web.URL.password(password)

        case Proxy.credentials(url) do
          nil ->
            assert {url.username, url.password} == {"", ""}

          value ->
            decoded = percent_decode(url.username) <> ":" <> percent_decode(url.password)
            assert value.() == "Basic " <> Base.encode64(decoded)
        end
      end
    end

    # A URL can be long, and the user and the password can be most of it:
    # the decode costs time that is linear in their size.
    test "the cost is linear in the size of the password" do
      cost = fn size ->
        url = Web.URL.new("http://user:" <> :binary.copy("a%41", div(size, 4)) <> "@h/")
        Cost.reductions(fn -> Proxy.credentials(url) end)
      end

      small = cost.(32_768)
      large = cost.(65_536)
      assert large < small * 2.5, "#{small} reductions, then #{large} for two times the size"
    end
  end

  describe "connect/4" do
    test "connects directly with no proxy, and gives the cause of a setting that is not correct" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)

      assert {:ok, socket, times} = Proxy.connect(nil, "127.0.0.1", port, [])
      assert times.secure_start == 0.0
      assert {:ok, _server} = :gen_tcp.accept(listener, 1_000)
      Transport.close(socket)

      assert Proxy.connect({:error, :invalid_setting}, "127.0.0.1", port, []) ==
               {:error, {:proxy, :invalid_setting}}
    end

    test "opens a tunnel, and relays the bytes in the two directions" do
      {origin, _listener} = echo_server()
      proxy = TestProxy.start(credentials: "user:pa ss", routes: %{"origin.test:7" => origin})
      route = Proxy.parse("http://user:pa%20ss@127.0.0.1:#{proxy.port}")

      assert {:ok, socket, times} = Proxy.connect(route, "origin.test", 7, timeout: 5_000)
      assert :ok = Transport.send(socket, "ping")
      assert Transport.recv(socket, 4, 5_000) == {:ok, "ping"}

      assert TestProxy.heads(proxy) == [
               "CONNECT origin.test:7 HTTP/1.1\r\nHost: origin.test:7\r\n" <>
                 "Proxy-Authorization: Basic #{Base.encode64("user:pa ss")}\r\n\r\n"
             ]

      assert times.connect_start >= times.lookup_end
      assert times.connect_end > times.connect_start
      assert times.secure_start == 0.0

      assert Transport.getopts(socket, [:packet, :active, :mode]) ==
               {:ok, [packet: 0, active: false, mode: :binary]}

      Transport.close(socket)
    end

    test "gives an IPv6 address with brackets in the request, and no header with no user" do
      proxy = TestProxy.start(answer: "HTTP/1.1 200 OK\r\n\r\n", routes: %{"[::1]:7" => closed()})
      route = Proxy.parse(proxy.url)

      for host <- ["[::1]", {0, 0, 0, 0, 0, 0, 0, 1}] do
        assert {:error, {:proxy, {:status, 502}}} = Proxy.connect(route, host, 7, [])
      end

      assert TestProxy.heads(proxy) ==
               List.duplicate("CONNECT [::1]:7 HTTP/1.1\r\nHost: [::1]:7\r\n\r\n", 2)
    end

    # Audit M-4, the second guard: `Web.connect/2` refuses such a host
    # first.
    test "sends no request for a host with CR, LF, NUL, or a space" do
      proxy = TestProxy.start(answer: "HTTP/1.1 200 OK\r\n\r\n")
      route = Proxy.parse("http://user:secret@127.0.0.1:#{proxy.port}")

      for host <- ["a\r\nX-Injected: yes", "a\nb", "a\rb", "a\0b", "a b"] do
        assert Proxy.connect(route, host, 7, []) == {:error, {:proxy, :invalid_host}}
      end

      assert TestProxy.heads(proxy) == []
    end

    test "a peer that sends first: its bytes in the packet of the answer stay" do
      {origin, _listener} = echo_server("220 ready\r\n")
      proxy = TestProxy.start(greeting: true, routes: %{"origin.test:25" => origin})

      assert {:ok, socket, _times} =
               Proxy.connect(Proxy.parse(proxy.url), "origin.test", 25, timeout: 5_000)

      assert Transport.recv(socket, 11, 5_000) == {:ok, "220 ready\r\n"}
      Transport.close(socket)
    end

    test "ignores the framing of a 2xx answer, and reads the 1xx answers before it" do
      {origin, _listener} = echo_server("hello")

      answer =
        "HTTP/1.1 100 Continue\r\nx-a: 1\r\n\r\n" <>
          "HTTP/1.0 299 Fine\r\ncontent-length: 2\r\ntransfer-encoding: chunked\r\n\r\n"

      proxy =
        TestProxy.start(answer: answer, greeting: true, routes: %{"origin.test:7" => origin})

      assert {:ok, socket, _times} = Proxy.connect(Proxy.parse(proxy.url), "origin.test", 7, [])
      assert Transport.recv(socket, 5, 5_000) == {:ok, "hello"}
      Transport.close(socket)
    end

    test "connects to the proxy with no tunnel for :forward" do
      proxy = TestProxy.start()

      options = [forward: true, tcp_options: [keepalive: true]]

      assert {:ok, socket, _times} =
               Proxy.connect(Proxy.parse(proxy.url), "origin.test", 80, options)

      assert TestProxy.heads(proxy) == []
      assert Transport.getopts(socket, [:keepalive]) == {:ok, [keepalive: true]}

      assert :ok =
               Transport.send(
                 socket,
                 "GET http://127.0.0.1:#{closed() |> elem(1)}/ HTTP/1.1\r\n\r\n"
               )

      assert {:ok, "HTTP/1.1 502 " <> _rest} = Transport.recv(socket, 0, 5_000)
      Transport.close(socket)
    end

    test "does the TLS handshake with the host in the tunnel", context do
      tls = tls_server(context.origin, alpn_preferred_protocols: ["h2"])
      proxy = TestProxy.start(routes: %{"origin.test:443" => tls})

      options = [tls: true, alpn: ["http/1.1", "h2"], tls_options: context.trust]

      assert {:ok, socket, times} =
               Proxy.connect(Proxy.parse(proxy.url), "origin.test", 443, options)

      assert_receive {:server_name, "origin.test", server}, 5_000
      assert Transport.tls?(socket)
      assert Transport.alpn(socket) == "h2"
      assert times.secure_start > times.connect_start
      assert times.connect_end > times.secure_start
      assert :ok = Transport.send(socket, "ping")
      assert :ssl.recv(server, 4, 5_000) == {:ok, "ping"}
      Transport.close(socket)

      # The option `:host` gives the name of the check.
      assert {:error, {:tls_alert, {:bad_certificate, _text}}} =
               Proxy.connect(
                 Proxy.parse(proxy.url),
                 "origin.test",
                 443,
                 [host: "other.test"] ++ options
               )

      # A failure of the handshake in the tunnel has the reason of `:ssl`.
      assert {:error, {:tls_alert, {:unknown_ca, _text}}} =
               Proxy.connect(Proxy.parse(proxy.url), "origin.test", 443, tls: true)
    end

    test "checks the certificate of a host that is an IP address against that address",
         context do
      # The proxy has the address 127.0.0.1, and the host 10.9.8.7.
      good = tls_server(context.address)
      bad = tls_server(context.proxy_address)
      routes = %{"10.9.8.7:443" => good, "10.9.8.7:444" => bad}
      proxy = TestProxy.start(routes: routes)
      options = [tls: true, tls_options: context.trust]

      for host <- ["10.9.8.7", {10, 9, 8, 7}] do
        assert {:ok, socket, _times} = Proxy.connect(Proxy.parse(proxy.url), host, 443, options)
        # An IP address is not a server name.
        assert_receive {:server_name, nil, _server}, 5_000
        Transport.close(socket)
      end

      assert {:error, {:tls_alert, {:bad_certificate, _text}}} =
               Proxy.connect(Proxy.parse(proxy.url), "10.9.8.7", 444, options)
    end

    test "gives the cause of a failure before the tunnel is open" do
      route = fn proxy -> Proxy.parse(proxy.url) end
      origin = %{"origin.test:7" => closed()}

      assert Proxy.connect(Proxy.parse("127.0.0.1:#{elem(closed(), 1)}"), "origin.test", 7, []) ==
               {:error, {:proxy, :econnrefused}}

      proxy = TestProxy.start(credentials: "user:password", routes: origin)

      assert Proxy.connect(route.(proxy), "origin.test", 7, []) ==
               {:error, {:proxy, {:status, 407}}}

      bad = Proxy.parse("http://user:wrong@127.0.0.1:#{proxy.port}")
      assert Proxy.connect(bad, "origin.test", 7, []) == {:error, {:proxy, {:status, 407}}}

      proxy = TestProxy.start(refuse: true)

      assert Proxy.connect(route.(proxy), "origin.test", 7, []) ==
               {:error, {:proxy, {:status, 403}}}

      for {answer, cause} <- [
            {"nonsense\r\n", {:http_error, "nonsense\r\n"}},
            {"HTTP/1.1 200 OK\r\nno colon\r\n\r\n", {:http_error, "no colon\r\n"}},
            {"GET / HTTP/1.1\r\n", {:http_request, :GET, {:abs_path, "/"}, {1, 1}}},
            {:close, :closed}
          ] do
        {listener_origin, _listener} = echo_server()
        proxy = TestProxy.start(answer: answer, routes: %{"origin.test:7" => listener_origin})
        assert Proxy.connect(route.(proxy), "origin.test", 7, []) == {:error, {:proxy, cause}}
      end

      # One time limit for the connect and the answer, also in the header
      # fields of the answer.
      for answer <- [:none, "HTTP/1.1 200 OK\r\n"] do
        routes = %{"origin.test:7" => elem(echo_server(), 0)}
        proxy = TestProxy.start(answer: answer, routes: routes)

        assert Proxy.connect(route.(proxy), "origin.test", 7, timeout: 50) ==
                 {:error, {:proxy, :timeout}}
      end
    end

    # The time of the answer starts at the send of CONNECT. An interim
    # answer, or a part of the head, does not start it again. The shorter
    # time gives the reason.
    test "the answer has the time of headers_timeout, also with no time of the connect" do
      route = fn proxy -> Proxy.parse(proxy.url) end

      for answer <- [:none, "HTTP/1.1 100 Continue\r\n\r\n", "HTTP/1.1 200 OK\r\n"],
          timeout <- [2_000, :infinity] do
        routes = %{"origin.test:7" => elem(echo_server(), 0)}
        proxy = TestProxy.start(answer: answer, routes: routes)
        options = [timeout: timeout, headers_timeout: 100]

        {time, result} =
          :timer.tc(
            fn -> Proxy.connect(route.(proxy), "origin.test", 7, options) end,
            :millisecond
          )

        assert result == {:error, {:proxy, :headers_timeout}}
        assert time >= 100 and time < 1_500
      end

      routes = %{"origin.test:7" => elem(echo_server(), 0)}
      proxy = TestProxy.start(answer: "HTTP/1.1 100 Continue\r\n\r\n", routes: routes)
      options = [timeout: 50, headers_timeout: 60_000]

      assert Proxy.connect(route.(proxy), "origin.test", 7, options) ==
               {:error, {:proxy, :timeout}}
    end

    test "the time limit is also for the TLS handshake", context do
      # The host does not answer.
      {origin, _listener} = echo_server(:silent)
      proxy = TestProxy.start(routes: %{"origin.test:443" => origin})
      options = [tls: true, tls_options: context.trust, timeout: 100]

      {time, result} =
        :timer.tc(fn -> Proxy.connect(Proxy.parse(proxy.url), "origin.test", 443, options) end)

      assert result == {:error, :timeout}
      # The default time of a handshake is 5 seconds.
      assert time < 2_000_000

      # No time limit.
      tls = tls_server(context.origin)
      proxy = TestProxy.start(routes: %{"origin.test:443" => tls})
      options = [tls: true, tls_options: context.trust, timeout: :infinity]

      assert {:ok, socket, _times} =
               Proxy.connect(Proxy.parse(proxy.url), "origin.test", 443, options)

      Transport.close(socket)
    end

    @tag :socket_backend
    property "reads the answer in each split of packets, and keeps the bytes after it" do
      check all(
              answer <- answer(),
              greeting <- binary(min_length: 1, max_length: 32),
              cuts <- list_of(integer(1..12), max_length: 10),
              max_runs: 50
            ) do
        pieces = cut(answer <> greeting, cuts)
        {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
        {:ok, port} = :inet.port(listener)
        test = self()

        # The socket back end counts each byte when it reads the byte from
        # the kernel. The inet driver counts a byte only when it gives the
        # byte to the process. Thus the test knows when the client read a
        # piece only with the socket back end.
        connect = fn host, port, options, timeout ->
          options = [inet_backend: :socket] ++ options

          with {:ok, socket} <- :gen_tcp.connect(host, port, options, timeout) do
            send(test, {:client, socket})
            {:ok, socket}
          end
        end

        task =
          Task.async(fn ->
            route = %{host: "127.0.0.1", port: port, authorization: nil}
            options = [connect_fun: connect, timeout: 5_000]
            {:ok, socket, _times} = Proxy.connect(route, "origin.test", 25, options)
            :ok = :gen_tcp.controlling_process(socket, test)
            socket
          end)

        {:ok, server} = :gen_tcp.accept(listener, 5_000)
        assert_receive {:client, client}, 5_000
        {:ok, "CONNECT origin.test:25 HTTP/1.1\r\n" <> _rest} = :gen_tcp.recv(server, 0, 5_000)

        # Each piece goes after the client read the piece before it: thus
        # the client gets each piece in its own read.
        Enum.reduce(pieces, 0, fn piece, sent ->
          :ok = :gen_tcp.send(server, piece)
          sent = sent + byte_size(piece)
          wait_read(client, sent, task.pid)
          sent
        end)

        socket = Task.await(task)
        assert :gen_tcp.recv(socket, byte_size(greeting), 5_000) == {:ok, greeting}
        :gen_tcp.close(socket)
        :gen_tcp.close(server)
        :gen_tcp.close(listener)
      end
    end

    property "an answer that is not 2xx is the error of its status" do
      check all(
              status <- integer(200..599),
              status not in 200..299,
              reason <- string(?a..?z, min_length: 1, max_length: 8),
              max_runs: 20
            ) do
        proxy =
          TestProxy.start(
            answer: "HTTP/1.1 #{status} #{reason}\r\n\r\n",
            routes: %{"origin.test:7" => elem(echo_server(), 0)}
          )

        assert Proxy.connect(Proxy.parse(proxy.url), "origin.test", 7, []) ==
                 {:error, {:proxy, {:status, status}}}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The servers
  # ---------------------------------------------------------------------------

  # A port of the loopback interface with no server.
  defp closed do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    {{127, 0, 0, 1}, port}
  end

  # A TCP server that sends its greeting, and then sends back each byte
  # that it gets, until the client closes the connection. A `:silent`
  # server sends nothing.
  defp echo_server(greeting \\ nil) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    pid = spawn_link(fn -> echo_accept(listener, greeting) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    {{{127, 0, 0, 1}, port}, listener}
  end

  defp echo_accept(listener, greeting) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      if is_binary(greeting), do: :gen_tcp.send(socket, greeting)
      echo(socket, greeting != :silent)
    end
  end

  defp echo(socket, echo?) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} ->
        if echo?, do: :gen_tcp.send(socket, data)
        echo(socket, echo?)

      {:error, _closed} ->
        :gen_tcp.close(socket)
    end
  end

  # A TLS server. It gives the server name of each handshake to the test
  # (`nil` with no Server Name Indication), and keeps each connection open.
  defp tls_server(certificate, options \\ []) do
    test = self()
    listen = [mode: :binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}] ++ options
    {:ok, listener} = :ssl.listen(0, TestCertificates.listen_options(certificate) ++ listen)
    {:ok, {_address, port}} = :ssl.sockname(listener)

    pid = spawn_link(fn -> tls_accept(listener, test) end)
    :ok = :ssl.controlling_process(listener, pid)
    {{127, 0, 0, 1}, port}
  end

  defp tls_accept(listener, test) do
    with {:ok, socket} <- :ssl.transport_accept(listener) do
      case :ssl.handshake(socket, 5_000) do
        {:ok, socket} -> send(test, {:server_name, server_name(socket), socket})
        {:error, _reason} -> :ok
      end

      tls_accept(listener, test)
    end
  end

  defp server_name(socket) do
    case :ssl.connection_information(socket, [:sni_hostname]) do
      {:ok, [sni_hostname: name]} when is_list(name) -> List.to_string(name)
      {:ok, _none} -> nil
    end
  end

  # The client read `sent` bytes, or it reads no more.
  defp wait_read(client, sent, pid) do
    case :inet.getstat(client, [:recv_oct]) do
      {:ok, [recv_oct: read]} when read >= sent -> :ok
      _other -> if Process.alive?(pid), do: wait_read(client, sent, pid), else: :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The generators
  # ---------------------------------------------------------------------------

  defp label, do: string([?a..?z, ?0..?9], min_length: 1, max_length: 6)

  defp domain do
    gen all(labels <- list_of(label(), min_length: 1, max_length: 3)) do
      Enum.join(labels, ".")
    end
  end

  defp ipv4, do: tuple({integer(0..255), integer(0..255), integer(0..255), integer(0..255)})

  defp ipv6 do
    word = one_of([constant(0), integer(0..65_535)])
    tuple({word, word, word, word, word, word, word, word})
  end

  defp text(address), do: address |> :inet.ntoa() |> List.to_string()

  # A network, an address with some of its first bits, and a size.
  defp block do
    gen all(
          network <- one_of([ipv4(), ipv6()]),
          bits = bit_size(prefix(network, :all)),
          size <- integer(0..bits),
          same <- integer(0..bits),
          other <- if(tuple_size(network) == 4, do: ipv4(), else: ipv6())
        ) do
      <<head::bitstring-size(^same), _rest::bitstring>> = prefix(network, :all)
      <<_head::bitstring-size(^same), tail::bitstring>> = prefix(other, :all)
      {network, address(<<head::bitstring, tail::bitstring>>, tuple_size(network)), size}
    end
  end

  defp prefix({_a, _b, _c, _d} = address, size),
    do: take(:erlang.list_to_binary(Tuple.to_list(address)), size)

  defp prefix(address, size),
    do: take(for(word <- Tuple.to_list(address), into: <<>>, do: <<word::16>>), size)

  defp take(bits, :all), do: bits

  defp take(bits, size) do
    <<head::bitstring-size(^size), _rest::bitstring>> = bits
    head
  end

  defp address(bits, 4), do: bits |> :erlang.binary_to_list() |> List.to_tuple()
  defp address(bits, 8), do: List.to_tuple(for <<word::16 <- bits>>, do: word)

  # The answer of a proxy: 1xx answers, and a 2xx answer with header
  # fields.
  defp answer do
    gen all(
          interim <- list_of(head(integer(100..199)), max_length: 2),
          final <- head(integer(200..299))
        ) do
      Enum.join(interim) <> final
    end
  end

  defp head(status) do
    gen all(
          status <- status,
          version <- member_of(["1.0", "1.1"]),
          reason <- string([?a..?z, ?A..?Z, ?\s], max_length: 12),
          fields <- list_of(field(), max_length: 4)
        ) do
      "HTTP/#{version} #{status} #{reason}\r\n" <> Enum.join(fields) <> "\r\n"
    end
  end

  defp field do
    gen all(
          name <-
            one_of([
              constant("content-length"),
              constant("transfer-encoding"),
              string(?a..?z, min_length: 1, max_length: 8)
            ]),
          value <- string(?!..?~, max_length: 16)
        ) do
      "#{name}: #{value}\r\n"
    end
  end

  defp cut(bytes, []), do: [bytes]

  defp cut(bytes, [size | sizes]) when size < byte_size(bytes) do
    <<piece::binary-size(^size), rest::binary>> = bytes
    [piece | cut(rest, sizes)]
  end

  defp cut(bytes, _sizes), do: [bytes]
end
