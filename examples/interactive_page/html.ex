defmodule Shop.HTML do
  @moduledoc """
  An engine for EEx that escapes each value: a value cannot add a tag to the
  page. `{:safe, html}` is HTML that is already correct.

  Put a value only in text, or in an attribute with quotes.
  """

  @behaviour EEx.Engine

  @impl true
  defdelegate init(options), to: EEx.Engine

  @impl true
  defdelegate handle_begin(state), to: EEx.Engine

  @impl true
  defdelegate handle_text(state, meta, text), to: EEx.Engine

  @impl true
  def handle_end(state), do: {:safe, EEx.Engine.handle_end(state)}

  @impl true
  def handle_body(state), do: {:safe, EEx.Engine.handle_body(state)}

  @impl true
  def handle_expr(state, marker, expr) do
    expr = Macro.prewalk(expr, &EEx.Engine.handle_assign/1)
    expr = if marker == "=", do: quote(do: Shop.HTML.escape(unquote(expr))), else: expr
    EEx.Engine.handle_expr(state, marker, expr)
  end

  @doc "The HTML of a value, or of a list of values."
  def escape({:safe, html}), do: IO.iodata_to_binary(html)
  def escape(list) when is_list(list), do: Enum.map_join(list, &escape/1)

  def escape(value) do
    String.replace(to_string(value), ["&", "<", ">", "\"", "'"], fn <<char>> -> "&##{char};" end)
  end
end
