defmodule Web.Dispatcher.HTTP.Transport do
  @moduledoc false

  # Opens the socket of a connection of the HTTP client: `:gen_tcp` for
  # `http`, and `:ssl` for `https`. The options, their defaults, and the
  # errors are the options, the defaults, and the errors of the transports
  # of Mint 1.x, thus the connects and the checks of TLS do not change:
  #
  #   * the options `:timeout` (30 s by default), `:inet4` (true by
  #     default), and `:inet6` (false by default; with it, the connect
  #     tries IPv6 first). Each other option goes to the connect, and the
  #     socket is binary, raw, and passive.
  #   * TLS 1.3 and TLS 1.2, the check of the certificate (`verify_peer`,
  #     a chain of 4 certificates at most, and the CA certificates of the
  #     system, or of CAStore when the system has none), the server name
  #     (SNI) and the check of the host name, secure renegotiation, and
  #     the reuse of sessions. The options of the setting `:tls_options`
  #     change them.
  #   * with `verify_peer`, two more functions: `partial_chain/2` and
  #     `match_fun/2`.
  #   * the cipher suites of the versions, with the suites that Mint
  #     removes: see `ciphers/1`.
  #
  # The connect and the TLS handshake are one call (`:ssl.connect/4`), as
  # in Mint: `:ssl.connect/3` on a socket of `:gen_tcp` does not use the
  # socket options of the setting `:tls_options`.

  require Record

  Record.defrecordp(
    :certificate,
    :Certificate,
    Record.extract(:Certificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :tbs_certificate,
    :TBSCertificate,
    Record.extract(:TBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  @socket_options [packet: :raw, mode: :binary, active: false]
  @default_timeout 30_000

  @doc """
  Opens a socket to the address, a tuple or a name. `hostname` is the
  host of the URL, for the TLS checks.
  """
  @spec connect(
          :http | :https,
          :inet.ip_address() | String.t(),
          String.t(),
          :inet.port_number(),
          keyword()
        ) ::
          {:ok, :gen_tcp.socket() | :ssl.sslsocket()} | {:error, Mint.TransportError.t()}
  def connect(scheme, address, hostname, port, options) do
    address = if is_binary(address), do: String.to_charlist(address), else: address
    timeout = Keyword.get(options, :timeout, @default_timeout)
    inet4? = Keyword.get(options, :inet4, true)
    inet6? = Keyword.get(options, :inet6, false)

    {connect, options} =
      case scheme do
        :http -> {&:gen_tcp.connect/4, Keyword.merge(options, @socket_options)}
        :https -> {&:ssl.connect/4, tls_options(hostname, options)}
      end

    options = Keyword.drop(options, [:timeout, :inet4, :inet6])

    # With `:inet6`, the connect tries IPv6 first, and then IPv4 when the
    # option `:inet4` permits it.
    first = if inet6?, do: connect.(address, port, [:inet6 | options], timeout), else: :none

    result =
      case first do
        :none -> connect.(address, port, options, timeout)
        {:error, _reason} when inet4? -> connect.(address, port, options, timeout)
        other -> other
      end

    with {:error, reason} <- result, do: {:error, %Mint.TransportError{reason: reason}}
  end

  # The options of `:ssl.connect/4`: the defaults, the options of the
  # caller, and the options of the socket.
  @doc false
  @spec tls_options(String.t(), keyword()) :: keyword()
  def tls_options(hostname, options) do
    hostname = String.to_charlist(hostname)

    options =
      [
        server_name_indication: hostname,
        versions: versions(),
        verify: :verify_peer,
        depth: 4,
        secure_renegotiate: true,
        reuse_sessions: true
      ]
      |> Keyword.merge(options)
      |> Keyword.merge(@socket_options)

    options =
      if Keyword.get(options, :verify) == :verify_peer, do: verify_options(options), else: options

    # The options of renegotiation and of the reuse of sessions are not for
    # TLS 1.3.
    options =
      if Enum.any?(
           [:tlsv1, :"tlsv1.1", :"tlsv1.2"],
           &(&1 in Keyword.get(options, :versions, []))
         ),
         do: options,
         else: Keyword.drop(options, [:reuse_sessions, :secure_renegotiate])

    Keyword.put_new_lazy(options, :ciphers, fn -> ciphers(Keyword.get(options, :versions)) end)
  end

  defp versions do
    available = Keyword.get(:ssl.versions(), :available)
    Enum.filter([:"tlsv1.3", :"tlsv1.2"], &(&1 in available))
  end

  defp verify_options(options) do
    options =
      if Keyword.has_key?(options, :cacertfile) or Keyword.has_key?(options, :cacerts),
        do: options,
        else: put_cacerts(options)

    options
    |> Keyword.put_new_lazy(:partial_chain, fn -> &partial_chain(trust(options), &1) end)
    |> Keyword.put_new(:customize_hostname_check, match_fun: &match_fun/2)
  end

  # The CA certificates of the system, or of CAStore when the system has
  # none.
  defp put_cacerts(options) do
    Keyword.put(options, :cacerts, :public_key.cacerts_get())
  rescue
    # coveralls-ignore-next-line
    _error -> Keyword.put(options, :cacertfile, CAStore.file_path())
  end

  # The trusted CA certificates: the option `:cacerts` (DER, or the
  # entries of `:public_key.cacerts_get/0`), or the file of `:cacertfile`.
  # They are decoded when the chain is partial: this is not frequent.
  defp trust(options) do
    case Keyword.fetch(options, :cacerts) do
      {:ok, cacerts} -> {:cacerts, cacerts}
      :error -> {:file, Keyword.fetch!(options, :cacertfile)}
    end
  end

  @doc false
  # The function of the option `:partial_chain`. A chain that does not
  # end at a trusted CA can start at a certificate that has the public key
  # of a trusted CA: for example, a root CA that another root CA signed.
  # The expired certificates at the start of the chain do not count.
  @spec partial_chain({:cacerts, list()} | {:file, Path.t()}, [binary()]) ::
          {:trusted_ca, binary()} | :unknown_ca
  def partial_chain(trust, chain) do
    keys = trust |> trusted_certificates() |> Enum.map(&public_key_info/1)
    now = :calendar.universal_time()

    chain
    |> Enum.map(&{&1, :public_key.pkix_decode_cert(&1, :plain)})
    |> Enum.drop_while(fn {_der, cert} -> not valid_at?(cert, now) end)
    |> Enum.find_value(:unknown_ca, fn {der, cert} ->
      if public_key_info(cert) in keys, do: {:trusted_ca, der}
    end)
  end

  defp trusted_certificates({:cacerts, cacerts}) do
    Enum.map(cacerts, fn
      {:cert, der, _otp} -> :public_key.pkix_decode_cert(der, :plain)
      der -> :public_key.pkix_decode_cert(der, :plain)
    end)
  end

  defp trusted_certificates({:file, path}) do
    for {:Certificate, _der, :not_encrypted} = entry <- :public_key.pem_decode(File.read!(path)),
        do: :public_key.pem_entry_decode(entry)
  end

  defp public_key_info(cert),
    do: cert |> certificate(:tbsCertificate) |> tbs_certificate(:subjectPublicKeyInfo)

  defp valid_at?(cert, now) do
    {:Validity, not_before, not_after} =
      cert |> certificate(:tbsCertificate) |> tbs_certificate(:validity)

    time(not_before) <= now and now <= time(not_after)
  end

  # A UTCTime has two digits for the year: 50 to 99 are 1950 to 1999, and
  # 00 to 49 are 2000 to 2049 (RFC 5280, section 4.1.2.5.1).
  defp time({:utcTime, [y1, y2 | rest]}) do
    year = (y1 - ?0) * 10 + (y2 - ?0)
    time(if(year >= 50, do: 1900, else: 2000) + year, rest)
  end

  defp time({:generalTime, [y1, y2, y3, y4 | rest]}),
    do: time(List.to_integer([y1, y2, y3, y4]), rest)

  defp time(year, [mo1, mo2, d1, d2, h1, h2, mi1, mi2, s1, s2, ?Z]) do
    date = {year, List.to_integer([mo1, mo2]), List.to_integer([d1, d2])}
    {date, {List.to_integer([h1, h2]), List.to_integer([mi1, mi2]), List.to_integer([s1, s2])}}
  end

  @doc false
  # The function of the option `:customize_hostname_check`. It adds two
  # rules to the rules of `:public_key.pkix_verify_hostname/3`:
  #
  #   * a wildcard name `*.example.com` matches a host with one more label
  #     at its start, such as `a.example.com`, with no case;
  #   * a host that is an IP address matches the address of the
  #     certificate.
  @spec match_fun(term(), term()) :: boolean() | :default
  def match_fun({:dns_id, reference}, {:dNSName, [?*, ?. | presented]}) do
    case parent_domain(reference) do
      [] -> :default
      domain -> :string.casefold(domain) == :string.casefold(presented)
    end
  end

  def match_fun({:dns_id, hostname}, {:iPAddress, ip}) do
    case :inet.parse_address(hostname) do
      {:ok, address} -> if Tuple.to_list(address) == ip, do: true, else: :default
      {:error, _reason} -> :default
    end
  end

  def match_fun(_reference, _presented), do: :default

  defp parent_domain([?. | domain]), do: domain
  defp parent_domain([_char | rest]), do: parent_domain(rest)
  defp parent_domain([]), do: []

  @doc false
  # The cipher suites of the TLS versions. Mint removes the suites of the
  # blocklist of HTTP/2 (RFC 9113, appendix A) only when the suite has a
  # pseudo-random function of TLS 1.2, thus the result is: each suite of
  # the versions, but not a suite with a pseudo-random function of TLS 1.2
  # that does not have an ephemeral key exchange and an AEAD cipher.
  @spec ciphers([atom()]) :: [:ssl.erl_cipher_suite()]
  def ciphers(versions) do
    versions
    |> Enum.flat_map(&:ssl.filter_cipher_suites(:ssl.cipher_suites(:all, &1), []))
    |> Enum.uniq()
    |> Enum.reject(fn suite ->
      suite.prf != :default_prf and
        not (suite.key_exchange in [
               :any,
               :dhe_rsa,
               :dhe_dss,
               :ecdhe_rsa,
               :ecdhe_ecdsa,
               :dhe_psk,
               :ecdhe_psk
             ] and
               suite.cipher in [
                 :aes_128_gcm,
                 :aes_256_gcm,
                 :chacha20_poly1305,
                 :aes_128_ccm,
                 :aes_256_ccm,
                 :aes_128_ccm_8,
                 :aes_256_ccm_8
               ])
    end)
  end
end
