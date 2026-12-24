defmodule Web.HeadersTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.Headers

  describe "new/1" do
    property "creates empty headers safely" do
      check all(empty <- constant(%{})) do
        assert Headers.new(empty).data == %{}
        assert Headers.new().data == %{}
      end
    end

    property "initializes from maps case-insensitively" do
      check all(
              key <- string(:alphanumeric, min_length: 1),
              val <- string(:alphanumeric, min_length: 1)
            ) do
        headers = Headers.new(%{String.upcase(key) => val})
        assert Headers.get(headers, String.downcase(key)) == val
      end
    end

    test "initializes from duplicate tuples by appending values" do
      headers = Headers.new([{"X-Test", "1"}, {"x-test", "2"}])

      assert Headers.get(headers, "X-Test") == "1, 2"
      assert Headers.to_list(headers) == [{"x-test", "1"}, {"x-test", "2"}]
    end

    test "initializes from existing struct idempotently" do
      base = Headers.new(%{"a" => "b"})
      assert Headers.new(base) == base
    end

    test "normalizes atom keys and values" do
      headers = Headers.new(%{key: :val})
      assert Headers.get(headers, "KEY") == "val"
    end

    # The steps "fill" of the Fetch Standard append each pair in its
    # sequence: new/1 gives the headers of append/3, pair by pair.
    property "gives the headers of an append of each pair in its sequence" do
      check all(pairs <- list_of(header_pair(), max_length: 30)) do
        appended =
          Enum.reduce(pairs, Headers.new(), fn {name, value}, headers ->
            Headers.append(headers, name, value)
          end)

        assert Headers.new(pairs) == appended

        assert Headers.new(Map.new(pairs)) ==
                 Enum.reduce(Map.new(pairs), Headers.new(), &append/2)
      end
    end

    test "raises at the first pair that is not valid, as append/3" do
      assert_raise Web.TypeError, ~r/Invalid header name/, fn ->
        Headers.new([{"a", "1"}, {"b c", "2"}, {"d", <<0>>}])
      end

      assert_raise Web.TypeError, ~r/Invalid header value/, fn ->
        Headers.new([{"a", "1"}, {"d", "x\ny"}, {"b c", "2"}])
      end
    end

    # `HeadersInit` is a record or a sequence of sequences: each iterable of
    # pairs is valid.
    test "takes each enumerable of tuples or of lists of two items" do
      pairs = [{"a", "1"}, ["b", 2], {"A", "3"}]

      for source <- [
            pairs,
            Stream.map(pairs, & &1),
            Stream.unfold(pairs, fn
              [pair | rest] -> {pair, rest}
              [] -> nil
            end),
            Web.Iterator.from(pairs),
            Web.URLSearchParams.new(pairs) |> Enum.map(&Tuple.to_list/1)
          ] do
        assert source |> Headers.new() |> Enum.to_list() == [{"a", "1, 3"}, {"b", "2"}]
      end

      form = Enum.into([{"a", "1"}, {"b", "2"}], Web.FormData.new())
      assert form |> Headers.new() |> Enum.to_list() == [{"a", "1"}, {"b", "2"}]
      assert Headers.new([]) == Headers.new()
    end

    test "raises Web.TypeError for a value that is not an enumerable" do
      for source <- [nil, 1, :a, {"a", "1"}, fn -> 1 end, &{&1, "1"}, Web.URL.new("http://a/")] do
        assert_raise Web.TypeError, ~r/Headers must be .* an enumerable of pairs/, fn ->
          Headers.new(source)
        end
      end
    end
  end

  describe "the Collectable of the headers" do
    property "gives the headers of an append of each pair in its sequence" do
      check all(
              start <- list_of(header_pair(), max_length: 10),
              pairs <- list_of({header_pair(), boolean()}, max_length: 20)
            ) do
        start = Headers.new(start)
        tuples = Enum.map(pairs, &elem(&1, 0))

        items =
          Enum.map(pairs, fn {pair, list?} -> if list?, do: Tuple.to_list(pair), else: pair end)

        assert Enum.into(items, start) == Enum.reduce(tuples, start, &append/2)
        assert Enum.into(tuples, Headers.new()) == Headers.new(tuples)
      end
    end

    test "takes a map, headers, and the pairs of a comprehension" do
      headers = Enum.into(%{"A" => 1}, Headers.new([{"a", "0"}]))
      assert Headers.get(headers, "a") == "0, 1"

      source = Headers.new([{"set-cookie", "a=1"}, {"set-cookie", "b=2"}])
      assert Enum.into(source, Headers.new()) == source

      headers = for {name, value} <- [{"A", 1}, {"b", 2}], into: Headers.new(), do: {name, value}
      assert Enum.to_list(headers) == [{"a", "1"}, {"b", "2"}]
    end

    test "raises Web.TypeError for an item that is not valid, with no secret value" do
      for item <- [:a, "secret", ["cookie"], ["cookie", "secret", 1], {"secret"}] do
        for fun <- [&Enum.into([&1], Headers.new()), &Headers.new([&1])] do
          error = assert_raise Web.TypeError, fn -> fun.(item) end
          assert error.message =~ "Each header must be a pair of a name and a value, got:"
          refute error.message =~ "secret"
        end
      end

      assert_raise Web.TypeError, ~r/Invalid header name/, fn ->
        Enum.into([{"b c", "1"}], Headers.new())
      end
    end

    test "keeps the guard of the headers" do
      headers = Web.Response.error().headers
      assert Enum.into([], headers) == headers

      assert_raise Web.TypeError, "The headers are immutable.", fn ->
        Enum.into([{"a", "1"}], headers)
      end
    end

    test "gives the error of the source" do
      assert_raise RuntimeError, "stop", fn ->
        [1] |> Stream.map(fn _item -> raise "stop" end) |> Enum.into(Headers.new())
      end
    end
  end

  describe "the headers of a response of the HTTP client" do
    # The HTTP client gives the field lines of a response in their sequence,
    # with each name in lower case. The values of a name keep their
    # sequence, also when other names come between them.
    property "keep the sequence of the values of each name" do
      check all(lines <- list_of(network_line(), max_length: 40)) do
        headers = Headers.__network__(lines)

        for {name, _value} <- lines do
          assert for({^name, value} <- Headers.to_list(headers), do: value) ==
                   for({^name, value} <- lines, do: value)
        end

        assert map_size(headers.data) == length(Enum.uniq_by(lines, &elem(&1, 0)))
        assert headers.guard == "none"
      end
    end

    test "gives the values of set-cookie in their sequence" do
      lines = [{"set-cookie", "a=1"}, {"x", "y"}, {"set-cookie", "b=2"}, {"set-cookie", "c=3"}]
      assert Headers.get_set_cookie(Headers.__network__(lines)) == ["a=1", "b=2", "c=3"]
    end
  end

  defp append({name, value}, headers), do: Headers.append(headers, name, value)

  defp header_pair do
    tuple({member_of(["a", "A", "b", "B", "set-cookie", "Set-Cookie"]), string(:alphanumeric)})
  end

  defp network_line, do: tuple({member_of(["a", "b", "set-cookie"]), string(:alphanumeric)})

  describe "header operations" do
    test "set/get/has/delete are case-insensitive" do
      headers =
        Headers.new()
        |> Headers.set("X-Test", 1)

      assert Headers.has(headers, "x-test")
      assert Headers.get(headers, "x-test") == "1"
      refute Headers.has(Headers.delete(headers, "X-TEST"), "x-test")
    end

    test "append joins multiple values for get/2" do
      headers =
        Headers.new()
        |> Headers.append("Accept", "text/plain")
        |> Headers.append("accept", "application/json")

      assert Headers.to_list(headers) == [
               {"accept", "text/plain"},
               {"accept", "application/json"}
             ]

      assert Headers.get(headers, "ACCEPT") == "text/plain, application/json"
    end

    test "set replaces appended values" do
      headers =
        Headers.new()
        |> Headers.append("x-test", "1")
        |> Headers.append("x-test", "2")
        |> Headers.set("X-Test", "3")

      assert headers.data == %{"x-test" => ["3"]}
      assert Headers.get(headers, "x-test") == "3"
    end

    test "get_set_cookie returns all set-cookie values" do
      headers =
        Headers.new()
        |> Headers.append("Set-Cookie", "a=1")
        |> Headers.append("set-cookie", "b=2")

      assert Headers.get(headers, "set-cookie") == "a=1, b=2"
      assert Headers.get_set_cookie(headers) == ["a=1", "b=2"]
    end

    # The steps "sort and combine" of the Fetch Standard.
    test "the iteration gives each set-cookie value as a pair, and joins the other values" do
      headers =
        Headers.new([
          {"set-cookie", "b=2"},
          {"x-list", "1"},
          {"Set-Cookie", "a=1"},
          {"x-list", "2"},
          {"accept", "*/*"}
        ])

      expected = [
        {"accept", "*/*"},
        {"set-cookie", "b=2"},
        {"set-cookie", "a=1"},
        {"x-list", "1, 2"}
      ]

      assert Enum.to_list(Headers.entries(headers)) == expected
      assert Enum.to_list(headers) == expected
      assert Enum.count(headers) == 4

      assert Enum.to_list(Headers.keys(headers)) == [
               "accept",
               "set-cookie",
               "set-cookie",
               "x-list"
             ]

      assert Enum.to_list(Headers.values(headers)) == ["*/*", "b=2", "a=1", "1, 2"]
    end

    test "a missing header gives nil (null)" do
      assert Headers.get(Headers.new(), "missing") == nil
    end
  end

  describe "Access behaviour implementation" do
    test "fetch and square-bracket access use normalized lookups" do
      headers = Headers.new(%{"Content-Type" => "text/plain"})

      assert headers["content-type"] == "text/plain"
      assert Headers.fetch(headers, "CONTENT-TYPE") == {:ok, "text/plain"}
      assert headers["missing"] == nil
      assert Headers.fetch(headers, "missing") == :error
    end

    test "get_and_update stores a replacement value" do
      headers = Headers.new()
      {nil, updated} = get_and_update_in(headers["a"], fn current -> {current, "b"} end)

      assert updated["a"] == "b"
    end

    test "get_and_update can pop a value" do
      headers = Headers.new(%{"a" => "b"})
      {"b", updated} = get_and_update_in(headers["a"], fn _ -> :pop end)

      assert updated["a"] == nil
    end

    test "pop removes a value" do
      headers = Headers.new(%{"a" => "b"})
      {"b", updated} = pop_in(headers["a"])

      assert updated["a"] == nil
    end
  end

  describe "iteration" do
    test "entries, keys, and values expose combined iterator views" do
      headers =
        Headers.new()
        |> Headers.append("B", "2")
        |> Headers.append("A", "1")
        |> Headers.append("A", "3")

      assert Enum.to_list(Headers.entries(headers)) == [{"a", "1, 3"}, {"b", "2"}]
      assert Enum.to_list(Headers.keys(headers)) == ["a", "b"]
      assert Enum.to_list(Headers.values(headers)) == ["1, 3", "2"]
    end

    test "Enumerable allows Enum functions directly on headers" do
      headers =
        Headers.new()
        |> Headers.append("A", "1")
        |> Headers.append("A", "2")
        |> Headers.set("B", "3")

      assert Enum.map(headers, fn {name, value} -> {name, value} end) == [
               {"a", "1, 2"},
               {"b", "3"}
             ]

      assert Enum.count(headers) == 2
      assert Enum.member?(headers, {"a", "1, 2"})
    end

    test "Enumerable slice reports unsupported slicing" do
      headers = Headers.new(%{"a" => "1"})
      impl = Enumerable.impl_for!(headers)

      assert impl.slice(headers) == {:error, impl}
    end
  end

  describe "the checks of the Fetch Standard" do
    test "refuse a name that is not an HTTP token, in each function" do
      headers = Headers.new(%{"a" => "1"})

      for name <- ["", "bad name", "a:b", "a\r\n", "é", "a(b", %{}, {"a"}] do
        for fun <- [
              fn -> Headers.new([{name, "x"}]) end,
              fn -> Headers.append(headers, name, "x") end,
              fn -> Headers.set(headers, name, "x") end,
              fn -> Headers.get(headers, name) end,
              fn -> Headers.has(headers, name) end,
              fn -> Headers.delete(headers, name) end
            ] do
          assert_raise Web.TypeError, ~r/Invalid header name/, fun
        end
      end
    end

    test "convert nil to the text \"null\" and a number to its text, as a ByteString" do
      headers = Headers.new([{nil, nil}, {1, 2}])

      assert Enum.to_list(Headers.entries(headers)) == [{"1", "2"}, {"null", "null"}]
      assert Headers.get(headers, nil) == "null"
      assert Headers.has(headers, 1)
      assert headers |> Headers.set(nil, "x") |> Headers.get("null") == "x"
      assert headers |> Headers.append("a", nil) |> Headers.get("a") == "null"
      refute headers |> Headers.delete(nil) |> Headers.has("null")
    end

    test "accept each character of an HTTP token in a name" do
      name = "!#$%&'*+-.^_`|~09AZaz"
      headers = Headers.new([{name, "x"}])
      assert Headers.get(headers, name) == "x"
      assert Enum.to_list(Headers.keys(headers)) == [String.downcase(name)]
    end

    test "refuse a value with a NUL, CR, or LF character" do
      for value <- ["a\r\nb: c", "a\nb", "a\rb", <<"a", 0, "b">>] do
        assert_raise Web.TypeError, ~r/Invalid header value/, fn ->
          Headers.new([{"x-test", value}])
        end

        assert_raise Web.TypeError, ~r/Invalid header value/, fn ->
          Headers.set(Headers.new(), "x-test", value)
        end
      end

      assert_raise Web.TypeError, ~r/Invalid header value/, fn ->
        Headers.new([{"x-test", %{}}])
      end
    end

    test "remove the HTTP whitespace at the two ends of a value" do
      headers = Headers.new([{"x-test", " \t\r\n a  b \n\r\t "}, {"x-empty", " \t "}])
      assert Headers.get(headers, "x-test") == "a  b"
      assert Headers.get(headers, "x-empty") == ""
    end

    test "accept a value that is a number or an atom" do
      headers = Headers.new([{"content-length", 12}, {"x-flag", true}])
      assert Headers.get(headers, "content-length") == "12"
      assert Headers.get(headers, "x-flag") == "true"
    end

    test "append the values of map keys that are the same name" do
      headers = Headers.new(%{"X-Test" => "1", "x-test" => "2"})
      assert Headers.get(headers, "x-test") |> String.split(", ") |> Enum.sort() == ["1", "2"]
    end

    test "refuse input that is not a collection of pairs" do
      assert_raise Web.TypeError, ~r/Each header must be a pair/, fn ->
        Headers.new(["a"])
      end

      assert_raise Web.TypeError, ~r/Headers must be/, fn -> Headers.new(dynamic("a: b")) end
    end

    # The input can have a value with credentials: the message shows its
    # type.
    test "the message of an error for input that is not a collection of pairs gives its type" do
      for {input, type} <- [
            {["authorization: secret"], "a bitstring"},
            {[{"cookie", "secret", "x"}], "a tuple"},
            {[%{"cookie" => "secret"}], "a map"},
            {[7], "7"}
          ] do
        error = assert_raise Web.TypeError, fn -> Headers.new(input) end
        assert error.message == "Each header must be a pair of a name and a value, got: #{type}"
      end

      for {input, type} <- [{"cookie: secret", "a bitstring"}, {{"cookie", "secret"}, "a tuple"}] do
        error = assert_raise Web.TypeError, fn -> Headers.new(dynamic(input)) end
        assert error.message =~ "got: #{type}"
        refute error.message =~ "secret"
      end
    end

    test "the message of an error shows no value of a field with credentials" do
      for name <- ["Authorization", "proxy-authorization", "COOKIE", "Set-Cookie"],
          value <- ["Bearer secret\nX-Injected: 1", <<"secret", 0>>, %{token: "secret"}] do
        for fun <- [
              fn -> Headers.new([{name, value}]) end,
              fn -> Headers.set(Headers.new(), name, value) end,
              fn -> Headers.append(Headers.new(), name, value) end
            ] do
          error = assert_raise Web.TypeError, fun
          assert error.message == ~s(Invalid header value: "[REDACTED]")
        end
      end

      # The value of another field shows.
      error = assert_raise Web.TypeError, fn -> Headers.new([{"x-test", "a\nb"}]) end
      assert error.message == ~s(Invalid header value: "a\\nb")
      error = assert_raise Web.TypeError, fn -> Headers.new([{"x-test", {:a}}]) end
      assert error.message == "Invalid header value: a tuple"
    end

    property "the message of an error has no value of a field with credentials, in each case" do
      name =
        member_of(["authorization", "proxy-authorization", "cookie", "set-cookie"])
        |> bind(fn name ->
          name
          |> String.length()
          |> then(&list_of(boolean(), length: &1))
          |> map(&case_of(name, &1))
        end)

      check all(
              name <- name,
              secret <- string(:alphanumeric, min_length: 8),
              forbidden <- member_of(["\n", "\r", <<0>>]),
              prefix <- string([0x21..0x7E])
            ) do
        error =
          assert_raise Web.TypeError, fn ->
            Headers.new([{name, prefix <> secret <> forbidden <> "x"}])
          end

        refute error.message =~ secret
      end
    end

    property "a valid name and value are kept, with the name in lowercase" do
      token = string([?a..?z, ?A..?Z, ?0..?9, ?-, ?_], min_length: 1)
      value = string([0x21..0x7E], min_length: 1)

      check all(name <- token, value <- value) do
        headers = Headers.new([{name, value}])
        assert Headers.get(headers, name) == value
        assert Headers.has(headers, String.upcase(name))
        assert Enum.to_list(headers) == [{String.downcase(name), value}]
      end
    end

    property "each text is accepted with the standard result, or raises TypeError" do
      check all(name <- string(:printable), value <- string(:printable)) do
        try do
          Headers.new([{name, value}])
        rescue
          error in Web.TypeError -> assert error.message =~ "Invalid header"
        else
          headers ->
            [{stored_name, stored_value}] = Enum.to_list(headers)
            assert stored_name == String.downcase(name, :ascii)
            assert stored_value == String.trim(value, " ") |> trim_http_whitespace()
            refute stored_value =~ ~r/[\0\r\n]/
        end
      end
    end

    defp trim_http_whitespace(value) do
      value
      |> String.replace(~r/\A[\t\n\r ]+/, "")
      |> String.replace(~r/[\t\n\r ]+\z/, "")
    end
  end

  describe "the guard \"immutable\"" do
    # The token characters of RFC 9110 for a header name.
    defp token,
      do: string(Enum.concat([?a..?z, ?A..?Z, ?0..?9, ~c"!#$%&'*+-.^_`|~"]), min_length: 1)

    # The responses of the Fetch Standard with the guard "immutable".
    defp immutable_headers do
      [
        Web.Response.error().headers,
        Web.Response.redirect("https://example.com/").headers,
        Web.Response.__network__(status: 200, headers: Headers.__network__([{"a", "1"}])).headers
      ]
    end

    property "refuses each change, and a copy of the headers accepts it" do
      check all(name <- token(), value <- string(:alphanumeric)) do
        for headers <- immutable_headers() do
          assert headers.guard == "immutable"

          for change <- [
                &Headers.append(&1, name, value),
                &Headers.set(&1, name, value),
                &Headers.delete(&1, name),
                &put_in(&1[name], value),
                &Headers.pop(&1, name)
              ] do
            assert_raise Web.TypeError, "The headers are immutable.", fn -> change.(headers) end
          end

          copy = Headers.new(headers)
          assert copy.guard == "none"
          assert copy |> Headers.append(name, value) |> Headers.get(name) =~ value
        end
      end
    end

    test "examines the name and the value before the guard, as the Fetch Standard" do
      headers = Web.Response.error().headers

      assert_raise Web.TypeError, ~r/Invalid header name/, fn ->
        Headers.append(headers, "bad name", "x")
      end

      assert_raise Web.TypeError, ~r/Invalid header value/, fn ->
        Headers.set(headers, "x", "a\nb")
      end

      assert_raise Web.TypeError, ~r/Invalid header name/, fn -> Headers.delete(headers, "") end
    end

    test "is not in the headers of a response, a request, or a JSON response" do
      for headers <- [
            Web.Response.new("x").headers,
            Web.Response.json(%{}).headers,
            Web.Request.new("https://example.com").headers,
            Web.Response.new(nil, headers: Web.Response.error().headers).headers
          ] do
        assert headers.guard == "none"
        assert %Headers{} = Headers.append(headers, "x", "1")
      end
    end

    test "stays in the clone of a response" do
      {original, clone} = Web.Response.clone(Web.Response.redirect("https://example.com/"))
      assert original.headers.guard == "immutable"
      assert clone.headers.guard == "immutable"
    end
  end

  describe "inspect" do
    test "redacts sensitive header values" do
      output =
        Headers.new(%{
          "authorization" => "secret",
          "cookie" => "a=1",
          "set-cookie" => "b=2",
          "proxy-authorization" => "token",
          "x-safe" => "ok"
        })
        |> Kernel.inspect()

      assert output =~ "[REDACTED]"
      refute output =~ "secret"
      refute output =~ "a=1"
      refute output =~ "b=2"
      refute output =~ "token"
      assert output =~ "ok"
    end

    test "shows no password of a URL in location, content-location, and referer" do
      headers =
        Headers.new([
          {"Location", "https://user:secret@example.com/a"},
          {"content-location", "//user:secret@example.com/"},
          {"referer", "https://example.com/"},
          {"referer", "https://u:secret@h/"},
          {"x-url", "https://u:visible@h/"}
        ])

      output = inspect(headers)
      refute output =~ "secret"
      assert output =~ ~s({"location", "https://user:[REDACTED]@example.com/a"})
      assert output =~ ~s({"content-location", "//user:[REDACTED]@example.com/"})
      assert output =~ ~s({"referer", "https://example.com/, https://u:[REDACTED]@h/"})
      assert output =~ ~s({"x-url", "https://u:visible@h/"})
      assert Headers.get(headers, "location") == "https://user:secret@example.com/a"
      assert Headers.get(headers, "referer") == "https://example.com/, https://u:secret@h/"
    end

    # The value has `user:S3CR3T@` after its slashes. A tab in the slashes
    # goes away in the URL parser. A port that is not valid makes a text
    # that the URL parser refuses. The text `S3CR3T` is a password when the
    # URL parser finds it with a valid port and with a base: else it is in
    # a path, for example after `foo:\\\\`.
    property "shows no password of a URL in a value of location, content-location, or referer" do
      check all(
              name <- member_of(["location", "Content-Location", "REFERER"]),
              scheme <- member_of(["https:", "HTTP:", "ws:", "foo:", ""]),
              slashes <- member_of(["//", "/\t/", "\\\\", "\t//"]),
              user <- string(?a..?z, max_length: 3),
              before <- member_of([[], ["https://example.com/"], ["/relative"]]),
              tail <- member_of(["", "/", "/a@b", "\\x@y", ":99999/", "?q@r"])
            ) do
        value = scheme <> slashes <> user <> ":S3CR3T@example.com" <> tail
        headers = Headers.new(Enum.map(before ++ [value], &{name, &1}))
        output = headers |> inspect() |> String.replace("\\t", "")
        if password?(value), do: refute(output =~ "S3CR3T")
        # The value has no whitespace at its start in the headers.
        assert Headers.get(headers, name) == Enum.join(before ++ [String.trim(value)], ", ")
      end
    end
  end

  defp password?(value) do
    value = String.replace(value, ":99999", ":80")

    Enum.any?([nil, "http://b/", "foo://b/"], fn base ->
      match?(%Web.URL{password: "S3CR3T"}, Web.URL.parse(value, base))
    end)
  end

  # The name with each letter in upper case where the flag is true.
  defp case_of(name, flags) do
    name
    |> String.graphemes()
    |> Enum.zip(flags)
    |> Enum.map_join(fn {char, upper?} -> if upper?, do: String.upcase(char), else: char end)
  end

  # ---------------------------------------------------------------------------
  # A model of the header list: a plain list of {name, value} in sequence
  # ---------------------------------------------------------------------------

  # The struct keeps the values of a name in the reverse sequence, thus
  # `append/3` costs constant time. Each result must be the result of the
  # plain list of the Fetch Standard.
  describe "the header list as a plain list" do
    defp header_operation do
      name = member_of(~w(a B b Cookie set-cookie Set-Cookie Authorization location))
      value = string(:alphanumeric, max_length: 6)

      one_of([
        tuple({constant(:append), name, value}),
        tuple({constant(:set), name, value}),
        tuple({constant(:delete), name})
      ])
    end

    # An item of the model is `{lower_name, name, value}`. The steps "append":
    # "If list contains name, then set name to the first such header's name."
    defp model_apply({:append, name, value}, list) do
      lower = String.downcase(name)

      case List.keyfind(list, lower, 0) do
        {_lower, first, _value} -> list ++ [{lower, first, value}]
        nil -> list ++ [{lower, name, value}]
      end
    end

    # "set": the first header with the name gets the value, and the others
    # go away. With no such header, the pair goes at the end.
    defp model_apply({:set, name, value}, list) do
      lower = String.downcase(name)

      case Enum.split_while(list, &(elem(&1, 0) != lower)) do
        {before, []} ->
          before ++ [{lower, name, value}]

        {before, [{_lower, first, _value} | rest]} ->
          before ++ [{lower, first, value} | Enum.reject(rest, &(elem(&1, 0) == lower))]
      end
    end

    defp model_apply({:delete, name}, list) do
      lower = String.downcase(name)
      Enum.reject(list, &(elem(&1, 0) == lower))
    end

    defp headers_apply({:append, name, value}, headers), do: Headers.append(headers, name, value)
    defp headers_apply({:set, name, value}, headers), do: Headers.set(headers, name, value)
    defp headers_apply({:delete, name}, headers), do: Headers.delete(headers, name)

    defp model_values(list, name), do: for({^name, value} <- list, do: value)

    defp model_fields(model) do
      for {lower, name} <-
            model |> Enum.map(&{elem(&1, 0), elem(&1, 1)}) |> Enum.uniq() |> Enum.sort(),
          values = for({^lower, ^name, value} <- model, do: value),
          value <-
            if(lower == "set-cookie", do: values, else: [Enum.join(values, separator(lower))]) do
        {name, value}
      end
    end

    defp separator("cookie"), do: "; "
    defp separator(_name), do: ", "

    # "sort and combine".
    defp model_entries(list) do
      list
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.flat_map(fn
        "set-cookie" -> for value <- model_values(list, "set-cookie"), do: {"set-cookie", value}
        name -> [{name, Enum.join(model_values(list, name), ", ")}]
      end)
    end

    property "each operation gives the results of the plain list" do
      check all(operations <- list_of(header_operation(), max_length: 30), max_runs: 300) do
        {headers, model} =
          Enum.reduce(operations, {Headers.new(), []}, fn operation, {headers, model} ->
            {headers_apply(operation, headers), model_apply(operation, model)}
          end)

        list = for {lower, _name, value} <- model, do: {lower, value}
        names = for {_lower, name, value} <- model, do: {name, value}

        for name <- ["a", "b", "cookie", "set-cookie", "authorization", "location", "x"] do
          values = model_values(list, name)

          assert Headers.get(headers, name) ==
                   if(values == [], do: nil, else: Enum.join(values, ", "))

          assert Headers.has(headers, name) == (values != [])
        end

        assert Headers.get_set_cookie(headers) == model_values(list, "set-cookie")
        assert Headers.to_list(headers) == Enum.sort_by(list, &elem(&1, 0))
        assert Enum.to_list(headers) == model_entries(list)

        assert headers |> Headers.keys() |> Enum.to_list() ==
                 Enum.map(model_entries(list), &elem(&1, 0))

        assert headers |> Headers.values() |> Enum.to_list() ==
                 Enum.map(model_entries(list), &elem(&1, 1))

        assert Enum.count(headers) == length(model_entries(list))

        # The fields on the network: the names in the case of the header list,
        # and one field for the values of a name. A `Headers` as the init is
        # an iterable, whose names are in lower case.
        assert Headers.__fields__(headers, Headers.to_list(headers)) == model_fields(model)

        assert Headers.new(names) == headers
        assert Headers.__copy__(headers) == headers
        assert Headers.new(headers) == Headers.new(list)

        shown =
          for {name, value} <- model_entries(list) do
            if name in ["authorization", "cookie", "set-cookie"],
              do: {name, "[REDACTED]"},
              else: {name, value}
          end

        assert inspect(headers) == "#Web.Headers<" <> inspect(shown) <> ">"
      end
    end
  end
end
