# Proxy

`fetch` and `Web.connect/2` can send their connections through an HTTP proxy.
The setting `:proxy` selects the proxy. Each new connection reads the setting. A
connection that is open keeps its path.

| Setting | Proxy |
| --- | --- |
| `config :web, proxy: :system` | The proxy of the environment variables. This is the default. |
| `config :web, proxy: nil` | No proxy. |
| `config :web, proxy: "http://user:password@proxy.example:3128"` | This proxy for each connection. |
| `config :web, proxy: [https: "proxy.example:3128", no_proxy: "internal.example"]` | A proxy for each kind of connection: `:http`, `:https`, and `:tcp` (`Web.connect/2`). `:no_proxy` gives the hosts that do not use a proxy. |

With `:system`, the library reads these variables:

| Connection | Variables, in sequence |
| --- | --- |
| `http:` | `http_proxy`, `all_proxy`, `ALL_PROXY` |
| `https:` | `https_proxy`, `HTTPS_PROXY`, `all_proxy`, `ALL_PROXY` |
| `Web.connect/2` | `all_proxy`, `ALL_PROXY` |
| Hosts with no proxy | `no_proxy`, `NO_PROXY` |

The library does not read `HTTP_PROXY` in upper case, because a CGI server puts
the request header `Proxy` in it ("httpoxy"). A variable with an empty value is
not set.

With `:system`, a connection to `localhost`, to a name that ends in
`.localhost`, to 127.0.0.0/8, or to `::1` never uses a proxy. A name with a dot
at its end is the same host as the name with no dot: `localhost.` also never
uses a proxy.

Thus with `:system`, the proxy is not a guard against server-side request
forgery (SSRF): a URL such as `http://127.0.0.1:6379/` or
`http://app.localhost/` goes direct, as in Chrome and Go. A proxy URL or a
keyword list in the setting sends each connection through the proxy, also to a
loopback host, except the hosts of `no_proxy`.

A proxy URL with no scheme has the scheme `http:`. A URL with no port has the
port 80. The library has only the HTTP proxy. A proxy with a different scheme,
for example `socks5:` or `https:`, makes each connection that needs it fail: the
connection does not go direct. A user and a password in the URL give the header
`Proxy-Authorization` (Basic). Percent-encode the special characters.

## Hosts with no proxy

`no_proxy` is a list of entries with commas between them. In the setting, it can
also be a list of texts. The case of a letter has no effect.

| Entry | Hosts |
| --- | --- |
| `*` | Each host. |
| `example.com` | `example.com` and each subdomain. |
| `.example.com` or `*.example.com` | The subdomains only. |
| `10.1.2.3`, `::1`, `[::1]` | This address. |
| `10.0.0.0/8`, `fd00::/8` | Each address in the block. |
| `example.com:8080`, `[::1]:443` | The entry, for this port only. |

A name in the list does not match the addresses of the name: the library does
not look up a name for the check. One dot at the end of a name, in the list or
in the URL, has no effect, as in curl: the entry `example.com.` matches
`example.com`, and the entry `example.com` matches `www.example.com.`. The entry
`.` alone matches no host.

## The path of a connection

How a connection goes through the proxy:

- `https:`, `Web.connect/2`, and `http:` with
  `http_protocols: [:http2]`: the library sends `CONNECT host:port` to the
  proxy, and a 2xx answer opens a tunnel. The TLS handshake with the host,
  with ALPN, is in the tunnel. The requests of an origin with HTTP/2 share
  one tunnel. `Socket.start_tls/1` and `secure_transport: "on"` work in the
  tunnel.
- `http:` with HTTP/1.1: the library connects to the proxy, and sends each
  request in the absolute form (`GET http://host:port/path HTTP/1.1`) with
  the header `Proxy-Authorization`. A request that has its own header
  `Proxy-Authorization` keeps it. An answer of the proxy, for example 403
  or 502, is the response.

A response with the status 407 is a network error with the cause
`{:proxy, {:status, 407}}`, from a proxy or from a server. The Fetch Standard
specifies this for a fetch that cannot ask a user for the credentials of the
proxy. The connection of the response closes.

The setting `:connect_timeout` is one time limit for the connect to the proxy,
the answer to `CONNECT`, and the TLS handshake. The answer to `CONNECT` also has
the limit of a response head, `:headers_timeout`, from the send of `CONNECT`: an
interim answer (1xx) does not start it again, also when the proxy sends with no
gap. In Resource Timing, the connect times include the proxy, and
`secure_connection_start` is the start of the TLS handshake in the tunnel. The
look-up times are for the name of the proxy: the proxy looks up the name of the
host.

Through a proxy, the `remote_address` of `opened` is the address of the call to
`Web.connect/2`. The proxy connects to the host, so the socket does not know the
address of the host. The `local_address` is the local address of the connection
to the proxy.

## Failures

A failure before the tunnel is open rejects with `Web.TypeError` ("fetch failed:
the proxy ...", or "SocketError: connection failed: the proxy ..." for
`Web.connect/2`). The field `cause` is `{:proxy, reason}`:

| Cause | Problem |
| --- | --- |
| `{:proxy, :econnrefused}`, `{:proxy, :timeout}`, `{:proxy, :headers_timeout}`, other socket reasons | The library cannot connect to the proxy, or the proxy does not answer in time. |
| `{:proxy, {:status, code}}` | The proxy answered `CONNECT` with the status `code`, which is not 2xx. A response with the status 407 also gives `{:proxy, {:status, 407}}`. |
| `{:proxy, {:http_error, line}}` | The answer is not HTTP. |
| `{:proxy, {:unsupported_scheme, "socks5"}}`, `{:proxy, :invalid_url}`, `{:proxy, :invalid_setting}` | The setting is not correct. |

No cause and no log line has the password of the proxy: see
[Security](security.md).
