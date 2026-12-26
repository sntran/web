defmodule Web.Socket.TLS do
  @moduledoc false

  # The TLS options of each client connection of the library: `Web.connect/2`
  # with the secure transport "on" or "starttls", and `Web.fetch/2` of an
  # `https` URL. `options/2` gives the options of `:ssl.connect`, with one
  # set of defaults and one set of checks of the certificate.
  #
  # The precedence, from the lowest:
  #
  #   1. the defaults: the check of the certificate (`verify_peer`, a
  #      chain of 4 certificates at most), and the server name;
  #   2. the setting `config :web, tls_options: [...]`;
  #   3. the options of the caller: `:tls_options`, then `:server_name`
  #      and `:alpn`;
  #   4. the socket is binary, raw, and passive. No option changes this.
  #
  # Each other option has the default of Erlang/OTP, unless the setting
  # gives it:
  #
  #   * the versions are TLS 1.3 and TLS 1.2, or the versions of the
  #     setting `:protocol_version` of the application `:ssl`;
  #   * the cipher suites are the default suites for the versions. They
  #     have only AEAD ciphers. For HTTP/2, the offer has fewer suites: see
  #     "The cipher suites of HTTP/2";
  #   * the renegotiation of TLS 1.2 is secure (RFC 5746), and a
  #     connection of TLS 1.2 can use a session again.
  #
  # With `verify_peer`, and when no option gives them:
  #
  #   * the CA certificates of the system, or of the optional package
  #     `castore` when the system has none;
  #   * `partial_chain/2`;
  #   * `match_fun/2`, the check of the host name.
  #
  # ## No Server Name Indication
  #
  # With `server_name_indication: :disable`, `:ssl` sends no Server Name
  # Indication, and it also does not check the host name: the check of the
  # host name uses the server name of the option. Thus, with `verify_peer`,
  # the library checks the host name itself in the function of the option
  # `:verify_fun`: see `verify_host/4`. The check is the check of `:ssl`:
  # `:public_key.pkix_verify_hostname/3` with the reference identifier of
  # the host, and the option `:customize_hostname_check` (`match_fun/2`
  # when no option gives it). The options with `:disable` have no
  # `:customize_hostname_check`: `:ssl` does not use it.
  #
  # A function `{fun, state}` of the option `:verify_fun` gets the result
  # of the check, as `:ssl` gives it when it checks the host name: the
  # event `{:bad_cert, :hostname_check_failed}` in the place of
  # `:valid_peer`. `options/2` refuses a value of `:verify_fun` of a
  # different form: for example, a function of arity 1, which `:ssl` takes
  # with no documentation. The check of the host name could not cover it.
  #
  # ## The server name
  #
  # The server name is the option `:server_name`, or the host. It is the
  # name of the Server Name Indication, and the reference identifier of the
  # check of the certificate (RFC 9110, section 4.3.4, and RFC 9525):
  #
  #   * a DNS name goes in the handshake with no dot at its end (RFC 6066,
  #     section 3), and must match an entry `dNSName` of the certificate;
  #   * an IP address does not go in the handshake: RFC 6066 permits only
  #     DNS names. It must match an entry `iPAddress` of the certificate.
  #     `:ssl` checks the certificate against the address of the peer when
  #     the options have no server name: see `for_peer/2` and
  #     `for_socket/1`.

  #
  # ## The cipher suites of HTTP/2
  #
  # HTTP/2 on TLS 1.2 does not use the cipher suites of Appendix A of RFC
  # 9113 (section 9.2.2): the suites with a key exchange that is not
  # ephemeral, and the suites with a cipher that is not an AEAD cipher. A
  # server can refuse a connection that has one, with the error
  # INADEQUATE_SECURITY. The default suites of Erlang/OTP have four such
  # suites, with the key exchanges ECDH_ECDSA and ECDH_RSA.
  #
  # Thus, when the ALPN protocols have `h2`, and no option gives
  # `:ciphers`, the offer is the default suites without the prohibited
  # ones: see `http2_cipher?/1`. The server selects a suite of the offer,
  # thus a connection of HTTP/2 does not have a prohibited suite. The
  # offer is for the handshake, before the server selects the protocol:
  # a connection that then uses HTTP/1.1 has the same suites. An option
  # `:ciphers` of the caller or of the setting stays as it is.

  alias Web.Internal.Address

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

  Record.defrecordp(
    :otp_certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :otp_tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  @socket_options [packet: :raw, mode: :binary, active: false]

  # The versions of TLS, from the highest, and the key exchanges of TLS
  # 1.2 that are ephemeral.
  @versions [:"tlsv1.3", :"tlsv1.2", :"tlsv1.1", :tlsv1]
  @ephemeral [:ecdhe_ecdsa, :ecdhe_rsa, :dhe_rsa, :dhe_dss, :ecdhe_psk, :dhe_psk]
  # The extension basicConstraints (RFC 5280, section 4.2.1.9).
  @basic_constraints {2, 5, 29, 19}
  @block_start "-----BEGIN CERTIFICATE-----"
  @block_end "-----END CERTIFICATE-----"

  @no_trust_store "the system has no CA certificates. Install the certificates of the system, " <>
                    "add the package :castore to the application, or name a file in the setting " <>
                    ":tls_options of :web, for example [cacertfile: \"/path/to/ca.pem\"]"

  @doc """
  The options of `:ssl.connect` for a connection to `host`. The options of
  the caller:

    * `:server_name` - the server name, in the place of the host;
    * `:alpn` - the protocols of the Application-Layer Protocol
      Negotiation;
    * `:tls_options` - options of `:ssl`. They come before the setting
      `:tls_options`.

  Raises an `ArgumentError` when the option `:verify_fun` is not
  `{fun, state}` with a function of arity 3 or 4.
  """
  @spec options(String.t(), keyword()) :: keyword()
  def options(host, options \\ []) do
    [
      server_name_indication: server_name(host),
      verify: :verify_peer,
      depth: 4
    ]
    |> Keyword.merge(Web.Application.tls_options())
    |> Keyword.merge(Keyword.get(options, :tls_options, []))
    |> last_values()
    |> check_verify_fun()
    |> put_server_name(Keyword.get(options, :server_name))
    |> put_alpn(Keyword.get(options, :alpn, []))
    |> put_ciphers()
    |> Keyword.merge(@socket_options)
    |> verify_options(host)
  end

  @doc """
  The options for a connection to the address `peer`. A server name that
  is the address of the peer goes out of the options: `:ssl` then sends no
  Server Name Indication, and checks the certificate against the address.
  """
  @spec for_peer(keyword(), :inet.ip_address() | charlist() | nil) :: keyword()
  def for_peer(options, peer) when is_tuple(peer) do
    with name when is_list(name) <- Keyword.get(options, :server_name_indication),
         true <- address?(name, peer),
         {:ok, ^peer} <- :inet.parse_strict_address(name) do
      Keyword.delete(options, :server_name_indication)
    else
      _other -> options
    end
  end

  def for_peer(options, _peer), do: options

  @doc """
  The options for a handshake on a socket that is open: `startTls()`, or
  a tunnel through a proxy. With no server name, `:ssl` checks the
  certificate against the address of the peer of the socket, and the peer
  of a tunnel is the proxy. Thus a server name that is an IP address goes
  out of the options, and the check of an entry `iPAddress` uses that
  address in the place of the address of the peer.
  """
  @spec for_socket(keyword()) :: keyword()
  def for_socket(options) do
    with [_first | _rest] = name <- Keyword.get(options, :server_name_indication),
         true <- address?(name),
         {:ok, address} <- :inet.parse_strict_address(name) do
      bytes = address_bytes(address)
      match = fn _reference, presented -> presented == {:iPAddress, bytes} end

      options
      |> Keyword.delete(:server_name_indication)
      |> Keyword.update(:customize_hostname_check, [match_fun: match], fn check ->
        Keyword.put(check, :match_fun, match)
      end)
    else
      _name -> options
    end
  end

  defp address?([first | _rest] = name), do: first in ?0..?9 or ?: in name

  # The bytes of an address, as `:public_key` gives an entry `iPAddress`.
  defp address_bytes({_a, _b, _c, _d} = address), do: Tuple.to_list(address)

  defp address_bytes(address),
    do: for(word <- Tuple.to_list(address), byte <- [div(word, 256), rem(word, 256)], do: byte)

  # A fast check before the parse, which is slow for a DNS name: the text
  # of an IPv4 address starts with a digit, and the text of an IPv6
  # address has a colon.
  defp address?([first | _rest], {_a, _b, _c, _d}), do: first in ?0..?9
  defp address?(name, _ipv6), do: ?: in name

  # The host of a URL has brackets around an IPv6 address. A DNS name can
  # have a dot at its end: the name in the handshake has none.
  defp server_name(name) do
    name
    |> Address.hostname()
    |> String.replace_suffix(".", "")
    |> String.to_charlist()
  end

  defp put_server_name(options, nil), do: options

  defp put_server_name(options, name),
    do: Keyword.put(options, :server_name_indication, server_name(name))

  defp put_alpn(options, []), do: options
  defp put_alpn(options, alpn), do: Keyword.put(options, :alpn_advertised_protocols, alpn)

  # See "The cipher suites of HTTP/2".
  defp put_ciphers(options) do
    if "h2" in Keyword.get(options, :alpn_advertised_protocols, []),
      do: Keyword.put_new_lazy(options, :ciphers, fn -> http2_ciphers(options) end),
      else: options
  end

  # The default suites of `:ssl` are the default suites of the highest
  # version of the connection: the suites of TLS 1.3 include the suites of
  # TLS 1.2.
  defp http2_ciphers(options) do
    versions =
      Keyword.get_lazy(options, :versions, fn -> Keyword.fetch!(:ssl.versions(), :supported) end)

    highest = Enum.find(@versions, &(&1 in versions))
    :default |> :ssl.cipher_suites(highest) |> Enum.filter(&http2_cipher?/1)
  end

  @doc false
  # Tells if HTTP/2 can use a cipher suite (RFC 9113, section 9.2.2): a
  # suite of TLS 1.3, or a suite of TLS 1.2 with an ephemeral key exchange
  # and an AEAD cipher. Each other suite is in Appendix A of the RFC.
  @spec http2_cipher?(:ssl.erl_cipher_suite()) :: boolean()
  def http2_cipher?(%{key_exchange: :any}), do: true
  def http2_cipher?(%{key_exchange: exchange, mac: :aead}), do: exchange in @ephemeral
  def http2_cipher?(_suite), do: false

  defp verify_options(options, host) do
    if Keyword.get(options, :verify) == :verify_peer do
      options = put_cacerts(options)

      options
      |> Keyword.put_new_lazy(:partial_chain, fn -> partial_chain(trust(options)) end)
      |> put_host_check(host)
    else
      options
    end
  end

  # See "No Server Name Indication".
  defp put_host_check(options, host) do
    if Keyword.get(options, :server_name_indication) == :disable do
      put_verify_host(options, host)
    else
      Keyword.put_new(options, :customize_hostname_check, match_fun: &__MODULE__.match_fun/2)
    end
  end

  # `check_verify_fun/1` permits only `{fun, state}`: the check of the host
  # name covers each function of the caller.
  defp put_verify_host(options, host) do
    {user, options} = Keyword.pop(options, :verify_fun)

    {check, options} =
      Keyword.pop(options, :customize_hostname_check, match_fun: &__MODULE__.match_fun/2)

    state = {reference_id(server_name(host)), check, user}
    Keyword.put(options, :verify_fun, {&__MODULE__.verify_host/4, state})
  end

  # `:ssl` reads the last value of a key: `proplists:to_map/1` of the list
  # in the reverse order. The checks of this module read the first value.
  # Thus the options keep only the last value of each key, and the checks
  # see the options that `:ssl` uses. For example, with two values of
  # `:verify_fun`, the check of the first value does not let the second
  # value go to `:ssl`. `Keyword.merge/2` refuses a list that is not a
  # keyword list, thus each entry is `{key, value}`.
  defp last_values(options) do
    options |> Enum.reverse() |> Enum.uniq_by(&elem(&1, 0)) |> Enum.reverse()
  end

  # The option `:verify_fun` must be `{fun, state}`, with a function of
  # arity 3 or 4: the form of the documentation of `:ssl`. `:ssl` also
  # takes a function of arity 1, the form of old releases, with no
  # documentation. The library refuses that form and each other form:
  # `put_verify_host/2` can add the check of the host name only to the
  # form `{fun, state}`. `Web.Socket.Transport` gives the error to the
  # caller of the connect. The message does not show the value: the
  # state of a function can have secrets.
  defp check_verify_fun(options) do
    case Keyword.get(options, :verify_fun) do
      nil ->
        options

      {fun, _state} when is_function(fun, 3) or is_function(fun, 4) ->
        options

      _other ->
        raise ArgumentError,
              "The TLS option :verify_fun must be {fun, state}, with a function of arity 3 or 4"
    end
  end

  # The reference identifier of `:ssl` for a server name: an IP address,
  # else a DNS name.
  defp reference_id(name) do
    case :inet.parse_strict_address(name) do
      {:ok, address} -> {:ip, address}
      {:error, _reason} -> {:dns_id, name}
    end
  end

  @doc false
  # The function of the option `:verify_fun` with
  # `server_name_indication: :disable`: see "No Server Name Indication".
  # The state is the reference identifier, the options of
  # `:public_key.pkix_verify_hostname/3`, and the function `{fun, state}`
  # of the options, or `nil`. The certificate of the peer comes with the
  # event `:valid_peer`, after the other checks of the chain.
  @spec verify_host(tuple(), binary(), term(), {tuple(), keyword(), {function(), term()} | nil}) ::
          {:valid | :valid_peer | :unknown, term()} | {:fail, term()}
  def verify_host(cert, der, :valid_peer, {reference, check, _user} = state) do
    event =
      if :public_key.pkix_verify_hostname(cert, [reference], check),
        do: :valid_peer,
        else: {:bad_cert, :hostname_check_failed}

    verify_event(cert, der, event, state)
  end

  def verify_host(cert, der, event, state), do: verify_event(cert, der, event, state)

  # With no function of the options: the default function of `:ssl` for
  # `verify_peer`.
  defp verify_event(_cert, _der, {:bad_cert, _reason} = reason, {_reference, _check, nil}),
    do: {:fail, reason}

  defp verify_event(_cert, _der, {:extension, _extension}, {_reference, _check, nil} = state),
    do: {:unknown, state}

  defp verify_event(_cert, _der, _valid, {_reference, _check, nil} = state), do: {:valid, state}

  defp verify_event(cert, der, event, {reference, check, {fun, user_state}}) do
    result =
      if is_function(fun, 4),
        do: fun.(cert, der, event, user_state),
        else: fun.(cert, event, user_state)

    case result do
      {:fail, _reason} = failure -> failure
      {answer, user_state} -> {answer, {reference, check, {fun, user_state}}}
    end
  end

  # The CA certificates of the option of the caller or of the setting, or
  # else the trust store.
  defp put_cacerts(options) do
    if Keyword.has_key?(options, :cacertfile) or Keyword.has_key?(options, :cacerts),
      do: options,
      else: [trust_store() | options]
  end

  @doc false
  # The trust store: the option `:cacerts` with the certificates of the
  # system, or the option `:cacertfile` with the file of the package
  # `castore` when the system has none. The package is an optional
  # dependency: thus an application on a system with certificates does not
  # get a second copy of them. With no certificates, the check of a peer is
  # not possible: the function raises, and the connection fails.
  #
  # The tests give the two sources.
  @spec trust_store((-> [term()]), module()) ::
          {:cacerts, [term()]} | {:cacertfile, String.t()}
  def trust_store(system \\ &:public_key.cacerts_get/0, package \\ CAStore) do
    certificates = system_certificates(system)

    cond do
      certificates != [] -> {:cacerts, certificates}
      Code.ensure_loaded?(package) -> {:cacertfile, package.file_path()}
      true -> raise ArgumentError, @no_trust_store
    end
  end

  # `:public_key.cacerts_get/0` fails on a system with no certificates.
  defp system_certificates(system) do
    system.()
  rescue
    _error -> []
  end

  # The trusted certificates: the option `:cacerts` (DER, or the entries
  # of `:public_key.cacerts_get/0`), or the file of `:cacertfile`. The
  # function of the option keeps only the DER of each certificate: `:ssl`
  # copies the function to the process of the connection.
  defp trust(options) do
    case Keyword.fetch(options, :cacerts) do
      {:ok, cacerts} ->
        {:cacerts,
         Enum.map(cacerts, fn
           {:cert, der, _otp} -> der
           der -> der
         end)}

      :error ->
        {:file, Keyword.fetch!(options, :cacertfile)}
    end
  end

  defp partial_chain(trust), do: &partial_chain(trust, &1)

  @doc false
  # The function of the option `:partial_chain`. It finds the trust anchor
  # of a chain that does not end at a trusted root: for example, a chain
  # with an intermediate CA of the trust store, or with a root CA that
  # another root CA signed.
  #
  # `:ssl` gives the chain from the root end to the certificate of the
  # peer: the peer is the last certificate. The rules:
  #
  #   * the certificate of the peer is never the trust anchor. `:ssl` does
  #     not examine the host name in the certificate of the anchor, thus
  #     a server that has the key of a trusted certificate could use it
  #     for each host name;
  #   * a certificate of the trust store is an anchor only when it is a
  #     CA certificate (basicConstraints with cA true) or a self-signed
  #     certificate, and it is valid now. An end-entity certificate in
  #     the trust store is not an anchor. A self-signed root of X.509
  #     version 1 has no extensions;
  #   * the expired certificates at the root end of the chain do not
  #     count.
  #
  # The first certificate that stays can be a certificate of the trust
  # store: the comparison of the bytes finds it. Else the first
  # certificate that has the public key of an anchor of the trust store is
  # the anchor: for example, a root CA that another root CA signed.
  #
  # `:ssl` calls the function for each handshake. The usual chain starts
  # at a trusted certificate: the comparison of the bytes finds it. Only
  # a chain that does not start there decodes the trusted certificates.
  # A trusted certificate that does not decode as `:plain` is not an
  # anchor: for example, `:public_key.cacerts_get/0` keeps the
  # certificates of the system that decode only as `:otp`.
  @spec partial_chain({:cacerts, [binary()]} | {:file, Path.t()}, [binary()]) ::
          {:trusted_ca, binary()} | :unknown_ca
  def partial_chain(trust, chain) do
    now = :calendar.universal_time()

    candidates =
      chain
      |> Enum.drop(-1)
      |> Enum.map(&{&1, decode(&1)})
      |> Enum.drop_while(fn {_der, cert} -> not valid_at?(cert, now) end)

    case candidates do
      [{der, _cert} | _rest] ->
        if trusted?(trust, der) and authority?(der),
          do: {:trusted_ca, der},
          else: trusted_key(trust, candidates, now)

      [] ->
        :unknown_ca
    end
  end

  defp trusted?({:cacerts, cacerts}, der), do: der in cacerts

  # The read is raw: it does not wait for the file server.
  defp trusted?({:file, path}, der) do
    text = Base.encode64(der)
    {:ok, data} = :file.read_file(path, [:raw])
    data |> :binary.split(@block_start, [:global]) |> tl() |> Enum.any?(&block?(&1, text))
  end

  # The lines of a block of a PEM file are the text of the certificate,
  # and then the block ends.
  defp block?(@block_end <> _rest, text), do: text == ""

  defp block?(block, text) do
    with [line, rest] <- :binary.split(block, "\n"),
         line = String.trim_trailing(line, "\r"),
         true <- String.starts_with?(text, line) do
      size = byte_size(line)
      block?(rest, binary_part(text, size, byte_size(text) - size))
    else
      _other -> false
    end
  end

  # The first certificate of the chain that has the public key of an
  # anchor of the trust store. The comparison of the keys comes first:
  # only a trusted certificate with the same key gets the other checks.
  defp trusted_key(trust, candidates, now) do
    trusted = trusted_certificates(trust)

    Enum.find_value(candidates, :unknown_ca, fn {der, cert} ->
      if anchor_key?(trusted, public_key_info(cert), now), do: {:trusted_ca, der}
    end)
  end

  defp anchor_key?(trusted, key, now) do
    Enum.any?(trusted, fn {der, cert} ->
      public_key_info(cert) == key and valid_at?(cert, now) and authority?(der)
    end)
  end

  defp trusted_certificates({:cacerts, cacerts}), do: Enum.flat_map(cacerts, &plain/1)

  defp trusted_certificates({:file, path}) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(File.read!(path)),
        entry <- plain(der),
        do: entry
  end

  # The DER and the `:plain` record of a trusted certificate, or no entry
  # for a certificate that does not decode as `:plain`.
  defp plain(der) do
    [{der, decode(der)}]
  rescue
    _error -> []
  end

  defp decode(der), do: :public_key.pkix_decode_cert(der, :plain)

  # A certificate that can be a trust anchor: a CA certificate
  # (basicConstraints with cA true), or a self-signed certificate. The
  # check decodes the certificate as `:otp`, which gives the decoded
  # extensions.
  defp authority?(der) do
    otp = :public_key.pkix_decode_cert(der, :otp)
    extensions = otp |> otp_certificate(:tbsCertificate) |> otp_tbs_certificate(:extensions)

    :public_key.pkix_is_self_signed(otp) or
      (is_list(extensions) and
         Enum.any?(
           extensions,
           &match?(
             {:Extension, @basic_constraints, _critical, {:BasicConstraints, true, _path}},
             &1
           )
         ))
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
  # The function of the option `:customize_hostname_check`: the comparison
  # of a reference identifier with a presented identifier of the
  # certificate, for `:public_key.pkix_verify_hostname/3`.
  #
  #   * A DNS name matches only an entry `dNSName`: see `name_match?/2`.
  #   * An IP address matches only an entry `iPAddress` with the same
  #     bytes (RFC 9525, section 6.4): `:public_key` compares them.
  #
  # `:ssl` gives the reference identifier `{:ip, address}` for a server
  # name that is an IP address, and `{:dns_id, name}` for each other name.
  @spec match_fun(term(), term()) :: boolean() | :default
  def match_fun({:dns_id, reference}, {:dNSName, presented}),
    do: name_match?(reference, presented)

  def match_fun({:ip, _address}, {:iPAddress, _bytes}), do: :default
  def match_fun(_reference, _presented), do: false

  @doc false
  # The comparison of a DNS name with an entry `dNSName` (RFC 9525,
  # section 6.3):
  #
  #   * the labels are compared with no case of the ASCII letters;
  #   * the wildcard character `*` is permitted only as the complete
  #     first label, and one time. Each other entry with `*` is not valid;
  #   * a wildcard matches one label, which is not empty.
  #
  # Two more rules for a wildcard, as the function of Erlang/OTP for HTTPS
  # has them from Erlang/OTP 29.2 (`public_key` 1.21.10, OTP-20575), and as
  # the CA/Browser Forum and browsers refuse `*.com`:
  #
  #   * two or more labels come after the wildcard, and none is empty:
  #     `*.com` and `*.example.com.` match no name;
  #   * the label that the wildcard matches has only letters, digits, `-`,
  #     and `_`.
  #
  # Thus the library accepts no name that this function refuses, on each
  # version of Erlang/OTP.
  @spec name_match?(charlist(), charlist()) :: boolean()
  def name_match?(reference, presented) do
    reference = lower(reference)

    case lower(presented) do
      [?*, ?. | parent] ->
        wildcard_parent?(parent) and one_label?(reference, parent)

      presented ->
        ?* not in presented and reference == presented
    end
  end

  defp wildcard_parent?(parent) do
    labels = :string.split(parent, ~c".", :all)
    match?([_first, _second | _rest], labels) and [] not in labels and ?* not in parent
  end

  defp one_label?(reference, parent) do
    case Enum.split_while(reference, &(&1 != ?.)) do
      {[_char | _rest] = label, [?. | ^parent]} -> Enum.all?(label, &label_char?/1)
      _other -> false
    end
  end

  defp label_char?(char), do: char in ?a..?z or char in ?0..?9 or char in [?-, ?_]

  defp lower(name), do: Enum.map(name, &if(&1 in ?A..?Z, do: &1 + 32, else: &1))
end
