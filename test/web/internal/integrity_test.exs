defmodule Web.Internal.IntegrityTest do
  # The algorithms of W3C Subresource Integrity for the integrity metadata
  # of a request: "parse metadata", "get the strongest metadata from set",
  # and "do bytes match metadataList?".
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.Integrity

  defp digest(algorithm, bytes), do: algorithm |> :crypto.hash(bytes) |> Base.encode64()
  defp item(algorithm, bytes), do: "#{algorithm}-#{digest(algorithm, bytes)}"

  describe "parse/1" do
    test "gives the items with a known algorithm, in their sequence" do
      assert Integrity.parse("sha256-a sha384-b\tsha512-c\n") ==
               [{"sha256", "a"}, {"sha384", "b"}, {"sha512", "c"}]
    end

    test "ignores the case of a letter of the algorithm" do
      assert Integrity.parse("SHA256-a Sha512-B") == [{"sha256", "a"}, {"sha512", "B"}]
    end

    test "removes the options after \"?\"" do
      assert Integrity.parse("sha256-abc?foo sha384-d?x?y") == [
               {"sha256", "abc"},
               {"sha384", "d"}
             ]
    end

    test "removes the items with no known algorithm" do
      assert Integrity.parse("md5-a sha1-b sha-256-c sha256 x - sha512-d") ==
               [{"sha256", ""}, {"sha512", "d"}]

      assert Integrity.parse("") == []
      assert Integrity.parse("  \t ") == []
    end

    test "keeps each \"-\" of a value in base64url" do
      assert Integrity.parse("sha256-a-b_c") == [{"sha256", "a-b_c"}]
    end
  end

  describe "strongest/1" do
    test "gives the items of the strongest algorithm" do
      items = [{"sha256", "a"}, {"sha512", "b"}, {"sha384", "c"}, {"sha512", "d"}]
      assert Integrity.strongest(items) == [{"sha512", "b"}, {"sha512", "d"}]
      assert Integrity.strongest([{"sha256", "a"}]) == [{"sha256", "a"}]
    end
  end

  describe "bytes_match?/2" do
    test "is true for a digest of the bytes, for each algorithm" do
      for algorithm <- [:sha256, :sha384, :sha512] do
        assert Integrity.bytes_match?("body", item(algorithm, "body"))
        refute Integrity.bytes_match?("other", item(algorithm, "body"))
      end
    end

    test "uses only the strongest algorithm" do
      # A good digest of a weaker algorithm does not help.
      metadata = item(:sha256, "body") <> " sha512-" <> digest(:sha512, "other")
      refute Integrity.bytes_match?("body", metadata)

      # One good digest of the strongest algorithm is sufficient.
      metadata = "sha512-#{digest(:sha512, "other")} #{item(:sha512, "body")} sha256-x"
      assert Integrity.bytes_match?("body", metadata)
    end

    test "is true for metadata with no known algorithm" do
      for metadata <- ["", "md5-abc", "sha1-#{digest(:sha, "body")}", "not metadata"] do
        assert Integrity.bytes_match?("body", metadata)
      end
    end

    test "accepts a digest with no padding, or in base64url" do
      # The digest of "b1" in base64 has "+" and "/", and its padding.
      encoded = digest(:sha256, "b1")
      assert String.ends_with?(encoded, "=")
      assert String.contains?(encoded, "+") and String.contains?(encoded, "/")
      bare = String.trim_trailing(encoded, "=")
      url = Base.url_encode64(:crypto.hash(:sha256, "b1"), padding: false)

      for value <- [encoded, bare, url, url <> "="] do
        assert Integrity.bytes_match?("b1", "sha256-" <> value)
        refute Integrity.bytes_match?("b2", "sha256-" <> value)
      end
    end

    test "compares the digest with the case of each letter" do
      value = digest(:sha256, "body")
      changed = String.upcase(value)
      assert changed != value
      refute Integrity.bytes_match?("body", "sha256-" <> changed)
    end

    test "ignores the options of an item" do
      assert Integrity.bytes_match?("body", item(:sha384, "body") <> "?ct=application/javascript")
    end
  end

  property "the bytes match their own digest, and no digest of different bytes" do
    check all(
            bytes <- binary(),
            other <- binary(),
            algorithm <- member_of([:sha256, :sha384, :sha512]),
            weaker <- member_of([nil, "sha256-AAAA", "md5-x"])
          ) do
      metadata = Enum.join(Enum.reject([weaker, item(algorithm, bytes)], &is_nil/1), " ")

      assert Integrity.bytes_match?(bytes, metadata)
      assert Integrity.bytes_match?(other, metadata) == (other == bytes)
    end
  end

  # The calls of `:crypto.hash/2` of a new process that runs `fun`, and the
  # result of `fun`.
  defp hash_calls(fun) do
    test = self()
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        receive do
          ^tag -> send(test, {tag, fun.()})
        end
      end)

    pattern = {:crypto, :hash, 2}
    :erlang.trace_pattern(pattern, true, [:local])
    on_exit(fn -> :erlang.trace_pattern(pattern, false, [:local]) end)
    :erlang.trace(pid, true, [:call, {:tracer, test}])
    send(pid, tag)
    assert_receive {^tag, result}, 5_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
    delivered = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^delivered}, 5_000
    {count_hash_calls(pid, 0), result}
  end

  defp count_hash_calls(pid, count) do
    receive do
      {:trace, ^pid, :call, {:crypto, :hash, _arguments}} -> count_hash_calls(pid, count + 1)
    after
      0 -> count
    end
  end

  # The steps before the change: each item of the strongest algorithm
  # compares its own digest of the bytes.
  defp match_each_item?(bytes, metadata) do
    case Integrity.parse(metadata) do
      [] ->
        true

      items ->
        Enum.any?(Integrity.strongest(items), fn {algorithm, value} ->
          actual = Base.encode64(:crypto.hash(String.to_existing_atom(algorithm), bytes))
          expected = value |> String.replace(["-", "_"], &%{"-" => "+", "_" => "/"}[&1])
          String.trim_trailing(actual, "=") == String.trim_trailing(expected, "=")
        end)
    end
  end

  # Audit L-25: 400 items against 1 MB took 634 ms, one digest for each
  # item.
  test "makes one digest of the bytes for the items of the strongest algorithm" do
    bad = "sha512-" <> digest(:sha512, "other")
    metadata = Enum.map_join(1..400, " ", fn _item -> bad end) <> " sha256-x"
    assert hash_calls(fn -> Integrity.bytes_match?("body", metadata) end) == {1, false}

    metadata = metadata <> " " <> item(:sha512, "body")
    assert hash_calls(fn -> Integrity.bytes_match?("body", metadata) end) == {1, true}
    assert hash_calls(fn -> Integrity.bytes_match?("body", "md5-x") end) == {0, true}
  end

  property "one digest, and the result of a digest for each item" do
    algorithm = member_of([:sha256, :sha384, :sha512])

    entry =
      one_of([
        map(algorithm, &item(&1, "body")),
        map(tuple({algorithm, binary(max_length: 4)}), fn {name, bytes} -> item(name, bytes) end),
        member_of(["md5-x", "sha256-", "sha512-AA==", "SHA384-?x"])
      ])

    check all(entries <- list_of(entry, max_length: 6)) do
      metadata = Enum.join(entries, " ")
      expected = match_each_item?("body", metadata)
      calls = if Integrity.parse(metadata) == [], do: 0, else: 1
      assert hash_calls(fn -> Integrity.bytes_match?("body", metadata) end) == {calls, expected}
    end
  end
end
