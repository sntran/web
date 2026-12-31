defmodule Shop.Place do
  @moduledoc """
  The places of a page that can change, and the changes between two versions of a
  page.

  A template has `place/2`, `list/2`, and `initial/1`. `changes/2` compares each
  place with its last content, and gives a `<template for>` for each place that is
  different.
  """

  import Shop.HTML, only: [parts: 1, to_html: 1, last: 1]

  @doc "A place with a name: `<?start name=\"stock-3\">5<?end>`."
  def place(name, value), do: {:place, parts(name), parts(value)}

  @doc "A list. Each item is a place. The names of a page are different from each other."
  def list(name, items),
    do: {:list, parts(name), Enum.map(items, fn {:place, _name, _content} = item -> item end)}

  @doc """
  A value that the user changes in the browser, such as the `value` of an input.
  A different value does not change the page.
  """
  def initial(value), do: {:initial, parts(value)}

  @doc "The HTML that replaces one place, as iodata."
  def patch({_kind, name, _content} = place), do: template(name, to_html(place))

  @doc "The HTML that changes the page from `old` to `new`, as iodata."
  def changes({:place, name, _old} = old, {:place, name, _new} = new), do: compare(old, new)

  @doc """
  The HTML for a page that the browser has already, with its version. The server
  does not know the content of that page: for a different version, it sends all the
  places again.
  """
  def changes_since(version, {:place, _name, content} = page) do
    [shape, _hash] = String.split(version(page), ".")

    cond do
      version == version(page) -> []
      String.starts_with?(version, shape <> ".") -> content |> places() |> Enum.map(&patch/1)
      true -> patch(page)
    end
  end

  @doc "The version of a page: a hash of its text with no places in it, and a hash of all."
  def version({:place, _name, content}), do: "#{hash(shape(content))}.#{hash(content)}"

  # The result is the HTML of the changes, or `:different` when a text that is not
  # in a smaller place is different: the place around it then changes.
  defp compare({:place, name, old}, {:place, name, new} = place) do
    with :different <- compare(old, new), do: patch(place)
  end

  # When the items that stay have a new sequence, or no item stays, the list
  # changes as one place.
  defp compare({:list, name, old}, {:list, name, new} = list) do
    removed = names(old) -- names(new)
    stay = names(old) -- removed

    if stay == names(new) -- (names(new) -- stay) and (stay != [] or old == []),
      do: [Enum.map(removed, &template(&1, "")), items(name, old, new)],
      else: patch(list)
  end

  defp compare({:initial, _old}, {:initial, _new}), do: []

  defp compare([old | olds], [new | news]) do
    with html when html != :different <- compare(old, new),
         more when more != :different <- compare(olds, news),
         do: [html | more]
  end

  defp compare(same, same), do: []
  defp compare(_old, _new), do: :different

  # A new item goes in front of the next item that stays: the two replace that
  # item. After the last one, the list has a marker.
  defp items(list, old, new) do
    old = Map.new(old, fn {:place, name, _content} = item -> {name, item} end)

    {html, added} =
      Enum.reduce(new, {[], []}, fn {:place, name, _content} = item, {html, added} ->
        case old do
          %{^name => same} when added == [] -> {[html, compare(same, item)], []}
          %{^name => _same} -> {[html, template(name, to_html([added, item]))], []}
          %{} -> {html, [added, item]}
        end
      end)

    if added == [],
      do: html,
      else: [html, template("#{list}-last", [to_html(added), last(list)])]
  end

  defp names(items), do: Enum.map(items, fn {:place, name, _content} -> name end)

  defp places({kind, _name, _content} = place) when kind in [:place, :list], do: [place]
  defp places(parts) when is_list(parts), do: Enum.flat_map(parts, &places/1)
  defp places(_text), do: []

  defp shape({kind, name, _content}) when kind in [:place, :list], do: name
  defp shape({:initial, _parts}), do: ""
  defp shape(parts) when is_list(parts), do: Enum.map(parts, &shape/1)
  defp shape(text), do: text

  defp template(name, html), do: [~s(<template for="#{name}">), html, "</template>"]

  defp hash(term), do: :erlang.phash2(term, 4_294_967_296)
end
