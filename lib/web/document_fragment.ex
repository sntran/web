defmodule Web.DocumentFragment do
  @moduledoc """
  Nodes with no document, as `DocumentFragment` of the DOM Standard. The contents
  of a `<template>` are a fragment: see `Web.HTMLTemplateElement`.

  `Web.Node` has the functions for each node.
  """
  use Web.Internal.DOM.ParentNode

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A fragment. The fields are private."
  @type t :: %__MODULE__{}

  @doc """
  Makes an empty fragment with no document.

      iex> fragment = Web.DocumentFragment.new() |> Web.DocumentFragment.append(["a", Web.Text.new("b")])
      iex> Web.Node.text_content(fragment)
      "ab"
  """
  @spec new() :: t()
  def new, do: Handle.make(nil, {:fragment, []})

  @doc "The first element with this `id`, or `nil`."
  @spec get_element_by_id(t(), String.t()) :: Web.Element.t() | nil
  def get_element_by_id(%__MODULE__{} = fragment, id),
    do: Handle.one(fragment, &DOM.by_id/3, [id])
end
