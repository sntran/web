# Tests with no network

In a test, the setting `:service_worker` can name a handler that gives the
responses: see [The service worker](service-worker.md). No function of the
application needs an argument for the HTTP client. `client_id` is the process of
the test, also for a request in a `Task`, a promise, or a stream of the test.
Thus each test has its own responses, and the tests can run at the same time:

```elixir
# config/test.exs
config :web, service_worker: MyApp.Network
```

```elixir
defmodule MyApp.Network do
  use Web

  # In test/test_helper.exs.
  def start, do: :ets.new(__MODULE__, [:named_table, :public])

  # In a test: the handler for the requests to a host.
  def stub(host, handler), do: :ets.insert(__MODULE__, {{self(), host}, handler})

  # A request with no handler rejects, and does not go to the network.
  @impl Web
  def fetch(request, event) do
    host = URL.hostname(URL.new(Request.url(request)))

    case :ets.lookup(__MODULE__, {event.client_id, host}) do
      [{_key, handler}] -> handler.(request, event)
      [] -> raise "No handler for the host #{host}."
    end
  end
end

defmodule MyApp.WeatherTest do
  use ExUnit.Case, async: true
  use Web

  test "gives the weather of a city" do
    MyApp.Network.stub("weather.example", fn request, _event ->
      assert Request.url(request) == "https://weather.example/today?city=Oslo"
      Response.json(%{"rain" => true})
    end)

    assert MyApp.Weather.today("Oslo") == {:ok, %{"rain" => true}}
  end
end
```

[Mox](https://hex.pm/packages/mox) can make this handler, because `Web` is a
behaviour: `Mox.defmock(MyApp.Network, for: Web)`, and
`Mox.expect(MyApp.Network, :fetch, fn request, _event -> ... end)` in a test.

A process that does not belong to the test, for example a `GenServer` of the
application, is a different client: put its pid in the table, or use
`Mox.allow/3`. A handler that raises `Web.TypeError` is a network that fails.

To test the routes, name the handler: `Web.call(conn, MyApp)` with a conn of
`Plug.Test`, or a call of `MyApp.fetch/2`. The requests that the handler then
makes go to the setting.
