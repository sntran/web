# A handler of HTTP requests: a module with the callback `fetch/2`. `Web`
# is the plug that calls it, thus the handler runs on Bandit and in
# Phoenix.
#
# The script starts the server on this machine, thus it needs no network.
#
# Usage: mix run examples/handler.exs

use Web

defmodule HandlerExample.App do
  use Web

  # A pattern in a module attribute compiles one time, with the module.
  @hello URLPattern.new(%{pathname: "/hello/:name"})
  @count URLPattern.new(%{pathname: "/count/:last(\\d+)"})
  @notes URLPattern.new(%{pathname: "/notes"})

  @impl Web
  def fetch(request, event) do
    url = Request.url(request)

    cond do
      match = URLPattern.exec(@hello, url) ->
        # The response does not wait for this work, and the work continues
        # after the response.
        ExtendableEvent.wait_until(event, log(url))
        # A group of a pattern stays percent-encoded.
        name = decode_uri_component(match.pathname.groups["name"])
        Response.json(%{hello: name})

      match = URLPattern.exec(@count, url) ->
        # The body is a stream: the server sends each chunk when the client
        # is ready for it.
        last = String.to_integer(match.pathname.groups["last"])
        Response.new(ReadableStream.from(Stream.map(1..last, &"#{&1}\n")))

      URLPattern.test(@notes, url) and request.method == "POST" ->
        # The body comes from the connection when the handler reads it.
        %{"text" => text} = await(Request.json(request))
        Response.json(%{saved: text}, status: 201)

      true ->
        # `nil` sends the request to the next plug.
        nil
    end
  end

  defp log(url) do
    Promise.new(fn resolve, _reject ->
      Process.sleep(50)
      IO.puts("server: the work after the response to #{URL.pathname(URL.new(url))}")
      resolve.(:ok)
    end)
  end
end

defmodule HandlerExample.Endpoint do
  # The handler is the first plug, and a page of the application is the
  # next one. In Phoenix, put `plug Web, MyApp` before the router, or
  # `forward "/api", Web, MyApp` in the router.
  use Plug.Builder

  plug(Web, handler: HandlerExample.App, max_body_size: 1_000)
  plug(:page)

  def page(conn, _options), do: Plug.Conn.send_resp(conn, 200, "the next plug")
end

{:ok, server} =
  Bandit.start_link(plug: HandlerExample.Endpoint, ip: :loopback, port: 0, startup_log: false)

{:ok, {_address, port}} = ThousandIsland.listener_info(server)
base = "http://127.0.0.1:#{port}"

show = fn label, response ->
  text = await(Response.text(response))
  IO.puts("#{label}: status #{response.status}, #{inspect(text)}")
end

show.("a route", await(fetch("#{base}/hello/Ad%C3%A8le")))
show.("a stream", await(fetch("#{base}/count/5")))
show.("a JSON body", await(fetch("#{base}/notes", method: "POST", body: ~s({"text": "tea"}))))

# The option `:max_body_size` refuses a larger body with the status 413.
large = JSON.encode!(%{text: String.duplicate("a", 2_000)})
response = await(fetch("#{base}/notes", method: "POST", body: large))
IO.puts("a large body: status #{response.status}")

show.("no route", await(fetch("#{base}/about")))

# The work of `wait_until/2` ends before the script does.
Process.sleep(100)
