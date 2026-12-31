defmodule Web.Test.Generators do
  @moduledoc false

  # Generators of StreamData for more than one test file.

  import StreamData

  @doc """
  Generates a map from pairs. The last of two pairs with the same key stays.

  Do not use `StreamData.map_of/3`: it raises an error when it gets the same key ten
  times in sequence. A key that is a text is often `""` at the start of a property,
  and ExUnit gives its seed to all properties: some seeds thus always fail.

  The options are the options of `StreamData.list_of/2`.
  """
  @spec map_from(StreamData.t(key), StreamData.t(value), keyword()) ::
          StreamData.t(%{key => value})
        when key: term(), value: term()
  def map_from(key, value, options), do: {key, value} |> list_of(options) |> map(&Map.new/1)
end
