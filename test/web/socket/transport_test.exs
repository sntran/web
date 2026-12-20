defmodule Web.Socket.TransportTest do
  # The TCP and TLS client of the library, alone: the connect, the start of
  # TLS on an open socket, and each function on a socket. The tests change
  # the table of the hosts and the look-up of the system, thus they do not
  # run at the same time as other tests.
  use ExUnit.Case, async: false

  # The handshakes that fail write notices of `:ssl` to the log.
  @moduletag :capture_log

  alias Web.Socket.Transport
  alias Web.TestCertificates

  @loopback6 {0, 0, 0, 0, 0, 0, 0, 1}

  setup_all do
    root = TestCertificates.root("Transport Test CA")
    names = ["localhost", "multi.test"]
    server = TestCertificates.server(root, names: names, addresses: [{127, 0, 0, 1}])
    %{trust: [cacerts: [root.cert]], certificate: server}
  end

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port}
  end

  # A port of the loopback interface with no server.
  defp closed_port do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  # The result of the function, and the calls of the functions `mfas` that
  # the function made, in sequence. A process cannot trace its calls to
  # itself: another process calls the function. That process owns each
  # socket of the result until the end of the test.
  defp traced(mfas, fun) do
    session = :trace.session_create(:transport_test, self(), [])
    test = self()

    pid =
      spawn_link(fn ->
        receive do
          :go -> send(test, {:result, self(), fun.()})
        end

        receive do
          :stop -> :ok
        end
      end)

    1 = :trace.process(session, pid, true, [:call])

    # A trace is possible only for a module that is loaded.
    for {module, _function, _arity} = mfa <- mfas do
      Code.ensure_loaded!(module)
      1 = :trace.function(session, mfa, true, [])
    end

    send(pid, :go)

    try do
      assert_receive {:result, ^pid, result}, 10_000
      # Each trace message of the process is in the mailbox after this.
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
      {result, calls(pid)}
    after
      :trace.session_destroy(session)
    end
  end

  defp calls(pid) do
    receive do
      {:trace, ^pid, :call, call} -> [call | calls(pid)]
    after
      0 -> []
    end
  end

  defp connects(calls), do: for({_module, :connect, [host | _rest]} <- calls, do: host)

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  # A TLS server on 127.0.0.1, or on the address of the option `:ip`. It
  # gives the server name of each handshake to the test (`nil` with no
  # Server Name Indication), and keeps each connection open.
  defp tls_server(certificate, options \\ []) do
    test = self()
    {address, options} = Keyword.pop(options, :ip, {127, 0, 0, 1})
    listen = [mode: :binary, active: false, reuseaddr: true, ip: address] ++ options

    {:ok, listener} = :ssl.listen(0, TestCertificates.listen_options(certificate) ++ listen)
    {:ok, {_address, port}} = :ssl.sockname(listener)

    pid = spawn_link(fn -> tls_accept(listener, test, []) end)
    on_exit(fn -> send(pid, :stop) end)
    port
  end

  defp tls_accept(listener, test, sockets) do
    case :ssl.transport_accept(listener, 100) do
      {:ok, socket} ->
        case :ssl.handshake(socket, 2_000) do
          {:ok, socket} ->
            send(test, {:server_name, server_name(socket), socket})
            tls_accept(listener, test, [socket | sockets])

          {:error, _reason} ->
            tls_accept(listener, test, sockets)
        end

      {:error, :timeout} ->
        receive do
          :stop -> :ssl.close(listener)
        after
          0 -> tls_accept(listener, test, sockets)
        end
    end
  end

  defp server_name(socket) do
    case :ssl.connection_information(socket, [:sni_hostname]) do
      {:ok, [sni_hostname: name]} when is_list(name) -> List.to_string(name)
      {:ok, _none} -> nil
    end
  end

  describe "connect/3 to an IP address" do
    test "gives a socket that is binary, raw, and passive, with a buffer of 64 KiB and nodelay",
         context do
      for host <- [{127, 0, 0, 1}, "127.0.0.1"] do
        assert {:ok, socket, times} = Transport.connect(host, context.port)
        assert {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
        refute Transport.tls?(socket)

        assert Transport.getopts(socket, [:mode, :packet, :active, :buffer]) ==
                 {:ok, [mode: :binary, packet: 0, active: false, buffer: 65_536]}

        # The socket sends each write at once.
        assert Transport.getopts(socket, [:nodelay]) == {:ok, [nodelay: true]}

        # An address has no look-up, and a TCP connection has no handshake.
        assert {times.lookup_start, times.lookup_end} ==
                 {times.connect_start, times.connect_start}

        assert times.connect_end >= times.connect_start
        assert times.connect_start > 0.0
        assert times.secure_start == 0.0

        assert :ok = Transport.close(socket)
        assert {:error, :closed} = :gen_tcp.recv(server, 0, 1_000)
      end
    end

    test "keeps the mode of the socket, and takes the buffer and nodelay of the caller",
         context do
      options = [buffer: 4_096, nodelay: false, mode: :list, packet: 4, active: true]

      assert {:ok, socket, _times} =
               Transport.connect({127, 0, 0, 1}, context.port, tcp_options: options)

      assert Transport.getopts(socket, [:mode, :packet, :active, :buffer, :nodelay]) ==
               {:ok, [mode: :binary, packet: 0, active: false, buffer: 4_096, nodelay: false]}
    end

    test "gives the error of the connect" do
      assert Transport.connect({127, 0, 0, 1}, closed_port()) == {:error, :econnrefused}
      assert Transport.connect("127.0.0.1", closed_port()) == {:error, :econnrefused}
    end

    test "has the time of the setting :connect_timeout, or the time of the caller", context do
      set_env(:connect_timeout, 4_321)
      connect = [{:gen_tcp, :connect, 4}]

      {{:ok, _socket, _times}, [call]} =
        traced(connect, fn -> Transport.connect("127.0.0.1", context.port) end)

      # The address goes to the connect as a tuple: `:gen_tcp` makes no
      # look-up.
      assert {:gen_tcp, :connect, [{127, 0, 0, 1}, port, _options, 4_321]} = call
      assert port == context.port

      {{:ok, _socket, _times}, [call]} =
        traced(connect, fn -> Transport.connect("127.0.0.1", context.port, timeout: 77) end)

      assert {:gen_tcp, :connect, [{127, 0, 0, 1}, _port, _options, 77]} = call
      assert Transport.connect({127, 0, 0, 1}, context.port, timeout: 0) == {:error, :timeout}
    end

    test "takes an IPv6 address with or with no brackets" do
      port = closed_port()

      for host <- ["[::1]", "::1", @loopback6] do
        {result, calls} =
          traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect(host, port) end)

        assert connects(calls) == [@loopback6]
        # A machine with no IPv6 gives a different error of the system.
        assert {:error, reason} = result
        assert reason in [:econnrefused, :eafnosupport, :eaddrnotavail, :enetunreach]
      end
    end
  end

  describe "connect/3 to a name" do
    # The table of the hosts of the system, and no other look-up:
    #
    #   * `multi.test` has the addresses 127.0.0.2 (no server) and
    #     127.0.0.1, in that sequence;
    #   * `both.test` has 127.0.0.2 and the IPv6 address `::1`;
    #   * `six.test` has only `::1`;
    #   * `mapped.test` has only `::ffff:127.0.0.1`.
    setup do
      lookup = :inet_db.res_option(:lookup)
      :ok = :inet_db.set_lookup([:file])

      hosts = [
        {{127, 0, 0, 2}, [~c"multi.test", ~c"both.test"]},
        {{127, 0, 0, 1}, [~c"multi.test", ~c"one.test"]},
        {@loopback6, [~c"both.test", ~c"six.test"]},
        {{0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}, [~c"mapped.test"]}
      ]

      for {address, names} <- hosts, do: :ok = :inet_db.add_host(address, names)

      on_exit(fn ->
        for {address, _names} <- hosts, do: :inet_db.del_host(address)
        :inet_db.set_lookup(lookup)
      end)

      # A server on the IPv6 loopback address, when the machine has one.
      case :gen_tcp.listen(0, [:binary, active: false, ip: @loopback6]) do
        {:ok, listener} ->
          {:ok, port} = :inet.port(listener)
          on_exit(fn -> :gen_tcp.close(listener) end)
          %{port6: port}

        {:error, _reason} ->
          %{port6: nil}
      end
    end

    test "looks up the name, and gives the times of the look-up", context do
      assert :inet.getaddrs(~c"one.test", :inet) == {:ok, [{127, 0, 0, 1}]}

      {{:ok, socket, times}, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("one.test", context.port) end)

      assert connects(calls) == [{127, 0, 0, 1}]
      assert times.lookup_end >= times.lookup_start
      assert times.connect_start >= times.lookup_end
      assert times.connect_end >= times.connect_start
      assert times.lookup_start > 0.0
      Transport.close(socket)
    end

    test "connects to each IPv4 address in sequence, as gen_tcp does", context do
      assert :inet.getaddrs(~c"multi.test", :inet) == {:ok, [{127, 0, 0, 2}, {127, 0, 0, 1}]}

      {{:ok, socket, _times}, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("multi.test", context.port) end)

      assert connects(calls) == [{127, 0, 0, 2}, {127, 0, 0, 1}]
      assert {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
      assert :ok = Transport.send(socket, "ping")
      assert :gen_tcp.recv(server, 4, 1_000) == {:ok, "ping"}
    end

    test "connects to the IPv6 addresses after the IPv4 addresses", context do
      port = context.port6 || closed_port()

      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("both.test", port) end)

      assert connects(calls) == [{127, 0, 0, 2}, @loopback6]

      # With no IPv6, the error is the error of the IPv4 address.
      if context.port6,
        do: assert({:ok, _socket, _times} = result),
        else: assert(result == {:error, :econnrefused})
    end

    test "connects to a name that has only IPv6 addresses", context do
      # `:gen_tcp.connect/4` does not: it looks up only the IPv4 addresses.
      assert :gen_tcp.connect(~c"six.test", closed_port(), []) == {:error, :nxdomain}
      port = context.port6 || closed_port()

      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("six.test", port) end)

      assert connects(calls) == [@loopback6]

      case result do
        {:ok, socket, times} ->
          assert context.port6
          assert times.connect_start >= times.lookup_end
          Transport.close(socket)

        # A machine with no IPv6 gives an error of the system for the
        # connect.
        {:error, reason} ->
          assert context.port6 == nil
          assert reason in [:eafnosupport, :eaddrnotavail, :enetunreach, :econnrefused]
      end
    end

    test "gives the error of the IPv4 address when each connect fails" do
      port = closed_port()

      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("both.test", port) end)

      assert connects(calls) == [{127, 0, 0, 2}, @loopback6]
      assert result == {:error, :econnrefused}

      # A name with no IPv6 address.
      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("multi.test", port) end)

      assert connects(calls) == [{127, 0, 0, 2}, {127, 0, 0, 1}]
      assert result == {:error, :econnrefused}
    end

    test "gives the error of the look-up for a name with no address" do
      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("none.test", 1) end)

      assert result == {:error, :nxdomain}
      assert calls == []
    end

    test "does not connect to an IPv4 address in the form of an IPv6 address" do
      mapped = {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}
      assert :inet.getaddrs(~c"mapped.test", :inet6) == {:ok, [mapped]}

      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn ->
          Transport.connect("mapped.test", closed_port())
        end)

      assert result == {:error, :nxdomain}
      assert calls == []
    end

    test "exits for a name that is not valid, as gen_tcp does" do
      assert catch_exit(:gen_tcp.connect(~c"a b", 1, [])) == :badarg
      assert catch_exit(Transport.connect("a b", 1)) == :badarg
    end

    test "stops at the time limit", context do
      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn ->
          Transport.connect("multi.test", context.port, timeout: 0)
        end)

      # No connect after the time limit: the result does not change from
      # run to run.
      assert result == {:error, :timeout}
      assert calls == []

      {{:ok, _socket, _times}, calls} =
        traced([{:gen_tcp, :connect, 4}], fn ->
          Transport.connect("multi.test", context.port, timeout: :infinity)
        end)

      assert [:infinity, :infinity] ==
               for({:gen_tcp, :connect, args} <- calls, do: List.last(args))
    end

    test "lets gen_tcp look up the name with an option of the family", context do
      for options <-
            [[:inet], [ip: {127, 0, 0, 1}], [ifaddr: {127, 0, 0, 1}]] ++
              [[tcp_module: :inet_tcp], [inet_backend: :inet]] do
        {{:ok, socket, times}, calls} =
          traced([{:gen_tcp, :connect, 4}], fn ->
            Transport.connect("one.test", context.port, tcp_options: options)
          end)

        assert connects(calls) == [~c"one.test"]
        # With no look-up of the module, the look-up has no time.
        assert {times.lookup_start, times.lookup_end} ==
                 {times.connect_start, times.connect_start}

        Transport.close(socket)
      end
    end

    test "lets gen_tcp look up the name with a different TCP module", context do
      module = :inet_db.tcp_module()
      on_exit(fn -> :inet_db.set_tcp_module(module) end)
      :ok = :inet_db.set_tcp_module(:inet6_tcp)

      {result, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("one.test", context.port) end)

      assert connects(calls) == [~c"one.test"]
      # The name has no IPv6 address.
      assert result == :gen_tcp.connect(~c"one.test", context.port, [])
      assert {:error, _reason} = result
    end

    test "lets gen_tcp look up the name with the back end socket", context do
      previous = Application.get_env(:kernel, :inet_backend)
      Application.put_env(:kernel, :inet_backend, :socket)

      on_exit(fn ->
        if previous == nil,
          do: Application.delete_env(:kernel, :inet_backend),
          else: Application.put_env(:kernel, :inet_backend, previous)
      end)

      {{:ok, socket, _times}, calls} =
        traced([{:gen_tcp, :connect, 4}], fn -> Transport.connect("one.test", context.port) end)

      assert connects(calls) == [~c"one.test"]
      Transport.close(socket)
    end
  end

  describe "the time limit of connect/3" do
    # A name server of the test. It gives the address 127.0.0.1 for each
    # name, 50 ms or more after the query.
    setup do
      {:ok, server} = :gen_udp.open(0, [:binary, active: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(server)

      lookup = :inet_db.res_option(:lookup)
      # The resolver reads its configuration file before the first query:
      # read it now, and then give the name server of the test.
      :ok = :inet_db.res_update_conf()
      servers = :inet_db.res_option(:nameservers)
      for {address, port} <- servers, do: :inet_db.del_ns(address, port)
      :ok = :inet_db.add_ns({127, 0, 0, 1}, port)
      :ok = :inet_db.set_lookup([:dns])

      on_exit(fn ->
        :inet_db.set_lookup(lookup)
        :inet_db.del_ns({127, 0, 0, 1}, port)
        for {address, port} <- servers, do: :inet_db.add_ns(address, port)
      end)

      %{name_server: server}
    end

    defp answer(server, delay) do
      assert_receive {:udp, ^server, address, port, packet}, 5_000
      {:ok, query} = :inet_dns.decode(packet)
      [question] = :inet_dns.msg(query, :qdlist)
      :a = :inet_dns.dns_query(question, :type)

      # The time of the name server.
      receive do
      after
        delay -> :ok
      end

      name = :inet_dns.dns_query(question, :domain)
      record = :inet_dns.make_rr(domain: name, type: :a, class: :in, ttl: 0, data: {127, 0, 0, 1})
      header = :inet_dns.make_header(:inet_dns.msg(query, :header), qr: true, ra: true)
      response = :inet_dns.make_msg(header: header, qdlist: [question], anlist: [record])
      :ok = :gen_udp.send(server, address, port, :inet_dns.encode(response))
    end

    test "is one limit for the look-up and the connect", context do
      test = self()

      pid =
        spawn_link(fn ->
          result =
            traced([{:gen_tcp, :connect, 4}], fn ->
              Transport.connect("slow.test", context.port, timeout: 5_000)
            end)

          send(test, {:traced, result})

          receive do
            :stop -> :ok
          end
        end)

      # The name server of the test gets the messages of its socket.
      answer(context.name_server, 50)
      assert_receive {:traced, {{:ok, _socket, times}, [call]}}, 5_000
      send(pid, :stop)

      # The connect has the time that stays after the look-up.
      assert {:gen_tcp, :connect, [{127, 0, 0, 1}, _port, _options, time]} = call
      assert time <= 4_950
      assert time > 0
      assert times.lookup_end - times.lookup_start >= 50
      assert times.connect_start >= times.lookup_end
    end

    test "does not look up the IPv6 addresses after the time limit", context do
      # The name server of the test gives no answer. Erlang/OTP gives
      # `:nxdomain` for a look-up that does not complete in the time.
      {result, calls} =
        traced([{:inet, :getaddrs, 3}, {:gen_tcp, :connect, 4}], fn ->
          Transport.connect("silent.test", context.port, timeout: 100)
        end)

      assert result == {:error, :nxdomain}
      assert [{:inet, :getaddrs, [~c"silent.test", :inet, time]}] = calls
      assert time in 1..100
      assert_received {:udp, _server, _address, _port, _query}
    end
  end

  describe "the functions of the tests" do
    test "are in the place of the connect of Erlang/OTP, with the name", context do
      test = self()

      connect = fn host, port, options, timeout ->
        send(test, {:connect, host, port, options, timeout})
        {:error, :test}
      end

      assert Transport.connect("localhost", 7, connect_fun: connect, timeout: 9) ==
               {:error, :test}

      assert_received {:connect, ~c"localhost", 7, options, 9}

      assert options == [
               mode: :binary,
               packet: :raw,
               active: false,
               buffer: 65_536,
               nodelay: true
             ]

      refute_received {:connect, _host, _port, _options, _timeout}

      assert Transport.connect("127.0.0.1", 7, connect_fun: connect) == {:error, :test}
      assert_received {:connect, {127, 0, 0, 1}, 7, _options, _timeout}

      options = [tls: true, ssl_connect_fun: connect, tls_options: context.trust, timeout: 9]
      assert Transport.connect("localhost", 7, options) == {:error, :test}
      assert_received {:connect, ~c"localhost", 7, options, 9}
      assert options[:server_name_indication] == ~c"localhost"
      assert options[:cacerts] == context.trust[:cacerts]
      assert options[:buffer] == 65_536

      # A TCP option of the caller comes first, and a TLS option replaces
      # the same option of the TCP options.
      tls = [tls: true, ssl_connect_fun: connect, tcp_options: [nodelay: true, keepalive: true]]
      options = [tls_options: context.trust] ++ tls
      assert Transport.connect("localhost", 7, options) == {:error, :test}
      assert_received {:connect, ~c"localhost", 7, [{:nodelay, true}, {:keepalive, true} | _], _}

      options = [tls_options: [nodelay: false] ++ context.trust] ++ tls
      assert Transport.connect("localhost", 7, options) == {:error, :test}
      assert_received {:connect, ~c"localhost", 7, [{:keepalive, true} | options], _timeout}
      assert Keyword.get_values(options, :nodelay) == [false]

      # A connect function gives its socket and the times.
      connect = fn _host, _port, _options, _timeout -> {:ok, :socket} end
      assert {:ok, :socket, times} = Transport.connect("localhost", 7, connect_fun: connect)
      assert times.lookup_start == times.connect_start
    end
  end

  describe "connect/3 with TLS" do
    test "gives a TLS socket, and the handshake starts at the connect", context do
      port = tls_server(context.certificate, alpn_preferred_protocols: ["h2"])
      options = [tls: true, tls_options: context.trust]

      assert {:ok, socket, times} = Transport.connect("localhost", port, options)
      assert_receive {:server_name, "localhost", _server}, 1_000
      assert Transport.tls?(socket)
      assert times.secure_start == times.connect_start
      assert times.connect_end > times.connect_start
      assert times.connect_start >= times.lookup_end

      assert Transport.getopts(socket, [:mode, :packet, :active, :buffer]) ==
               {:ok, [buffer: 65_536, active: false, packet: :raw, mode: :binary]}

      assert Transport.getopts(socket, [:nodelay]) == {:ok, [nodelay: true]}

      # No protocol without the option `:alpn`.
      assert Transport.alpn(socket) == nil
      assert :ok = Transport.close(socket)

      options = [alpn: ["http/1.1", "h2"]] ++ options
      assert {:ok, socket, _times} = Transport.connect("localhost", port, options)
      assert Transport.alpn(socket) == "h2"
    end

    test "does not offer for HTTP/2 a cipher suite that RFC 9113 prohibits", context do
      # A default suite of Erlang/OTP with a key exchange that is not
      # ephemeral: it is in Appendix A of RFC 9113. The server has only
      # this suite.
      [suite] =
        :ssl.filter_cipher_suites(:ssl.cipher_suites(:default, :"tlsv1.2"),
          key_exchange: &(&1 == :ecdh_ecdsa),
          cipher: &(&1 == :aes_128_gcm)
        )

      server = [
        versions: [:"tlsv1.2"],
        ciphers: [suite],
        alpn_preferred_protocols: ["h2", "http/1.1"]
      ]

      port = tls_server(context.certificate, server)
      options = [tls: true, tls_options: context.trust]

      # A connection for HTTP/1.1 has the default suites of Erlang/OTP.
      for alpn <- [[], ["http/1.1"]] do
        assert {:ok, socket, _times} =
                 Transport.connect("localhost", port, [alpn: alpn] ++ options)

        assert :ssl.connection_information(socket, [:selected_cipher_suite]) ==
                 {:ok, [selected_cipher_suite: suite]}
      end

      # An offer with HTTP/2 does not have the suite: the server finds no
      # suite of the client.
      for alpn <- [["h2"], ["h2", "http/1.1"]] do
        assert {:error, {:tls_alert, {:insufficient_security, _text}}} =
                 Transport.connect("localhost", port, [alpn: alpn] ++ options)
      end

      # The caller can give the suites.
      options = [tls: true, alpn: ["h2"], tls_options: [ciphers: [suite]] ++ context.trust]
      assert {:ok, socket, _times} = Transport.connect("localhost", port, options)
      assert Transport.alpn(socket) == "h2"
    end

    test "uses TLS 1.3 or TLS 1.2, the default versions of Erlang/OTP", context do
      options = [tls: true, tls_options: context.trust]

      for {versions, protocol} <- [
            {[:"tlsv1.3", :"tlsv1.2"], :"tlsv1.3"},
            {[:"tlsv1.2", :"tlsv1.1"], :"tlsv1.2"}
          ] do
        port = tls_server(context.certificate, versions: versions)
        assert {:ok, socket, _times} = Transport.connect("localhost", port, options)
        assert :ssl.connection_information(socket, [:protocol]) == {:ok, [protocol: protocol]}
      end

      # A server with only an older version gets no connection: it has no
      # cipher suite of the client.
      port = tls_server(context.certificate, versions: [:"tlsv1.1"])

      assert {:error, {:tls_alert, {:insufficient_security, _text}}} =
               Transport.connect("localhost", port, options)

      # The setting can give the versions.
      port = tls_server(context.certificate)
      set_env(:tls_options, versions: [:"tlsv1.2"])
      assert {:ok, socket, _times} = Transport.connect("localhost", port, options)
      assert :ssl.connection_information(socket, [:protocol]) == {:ok, [protocol: :"tlsv1.2"]}
    end

    test "sends the name of the host, and no IP address, as the server name", context do
      port = tls_server(context.certificate)
      options = [tls: true, tls_options: context.trust]

      # The certificate has the address 127.0.0.1 in an entry `iPAddress`.
      for host <- ["127.0.0.1", {127, 0, 0, 1}] do
        assert {:ok, _socket, _times} = Transport.connect(host, port, options)
        assert_receive {:server_name, nil, _server}, 1_000
      end

      # The host of the connection, for a connect to one of its addresses.
      assert {:ok, _socket, _times} =
               Transport.connect({127, 0, 0, 1}, port, [host: "localhost"] ++ options)

      assert_receive {:server_name, "localhost", _server}, 1_000

      # The option `:server_name`, and no dot at the end of a name.
      assert {:ok, _socket, _times} =
               Transport.connect({127, 0, 0, 1}, port, [server_name: "localhost."] ++ options)

      assert_receive {:server_name, "localhost", _server}, 1_000
    end

    test "checks the certificate against the server name", context do
      port = tls_server(context.certificate)
      options = [tls: true, tls_options: context.trust]

      # The certificate does not have the name.
      assert {:error, {:tls_alert, {:bad_certificate, _text}}} =
               Transport.connect({127, 0, 0, 1}, port, [host: "example.com"] ++ options)

      # The certificate does not have the address 127.0.0.2. A second
      # server listens on that address.
      other = tls_server(context.certificate, ip: {127, 0, 0, 2})

      assert {:error, {:tls_alert, {:bad_certificate, _text}}} =
               Transport.connect({127, 0, 0, 2}, other, options)

      # The certificate authority is not a trusted authority.
      assert {:error, {:tls_alert, {:unknown_ca, _text}}} =
               Transport.connect("localhost", port, tls: true)
    end
  end

  describe "connect/3 with TLS to a name with two addresses" do
    setup do
      lookup = :inet_db.res_option(:lookup)
      :ok = :inet_db.set_lookup([:file])
      :ok = :inet_db.add_host({127, 0, 0, 2}, [~c"multi.test", ~c"other.test"])
      :ok = :inet_db.add_host({127, 0, 0, 1}, [~c"multi.test", ~c"other.test"])

      on_exit(fn ->
        :inet_db.del_host({127, 0, 0, 2})
        :inet_db.del_host({127, 0, 0, 1})
        :inet_db.set_lookup(lookup)
      end)
    end

    test "connects to the next address after an error of the system", context do
      # The server has only the address 127.0.0.1.
      port = tls_server(context.certificate, ip: {127, 0, 0, 1})
      options = [tls: true, tls_options: context.trust]

      {{:ok, socket, times}, calls} =
        traced([{:ssl, :connect, 4}], fn -> Transport.connect("multi.test", port, options) end)

      assert connects(calls) == [{127, 0, 0, 2}, {127, 0, 0, 1}]
      assert_receive {:server_name, "multi.test", _server}, 1_000
      assert times.secure_start == times.connect_start
      Transport.close(socket)
    end

    test "stops at a failure of the handshake", context do
      # The server has the first address, 127.0.0.2. Its certificate does
      # not have the name `other.test`.
      port = tls_server(context.certificate, ip: {127, 0, 0, 2})
      options = [tls: true, tls_options: context.trust]

      {result, calls} =
        traced([{:ssl, :connect, 4}], fn -> Transport.connect("other.test", port, options) end)

      assert {:error, {:tls_alert, {:bad_certificate, _text}}} = result
      assert connects(calls) == [{127, 0, 0, 2}]
    end
  end

  describe "upgrade/3" do
    test "starts TLS on a TCP socket, with the checks of the certificate", context do
      port = tls_server(context.certificate)
      options = [tls_options: context.trust]

      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, port)
      assert {:ok, tls} = Transport.upgrade(socket, "localhost", options)
      assert_receive {:server_name, "localhost", server}, 1_000
      assert Transport.tls?(tls)
      assert :ok = Transport.send(tls, "ping")
      assert :ssl.recv(server, 4, 1_000) == {:ok, "ping"}

      # An IP address is not a server name: the check is against the
      # address of the peer.
      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, port)
      assert {:ok, _tls} = Transport.upgrade(socket, "127.0.0.1", options)
      assert_receive {:server_name, nil, _server}, 1_000

      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, port)

      assert {:error, {:tls_alert, {:bad_certificate, _text}}} =
               Transport.upgrade(socket, "example.com", options)

      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, port)

      assert {:error, {:tls_alert, {:unknown_ca, _text}}} =
               Transport.upgrade(socket, "localhost")
    end

    test "gives the error of a TLS option that the library refuses, with no connect", context do
      refused = [tls_options: [verify_fun: fn _reasons -> true end]]
      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)

      {result, calls} =
        traced([{:ssl, :connect, 3}], fn -> Transport.upgrade(socket, "localhost", refused) end)

      assert {:error, %ArgumentError{}} = result
      assert calls == []

      {result, calls} =
        traced([{:gen_tcp, :connect, 4}, {:ssl, :connect, 4}], fn ->
          Transport.connect({127, 0, 0, 1}, context.port, [tls: true] ++ refused)
        end)

      assert {:error, %ArgumentError{}} = result
      assert calls == []
    end

    test "has 5 seconds for the handshake, or the time of the caller", context do
      # The server of the test does not start TLS.
      upgrade = fn options ->
        {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
        {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
        :ok = :gen_tcp.close(server)
        traced([{:ssl, :connect, 3}], fn -> Transport.upgrade(socket, "localhost", options) end)
      end

      assert {{:error, _reason}, [{:ssl, :connect, [_socket, _options, 5_000]}]} = upgrade.([])

      assert {{:error, _reason}, [{:ssl, :connect, [_socket, _options, 9]}]} =
               upgrade.(timeout: 9)

      # A server that gives no answer.
      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
      assert Transport.upgrade(socket, "localhost", timeout: 20) == {:error, :timeout}
    end
  end

  describe "the functions on a TCP socket" do
    setup context do
      {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
      {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
      %{socket: socket, server: server}
    end

    test "send and receive bytes", %{socket: socket, server: server} do
      assert :ok = Transport.send(socket, ["pi", "ng"])
      assert :gen_tcp.recv(server, 4, 1_000) == {:ok, "ping"}

      :ok = :gen_tcp.send(server, "pong!")
      assert Transport.recv(socket, 4) == {:ok, "pong"}
      assert Transport.recv(socket, 0, 1_000) == {:ok, "!"}
      assert Transport.recv(socket, 0, 0) == {:error, :timeout}
    end

    test "give one message of the socket for active: :once", %{socket: socket, server: server} do
      assert :ok = Transport.setopts(socket, active: :once)
      assert Transport.getopts(socket, [:active]) == {:ok, [active: :once]}
      :ok = :gen_tcp.send(server, "data")
      assert_receive {:tcp, ^socket, "data"}, 1_000
      assert Transport.getopts(socket, [:active]) == {:ok, [active: false]}

      assert :ok = Transport.setopts(socket, active: :once)
      :ok = :gen_tcp.close(server)
      assert_receive {:tcp_closed, ^socket}, 1_000
    end

    test "send the end of the data, and give the local address", context do
      %{socket: socket, server: server} = context
      assert {:ok, {{127, 0, 0, 1}, port}} = Transport.sockname(socket)
      assert :inet.peername(server) == {:ok, {{127, 0, 0, 1}, port}}

      # The socket of the server stays open after the end of the data.
      :ok = :inet.setopts(server, exit_on_close: false)
      assert :ok = Transport.shutdown(socket, :write)
      assert :gen_tcp.recv(server, 0, 1_000) == {:error, :closed}
      # The other direction stays open.
      :ok = :gen_tcp.send(server, "late")
      assert Transport.recv(socket, 0, 1_000) == {:ok, "late"}
      assert Transport.alpn(socket) == nil
    end

    test "give the socket and its messages to another process", context do
      %{socket: socket, server: server} = context
      test = self()
      :ok = Transport.setopts(socket, active: :once)
      :ok = :gen_tcp.send(server, "first")

      # The message is in the mailbox of the test before the change.
      assert_receive {:tcp, ^socket, "first"} = message, 1_000
      send(self(), message)

      pid =
        spawn_link(fn ->
          receive do
            {:tcp, ^socket, data} -> send(test, {:moved, data})
          end

          # The process is the owner: it can give the socket back.
          send(test, {:back, Transport.controlling_process(socket, test)})
        end)

      assert :ok = Transport.controlling_process(socket, pid)
      assert_receive {:moved, "first"}, 1_000
      assert_receive {:back, :ok}, 1_000
      refute_received {:tcp, ^socket, _data}
    end

    test "give an error on a closed socket", %{socket: socket} do
      assert :ok = Transport.close(socket)

      assert Transport.send(socket, "data") == {:error, :closed}
      assert Transport.recv(socket, 0, 0) == {:error, :closed}
      assert Transport.setopts(socket, active: :once) == {:error, :einval}
      assert Transport.getopts(socket, [:active]) == {:error, :einval}
      assert Transport.shutdown(socket, :write) == {:error, :closed}
      assert Transport.controlling_process(socket, self()) == {:error, :closed}
      assert Transport.sockname(socket) == {:error, :einval}
      assert Transport.alpn(socket) == nil
      assert {:error, _reason} = Transport.upgrade(socket, "localhost")
      refute Transport.tls?(socket)
      assert :ok = Transport.close(socket)
    end
  end

  describe "the functions on a TLS socket" do
    setup context do
      port = tls_server(context.certificate)
      options = [tls: true, tls_options: context.trust]
      {:ok, socket, _times} = Transport.connect("localhost", port, options)
      assert_receive {:server_name, "localhost", server}, 1_000
      %{socket: socket, server: server}
    end

    test "send and receive bytes", %{socket: socket, server: server} do
      assert :ok = Transport.send(socket, ["pi", "ng"])
      assert :ssl.recv(server, 4, 1_000) == {:ok, "ping"}

      :ok = :ssl.send(server, "pong!")
      assert Transport.recv(socket, 4) == {:ok, "pong"}
      assert Transport.recv(socket, 0, 1_000) == {:ok, "!"}
      assert Transport.recv(socket, 0, 0) == {:error, :timeout}
    end

    test "give one message of the socket for active: :once", %{socket: socket, server: server} do
      assert :ok = Transport.setopts(socket, active: :once)
      assert Transport.getopts(socket, [:active]) == {:ok, [active: :once]}
      :ok = :ssl.send(server, "data")
      assert_receive {:ssl, ^socket, "data"}, 1_000
      assert Transport.getopts(socket, [:active]) == {:ok, [active: false]}

      assert :ok = Transport.setopts(socket, active: :once)
      :ok = :ssl.close(server)
      assert_receive {:ssl_closed, ^socket}, 1_000
    end

    test "send the end of the data, and give the local address", context do
      %{socket: socket, server: server} = context
      assert {:ok, {{127, 0, 0, 1}, port}} = Transport.sockname(socket)
      assert :ssl.peername(server) == {:ok, {{127, 0, 0, 1}, port}}

      assert :ok = Transport.shutdown(socket, :write)
      assert :ssl.recv(server, 0, 1_000) == {:error, :closed}
    end

    test "give the socket and its messages to another process", context do
      %{socket: socket, server: server} = context
      test = self()
      :ok = Transport.setopts(socket, active: :once)
      :ok = :ssl.send(server, "first")

      # The message is in the mailbox of the test before the change: `:ssl`
      # does not move it.
      assert_receive {:ssl, ^socket, "first"} = message, 1_000
      send(self(), message)
      :ok = Transport.setopts(socket, active: :once)

      pid =
        spawn_link(fn ->
          for _index <- 1..2 do
            receive do
              {:ssl, ^socket, data} -> send(test, {:moved, data})
            end
          end

          send(test, {:back, Transport.controlling_process(socket, test)})
        end)

      assert :ok = Transport.controlling_process(socket, pid)
      assert_receive {:moved, "first"}, 1_000
      refute_received {:ssl, ^socket, _data}

      # The socket gives its next message to the new owner: the mode
      # `active: :once` stays.
      :ok = :ssl.send(server, "second")
      assert_receive {:moved, "second"}, 1_000
      assert_receive {:back, :ok}, 1_000

      # With the passive mode, the mode stays passive.
      assert Transport.getopts(socket, [:active]) == {:ok, [active: false]}
    end

    test "give a passive socket to another process with no question for its mode", context do
      %{socket: socket, server: server} = context
      test = self()

      pid =
        spawn_link(fn ->
          receive do
            :read -> send(test, {:read, Transport.recv(socket, 4, 1_000)})
          end
        end)

      {result, calls} =
        traced([{:ssl, :getopts, 2}, {:ssl, :controlling_process, 2}], fn ->
          Transport.controlling_process(socket, pid, :passive)
        end)

      assert result == :ok
      assert [{:ssl, :controlling_process, [^socket, ^pid]}] = calls

      :ok = :ssl.send(server, "data")
      send(pid, :read)
      assert_receive {:read, {:ok, "data"}}, 2_000
    end

    test "stop the change of the owner at an error or a close in the mailbox", context do
      %{socket: socket} = context
      pid = spawn_link(fn -> receive(do: (:stop -> :ok)) end)

      send(self(), {:ssl_error, socket, :econnreset})
      assert Transport.controlling_process(socket, pid) == {:error, :econnreset}

      send(self(), {:ssl_closed, socket})
      assert Transport.controlling_process(socket, pid) == {:error, :closed}

      # The test is the owner of the socket as before.
      assert :ok = Transport.send(socket, "ping")
      assert :ssl.recv(context.server, 4, 1_000) == {:ok, "ping"}
    end

    test "give an error on a closed socket", %{socket: socket} do
      assert :ok = Transport.close(socket)

      # `:ssl` gives `:closed`, or `:einval` while the socket closes.
      for result <- [
            Transport.send(socket, "data"),
            Transport.recv(socket, 0, 0),
            Transport.setopts(socket, active: :once),
            Transport.getopts(socket, [:active]),
            Transport.shutdown(socket, :write),
            Transport.controlling_process(socket, self()),
            Transport.sockname(socket)
          ] do
        assert {:error, reason} = result
        assert reason in [:closed, :einval]
      end

      assert Transport.alpn(socket) == nil
      assert Transport.tls?(socket)
      assert :ok = Transport.close(socket)
    end
  end

  # A relay between the client and a TLS server: it moves the bytes of the
  # two directions. After the message `:hold`, it keeps the bytes of the
  # client, and it keeps its side of the connection open when the client
  # closes. Thus the client has a peer that does not answer a close. The
  # relay gives the bytes that it kept to the test when the client sends
  # the end of its data.
  defp relay(server_port) do
    test = self()
    options = [:binary, active: false, reuseaddr: true, exit_on_close: false]
    {:ok, listener} = :gen_tcp.listen(0, [{:ip, {127, 0, 0, 1}} | options])
    {:ok, port} = :inet.port(listener)

    pid =
      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(listener)
        {:ok, server} = :gen_tcp.connect({127, 0, 0, 1}, server_port, [:binary, active: true])
        :ok = :inet.setopts(client, active: true)
        relay(test, client, server, nil)
      end)

    on_exit(fn -> send(pid, :stop) end)
    {port, pid}
  end

  defp relay(test, client, server, kept) do
    receive do
      :hold ->
        send(test, :held)
        relay(test, client, server, [])

      {:tcp, ^client, data} when kept == nil ->
        :ok = :gen_tcp.send(server, data)
        relay(test, client, server, kept)

      {:tcp, ^client, data} ->
        relay(test, client, server, [kept, data])

      {:tcp, ^server, data} ->
        :ok = :gen_tcp.send(client, data)
        relay(test, client, server, kept)

      {:tcp_closed, ^client} ->
        send(test, {:end_of_client, IO.iodata_to_binary(kept)})
        relay(test, client, server, kept)

      :stop ->
        :ok
    end
  end

  describe "close/1 of a TLS socket" do
    # The records of TLS that the client sends for its close. With TLS 1.2,
    # the type of a record is not encrypted: 21 is an alert. With TLS 1.3,
    # an alert is in a record of the type 23 with 19 bytes: 2 bytes of the
    # alert, 1 byte of its type, and 16 bytes of the tag.
    for {version, type, size} <- [{:"tlsv1.2", 21, nil}, {:"tlsv1.3", 23, 19}] do
      test "sends the close alert and does not wait for the peer, #{version}", context do
        server_port = tls_server(context.certificate, versions: [unquote(version)])
        {port, relay} = relay(server_port)

        options = [
          tls: true,
          tls_options: [versions: [unquote(version)]] ++ context.trust
        ]

        {:ok, socket, _times} = Transport.connect("localhost", port, options)
        # The server has each byte of the handshake of the client.
        assert_receive {:server_name, "localhost", _server}, 2_000
        send(relay, :hold)
        assert_receive :held, 1_000

        {time, result} = :timer.tc(fn -> Transport.close(socket) end, :millisecond)
        assert result == :ok
        # `:ssl.close/1` only waits 5,000 ms for this peer.
        assert time < 2_500

        assert_receive {:end_of_client, bytes}, 1_000
        assert <<unquote(type), _version::16, length::16, alert::binary>> = bytes
        assert byte_size(alert) == length
        assert unquote(size) in [nil, length]

        # A second close has no effect.
        assert :ok = Transport.close(socket)
      end
    end

    # The shutdown of the two directions closes the read side of the TCP
    # socket. An active TLS socket then tells its owner the close, when it
    # sees the close before `:ssl.close/1`: this occurred in 1 of 8 closes.
    # A passive socket tells nothing.
    test "makes the socket passive before the shutdown", context do
      server_port = tls_server(context.certificate)
      options = [tls: true, tls_options: context.trust]
      {:ok, socket, _times} = Transport.connect("localhost", server_port, options)
      assert_receive {:server_name, "localhost", _server}, 2_000
      :ok = Transport.setopts(socket, active: true)

      {result, calls} =
        traced([{:ssl, :setopts, 2}, {:ssl, :shutdown, 2}, {:ssl, :close, 1}], fn ->
          Transport.close(socket)
        end)

      assert result == :ok

      assert calls == [
               {:ssl, :setopts, [socket, [active: false]]},
               {:ssl, :shutdown, [socket, :read_write]},
               {:ssl, :close, [socket]}
             ]
    end

    test "leaves no message of the socket for its owner", context do
      server_port = tls_server(context.certificate)
      options = [tls: true, tls_options: context.trust]

      for _round <- 1..20 do
        {:ok, socket, _times} = Transport.connect("localhost", server_port, options)
        assert_receive {:server_name, "localhost", _server}, 2_000
        :ok = Transport.setopts(socket, active: true)
        assert :ok = Transport.close(socket)
        # The process of the socket answered the close, or it stopped
        # before: each message that it sent is in the mailbox.
        refute_received {:ssl_closed, ^socket}
        refute_received {:ssl_error, ^socket, _reason}
      end
    end

    test "sends the data before the close alert", context do
      server_port = tls_server(context.certificate)
      options = [tls: true, tls_options: context.trust]
      {:ok, socket, _times} = Transport.connect("localhost", server_port, options)
      assert_receive {:server_name, "localhost", server}, 2_000

      data = :binary.copy(<<7>>, 4 * 1_048_576)
      assert :ok = Transport.send(socket, data)
      assert :ok = Transport.close(socket)

      assert :ssl.recv(server, byte_size(data), 5_000) == {:ok, data}
      assert :ssl.recv(server, 0, 5_000) == {:error, :closed}
    end

    test "closes a socket that the peer closed", context do
      server_port = tls_server(context.certificate)
      options = [tls: true, tls_options: context.trust]
      {:ok, socket, _times} = Transport.connect("localhost", server_port, options)
      assert_receive {:server_name, "localhost", server}, 2_000

      :ok = :ssl.close(server)
      assert Transport.recv(socket, 0, 2_000) == {:error, :closed}
      assert :ok = Transport.close(socket)
    end
  end
end
