defmodule Web.TestCertificates do
  @moduledoc false

  # Makes certificates for the TLS tests, with `:public_key`. A test gives
  # the names and the addresses of a certificate, its time of validity,
  # and its chain.

  require Record

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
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

  @subject_alt_name {2, 5, 29, 17}
  @common_name {2, 5, 4, 3}
  # TLS 1.3 refuses a signature with SHA-1, the default of `:public_key`.
  @key [key: {:namedCurve, :secp256r1}, digest: :sha256]

  @type root :: %{cert: binary(), key: term()}

  @typedoc """
  The certificate of a server: `:cert` and `:key` are the certificate and
  its key, and `:chain` has the certificates of the certificate authorities
  that the server sends, from the authority of the certificate to the root.
  """
  @type server :: %{cert: binary(), key: term(), chain: [binary()]}

  @doc "A root certificate authority, with its key."
  @spec root(String.t(), keyword()) :: root()
  def root(name, options \\ []) do
    :public_key.pkix_test_root_cert(String.to_charlist(name), @key ++ options)
  end

  @doc """
  A certificate for a server, from the root. The options:

    * `:names` - the entries `dNSName` of the certificate;
    * `:addresses` - the entries `iPAddress`, as address tuples;
    * `:validity` - the first and the last day, as two date tuples;
    * `:intermediates` - the number of the certificate authorities between
      the root and the certificate. The default is 0.
  """
  @spec server(root(), keyword()) :: server()
  def server(root, options \\ []) do
    intermediates = List.duplicate(@key, Keyword.get(options, :intermediates, 0))
    peer = @key ++ [extensions: [alt_names(options)]] ++ Keyword.take(options, [:validity])

    config = :public_key.pkix_test_data(%{root: root, intermediates: intermediates, peer: peer})

    # The list of `:public_key` has the root two times.
    between = Enum.uniq(config[:cacerts]) -- [root.cert]
    %{cert: config[:cert], key: config[:key], chain: between ++ [root.cert]}
  end

  @doc """
  A certificate for a server, with the issuer name and the signature of
  the key of `issuer`, also when `issuer` is an end-entity certificate.
  The options are the options of `server/2`, but not `:intermediates`.
  The server sends the certificate of `issuer` after its certificate.
  """
  @spec signed_by(server(), keyword()) :: server()
  def signed_by(issuer, options \\ []) do
    {:ECPrivateKey, der} = issuer.key
    key = :public_key.der_decode(:ECPrivateKey, der)
    server = server(%{cert: issuer.cert, key: key}, Keyword.delete(options, :intermediates))

    # `:public_key` gives the same subject to each certificate of a
    # server. A different subject keeps the certificate from being
    # self-signed when `issuer` is the certificate of a server.
    tbs = server.cert |> :public_key.pkix_decode_cert(:otp) |> otp_certificate(:tbsCertificate)
    {:rdnSequence, names} = otp_tbs_certificate(tbs, :subject)

    names =
      for [{:AttributeTypeAndValue, type, value}] <- names do
        if type == @common_name,
          do: [{:AttributeTypeAndValue, type, {:printableString, ~c"Signed Test Peer"}}],
          else: [{:AttributeTypeAndValue, type, value}]
      end

    tbs = otp_tbs_certificate(tbs, subject: {:rdnSequence, names})
    %{server | cert: :public_key.pkix_sign(tbs, key)}
  end

  @doc """
  The certificate of the root `root` with the issuer name and the
  signature of the root `issuer`: a root that a different root signed. It
  has the subject, the key, and the extensions of `root`.
  """
  @spec cross_signed(root(), root()) :: binary()
  def cross_signed(root, issuer) do
    issuer_name =
      issuer.cert
      |> :public_key.pkix_decode_cert(:otp)
      |> otp_certificate(:tbsCertificate)
      |> otp_tbs_certificate(:subject)

    root.cert
    |> :public_key.pkix_decode_cert(:otp)
    |> otp_certificate(:tbsCertificate)
    |> otp_tbs_certificate(issuer: issuer_name)
    |> :public_key.pkix_sign(issuer.key)
  end

  @doc """
  A certificate that signed itself, for the names and the addresses of
  the options: see `server/2`.
  """
  @spec self_signed(keyword()) :: server()
  def self_signed(options \\ []) do
    %{cert: cert, key: key} = root("Self-signed", extensions: [alt_names(options)])
    %{cert: cert, key: {:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, key)}, chain: []}
  end

  @doc "The options of `:ssl` for a server with the certificate."
  @spec listen_options(server()) :: keyword()
  def listen_options(server) do
    [cert: server.cert, key: server.key, cacerts: server.chain]
  end

  defp alt_names(options) do
    names = for name <- Keyword.get(options, :names, []), do: {:dNSName, String.to_charlist(name)}

    addresses =
      for address <- Keyword.get(options, :addresses, []) do
        {:iPAddress, address_bytes(address)}
      end

    extension(extnID: @subject_alt_name, critical: false, extnValue: names ++ addresses)
  end

  defp address_bytes(address) when tuple_size(address) == 4, do: Tuple.to_list(address)

  defp address_bytes(address) do
    for <<byte <- for(part <- Tuple.to_list(address), into: <<>>, do: <<part::16>>)>>, do: byte
  end
end
