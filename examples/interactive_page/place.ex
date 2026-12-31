defmodule Shop.Place do
  @moduledoc """
  The places of a page that can change, with the markers of the HTML Standard.

  The page has `place/2` and `list/2`. A change has `patch/2`, `patch_list/2`,
  `append/2`, and `remove/1`. The browser removes the markers of a place when it
  replaces the place. Thus each new content has its own markers.
  """

  import Shop.HTML, only: [escape: 1]

  @doc "A place with a name: `<?start name=\"stock-3\">5<?end>`."
  def place(name, value), do: {:safe, [~s(<?start name="#{name}">), escape(value), "<?end>"]}

  @doc "A place for a list, with a marker after its last item."
  def list(name, items), do: place(name, [items, last(name)])

  @doc "Replaces the content of a place."
  def patch(name, value), do: template(name, place(name, value))

  @doc "Replaces the items of a list."
  def patch_list(name, items), do: template(name, list(name, items))

  @doc "Adds an item after the last item of a list."
  def append(name, item), do: template("#{name}-last", [item, last(name)])

  @doc "Removes a place."
  def remove(name), do: template(name, "")

  defp template(name, value), do: ~s(<template for="#{name}">#{escape(value)}</template>)
  defp last(name), do: {:safe, ~s(<?marker name="#{name}-last">)}
end
