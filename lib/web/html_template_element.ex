defmodule Web.HTMLTemplateElement do
  @moduledoc """
  The function of an element `<template>`, as `HTMLTemplateElement` of the HTML
  Standard. The element is a `Web.Element`.
  """
  alias Web.Internal.DOM

  @doc """
  The contents of the template. They are not children of the element: a selector
  does not find them in the document.

  ## Examples

      iex> parser = Web.DOMParser.new()
      iex> document = Web.DOMParser.parse_from_string(parser, "<template><td>a</template>", "text/html")
      iex> Web.Document.query_selector(document, "td")
      nil
      iex> content = document |> Web.Document.query_selector("template") |> Web.HTMLTemplateElement.content()
      iex> content |> Web.DocumentFragment.query_selector("td") |> Web.Element.outer_html()
      "<td>a</td>"
  """
  @spec content(Web.Element.t()) :: Web.DocumentFragment.t()
  def content(%Web.Element{tree: tree, index: index} = element) do
    case tree.contents do
      %{^index => content} -> DOM.node(content, 0)
      _ -> raise Web.TypeError, "#{inspect(element)} is not a template."
    end
  end
end
