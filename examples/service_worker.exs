# A handler between `fetch/2` and the network, as a Service Worker of a
# browser: it keeps each response in a cache, and gives it again when the
# server is gone.
#
# The script starts the server on this machine, thus it needs no network.
#
# Usage: mix run examples/service_worker.exs

use Web

defmodule ServiceWorkerExample.Server do
  use Web

  @impl Web
  def fetch(request, _event) do
    IO.puts("  server: a request for #{URL.pathname(URL.new(Request.url(request)))}")
    Response.json(%{books: ["Emma"]})
  end
end

defmodule ServiceWorkerExample.Offline do
  use Web

  @cache "books v1"

  # The handler of the setting `:service_worker` gets each request of
  # `fetch/2` before the network. A `fetch/2` of this handler goes to the
  # network.
  @impl Web
  def fetch(%{method: "GET"} = request, _event) do
    cache = await(CacheStorage.open(@cache))

    fetch(request)
    |> Promise.then(
      fn response ->
        if response.ok, do: keep(cache, request, response), else: response
      end,
      fn error ->
        # No network: the response of the cache, or the error.
        await(Cache.match(cache, request)) || raise error
      end
    )
  end

  # `nil` sends each other request to the network.
  def fetch(_request, _event), do: nil

  # A body is a stream that one reader reads: the clone has its own body.
  # All the processes of the node share the caches: do not keep a response
  # that is only for one user.
  defp keep(cache, request, response) do
    {response, copy} = Response.clone(response)
    await(Cache.put(cache, request, copy))
    response
  end
end

{:ok, server} =
  Bandit.start_link(
    plug: {Web, ServiceWorkerExample.Server},
    ip: :loopback,
    port: 0,
    startup_log: false
  )

{:ok, {_address, port}} = ThousandIsland.listener_info(server)
base = "http://127.0.0.1:#{port}"

# In an application, put `config :web, service_worker: MyApp` in the
# configuration.
Application.put_env(:web, :service_worker, ServiceWorkerExample.Offline)

# The code of the application does not change: it calls `fetch/2`.
books = fn ->
  fetch("#{base}/books")
  |> Promise.then(&Response.json/1)
  |> Promise.catch(fn error -> "#{inspect(error.__struct__)}: #{error.message}" end)
  |> await()
end

IO.puts("with the server:")
IO.puts("  #{inspect(books.())}")

Supervisor.stop(server)
IO.puts("the server is gone:")
IO.puts("  #{inspect(books.())}")

await(CacheStorage.delete("books v1"))
IO.puts("the server and the cache are gone:")
IO.puts("  #{inspect(books.())}")
