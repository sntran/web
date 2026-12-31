# Handlers

A handler is a module with the behaviour `Web`, as the default export of a
module of a WinterTC runtime. `fetch/2` gets each HTTP request, and gives a
`Response`. `connect/2` gets each TCP connection, as a `Socket`. The second
argument is a `Web.ExtendableEvent` with the `SocketInfo` of the connection.

```elixir
defmodule MyApp do
  use Web

  @hello URLPattern.new(%{pathname: "/hello/:name"})

  @impl Web
  def fetch(request, %{remote_address: address}) do
    case URLPattern.exec(@hello, Request.url(request)) do
      nil -> Response.new("Not Found", status: 404)
      match -> Response.json(%{hello: match.pathname.groups["name"], from: address})
    end
  end

  @impl Web
  def connect(socket, _event) do
    ReadableStream.pipe_to(socket.readable, socket.writable)
  end
end

children = [
  # HTTP: `Web` is a plug. The package `plug` is an optional dependency.
  {Bandit, plug: {Web, MyApp}, port: 4000},
  # TCP: a listener on `:gen_tcp`, with no dependency. `tls: [...]` gives TLS.
  {Web, handler: MyApp, port: 9000}
]
```

## Phoenix

In a Phoenix router, `forward "/api", Web, MyApp` sends the requests of a path
to the handler. Put it in a scope with no alias, or add `alias: false`: in
`scope "/", MyAppWeb`, the name `Web` is `MyAppWeb.Web`.

```elixir
scope "/" do
  forward "/api", Web, MyApp
  # A limit for the body of a request: a larger one gets the status 413.
  forward "/notes", Web, handler: MyApp.Notes, max_body_size: 1_000_000
end
```

The URL of the request keeps the path of the `forward`: the pattern for
`/api/hello/Ann` is `/api/hello/:name`.

The endpoint of a new Phoenix application has `Plug.Parsers`, which reads the
bodies of forms and of JSON before the router. A read of such a body in the
handler rejects with an error that names `Plug.Parsers`. Put `plug Web, MyApp`
before `Plug.Parsers`, or take `:json` out of its parsers.

The groups of a `URLPattern` stay percent-encoded, and the parameters of a route
of Phoenix are decoded: see "The parts of the path" in `Web` for an example that
decodes a group.

A handler can also be a function: in a controller of Phoenix,
`Web.call(conn, fn request, event -> ... end)` sends a `Response`.

### The user of the session

A handler gets the request, and not the conn. To give it a value of the conn,
such as the user that a plug of the application found, use a variable of
`Web.AsyncContext`. The handler, its promises, and its streams have the value:

```elixir
defmodule MyApp.Context do
  @user Web.AsyncContext.Variable.new(name: "user")

  def run(user, fun), do: Web.AsyncContext.Variable.run(@user, user, fun)
  def user, do: Web.AsyncContext.Variable.get(@user)
end

defmodule MyApp.Plug do
  @behaviour Plug

  def init(options), do: options

  # A plug before this one put the user in the conn.
  def call(conn, _options) do
    MyApp.Context.run(conn.assigns[:current_user], fn -> Web.call(conn, MyApp) end)
  end
end

defmodule MyApp do
  use Web

  @impl Web
  def fetch(_request, _event) do
    case MyApp.Context.user() do
      nil -> Response.new("Unauthorized", status: 401)
      user -> Response.json(%{user: user.name})
    end
  end
end
```

A listener of the signal of the request, or of a WebSocket, runs in the empty
context, because the client causes its event. Read the value before, or give the
listener to `AsyncContext.Snapshot.wrap/1`.

## The request and the response

The request has the full URL, the headers with the guard "immutable", and a body
that reads the conn when the handler reads it. Its signal aborts when the
response is not complete: the client went away, or the handler failed. A stream
body of the response goes in chunks, with backpressure. A failure of the handler
is a failure of the plug: the server sends the status 500, or the response of
`Plug.ErrorHandler`. After the head, a failure gives a response with no end. See
`Web` for the details.

With no limit, `Request.json/1` and the other functions that read all the bytes
keep a body of each size in memory. Give `:max_body_size` to the plug for a
handler that uses them. The other options of the plug are for the WebSockets of
the handler: see [The settings of a
handler](websockets.md#the-settings-of-a-handler).

| Setting | Default | Use |
|---|---|---|
| `config :web, read_body_options: [...]` | `[length: 65_536, read_length: 65_536]` | The options of `Plug.Conn.read_body/2` for each read of the body of a request. |

## A status that Plug does not know

A `Response` can have each status from 200 to 599, but Plug knows only the
registered ones. For a different one, such as 522 of Cloudflare, HTTP/1.1 needs
its text in the configuration of Plug. Without it, the client gets the status
500, and the log tells the setting. Plug reads it when it compiles:
`mix deps.compile plug --force` compiles it again.

```elixir
config :plug, :statuses, %{522 => "Connection Timed Out"}
```

## Work after the response

The promises of a handler stop after the response. For work that must continue,
also when the client is gone, give its promise to `wait_until/2`, as
`event.waitUntil(promise)` of a Service Worker and `ctx.waitUntil(promise)` of
Cloudflare Workers. The response does not wait for it:

```elixir
def fetch(request, event) do
  visit = Web.fetch("https://log.example/", method: "POST", body: Request.url(request))
  ExtendableEvent.wait_until(event, visit)
  Response.new("Hello")
end
```

## The next plug

A handler that gives `nil` sends the request to the next plug, as a Service
Worker that does not call `respondWith()`. Thus a handler and a page of Phoenix
can have the same path: put `plug Web, MyApp` before the router. Read the body
only for a request that the handler takes: a `nil` after a read of bytes is a
failure. A handler is not a guard for the next plug: put a check of the access
in the pipeline of the router.

## TCP connections

For `connect/2`, each connection runs in its own process. The handler gets the
socket after the TLS handshake. The connection stays until the socket closes. A
failure of the handler goes to the report of an exception, and closes the
connection. The work of `wait_until/2` continues after the close of the socket.
The stop of the listener closes each connection, and stops this work.

## WebSockets

A handler accepts a WebSocket with `WebSocket.new(request)`, and gives the
socket as its response. The connection opens after that: a listener that the
handler adds gets each event.

```elixir
defmodule MyApp.Echo do
  use Web

  @impl Web
  def fetch(request, _event) do
    socket = WebSocket.new(request, ["echo.v1"])
    WebSocket.onmessage(socket, fn event -> WebSocket.send(socket, event.data) end)
    socket
  end
end
```

See [WebSockets](websockets.md) for the subprotocols, the streams, the check of
the origin, and the limits. The server must be Bandit, with HTTP/1.1: a browser
uses HTTP/1.1 for a WebSocket when the server does not have it on HTTP/2.

See [Interactive pages](interactive-pages.md) for a page that shows each change at
once, with forms and a WebSocket or server-sent events of its handler.
