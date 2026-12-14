defmodule Web.Socket.TLSTest do
  # The TLS options of each client connection of the library, and the
  # check of the host name. The tests change the setting `:tls_options`,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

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

      options = TLS.options("example.com", tls_options: [cacerts: [root.cert]])
      assert options[:partial_chain].([other.cert, root.cert]) == {:trusted_ca, root.cert}
      assert options[:partial_chain].([other.cert]) == :unknown_ca

      file = Path.expand("../../support/ssl/test_ca.pem", __DIR__)
      [{:Certificate, authority, :not_encrypted}] = :public_key.pem_decode(File.read!(file))
      options = TLS.options("example.com", tls_options: [cacertfile: file])
      assert options[:partial_chain].([authority]) == {:trusted_ca, authority}
      assert options[:partial_chain].([root.cert]) == :unknown_ca
    end

    test "gives a server name with no brackets and no dot at its end" do
      assert TLS.options("[::1]")[:server_name_indication] == ~c"::1"
      assert TLS.options("example.com.")[:server_name_indication] == ~c"example.com"

      assert TLS.options("x", server_name: "Example.COM.")[:server_name_indication] ==
               ~c"Example.COM"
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

    # An entry that is not a certificate stops the decode of the trusted
    # certificates.
    @bad "not a certificate"

    test "decodes no trusted certificate for a chain that starts at a trusted certificate" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")

      for trust <- [{:cacerts, [@bad, root.cert]}, trust_file(pem(@bad) <> pem(root.cert))] do
        assert TLS.partial_chain(trust, [root.cert, other.cert]) == {:trusted_ca, root.cert}
        # Only a chain that does not start there decodes them.
        assert answer(trust, [other.cert, root.cert]) == :ignored
      end
    end

    test "keeps only the DER of the certificate authorities in the function of the options" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      entry = {:cert, root.cert, :public_key.pkix_decode_cert(root.cert, :otp)}
      function = TLS.options("example.com", tls_options: [cacerts: [@bad, entry]])[:partial_chain]

      assert function.([root.cert, other.cert]) == {:trusted_ca, root.cert}
      assert :erlang.fun_info(function, :env) == {:env, [{:cacerts, [@bad, root.cert]}]}
    end

    test "finds a trusted certificate in a file with each line end and each line length" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")

      for line_end <- ["\n", "\r\n"], width <- [1, 64, 76, 10_000] do
        text =
          "A text before.\n" <>
            pem(@bad, line_end, width) <>
            line_end <>
            pem(other.cert, line_end, width) <>
            "A text between." <>
            line_end <> pem(root.cert, line_end, width) <> "A text after."

        file = trust_file(text)
        assert TLS.partial_chain(file, [root.cert]) == {:trusted_ca, root.cert}
        assert TLS.partial_chain(file, [other.cert, root.cert]) == {:trusted_ca, other.cert}
      end
    end

    test "does not find a certificate in a file that has only a part of its text" do
      # The text of this certificate has padding at its end: the decode of
      # the file refuses a text after the padding.
      root =
        fn -> TestCertificates.root("Trusted Test CA") end
        |> Stream.repeatedly()
        |> Enum.find(&(rem(byte_size(&1.cert), 3) != 0))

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
        refute match?({:trusted_ca, _certificate}, answer(trust_file(text), [root.cert]))
      end
    end

    test "raises an exception for a file that it cannot read" do
      root = TestCertificates.root("Trusted Test CA")
      {:file, path} = trust_file("")
      File.rm!(path)

      assert answer({:file, path}, [root.cert]) == :ignored
    end

    test "decodes the file when the comparison of the text does not find the certificate" do
      root = TestCertificates.root("Trusted Test CA")
      lines = String.split(pem(root.cert), "\n", trim: true)

      # Space characters at the end of a line, empty lines, and lines that
      # end with a carriage return only.
      for line_end <- [" \n", "\t\n", "\n\n", "\r"] do
        file = trust_file(Enum.join(lines, line_end))
        assert TLS.partial_chain(file, [root.cert]) == {:trusted_ca, root.cert}
      end
    end

    test "starts the chain at a certificate that has the key of a trusted CA and other bytes" do
      root = TestCertificates.root("Trusted Test CA")
      other = TestCertificates.root("Other Test CA")
      # A second certificate of the key of the root.
      second = :public_key.pkix_test_root_cert(~c"Second Test CA", key: root.key, digest: :sha256)
      refute second.cert == root.cert

      for trust <- [
            {:cacerts, [other.cert, root.cert]},
            trust_file(pem(other.cert) <> pem(root.cert))
          ] do
        assert TLS.partial_chain(trust, [second.cert]) == {:trusted_ca, second.cert}
        assert TLS.partial_chain(trust, [second.cert, root.cert]) == {:trusted_ca, second.cert}
      end

      for trust <- [{:cacerts, [other.cert]}, trust_file(pem(other.cert))] do
        assert TLS.partial_chain(trust, [second.cert, root.cert]) == :unknown_ca
      end
    end

    test "does not start the chain at an expired certificate" do
      year = Date.utc_today().year
      expired = TestCertificates.root("Expired Test CA", validity: {{2001, 1, 1}, {2002, 1, 1}})

      later =
        TestCertificates.root("Later Test CA", validity: {{year + 1, 1, 1}, {year + 2, 1, 1}})

      root = TestCertificates.root("Trusted Test CA")

      for certificate <- [expired, later],
          trust <- [
            {:cacerts, [certificate.cert, root.cert]},
            trust_file(pem(certificate.cert) <> pem(root.cert))
          ] do
        assert TLS.partial_chain(trust, [certificate.cert]) == :unknown_ca
        assert TLS.partial_chain(trust, [certificate.cert, root.cert]) == {:trusted_ca, root.cert}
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
