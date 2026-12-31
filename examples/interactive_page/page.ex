defmodule Shop.Page do
  @moduledoc "The HTML of the page, with its places."

  require EEx
  import Shop.Place

  EEx.function_from_string(
    :def,
    :page,
    ~S"""
    <!doctype html>
    <html lang="en">
      <meta charset="utf-8">
      <title>Products</title>
      <script type="module" src="/live.js"></script>
      <main data-version="<%= @version %>">
        <h1>Products</h1>
        <form method="get">
          <input name="q" value="<%= @q %>" aria-label="Search">
          <button>Search</button>
        </form>
        <form method="post">
          <table><tbody><%= list "rows", rows(@products) %></tbody></table>
        </form>
        <form method="post">
          <input name="name" aria-label="Name">
          <button name="action" value="add">Add</button>
          <output><%= place "error", @error %></output>
        </form>
      </main>
    </html>
    """,
    [:assigns],
    engine: Shop.HTML
  )

  EEx.function_from_string(
    :defp,
    :columns,
    ~S"""
    <tr>
      <td><%= @product.name %></td>
      <td><%= place "stock-#{@product.id}", @product.stock %></td>
      <td>
        <button name="less" value="<%= @product.id %>">-</button>
        <button name="more" value="<%= @product.id %>">+</button>
        <button name="delete" value="<%= @product.id %>">Delete</button>
      </td>
    </tr>
    """,
    [:assigns],
    engine: Shop.HTML
  )

  def rows(products), do: Enum.map(products, &row/1)
  def row(product), do: place("row-#{product.id}", columns(product: product))
end
