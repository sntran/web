defmodule Web.TLSCertificatesTest do
  # One table of certificates for each TLS client of the library:
  # `Web.connect/2` with the secure transport "on" and "starttls", and
  # `Web.fetch/2` of an `https` URL with HTTP/1.1 and with HTTP/2. Each
  # client gives the same result for a certificate: `Web.Socket.TLS` has
  # the one set of the checks.
  #
  # The tests change the settings of the library, the connection pools,
  # and the table of the hosts of the system, thus they do not run at the
  # same time as other tests.
  use ExUnit.Case, async: false

  # The handshakes that fail write notices of `:ssl` to the log.
  @moduletag :capture_log

  alias Web.Socket
  alias Web.Test.BanditServer
  alias Web.TestCertificates

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # Gives the HTTP version of the request.
    def call(conn, _options), do: send_resp(conn, 200, to_string(get_http_protocol(conn)))
  end

  # The certificate of the server, the host of the connection, the trusted
  # certificate authorities, and the result: `:ok`, or the alert of TLS.
  @cases [
    {"a valid certificate", :valid, "localhost", :root, :ok},
    {"an expired certificate", :expired, "localhost", :root, :certificate_expired},
    {"a certificate for a different host", :other_host, "localhost", :root, :bad_certificate},
    {"a self-signed certificate", :self_signed, "localhost", :root, :bad_certificate},
    {"a certificate authority that is not known", :other_root, "localhost", :root, :unknown_ca},
    {"a wildcard for one label", :wildcard, "a.wild.test", :root, :ok},
    {"a wildcard for two labels", :wildcard, "a.b.wild.test", :root, :bad_certificate},
    {"an IP address in an entry iPAddress", :address, "127.0.0.1", :root, :ok},
    {"an IP address only in an entry dNSName", :address_name, "127.0.0.1", :root,
     :bad_certificate},
    {"a partial chain", :chain, "localhost", :intermediate, :ok},
    # The trust store has only an end-entity certificate for the host
    # "a.leaf.test": it is not a trust anchor.
    {"an end-entity certificate of the trust store, for its host", :leaf, "a.leaf.test", :leaf,
     :unknown_ca},
    {"an end-entity certificate of the trust store, for a different host", :leaf, "localhost",
     :leaf, :unknown_ca},
    {"a certificate that the key of a trusted end-entity certificate signed", :signed_by_leaf,
     "localhost", :leaf, :unknown_ca},
    {"verify: :verify_none in the setting", :self_signed, "example.test", :none, :ok},
    # With `server_name_indication: :disable`, `:ssl` sends no server name
    # and does not check the host name: the library checks it (audit
    # L-19).
    {"no SNI: a valid certificate", :valid, "localhost", :no_sni, :ok},
    {"no SNI: a certificate for a different host", :other_host, "localhost", :no_sni,
     :bad_certificate},
    {"no SNI: a wildcard for one label", :wildcard, "a.wild.test", :no_sni, :ok},
    {"no SNI: a wildcard for two labels", :wildcard, "a.b.wild.test", :no_sni, :bad_certificate},
    {"no SNI: an IP address in an entry iPAddress", :address, "127.0.0.1", :no_sni, :ok},
    {"no SNI: an IP address only in an entry dNSName", :address_name, "127.0.0.1", :no_sni,
     :bad_certificate},
    {"no SNI: a certificate authority that is not known", :other_root, "localhost", :no_sni,
     :unknown_ca}
  ]

  @clients [
    {"Web.connect/2 with the secure transport on", :on},
    {"Web.connect/2 with the secure transport starttls", :starttls},
    {"Web.fetch/2 with HTTP/1.1", :http1},
    {"Web.fetch/2 with HTTP/2", :http2}
  ]

  setup_all do
    root = TestCertificates.root("Table Test Root")
    other_root = TestCertificates.root("Other Test Root")
    chain = TestCertificates.server(root, names: ["localhost"], intermediates: 1)

    # An end-entity certificate from a root that the client does not trust.
    # The server sends it with that root. A second certificate, for
    # "localhost", has the issuer and the signature of the key of the
    # end-entity certificate: its server sends the two certificates.
    leaf =
      TestCertificates.server(TestCertificates.root("Leaf Test Root"), names: ["a.leaf.test"])

    certificates = %{
      valid: TestCertificates.server(root, names: ["localhost"]),
      expired:
        TestCertificates.server(root,
          names: ["localhost"],
          validity: {{2001, 1, 1}, {2002, 1, 1}}
        ),
      other_host: TestCertificates.server(root, names: ["example.com"]),
      self_signed: TestCertificates.self_signed(names: ["localhost"]),
      other_root: TestCertificates.server(other_root, names: ["localhost"]),
      wildcard: TestCertificates.server(root, names: ["*.wild.test"]),
      address: TestCertificates.server(root, addresses: [{127, 0, 0, 1}]),
      address_name: TestCertificates.server(root, names: ["127.0.0.1"]),
      chain: chain,
      leaf: leaf,
      signed_by_leaf: TestCertificates.signed_by(leaf, names: ["localhost"])
    }

    ports = Map.new(certificates, fn {name, certificate} -> {name, start_server(certificate)} end)

    # The names of the wildcard certificate have the loopback address.
    lookup = :inet_db.res_option(:lookup)
    :ok = :inet_db.set_lookup([:file | lookup])

    :ok =
      :inet_db.add_host({127, 0, 0, 1}, [
        ~c"a.wild.test",
        ~c"a.b.wild.test",
        ~c"example.test",
        ~c"a.leaf.test"
      ])

    on_exit(fn ->
      :inet_db.del_host({127, 0, 0, 1})
      :inet_db.set_lookup(lookup)
    end)

    trust = %{
      root: [cacerts: [root.cert]],
      # The server sends the certificate of the intermediate authority,
      # and the root. The client trusts only the intermediate authority.
      intermediate: [cacerts: [hd(chain.chain)]],
      leaf: [cacerts: [leaf.cert]],
      none: [verify: :verify_none],
      no_sni: [cacerts: [root.cert], server_name_indication: :disable]
    }

    %{ports: ports, trust: trust}
  end

  defp start_server(certificate) do
    {:ok, server} =
      BanditServer.start_link(
        plug: Server,
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false,
        thousand_island_options: [
          transport_options: TestCertificates.listen_options(certificate)
        ]
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # The result of a connection of the client: `:ok`, or the alert of TLS.
  defp connect(:on, host, port) do
    opened(Web.connect("#{host}:#{port}", secure_transport: "on"))
  end

  defp connect(:starttls, host, port) do
    socket = Web.connect("#{host}:#{port}", secure_transport: "starttls")
    assert {:fulfilled, %{remote_address: _address}} = Web.Promise.wait(socket.opened)
    opened(Socket.start_tls(socket))
  end

  defp connect(protocol, host, port) when protocol in [:http1, :http2] do
    # The functions for the end of a test run in the opposite sequence:
    # the pools start again after the settings are restored.
    on_exit(&restart_pools/0)
    set_env(:http_protocols, [protocol])
    restart_pools()

    case Web.Promise.wait(Web.fetch("https://#{host}:#{port}/")) do
      {:fulfilled, response} ->
        version = if protocol == :http1, do: "HTTP/1.1", else: "HTTP/2"
        assert Web.await(Web.Response.text(response)) == version
        :ok

      {:rejected, %Web.TypeError{message: "fetch failed" <> text, cause: reason}} ->
        alert(reason, text)
    end
  end

  defp opened(socket) do
    case Web.Promise.wait(socket.opened) do
      {:fulfilled, %{remote_address: _address}} ->
        assert Web.await(Socket.close(socket)) == nil
        :ok

      # "connection failed", or "TLS handshake failed" for `start_tls/1`.
      {:rejected, %Web.TypeError{message: "SocketError: " <> text, cause: reason}} ->
        alert(reason, text)
    end
  end

  # The alert of the cause, and the message after "fetch failed" or
  # "SocketError: ".
  defp alert({:tls_alert, {alert, _text}}, message), do: {alert, message}

  # The result is `:ok`, or the alert, with the problem of the
  # certificate at the end of the message.
  defp assert_result({alert, message}, certificate, expected) do
    assert alert == expected
    assert String.ends_with?(message, ": " <> text(certificate, alert))
  end

  defp assert_result(result, _certificate, expected), do: assert(result == expected)

  # The end of the message: the problem of the certificate of the server.
  defp text(_certificate, :certificate_expired), do: "the certificate of the server is expired"

  defp text(_certificate, :unknown_ca),
    do: "the certificate of the server is not from a trusted certificate authority"

  defp text(:self_signed, :bad_certificate), do: "the certificate of the server is self-signed"

  defp text(_certificate, :bad_certificate),
    do: "the certificate of the server is not for the host name"

  for {certificate_name, certificate, host, trust, expected} <- @cases,
      {client_name, client} <- @clients do
    test "#{certificate_name}: #{client_name}", context do
      set_env(:tls_options, context.trust[unquote(trust)])
      port = context.ports[unquote(certificate)]
      result = connect(unquote(client), unquote(host), port)
      assert_result(result, unquote(certificate), unquote(expected))
    end
  end
end
