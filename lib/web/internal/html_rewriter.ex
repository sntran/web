defmodule Web.Internal.HTMLRewriter do
  @moduledoc false
  # Runs the handlers of a `Web.HTMLRewriter` for the tokens of a document, and
  # makes the output.
  #
  # ## The open elements
  #
  # There is no DOM: the stack has the names of the start tags with no end tag
  # yet. An end tag closes the last element with its name, and each element
  # after it. The fields `ns`, `child`, `down`, `text`, `comments`, `index` and
  # `types` are about the last element of the stack. An element that changes
  # one of them keeps the values before it on the stack, and its end puts them
  # back. Most elements change none, and then only the name is on the stack.
  #
  # The accumulator of the tokenizer is `{stack, depth, state}`. In most
  # documents, most elements match no selector. While `quiet` is true, such an
  # element changes only the stack, and not the struct with all the fields.
  #
  # ## The selectors
  #
  # A selector with combinators is a row of steps. An element that passes a
  # step gives the next step to its children (`child`) or to all its
  # descendants (`down`). An element that passes the last step matches.
  #
  # ## The output
  #
  # `from` is the position in the document up to which `out` is complete. A
  # token with no change does not move it, so most bytes go to the output in
  # few large parts. `removed` is the count of the open elements whose content
  # goes away. The handlers also run in such an element.
  #
  # `text` and `comments` have the handlers that are active, in their sequence:
  # `{0, rule, handler}` of an element, and then `{1, number, handler}` of the
  # document.

  @behaviour Web.Internal.HTML.Tokenizer

  alias Web.HTMLRewriter.{Comment, Doctype, DocumentEnd, Element, EndTag, Text}
  alias Web.Internal.HTML.{Characters, Selector, Tokenizer}
  alias Web.Internal.HTMLContent
  alias Web.TypeError

  # The names of the open elements are also in a map when there are many of
  # them. Then an end tag with no start tag does not read the whole stack.
  @deep 32

  @enforce_keys [:rules]
  defstruct [
    # The rules of the rewriter, which do not change.
    :rules,
    emit: nil,
    out: [],
    from: 0,
    removed: 0,
    quiet: false,
    names: nil,
    ns: :html,
    child: [],
    down: [],
    text: [],
    comments: [],
    index: 0,
    types: %{},
    # If a text handler got a part of the open text, and the bytes of a
    # character that the end of that part cut.
    in_text: false,
    cut: "",
    frameset: false
  ]

  # steps      {compound, next} by number, where `next` is {:rule, rule},
  #            {:child, step} or {:down, step}
  # tags, any  the first steps of the selectors, by the tag name
  # nth        if a selector needs the place of an element
  # elements   the element handler of each rule, and so on
  # document   the handlers of the document
  defmodule Rules do
    @moduledoc false
    defstruct steps: {}, tags: %{}, any: [], nth: false, handlers: {}, document: %{}
  end

  # ---- The interface ----

  @doc "Makes a rewriter from rules `{selector | nil, handlers}`."
  def new(rules) do
    selectors = for {selector, handlers} <- rules, selector, do: {selector, handlers}
    documents = for {nil, handlers} <- rules, do: handlers
    {steps, first} = selectors |> Enum.with_index() |> Enum.reduce({[], []}, &steps/2)

    compounds = for {{_tag, tests}, _next} <- steps, do: tests

    rules = %Rules{
      steps: steps |> Enum.reverse() |> List.to_tuple(),
      any: for({:any, step} <- first, do: step) |> Enum.reverse(),
      tags:
        first
        |> Enum.reverse()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.drop([:any, :none]),
      nth: compounds |> List.flatten() |> nth?(),
      handlers: selectors |> Enum.map(&elem(&1, 1)) |> List.to_tuple(),
      document:
        Map.new([:doctype, :comments, :text, :end], fn kind ->
          {kind, for(%{^kind => handler} <- documents, do: handler)}
        end)
    }

    %{text: text, comments: comments} = rules.document
    state = %__MODULE__{rules: rules, text: numbered(text), comments: numbered(comments)}
    Tokenizer.new(__MODULE__, {[], 0, quiet(state)})
  end

  defp numbered(handlers), do: for({handler, n} <- Enum.with_index(handlers), do: {1, n, handler})

  @doc "Reads a chunk, and calls `emit` with each part of the output."
  def write(tokenizer, chunk, emit) do
    tokenizer = tokenizer |> with_emit(emit) |> Tokenizer.write(chunk)
    {stack, depth, state} = tokenizer.acc
    %{tokenizer | acc: {stack, depth, emit(state)}}
  end

  @doc "Reads the end of the document."
  def finish(tokenizer, emit) do
    {_stack, _depth, state} = tokenizer |> with_emit(emit) |> Tokenizer.finish()
    # All the bytes are in the output.
    state = end_text(state, nil, state.from)
    {token, state} = call(numbered(state.rules.document.end), %DocumentEnd{}, state)
    token.content.before |> Enum.reduce(state, &put/2) |> emit()
    :ok
  end

  defp with_emit(%{acc: {stack, depth, state}} = tokenizer, emit),
    do: %{tokenizer | acc: {stack, depth, %{state | emit: emit}}}

  # An element with no match changes only the stack when no open element has
  # steps for it, and no selector and no text handler is for each element.
  defp quiet(state) do
    %{rules: rules} = state

    quiet =
      state.ns == :html and state.child == [] and state.down == [] and state.text == [] and
        state.names == nil and rules.any == [] and not rules.nth and not state.frameset

    if quiet == state.quiet, do: state, else: %{state | quiet: quiet}
  end

  # ---- The steps of the selectors ----

  defp steps({{selector, _handlers}, rule}, acc) do
    for {compound, rest} <- Selector.parse(selector), reduce: acc do
      {steps, first} ->
        {[compound | compounds], combinators} = flat(compound, rest)
        number = length(steps)
        steps = add(steps, number, compound, compounds, combinators, rule)
        {steps, [{elem(compound, 0), number} | first]}
    end
  end

  defp flat(compound, rest),
    do: {[compound | Enum.map(rest, &elem(&1, 1))], Enum.map(rest, &elem(&1, 0))}

  defp add(steps, _number, compound, [], [], rule), do: [{compound, {:rule, rule}} | steps]

  defp add(steps, number, compound, [next | compounds], [combinator | combinators], rule) do
    kind = if combinator == :child, do: :child, else: :down
    add([{compound, {kind, number + 1}} | steps], number + 1, next, compounds, combinators, rule)
  end

  defp nth?(tests) do
    Enum.any?(tests, fn
      {:not, compounds} -> compounds |> Enum.flat_map(&elem(&1, 1)) |> nth?()
      test -> elem(test, 0) in [:nth_child, :nth_of_type]
    end)
  end

  # ---- A tag ----

  @impl Tokenizer
  def tag({:start_tag, at, _, length, _, _} = tag, source, {stack, depth, state} = acc) do
    name = source |> Tokenizer.slice(at + 1, length) |> Characters.name()

    if state.quiet and depth < @deep and not is_map_key(state.rules.tags, name) and
         name not in ["svg", "math", "frameset"] do
      if void?(name), do: {:html, acc}, else: {mode(name), {[name | stack], depth + 1, state}}
    else
      start_tag(tag, name, source, stack, depth, state)
    end
  end

  def tag({:end_tag, at, stop, length}, source, {stack, depth, state}) do
    name = source |> Tokenizer.slice(at + 2, length) |> Characters.name()

    case stack do
      [^name | rest] when state.quiet -> {:html, {rest, depth - 1, state}}
      _ -> end_tag(name, at, stop, source, stack, depth, state)
    end
  end

  # ---- A start tag ----

  defp start_tag({_, at, stop, length, attributes, closing}, name, source, stack, depth, state) do
    state = end_text(state, source, at)
    state = if state.rules.nth, do: count(state, name), else: state
    state = if name == "frameset", do: %{state | frameset: true}, else: state

    # `ns` is the namespace of the element, and `inner` the one of its content.
    {ns, inner, left} = enter(name, attributes, source, around(stack, state.ns))
    {stack, state} = if left, do: leave(stack, state), else: {stack, state}

    content = if ns == :html, do: not void?(name), else: not closing
    element = {at, stop, length, attributes, closing, ns, content}

    {rules, _child, _down} = found = match(name, attributes, ns, source, state)

    {work, state} =
      if rules == [], do: {nil, state}, else: element(Enum.sort(rules), element, source, state)

    acc =
      if content,
        do: push(stack, depth, state, name, inner, found, work),
        else: {stack, depth, quiet(state)}

    {mode(name, ns, elem(acc, 2)), acc}
  end

  # ---- An end tag ----

  defp end_tag(name, at, stop, source, stack, depth, state) do
    state = end_text(state, source, at)

    # These two end tags close each open element of SVG and MathML.
    {stack, state} =
      if state.ns != :html and name in ["p", "br"], do: leave(stack, state), else: {stack, state}

    {works, stack, depth, popped} = pop(stack, depth, state, name)

    state =
      if works == [] do
        popped
      else
        state = copy(state, source, at)
        removed = state.removed - Enum.count(works, & &1.empty)
        state = %{popped | out: state.out, from: state.from, removed: removed}
        end_tag(works, %EndTag{raw: Tokenizer.slice(source, at, stop - at)}, stop, state)
      end

    {if(state.ns == :html, do: :html, else: :foreign), {stack, depth, quiet(state)}}
  end

  defp end_tag(works, tag, stop, state) do
    {tag, state} =
      Enum.reduce(works, {tag, state}, fn work, {tag, state} ->
        tag = %{tag | name: work.name || tag.name, content: work.stop || tag.content}
        call(numbered(work.on_end_tag), tag, state)
      end)

    write_token(state, tag.content, EndTag.__bytes__(tag), stop)
  end

  # ---- The other tokens ----

  @impl Tokenizer
  def token({:text, _, _, _}, _source, {_, _, %{quiet: true}} = acc), do: acc
  def token(token, source, {stack, depth, state}), do: {stack, depth, read(token, source, state)}

  @impl Tokenizer
  def stop(stop, source, {stack, depth, state}), do: {stack, depth, copy(state, source, stop)}

  defp read({:text, _, _, _}, _source, %{text: []} = state), do: state

  defp read({:text, at, stop, _kind}, source, state) do
    bytes = Tokenizer.slice(source, at, stop - at)
    bytes = if state.cut == "", do: bytes, else: state.cut <> bytes
    {text, cut} = characters(bytes)
    handlers = if text == "", do: [], else: state.text
    before = if state.in_text, do: state, else: %{state | in_text: true}
    token = %Text{text: text}

    case call(handlers, token, before, source, at) do
      {^token, state} when cut == "" and before.cut == "" ->
        state

      {token, state} ->
        bytes = binary_part(bytes, 0, byte_size(bytes) - byte_size(cut))
        state = state |> copy(source, at) |> write_token(token.content, bytes, stop)
        %{state | cut: cut}
    end
  end

  defp read({:comment, at, stop, from, to}, source, state) do
    state = end_text(state, source, at)
    comment(Tokenizer.slice(source, from, to - from), at, stop, source, state)
  end

  defp read({:doctype, at, _stop, name, public, system, _quirks}, source, state) do
    state = end_text(state, source, at)
    part = fn part -> part && source |> Tokenizer.slice(elem(part, 0), elem(part, 1)) end

    doctype = %Doctype{
      name: part.(name) && Characters.name(part.(name)),
      public_id: part.(public),
      system_id: part.(system)
    }

    {_doctype, state} = call(numbered(state.rules.document.doctype), doctype, state, source, at)
    state
  end

  # A handler gets no processing instruction: the API has no name for it.
  defp read({:processing_instruction, at, _, _, _, _}, source, state),
    do: end_text(state, source, at)

  defp read({:markup, at, _stop}, source, state), do: end_text(state, source, at)

  # ---- A text ----
  #
  # A chunk can end in a character. Its bytes wait in `cut` for the next part,
  # also for the output.

  # The last part of a text is empty, as in Cloudflare Workers.
  defp end_text(%{in_text: false} = state, _source, _at), do: state

  defp end_text(%{cut: cut} = state, source, at) do
    token = %Text{text: if(cut == "", do: "", else: "\u{FFFD}"), last: true}

    case call(state.text, token, %{state | in_text: false, cut: ""}, source, at) do
      {^token, state} when cut == "" ->
        state

      {token, state} ->
        # A text with no change keeps its bytes, also bytes that are not UTF-8.
        state |> copy(source, at) |> write_token(token.content, cut, at)
    end
  end

  # A text for the handlers is UTF-8. The second part has the bytes of a
  # character whose end did not come yet.
  defp characters(bytes) do
    case :unicode.characters_to_binary(bytes) do
      text when is_binary(text) -> {text, ""}
      {:incomplete, text, cut} -> {text, cut}
      {:error, _text, _rest} -> replace(bytes, "")
    end
  end

  defp replace(<<c::utf8, rest::binary>>, acc), do: replace(rest, <<acc::binary, c::utf8>>)
  defp replace(<<>>, acc), do: {acc, ""}

  defp replace(bytes, acc) do
    case :unicode.characters_to_binary(bytes) do
      {:incomplete, _, cut} -> {acc, cut}
      _ -> replace(binary_part(bytes, 1, byte_size(bytes) - 1), acc <> "\u{FFFD}")
    end
  end

  # ---- A comment ----

  defp comment(_text, _at, _stop, _source, %{comments: []} = state), do: state

  defp comment(text, at, stop, source, state) do
    {text, cut} = characters(text)
    text = if cut == "", do: text, else: text <> "\u{FFFD}"
    comment = %Comment{raw: Tokenizer.slice(source, at, stop - at), text: text}

    case call(state.comments, comment, state, source, at) do
      {^comment, state} ->
        state

      {comment, state} ->
        state
        |> copy(source, at)
        |> write_token(comment.content, Comment.__bytes__(comment), stop)
    end
  end

  # ---- An element that matches ----

  # Runs the handlers. Returns what the end tag needs, or `nil`.
  defp element(rules, {at, stop, length, attributes, closing, ns, content}, source, state) do
    element = %Element{
      raw: Tokenizer.slice(source, at, stop - at),
      name_length: length,
      source: {attributes, at},
      namespace: ns,
      content: content,
      self_closing: closing,
      start: %HTMLContent{removed: state.removed > 0}
    }

    handlers =
      for rule <- rules,
          %{element: handler} <- [elem(state.rules.handlers, rule)],
          do: {0, rule, handler}

    case call(handlers, element, state, source, at) do
      {^element, state} ->
        {nil, state}

      {element, state} ->
        state =
          state
          |> copy(source, at)
          |> write_token(element.start, Element.__bytes__(element), stop)

        {work(element), state}
    end
  end

  defp work(%{content: false}), do: nil
  defp work(%{stop: nil, name: nil, on_end_tag: [], empty: false}), do: nil
  defp work(element), do: Map.take(element, [:stop, :name, :on_end_tag, :empty])

  # ---- The match of the selectors ----

  # Returns the rules that match, and the steps for the children and for the
  # descendants.
  defp match(name, attributes, ns, source, state) do
    %{rules: rules, child: child, down: down} = state

    steps =
      case rules.tags do
        %{^name => steps} -> steps ++ rules.any
        _ -> rules.any
      end

    if steps == [] and child == [] and down == [] do
      {[], [], []}
    else
      element = {&value(attributes, &1, source), ns == :html, state.index, types(state, name)}

      {[], [], []}
      |> pass(steps, name, element, rules.steps)
      |> pass(child, name, element, rules.steps)
      |> pass(down, name, element, rules.steps)
    end
  end

  defp types(%{types: types}, name) do
    case types do
      %{^name => count} -> count
      _ -> 0
    end
  end

  defp pass(found, [], _name, _element, _steps), do: found

  defp pass(found, [number | rest], name, element, steps) do
    {{tag, tests}, next} = elem(steps, number)

    found =
      if (tag == :any or tag == name) and Selector.tests?(tests, name, element),
        do: found(found, next),
        else: found

    pass(found, rest, name, element, steps)
  end

  defp found({rules, child, down}, {:rule, rule}), do: {add_new(rules, rule), child, down}
  defp found({rules, child, down}, {:child, step}), do: {rules, add_new(child, step), down}
  defp found({rules, child, down}, {:down, step}), do: {rules, child, add_new(down, step)}

  defp add_new(list, item), do: if(item in list, do: list, else: [item | list])

  # The value of an attribute: `""` for an attribute with no value, and `nil`
  # for no attribute. `name` is in lower case.
  defp value([{at, length, from, size} | rest], name, source) do
    if length == byte_size(name) and same?(Tokenizer.slice(source, at, length), name) do
      if from,
        do: source |> Tokenizer.slice(from, size) |> Characters.text(:attribute),
        else: ""
    else
      value(rest, name, source)
    end
  end

  defp value([], _name, _source), do: nil

  defp same?(name, name), do: true
  defp same?(<<c, rest::binary>>, <<l, left::binary>>) when c == l, do: same?(rest, left)

  defp same?(<<c, rest::binary>>, <<l, left::binary>>) when c in ?A..?Z and c + 32 == l,
    do: same?(rest, left)

  defp same?(_, _), do: false

  # ---- The stack ----

  defp count(state, name),
    do: %{state | index: state.index + 1, types: Map.update(state.types, name, 1, &(&1 + 1))}

  # Puts an element on the stack. `found` is the result of `match/5`.

  # An element with a name of a selector, whose tests did not pass.
  defp push(stack, depth, %{quiet: true} = state, name, :html, {[], [], []}, nil)
       when depth < @deep,
       do: {[name | stack], depth + 1, state}

  defp push(stack, depth, state, name, inner, {rules, child, down}, work) do
    inside = %{
      state
      | names: open(state.names, stack, depth, name),
        ns: inner,
        child: child,
        down: Enum.reduce(down, state.down, &add_new(&2, &1)),
        text: active(state.text, rules, :text, state),
        comments: active(state.comments, rules, :comments, state)
    }

    if work == nil and not state.rules.nth and inside == %{state | names: inside.names} do
      {[name | stack], depth + 1, quiet(inside)}
    else
      before =
        {state.ns, state.child, state.down, state.text, state.comments, state.index, state.types}

      removed = if work && work.empty, do: state.removed + 1, else: state.removed
      inside = %{inside | index: 0, types: %{}, removed: removed}
      {[{name, before, work} | stack], depth + 1, quiet(inside)}
    end
  end

  # Adds the handlers of this kind of the rules that match.
  defp active(active, [], _kind, _state), do: active

  defp active(active, rules, kind, state) do
    new =
      for rule <- rules,
          %{^kind => handler} <- [elem(state.rules.handlers, rule)],
          do: {0, rule, handler}

    :ordsets.union(Enum.sort(new), active)
  end

  # The map of the names of the open elements, or `nil` when they are few.
  defp open(nil, _stack, depth, _name) when depth < @deep, do: nil
  defp open(nil, stack, _depth, name), do: Enum.frequencies([name | Enum.map(stack, &name_of/1)])
  defp open(names, _stack, _depth, name), do: Map.update(names, name, 1, &(&1 + 1))

  # The map goes away at a smaller depth than the one that makes it: pairs of
  # tags at the limit then do not make it again and again.
  defp closed(nil, _depth, _name), do: nil
  defp closed(_names, depth, _name) when depth < div(@deep, 2), do: nil

  defp closed(names, _depth, name) do
    case names do
      %{^name => 1} -> Map.delete(names, name)
      %{^name => count} -> %{names | name => count - 1}
    end
  end

  defp name_of({name, _before, _work}), do: name
  defp name_of(name), do: name

  # Closes an element, and the elements in it. Returns what their end needs,
  # the last element first, and the stack, its depth and the state.
  defp pop(stack, depth, state, name) do
    open =
      if state.names,
        do: is_map_key(state.names, name),
        else: Enum.any?(stack, &(name_of(&1) == name))

    if open, do: pop(stack, depth, state, name, []), else: {[], stack, depth, state}
  end

  defp pop([item | stack], depth, state, name, works) do
    names = closed(state.names, depth, name_of(item))

    {state, works} =
      case item do
        {_name, {ns, child, down, text, comments, index, types}, work} ->
          state = %{
            state
            | names: names,
              ns: ns,
              child: child,
              down: down,
              text: text,
              comments: comments,
              index: index,
              types: types
          }

          {state, if(work, do: [work | works], else: works)}

        _name when names == nil and state.names == nil ->
          {state, works}

        _name ->
          {%{state | names: names}, works}
      end

    if name_of(item) == name,
      do: {Enum.reverse(works), stack, depth - 1, state},
      else: pop(stack, depth - 1, state, name, works)
  end

  # ---- SVG and MathML ----
  #
  # In SVG and MathML, `<style>` and `<title>` have elements, and there are
  # CDATA sections (sections 13.2.6 and 13.2.6.5 of the HTML Standard).

  @breakout ~w(b big blockquote body br center code dd div dl dt em embed h1 h2 h3 h4 h5 h6
    head hr i img li listing menu meta nobr ol p pre ruby s small span strong strike sub sup
    table tt u ul var)

  # Returns the namespace of the element, the namespace of its content, and
  # if the element closes the open elements of SVG and MathML. `ns` is the
  # namespace around the element.
  defp enter("svg", _attributes, _source, :html), do: {:svg, :svg, false}
  defp enter("math", _attributes, _source, :html), do: {:math, :math, false}
  defp enter(_name, _attributes, _source, :html), do: {:html, :html, false}

  # `<svg>` in MathML is an element of MathML, but not in `<annotation-xml>`.
  defp enter("svg", _attributes, _source, :annotation), do: {:svg, :svg, false}
  defp enter(name, attributes, source, :annotation), do: enter(name, attributes, source, :math)

  defp enter(name, attributes, source, ns) do
    cond do
      name in @breakout or (name == "font" and font?(attributes, source)) -> {:html, :html, true}
      html_content?(ns, name, attributes, source) -> {ns, :html, false}
      true -> {ns, ns, false}
    end
  end

  defp around([top | _], :math),
    do: if(name_of(top) == "annotation-xml", do: :annotation, else: :math)

  defp around(_stack, ns), do: ns

  defp font?(attributes, source),
    do: Enum.any?(~w(color face size), &value(attributes, &1, source))

  # The "integration points": elements of SVG and MathML with HTML content.
  defp html_content?(:svg, name, _, _), do: name in ~w(foreignobject desc title)
  defp html_content?(:math, name, _, _) when name in ~w(mi mo mn ms mtext), do: true

  defp html_content?(:math, "annotation-xml", attributes, source) do
    encoding = value(attributes, "encoding", source) || ""
    String.downcase(encoding, :ascii) in ["text/html", "application/xhtml+xml"]
  end

  defp html_content?(_ns, _name, _attributes, _source), do: false

  # An HTML element in SVG closes all the elements of SVG. Their end tags can
  # come later, and then the namespace stays as it is.
  defp leave(stack, state), do: {leave_stack(stack), %{state | ns: :html}}

  defp leave_stack([{name, before, work} | rest]) do
    case elem(before, 0) do
      :html -> [{name, before, work} | rest]
      _ns -> [{name, put_elem(before, 0, :html), work} | leave_stack(rest)]
    end
  end

  defp leave_stack([name | rest]), do: [name | leave_stack(rest)]

  # ---- The mode of the tokenizer ----

  for name <- ~w(area base basefont bgsound br col embed hr img input keygen link meta param
        source track wbr),
      do: defp(void?(unquote(name)), do: true)

  defp void?(_name), do: false

  # How the tokenizer reads the part after a start tag.
  defp mode(_name, _ns, %{ns: ns}) when ns != :html, do: :foreign

  # The content of `<title>` in SVG is HTML, and not text.
  defp mode(_name, ns, _state) when ns != :html, do: :html
  defp mode(name, _ns, state), do: name |> mode() |> allowed(name, state)

  # A page with frames ignores these tags, so it is not clear if the part
  # after the tag is text. To stop is safer than to read it in a wrong way.
  defp allowed(mode, name, %{frameset: true}) when mode != :html and name != "noframes" do
    raise TypeError,
          "Parser error: <#{name}> is ambiguous in a page with <frameset>: it is not clear if " <>
            "the part after the tag is text."
  end

  defp allowed(mode, _name, _state), do: mode

  defp mode("script"), do: {:script, "script"}
  defp mode("title"), do: {:rcdata, "title"}
  defp mode("textarea"), do: {:rcdata, "textarea"}
  defp mode("plaintext"), do: :plaintext

  # `noscript` has elements only for a browser with no JavaScript.
  for name <- ~w(style xmp iframe noembed noframes noscript),
      do: defp(mode(unquote(name)), do: {:rawtext, unquote(name)})

  defp mode(_name), do: :html

  # ---- The handlers ----

  # Runs the handlers of a token at the position `at`.
  defp call([], token, state, _source, _at), do: {token, state}

  defp call([{_, _, handler} | rest], token, state, source, at) do
    case handler.(token) do
      %Web.Promise{} = promise ->
        # The bytes before the token do not wait for the promise.
        state = state |> copy(source, at) |> emit()
        call(rest, result(Web.Promise.await(promise), token), state, source, at)

      result ->
        call(rest, result(result, token), state, source, at)
    end
  end

  # Runs the handlers of a token when `out` has all the bytes before it.
  defp call([], token, state), do: {token, state}

  defp call([{_, _, handler} | rest], token, state) do
    case handler.(token) do
      %Web.Promise{} = promise ->
        call(rest, result(Web.Promise.await(promise), token), emit(state))

      result ->
        call(rest, result(result, token), state)
    end
  end

  defp result(%{__struct__: module} = token, %{__struct__: module}), do: token
  defp result(:ok, token), do: token

  defp result(other, %module{}) do
    raise TypeError,
          "A handler must return the #{inspect(module)}, :ok, or a promise of one of them. " <>
            "It returned #{inspect(other)}."
  end

  # ---- The output ----

  # Copies the document up to the position `at`.
  defp copy(%{from: at} = state, _source, at), do: state
  defp copy(%{removed: removed} = state, _source, at) when removed > 0, do: %{state | from: at}

  defp copy(%{from: from} = state, source, at),
    do: %{state | from: at, out: [state.out | Tokenizer.slice(source, from, at - from)]}

  # Writes a token that a handler changed, in the place of its bytes.
  defp write_token(%{removed: removed} = state, _content, _bytes, stop) when removed > 0,
    do: %{state | from: stop}

  defp write_token(state, content, bytes, stop) do
    state = content |> HTMLContent.pieces(bytes) |> Enum.reduce(state, &put/2)
    %{state | from: stop}
  end

  defp put({:stream, stream, html?}, state) do
    state = emit(state)
    Enum.each(stream, &state.emit.(HTMLContent.chunk(&1, html?)))
    state
  end

  defp put(bytes, state), do: %{state | out: [state.out | bytes]}

  defp emit(%{out: []} = state), do: state

  defp emit(state) do
    bytes = IO.iodata_to_binary(state.out)
    if bytes != "", do: state.emit.(bytes)
    %{state | out: []}
  end
end
