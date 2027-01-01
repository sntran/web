defmodule Web.Examples.InteractivePageTest do
  # The example of the guide "Interactive pages", with a true server. The
  # example has names for its processes: the tests run one after the other.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.Test.BanditServer
  alias Web.Test.CowboyServer
  alias Web.Test.ReportForwarder

  @files ~w(html place live live_socket live_events products page shop)
  @directory Path.expand("../../examples/interactive_page", __DIR__)

  setup_all do
    for file <- @files, do: Code.require_file("#{file}.ex", @directory)
    :ok
  end

  # The server stops before this process, and the products stop after it. Thus each
  # open page has its products until its loop ends: a loop can handle a message of
  # the channel after the end of its connection.
  defmodule OpenPages do
    use GenServer

    alias Web.Test.Poll

    def start_link(_options), do: GenServer.start_link(__MODULE__, nil)

    @impl GenServer
    def init(nil) do
      Process.flag(:trap_exit, true)
      {:ok, nil}
    end

    @impl GenServer
    def terminate(_reason, _state) do
      # The last member of the channel is the one of the products.
      Poll.eventually(fn -> length(channels()) <= 1 end)
    end

    defp channels, do: :pg.get_members(Web.BroadcastChannel, "products")
  end

  setup do
    start_supervised!({Module.concat(["Shop.Products"]), ["Green tea", "Black tea", "Coffee"]})
    start_supervised!(OpenPages)

    # An open stream of events holds the stop of the server for this time.
    server =
      start_supervised!(
        {BanditServer,
         plug: {Web, Module.concat(["Shop"])},
         ip: :loopback,
         port: 0,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}/products"}
  end

  defp get(url) do
    response = Web.await(Web.fetch(url))
    {response.status, Web.await(Web.Response.text(response))}
  end

  defp post(url, body, headers \\ %{}) do
    headers = Map.put(headers, "content-type", "application/x-www-form-urlencoded")
    init = [method: "POST", body: body, headers: headers, redirect: "manual"]
    response = Web.await(Web.fetch(url, init))
    {response.status, Web.await(Web.Response.text(response))}
  end

  # Opens the socket of a page, as `live.js`. Each message comes to the test as
  # `{tag, html}`, and the answer for a URL as `{tag, url, html}`.
  defp open(url, tag, path \\ "/products") do
    {200, html} = get(Web.URL.new(path, url))
    [_, version] = Regex.run(~r/data-version="([\d.]+)"/, html)
    connect(url, tag, path, version)
  end

  defp connect(url, tag, path, version) do
    test = self()
    socket = Web.WebSocket.new(url)
    Web.WebSocket.onopen(socket, fn _event -> send(test, {tag, :open}) end)
    Web.WebSocket.onclose(socket, fn event -> send(test, {tag, :closed, event.code}) end)

    Web.WebSocket.onmessage(socket, fn event ->
      case JSON.decode!(event.data) do
        %{"url" => url, "html" => html, "version" => _} -> send(test, {tag, url, html})
        %{"html" => html, "version" => _} -> send(test, {tag, html})
      end
    end)

    assert_receive {^tag, :open}, 5000
    show(socket, tag, path, version)
  end

  defp show(socket, tag, path, version \\ "") do
    Web.WebSocket.send(socket, "#{path}##{version}")
    assert_receive {^tag, ^path, html}, 5000
    {socket, html}
  end

  # Opens the events of a page, as `live_events.js`. The messages come as in
  # `connect/4`; the first one is the answer for the URL.
  defp listen(url, tag, path, version) do
    test = self()
    mark = if path =~ "?", do: "&", else: "?"
    source = Web.EventSource.new(Web.URL.new("#{path}#{mark}version=#{version}", url))

    Web.EventSource.onmessage(source, fn event ->
      message = JSON.decode!(event.data)
      send(test, {tag, message["html"], {event.last_event_id, message["version"]}})
    end)

    assert_receive {^tag, html, {version, version}}, 5000
    {source, html}
  end

  defp text(bytes), do: Web.TextDecoder.decode(Web.TextDecoder.new(), bytes)

  defp version(url) do
    {200, html} = get(url)
    [_, version] = Regex.run(~r/data-version="([\d.]+)"/, html)
    version
  end

  defp stock(name, count),
    do: ~s(<template for="#{name}"><?start name="#{name}">#{count}<?end></template>)

  test "the page has a marker for each place", %{url: url} do
    assert {200, html} = get(url)
    assert html =~ ~s(<?start name="stock-1">5<?end>)
    assert html =~ ~s(<?marker name="rows-last"><?end></tbody>)
    assert {200, html} = get(url <> "?q=TEA")
    assert html =~ "Black tea" and not (html =~ "Coffee")
    assert html =~ ~s(<input name="q" value="TEA")
  end

  test "a product has its own page, and a different URL is not found", %{url: url} do
    assert {200, html} = get(url <> "/3")
    assert html =~ "<title>Coffee</title>" and html =~ "<h1>Coffee</h1>"
    assert {200, html} = get(url <> "/9")
    assert html =~ "<h1>Not found</h1>"
    for path <- ["/1/2", "s", "/"], do: assert({404, "Not Found"} = get(url <> path))
  end

  test "with no script, a form changes the products and gives the page", %{url: url} do
    assert {303, _body} = post(url, "more=1")
    assert {200, html} = get(url)
    assert html =~ ~s(<?start name="stock-1">6<?end>)

    assert {422, html} = post(url, "action=add&name=+")
    assert html =~ ~s(<?start name="error">Write a name.<?end>)
  end

  test "a page of a different site cannot send a form or open the socket", %{url: url} do
    assert {403, ""} = post(url, "more=1", %{"sec-fetch-site" => "cross-site"})

    headers = %{
      "origin" => "https://other.example",
      "connection" => "upgrade",
      "upgrade" => "websocket",
      "sec-websocket-version" => "13",
      "sec-websocket-key" => Base.encode64("0123456789abcdef")
    }

    assert 403 = raw_status(url, headers)
  end

  # `fetch` does not send the header fields of a handshake.
  defp raw_status(url, headers) do
    %{host: host, port: port, path: path} = URI.parse(url)
    {:ok, socket} = :gen_tcp.connect(~c"#{host}", port, [:binary, active: false])
    fields = for {name, value} <- headers, do: "#{name}: #{value}\r\n"

    :ok =
      :gen_tcp.send(socket, ["GET #{path} HTTP/1.1\r\nhost: #{host}:#{port}\r\n", fields, "\r\n"])

    {:ok, "HTTP/1.1 " <> <<status::binary-size(3), _::binary>>} = :gen_tcp.recv(socket, 0, 5000)
    :gen_tcp.close(socket)
    String.to_integer(status)
  end

  test "a click sends only the place that changed, to each page", %{url: url} do
    {one, ""} = open(url, :one)
    {_two, ""} = open(url, :two)
    {_product, ""} = open(url, :product, "/products/3")
    {_other, ""} = open(url, :other, "/products/1")

    Web.WebSocket.send(one, "more=3")
    changed = stock("stock-3", 6)
    assert_receive {:one, ^changed}, 5000
    assert_receive {:two, ^changed}, 5000
    changed = stock("stock", 6)
    assert_receive {:product, ^changed}, 5000

    # The next change is the first message of the page of a different product.
    Web.WebSocket.send(one, "more=1")
    assert_receive {:other, html}, 5000
    assert html == stock("stock", 6)
  end

  test "an error is only in its page, and goes away", %{url: url} do
    {one, ""} = open(url, :one)
    {two, ""} = open(url, :two)
    Web.WebSocket.send(one, "action=add&name=")
    assert_receive {:one, html}, 5000
    assert html == ~s(<template for="error"><?start name="error">Write a name.<?end></template>)

    # The click of a different user does not remove the error.
    Web.WebSocket.send(two, "more=2")
    html = stock("stock-2", 6)
    assert_receive {:one, ^html}, 5000
    assert_receive {:two, ^html}, 5000

    # One message has the two changes of a click.
    Web.WebSocket.send(one, "less=1")
    stock = stock("stock-1", 4)
    html = stock <> ~s(<template for="error"><?start name="error"><?end></template>)
    assert_receive {:one, ^html}, 5000
    assert_receive {:two, ^stock}, 5000
  end

  test "a page gets the changes of the products that it shows", %{url: url} do
    {_coffee, ""} = open(url, :coffee, "/products?q=coffee")
    {all, ""} = open(url, :all)

    Web.WebSocket.send(all, "action=add&name=%3Cb%3E+tea")
    assert_receive {:all, ~s(<template for="rows-last"><?start name="row-4"><tr>) <> row}, 5000
    assert row =~ ~s(<a href="/products/4">&#60;b&#62; tea</a>)
    assert row =~ ~s(</tr>\n<?end><?marker name="rows-last"></template>)

    # The page with the search gets the delete, and not the new product.
    Web.WebSocket.send(all, "delete=3")
    assert_receive {:coffee, html}, 5000
    # No row stays: the place of the list has no rows.
    assert html ==
             ~s(<template for="rows"><?start name="rows"><?marker name="rows-last"><?end></template>)

    Web.WebSocket.send(all, "action=add&name=coffee")
    assert_receive {:coffee, ~s(<template for="rows-last"><?start name="row-5">) <> _}, 5000
  end

  test "a search and a link send only the difference, with their URL", %{url: url} do
    {one, ""} = open(url, :one)
    {_, html} = show(one, :one, "/products?q=black")
    assert html == ~s(<template for="row-1"></template><template for="row-3"></template>)
    # The value of the input changes in the browser: it is no change of the page.
    assert {_, ""} = show(one, :one, "/products?q=Black+tea")

    # The rows go back to their sequence, and "Black tea" stays between them.
    {_, html} = show(one, :one, "/products")
    assert ["", first, last] = String.split(html, "<template for=")
    assert first =~ ~r/^"row-2"><\?start name="row-1">.*<\?start name="row-2">/s

    assert last =~
             ~r/^"rows-last"><\?start name="row-3">.*<\?marker name="rows-last"><\/template>$/s

    {_, html} = show(one, :one, "/products/2")
    assert html =~ ~r/^<template for="page"><\?start name="page"><h1>Black tea<\/h1>/
    # The button Back.
    {_, html} = show(one, :one, "/products?q=black")
    assert html =~ ~r/^<template for="page"><\?start name="page"><h1>Products<\/h1>/
    assert html =~ ~s(<input name="q" value="black")
  end

  property "the changes make the new page from the old page" do
    place = Module.concat(["Shop.Place"])

    check all(old <- page(place), new <- page(place), max_runs: 300) do
      assert patch(html(old), place.changes(old, new)) == html(new)
      assert patch(html(old), place.changes_since(place.version(old), new)) == html(new)
      assert IO.iodata_to_binary(place.changes(new, new)) == ""
    end
  end

  test "a value in the name of a place cannot add a tag" do
    place = Module.concat(["Shop.Place"])
    [old, new] = for count <- 1..2, do: place.place(~s("><b>), count)
    name = "&#34;&#62;&#60;b&#62;"
    changes = IO.iodata_to_binary(place.changes(old, new))
    assert changes == ~s(<template for="#{name}"><?start name="#{name}">2<?end></template>)
  end

  # A page with a list of rows, in each sequence, and a place in each row.
  defp page(place) do
    row =
      gen(
        all(
          id <- integer(1..6),
          text <- member_of(["a", "b"]),
          count <- integer(1..2),
          do: place.place("row-#{id}", {:safe, [text, place.place("stock-#{id}", count)]})
        )
      )

    gen all(
          rows <- list_of(row, max_length: 8),
          title <- frequency([{9, constant("a")}, {1, constant("b")}]),
          error <- member_of(["", "bad"])
        ) do
      rows = place.list("rows", Enum.uniq_by(rows, &elem(&1, 1)))
      place.place("page", {:safe, [title, rows, [place.place("error", error)]]})
    end
  end

  defp html(page), do: IO.iodata_to_binary(Module.concat(["Shop.HTML"]).to_html(page))

  # The steps of the browser for each `<template for>`, on the text of the page.
  defp patch(html, changes) do
    ~r/<template for="(.*?)">(.*?)<\/template>/s
    |> Regex.scan(IO.iodata_to_binary(changes))
    |> Enum.reduce(html, fn [_all, name, new], html ->
      [before, first, rest] =
        Regex.split(~r/<\?(start|marker) name="#{name}">/, html, include_captures: true, parts: 2)

      before <> new <> after_end(rest, if(first =~ "marker", do: 0, else: 1))
    end)
  end

  defp after_end(html, 0), do: html

  defp after_end(html, level) do
    [_before, marker, rest] =
      Regex.split(~r/<\?(start .*?|end)>/, html, include_captures: true, parts: 2)

    after_end(rest, if(marker == "<?end>", do: level - 1, else: level + 1))
  end

  test "a page that connects again gets the places only when they are different", %{url: url} do
    {200, html} = get(url)
    [_, version] = Regex.run(~r/data-version="([\d.]+)"/, html)
    assert {one, ""} = connect(url, :one, "/products", version)
    Web.WebSocket.send(one, "more=1")
    assert_receive {:one, _html}, 5000

    {_two, html} = connect(url, :two, "/products", version)
    assert [_, "rows" <> rows, "error" <> _] = String.split(html, ~s(<template for="))
    assert rows =~ ~s(<?start name="stock-1">6<?end>)

    # The page of a different URL, and a page of an older application.
    for version <- [version, "1.2", ""], path = "/products/2" do
      {_, html} = connect(url, :three, path, version)
      assert "<template for=\"page\">" <> _ = html
    end
  end

  test "with events, a click is a POST, and each page gets the change", %{url: url} do
    {_source, ""} = listen(url, :events, "/products", version(url))
    {_socket, ""} = open(url, :socket)
    {_product, ""} = listen(url, :product, "/products/3", version(url <> "/3"))

    json = %{"accept" => "application/json"}
    assert {200, answer} = post(url, "more=3", json)
    assert JSON.decode!(answer) == %{"html" => stock("error", "")}
    changed = stock("stock-3", 6)
    assert_receive {:events, ^changed, {version, version}}, 5000
    assert version == version(url)
    assert_receive {:socket, ^changed}, 5000
    assert_receive {:product, html, _version}, 5000
    assert html == stock("stock", 6)

    # The error is only in the answer.
    assert {200, answer} = post(url, "action=add&name=", json)
    assert JSON.decode!(answer) == %{"html" => stock("error", "Write a name.")}
    assert {200, _answer} = post(url, "less=3", json)
    changed = stock("stock-3", 5)
    assert_receive {:events, ^changed, _version}, 5000
  end

  test "the server can also be Cowboy, with a socket and with events" do
    {_id, port} = CowboyServer.serve({Web, Module.concat(["Shop"])})
    url = "http://127.0.0.1:#{port}/products"
    {socket, ""} = open(url, :socket)
    {_source, ""} = listen(url, :events, "/products", version(url))

    changed = stock("stock-3", 6)
    assert {200, _answer} = post(url, "more=3", %{"accept" => "application/json"})
    assert_receive {:socket, ^changed}, 5000
    assert_receive {:events, ^changed, _version}, 5000

    Web.WebSocket.send(socket, "less=3")
    changed = stock("stock-3", 5)
    assert_receive {:socket, ^changed}, 5000
    assert_receive {:events, ^changed, _version}, 5000
  end

  test "with events, a page gets the places when its version is different", %{url: url} do
    old = version(url)
    {303, _body} = post(url, "more=1")
    {_source, html} = listen(url, :old, "/products?q=green", old)
    assert ~s(<template for="rows"><?start name="rows"><?start name="row-1">) <> _ = html
    refute html =~ "Coffee"
    assert {_source, "<template for=\"page\">" <> _} = listen(url, :other, "/products/1", old)

    # The browser connects again with the first URL, and the `id` of the last event.
    headers = %{"accept" => "text/event-stream", "last-event-id" => version(url)}
    response = Web.await(Web.fetch(url <> "?version=" <> old, headers: headers))
    assert Web.Headers.get(response.headers, "content-type") == "text/event-stream"
    reader = Web.ReadableStream.get_reader(response.body)
    %{value: event} = Web.await(Web.ReadableStreamDefaultReader.read(reader))
    assert ["id: " <> id, "data: " <> data, "", ""] = String.split(text(event), "\n")
    assert JSON.decode!(data) == %{"html" => "", "version" => id}
  end

  test "with events, a comment comes while nothing changes, until the page goes away" do
    before = channels()
    [events, page] = for name <- ["LiveEvents", "Page"], do: Module.concat(["Shop", name])
    state = %{id: nil, q: "", error: ""}

    options = %{
      state: fn _url -> state end,
      change: fn _message, state -> state end,
      page: &page.page/1,
      channel: "products",
      ping: 5
    }

    response = events.open(Web.Request.new("http://localhost/products"), options)
    reader = Web.ReadableStream.get_reader(response.body)
    read = fn -> Web.await(Web.ReadableStreamDefaultReader.read(reader)).value end
    assert "id: " <> _ = read.()
    # A message with no change of the page gives no event.
    Module.concat(["Shop.Products"]).delete(9)
    for _ <- 1..3, do: assert(read.() == ": ping\n\n")

    assert [channel] = channels() -- before
    monitor = Process.monitor(channel)
    Web.await(Web.ReadableStreamDefaultReader.cancel(reader))
    assert_receive {:DOWN, ^monitor, :process, ^channel, _reason}, 2000
  end

  # The processes of the open channels.
  defp channels do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        {Web.Internal.BroadcastChannel, _, _} <- [dictionary[:"$initial_call"]],
        do: pid
  end

  test "the page has the script of the setting, and the handler has each script", %{url: url} do
    on_exit(fn -> Application.delete_env(:shop, :script) end)

    for name <- ["live_socket.js", "live_events.js"] do
      Application.put_env(:shop, :script, name)
      assert {200, html} = get(url)
      assert html =~ ~s(<script type="module" src="/#{name}"></script>)
      assert {200, script} = get(Web.URL.new("/" <> name, url))
      assert script =~ ~s(from "./live.js";)
    end

    assert {200, script} = get(Web.URL.new("/live.js", url))
    assert script =~ "export const receive"
    assert {404, _} = get(Web.URL.new("/live.ex", url))
  end

  @tag :capture_log
  test "a bad message closes the socket: the page can connect again", %{url: url} do
    id = ReportForwarder.attach(self())
    on_exit(fn -> ReportForwarder.detach(id) end)
    {one, ""} = open(url, :one)

    Web.WebSocket.send(one, "more=text")
    assert_receive {:one, :closed, 1000}, 5000
    assert_receive {:report, %{reason: %ArgumentError{}}, _metadata}, 5000

    {_two, ""} = open(url, :two)

    # A bad form fails alone.
    assert {500, _body} = post(url, "more=text")
  end
end
