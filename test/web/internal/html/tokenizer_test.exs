defmodule Web.Internal.HTML.TokenizerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.HTML.{Characters, Tokenizer}

  @fixtures Path.expand("../../../fixtures/html5lib", __DIR__)

  # Keeps each token with the text of its parts. The accumulator is
  # {mode, tokens}: the mode stays for the whole document.
  defmodule Collect do
    @behaviour Tokenizer

    @impl true
    def token(token, source, {mode, tokens}), do: {mode, [read(token, source) | tokens]}

    @impl true
    def tag(token, source, {mode, tokens}), do: {mode, {mode, [read(token, source) | tokens]}}

    @impl true
    def stop(_stop, _source, acc), do: acc

    defp read({:text, a, b, kind}, source), do: {:text, a, b, kind, part(source, a, b - a)}

    defp read({:start_tag, a, b, n, attributes, closing}, source) do
      attributes =
        for {at, size, value, length} <- attributes,
            do:
              {name(source, {at, size}),
               value && source |> part(value, length) |> Characters.text(:attribute)}

      {:start_tag, a, b, name(source, {a + 1, n}), attributes, closing}
    end

    defp read({:end_tag, a, b, n}, source), do: {:end_tag, a, b, name(source, {a + 2, n})}

    defp read({:comment, a, b, from, to}, source),
      do: {:comment, a, b, source |> part(from, to - from) |> Characters.text(:rawtext)}

    defp read({:processing_instruction, a, b, n, from, to}, source),
      do:
        {:processing_instruction, a, b, part(source, a + 2, n),
         source |> part(from, to - from) |> Characters.text(:cdata)}

    defp read({:doctype, a, b, name, public, system, quirks}, source),
      do: {:doctype, a, b, name(source, name), id(source, public), id(source, system), quirks}

    defp read({:markup, _, _} = token, _source), do: token

    defp name(_source, nil), do: nil
    defp name(source, {at, size}), do: source |> part(at, size) |> Characters.name()
    defp id(_source, nil), do: nil
    defp id(source, {at, size}), do: source |> part(at, size) |> Characters.text(:rawtext)
    defp part(source, at, size), do: Tokenizer.slice(source, at, size)
  end

  # The tokens of the chunks. Two texts of one kind with no gap are one text.
  defp tokens(chunks, mode \\ :html) do
    {_mode, tokens} =
      Collect |> Tokenizer.new({mode, []}, mode) |> write(chunks) |> Tokenizer.finish()

    tokens |> Enum.reverse() |> join()
  end

  defp write(tokenizer, chunks), do: Enum.reduce(chunks, tokenizer, &Tokenizer.write(&2, &1))

  defp join([{:text, a, b, kind, x}, {:text, b, c, kind, y} | rest]),
    do: join([{:text, a, c, kind, x <> y} | rest])

  defp join([token | rest]), do: [token | join(rest)]
  defp join([]), do: []

  # The tokens in the form of the html5lib tests.
  defp html5lib(tokens) do
    tokens
    |> Enum.flat_map(fn
      {:text, _, _, kind, text} ->
        [["Character", Characters.text(text, kind)]]

      {:start_tag, _, _, name, as, false} ->
        [["StartTag", name, first(as)]]

      {:start_tag, _, _, name, as, true} ->
        [["StartTag", name, first(as), true]]

      {:end_tag, _, _, name} ->
        [["EndTag", name]]

      {:comment, _, _, text} ->
        [["Comment", text]]

      {:processing_instruction, _, _, target, data} ->
        [["ProcessingInstruction", target, data]]

      {:doctype, _, _, name, public, system, quirks} ->
        [["DOCTYPE", name, public, system, not quirks]]

      {:markup, _, _} ->
        []
    end)
    |> Enum.chunk_while(nil, &text/2, fn last -> {:cont, last, nil} end)
    |> Enum.reject(&is_nil/1)
  end

  defp text(["Character", b], ["Character", a]), do: {:cont, ["Character", a <> b]}
  defp text(token, last), do: {:cont, last, token}

  defp first(attributes),
    do: attributes |> Enum.reverse() |> Map.new(fn {name, value} -> {name, value || ""} end)

  @modes %{
    "Data state" => :html,
    "PLAINTEXT state" => :plaintext,
    "RCDATA state" => :rcdata,
    "RAWTEXT state" => :rawtext,
    "Script data state" => :script,
    "CDATA section state" => :cdata
  }

  for path <- @fixtures |> Path.join("*.test") |> Path.wildcard() |> Enum.sort() do
    @external_resource path

    test "html5lib: #{Path.basename(path)}" do
      tests = unquote(path) |> File.read!() |> JSON.decode!() |> Map.fetch!("tests")

      for test <- tests,
          state <- test["initialStates"] || ["Data state"],
          {input, output} <- cases(test) do
        # An end tag must match the last start tag, if there is one.
        last = test["lastStartTag"] || "-"

        {mode, chunks} =
          case @modes[state] do
            :cdata -> {:foreign, ["<![CDATA[" <> input]}
            kind when kind in [:rcdata, :rawtext, :script] -> {{kind, last}, [input]}
            mode -> {mode, [input]}
          end

        assert {test["description"], state, chunks |> after_tag(mode) |> html5lib()} ==
                 {test["description"], state, output}
      end
    end
  end

  # After an end tag, a document continues in the data state.
  defp after_tag(chunks, {_, _} = mode) do
    {_, tokens} =
      __MODULE__.Once |> Tokenizer.new({:html, []}, mode) |> write(chunks) |> Tokenizer.finish()

    tokens |> Enum.reverse() |> join()
  end

  defp after_tag(chunks, mode), do: tokens(chunks, mode)

  defmodule Once do
    @behaviour Tokenizer
    @impl true
    defdelegate token(token, source, acc), to: Collect
    @impl true
    defdelegate stop(stop, source, acc), to: Collect
    @impl true
    defdelegate tag(token, source, acc), to: Collect
  end

  # Elixir strings have no lone surrogates: a test with one is not possible.
  defp cases(%{"doubleEscaped" => true} = test) do
    {:ok, {unescape(test["input"]), Enum.map(test["output"], &unescape/1)}}
    |> elem(1)
    |> List.wrap()
  catch
    :surrogate -> []
  end

  defp cases(test), do: [{test["input"], test["output"]}]

  defp unescape(list) when is_list(list), do: Enum.map(list, &unescape/1)
  defp unescape(%{} = map), do: Map.new(map, fn {k, v} -> {unescape(k), unescape(v)} end)

  defp unescape(text) when is_binary(text) do
    Regex.replace(~r/\\u([0-9A-Fa-f]{4})/, text, fn _, hex ->
      case String.to_integer(hex, 16) do
        n when n in 0xD800..0xDFFF -> throw(:surrogate)
        n -> <<n::utf8>>
      end
    end)
  end

  defp unescape(other), do: other

  @pieces [
    "<",
    ">",
    "/",
    "!",
    "-",
    "--",
    "?",
    "=",
    "\"",
    "'",
    "&",
    ";",
    " ",
    "\n",
    "a",
    "B",
    "1",
    "]",
    "]]",
    "_",
    "<!--",
    "-->",
    "--!>",
    "<![CDATA[",
    "]]>",
    "<!DOCTYPE",
    " html",
    "PUBLIC",
    "system",
    "</",
    "<a",
    "<b c=d>",
    "<script",
    "</script",
    "</SCRIPT>",
    "<!-",
    "title",
    "</title>",
    "<?xml",
    "<?p d?",
    "&amp;",
    "&notit;",
    "ä",
    "€"
  ]

  defp mode do
    member_of([
      :html,
      :foreign,
      :plaintext,
      {:rcdata, "title"},
      {:rawtext, "title"},
      {:script, "script"}
    ])
  end

  defp document, do: @pieces |> member_of() |> list_of(max_length: 25) |> map(&Enum.join/1)

  property "the borders of the chunks do not change the tokens" do
    check all(input <- document(), mode <- mode(), max_runs: 400) do
      whole = tokens([input], mode)

      for at <- 0..byte_size(input) do
        <<a::binary-size(^at), b::binary>> = input
        assert {at, tokens([a, b], mode)} == {at, whole}
      end

      assert tokens(for(<<byte <- input>>, do: <<byte>>), mode) == whole
    end
  end

  property "the tokens cover each byte of the input one time" do
    check all(input <- document(), mode <- mode(), max_runs: 1_000) do
      stop =
        input
        |> List.wrap()
        |> tokens(mode)
        |> Enum.reduce(0, fn token, at ->
          assert elem(token, 1) == at
          elem(token, 2)
        end)

      assert stop == byte_size(input)
    end
  end

  # A handler that sets the mode from the name of the tag, as a parser does.
  defmodule Modes do
    @behaviour Tokenizer
    @impl true
    defdelegate token(token, source, acc), to: Collect
    @impl true
    defdelegate stop(stop, source, acc), to: Collect

    @impl true
    def tag(token, source, {_mode, tokens}) do
      {_, {_, [read | _] = tokens}} = Collect.tag(token, source, {:html, tokens})
      mode = if elem(read, 0) == :start_tag, do: mode(elem(read, 3)), else: :html
      {mode, {mode, tokens}}
    end

    defp mode("svg"), do: :foreign
    defp mode("title"), do: {:rcdata, "title"}
    defp mode("style"), do: {:rawtext, "style"}
    defp mode("script"), do: {:script, "script"}
    defp mode("plaintext"), do: :plaintext
    defp mode(_name), do: :html
  end

  test "the handler tells how the next part is read" do
    input =
      "<title><b>&amp;</TITLE ><style><b>&amp;</style><script><!--<script></script>--></script>" <>
        "<![CDATA[x]]><svg><![CDATA[a]]]></svg><plaintext></plaintext>&amp;"

    {_, tokens} =
      Modes |> Tokenizer.new({:html, []}) |> Tokenizer.write(input) |> Tokenizer.finish()

    assert tokens |> Enum.reverse() |> html5lib() == [
             ["StartTag", "title", %{}],
             ["Character", "<b>&"],
             ["EndTag", "title"],
             ["StartTag", "style", %{}],
             ["Character", "<b>&amp;"],
             ["EndTag", "style"],
             ["StartTag", "script", %{}],
             ["Character", "<!--<script></script>-->"],
             ["EndTag", "script"],
             ["Comment", "[CDATA[x]]"],
             ["StartTag", "svg", %{}],
             ["Character", "a]"],
             ["EndTag", "svg"],
             ["StartTag", "plaintext", %{}],
             ["Character", "</plaintext>&amp;"]
           ]
  end

  test "an attribute can come two times, and its place includes the case of the name" do
    assert [{:start_tag, 0, 21, "a", [{"b", "1"}, {"b", "2"}, {"c", nil}, {"d", ""}], false}] =
             tokens(["<A b=1 B='2' c d=\"\" >"])
  end

  # Input that is expensive for a parser that reads bytes again.
  test "the cost is linear" do
    chunk = String.duplicate("a", 1_000)
    many = List.duplicate(chunk, 5_000)

    assert [{:comment, 0, _, text}] = tokens(["<!--"] ++ many ++ ["-->"])
    assert byte_size(text) == 5_000_000
    assert [{:markup, 0, 5_000_006}] = tokens(["<a b='"] ++ many)

    assert [{:start_tag, _, _, _, attributes, false}] =
             tokens(["<a", String.duplicate(" b", 100_000), ">"])

    assert length(attributes) == 100_000
    assert [{:text, 0, 300_000, :data, _}] = tokens([String.duplicate("< <", 100_000)])
    assert Characters.text("&#" <> String.duplicate("9", 1_000_000), :data) == "\u{FFFD}"
  end
end
