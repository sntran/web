defmodule Shop.Page do
  @moduledoc "The HTML of the pages, with the places that can change."

  require EEx
  import Shop.Place

  alias Shop.Products

  EEx.function_from_string(
    :defp,
    :document,
    ~S"""
    <!doctype html>
    <html lang="en">
      <meta charset="utf-8">
      <title><%= @title %></title>
      <script type="module" src="/<%= @script %>"></script>
      <main data-pages="<%= urls() %>" data-version="<%= version(@page) %>"><%= @page %></main>
    </html>
    """,
    [:assigns],
    engine: Shop.HTML
  )

  EEx.function_from_string(
    :defp,
    :products,
    ~S"""
    <h1>Products</h1>
    <form>
      <input name="q" value="<%= initial @q %>" aria-label="Search">
      <button>Search</button>
    </form>
    <form method="post">
      <table><tbody><%= list "rows", for(product <- @products, do: row(product)) %></tbody></table>
    </form>
    <form method="post">
      <input name="name" aria-label="Name">
      <button name="action" value="add">Add</button>
      <output><%= error(@error) %></output>
    </form>
    """,
    [:assigns],
    engine: Shop.HTML
  )

  EEx.function_from_string(
    :defp,
    :columns,
    ~S"""
    <tr>
      <td><a href="/products/<%= @product.id %>"><%= @product.name %></a></td>
      <td><%= place "stock-#{@product.id}", @product.stock %></td>
      <td>
        <button name="less" value="<%= @product.id %>">-</button>
        <button name="more" value="<%= @product.id %>">+</button>
        <button type="button" command="show-modal" commandfor="delete-<%= @product.id %>">Delete</button>
        <dialog id="delete-<%= @product.id %>">
          Delete <%= @product.name %>?
          <button type="button" command="close" commandfor="delete-<%= @product.id %>">Keep</button>
          <button name="delete" value="<%= @product.id %>">Delete</button>
        </dialog>
      </td>
    </tr>
    """,
    [:assigns],
    engine: Shop.HTML
  )

  EEx.function_from_string(
    :defp,
    :product,
    ~S"""
    <h1><%= @product.name %></h1>
    <p id="stock">
      Stock: <%= place "stock", @product.stock %>
      <button command="--less" commandfor="stock" value="<%= @product.id %>">-</button>
      <button command="--more" commandfor="stock" value="<%= @product.id %>">+</button>
    </p>
    <a href="/products">All products</a>
    """,
    [:assigns],
    engine: Shop.HTML
  )

  @doc "The pattern of the URLs of the pages, for `URLPattern`."
  def urls, do: "/products{/:id}?"

  @doc "The full document for the first request."
  def html(state) do
    # The script is also the choice between the two files `live_events.js` and
    # `live_socket.js`.
    script = Application.get_env(:shop, :script, "live_events.js")

    document(script: script, title: title(state), page: page(state))
    |> Shop.HTML.to_html()
    |> IO.iodata_to_binary()
  end

  @doc "The place for the error of a form."
  def error(text), do: place("error", text)

  @doc "The page of a state."
  def page(state), do: place("page", content(state))

  defp content(%{id: nil} = state),
    do: products(q: state.q, products: Products.search(state.q), error: state.error)

  defp content(%{id: id}) do
    case Products.get(id) do
      nil -> {:safe, "<h1>Not found</h1><a href=\"/products\">All products</a>"}
      product -> product(product: product)
    end
  end

  defp title(%{id: nil}), do: "Products"
  defp title(%{id: id}), do: (Products.get(id) || %{name: "Not found"}).name

  defp row(product), do: place("row-#{product.id}", columns(product: product))
end
