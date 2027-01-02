defmodule Web.XMLSerializer do
  @moduledoc """
  Writes a node as XML, as `XMLSerializer` of the HTML Standard.

      iex> document = Web.DOMParser.parse_from_string(Web.DOMParser.new(), "<p>a<br>b", "text/html")
      iex> body = Web.Document.body(document)
      iex> Web.XMLSerializer.serialize_to_string(Web.XMLSerializer.new(), body)
      ~s(<body xmlns="http://www.w3.org/1999/xhtml"><p>a<br />b</p></body>)

  `Web.Element.outer_html/1` gives the HTML of an element of an HTML document.
  """
  alias Web.Internal.DOM.Handle
  alias Web.Internal.XML.Serializer

  defstruct []

  @type t :: %__MODULE__{}

  @doc "Makes a serializer."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "The XML of a node, and of the nodes below it."
  @spec serialize_to_string(t(), Web.Node.t()) :: String.t()
  def serialize_to_string(%__MODULE__{}, node),
    do: node |> Handle.value(&Serializer.to_iodata/2) |> IO.iodata_to_binary()
end
