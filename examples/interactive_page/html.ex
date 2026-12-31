defmodule Shop.HTML do
  @moduledoc """
  An engine for EEx that escapes each value: a value cannot add a tag to the
  page. Put a value only in text, or in an attribute with quotes.

  A template gives `{:safe, parts}`. The parts are texts, lists of parts, and the
  places of `Shop.Place`. `to_html/1` makes the HTML from the parts.
  """

  @behaviour EEx.Engine

  # The state has the code and the parts, each from the last to the first.
  @impl true
  def init(_options), do: {[], []}

  @impl true
  def handle_begin(_state), do: {[], []}

  @impl true
  def handle_text({code, parts}, _meta, text), do: {code, [text | parts]}

  @impl true
  def handle_expr({code, parts}, "=", expr) do
    part = Macro.var(:"part#{length(code)}", __MODULE__)
    expr = Macro.prewalk(expr, &EEx.Engine.handle_assign/1)
    {[quote(do: unquote(part) = Shop.HTML.parts(unquote(expr))) | code], [part | parts]}
  end

  def handle_expr({code, parts}, "", expr),
    do: {[Macro.prewalk(expr, &EEx.Engine.handle_assign/1) | code], parts}

  @impl true
  def handle_end(state), do: handle_body(state)

  @impl true
  def handle_body({code, parts}) do
    quote do
      unquote_splicing(Enum.reverse(code))
      {:safe, unquote(Enum.reverse(parts))}
    end
  end

  @doc "The parts of a value, or of a list of values. A text is escaped."
  def parts({:safe, parts}), do: parts
  def parts({kind, _name, _content} = place) when kind in [:place, :list], do: place
  def parts({:initial, _parts} = initial), do: initial
  def parts(list) when is_list(list), do: Enum.map(list, &parts/1)
  def parts(number) when is_integer(number), do: Integer.to_string(number)

  def parts(value) do
    String.replace(to_string(value), ["&", "<", ">", "\"", "'"], fn <<char>> -> "&##{char};" end)
  end

  @doc "The HTML of parts, with the markers of the places."
  def to_html({:safe, parts}), do: to_html(parts)
  def to_html({:initial, parts}), do: to_html(parts)

  def to_html({:place, name, content}),
    do: [~s(<?start name="#{name}">), to_html(content), "<?end>"]

  def to_html({:list, name, items}), do: to_html({:place, name, [items, last(name)]})
  def to_html(parts) when is_list(parts), do: Enum.map(parts, &to_html/1)
  def to_html(text), do: text

  @doc "The marker after the last item of a list."
  def last(name), do: ~s(<?marker name="#{name}-last">)
end
