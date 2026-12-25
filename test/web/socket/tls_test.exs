defmodule Web.Socket.TLSTest do
  # The TLS options of each client connection of the library, and the
  # check of the host name. The tests change the setting `:tls_options`,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Mint.Core.Transport.SSL, as: MintSSL
  alias Web.Socket.TLS
  alias Web.TestCertificates

  setup do
    set_env([])
  end

  defp set_env(value) do
    previous = Application.get_env(:web, :tls_options)
    Application.put_env(:web, :tls_options, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :tls_options),
        else: Application.put_env(:web, :tls_options, previous)
    end)
  end

  # The names of Appendix A of RFC 9113.
  defp prohibited_names do
    "test/support/ssl/http2_prohibited_cipher_suites.txt"
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "#"))
  end

  defp name(suite), do: suite |> :ssl.suite_to_str() |> List.to_string()

  describe "options/2" do
    test "gives one set of defaults" do
      options = TLS.options("example.com")

      assert options[:server_name_indication] == ~c"example.com"
      assert options[:verify] == :verify_peer
      assert options[:depth] == 4
      assert options[:customize_hostname_check] == [match_fun: &TLS.match_fun/2]
      assert is_function(options[:partial_chain], 1)

      assert Keyword.take(options, [:packet, :mode, :active]) ==
               [packet: :raw, mode: :binary, active: false]

      # The certificate authorities of the system. The versions, the cipher
      # suites, the renegotiation, and the reuse of sessions are the
      # defaults of Erlang/OTP.
      assert options[:cacerts] == :public_key.cacerts_get()

      for key <- [:versions, :ciphers, :secure_renegotiate, :reuse_sessions],
          do: refute(Keyword.has_key?(options, key))

      refute Keyword.has_key?(options, :alpn_advertised_protocols)

      # Each option is one time in the options.
      assert Keyword.keys(options) == Enum.uniq(Keyword.keys(options))
    end

    # No test system has an empty trust store: the test gives the sources.
    test "takes the certificates of the system, then of the package castore" do
      none = fn -> raise ErlangError, original: :enoent end

      assert TLS.trust_store() == {:cacerts, :public_key.cacerts_get()}
      assert TLS.trust_store(none) == {:cacertfile, CAStore.file_path()}

      assert_raise ArgumentError, ~r/no CA certificates.*:castore.*cacertfile/s, fn ->
        TLS.trust_store(none, Web.NoCAStore)
      end
    end

    test "takes the setting before a default, and the caller before the setting" do
      set_env(
        depth: 2,
        cacertfile: "/setting.pem",
        server_name_indication: ~c"setting.test",
        alpn_advertised_protocols: ["setting"]
      )

      options = TLS.options("example.com")
      assert options[:depth] == 2
      assert options[:cacertfile] == "/setting.pem"
      assert options[:server_name_indication] == ~c"setting.test"
      assert options[:alpn_advertised_protocols] == ["setting"]
      # The setting gives the certificate authorities.
      refute Keyword.has_key?(options, :cacerts)

      options = TLS.options("example.com", tls_options: [depth: 3, cacertfile: "/caller.pem"])
      assert options[:depth] == 3
      assert options[:cacertfile] == "/caller.pem"
      assert options[:server_name_indication] == ~c"setting.test"

      internal = [server_name_indication: ~c"internal.test", alpn_advertised_protocols: ["x"]]
      options = TLS.options("example.com", tls_options: internal)
      assert options[:server_name_indication] == ~c"internal.test"
      assert options[:alpn_advertised_protocols] == ["x"]

      caller = [server_name: "caller.test", alpn: ["h2"], tls_options: internal]
      options = TLS.options("example.com", caller)
      assert options[:server_name_indication] == ~c"caller.test"
      assert options[:alpn_advertised_protocols] == ["h2"]
      assert Keyword.keys(options) == Enum.uniq(Keyword.keys(options))
    end

    test "gives HTTP/2 only the cipher suites that RFC 9113 permits (section 9.2.2)" do
      default = :ssl.cipher_suites(:default, :"tlsv1.3")
      permitted = Enum.filter(default, &TLS.http2_cipher?/1)
      prohibited = prohibited_names()

      # The default suites of Erlang/OTP have suites of Appendix A: only
      # these go out of the offer, and the sequence stays.
      assert default -- permitted == Enum.filter(default, &(name(&1) in prohibited))
      assert default -- permitted != []

      for alpn <- [["h2"], ["http/1.1", "h2"]] do
        options = TLS.options("example.com", alpn: alpn)
        assert options[:ciphers] == permitted
        assert Keyword.keys(options) == Enum.uniq(Keyword.keys(options))
      end

      # The protocols can come from the options of `:ssl`, and from the
      # setting.
      internal = [alpn_advertised_protocols: ["h2"]]
      assert TLS.options("example.com", tls_options: internal)[:ciphers] == permitted
      set_env(internal)
      assert TLS.options("example.com")[:ciphers] == permitted
      set_env([])

      # A connection for an other protocol has the default of Erlang/OTP.
      refute Keyword.has_key?(TLS.options("example.com", alpn: ["http/1.1"]), :ciphers)
      refute Keyword.has_key?(TLS.options("example.com"), :ciphers)

      # The suites are the default suites of the highest version of the
      # connection.
      only_1_2 = Enum.filter(:ssl.cipher_suites(:default, :"tlsv1.2"), &TLS.http2_cipher?/1)
      assert Enum.all?(only_1_2, &(&1.key_exchange != :any))
      assert only_1_2 != []

      for {versions, ciphers} <- [
            {[:"tlsv1.2"], only_1_2},
            {[:"tlsv1.2", :"tlsv1.1"], only_1_2},
            {[:"tlsv1.2", :"tlsv1.3"], permitted},
            {[:"tlsv1.3"], permitted}
          ] do
        options = TLS.options("example.com", alpn: ["h2"], tls_options: [versions: versions])
        assert options[:ciphers] == ciphers
      end

      set_env(versions: [:"tlsv1.2"])
      assert TLS.options("example.com", alpn: ["h2"])[:ciphers] == only_1_2
      set_env([])

      # An option `:ciphers` of the caller or of the setting stays as it is.
      [suite | _rest] = default -- permitted
      caller = [alpn: ["h2"], tls_options: [ciphers: [suite]]]
      assert TLS.options("example.com", caller)[:ciphers] == [suite]
      set_env(ciphers: [suite])
      assert TLS.options("example.com", alpn: ["h2"])[:ciphers] == [suite]
    end

    test "http2_cipher?/1 is equal to Appendix A of RFC 9113 for each cipher suite of Erlang/OTP" do
      prohibited = prohibited_names()
      assert length(prohibited) == 276

      suites =
        Enum.uniq(
          :ssl.cipher_suites(:all, :"tlsv1.3") ++
            :ssl.cipher_suites(:all, :"tlsv1.2") ++
            :ssl.cipher_suites(:anonymous, :"tlsv1.2")
        )

      results =
        for suite <- suites do
          permitted? = TLS.http2_cipher?(suite)
          assert {name(suite), permitted?} == {name(suite), name(suite) not in prohibited}
          permitted?
        end

      # The suites of Erlang/OTP have the two kinds, and each kind of key
      # exchange and cipher that the rule names.
      assert Enum.count(results, & &1) > 10
      assert Enum.count(results, &(not &1)) > 50
      assert Enum.any?(suites, &(&1.key_exchange == :any))
      assert Enum.any?(suites, &(&1.key_exchange == :dh_anon and &1.mac == :aead))
      assert Enum.any?(suites, &(&1.key_exchange == :ecdhe_rsa and &1.mac != :aead))
      assert Enum.any?(suites, &(&1.key_exchange == :rsa and &1.mac == :aead))
    end

    test "keeps the socket binary, raw, and passive" do
      mode = [packet: 4, mode: :list, active: true]
      set_env(mode)

      for options <- [TLS.options("example.com"), TLS.options("example.com", tls_options: mode)] do
        assert Keyword.take(options, [:packet, :mode, :active]) ==
                 [packet: :raw, mode: :binary, active: false]
      end
    end

    test "gives no check of the certificate with verify: :verify_none" do
      set_env(verify: :verify_none)
      options = TLS.options("example.com")
      assert options[:verify] == :verify_none

      for key <- [:cacerts, :cacertfile, :partial_chain, :customize_hostname_check] do
        refute Keyword.has_key?(options, key)
      end

      # The caller can ask for the check.
      options = TLS.options("example.com", tls_options: [verify: :verify_peer])
      assert options[:customize_hostname_check] == [match_fun: &TLS.match_fun/2]
    end

    test "keeps a check that the setting or the caller gives" do
      root = TestCertificates.root("Options Test CA")
      chain = &Function.identity/1
      checks = [partial_chain: chain, customize_hostname_check: [], cacerts: [root.cert]]

      set_env(checks)
      assert Keyword.take(TLS.options("example.com"), Keyword.keys(checks)) == checks

      set_env([])
      options = TLS.options("example.com", tls_options: checks)
      assert Keyword.take(options, Keyword.keys(checks)) == checks
    end

    test "gives a partial chain function for the certificate authorities of the options" do
      root = TestCertificates.root("Chain Test CA")
      other = TestCertificates.root("Other Test CA")
      peer = TestCertificates.server(other, names: ["example.com"]).cert

      # `:ssl` gives the chain from the root end: the last certificate is
      # the certificate of the peer.
      options = TLS.options("example.com", tls_options: [cacerts: [root.cert]])
      assert options[:partial_chain].([root.cert, peer]) == {:trusted_ca, root.cert}
      assert options[:partial_chain].([other.cert, peer]) == :unknown_ca

      file = Path.expand("../../support/ssl/test_ca.pem", __DIR__)
      [{:Certificate, authority, :not_encrypted}] = :public_key.pem_decode(File.read!(file))
      options = TLS.options("example.com", tls_options: [cacertfile: file])
      assert options[:partial_chain].([authority, peer]) == {:trusted_ca, authority}
      assert options[:partial_chain].([root.cert, peer]) == :unknown_ca
    end

    test "gives a server name with no brackets and no dot at its end" do
      assert TLS.options("[::1]")[:server_name_indication] == ~c"::1"
      assert TLS.options("example.com.")[:server_name_indication] == ~c"example.com"

      assert TLS.options("x", server_name: "Example.COM.")[:server_name_indication] ==
               ~c"Example.COM"
    end
  end

  # `:ssl` does not check the host name with
  # `server_name_indication: :disable`. The library checks it in a
  # function of the option `:verify_fun` (audit L-19).
  describe "options/2 with server_name_indication: :disable" do
    test "checks the host name in verify_fun, with no customize_hostname_check" do
      match = [match_fun: &TLS.match_fun/2]

      for {host, reference} <- [
            {"example.com", {:dns_id, ~c"example.com"}},
            {"Example.COM.", {:dns_id, ~c"Example.COM"}},
            {"127.0.0.1", {:ip, {127, 0, 0, 1}}},
            {"[::1]", {:ip, {0, 0, 0, 0, 0, 0, 0, 1}}}
          ] do
        set_env(server_name_indication: :disable)
        options = TLS.options(host)
        assert options[:server_name_indication] == :disable
        assert options[:verify_fun] == {&TLS.verify_host/4, {reference, match, nil}}
        refute Keyword.has_key?(options, :customize_hostname_check)
        assert Keyword.keys(options) == Enum.uniq(Keyword.keys(options))

        # The same from the options of the caller.
        set_env([])
        options = TLS.options(host, tls_options: [server_name_indication: :disable])
        assert options[:verify_fun] == {&TLS.verify_host/4, {reference, match, nil}}
      end
    end

    test "keeps the check and the function of the options in the state" do
      check = [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      user = {fn _cert, _event, state -> {:valid, state} end, :user_state}
      set_env(server_name_indication: :disable, customize_hostname_check: check, verify_fun: user)

      options = TLS.options("example.com")

      assert options[:verify_fun] ==
               {&TLS.verify_host/4, {{:dns_id, ~c"example.com"}, check, user}}

      refute Keyword.has_key?(options, :customize_hostname_check)
    end

    test "the other cases of the options" do
      # No check of the certificate: no check of the host name.
      set_env(server_name_indication: :disable, verify: :verify_none)
      options = TLS.options("example.com")
      refute Keyword.has_key?(options, :verify_fun)
      refute Keyword.has_key?(options, :customize_hostname_check)

      # A server name of the caller comes before the setting: `:ssl` sends
      # it and checks it.
      set_env(server_name_indication: :disable)
      options = TLS.options("example.com", server_name: "other.test")
      assert options[:server_name_indication] == ~c"other.test"
      refute Keyword.has_key?(options, :verify_fun)
      assert options[:customize_hostname_check] == [match_fun: &TLS.match_fun/2]
    end
  end

  # `:ssl` takes a function of arity 1 of old releases, with no
  # documentation. The check of the host name with
  # `server_name_indication: :disable` cannot cover that form: the library
  # refuses each form of `:verify_fun` that is not `{fun, state}` with a
  # function of arity 3 or 4.
  describe "options/2 and the option :verify_fun" do
    defp refused_verify_funs do
      [
        fn _reasons -> true end,
        fn _cert, _event, _state -> :ok end,
        {fn _cert, _event -> :ok end, :secret_state},
        {fn -> :ok end, :secret_state},
        {:not_a_function, :secret_state},
        :other,
        {}
      ]
    end

    test "refuses a verify_fun that is not {fun, state} with a function of arity 3 or 4" do
      for value <- refused_verify_funs(),
          extra <- [[], [server_name_indication: :disable], [verify: :verify_none]] do
        set_env([verify_fun: value] ++ extra)
        error = assert_raise ArgumentError, fn -> TLS.options("example.com") end

        assert Exception.message(error) ==
                 "The TLS option :verify_fun must be {fun, state}, with a function of arity 3 or 4"

        # The same from the options of the caller.
        set_env(extra)

        assert_raise ArgumentError, fn ->
          TLS.options("example.com", tls_options: [verify_fun: value])
        end
      end

      for fun <- [
            fn _cert, _event, state -> {:valid, state} end,
            fn _, _, _, s -> {:valid, s} end
          ],
          extra <- [[], [server_name_indication: :disable], [verify: :verify_none]] do
        set_env([verify_fun: {fun, :state}] ++ extra)
        assert [_options | _rest] = TLS.options("example.com")
      end
    end

    test "keeps the last value of each key, as :ssl does" do
      good = {fn _cert, _event, state -> {:valid, state} end, :state}
      legacy = fn _reasons -> true end

      # `:ssl` would use the second value.
      set_env(verify_fun: good, verify_fun: legacy)
      assert_raise ArgumentError, fn -> TLS.options("example.com") end

      set_env(verify_fun: legacy, verify_fun: good, server_name_indication: :disable)
      options = TLS.options("example.com")
      assert {verify_host, {_reference, _check, ^good}} = options[:verify_fun]
      assert verify_host == (&TLS.verify_host/4)

      # The second value of `:server_name_indication` is `:disable`: the
      # library checks the host name.
      set_env(server_name_indication: ~c"example.com", server_name_indication: :disable)
      options = TLS.options("example.com")
      assert options[:server_name_indication] == :disable
      assert {^verify_host, _state} = options[:verify_fun]
      refute Keyword.has_key?(options, :customize_hostname_check)

      # The trust store of the partial chain is the trust store of `:ssl`.
      root = TestCertificates.root("Last Test CA")
      other = TestCertificates.root("First Test CA")
      peer = peer()

      set_env(
        cacerts: [other.cert],
        cacerts: [root.cert],
        verify: :verify_none,
        verify: :verify_peer
      )

      options = TLS.options("example.com")
      assert options[:cacerts] == [root.cert]
      assert options[:verify] == :verify_peer
      assert options[:partial_chain].([root.cert, peer]) == {:trusted_ca, root.cert}
      assert options[:partial_chain].([other.cert, peer]) == :unknown_ca

      # Options of the caller that are not a keyword list: an
      # `ArgumentError`, which `Web.Socket.Transport` gives to the caller.
      assert_raise ArgumentError, fn ->
        TLS.options("example.com", tls_options: [{:reuse_sessions, false}, :reuse_sessions])
      end
    end

    # The options of `:ssl` with `verify_peer` always have a check of the
    # host name: `:customize_hostname_check` with a server name, or the
    # function `verify_host/4` with `server_name_indication: :disable`.
    property "gives :ssl a check of the host name with each verify_peer, or raises" do
      good3 = {fn _cert, _event, state -> {:valid, state} end, :three}
      good4 = {fn _cert, _event, state, _user -> {:valid, state} end, :four}
      verify_funs = [good3, good4 | refused_verify_funs()]

      entry =
        one_of([
          map(member_of(verify_funs), &{:verify_fun, &1}),
          map(member_of([:disable, ~c"other.test"]), &{:server_name_indication, &1}),
          map(member_of([:verify_peer, :verify_none]), &{:verify, &1}),
          constant({:customize_hostname_check, match_fun: fn _, _ -> :default end}),
          constant({:depth, 2})
        ])

      check all(
              setting <- list_of(entry, max_length: 6),
              caller <- list_of(entry, max_length: 4)
            ) do
        set_env(setting)
        defaults = [server_name_indication: ~c"example.com", verify: :verify_peer]

        effective = fn key ->
          last_value(caller, key) || last_value(setting, key) || defaults[key]
        end

        user = effective.(:verify_fun)

        if user in [nil, good3, good4] do
          options = TLS.options("example.com", tls_options: caller)
          assert Keyword.keys(options) == Enum.uniq(Keyword.keys(options))
          assert options[:verify] == effective.(:verify)

          cond do
            options[:verify] == :verify_none ->
              assert options[:verify_fun] == user

            effective.(:server_name_indication) == :disable ->
              assert {verify_host, {{:dns_id, ~c"example.com"}, _check, ^user}} =
                       options[:verify_fun]

              assert verify_host == (&TLS.verify_host/4)
              refute Keyword.has_key?(options, :customize_hostname_check)

            true ->
              assert options[:server_name_indication] == ~c"other.test" or
                       options[:server_name_indication] == ~c"example.com"

              assert Keyword.has_key?(options, :customize_hostname_check)
              assert options[:verify_fun] == user
          end
        else
          assert_raise ArgumentError, fn -> TLS.options("example.com", tls_options: caller) end
        end
      end
    end

    defp last_value(list, key) do
      list
      |> Enum.filter(&match?({^key, _value}, &1))
      |> List.last()
      |> then(&(&1 && elem(&1, 1)))
    end

    test "fetch and connect reject with the error, with no crash report" do
      set_env(verify_fun: fn _reasons -> true end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          fetch = catch_exit(Web.Promise.await(Web.fetch("https://127.0.0.1:59999/")))
          assert %Web.TypeError{message: message, cause: %ArgumentError{} = cause} = fetch
          assert message == "fetch failed: " <> cause.message

          socket = Web.connect("127.0.0.1:59999", secure_transport: "on")
          connect = catch_exit(Web.Promise.await(socket.opened))
          assert %Web.TypeError{cause: %ArgumentError{}} = connect
        end)

      refute log =~ "[error]"

      # The same for a setting that is not a keyword list.
      set_env(:not_a_keyword_list)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          fetch = catch_exit(Web.Promise.await(Web.fetch("https://127.0.0.1:59999/")))
          assert %Web.TypeError{message: message, cause: %ArgumentError{} = cause} = fetch
          assert message == "fetch failed: " <> cause.message
        end)

      refute log =~ "[error]"
    end
  end

  describe "verify_host/4" do
    setup do
      root = TestCertificates.root("Verify Host Test CA")

      server =
        TestCertificates.server(root, names: ["*.example.com"], addresses: [{127, 0, 0, 2}])

      %{root: root, der: server.cert, cert: :public_key.pkix_decode_cert(server.cert, :otp)}
    end

    defp disabled(host, options \\ []) do
      tls_options = [server_name_indication: :disable] ++ options
      {fun, state} = TLS.options(host, tls_options: tls_options)[:verify_fun]
      assert fun == (&TLS.verify_host/4)
      state
    end

    test "has the answers of the default function of :ssl, and checks the peer", context do
      %{cert: cert, der: der} = context
      state = disabled("a.example.com")

      assert TLS.verify_host(cert, der, :valid_peer, state) == {:valid, state}
      assert TLS.verify_host(cert, der, :valid, state) == {:valid, state}
      assert TLS.verify_host(cert, der, {:extension, :any}, state) == {:unknown, state}

      assert TLS.verify_host(cert, der, {:bad_cert, :cert_expired}, state) ==
               {:fail, {:bad_cert, :cert_expired}}

      for host <- ["a.b.example.com", "example.com", "attacker.example", "127.0.0.1"] do
        assert TLS.verify_host(cert, der, :valid_peer, disabled(host)) ==
                 {:fail, {:bad_cert, :hostname_check_failed}}
      end

      state = disabled("127.0.0.2")
      assert TLS.verify_host(cert, der, :valid_peer, state) == {:valid, state}

      # Only the certificate of the peer gets the check.
      state = disabled("attacker.example")
      assert TLS.verify_host(cert, der, :valid, state) == {:valid, state}
    end

    test "gives the result of the check to the function of the options", context do
      %{cert: cert, der: der} = context
      test = self()

      three = fn _cert, event, count ->
        send(test, {:three, event})
        if event == :valid_peer, do: {:valid, count + 1}, else: {:fail, event}
      end

      four = fn ^cert, ^der, event, count ->
        send(test, {:four, event})
        {:valid, count + 1}
      end

      state = disabled("a.example.com", verify_fun: {three, 0})

      assert {:valid, {_reference, _check, {^three, 1}}} =
               TLS.verify_host(cert, der, :valid_peer, state)

      assert_received {:three, :valid_peer}

      state = disabled("attacker.example", verify_fun: {three, 0})

      assert TLS.verify_host(cert, der, :valid_peer, state) ==
               {:fail, {:bad_cert, :hostname_check_failed}}

      assert_received {:three, {:bad_cert, :hostname_check_failed}}

      # A function can accept a certificate for a different host, as with
      # `:ssl` and its check.
      state = disabled("attacker.example", verify_fun: {four, 0})

      assert {:valid, {_reference, _check, {^four, 1}}} =
               TLS.verify_host(cert, der, :valid_peer, state)

      assert_received {:four, {:bad_cert, :hostname_check_failed}}

      assert {:valid, {_reference, _check, {^four, 1}}} =
               TLS.verify_host(cert, der, {:extension, :any}, state)

      assert_received {:four, {:extension, :any}}
    end

    # The names of the certificate are near the host. The answer is the
    # answer of `:ssl` when it sends the name and checks it itself: see
    # `verify_hostname/4` of `ssl_certificate`.
    property "gives the answer of the check of :ssl with a server name", context do
      check all(
              reference <- name(),
              entries <- list_of(presented(reference), min_length: 1, max_length: 3),
              max_runs: 60
            ) do
        server = TestCertificates.server(context.root, names: entries)
        cert = :public_key.pkix_decode_cert(server.cert, :otp)
        sni = TLS.options(reference)
        name = sni[:server_name_indication]

        id =
          case :inet.parse_strict_address(name) do
            {:ok, address} -> {:ip, address}
            {:error, _reason} -> {:dns_id, name}
          end

        expected = :public_key.pkix_verify_hostname(cert, [id], sni[:customize_hostname_check])
        state = disabled(reference)
        result = TLS.verify_host(cert, server.cert, :valid_peer, state)

        if expected,
          do: assert(result == {:valid, state}),
          else: assert(result == {:fail, {:bad_cert, :hostname_check_failed}})
      end
    end
  end

  describe "partial_chain/2" do
    # The text of a certificate in a file of certificate authorities, with
    # the line end and the number of characters in a line.
    defp pem(certificate, line_end \\ "\n", width \\ 64) do
      lines =
        certificate
        |> Base.encode64()
        |> String.to_charlist()
        |> Enum.chunk_every(width)
        |> Enum.map(&List.to_string/1)

      Enum.map_join(
        ["-----BEGIN CERTIFICATE-----"] ++ lines ++ ["-----END CERTIFICATE-----"],
        &(&1 <> line_end)
      )
    end

    defp trust_file(text) do
      path = Path.join(System.tmp_dir!(), "web-trust-#{System.unique_integer([:positive])}.pem")
      File.write!(path, text)
      on_exit(fn -> File.rm(path) end)
      {:file, path}
    end

    # `:ssl` ignores an exception of the function.
    defp answer(trust, chain) do
      TLS.partial_chain(trust, chain)
    rescue
      _error -> :ignored
    end

    # The certificate of a server: the last certificate of a chain.
    defp peer, do: TestCertificates.server(TestCertificates.root("Peer Test CA")).cert

    # A self-signed certificate with the key of `root` and other bytes.
    defp same_key(root, name),
      do:
        :public_key.pkix_test_root_cert(String.to_charlist(name), key: root.key, digest: :sha256)

    # The answer of the function, and the certificates that it decoded. A
    # different process calls the function: a process cannot trace its
    # own calls.
    defp decoded(trust, chain) do
      session = :trace.session_create(:partial_chain, self(), [])
      test = self()

      pid =
        spawn_link(fn ->
          receive do
            :go -> send(test, {:answer, self(), answer(trust, chain)})
          end
        end)

      try do
        1 = :trace.process(session, pid, true, [:call])
        1 = :trace.function(session, {:public_key, :pkix_decode_cert, 2}, true, [])
        send(pid, :go)
        assert_receive {:answer, ^pid, answer}, 5_000
        ref = :trace.delivered(session, pid)
        assert_receive {:trace_delivered, ^pid, ^ref}, 5_000
        {answer, decoded_certificates(pid, [])}
      after
        :trace.session_destroy(session)
      end
    end

    defp decoded_certificates(pid, acc) do
      receive do
        {:trace, ^pid, :call, {:public_key, :pkix_decode_cert, [der, _type]}} ->
          decoded_certificates(pid, [der | acc])
      after
        0 -> acc
      end
    end

    # An entry that is not a certificate. It is not a trust anchor, and it
    # does not stop the comparison of the keys.
    @bad "not a certificate"

    test "decodes no trusted certificate for a chain that starts at a trusted certificate" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      second = same_key(root, "Second Test CA")
      peer = peer()

      for trust <- [
            {:cacerts, [other.cert, root.cert]},
            trust_file(pem(other.cert) <> pem(root.cert))
          ] do
        {answer, decoded} = decoded(trust, [root.cert, peer])
        assert answer == {:trusted_ca, root.cert}
        refute other.cert in decoded

        # Only a chain that does not start there decodes them.
        {answer, decoded} = decoded(trust, [second.cert, peer])
        assert answer == {:trusted_ca, second.cert}
        assert other.cert in decoded
      end
    end

    test "keeps only the DER of the certificate authorities in the function of the options" do
      root = TestCertificates.root("Trusted Test CA")
      entry = {:cert, root.cert, :public_key.pkix_decode_cert(root.cert, :otp)}
      function = TLS.options("example.com", tls_options: [cacerts: [@bad, entry]])[:partial_chain]

      assert function.([root.cert, peer()]) == {:trusted_ca, root.cert}
      assert :erlang.fun_info(function, :env) == {:env, [{:cacerts, [@bad, root.cert]}]}
    end

    test "leaves out a trusted certificate that does not decode" do
      root = TestCertificates.root("Trusted Test CA")
      second = same_key(root, "Second Test CA")
      peer = peer()

      # An entry of `:public_key.cacerts_get/0` has the DER and the
      # `:otp` record: the function keeps the DER.
      entry = {:cert, @bad, :public_key.pkix_decode_cert(root.cert, :otp)}
      function = TLS.options("example.com", tls_options: [cacerts: [entry, root.cert]])

      for trust <- [
            {:cacerts, [@bad, root.cert]},
            {:cacerts, [root.cert, @bad]},
            trust_file(pem(@bad) <> pem(root.cert))
          ] do
        assert TLS.partial_chain(trust, [second.cert, peer]) == {:trusted_ca, second.cert}
      end

      assert function[:partial_chain].([second.cert, peer]) == {:trusted_ca, second.cert}
      assert TLS.partial_chain({:cacerts, [@bad]}, [second.cert, peer]) == :unknown_ca
    end

    test "finds a trusted certificate in a file with each line end and each line length" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      peer = peer()

      for line_end <- ["\n", "\r\n"], width <- [1, 64, 76, 10_000] do
        text =
          "A text before.\n" <>
            pem(@bad, line_end, width) <>
            line_end <>
            pem(other.cert, line_end, width) <>
            "A text between." <>
            line_end <> pem(root.cert, line_end, width) <> "A text after."

        file = trust_file(text)
        assert TLS.partial_chain(file, [root.cert, peer]) == {:trusted_ca, root.cert}
        assert TLS.partial_chain(file, [other.cert, root.cert, peer]) == {:trusted_ca, other.cert}
      end
    end

    test "does not find a certificate in a file that has only a part of its text" do
      # The text of this certificate has padding at its end: the decode of
      # the file refuses a text after the padding.
      root =
        fn -> TestCertificates.root("Trusted Test CA") end
        |> Stream.repeatedly()
        |> Enum.find(&(rem(byte_size(&1.cert), 3) != 0))

      peer = peer()
      [first, second | lines] = String.split(pem(root.cert), "\n", trim: true)
      last = List.last(lines)

      for text <- [
            "",
            "A text with no certificate.\n",
            # The block has no start.
            Enum.join([second | lines] ++ [""], "\n"),
            # The block has no end.
            Enum.join([first, second | Enum.drop(lines, -1)], "\n"),
            # The block has only the first line of the certificate.
            Enum.join([first, second, last, ""], "\n"),
            # The block has more lines than the certificate.
            Enum.join([first, second] ++ Enum.drop(lines, -1) ++ ["AAAA", last, ""], "\n"),
            Enum.join([first, second, "AAAA"] ++ lines ++ [""], "\n"),
            # The block is not a block of a certificate.
            String.replace(pem(root.cert), "CERTIFICATE", "X509 CRL")
          ] do
        refute match?({:trusted_ca, _certificate}, answer(trust_file(text), [root.cert, peer]))
      end
    end

    test "raises an exception for a file that it cannot read" do
      root = TestCertificates.root("Trusted Test CA")
      {:file, path} = trust_file("")
      File.rm!(path)

      assert answer({:file, path}, [root.cert, peer()]) == :ignored
    end

    test "decodes the file when the comparison of the text does not find the certificate" do
      root = TestCertificates.root("Trusted Test CA")
      lines = String.split(pem(root.cert), "\n", trim: true)
      peer = peer()

      # Space characters at the end of a line, empty lines, and lines that
      # end with a carriage return only.
      for line_end <- [" \n", "\t\n", "\n\n", "\r"] do
        file = trust_file(Enum.join(lines, line_end))
        assert TLS.partial_chain(file, [root.cert, peer]) == {:trusted_ca, root.cert}
      end
    end

    test "starts the chain at a certificate that has the key of a trusted CA and other bytes" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      third = TestCertificates.root("Third Test CA")
      second = same_key(root, "Second Test CA")
      refute second.cert == root.cert
      peer = peer()

      for trust <- [
            {:cacerts, [other.cert, root.cert]},
            trust_file(pem(other.cert) <> pem(root.cert))
          ] do
        assert TLS.partial_chain(trust, [second.cert, peer]) == {:trusted_ca, second.cert}

        # The comparison of the keys examines each certificate.
        assert TLS.partial_chain(trust, [third.cert, second.cert, peer]) ==
                 {:trusted_ca, second.cert}
      end

      for trust <- [{:cacerts, [other.cert]}, trust_file(pem(other.cert))] do
        assert TLS.partial_chain(trust, [second.cert, peer]) == :unknown_ca
      end
    end

    test "starts the chain at a root that a different root signed" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      cross = TestCertificates.cross_signed(root, other)
      peer = TestCertificates.server(root, names: ["example.com"]).cert

      for trust <- [{:cacerts, [root.cert]}, trust_file(pem(root.cert))] do
        assert TLS.partial_chain(trust, [other.cert, cross, peer]) == {:trusted_ca, cross}
        assert TLS.partial_chain(trust, [cross, peer]) == {:trusted_ca, cross}
      end

      assert TLS.partial_chain({:cacerts, [other.cert]}, [other.cert, cross, peer]) ==
               {:trusted_ca, other.cert}

      assert TLS.partial_chain({:cacerts, [peer]}, [other.cert, cross, peer]) == :unknown_ca
    end

    # Mint 1.12 has the same rules for the trust anchors. Its function is
    # an oracle of the tests, with the decoded trusted certificates.
    property "gives the answer of Mint 1.12 for each chain and each trust store" do
      year = Date.utc_today().year
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      expired = TestCertificates.root("Expired Test CA", validity: {{2001, 1, 1}, {2002, 1, 1}})

      later =
        TestCertificates.root("Later Test CA", validity: {{year + 1, 1, 1}, {year + 2, 1, 1}})

      chain = TestCertificates.server(root, names: ["example.com"], intermediates: 1)
      leaf = TestCertificates.server(root, names: ["a.example.com"])

      pool = [
        root.cert,
        other.cert,
        expired.cert,
        later.cert,
        same_key(root, "Second Test CA").cert,
        same_key(expired, "Valid Test CA").cert,
        TestCertificates.cross_signed(root, other),
        chain.cert,
        hd(chain.chain),
        leaf.cert,
        TestCertificates.signed_by(leaf, names: ["example.com"]).cert,
        TestCertificates.self_signed(names: ["b.example.com"]).cert
      ]

      check all(
              chain <- list_of(member_of(pool), max_length: 5),
              trusted <- list_of(member_of(pool), max_length: 4)
            ) do
        decoded = Enum.map(trusted, &:public_key.pkix_decode_cert(&1, :plain))
        expected = MintSSL.partial_chain(decoded, chain)

        assert TLS.partial_chain({:cacerts, trusted}, chain) == expected
        assert TLS.partial_chain(trust_file(Enum.map_join(trusted, &pem/1)), chain) == expected
      end
    end

    test "never gives the certificate of the peer" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      second = same_key(root, "Second Test CA")

      for trust <- [{:cacerts, [root.cert]}, trust_file(pem(root.cert))] do
        # The certificate of the peer is a trusted CA, or it has the key
        # of a trusted CA.
        for chain <- [
              [root.cert],
              [second.cert],
              [other.cert, root.cert],
              [other.cert, second.cert]
            ] do
          assert TLS.partial_chain(trust, chain) == :unknown_ca
        end
      end

      assert TLS.partial_chain({:cacerts, [root.cert]}, []) == :unknown_ca
    end

    test "gives only a CA or a self-signed certificate of the trust store" do
      root = TestCertificates.root("Trusted Test CA")
      chain = TestCertificates.server(root, names: ["example.com"], intermediates: 1)
      [intermediate | _root] = chain.chain
      leaf = TestCertificates.server(root, names: ["a.example.com"])
      self_signed = TestCertificates.self_signed(names: ["b.example.com"])
      signed = TestCertificates.signed_by(leaf, names: ["example.com"])
      peer = peer()

      # An intermediate CA, and a self-signed certificate.
      for anchor <- [intermediate, self_signed.cert],
          trust <- [{:cacerts, [anchor]}, trust_file(pem(anchor))] do
        assert TLS.partial_chain(trust, [anchor, peer]) == {:trusted_ca, anchor}
      end

      # An end-entity certificate: the comparison of the bytes and the
      # comparison of the keys do not give it.
      for trust <- [{:cacerts, [leaf.cert]}, trust_file(pem(leaf.cert))] do
        assert TLS.partial_chain(trust, [leaf.cert, signed.cert]) == :unknown_ca
        assert TLS.partial_chain(trust, [root.cert, leaf.cert, signed.cert]) == :unknown_ca
      end
    end

    test "does not start the chain at an expired certificate" do
      year = Date.utc_today().year
      expired = TestCertificates.root("Expired Test CA", validity: {{2001, 1, 1}, {2002, 1, 1}})

      later =
        TestCertificates.root("Later Test CA", validity: {{year + 1, 1, 1}, {year + 2, 1, 1}})

      root = TestCertificates.root("Trusted Test CA")
      peer = peer()

      for certificate <- [expired, later],
          trust <- [
            {:cacerts, [certificate.cert, root.cert]},
            trust_file(pem(certificate.cert) <> pem(root.cert))
          ] do
        assert TLS.partial_chain(trust, [certificate.cert, peer]) == :unknown_ca

        assert TLS.partial_chain(trust, [certificate.cert, root.cert, peer]) ==
                 {:trusted_ca, root.cert}
      end
    end

    test "gives no trusted certificate that is not valid now" do
      year = Date.utc_today().year
      peer = peer()

      for validity <- [{{2001, 1, 1}, {2002, 1, 1}}, {{year + 1, 1, 1}, {year + 2, 1, 1}}] do
        trusted = TestCertificates.root("Trusted Test CA", validity: validity)
        # A certificate with the same key that is valid now.
        second = same_key(trusted, "Second Test CA")

        for trust <- [{:cacerts, [trusted.cert]}, trust_file(pem(trusted.cert))] do
          assert TLS.partial_chain(trust, [second.cert, peer]) == :unknown_ca
        end
      end
    end
  end

  describe "for_peer/2" do
    test "removes a server name that is the address of the peer" do
      for {name, peer} <- [
            {"127.0.0.1", {127, 0, 0, 1}},
            {"0.0.0.0", {0, 0, 0, 0}},
            {"9.9.9.9", {9, 9, 9, 9}},
            {"::", {0, 0, 0, 0, 0, 0, 0, 0}},
            {"[::1]", {0, 0, 0, 0, 0, 0, 0, 1}},
            {"::1", {0, 0, 0, 0, 0, 0, 0, 1}},
            {"0:0:0:0:0:0:0:1", {0, 0, 0, 0, 0, 0, 0, 1}}
          ] do
        options = TLS.options(name)
        assert Keyword.has_key?(options, :server_name_indication)
        assert TLS.for_peer(options, peer) == Keyword.delete(options, :server_name_indication)
      end
    end

    test "keeps each other server name" do
      for {name, peer} <- [
            {"example.com", {127, 0, 0, 1}},
            {"127.0.0.1", {127, 0, 0, 2}},
            {"127.0.0.1", {0, 0, 0, 0, 0, 0, 0, 1}},
            {"127.0.0.1", ~c"127.0.0.1"},
            {"127.0.0.1", nil},
            {"127.1", {127, 0, 0, 1}}
          ] do
        options = TLS.options(name)
        assert TLS.for_peer(options, peer) == options
      end

      # The setting can stop the Server Name Indication.
      options = TLS.options("127.0.0.1", tls_options: [server_name_indication: :disable])
      assert TLS.for_peer(options, {127, 0, 0, 1}) == options
    end

    property "removes the server name only when it is the text of the address of the peer" do
      ipv4 = tuple(List.to_tuple(List.duplicate(integer(0..255), 4)))
      ipv6 = tuple(List.to_tuple(List.duplicate(one_of([constant(0), integer(0..65_535)]), 8)))
      address = one_of([ipv4, ipv6])
      text = fn address -> address |> :inet.ntoa() |> List.to_string() end

      check all(
              peer <- address,
              other <- address,
              name <-
                one_of([
                  constant(text.(peer)),
                  constant(String.upcase(text.(peer))),
                  constant(text.(other)),
                  name(),
                  odd_name()
                ])
            ) do
        options = [server_name_indication: String.to_charlist(name), depth: 4]

        expected =
          if :inet.parse_strict_address(String.to_charlist(name)) == {:ok, peer},
            do: [depth: 4],
            else: options

        assert TLS.for_peer(options, peer) == expected
      end
    end
  end

  describe "for_socket/1" do
    test "removes a server name that is an IP address, and checks an entry iPAddress against it" do
      for {name, bytes} <- [
            {"10.9.8.7", [10, 9, 8, 7]},
            {"[::1]", List.duplicate(0, 15) ++ [1]},
            {"fd00::102", [0xFD] ++ List.duplicate(0, 13) ++ [1, 2]}
          ] do
        options = TLS.for_socket(TLS.options(name))
        refute Keyword.has_key?(options, :server_name_indication)
        match = options[:customize_hostname_check][:match_fun]

        # The first argument is the address of the peer: the proxy.
        assert match.({:ip, {127, 0, 0, 1}}, {:iPAddress, bytes})
        refute match.({:ip, {127, 0, 0, 1}}, {:iPAddress, [127, 0, 0, 1]})
        refute match.({:ip, {127, 0, 0, 1}}, {:dNSName, String.to_charlist(name)})
      end
    end

    test "keeps the other entries of the check, and adds a check when the options have none" do
      options = [server_name_indication: ~c"10.9.8.7", customize_hostname_check: [a: 1]]
      assert [customize_hostname_check: [match_fun: match, a: 1]] = TLS.for_socket(options)
      assert is_function(match, 2)

      assert [depth: 4, customize_hostname_check: [match_fun: match]] =
               TLS.for_socket(server_name_indication: ~c"::1", depth: 4)

      assert match.(nil, {:iPAddress, List.duplicate(0, 15) ++ [1]})
    end

    test "keeps each other server name" do
      for name <- ["example.com", "127.1", "1example.com", "a:b"] do
        options = TLS.options(name)
        assert TLS.for_socket(options) == options
      end

      for options <- [[], [server_name_indication: :disable], [server_name_indication: []]] do
        assert TLS.for_socket(options) == options
      end
    end
  end

  # The comparison of a host name with an entry `dNSName` of a
  # certificate, and the answer of the library.
  @names [
    {"example.com", "example.com", true},
    {"EXAMPLE.com", "example.COM", true},
    {"a.example.com", "*.example.com", true},
    {"A.EXAMPLE.com", "*.example.COM", true},
    # A wildcard is for one label.
    {"a.b.example.com", "*.example.com", false},
    {"example.com", "*.example.com", false},
    # Two or more labels come after a wildcard, and none is empty.
    {"example.com", "*.com", false},
    {"a.example.com.", "*.example.com.", false},
    {"a..com", "*..com", false},
    # The label of a wildcard has only letters, digits, `-`, and `_`.
    {"a-b_1.example.com", "*.example.com", true},
    {"xn--bcher-kva.example.com", "*.example.com", true},
    {"a!b.example.com", "*.example.com", false},
    # The wildcard is the complete first label.
    {"foo.example.com", "f*.example.com", false},
    {"foo.example.com", "*oo.example.com", false},
    {"foo.example.com", "f*o.example.com", false},
    {"f", "f*", false},
    {"localhost", "*", false},
    {"a.b.example.com", "a.*.example.com", false},
    {"a.b.example.com", "*.*.example.com", false},
    # A wildcard is not for an empty label.
    {".example.com", "*.example.com", false},
    # Each other name must be equal.
    {"example.com", "example.org", false},
    {"example.com.", "example.com", false},
    {"xexample.com", "example.com", false}
  ]

  describe "match_fun/2" do
    test "compares a DNS name with an entry dNSName (RFC 9525, section 6.3)" do
      https = :public_key.pkix_verify_hostname_match_fun(:https)

      for {reference, presented, expected} <- @names do
        reference = {:dns_id, String.to_charlist(reference)}
        presented = {:dNSName, String.to_charlist(presented)}

        assert {reference, presented, TLS.match_fun(reference, presented)} ==
                 {reference, presented, expected}

        # The function of Erlang/OTP for HTTPS accepts more names: a
        # partial wildcard such as `f*.example.com`, and before Erlang/OTP
        # 29.2 also `*.com`. It gives `:default` for a name with no
        # wildcard: the names must be equal.
        if expected do
          assert {reference, presented, https.(reference, presented) in [true, :default]} ==
                   {reference, presented, true}
        end
      end
    end

    test "gives an IP address to the comparison of :public_key" do
      assert TLS.match_fun({:ip, {127, 0, 0, 1}}, {:iPAddress, [127, 0, 0, 1]}) == :default
      assert TLS.match_fun({:ip, {127, 0, 0, 1}}, {:iPAddress, [127, 0, 0, 2]}) == :default
    end

    test "compares an IP address only with an entry iPAddress, and a name only with dNSName" do
      for {reference, presented} <- [
            {{:ip, {127, 0, 0, 1}}, {:dNSName, ~c"127.0.0.1"}},
            {{:dns_id, ~c"127.0.0.1"}, {:iPAddress, [127, 0, 0, 1]}},
            {{:dns_id, ~c"example.com"}, {:uniformResourceIdentifier, ~c"https://example.com"}},
            {{:uri_id, ~c"https://example.com"}, {:dNSName, ~c"example.com"}},
            {{:dns_id, ~c"example.com"}, {:rfc822Name, ~c"example.com"}},
            # The Common Name of the subject is not the name of a server
            # (RFC 9525). Erlang/OTP 27 and before gave it to the function
            # in this form, for a certificate with no alternative name.
            {~c"example.com", {:cn, ~c"example.com"}}
          ] do
        assert {reference, presented, TLS.match_fun(reference, presented)} ==
                 {reference, presented, false}
      end
    end

    test "is the check of :public_key for a certificate" do
      root = TestCertificates.root("Match Test CA")
      loopback6 = {0, 0, 0, 0, 0, 0, 0, 1}

      certificate =
        TestCertificates.server(root,
          names: ["*.example.com", "127.0.0.1"],
          addresses: [{127, 0, 0, 2}, loopback6]
        )

      verify = fn reference ->
        options = [match_fun: &TLS.match_fun/2]
        :public_key.pkix_verify_hostname(certificate.cert, [reference], options)
      end

      assert verify.({:dns_id, ~c"a.example.com"})
      refute verify.({:dns_id, ~c"a.b.example.com"})
      refute verify.({:dns_id, ~c"example.com"})

      # An IP address matches the same bytes in an entry `iPAddress`
      # (RFC 9525, section 6.4).
      assert verify.({:ip, {127, 0, 0, 2}})
      assert verify.({:ip, loopback6})
      refute verify.({:ip, {127, 0, 0, 3}})
      # The address 127.0.0.1 is only in an entry `dNSName`.
      refute verify.({:ip, {127, 0, 0, 1}})
      # The text of an address is not a DNS name of an entry `iPAddress`.
      refute verify.({:dns_id, ~c"127.0.0.2"})
    end
  end

  describe "name_match?/2" do
    defp label, do: string([?a, ?b, ?A, ?B, ?1, ?-, ?_, ?!], min_length: 1, max_length: 3)
    defp name, do: map(list_of(label(), min_length: 1, max_length: 4), &Enum.join(&1, "."))

    # A name that is not a host name: it can have the wildcard character,
    # and an empty label.
    defp odd_name do
      label = one_of([label(), constant("*"), constant("")])
      map(list_of(label, min_length: 1, max_length: 4), &Enum.join(&1, "."))
    end

    # A name with a different case of some letters.
    defp other_case(name) do
      map(list_of(boolean(), length: String.length(name)), fn flips ->
        name |> String.graphemes() |> Enum.zip(flips) |> Enum.map_join(&flip/1)
      end)
    end

    defp flip({letter, false}), do: letter

    defp flip({letter, true}) do
      if letter == String.upcase(letter), do: String.downcase(letter), else: String.upcase(letter)
    end

    # An entry of a certificate that is near the reference name: the same
    # name, a wildcard for one or more labels of it, a wildcard that is
    # not the complete first label, or a different name.
    defp presented(reference) do
      labels = String.split(reference, ".")

      bind(integer(0..length(labels)), fn count ->
        parent = labels |> Enum.drop(count) |> Enum.join(".")

        one_of([
          other_case(reference),
          constant("*." <> parent),
          constant("*" <> parent),
          constant("*"),
          constant("*." <> reference),
          constant(Enum.join(List.replace_at(labels, count - 1, "*"), ".")),
          map(label(), &(&1 <> "*." <> parent)),
          map(label(), &("*" <> &1 <> "." <> parent)),
          map(name(), &("*." <> &1)),
          name()
        ])
      end)
    end

    # The rule of RFC 9525, section 6.3, on the labels of the names, with
    # the two rules of Erlang/OTP 29.2 for a wildcard: two or more labels
    # after it, and a label of letters, digits, `-`, and `_` for it.
    defp model(reference, presented) do
      reference = labels(reference)
      presented = labels(presented)

      case presented do
        ["*" | parent] ->
          length(parent) >= 2 and "" not in parent and no_wildcard?(parent) and
            match?([first | ^parent] when first != "", reference) and
            hd(reference) =~ ~r/^[a-z0-9_-]+$/

        _no_wildcard_label ->
          no_wildcard?(presented) and reference == presented
      end
    end

    defp labels(name), do: name |> String.downcase(:ascii) |> String.split(".")
    defp no_wildcard?(labels), do: not Enum.any?(labels, &String.contains?(&1, "*"))

    defp name_match?(reference, presented),
      do: TLS.name_match?(String.to_charlist(reference), String.to_charlist(presented))

    property "gives the answer of a model of RFC 9525, section 6.3" do
      check all(
              reference <- one_of([name(), odd_name()]),
              presented <- presented(reference),
              max_runs: 2_000
            ) do
        assert {reference, presented, name_match?(reference, presented)} ==
                 {reference, presented, model(reference, presented)}
      end
    end

    property "accepts no name that the function of Erlang/OTP for HTTPS refuses" do
      https = :public_key.pkix_verify_hostname_match_fun(:https)

      check all(reference <- name(), presented <- presented(reference), max_runs: 2_000) do
        if name_match?(reference, presented) do
          answer =
            https.(
              {:dns_id, String.to_charlist(reference)},
              {:dNSName, String.to_charlist(presented)}
            )

          # `:default` is the comparison of the equal names.
          assert {reference, presented, answer in [true, :default]} ==
                   {reference, presented, true}
        end
      end
    end

    test "matches the examples of each kind" do
      # The property makes each kind of pair: these are examples of them.
      assert name_match?("a.b", "A.B")
      assert name_match?("a.b.c", "*.b.c")
      refute name_match?("a.b", "*.b")
      refute name_match?("a!.b.c", "*.b.c")
      refute name_match?("a.b.c", "*.c")
      refute name_match?("ab.c", "a*.c")
      refute name_match?("a.b", "*")
      refute name_match?("a.", "*.")
      refute name_match?("a.*.c", "*.*.c")
    end
  end
end
