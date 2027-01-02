defmodule Web.Internal.HTML.TreeBuilderTest do
  use ExUnit.Case, async: true

  alias Web.Internal.DOM
  alias Web.Platform.Test, as: PlatformTest

  # The tests of the tree construction stage of web-platform-tests. The tests
  # of a fragment, and those with scripting, do not apply to a `DOMParser`.
  @files ~w(adoption01 adoption02 blocks comments01 doctype01 domjs-unsafe entities01 entities02
    html5test-com inbody01 isindex main-element menuitem-element namespace-sensitivity
    noscript01 pending-spec-changes pending-spec-changes-plain-text-unsafe plain-text-unsafe
    processing-instructions quirks01 ruby scriptdata01 search-element tables01 template tests1
    tests10 tests11 tests12 tests14 tests15 tests16 tests17 tests18 tests19 tests2 tests20 tests21
    tests22 tests23 tests24 tests25 tests26 tests3 tests5 tests6 tests7 tests8 tests9 tricky01
    void-in-phrasing webkit01 webkit02)

  for name <- @files do
    test "the trees of #{name}.dat" do
      cases = cases(unquote(name))
      assert cases != []

      for %{"data" => html, "document" => tree} <- cases do
        assert {html, dump(DOM.parse(html), 0, "| ")} == {html, tree}
      end
    end
  end

  # The element of a fragment, in the format of the tests: `svg path`.
  for name <- @files ++ ~w(foreign-fragment math svg tests_innerHTML_1 tests4) do
    test "the fragments of #{name}.dat" do
      for %{"data" => html, "document-fragment" => context, "document" => tree} <-
            all(unquote(name)) do
        {namespace, element} =
          case String.split(context, " ") do
            ["svg", name] -> {:svg, name}
            ["math", name] -> {:math, name}
            [name] -> {:html, name}
          end

        context = %{
          name: element,
          namespace: namespace,
          attributes: [],
          quirks: :no,
          form: false,
          type: "text/html",
          scope: nil
        }

        {:ok, children} = DOM.parse_content(html, context)
        fragment = DOM.make({:fragment, children}, context)
        assert {html, context, dump(fragment, 0, "| ")} == {html, context, tree}
      end
    end
  end

  defp cases(name),
    do: name |> all() |> Enum.reject(&is_map_key(&1, "document-fragment"))

  defp all(name) do
    "html/syntax/parsing/resources/#{name}.dat"
    |> PlatformTest.tree_file!()
    |> File.read!()
    |> then(&("\n" <> &1))
    |> String.split("\n#data\n")
    |> tl()
    |> Enum.map(&sections/1)
    |> Enum.reject(&is_map_key(&1, "script-on"))
  end

  defp sections(text) do
    names =
      ~r/^#(errors|new-errors|document-fragment|script-off|script-on|document|description)$/m

    ["data" | Regex.split(names, text, include_captures: true)]
    |> Enum.chunk_every(2)
    |> Map.new(fn [name, value] ->
      value =
        if name == "data",
          do: String.replace_suffix(value, "\n", ""),
          else: String.trim(value, "\n")

      {String.trim_leading(name, "#"), value}
    end)
  end

  # The format of the tests: one line for each node.
  defp dump(tree, index, indent) do
    tree |> lines(index, indent) |> List.flatten() |> Enum.join("\n")
  end

  defp lines(tree, index, indent) do
    for child <- DOM.children(tree, index), do: line(tree, child, DOM.item(tree, child), indent)
  end

  defp line(tree, index, {:element, _, _, name, namespace, attributes, _, _}, indent) do
    prefix = if namespace == :html, do: "", else: "#{namespace} "

    attributes =
      attributes
      |> Enum.map(fn {name, value} -> "#{indent}  #{shown(name, namespace)}=\"#{value}\"" end)
      |> Enum.sort()

    content =
      case tree.contents do
        %{^index => content} -> ["#{indent}  content" | lines(content, 0, indent <> "    ")]
        _ -> []
      end

    ["#{indent}<#{prefix}#{name}>", attributes, content, lines(tree, index, indent <> "  ")]
  end

  defp line(_, _, {:text, _, _, data}, indent), do: "#{indent}\"#{data}\""
  defp line(_, _, {:comment, _, _, data}, indent), do: "#{indent}<!-- #{data} -->"

  defp line(_, _, {:processing_instruction, _, _, target, data}, indent),
    do: "#{indent}<?#{target} #{data}?>"

  defp line(_, _, {:doctype, _, _, name, "", ""}, indent), do: "#{indent}<!DOCTYPE #{name}>"

  defp line(_, _, {:doctype, _, _, name, public, system}, indent),
    do: "#{indent}<!DOCTYPE #{name} \"#{public}\" \"#{system}\">"

  # An attribute with a namespace has a space in the place of the colon.
  defp shown(name, namespace) when namespace != :html,
    do:
      String.replace(
        name,
        ~r/^(xlink|xml|xmlns):(?=(actuate|arcrole|href|role|show|title|type|lang|space|xlink)$)/,
        "\\1 "
      )

  defp shown(name, _namespace), do: name
end
