defmodule Shop.Products do
  @moduledoc """
  The products, in memory. After each change, the `BroadcastChannel` with the name
  `products` has the message `:products`.
  """

  use Agent

  alias Web.BroadcastChannel

  def start_link(names) do
    Agent.start_link(
      fn ->
        products = for {name, id} <- Enum.with_index(names, 1), into: %{}, do: {id, new(id, name)}
        %{products: products, channel: BroadcastChannel.new("products")}
      end,
      name: __MODULE__
    )
  end

  @doc "The products with `query` in their names."
  def search(query) do
    query = String.downcase(query)

    all()
    |> Enum.filter(&String.contains?(String.downcase(&1.name), query))
    |> Enum.sort_by(& &1.id)
  end

  @doc "The product with an id, which is a text of a URL. `nil` when there is none."
  def get(id), do: Enum.find(all(), &(to_string(&1.id) == id))

  def add(name) do
    if String.trim(name) == "" do
      {:error, "Write a name."}
    else
      change(fn products ->
        id = Enum.max(Map.keys(products), fn -> 0 end) + 1
        Map.put(products, id, new(id, name))
      end)
    end
  end

  def add_stock(id, count) do
    change(fn products ->
      with %{^id => %{stock: stock} = product} <- products,
           do: %{products | id => %{product | stock: max(stock + count, 0)}}
    end)
  end

  def delete(id), do: change(&Map.delete(&1, id))

  defp all, do: Agent.get(__MODULE__, &Map.values(&1.products))
  defp new(id, name), do: %{id: id, name: name, stock: 5}

  defp change(fun) do
    Agent.update(__MODULE__, fn state ->
      BroadcastChannel.post_message(state.channel, :products)
      %{state | products: fun.(state.products)}
    end)
  end
end
