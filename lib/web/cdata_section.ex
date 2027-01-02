defmodule Web.CDATASection do
  @moduledoc """
  A part `<![CDATA[...]]>` of an XML document, as `CDATASection` of the DOM
  Standard. `Web.Node` has the functions for each node.
  """
  use Web.Internal.DOM.TextData

  @enforce_keys [:tree, :index]
  defstruct [:tree, :index]

  @typedoc "A CDATA section. The fields are private."
  @type t :: %__MODULE__{}
end
