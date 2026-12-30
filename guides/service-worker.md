# The service worker

In a browser, a Service Worker gets the event `fetch` for each request of a page
before the network, and for the request of the page itself. The setting
`:service_worker` gives this place to one handler of the application:

| Setting | Default | Use |
|---|---|---|
| `config :web, service_worker: MyApp` | `nil` (no handler) | The handler of the event `fetch`: a module with `fetch/2`, or a function with the same two arguments. |

The handler gets these requests:

- each request of `Web.fetch/2` on the node, before the network;
- each request from outside that comes to the plug `Web` with no handler in
  its options: `plug Web` in an endpoint of Phoenix, `forward "/api", Web` in
  its router, or `{Bandit, plug: Web, port: 4000}`.

`event.client_id` tells the two apart, as `clientId` of a `FetchEvent`. It is
the process that made the request, and `nil` for a request from outside:

```elixir
defmodule MyApp do
  use Web

  @item URLPattern.new(%{pathname: "/items/:id"})

  # A request from outside: the routes of the application.
  @impl Web
  def fetch(request, %{client_id: nil}) do
    case URLPattern.exec(@item, Request.url(request)) do
      nil -> nil
      match -> Response.json(%{id: match.pathname.groups["id"]})
    end
  end

  # A request of the application, before the network.
  def fetch(request, _event) do
    case URL.new(Request.url(request)) do
      %{hostname: "old.example"} -> Response.redirect("https://new.example/", 308)
      _other_host -> nil
    end
  end
end
```

Read `client_id` before the host. A client selects the header `Host`, thus a
request from outside can have the URL of a different server, for example of an
API that you call. For two handlers, name the handler of the requests from
outside in the options of the plug: `plug Web, MyApp`.

- `nil` sends a request of the application to the network, and a request from
  outside to the next plug. A request from outside never goes to the network
  without a call of the handler: the server is not an open proxy.
- A `Response` of the handler is the response of the fetch. The rules for a
  redirect, for the integrity metadata, and for an abort are the same as for
  a response of the network.
- A failure of the handler rejects the fetch with `Web.TypeError`. The field
  `cause` is `{:service_worker, reason}`.
- A `Web.fetch/2` of this handler goes to the network, with [the HTTP
  cache](http-cache.md) of the setting `:http_cache`. Thus the handler can
  make the request itself, and change the response.

The handler also gets the requests of `Cache.add/2` and of an `EventSource`. A
`WebSocket`, `Web.connect/2`, and a `data:` or `blob:` URL do not go through it.
A relative `Location` of a response that the handler made is a network error,
because that response has no URL: use `Response.redirect/2` with a complete URL.
The entry of Resource Timing has the start time of the handler in the field
`worker_start`: see [Console and performance](performance.md).

A test can use this setting to give the responses of its requests: see [Tests
with no network](testing.md).
