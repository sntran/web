defmodule Web.Internal.NetworkError do
  @moduledoc false
  # The text of a reason of the network, for the message of a network
  # error: "fetch failed: ..." of `Web.fetch/2`, and "SocketError:
  # connection failed: ..." of `Web.connect/2`. The field `cause` of the
  # error keeps the reason. A reason with no text gives `nil`.
  #
  # undici gives only "fetch failed", and the reason is only in `cause`. A
  # log often has only the message, thus the message tells the reason also.

  @doc false
  @spec text(term()) :: String.t() | nil
  def text(:econnrefused), do: "the host refused the connection"
  def text(:econnreset), do: "the peer reset the connection"
  def text(:econnaborted), do: "the connection stopped"
  def text(:closed), do: "the connection closed"
  def text(:nxdomain), do: "the DNS has no address for the host name"
  def text(:ehostunreach), do: "the host is not reachable"
  def text(:enetunreach), do: "the network is not reachable"
  def text(:etimedout), do: "the network did not answer in time"
  def text(:eaddrnotavail), do: "the local address is not available"

  def text({:tls_alert, {alert, description}}) when is_atom(alert) and is_list(description),
    do: tls(alert, List.to_string(description))

  def text({:proxy, {:status, status}}), do: "the proxy answered with the status #{status}"
  def text({:proxy, :headers_timeout}), do: "the proxy did not answer in time"

  def text({:proxy, reason}) do
    case text(reason) do
      nil -> "the proxy failed"
      text -> "the proxy failed: " <> text
    end
  end

  def text({:http1, _reason}), do: "the HTTP/1.1 response is not valid"

  # The server did not process the stream, for example a GOAWAY frame took
  # it back. With `:refused`, the server accepted no stream of the
  # connection.
  def text({:http2, :unprocessed}), do: "the server did not process the HTTP/2 stream"
  def text({:http2, :refused}), do: "the server accepted no stream of the HTTP/2 connection"

  def text({:http2, {:server_closed_request, :refused_stream}}),
    do: "the server refused the HTTP/2 stream"

  def text({:http2, {:server_closed_request, code}}) when is_atom(code),
    do: "the server reset the HTTP/2 stream (#{code})"

  def text({:http2, :no_extended_connect}),
    do: "the server does not support the extended CONNECT of HTTP/2"

  def text({:http2, _reason}), do: "the HTTP/2 connection failed"
  def text({:connection_process_stopped, _reason}), do: "the connection stopped"
  # A setting that is not correct, or a system with no CA certificates.
  def text(%ArgumentError{message: message}), do: message
  def text(_reason), do: nil

  # The text of `:ssl` tells if the client sent the alert, or got it. An
  # alert that the client sent is about the certificate of the server. An
  # alert that the client got is about the client: the server refused the
  # handshake, for example for the certificate of the client. An alert of
  # a server, and a text of a different form, give only the alert.
  defp tls(alert, description) do
    cond do
      description =~ "generated CLIENT ALERT" -> certificate(alert, description)
      description =~ "received SERVER ALERT" -> "the server refused the TLS handshake (#{alert})"
      true -> "the TLS handshake failed (#{alert})"
    end
  end

  defp certificate(:unknown_ca, _description),
    do: "the certificate of the server is not from a trusted certificate authority"

  defp certificate(:certificate_expired, _description),
    do: "the certificate of the server is expired"

  defp certificate(:certificate_revoked, _description),
    do: "the certificate of the server is revoked"

  defp certificate(alert, description) when alert in [:bad_certificate, :handshake_failure] do
    cond do
      description =~ "hostname_check_failed" ->
        "the certificate of the server is not for the host name"

      description =~ "selfsigned_peer" ->
        "the certificate of the server is self-signed"

      alert == :bad_certificate ->
        "the certificate of the server is not valid"

      true ->
        "the TLS handshake failed (#{alert})"
    end
  end

  defp certificate(alert, _description), do: "the TLS handshake failed (#{alert})"
end
