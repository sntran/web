defmodule Shop do
  @moduledoc "The handler: the page, its forms, its WebSocket, and its script."

  use Web

  import Shop.Place

  alias Shop.{Live, Page, Products}

  @external_resource script = Path.join(__DIR__, "live.js")
  @script Elixir.File.read!(script)

  @impl Web
  def fetch(request, event) do
    url = URL.new(Request.url(request))
    state = state(URL.search_params(url))

    case {request.method, URL.pathname(url)} do
      {"GET", "/products"} ->
        if socket?(request),
          do: Live.open(request, event, "products", state, &change/2),
          else: page(state)

      {"POST", "/products"} ->
        if same_site?(request), do: submit(request, state), else: Response.new("", status: 403)

      {"GET", "/live.js"} ->
        Response.new(@script, headers: %{"content-type" => "text/javascript"})

      _other ->
        Response.new("Not Found", status: 404)
    end
  end

  # The state of a page is in its URL: a new connection starts with it.
  defp state(params) do
    version = String.to_integer(URLSearchParams.get(params, "version") || "0")
    %{q: URLSearchParams.get(params, "q") || "", version: version, error: ""}
  end

  # A form of the page.
  defp change(%{"q" => q}, state), do: search(%{state | q: q})
  defp change(%{"more" => id}, state), do: answer(Products.add_stock(id(id), 1), state)
  defp change(%{"less" => id}, state), do: answer(Products.add_stock(id(id), -1), state)
  defp change(%{"delete" => id}, state), do: answer(Products.delete(id(id)), state)
  defp change(%{"action" => "add", "name" => name}, state), do: answer(Products.add(name), state)

  # A new connection: the page can be older than the products.
  defp change(:open, state) do
    if state.version == Products.version(), do: {state, []}, else: search(state)
  end

  # A change of the products, of each user. The page can have it already.
  defp change({version, _change}, state) when version <= state.version, do: {state, []}

  defp change({_version, {:stock, product}}, state),
    do: {state, patch("stock-#{product.id}", product.stock)}

  defp change({_version, {:deleted, product}}, state), do: {state, remove("row-#{product.id}")}

  defp change({_version, {:added, product}}, state) do
    shows? = Products.shows?(product, state.q)
    {state, if(shows?, do: append("rows", Page.row(product)), else: [])}
  end

  defp search(state) do
    {version, products} = Products.search(state.q)
    {%{state | version: version}, patch_list("rows", Page.rows(products))}
  end

  defp answer(:ok, %{error: ""} = state), do: {state, []}
  defp answer(:ok, state), do: {%{state | error: ""}, patch("error", "")}
  defp answer({:error, error}, state), do: {%{state | error: error}, patch("error", error)}

  defp id(text), do: String.to_integer(text)

  # With no script, the browser sends the form as usual, and gets the full page.
  defp submit(request, state) do
    case change(Live.form(await(Request.text(request))), state) do
      {%{error: ""}, _html} -> Response.redirect(Request.url(request), 303)
      {state, _html} -> page(state, 422)
    end
  end

  defp page(state, status \\ 200) do
    {version, products} = Products.search(state.q)
    page = Page.page(q: state.q, error: state.error, version: version, products: products)

    Response.new(Shop.HTML.escape(page),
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
