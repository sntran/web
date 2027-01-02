defmodule Web.Internal.HTML.Tokenizer do
  @moduledoc false
  # The tokenizer of the HTML Standard, section 13.2.5 "Tokenization", of
  # January 2027. Each function has the name of its state.
  #
  # ## Tokens
  #
  # A token has positions only: byte offsets from the start of the input. Each
  # name, value and text is one part of the input with no gap, so the
  # tokenizer copies nothing. `Web.Internal.HTML.Characters` makes the text of
  # a part. `start` and `stop` are the borders of the whole token.
  #
  #     {:text, start, stop, kind}
  #     {:start_tag, start, stop, name_length, attributes, self_closing?}
  #     {:end_tag, start, stop, name_length}
  #     {:comment, start, stop, text_start, text_stop}
  #     {:processing_instruction, start, stop, target_length, data_start, data_stop}
  #     {:doctype, start, stop, name, public_id, system_id, force_quirks?}
  #     {:markup, start, stop}
  #
  # An attribute is `{name_start, name_length, value_start, value_length}`. The
  # start of a value is `nil` when the tag has no value. An attribute can come
  # two times: a parser of the DOM uses the first one. The three parts of a
  # DOCTYPE are `{start, length}` or `nil`.
  #
  # `:markup` is a part that the Standard drops: `</>`, a tag that the end of
  # the input cuts, and the borders of a CDATA section. Thus the tokens cover
  # each byte of the input, and a rewriter can copy them.
  #
  # The kind of a text tells how to read it:
  #
  #   * `:data`: with character references;
  #   * `:rcdata`: as `:data`, and U+0000 is U+FFFD;
  #   * `:rawtext`: no character references, and U+0000 is U+FFFD;
  #   * `:cdata`: as it is.
  #
  # ## The handler
  #
  # The handler is a module with three functions. `token/3` gets a token, the
  # source and the accumulator, and returns the accumulator. `tag/3` gets a
  # start tag or an end tag, and returns `{mode, accumulator}`: the tree
  # construction stage tells how the next part is read.
  #
  #   * `:html`: normal content;
  #   * `:foreign`: normal content, where `<![CDATA[` starts a CDATA section;
  #   * `{:rcdata | :rawtext | :script, name}`: text up to the end tag `name`,
  #     in lower case;
  #   * `:plaintext`: text up to the end of the input.
  #
  # `stop/3` gets the end of the last token of a chunk, if the chunk ended one
  # or more tokens. After it, the bytes of these tokens are gone.
  #
  # The source is `{bytes, offset}`: the bytes that the tokenizer has, and the
  # position of the first one. `slice/3` gives a part of it.
  #
  # ## Chunks
  #
  # At the end of a chunk, a state returns its name and its arguments, and the
  # next chunk continues there. No byte is read two times. The text before the
  # end of a chunk goes to the handler at once, so one text can have more than
  # one token.
  #
  # ## Parse errors
  #
  # The tokenizer does not report the parse errors of the Standard. Thus the
  # states that only report an error have no function, such as the four states
  # "comment less-than sign ...", and states that are equal without their
  # errors share one function.

  @type source :: {binary(), non_neg_integer()}
  @type mode ::
          :html | :foreign | :plaintext | {:rcdata | :rawtext | :script, String.t()}

  @callback token(token :: tuple(), source(), acc) :: acc when acc: term()
  @callback stop(stop :: non_neg_integer(), source(), acc) :: acc when acc: term()
  @callback tag(token :: tuple(), source(), acc) :: {mode(), acc} when acc: term()

  # position  the next byte that a state reads
  # parts     the chunks of the open token, the last one first
  # offset    the position of the first byte of `parts`
  # unread    the end of the last chunk, for a state that waits for a word
  @enforce_keys [:handler, :acc, :state]
  defstruct [
    :handler,
    :acc,
    :state,
    position: 0,
    parts: [],
    offset: 0,
    unread: "",
    cdata: false
  ]

  @type t :: %__MODULE__{}

  defguardp space?(c) when c in [?\t, ?\n, ?\f, ?\r, ?\s]
  defguardp alpha?(c) when c in ?a..?z or c in ?A..?Z
  # `l` is the lower case of the ASCII letter `c`, or `c`.
  defguardp same?(c, l) when c == l or (c in ?A..?Z and c + 32 == l)

  @doc "Makes a tokenizer. The mode is the mode of the first byte."
  @spec new(module(), acc :: term(), mode()) :: t()
  def new(handler, acc, mode \\ :html) do
    {state, cdata} = start(mode, 0)
    %__MODULE__{handler: handler, acc: acc, state: state, cdata: cdata}
  end

  @doc "Reads a chunk. Calls the handler with each complete token."
  @spec write(t(), binary()) :: t()
  def write(t, ""), do: t

  def write(t, chunk) do
    {state, args} = t.state
    rest = if t.unread == "", do: chunk, else: t.unread <> chunk
    t = %{t | parts: [chunk | t.parts]}

    {state, args, position, keep, {handler, acc, source, cdata}} =
      resume(state, args, rest, t.position, context(t))

    acc = if elem(source, 0) == :parts, do: acc, else: handler.stop(keep, source, acc)
    unread = t.position + byte_size(rest) - position

    %__MODULE__{
      handler: handler,
      acc: acc,
      state: {state, args},
      position: position,
      parts: open(source, keep),
      offset: keep,
      unread: binary_part(rest, byte_size(rest), -unread),
      cdata: cdata
    }
  end

  # The bytes of the open token. The tokens cover each byte, so with no token
  # in this chunk, all the parts stay as they are.
  defp open({:parts, parts, _offset}, _keep), do: parts

  defp open({bytes, offset}, keep) do
    case byte_size(bytes) - (keep - offset) do
      0 -> []
      size -> [binary_part(bytes, byte_size(bytes), -size)]
    end
  end

  @doc "Reads the end of the input, and returns the accumulator."
  @spec finish(t()) :: acc :: term()
  def finish(t) do
    {state, args} = t.state
    # A state that waits for a word did not read the bytes of `unread`.
    stop = t.position + byte_size(t.unread)

    case eof(state, args, stop, context(t)) do
      {_handler, acc, {:parts, _, _}, _cdata} -> acc
      {handler, acc, source, _cdata} -> handler.stop(stop, source, acc)
    end
  end

  @doc "The bytes of a part of the input."
  @spec slice(source(), non_neg_integer(), non_neg_integer()) :: binary()
  def slice({bytes, offset}, start, length), do: binary_part(bytes, start - offset, length)

  # The context: {handler, accumulator, source, cdata?}. Only a token changes
  # it, so a state gives it on as it is.
  defp context(%{parts: [part]} = t), do: {t.handler, t.acc, {part, t.offset}, t.cdata}
  defp context(t), do: {t.handler, t.acc, {:parts, t.parts, t.offset}, t.cdata}

  # Joins the chunks of a token one time, when the token is complete. To join
  # them for each chunk costs quadratic time for a long token.
  defp joined({handler, acc, {:parts, parts, offset}, cdata}),
    do: {handler, acc, {parts |> Enum.reverse() |> IO.iodata_to_binary(), offset}, cdata}

  defp joined(x), do: x

  # Gives a token that is not a tag to the handler.
  defp emit(token, x) do
    {handler, acc, source, cdata} = joined(x)
    {handler, handler.token(token, source, acc), source, cdata}
  end

  # Gives the text from `t` to `pos` to the handler.
  defp text(pos, pos, _kind, x), do: x
  defp text(t, pos, kind, x), do: emit({:text, t, pos, kind}, x)

  # The end of a chunk in a text, or after a part that can start a tag. The
  # text up to `s` is complete.
  defp more(state, args, pos, s, x), do: {state, args, pos, s, x}

  # ---- The start of a mode ----

  defp start(:html, pos), do: {{:data, [pos]}, false}
  defp start(:foreign, pos), do: {{:data, [pos]}, true}
  defp start(:plaintext, pos), do: {{:plaintext, [pos]}, false}
  defp start({:rcdata, name}, pos), do: {{:raw, [pos, name, :rcdata]}, false}
  defp start({:rawtext, name}, pos), do: {{:raw, [pos, name, :rawtext]}, false}
  defp start({:script, name}, pos), do: {{:script, [pos, name]}, false}

  # Gives a tag to the handler, and continues in the mode of its answer.
  defp tag(token, rest, pos, x) do
    {handler, acc, source, _cdata} = joined(x)

    case handler.tag(token, source, acc) do
      {:html, acc} -> data(rest, pos, pos, {handler, acc, source, false})
      {:foreign, acc} -> data(rest, pos, pos, {handler, acc, source, true})
      {mode, acc} -> mode(mode, rest, pos, {handler, acc, source, false})
    end
  end

  defp mode({:rcdata, name}, rest, pos, x), do: raw(rest, pos, pos, name, :rcdata, x)
  defp mode({:rawtext, name}, rest, pos, x), do: raw(rest, pos, pos, name, :rawtext, x)
  defp mode({:script, name}, rest, pos, x), do: script(rest, pos, pos, name, x)
  defp mode(:plaintext, rest, pos, x), do: plaintext(rest, pos, pos, x)

  # ---- 13.2.5.1 Data state ----
  #
  # `t` is the start of the text that the handler did not get.

  # Most texts are longer than four bytes.
  defp data(<<a, b, c, d, rest::binary>>, pos, t, x)
       when a != ?< and b != ?< and c != ?< and d != ?<,
       do: data(rest, pos + 4, t, x)

  defp data(<<?<, rest::binary>>, pos, t, x), do: tag_open(rest, pos + 1, t, pos, x)
  defp data(<<_, rest::binary>>, pos, t, x), do: data(rest, pos + 1, t, x)
  defp data(<<>>, pos, t, x), do: more(:data, [pos], pos, pos, text(t, pos, :data, x))

  # ---- 13.2.5.2 RCDATA state, 13.2.5.3 RAWTEXT state ----

  defp raw(<<a, b, c, d, rest::binary>>, pos, t, name, kind, x)
       when a != ?< and b != ?< and c != ?< and d != ?<,
       do: raw(rest, pos + 4, t, name, kind, x)

  defp raw(<<?<, rest::binary>>, pos, t, name, kind, x),
    do: raw_less_than_sign(rest, pos + 1, t, pos, name, kind, x)

  defp raw(<<_, rest::binary>>, pos, t, name, kind, x),
    do: raw(rest, pos + 1, t, name, kind, x)

  defp raw(<<>>, pos, t, name, kind, x),
    do: more(:raw, [pos, name, kind], pos, pos, text(t, pos, kind, x))

  # ---- 13.2.5.5 PLAINTEXT state ----

  defp plaintext(rest, pos, t, x) do
    pos = pos + byte_size(rest)
    more(:plaintext, [pos], pos, pos, text(t, pos, :rawtext, x))
  end

  # ---- 13.2.5.6 Tag open state ----
  #
  # `s` is the position of the character "<".

  defp tag_open(<<c, rest::binary>>, pos, t, s, x) when alpha?(c),
    do: tag_name(rest, pos + 1, {:start_tag, s}, text(t, s, :data, x))

  defp tag_open(<<?/, rest::binary>>, pos, t, s, x), do: end_tag_open(rest, pos + 1, t, s, x)

  defp tag_open(<<?!, rest::binary>>, pos, t, s, x),
    do: markup_declaration_open(rest, pos + 1, s, text(t, s, :data, x))

  defp tag_open(<<??, rest::binary>>, pos, t, s, x),
    do: processing_instruction_open(rest, pos + 1, s, text(t, s, :data, x))

  defp tag_open(<<>>, pos, t, s, x), do: more(:tag_open, [s, s], pos, s, text(t, s, :data, x))
  defp tag_open(rest, pos, t, _s, x), do: data(rest, pos, t, x)

  # ---- 13.2.5.7 End tag open state ----

  defp end_tag_open(<<c, rest::binary>>, pos, t, s, x) when alpha?(c),
    do: tag_name(rest, pos + 1, {:end_tag, s}, text(t, s, :data, x))

  defp end_tag_open(<<?>, rest::binary>>, pos, t, s, x),
    do: markup(rest, pos + 1, s, text(t, s, :data, x))

  defp end_tag_open(<<>>, pos, t, s, x),
    do: more(:end_tag_open, [s, s], pos, s, text(t, s, :data, x))

  defp end_tag_open(rest, pos, t, s, x),
    do: bogus_comment(rest, pos, s, pos, text(t, s, :data, x))

  # A part that gives no token of the Standard.
  defp markup(rest, pos, s, x), do: data(rest, pos, pos, emit({:markup, s, pos}, x))

  # ---- 13.2.5.8 Tag name state ----
  #
  # `g` is {:start_tag | :end_tag, s}, and then {:start_tag | :end_tag, s, name_length}.

  defp tag_name(<<c, rest::binary>>, pos, g, x) when space?(c),
    do: before_attribute_name(rest, pos + 1, named(g, pos), [], x)

  defp tag_name(<<?>, rest::binary>>, pos, g, x),
    do: emit_tag(rest, pos + 1, named(g, pos), [], false, x)

  defp tag_name(<<?/, rest::binary>>, pos, g, x),
    do: self_closing_start_tag(rest, pos + 1, named(g, pos), [], x)

  defp tag_name(<<_, rest::binary>>, pos, g, x), do: tag_name(rest, pos + 1, g, x)
  defp tag_name(<<>>, pos, g, x), do: more(:tag_name, [g], pos, elem(g, 1), x)

  defp named({:start_tag, s}, pos), do: {:start_tag, s, pos - s - 1}
  defp named({:end_tag, s}, pos), do: {:end_tag, s, pos - s - 2}

  defp emit_tag(rest, pos, {:start_tag, s, length}, attributes, self_closing, x),
    do: tag({:start_tag, s, pos, length, :lists.reverse(attributes), self_closing}, rest, pos, x)

  defp emit_tag(rest, pos, {:end_tag, s, length}, _attributes, _self_closing, x),
    do: tag({:end_tag, s, pos, length}, rest, pos, x)

  # ---- 13.2.5.9 to 13.2.5.14: the end tag of RCDATA and RAWTEXT ----
  #
  # Only the end tag with the name of the start tag ends the text.

  defp raw_less_than_sign(<<?/, rest::binary>>, pos, t, s, name, kind, x),
    do: raw_end_tag_name(rest, pos + 1, t, s, name, name, kind, x)

  defp raw_less_than_sign(<<>>, pos, t, s, name, kind, x),
    do: more(:raw_less_than_sign, [s, s, name, kind], pos, s, text(t, s, kind, x))

  defp raw_less_than_sign(rest, pos, t, _s, name, kind, x), do: raw(rest, pos, t, name, kind, x)

  # `left` is the part of the name that did not come yet.
  defp raw_end_tag_name(<<c, rest::binary>>, pos, t, s, <<l, left::binary>>, name, kind, x)
       when same?(c, l),
       do: raw_end_tag_name(rest, pos + 1, t, s, left, name, kind, x)

  defp raw_end_tag_name(<<c, _::binary>> = rest, pos, t, s, "", _name, kind, x)
       when space?(c) or c in [?/, ?>],
       do: tag_name(rest, pos, {:end_tag, s}, text(t, s, kind, x))

  defp raw_end_tag_name(<<>>, pos, t, s, left, name, kind, x),
    do: more(:raw_end_tag_name, [s, s, left, name, kind], pos, s, text(t, s, kind, x))

  defp raw_end_tag_name(rest, pos, t, _s, _left, name, kind, x),
    do: raw(rest, pos, t, name, kind, x)

  # ---- 13.2.5.4 Script data state ----
  #
  # In a script, `<!--` starts an "escaped" part, and `<script` in that part
  # starts a "double escaped" part, where `</script>` does not end the script.
  # `e` is :normal, :escaped or :double. All the parts are one text.

  defp script(rest, pos, t, name, x), do: script(rest, pos, t, name, :normal, x)

  defp script(<<?<, rest::binary>>, pos, t, name, e, x),
    do: script_less_than_sign(rest, pos + 1, t, pos, name, e, x)

  defp script(<<?-, rest::binary>>, pos, t, name, e, x) when e != :normal,
    do: script_dash(rest, pos + 1, t, name, e, x)

  defp script(<<_, rest::binary>>, pos, t, name, e, x), do: script(rest, pos + 1, t, name, e, x)

  defp script(<<>>, pos, t, name, e, x),
    do: more(:script, [pos, name, e], pos, pos, text(t, pos, :rawtext, x))

  # ---- 13.2.5.21 and 13.2.5.28: the state after "-" ----

  defp script_dash(<<?-, rest::binary>>, pos, t, name, e, x),
    do: script_dash_dash(rest, pos + 1, t, name, e, x)

  defp script_dash(<<>>, pos, t, name, e, x),
    do: more(:script_dash, [pos, name, e], pos, pos, text(t, pos, :rawtext, x))

  defp script_dash(rest, pos, t, name, e, x), do: script(rest, pos, t, name, e, x)

  # ---- 13.2.5.22 and 13.2.5.29: the state after "--" ----

  defp script_dash_dash(<<?-, rest::binary>>, pos, t, name, e, x),
    do: script_dash_dash(rest, pos + 1, t, name, e, x)

  defp script_dash_dash(<<?>, rest::binary>>, pos, t, name, _e, x),
    do: script(rest, pos + 1, t, name, :normal, x)

  defp script_dash_dash(<<>>, pos, t, name, e, x),
    do: more(:script_dash_dash, [pos, name, e], pos, pos, text(t, pos, :rawtext, x))

  defp script_dash_dash(rest, pos, t, name, e, x), do: script(rest, pos, t, name, e, x)

  # ---- 13.2.5.15, 13.2.5.23 and 13.2.5.30: the state after "<" ----

  defp script_less_than_sign(<<?/, rest::binary>>, pos, t, _s, name, :double, x),
    do: script_word(rest, pos + 1, t, "script", name, :escaped, :double, x)

  defp script_less_than_sign(<<?/, rest::binary>>, pos, t, s, name, e, x),
    do: script_end_tag_name(rest, pos + 1, t, s, name, name, e, x)

  defp script_less_than_sign(<<?!, rest::binary>>, pos, t, _s, name, :normal, x),
    do: script_escape_start(rest, pos + 1, t, name, x)

  defp script_less_than_sign(<<c, _::binary>> = rest, pos, t, _s, name, :escaped, x)
       when alpha?(c),
       do: script_word(rest, pos, t, "script", name, :double, :escaped, x)

  defp script_less_than_sign(<<>>, pos, t, s, name, e, x),
    do: more(:script_less_than_sign, [s, s, name, e], pos, s, text(t, s, :rawtext, x))

  defp script_less_than_sign(rest, pos, t, _s, name, e, x), do: script(rest, pos, t, name, e, x)

  # ---- 13.2.5.16, 13.2.5.17, 13.2.5.24 and 13.2.5.25: the end tag ----

  defp script_end_tag_name(<<c, rest::binary>>, pos, t, s, <<l, left::binary>>, name, e, x)
       when same?(c, l),
       do: script_end_tag_name(rest, pos + 1, t, s, left, name, e, x)

  defp script_end_tag_name(<<c, _::binary>> = rest, pos, t, s, "", _name, _e, x)
       when space?(c) or c in [?/, ?>],
       do: tag_name(rest, pos, {:end_tag, s}, text(t, s, :rawtext, x))

  defp script_end_tag_name(<<>>, pos, t, s, left, name, e, x),
    do: more(:script_end_tag_name, [s, s, left, name, e], pos, s, text(t, s, :rawtext, x))

  defp script_end_tag_name(rest, pos, t, _s, _left, name, e, x),
    do: script(rest, pos, t, name, e, x)

  # ---- 13.2.5.18 and 13.2.5.19: the state after "<!" and "<!-" ----

  defp script_escape_start(<<?-, rest::binary>>, pos, t, name, x),
    do: script_escape_start_dash(rest, pos + 1, t, name, x)

  defp script_escape_start(<<>>, pos, t, name, x),
    do: more(:script_escape_start, [pos, name], pos, pos, text(t, pos, :rawtext, x))

  defp script_escape_start(rest, pos, t, name, x), do: script(rest, pos, t, name, :normal, x)

  defp script_escape_start_dash(<<?-, rest::binary>>, pos, t, name, x),
    do: script_dash_dash(rest, pos + 1, t, name, :escaped, x)

  defp script_escape_start_dash(<<>>, pos, t, name, x),
    do: more(:script_escape_start_dash, [pos, name], pos, pos, text(t, pos, :rawtext, x))

  defp script_escape_start_dash(rest, pos, t, name, x),
    do: script(rest, pos, t, name, :normal, x)

  # ---- 13.2.5.26 and 13.2.5.31: the word "script" in an escaped part ----
  #
  # The state is `yes` after the word "script", and `no` after another word.

  defp script_word(<<c, rest::binary>>, pos, t, <<l, left::binary>>, name, yes, no, x)
       when same?(c, l),
       do: script_word(rest, pos + 1, t, left, name, yes, no, x)

  defp script_word(<<c, rest::binary>>, pos, t, "", name, yes, _no, x)
       when space?(c) or c in [?/, ?>],
       do: script(rest, pos + 1, t, name, yes, x)

  defp script_word(<<>>, pos, t, left, name, yes, no, x),
    do: more(:script_word, [pos, left, name, yes, no], pos, pos, text(t, pos, :rawtext, x))

  defp script_word(rest, pos, t, _left, name, _yes, no, x), do: script(rest, pos, t, name, no, x)

  # ---- 13.2.5.32 Before attribute name state ----

  defp before_attribute_name(<<c, rest::binary>>, pos, g, as, x) when space?(c),
    do: before_attribute_name(rest, pos + 1, g, as, x)

  defp before_attribute_name(<<?>, rest::binary>>, pos, g, as, x),
    do: emit_tag(rest, pos + 1, g, as, false, x)

  defp before_attribute_name(<<?/, rest::binary>>, pos, g, as, x),
    do: self_closing_start_tag(rest, pos + 1, g, as, x)

  # The first character can be "=".
  defp before_attribute_name(<<_, rest::binary>>, pos, g, as, x),
    do: attribute_name(rest, pos + 1, pos, g, as, x)

  defp before_attribute_name(<<>>, pos, g, as, x),
    do: more(:before_attribute_name, [g, as], pos, elem(g, 1), x)

  # ---- 13.2.5.33 Attribute name state ----
  #
  # `a` is the start of the name, and then {start, length}.

  defp attribute_name(<<?=, rest::binary>>, pos, a, g, as, x),
    do: before_attribute_value(rest, pos + 1, {a, pos - a}, g, as, x)

  defp attribute_name(<<c, _::binary>> = rest, pos, a, g, as, x)
       when space?(c) or c in [?/, ?>],
       do: after_attribute_name(rest, pos, {a, pos - a}, g, as, x)

  defp attribute_name(<<_, rest::binary>>, pos, a, g, as, x),
    do: attribute_name(rest, pos + 1, a, g, as, x)

  defp attribute_name(<<>>, pos, a, g, as, x),
    do: more(:attribute_name, [a, g, as], pos, elem(g, 1), x)

  # ---- 13.2.5.34 After attribute name state ----

  defp after_attribute_name(<<c, rest::binary>>, pos, a, g, as, x) when space?(c),
    do: after_attribute_name(rest, pos + 1, a, g, as, x)

  defp after_attribute_name(<<?=, rest::binary>>, pos, a, g, as, x),
    do: before_attribute_value(rest, pos + 1, a, g, as, x)

  defp after_attribute_name(<<>>, pos, a, g, as, x),
    do: more(:after_attribute_name, [a, g, as], pos, elem(g, 1), x)

  defp after_attribute_name(rest, pos, {start, length}, g, as, x),
    do: before_attribute_name(rest, pos, g, [{start, length, nil, 0} | as], x)

  # ---- 13.2.5.35 Before attribute value state ----

  defp before_attribute_value(<<?", rest::binary>>, pos, a, g, as, x),
    do: attribute_value_double_quoted(rest, pos + 1, pos + 1, a, g, as, x)

  defp before_attribute_value(<<?', rest::binary>>, pos, a, g, as, x),
    do: attribute_value_single_quoted(rest, pos + 1, pos + 1, a, g, as, x)

  defp before_attribute_value(<<c, rest::binary>>, pos, a, g, as, x) when space?(c),
    do: before_attribute_value(rest, pos + 1, a, g, as, x)

  defp before_attribute_value(<<>>, pos, a, g, as, x),
    do: more(:before_attribute_value, [a, g, as], pos, elem(g, 1), x)

  # A ">" gives an empty value, and ends the tag.
  defp before_attribute_value(rest, pos, a, g, as, x),
    do: attribute_value_unquoted(rest, pos, pos, a, g, as, x)

  # ---- 13.2.5.36 to 13.2.5.38: the value ----
  #
  # `v` is the start of the value.

  defp attribute_value_double_quoted(<<c1, c2, c3, c4, rest::binary>>, pos, v, a, g, as, x)
       when c1 != ?" and c2 != ?" and c3 != ?" and c4 != ?",
       do: attribute_value_double_quoted(rest, pos + 4, v, a, g, as, x)

  defp attribute_value_double_quoted(<<?", rest::binary>>, pos, v, a, g, as, x),
    do: after_attribute_value_quoted(rest, pos + 1, g, [valued(a, v, pos) | as], x)

  defp attribute_value_double_quoted(<<_, rest::binary>>, pos, v, a, g, as, x),
    do: attribute_value_double_quoted(rest, pos + 1, v, a, g, as, x)

  defp attribute_value_double_quoted(<<>>, pos, v, a, g, as, x),
    do: more(:attribute_value_double_quoted, [v, a, g, as], pos, elem(g, 1), x)

  defp attribute_value_single_quoted(<<?', rest::binary>>, pos, v, a, g, as, x),
    do: after_attribute_value_quoted(rest, pos + 1, g, [valued(a, v, pos) | as], x)

  defp attribute_value_single_quoted(<<_, rest::binary>>, pos, v, a, g, as, x),
    do: attribute_value_single_quoted(rest, pos + 1, v, a, g, as, x)

  defp attribute_value_single_quoted(<<>>, pos, v, a, g, as, x),
    do: more(:attribute_value_single_quoted, [v, a, g, as], pos, elem(g, 1), x)

  # A "/" is a part of the value. Each space is less than "!".
  defp attribute_value_unquoted(<<c1, c2, c3, c4, rest::binary>>, pos, v, a, g, as, x)
       when c1 > ?\s and c2 > ?\s and c3 > ?\s and c4 > ?\s and
              c1 != ?> and c2 != ?> and c3 != ?> and c4 != ?>,
       do: attribute_value_unquoted(rest, pos + 4, v, a, g, as, x)

  defp attribute_value_unquoted(<<c, rest::binary>>, pos, v, a, g, as, x) when space?(c),
    do: before_attribute_name(rest, pos + 1, g, [valued(a, v, pos) | as], x)

  defp attribute_value_unquoted(<<?>, rest::binary>>, pos, v, a, g, as, x),
    do: emit_tag(rest, pos + 1, g, [valued(a, v, pos) | as], false, x)

  defp attribute_value_unquoted(<<_, rest::binary>>, pos, v, a, g, as, x),
    do: attribute_value_unquoted(rest, pos + 1, v, a, g, as, x)

  defp attribute_value_unquoted(<<>>, pos, v, a, g, as, x),
    do: more(:attribute_value_unquoted, [v, a, g, as], pos, elem(g, 1), x)

  defp valued({start, length}, v, pos), do: {start, length, v, pos - v}

  # ---- 13.2.5.39 After attribute value (quoted) state ----
  #
  # Equal to the state before an attribute name, without its error.

  defp after_attribute_value_quoted(rest, pos, g, as, x),
    do: before_attribute_name(rest, pos, g, as, x)

  # ---- 13.2.5.40 Self-closing start tag state ----

  defp self_closing_start_tag(<<?>, rest::binary>>, pos, g, as, x),
    do: emit_tag(rest, pos + 1, g, as, true, x)

  defp self_closing_start_tag(<<>>, pos, g, as, x),
    do: more(:self_closing_start_tag, [g, as], pos, elem(g, 1), x)

  defp self_closing_start_tag(rest, pos, g, as, x),
    do: before_attribute_name(rest, pos, g, as, x)

  # ---- 13.2.5.41 Bogus comment state ----
  #
  # `d` is the start of the text of the comment.

  defp bogus_comment(<<?>, rest::binary>>, pos, s, d, x),
    do: comment_token(rest, pos + 1, s, d, pos, x)

  defp bogus_comment(<<_, rest::binary>>, pos, s, d, x),
    do: bogus_comment(rest, pos + 1, s, d, x)

  defp bogus_comment(<<>>, pos, s, d, x), do: more(:bogus_comment, [s, d], pos, s, x)

  defp comment_token(rest, pos, s, d, stop, x),
    do: data(rest, pos, pos, emit({:comment, s, pos, d, stop}, x))

  # ---- 13.2.5.42 Markup declaration open state ----

  defp markup_declaration_open(<<"--", rest::binary>>, pos, s, x),
    do: comment_start(rest, pos + 2, s, pos + 2, x)

  defp markup_declaration_open(<<"[CDATA[", rest::binary>>, pos, s, {_, _, _, true} = x),
    do: cdata_section(rest, pos + 7, pos + 7, emit({:markup, s, pos + 7}, x))

  defp markup_declaration_open(<<d, o, c, t, y, p, e, rest::binary>>, pos, s, x)
       when same?(d, ?d) and same?(o, ?o) and same?(c, ?c) and same?(t, ?t) and same?(y, ?y) and
              same?(p, ?p) and same?(e, ?e),
       do: before_doctype_name(rest, pos + 7, s, x)

  defp markup_declaration_open(rest, pos, s, x) do
    if start_of?(rest, "--") or start_of?(rest, "[cdata[") or start_of?(rest, "doctype"),
      do: more(:markup_declaration_open, [s], pos, s, x),
      else: bogus_comment(rest, pos, s, pos, x)
  end

  # Tells if the chunk ends in a word, in lower case. It can also be true for
  # a word that does not match: the next chunk then tells it.
  defp start_of?(<<c, rest::binary>>, <<l, left::binary>>) when same?(c, l),
    do: start_of?(rest, left)

  defp start_of?(<<>>, _word), do: true
  defp start_of?(_rest, _word), do: false

  # ---- 13.2.5.43 to 13.2.5.52: a comment ----

  defp comment_start(<<?-, rest::binary>>, pos, s, d, x),
    do: comment_start_dash(rest, pos + 1, s, d, x)

  defp comment_start(<<?>, rest::binary>>, pos, s, d, x),
    do: comment_token(rest, pos + 1, s, d, d, x)

  defp comment_start(<<>>, pos, s, d, x), do: more(:comment_start, [s, d], pos, s, x)
  defp comment_start(rest, pos, s, d, x), do: comment(rest, pos, s, d, x)

  defp comment_start_dash(<<?-, rest::binary>>, pos, s, d, x),
    do: comment_end(rest, pos + 1, s, d, x)

  defp comment_start_dash(<<?>, rest::binary>>, pos, s, d, x),
    do: comment_token(rest, pos + 1, s, d, d, x)

  defp comment_start_dash(<<>>, pos, s, d, x), do: more(:comment_start_dash, [s, d], pos, s, x)
  defp comment_start_dash(rest, pos, s, d, x), do: comment(rest, pos, s, d, x)

  # The four states "comment less-than sign ..." read the same text.
  defp comment(<<?-, rest::binary>>, pos, s, d, x), do: comment_end_dash(rest, pos + 1, s, d, x)
  defp comment(<<_, rest::binary>>, pos, s, d, x), do: comment(rest, pos + 1, s, d, x)
  defp comment(<<>>, pos, s, d, x), do: more(:comment, [s, d], pos, s, x)

  defp comment_end_dash(<<?-, rest::binary>>, pos, s, d, x),
    do: comment_end(rest, pos + 1, s, d, x)

  defp comment_end_dash(<<>>, pos, s, d, x), do: more(:comment_end_dash, [s, d], pos, s, x)
  defp comment_end_dash(rest, pos, s, d, x), do: comment(rest, pos, s, d, x)

  # The last two characters are "--", and they are not in the text.
  defp comment_end(<<?>, rest::binary>>, pos, s, d, x),
    do: comment_token(rest, pos + 1, s, d, pos - 2, x)

  defp comment_end(<<?!, rest::binary>>, pos, s, d, x),
    do: comment_end_bang(rest, pos + 1, s, d, x)

  defp comment_end(<<?-, rest::binary>>, pos, s, d, x), do: comment_end(rest, pos + 1, s, d, x)
  defp comment_end(<<>>, pos, s, d, x), do: more(:comment_end, [s, d], pos, s, x)
  defp comment_end(rest, pos, s, d, x), do: comment(rest, pos, s, d, x)

  defp comment_end_bang(<<?-, rest::binary>>, pos, s, d, x),
    do: comment_end_dash(rest, pos + 1, s, d, x)

  defp comment_end_bang(<<?>, rest::binary>>, pos, s, d, x),
    do: comment_token(rest, pos + 1, s, d, pos - 3, x)

  defp comment_end_bang(<<>>, pos, s, d, x), do: more(:comment_end_bang, [s, d], pos, s, x)
  defp comment_end_bang(rest, pos, s, d, x), do: comment(rest, pos, s, d, x)

  # ---- 13.2.5.53 and 13.2.5.54: before the name of a DOCTYPE ----
  #
  # `p` has the parts that came: {s, name, public_id, system_id}.

  defp before_doctype_name(<<c, rest::binary>>, pos, s, x) when space?(c),
    do: before_doctype_name(rest, pos + 1, s, x)

  defp before_doctype_name(<<?>, rest::binary>>, pos, s, x),
    do: doctype_token(rest, pos + 1, {s, nil, nil, nil}, true, x)

  defp before_doctype_name(<<>>, pos, s, x), do: more(:before_doctype_name, [s], pos, s, x)

  defp before_doctype_name(<<_, rest::binary>>, pos, s, x),
    do: doctype_name(rest, pos + 1, pos, s, x)

  # ---- 13.2.5.55 DOCTYPE name state ----

  defp doctype_name(<<c, rest::binary>>, pos, n, s, x) when space?(c),
    do: after_doctype_name(rest, pos + 1, {s, {n, pos - n}, nil, nil}, x)

  defp doctype_name(<<?>, rest::binary>>, pos, n, s, x),
    do: doctype_token(rest, pos + 1, {s, {n, pos - n}, nil, nil}, false, x)

  defp doctype_name(<<_, rest::binary>>, pos, n, s, x), do: doctype_name(rest, pos + 1, n, s, x)
  defp doctype_name(<<>>, pos, n, s, x), do: more(:doctype_name, [n, s], pos, s, x)

  # ---- 13.2.5.56 After DOCTYPE name state ----

  defp after_doctype_name(<<c, rest::binary>>, pos, p, x) when space?(c),
    do: after_doctype_name(rest, pos + 1, p, x)

  defp after_doctype_name(<<?>, rest::binary>>, pos, p, x),
    do: doctype_token(rest, pos + 1, p, false, x)

  defp after_doctype_name(<<a, b, c, d, e, f, rest::binary>>, pos, p, x)
       when same?(a, ?p) and same?(b, ?u) and same?(c, ?b) and same?(d, ?l) and same?(e, ?i) and
              same?(f, ?c),
       do: before_doctype_identifier(rest, pos + 6, :public, p, x)

  defp after_doctype_name(<<a, b, c, d, e, f, rest::binary>>, pos, p, x)
       when same?(a, ?s) and same?(b, ?y) and same?(c, ?s) and same?(d, ?t) and same?(e, ?e) and
              same?(f, ?m),
       do: before_doctype_identifier(rest, pos + 6, :system, p, x)

  defp after_doctype_name(rest, pos, p, x) do
    if start_of?(rest, "public") or start_of?(rest, "system"),
      do: more(:after_doctype_name, [p], pos, elem(p, 0), x),
      else: bogus_doctype(rest, pos, p, true, x)
  end

  # ---- 13.2.5.57, 13.2.5.58, 13.2.5.63 and 13.2.5.64: before an identifier ----

  defp before_doctype_identifier(<<c, rest::binary>>, pos, which, p, x) when space?(c),
    do: before_doctype_identifier(rest, pos + 1, which, p, x)

  defp before_doctype_identifier(<<quote, rest::binary>>, pos, which, p, x)
       when quote in [?", ?'],
       do: doctype_identifier(rest, pos + 1, pos + 1, quote, which, p, x)

  defp before_doctype_identifier(<<?>, rest::binary>>, pos, _which, p, x),
    do: doctype_token(rest, pos + 1, p, true, x)

  defp before_doctype_identifier(<<>>, pos, which, p, x),
    do: more(:before_doctype_identifier, [which, p], pos, elem(p, 0), x)

  defp before_doctype_identifier(rest, pos, _which, p, x),
    do: bogus_doctype(rest, pos, p, true, x)

  # ---- 13.2.5.59, 13.2.5.60, 13.2.5.65 and 13.2.5.66: an identifier ----

  defp doctype_identifier(<<quote, rest::binary>>, pos, i, quote, :public, p, x),
    do: after_doctype_public_identifier(rest, pos + 1, identified(:public, p, i, pos), x)

  defp doctype_identifier(<<quote, rest::binary>>, pos, i, quote, :system, p, x),
    do: after_doctype_system_identifier(rest, pos + 1, identified(:system, p, i, pos), x)

  defp doctype_identifier(<<?>, rest::binary>>, pos, i, _quote, which, p, x),
    do: doctype_token(rest, pos + 1, identified(which, p, i, pos), true, x)

  defp doctype_identifier(<<_, rest::binary>>, pos, i, quote, which, p, x),
    do: doctype_identifier(rest, pos + 1, i, quote, which, p, x)

  defp doctype_identifier(<<>>, pos, i, quote, which, p, x),
    do: more(:doctype_identifier, [i, quote, which, p], pos, elem(p, 0), x)

  defp identified(:public, {s, name, _, system}, i, pos), do: {s, name, {i, pos - i}, system}
  defp identified(:system, {s, name, public, _}, i, pos), do: {s, name, public, {i, pos - i}}

  # ---- 13.2.5.61 and 13.2.5.62: after the public identifier ----

  defp after_doctype_public_identifier(<<c, rest::binary>>, pos, p, x) when space?(c),
    do: after_doctype_public_identifier(rest, pos + 1, p, x)

  defp after_doctype_public_identifier(<<?>, rest::binary>>, pos, p, x),
    do: doctype_token(rest, pos + 1, p, false, x)

  defp after_doctype_public_identifier(<<quote, rest::binary>>, pos, p, x)
       when quote in [?", ?'],
       do: doctype_identifier(rest, pos + 1, pos + 1, quote, :system, p, x)

  defp after_doctype_public_identifier(<<>>, pos, p, x),
    do: more(:after_doctype_public_identifier, [p], pos, elem(p, 0), x)

  defp after_doctype_public_identifier(rest, pos, p, x), do: bogus_doctype(rest, pos, p, true, x)

  # ---- 13.2.5.67 After DOCTYPE system identifier state ----

  defp after_doctype_system_identifier(<<c, rest::binary>>, pos, p, x) when space?(c),
    do: after_doctype_system_identifier(rest, pos + 1, p, x)

  defp after_doctype_system_identifier(<<>>, pos, p, x),
    do: more(:after_doctype_system_identifier, [p], pos, elem(p, 0), x)

  # Other characters do not set the force-quirks flag here.
  defp after_doctype_system_identifier(rest, pos, p, x), do: bogus_doctype(rest, pos, p, false, x)

  # ---- 13.2.5.68 Bogus DOCTYPE state ----

  defp bogus_doctype(<<?>, rest::binary>>, pos, p, quirks, x),
    do: doctype_token(rest, pos + 1, p, quirks, x)

  defp bogus_doctype(<<_, rest::binary>>, pos, p, quirks, x),
    do: bogus_doctype(rest, pos + 1, p, quirks, x)

  defp bogus_doctype(<<>>, pos, p, quirks, x),
    do: more(:bogus_doctype, [p, quirks], pos, elem(p, 0), x)

  defp doctype_token(rest, pos, {s, name, public, system}, quirks, x),
    do: data(rest, pos, pos, emit({:doctype, s, pos, name, public, system, quirks}, x))

  # ---- 13.2.5.69 to 13.2.5.71: a CDATA section ----
  #
  # `t` is the start of the text, and `b` is the count of "]" before `pos`.

  defp cdata_section(rest, pos, t, x), do: cdata_section(rest, pos, t, 0, x)

  defp cdata_section(<<?], rest::binary>>, pos, t, b, x),
    do: cdata_section(rest, pos + 1, t, min(b + 1, 2), x)

  defp cdata_section(<<?>, rest::binary>>, pos, t, 2, x) do
    x = emit({:markup, pos - 2, pos + 1}, text(t, pos - 2, :cdata, x))
    data(rest, pos + 1, pos + 1, x)
  end

  defp cdata_section(<<_, rest::binary>>, pos, t, _b, x),
    do: cdata_section(rest, pos + 1, t, 0, x)

  defp cdata_section(<<>>, pos, t, b, x),
    do: more(:cdata_section, [pos - b, b], pos, pos - b, text(t, pos - b, :cdata, x))

  # ---- 13.2.5.72 to 13.2.5.76: a processing instruction ----

  defp processing_instruction_open(<<c, rest::binary>>, pos, s, x) when alpha?(c) or c == ?_,
    do: processing_instruction_target(rest, pos + 1, s, x)

  defp processing_instruction_open(<<>>, pos, s, x),
    do: more(:processing_instruction_open, [s], pos, s, x)

  # The text of the comment starts with the character "?".
  defp processing_instruction_open(rest, pos, s, x), do: bogus_comment(rest, pos, s, s + 1, x)

  defp processing_instruction_target(<<c, rest::binary>>, pos, s, x)
       when alpha?(c) or c in ?0..?9 or c in [?-, ?_],
       do: processing_instruction_target(rest, pos + 1, s, x)

  defp processing_instruction_target(<<c, _::binary>> = rest, pos, s, x)
       when space?(c) or c in [??, ?>] do
    {_, _, source, _} = x = joined(x)
    length = pos - s - 2

    if source
       |> slice(s + 2, length)
       |> String.downcase(:ascii)
       |> Kernel.in(~w(xml xml-stylesheet)),
       do: bogus_comment(rest, pos, s, s + 1, x),
       else: after_processing_instruction_target(rest, pos, s, length, x)
  end

  defp processing_instruction_target(<<>>, pos, s, x),
    do: more(:processing_instruction_target, [s], pos, s, x)

  defp processing_instruction_target(rest, pos, s, x), do: bogus_comment(rest, pos, s, s + 1, x)

  # `n` is the length of the target.
  defp after_processing_instruction_target(<<c, rest::binary>>, pos, s, n, x) when space?(c),
    do: after_processing_instruction_target(rest, pos + 1, s, n, x)

  defp after_processing_instruction_target(<<>>, pos, s, n, x),
    do: more(:after_processing_instruction_target, [s, n], pos, s, x)

  defp after_processing_instruction_target(rest, pos, s, n, x),
    do: processing_instruction_data(rest, pos, s, n, pos, x)

  defp processing_instruction_data(<<??, rest::binary>>, pos, s, n, d, x),
    do: processing_instruction_questionable(rest, pos + 1, s, n, d, x)

  defp processing_instruction_data(<<?>, rest::binary>>, pos, s, n, d, x),
    do: processing_instruction_token(rest, pos + 1, s, n, d, pos, x)

  defp processing_instruction_data(<<_, rest::binary>>, pos, s, n, d, x),
    do: processing_instruction_data(rest, pos + 1, s, n, d, x)

  defp processing_instruction_data(<<>>, pos, s, n, d, x),
    do: more(:processing_instruction_data, [s, n, d], pos, s, x)

  defp processing_instruction_questionable(<<?>, rest::binary>>, pos, s, n, d, x),
    do: processing_instruction_token(rest, pos + 1, s, n, d, pos - 1, x)

  defp processing_instruction_questionable(<<>>, pos, s, n, d, x),
    do: more(:processing_instruction_questionable, [s, n, d], pos, s, x)

  defp processing_instruction_questionable(rest, pos, s, n, d, x),
    do: processing_instruction_data(rest, pos, s, n, d, x)

  defp processing_instruction_token(rest, pos, s, n, d, stop, x),
    do: data(rest, pos, pos, emit({:processing_instruction, s, pos, n, d, stop}, x))

  # ---- The next chunk ----
  #
  # A state continues with the arguments that it gave to `more/5`.

  states = [
    data: 1,
    raw: 3,
    plaintext: 1,
    tag_open: 2,
    end_tag_open: 2,
    tag_name: 1,
    raw_less_than_sign: 4,
    raw_end_tag_name: 5,
    script: 2,
    script: 3,
    script_dash: 3,
    script_dash_dash: 3,
    script_less_than_sign: 4,
    script_end_tag_name: 5,
    script_escape_start: 2,
    script_escape_start_dash: 2,
    script_word: 5,
    before_attribute_name: 2,
    attribute_name: 3,
    after_attribute_name: 3,
    before_attribute_value: 3,
    attribute_value_double_quoted: 4,
    attribute_value_single_quoted: 4,
    attribute_value_unquoted: 4,
    self_closing_start_tag: 2,
    bogus_comment: 2,
    markup_declaration_open: 1,
    comment_start: 2,
    comment_start_dash: 2,
    comment: 2,
    comment_end_dash: 2,
    comment_end: 2,
    comment_end_bang: 2,
    before_doctype_name: 1,
    doctype_name: 2,
    after_doctype_name: 1,
    before_doctype_identifier: 2,
    doctype_identifier: 4,
    after_doctype_public_identifier: 1,
    after_doctype_system_identifier: 1,
    bogus_doctype: 2,
    cdata_section: 2,
    processing_instruction_open: 1,
    processing_instruction_target: 1,
    after_processing_instruction_target: 2,
    processing_instruction_data: 3,
    processing_instruction_questionable: 3
  ]

  for {state, count} <- states do
    args = Macro.generate_arguments(count, __MODULE__)

    defp resume(unquote(state), unquote(args), rest, pos, x),
      do: unquote(state)(rest, pos, unquote_splicing(args), x)
  end

  # ---- The end of the input ----
  #
  # The handler has all the text that is complete, so only the part after the
  # last complete token is open. Returns the context.

  @text_end [:data, :plaintext, :raw, :script, :script_dash, :script_dash_dash] ++
              [:script_escape_start, :script_escape_start_dash, :script_word]

  defp eof(state, _args, _pos, x) when state in @text_end, do: x

  # The characters "<" and "</" are text.
  defp eof(state, [_t, s | _], pos, x) when state in [:tag_open, :end_tag_open],
    do: text(s, pos, :data, x)

  defp eof(state, [_t, s | args], pos, x) when state in [:raw_less_than_sign, :raw_end_tag_name],
    do: text(s, pos, List.last(args), x)

  defp eof(state, [_t, s | _], pos, x)
       when state in [:script_less_than_sign, :script_end_tag_name],
       do: text(s, pos, :rawtext, x)

  defp eof(:cdata_section, [t, _b], pos, x), do: text(t, pos, :cdata, x)

  # A comment ends here, without the characters that can start its end.
  defp eof(:markup_declaration_open, [s], pos, x), do: last({:comment, s, pos, s + 2, pos}, x)
  defp eof(:bogus_comment, [s, d], pos, x), do: last({:comment, s, pos, d, pos}, x)
  defp eof(:comment_start, [s, d], pos, x), do: last({:comment, s, pos, d, d}, x)
  defp eof(:comment_start_dash, [s, d], pos, x), do: last({:comment, s, pos, d, d}, x)
  defp eof(:comment, [s, d], pos, x), do: last({:comment, s, pos, d, pos}, x)
  defp eof(:comment_end_dash, [s, d], pos, x), do: last({:comment, s, pos, d, pos - 1}, x)
  defp eof(:comment_end, [s, d], pos, x), do: last({:comment, s, pos, d, pos - 2}, x)
  defp eof(:comment_end_bang, [s, d], pos, x), do: last({:comment, s, pos, d, pos - 3}, x)

  # A DOCTYPE ends here, in quirks mode.
  defp eof(:before_doctype_name, [s], pos, x),
    do: last({:doctype, s, pos, nil, nil, nil, true}, x)

  defp eof(:doctype_name, [n, s], pos, x),
    do: last({:doctype, s, pos, {n, pos - n}, nil, nil, true}, x)

  defp eof(:doctype_identifier, [i, _quote, which, p], pos, x),
    do: doctype_eof(identified(which, p, i, pos), true, pos, x)

  defp eof(:bogus_doctype, [p, quirks], pos, x), do: doctype_eof(p, quirks, pos, x)
  defp eof(:before_doctype_identifier, [_which, p], pos, x), do: doctype_eof(p, true, pos, x)

  defp eof(state, [p], pos, x)
       when state in [
              :after_doctype_name,
              :after_doctype_public_identifier,
              :after_doctype_system_identifier
            ],
       do: doctype_eof(p, true, pos, x)

  # The Standard drops a processing instruction that has no end, and a tag.
  defp eof(state, [s | _], pos, x)
       when state in [
              :processing_instruction_open,
              :processing_instruction_target,
              :after_processing_instruction_target,
              :processing_instruction_data,
              :processing_instruction_questionable
            ],
       do: last({:markup, s, pos}, x)

  defp eof(_state, args, pos, x) do
    {_, s} = args |> Enum.find(&tag?/1) |> then(&{elem(&1, 0), elem(&1, 1)})
    last({:markup, s, pos}, x)
  end

  defp tag?(arg), do: is_tuple(arg) and elem(arg, 0) in [:start_tag, :end_tag]

  defp doctype_eof({s, name, public, system}, quirks, pos, x),
    do: last({:doctype, s, pos, name, public, system, quirks}, x)

  defp last(token, x), do: emit(token, x)
end
