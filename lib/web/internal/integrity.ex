defmodule Web.Internal.Integrity do
  @moduledoc false

  # The algorithms of W3C Subresource Integrity that the step "main fetch"
  # of the Fetch Standard uses for the integrity metadata of a request:
  # "parse metadata", "get the strongest metadata from set", and "do bytes
  # match metadataList?".
  #
  # The metadata is a list of items with spaces between them. An item is
  # an algorithm, `-`, the base64 digest of the bytes, and options after
  # `?`, which have no effect. The algorithms are `sha256`, `sha384`, and
  # `sha512`, with no change for the case of a letter. An item with a
  # different algorithm goes away. The bytes must match one digest of the
  # strongest algorithm of the list. A list with no known algorithm has no
  # check.
  #
  # As in the browsers and in undici, a digest can also be in base64url
  # (RFC 4648, section 5), and its padding `=` can go away. Thus the value
  # of an item is the text after its first `-`: a value in base64url can
  # have `-`.

  # The known algorithms, from the weakest to the strongest.
  @algorithms %{"sha256" => {:sha256, 1}, "sha384" => {:sha384, 2}, "sha512" => {:sha512, 3}}

  # ASCII whitespace of the Infra Standard.
  @whitespace [" ", "\t", "\n", "\f", "\r"]

  @typedoc "An item of the metadata: the algorithm in lower case, and the digest."
  @type item :: {String.t(), String.t()}

  @doc """
  "Do bytes match metadataList?": `true` when the bytes match a digest of
  the strongest algorithm of the metadata, or when the metadata has no
  known algorithm.
  """
  # The items of the strongest metadata have one algorithm: the digest of
  # the bytes is made one time, and each item compares its value with it.
  # Thus the cost is one digest and a linear scan of the metadata, also for
  # many items.
  @spec bytes_match?(binary(), String.t()) :: boolean()
  def bytes_match?(bytes, metadata) when is_binary(bytes) and is_binary(metadata) do
    case parse(metadata) do
      [] ->
        true

      items ->
        [{algorithm, _value} | _items] = strongest = strongest(items)
        {hash, _rank} = Map.fetch!(@algorithms, algorithm)
        actual = hash |> :crypto.hash(bytes) |> Base.encode64(padding: false)
        Enum.any?(strongest, &digest_match?(&1, actual))
    end
  end

  @doc "\"Parse metadata\": the items with a known algorithm, in their sequence."
  @spec parse(String.t()) :: [item()]
  def parse(metadata) do
    for item <- String.split(metadata, @whitespace, trim: true),
        [expression | _options] = String.split(item, "?", parts: 2),
        {algorithm, value} = algorithm_and_value(expression),
        Map.has_key?(@algorithms, algorithm),
        do: {algorithm, value}
  end

  defp algorithm_and_value(expression) do
    case String.split(expression, "-", parts: 2) do
      [algorithm, value] -> {String.downcase(algorithm, :ascii), value}
      [algorithm] -> {String.downcase(algorithm, :ascii), ""}
    end
  end

  @doc "\"Get the strongest metadata from set\": the items of the strongest algorithm."
  @spec strongest([item()]) :: [item()]
  def strongest(items) do
    best = items |> Enum.map(&rank/1) |> Enum.max()
    Enum.filter(items, &(rank(&1) == best))
  end

  defp rank({algorithm, _value}), do: @algorithms |> Map.fetch!(algorithm) |> elem(1)

  # The comparison is case-sensitive. A digest in base64url has `-` and `_`
  # in the place of `+` and `/`. `actual` is the base64 digest of the
  # bytes, with no padding.
  defp digest_match?({_algorithm, value}, actual) do
    expected = value |> String.trim_trailing("=") |> String.replace(["-", "_"], &base64_char/1)
    actual == expected
  end

  defp base64_char("-"), do: "+"
  defp base64_char("_"), do: "/"
end
