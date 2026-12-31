defmodule Shop.Products do
  @moduledoc """
  The products, in memory. Each change has a version, and goes to the
  `BroadcastChannel` with the name `products` as `{version, {kind, product}}`.
  """

  use Agent

  alias Web.BroadcastChannel

  def start_link(names) do
    Agent.start_link(
      fn ->
        products = for {name, id} <- Enum.with_index(names, 1), into: %{}, do: {id, new(id, name)}
        # The time: a new start of the application gives a version of its own.
        %{
          version: System.os_time(),
          products: products,
          channel: BroadcastChannel.new("products")
        }
      end,
      name: __MODULE__
    )
  end

  def version, do: Agent.get(__MODULE__, & &1.version)

  @doc "The version, and the products that a search shows."
  def search(query) do
    {version, products} = Agent.get(__MODULE__, &{&1.version, Map.values(&1.products)})
    {version, products |> Enum.filter(&shows?(&1, query)) |> Enum.sort_by(& &1.id)}
  end

  def shows?(product, query),
    do: String.contains?(String.downcase(product.name), String.downcase(query))

  def add(name) do
    if String.trim(name) == "" do
      {:error, "Write a name."}
    else
      change(fn products ->
        {:added, new(Enum.max(Map.keys(products), fn -> 0 end) + 1, name)}
      end)
    end
  end

  def add_stock(id, count) do
    change(fn products ->
      with %{stock: stock} = product <- products[id],
           do: {:stock, %{product | stock: max(stock + count, 0)}}
    end)
  end

  def delete(id) do
    change(fn products -> with %{} = product <- products[id], do: {:deleted, product} end)
  end

  defp new(id, name), do: %{id: id, name: name, stock: 5}

  defp change(fun) do
    Agent.get_and_update(__MODULE__, fn state ->
      case fun.(state.products) do
        nil -> {{:error, "This product does not exist."}, state}
        change -> {:ok, save(state, change)}
      end
    end)
  end

  defp save(state, {kind, product} = change) do
    version = state.version + 1
    BroadcastChannel.post_message(state.channel, {version, change})

    products =
      if kind == :deleted,
        do: Map.delete(state.products, product.id),
        else: Map.put(state.products, product.id, product)

    %{state | version: version, products: products}
  end
end
