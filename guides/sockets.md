# TCP and TLS sockets

`Web.connect/2` opens a TCP or TLS socket, as `connect()` of the Sockets API of
WinterTC. The socket has a `ReadableStream` and a `WritableStream`, with the
same backpressure as the other streams of the library. Only a process that has
the struct of the socket can use it: the socket refuses a request without the
token of the struct.

```elixir
use Web

socket = Web.connect("example.com:443", secure_transport: "on")
await(socket.opened)

writer = WritableStream.get_writer(socket.writable)
reader = ReadableStream.get_reader(socket.readable)

request = "GET / HTTP/1.1\r\nhost: example.com\r\n\r\n"
await(WritableStreamDefaultWriter.write(writer, request))
chunk = await(ReadableStreamDefaultReader.read(reader))

# Each chunk of bytes is a `Uint8Array`. `to_string/1` gives its bytes.
binary_part(to_string(chunk.value), 0, 15)
# => "HTTP/1.1 200 OK"

Socket.close(socket)
```

A connection can go through an HTTP proxy: see [Proxy](proxy.md). For a server,
see the callback `connect/2` in [Handlers](handlers.md).

## The address

An IPv6 address has brackets, as in a URL: `Web.connect("[::1]:8080")`, or
`Web.connect(%{hostname: "::1", port: 8080})`. The host parser of the URL
Standard parses the host of each form of the address, and the socket connects to
the host that it gives (`"Example.COM"` is `"example.com"`). A host that the
parser refuses, for example a host with a space, CR, LF, `/`, or `@`, raises a
`SocketError`.

As the Sockets API of WinterTC, the socket has no limit of ports or addresses:
it connects to a loopback address, to a private address, and to each port. An
application that connects to an address from an untrusted source must do its own
check.

For a name, the socket connects to each IPv4 address in sequence, and then to
each IPv6 address, as `fetch` does.

## Backpressure

The socket sends each write at once (the option `nodelay` of TCP). The socket
reads its connection only when the readable side wants data: it asks for one
message of the connection for each pull of the stream. Thus the readable side
keeps the bytes of its high water mark at most (64 KiB), and one message more.

## The close of a socket

The socket closes as the Sockets API specifies. `Socket.close/2` cancels the
readable side and aborts the writable side with its reason, and the promise
`closed` fulfils with `nil`. A close of the connection by the peer closes the
socket too, unless the option `allow_half_open: true` keeps the writable side
open.

A cancel of the readable side does not close the socket, and a close of the
writable side sends only the end of the data (a TCP half close).

When the connection fails, `opened` and `closed` reject with a `SocketError`: a
`Web.TypeError` with the reason of Erlang/OTP in its field `cause`.

The options `:sni` and `:alpn` give the name and the protocols of the TLS
handshake, and `opened` gives the protocol that the server selected.

## TLS

A TLS socket verifies the certificate of the server and its host name, with the
trust store of the operating system. When the system has none, for example in a
small container, add the package `castore` to your application, or name a file
in the setting `:tls_options`: with no certificates, each TLS connection fails.
`fetch` does the same: the two functions have one TLS client, with the default
versions and cipher suites of Erlang/OTP (TLS 1.3 and TLS 1.2).

A wildcard name of a certificate is for one label (`*.example.com` is for
`a.example.com`, and not for `a.b.example.com`), with two or more labels after
the wildcard (`*.com` is for no name). A host that is an IP address must be in
an entry `iPAddress` of the certificate, and the handshake has no server name
for it.

The setting `:tls_options` gives TLS options to the two functions: a keyword
list of options of the Erlang application `:ssl`. Each new connection reads the
setting. For example, this setting names a file of private certificate
authorities:

```elixir
config :web, tls_options: [cacertfile: "/etc/ssl/private-ca.pem"]
```

The option `verify: :verify_none` of the setting stops the verification. Use it
only for a test. The option `server_name_indication: :disable` stops only the
server name of the handshake: the library still checks the host name in the
certificate.

The option `:verify_fun` must be `{fun, state}`, with a function of arity 3
or 4. The library refuses the function of arity 1 of old releases of `:ssl`: the
check of the host name cannot cover it. A refused option is the error of the
connection: for example, the promise of `Web.fetch/2` rejects with a
`Web.TypeError` that has an `ArgumentError` as its cause. When the options have
two values for a key, the last value applies, as in `:ssl`.

## Start TLS on an open socket

`Socket.start_tls/1` starts TLS on a socket of
`Web.connect(address, secure_transport: "starttls")`, as `startTls()`. It
returns the new TLS socket at once, and its promise `opened` fulfils after the
handshake. The first socket closes, and `Socket.upgraded?/1` gives `true` for
it. The example below logs in to an SMTP server with `STARTTLS`. It needs a
server and an account:

```shell
SMTP_HOST=smtp.example.com SMTP_USERNAME=user SMTP_PASSWORD=secret \
  mix run examples/smtp_client.exs
```
