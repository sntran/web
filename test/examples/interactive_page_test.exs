defmodule Web.Examples.InteractivePageTest do
  # The example of the guide "Interactive pages", with a true server. The
  # example has names for its processes: the tests run one after the other.
  use ExUnit.Case, async: false

  alias Web.Test.BanditServer
  alias Web.Test.ReportForwarder

  @files ~w(html place live products page shop)
  @directory Path.expand("../../examples/interactive_page", __DIR__)

  setup_all do
    for file <- @files, do: Code.require_file("#{file}.ex", @directory)
    :ok
  end

  setup do
    start_supervised!({Module.concat(["Shop.Products"]), ["Green tea", "Black tea", "Coffee"]})

    server =
      start_supervised!(
        {BanditServer,
         plug: {Web, Module.concat(["Shop"])}, ip: :loopback, port: 0, startup_log: false}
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

  # Opens the socket of the page, as `live.js`. Its messages come to the test as
  # `{tag, html}`.
  defp open(url, tag, query \\ "") do
    {200, html} = get(url <> "?" <> query)
    [_, version] = Regex.run(~r/data-version="(\d+)"/, html)
    connect("#{url}?version=#{version}&#{query}", tag)
  end

  defp connect(url, tag) do
    test = self()
    socket = Web.WebSocket.new(url)
    Web.WebSocket.onmessage(socket, fn event -> send(test, {tag, event.data}) end)
    Web.WebSocket.onclose(socket, fn event -> send(test, {tag, :closed, event.code}) end)
    Web.WebSocket.onopen(socket, fn _event -> send(test, {tag, :open}) end)
    assert_receive {^tag, :open}, 5000
    # The loop of the page is ready when it answers.
    Web.WebSocket.send(socket, "more=999")
    assert_receive {^tag, first}, 5000

    if first =~ ~s(for="error"),
      do: {socket, nil},
      else: {socket, first}
  end

  defp stock(id, count),
    do: ~s(<template for="stock-#{id}"><?start name="stock-#{id}">#{count}<?end></template>)

  test "the page has a marker for each place", %{url: url} do
    assert {200, html} = get(url)
    assert html =~ ~s(<?start name="stock-1">5<?end>)
    assert html =~ ~s(<?marker name="rows-last"><?end></tbody>)
    assert {200, html} = get(url <> "?q=TEA")
    assert html =~ "Black tea" and not (html =~ "Coffee")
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
    {one, nil} = open(url, :one)
    {_two, nil} = open(url, :two)

    Web.WebSocket.send(one, "more=3")
    changed = stock(3, 6)
    # The error of the message in `connect/2` goes away.
    assert_receive {:one, ~s(<template for="error"><?start name="error"><?end></template>)}, 5000
    assert_receive {:one, ^changed}, 5000
    assert_receive {:two, ^changed}, 5000
  end

  test "a page gets the changes of the products that it shows", %{url: url} do
    {_coffee, nil} = open(url, :coffee, "q=coffee")
    {all, nil} = open(url, :all)

    Web.WebSocket.send(all, "action=add&name=%3Cb%3E+tea")
    assert_receive {:all, ~s(<template for="rows-last"><?start name="row-4"><tr>) <> row}, 5000
    assert row =~ "<td>&#60;b&#62; tea</td>"
    assert row =~ ~s(</tr>\n<?end><?marker name="rows-last"></template>)

    # The page with the search gets the delete, and not the new product.
    Web.WebSocket.send(all, "delete=3")
    assert_receive {:coffee, html}, 5000
    assert html == ~s(<template for="row-3"></template>)
  end

  test "a search gives the rows, and a page that is old gets them too", %{url: url} do
    {one, nil} = open(url, :one)
    Web.WebSocket.send(one, "q=black")

    assert_receive {:one,
                    ~s(<template for="rows"><?start name="rows"><?start name="row-2">) <> html},
                   5000

    refute html =~ "Green tea"

    {_old, html} = connect(url <> "?version=1&q=green", :old)
    assert html =~ ~s(<template for="rows"><?start name="rows"><?start name="row-1">)
    refute html =~ "Black tea"
  end

  @tag :capture_log
  test "a bad message closes the socket: the page can connect again", %{url: url} do
    id = ReportForwarder.attach(self())
    on_exit(fn -> ReportForwarder.detach(id) end)
    {one, nil} = open(url, :one)

    Web.WebSocket.send(one, "more=text")
    assert_receive {:one, :closed, 1000}, 5000
    assert_receive {:report, %{reason: %ArgumentError{}}, _metadata}, 5000

    {_two, nil} = open(url, :two)
  end
end
