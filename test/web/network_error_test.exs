defmodule Web.NetworkErrorTest do
  # The message of a network error tells the failure: "fetch failed: ..."
  # of `Web.fetch/2`, and "SocketError: connection failed: ..." of
  # `Web.connect/2`. The field `cause` keeps the reason of Erlang/OTP.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.Internal.NetworkError
  alias Web.TypeError

  # A port with no listener: a connect to it is refused.
  defp closed_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  # The text of a TLS alert of `:ssl`.
  defp alert(alert, text), do: {:tls_alert, {alert, String.to_charlist(text)}}

  defp sent(text), do: "TLS client: In state certify generated CLIENT ALERT: Fatal - " <> text
  defp received(text), do: "TLS client: In state certify received SERVER ALERT: Fatal - " <> text

  @texts [
    {:econnrefused, "the host refused the connection"},
    {:econnreset, "the peer reset the connection"},
    {:econnaborted, "the connection stopped"},
    {:closed, "the connection closed"},
    {:nxdomain, "the DNS has no address for the host name"},
    {:ehostunreach, "the host is not reachable"},
    {:enetunreach, "the network is not reachable"},
    {:etimedout, "the network did not answer in time"},
    {:eaddrnotavail, "the local address is not available"},
    {{:proxy, {:status, 407}}, "the proxy answered with the status 407"},
    {{:proxy, :headers_timeout}, "the proxy did not answer in time"},
    {{:proxy, :econnrefused}, "the proxy failed: the host refused the connection"},
    {{:proxy, :not_known}, "the proxy failed"},
    {{:http1, :invalid_status_line}, "the HTTP/1.1 response is not valid"},
    {{:http2, :unprocessed}, "the server did not process the HTTP/2 stream"},
    {{:http2, :refused}, "the server accepted no stream of the HTTP/2 connection"},
    {{:http2, {:server_closed_request, :refused_stream}}, "the server refused the HTTP/2 stream"},
    {{:http2, {:server_closed_request, :cancel}}, "the server reset the HTTP/2 stream (cancel)"},
    {{:http2, :no_extended_connect},
     "the server does not support the extended CONNECT of HTTP/2"},
    {{:http2, {:settings_timeout, "text"}}, "the HTTP/2 connection failed"},
    {{:connection_process_stopped, :killed}, "the connection stopped"}
  ]

  describe "the text of a reason" do
    for {reason, text} <- @texts do
      test "of #{inspect(reason)}" do
        assert NetworkError.text(unquote(Macro.escape(reason))) == unquote(text)
      end
    end

    test "of a TLS alert that the client sent tells the problem of the certificate" do
      assert NetworkError.text(alert(:unknown_ca, sent("Unknown CA"))) ==
               "the certificate of the server is not from a trusted certificate authority"

      assert NetworkError.text(alert(:certificate_expired, sent("Certificate Expired"))) ==
               "the certificate of the server is expired"

      assert NetworkError.text(alert(:certificate_revoked, sent("Certificate Revoked"))) ==
               "the certificate of the server is revoked"

      host = sent("Bad Certificate - {bad_cert,hostname_check_failed}")

      assert NetworkError.text(alert(:bad_certificate, host)) ==
               "the certificate of the server is not for the host name"

      assert NetworkError.text(alert(:handshake_failure, host)) ==
               "the certificate of the server is not for the host name"

      assert NetworkError.text(alert(:bad_certificate, sent("Bad Certificate - selfsigned_peer"))) ==
               "the certificate of the server is self-signed"

      assert NetworkError.text(alert(:bad_certificate, sent("Bad Certificate"))) ==
               "the certificate of the server is not valid"

      assert NetworkError.text(alert(:handshake_failure, sent("Handshake Failure"))) ==
               "the TLS handshake failed (handshake_failure)"

      assert NetworkError.text(alert(:protocol_version, sent("Protocol Version"))) ==
               "the TLS handshake failed (protocol_version)"
    end

    test "of a TLS alert that the client got tells that the server refused the handshake" do
      assert NetworkError.text(alert(:unknown_ca, received("Unknown CA"))) ==
               "the server refused the TLS handshake (unknown_ca)"
    end

    test "of a reason with no text is nil" do
      for reason <- [:not_known, :timeout, {:tls_alert, :not_a_pair}, {:other, :reason}, "text"],
          do: assert(NetworkError.text(reason) == nil)
    end

    # The size of the values grows with each run. With no limit, the last
    # runs make very large values, and the property can take 30 s.
    property "is a text or nil for each term" do
      check all(reason <- scale(term(), &min(&1, 20)), max_runs: 500) do
        text = NetworkError.text(reason)
        assert text == nil or String.valid?(text)
      end
    end
  end

  describe "the message of a network error" do
    test "of fetch tells a refused connection, and the cause is the reason" do
      port = closed_port()

      assert %TypeError{
               message: "fetch failed: the host refused the connection",
               cause: :econnrefused
             } = catch_exit(await(Web.fetch("http://127.0.0.1:#{port}/")))
    end

    test "of connect tells a refused connection, and the cause is the reason" do
      port = closed_port()
      socket = Web.connect("127.0.0.1:#{port}")

      assert %TypeError{
               message: "SocketError: connection failed: the host refused the connection",
               cause: :econnrefused
             } = catch_exit(await(socket.opened))
    end
  end
end
