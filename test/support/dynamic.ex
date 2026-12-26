defmodule Web.Test.Dynamic do
  @moduledoc false

  # Some tests give a value of a wrong type to a function, or make a call
  # that always raises, to test the error. From Elixir 1.21, the type
  # checker finds many of these calls and writes a warning. The warning
  # stops `mix test --warnings-as-errors`. The type checker does not know
  # the type of the value that `dynamic/1` returns: thus the call gives no
  # warning.

  @doc """
  Returns `value`. For the type checker, the type of the result is
  `dynamic()`.
  """
  @spec dynamic(term()) :: term()
  def dynamic(value), do: value
end
