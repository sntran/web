defmodule Shop do
  @moduledoc "The handler: the pages, their forms, their WebSocket, and their script."

  use Web

  alias Shop.{Live, Page, Products}

  @external_resource script = Path.join(__DIR__, "live.js")
  @script Elixir.File.read!(script)

  # The page has the same pattern, for `live.js`.
  @pages URLPattern.new(%{pathname: Page.urls()})

  @impl Web
  def fetch(request, event) do
    url = URL.new(Request.url(request))

    case {request.method, URL.pathname(url), URLPattern.test(@pages, url)} do
      {"GET", "/live.js", _page} ->
        Response.new(@script, headers: %{"content-type" => "text/javascript"})

      {"GET", _path, true} ->
        if socket?(request),
          do: Live.open(request, event, live()),
          else: html(state(url), 200)

      {"POST", _path, true} ->
        if same_site?(request),
          do: submit(request, state(url)),
          else: Response.new("", status: 403)

      _other ->
        Response.new("Not Found", status: 404)
    end
  end

  defp live,
    do: %{state: &state/1, change: &change/2, page: &Page.page/1, channel: "products"}

  # The state of a page is in its URL: a link, a reload, and a new connection give
  # the same page.
  defp state(url) do
    %{pathname: %{groups: groups}} = URLPattern.exec(@pages, url)
    q = URLSearchParams.get(URL.search_params(url), "q") || ""
    %{id: groups["id"], q: q, error: ""}
  end

  # A change of the products, of each user: the page reads them again.
  defp change(:products, state), do: state

  # A form or a command of the page.
  defp change(%{"more" => id}, state), do: answer(Products.add_stock(id(id), 1), state)
  defp change(%{"less" => id}, state), do: answer(Products.add_stock(id(id), -1), state)
  defp change(%{"delete" => id}, state), do: answer(Products.delete(id(id)), state)
  defp change(%{"action" => "add", "name" => name}, state), do: answer(Products.add(name), state)

  defp answer(:ok, state), do: %{state | error: ""}
  defp answer({:error, error}, state), do: %{state | error: error}

  defp id(text), do: String.to_integer(text)

  # With no script, the browser sends the form as usual, and gets the full page.
  defp submit(request, state) do
    case change(Live.form(await(Request.text(request))), state) do
      %{error: ""} -> Response.redirect(Request.url(request), 303)
      state -> html(state, 422)
    end
  end

  defp html(state, status) do
    Response.new(Page.html(state),
      status: status,
      headers: %{"content-type" => "text/html; charset=utf-8"}
    )
  end

  defp socket?(request), do: Headers.get(request.headers, "upgrade") == "websocket"

  # A page of a different site cannot send a form with the cookies of the user.
  # For the socket, `WebSocketStream.new/1` has its own check of the origin.
  defp same_site?(request),
    do: Headers.get(request.headers, "sec-fetch-site") in [nil, "same-origin"]
end
