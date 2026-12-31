defmodule Shop do
  @moduledoc """
  The handler: the pages, their forms, their WebSocket or their server-sent events,
  and their scripts.
  """

  use Web

  alias Shop.{LiveEvents, LiveSocket, Page, Place, Products}

  @scripts (for name <- ["live.js", "live_socket.js", "live_events.js"], into: %{} do
              @external_resource path = Path.join(__DIR__, name)
              {"/" <> name, Elixir.File.read!(path)}
            end)

  # The page has the same pattern, for `live.js`.
  @pages URLPattern.new(%{pathname: Page.urls()})

  @impl Web
  def fetch(request, event) do
    url = URL.new(Request.url(request))

    case {request.method, URL.pathname(url), URLPattern.test(@pages, url)} do
      {"GET", script, _page} when is_map_key(@scripts, script) ->
        Response.new(@scripts[script], headers: %{"content-type" => "text/javascript"})

      {"GET", _path, true} ->
        open(request, event, url)

      {"POST", _path, true} ->
        if same_site?(request),
          do: submit(request, state(url)),
          else: Response.new("", status: 403)

      _other ->
        Response.new("Not Found", status: 404)
    end
  end

  # The page, its WebSocket, and its server-sent events have the same URL.
  defp open(request, event, url) do
    cond do
      Headers.get(request.headers, "accept") == "text/event-stream" ->
        LiveEvents.open(request, live())

      Headers.get(request.headers, "upgrade") == "websocket" ->
        LiveSocket.open(request, event, live())

      true ->
        html(state(url), 200)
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

  # `live_events.js` sends the event of a page as a `POST`. The stream of the page
  # has the changes of the products, and the answer has the error of the form. With
  # no script, the browser sends the form as usual, and gets the full page.
  defp submit(request, state) do
    form = Map.new(URLSearchParams.new(await(Request.text(request))))
    state = change(form, state)

    cond do
      Headers.get(request.headers, "accept") == "application/json" ->
        html = Place.patch(Page.error(state.error))
        Response.json(%{html: IO.iodata_to_binary(html)})

      state.error == "" ->
        Response.redirect(Request.url(request), 303)

      true ->
        html(state, 422)
    end
  end

  defp html(state, status) do
    Response.new(Page.html(state),
      status: status,
      headers: %{"content-type" => "text/html; charset=utf-8"}
    )
  end

  # A page of a different site cannot send a form with the cookies of the user.
  # `WebSocketStream.new/1` has its own check of the origin, and a page of a
  # different site cannot read server-sent events.
  defp same_site?(request),
    do: Headers.get(request.headers, "sec-fetch-site") in [nil, "same-origin"]
end
