defmodule Web.Test.QuickJS.Server.Certificate do
  @moduledoc false

  # The certificate of the `wss` port of the server of WPT. `wptserve` uses
  # the files of `tools/certs/` of WPT: a certificate authority, and a
  # certificate for the host names of WPT. The runner makes its own
  # authority and certificate with `Web.TestCertificates`, one time for the
  # VM, thus no key is in the repository. The entries `dNSName` of the
  # certificate are the host names of the server: see
  # `Web.Test.QuickJS.Server.host_names/0`.
  #
  # No client trusts the authority by default. A client of the tests gives
  # the options of `tls_options/0` to `:ssl`. These options are also a value
  # of the setting `:tls_options` of the library, for a run that connects
  # to the `wss` port.

  alias Web.Test.QuickJS.Server
  alias Web.TestCertificates

  @key {__MODULE__, :certificate}

  @doc "The options of `:ssl` for a TLS port of the server: the certificate, its key, and its chain."
  def listen_options, do: TestCertificates.listen_options(certificate().server)

  @doc """
  The options of `:ssl` for a client that trusts the certificate: the
  authority of the certificate in `cacerts`, and the authorities of the
  system. Thus a run with this setting can also download a file of WPT
  that is not in the cache of the tests.
  """
  def tls_options, do: [cacerts: [certificate().root | system_cacerts()]]

  defp system_cacerts do
    :public_key.cacerts_get()
  rescue
    # A system with no trust store.
    _error -> []
  end

  # The certificate of the VM. Two processes can ask for it at the same
  # time: the lock makes one certificate.
  defp certificate do
    case :persistent_term.get(@key, nil) do
      nil -> :global.trans({@key, self()}, &make/0, [node()])
      certificate -> certificate
    end
  end

  defp make do
    case :persistent_term.get(@key, nil) do
      nil ->
        root = TestCertificates.root("web-platform-tests")
        server = TestCertificates.server(root, names: Server.host_names())
        certificate = %{root: root.cert, server: server}
        :persistent_term.put(@key, certificate)
        certificate

      certificate ->
        certificate
    end
  end
end
