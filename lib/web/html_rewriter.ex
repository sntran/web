defmodule Web.HTMLRewriter do
  @moduledoc """
  Changes HTML while it goes through, as `HTMLRewriter` of Cloudflare Workers
  and Bun. The document does not stay in the memory.

      Web.HTMLRewriter.new()
      |> Web.HTMLRewriter.on("a[href]",
        element: fn element ->
          Web.HTMLRewriter.Element.set_attribute(element, "rel", "nofollow")
        end
      )
      |> Web.HTMLRewriter.transform(response)

  ## The handlers

  `on/3` has a CSS selector and the handlers of its elements:

    * `:element` gets a `Web.HTMLRewriter.Element`;
    * `:comments` gets each `Web.HTMLRewriter.Comment` in the element;
    * `:text` gets each `Web.HTMLRewriter.Text` in the element.

  `on_document/2` has the handlers of the whole document: `:doctype`,
  `:comments`, `:text` and `:end`, which gets a
  `Web.HTMLRewriter.DocumentEnd`.

  In JavaScript, a handler changes its argument. In Elixir, a handler returns
  the changed struct, or `:ok` for no change.

      iex> Web.HTMLRewriter.new()
      ...> |> Web.HTMLRewriter.on("b", element: &Web.HTMLRewriter.Element.tag_name(&1, "strong"))
      ...> |> Web.HTMLRewriter.transform(Web.Response.new("<p>A <b>word</b></p>"))
      ...> |> Web.Response.text()
      ...> |> Web.await()
      "<p>A <strong>word</strong></p>"

  ## Handlers that wait

  A handler can return a `Web.Promise` of its result, as an `async` handler
  of JavaScript:

      element: fn element ->
        Web.fetch("https://example.com/name")
        |> Web.Promise.then(&Web.HTMLRewriter.Element.set_inner_content(element, &1))
      end

  The bytes before the element go to the reader, and then the rewriter waits.
  The next handler runs after the promise settles. A handler can also wait and
  return its result with no promise. Then the bytes before the element can go
  to the reader after the handler only.

  All handlers of a response run in one process, in the sequence of the
  document. Thus they can keep a state in the dictionary of that process.

  ## The selectors

  A start tag must be enough to know if an element matches. The selectors are
  `*`, `a`, `#id`, `.class`, `[name]`, `[name="value" i]` with each operator,
  `:first-child`, `:nth-child()`, `:first-of-type`, `:nth-of-type()`, `:not()`
  with no combinator, `a b`, `a > b`, and `a, b`. A selector compares the value
  of an attribute: `[href="?a&b"]` finds `href="?a&amp;b"`.

  ## The HTML Standard

  The tokenizer is that of the HTML Standard, and also the rules for SVG,
  MathML, and the elements with text only. There is no DOM, thus the rewriter
  sees the tags of the document: it does not add a missing `<tbody>`, and a
  `<p>` with no end tag is open up to the end of its parent.

    * `<noscript>` has text only, as in a browser with JavaScript.
    * The value of an attribute is as in the DOM: `&amp;` in the document is `&`
      in the value, and a new value is escaped. An attribute with no change
      keeps its bytes.
    * A text has its bytes as in the document: `&amp;` stays `&amp;`.
    * In a page with `<frameset>`, a tag such as `<style>` is an error. Its
      meaning depends on the DOM.
    * The document is UTF-8. Other bytes go through as they are, but a text
      handler gets U+FFFD in the place of a byte that is not UTF-8.
  """
  alias Web.Internal.Bytes
  alias Web.Internal.HTMLRewriter, as: Engine
  alias Web.TransformStreamDefaultController, as: Controller

  defstruct rules: []

  @type t :: %__MODULE__{}
  @type handlers :: keyword((struct() -> term())) | %{atom() => (struct() -> term())}

  @doc "Makes a rewriter with no handler."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Adds the handlers for the elements that a CSS selector finds."
  @spec on(t(), String.t(), handlers()) :: t()
  def on(rewriter, selector, handlers) when is_binary(selector),
    do: add(rewriter, selector, handlers, [:element, :comments, :text])

  @doc "Adds the handlers for the document."
  @spec on_document(t(), handlers()) :: t()
  def on_document(rewriter, handlers),
    do: add(rewriter, nil, handlers, [:doctype, :comments, :text, :end])

  defp add(rewriter, selector, handlers, keys) do
    handlers = Map.new(handlers)

    for {key, handler} <- handlers, key not in keys or not is_function(handler, 1) do
      raise Web.TypeError, "#{inspect(key)} is not a handler of this function."
    end

    %{rewriter | rules: [{selector, handlers} | rewriter.rules]}
  end

  @doc """
  Gives a response whose body is the changed body of `response`. A reader of
  the new body makes the handlers run. An error of a handler is an error of
  the new body.

  Raises `Web.TypeError` for a selector that is not correct.
  """
  @spec transform(t(), Web.Response.t()) :: Web.Response.t()
  def transform(%__MODULE__{rules: rules}, %Web.Response{} = response) do
    engine = rules |> Enum.reverse() |> Engine.new()

    if response.body do
      headers = Web.Headers.new(response.headers) |> Web.Headers.delete("content-length")
      stream = Web.TransformStream.new(transformer(engine))
      %{response | body: Web.ReadableStream.pipe_through(response.body, stream), headers: headers}
    else
      response
    end
  end

  # The two functions run in one process, which keeps the state.
  defp transformer(engine) do
    key = {__MODULE__, make_ref()}

    %{
      transform: fn chunk, controller ->
        bytes = Bytes.to_binary!(chunk, "HTMLRewriter")
        engine = Process.get(key, engine)
        Process.put(key, Engine.write(engine, bytes, &enqueue(controller, &1)))
      end,
      flush: fn controller ->
        engine = Process.delete(key) || engine
        Engine.finish(engine, &enqueue(controller, &1))
      end
    }
  end

  defp enqueue(controller, bytes), do: Controller.enqueue(controller, Bytes.chunk(bytes))
end
