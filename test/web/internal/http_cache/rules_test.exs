defmodule Web.Internal.HTTPCache.RulesTest do
  # The rules of RFC 9111 for one response and one request, with no clock.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Headers
  alias Web.Internal.HTTPCache.Rules

  # 2026-01-01 00:00:00 GMT.
  @clock 1_767_225_600
  @second System.convert_time_unit(1, :second, :native)

  defp http_date(offset),
    do: Calendar.strftime(DateTime.from_unix!(@clock + offset), "%a, %d %b %Y %H:%M:%S GMT")

  defp times(delay), do: %{requested: -delay * @second, received: 0, clock: @clock}

  # The stored response of a GET request, or `nil`. The options: `:kind`,
  # `:status`, `:caller`, and `:delay` in seconds.
  defp store(fields, opts \\ []) do
    caller = Headers.new(opts[:caller] || [])
    kind = opts[:kind] || :private
    response = {opts[:status] || 200, fields, :http1}
    Rules.store(kind, caller, caller, response, times(opts[:delay] || 0))
  end

  defp stored?(fields, opts \\ []), do: store(fields, opts) != nil

  defp cache_control(value), do: [{"cache-control", value}]

  # The use of the response after `seconds`, for the directives of a request.
  defp decide(item, seconds, directives \\ ""),
    do: Rules.decide(item, Rules.directives(directives), round(seconds * @second))

  describe "Cache-Control" do
    test "has names with no case, arguments, and quoted arguments" do
      assert Rules.directives(nil) == %{}
      assert Rules.directives("") == %{}
      assert Rules.directives(" , ,") == %{}

      assert Rules.directives(~s(Max-Age=5, PUBLIC, no-cache="a, b", s-maxage = 7)) ==
               %{
                 "max-age" => ["5"],
                 "public" => [nil],
                 "no-cache" => ["a, b"],
                 "s-maxage" => ["7"]
               }

      assert Rules.directives(~s(private="", max-stale=)) == %{
               "private" => [""],
               "max-stale" => [""]
             }
    end

    test "keeps each argument of a name" do
      assert %{"max-age" => arguments} = Rules.directives("max-age=5, max-age=1")
      assert Enum.sort(arguments) == ["1", "5"]
    end

    test "a value with a wrong part keeps its other parts" do
      assert %{"no-store" => [nil]} = Rules.directives(~s(="x", a="b, no-store))
      assert %{"no-store" => [nil]} = Rules.directives("max-age=1=2 no-store")
    end

    test "Pragma is for a request with no Cache-Control" do
      directives = &Rules.request_directives(Headers.new(&1))
      assert directives.(%{}) == %{}
      assert directives.(%{"pragma" => "no-cache"}) == %{"no-cache" => [nil]}
      assert directives.(%{"pragma" => "no-store"}) == %{}

      assert directives.(%{"pragma" => "no-cache", "cache-control" => "max-age=1"}) ==
               %{"max-age" => ["1"]}
    end

    property "each value has directives" do
      check all(value <- binary()) do
        assert is_map(Rules.directives(value))
      end
    end
  end

  describe "the store of a response (section 3)" do
    test "needs a freshness or a validator" do
      assert stored?(cache_control("max-age=1"))
      assert stored?([{"etag", ~s("a")}])
      assert stored?([{"last-modified", http_date(-100)}])
      assert stored?([{"expires", http_date(10)}])
      assert stored?(cache_control("max-age=0, stale-while-revalidate=1"))
      refute stored?([])
      refute stored?(cache_control("max-age=0"))
      refute stored?([{"expires", http_date(-10)}])
      # A request can accept this stale response.
      assert stored?([{"age", "5"} | cache_control("max-age=5")])
      refute stored?(cache_control("public"))
    end

    test "refuses no-store, other than with must-understand and a status that it knows" do
      refute stored?(cache_control("max-age=1, no-store"))
      refute stored?(cache_control("no-store") ++ [{"etag", "x"}])
      refute stored?(cache_control("max-age=1") ++ cache_control("no-store"))
      assert stored?(cache_control("max-age=1, no-store, must-understand"))
      refute stored?(cache_control("max-age=1, no-store, must-understand"), status: 299)
    end

    test "refuses a partial response, a 304, a 407, and a 421" do
      for status <- [206, 304, 407, 421],
          do: refute(stored?(cache_control("max-age=100, public"), status: status))
    end

    test "a status that is not heuristically cacheable needs an explicit freshness" do
      for status <- [200, 203, 204, 300, 301, 308, 404, 405, 410, 414, 501],
          do: assert(stored?([{"etag", "x"}], status: status))

      for status <- [201, 299, 302, 303, 307, 400, 403, 500, 503] do
        refute stored?([{"etag", "x"}], status: status)
        assert stored?(cache_control("max-age=1"), status: status)
        assert stored?(cache_control("public") ++ [{"etag", "x"}], status: status)
        assert stored?([{"expires", http_date(1)}], status: status)
      end

      assert stored?(cache_control("private") ++ [{"etag", "x"}], status: 302)
      refute stored?(cache_control("s-maxage=1") ++ [{"etag", "x"}], status: 302)
      assert stored?(cache_control("s-maxage=1"), status: 302, kind: :shared)
    end

    test "a shared cache refuses a response for one user" do
      for fields <- [
            cache_control("max-age=1, private"),
            cache_control(~s(max-age=1, private="set-cookie")),
            [{"set-cookie", "a=b"} | cache_control("max-age=1, public")]
          ] do
        assert stored?(fields, kind: :private)
        refute stored?(fields, kind: :shared)
      end
    end

    test "a shared cache needs a permission for a request with Authorization" do
      caller = %{"authorization" => "Basic YTpi"}
      assert stored?(cache_control("max-age=1"), kind: :private, caller: caller)
      refute stored?(cache_control("max-age=1"), kind: :shared, caller: caller)

      for directive <- ["public", "must-revalidate", "s-maxage=1"],
          do:
            assert(
              stored?(cache_control("max-age=1, " <> directive), kind: :shared, caller: caller)
            )
    end

    test "refuses Vary: *" do
      refute stored?([{"vary", "*"} | cache_control("max-age=1")])
      refute stored?([{"vary", "a"}, {"vary", "b, *"} | cache_control("max-age=1")])
      assert stored?([{"vary", "a"} | cache_control("max-age=1")])
    end

    test "keeps the header fields that are not about the connection" do
      item =
        store([
          {"connection", "x-hop, close"},
          {"x-hop", "1"},
          {"keep-alive", "1"},
          {"transfer-encoding", "chunked"},
          {"proxy-authenticate", "Basic"},
          {"x-end", "2"},
          {"content-type", "a/b"},
          {"cache-control", "max-age=1"}
        ])

      assert item.headers == [
               {"x-end", "2"},
               {"content-type", "a/b"},
               {"cache-control", "max-age=1"}
             ]

      assert %{status: 200, protocol: :http1, body: "", encoded_size: 0} = item
    end

    test "keeps no part of a larger binary" do
      <<_::binary-size(10), value::binary-size(100), _::binary>> = String.duplicate("a", 100_000)
      item = store([{"x-large", value} | cache_control("max-age=1")])
      {_name, kept} = List.keyfind(item.headers, "x-large", 0)
      assert kept == value
      assert :binary.referenced_byte_size(kept) == 100
    end
  end

  describe "the freshness lifetime (section 4.2.1)" do
    test "s-maxage of a shared cache, then max-age, then Expires" do
      fields = [{"expires", http_date(30)} | cache_control("max-age=20, s-maxage=10")]
      assert store(fields, kind: :shared).lifetime == 10
      assert store(fields, kind: :private).lifetime == 20
      assert store([{"expires", http_date(30)}]).lifetime == 30
      assert store([{"expires", http_date(30)}, {"date", http_date(10)}]).lifetime == 20
    end

    test "Expires that is not one date is in the past" do
      for expires <- [[{"expires", "0"}], [{"expires", http_date(5)}, {"expires", http_date(9)}]],
          do: assert(store([{"etag", "x"} | expires]).lifetime == 0)
    end

    test "a directive with more than one value has the smallest one" do
      assert store(cache_control("max-age=9, max-age=3")).lifetime == 3
      assert store([{"etag", "x"} | cache_control("max-age=9, max-age=x")]).lifetime == 0
    end

    test "a value that is not an integer is 0, and a large one has a limit" do
      for value <- ["-1", "1.5", "x", "", "+1"],
          do: assert(store([{"etag", "x"} | cache_control("max-age=" <> value)]).lifetime == 0)

      assert store([{"etag", "x"} | cache_control("max-age")]).lifetime == 0
      assert store(cache_control(~s(max-age="7"))).lifetime == 7

      assert store(cache_control("max-age=" <> String.duplicate("9", 1_000))).lifetime ==
               2_147_483_648
    end

    test "only a private cache has a heuristic lifetime" do
      modified = [{"last-modified", http_date(-1_000)}]
      assert store(modified).lifetime == 100
      assert store(modified, kind: :shared).lifetime == 0
      assert store([{"last-modified", http_date(-100 * 86_400)}]).lifetime == 86_400
      assert store([{"etag", "x"}, {"last-modified", http_date(100)}]).lifetime == 0
      assert store([{"etag", "x"}, {"last-modified", "x"}]).lifetime == 0

      assert store([{"etag", "x"} | modified] ++ cache_control("private"), status: 302).lifetime ==
               0

      assert store(modified ++ cache_control("public"), status: 302).lifetime == 100
    end
  end

  describe "the age (section 4.2.3)" do
    defp age(fields, opts \\ []) do
      Rules.current_age(store(fields ++ cache_control("max-age=1000"), opts), 0)
    end

    test "is the larger one of the two ages" do
      assert age([]) == 0
      assert age([{"age", "5"}]) == 5_000
      assert age([{"date", http_date(-7)}]) == 7_000
      assert age([{"date", http_date(7)}]) == 0
      assert age([{"age", "5"}, {"date", http_date(-7)}]) == 7_000
      assert age([{"age", "9"}, {"date", http_date(-7)}]) == 9_000
      assert age([{"age", "5"}], delay: 4) == 9_000
    end

    test "ignores an Age that is not valid" do
      for value <- ["", "x", "-1", "1.5"], do: assert(age([{"age", value}]) == 0)
      assert age([{"age", "3, 9"}]) == 3_000
      assert age([{"age", "3"}, {"age", "9"}]) == 3_000
      assert age([{"date", "x"}]) == 0
    end

    test "grows with the time in the cache" do
      item = store([{"age", "5"} | cache_control("max-age=1000")])
      assert Rules.current_age(item, 3 * @second) == 8_000

      assert Rules.aged_fields(item, 3 * @second) == [
               {"cache-control", "max-age=1000"},
               {"age", "8"}
             ]
    end
  end

  describe "the use of a stored response" do
    test "is possible while it is fresh" do
      item = store(cache_control("max-age=10"))
      assert decide(item, 9.9) == :use
      assert decide(item, 10) == :validate
    end

    test "no-cache of the response or of the request needs a validation" do
      assert decide(store(cache_control("max-age=10, no-cache")), 0) == :validate
      assert decide(store(cache_control(~s(max-age=10, no-cache="x"))), 0) == :validate
      assert decide(store(cache_control("max-age=10")), 0, "no-cache") == :validate
    end

    test "max-age and min-fresh of the request" do
      item = store(cache_control("max-age=10"))
      assert decide(item, 4, "max-age=5") == :use
      assert decide(item, 6, "max-age=5") == :validate
      assert decide(item, 0, "max-age=0") == :validate
      assert decide(item, 0, "max-age=x") == :validate
      assert decide(item, 4, "min-fresh=5") == :use
      assert decide(item, 6, "min-fresh=5") == :validate
      assert decide(item, 11, "min-fresh=0, max-stale") == :validate
    end

    test "max-stale of the request permits a stale response" do
      item = store(cache_control("max-age=10"))
      assert decide(item, 1_000, "max-stale") == :use
      assert decide(item, 15, "max-stale=5") == :use
      assert decide(item, 16, "max-stale=5") == :validate
      assert decide(item, 16, "max-stale=x") == :validate
      assert decide(item, 16, "max-stale, max-stale=5") == :validate
    end

    test "must-revalidate prohibits a stale response" do
      for {kind, directive} <- [
            {:private, "must-revalidate"},
            {:shared, "must-revalidate"},
            {:shared, "proxy-revalidate"},
            {:shared, "s-maxage=10"}
          ] do
        fields = cache_control("max-age=10, stale-while-revalidate=99, " <> directive)
        item = store(fields, kind: kind)
        assert decide(item, 5) == :use
        assert decide(item, 11) == :validate
        assert decide(item, 11, "max-stale") == :validate
      end

      item = store(cache_control("max-age=10, proxy-revalidate, s-maxage=10"))
      assert decide(item, 11, "max-stale") == :use
    end

    test "stale-while-revalidate permits a refresh in the background" do
      item = store(cache_control("max-age=10, stale-while-revalidate=5"))
      assert decide(item, 9) == :use
      assert decide(item, 12) == :refresh
      assert decide(item, 14.9) == :refresh
      assert decide(item, 15) == :validate
      assert decide(item, 12, "max-age=100") == :validate
      assert decide(item, 12, "max-stale=1") == :refresh
    end
  end

  describe "the key" do
    defp identity(kind, headers), do: Rules.identity(kind, Headers.new(headers))

    test "of a shared cache has each field that can identify the user" do
      assert identity(:shared, %{}) == {:shared, ""}

      assert identity(:shared, %{
               "Accept" => "a/b",
               "accept-language" => "en",
               "Cache-Control" => "max-age=1",
               "User-Agent" => "x"
             }) == {:shared, ""}

      identities =
        for headers <- [
              %{"authorization" => "a"},
              %{"authorization" => "b"},
              %{"cookie" => "a"},
              %{"x-api-key" => "a"},
              %{"x-api-key" => ""},
              %{"host" => "a"},
              %{"x-api-key" => "a", "host" => "a"}
            ],
            do: identity(:shared, headers)

      assert identities == Enum.uniq(identities)
      refute {:shared, ""} in identities
    end

    test "has no value of a header field" do
      {:shared, digest} = identity(:shared, %{"authorization" => "secret"})
      assert byte_size(digest) == 32
    end

    test "of a private cache has the credentials and the host" do
      assert identity(:private, %{"x-api-key" => "a"}) == {:private, ""}

      identities =
        for name <- ["authorization", "cookie", "host"], do: identity(:private, %{name => "a"})

      assert identities == Enum.uniq(identities)
      refute {:private, ""} in identities
    end

    test "has the names in no sequence and with no case" do
      assert identity(:shared, [{"X-A", "1"}, {"x-b", "2"}]) ==
               identity(:shared, [{"X-B", "2"}, {"x-a", "1"}])
    end

    test "Vary gives the names of the fields" do
      assert Rules.vary([]) == []
      assert Rules.vary([{"vary", "B, a,,  b"}, {"vary", "C"}]) == ["a", "b", "c"]
      assert Rules.vary([{"vary", "a, *"}]) == nil
    end

    test "the digest makes a difference between no field and an empty field" do
      digest = &Rules.digest(["a", "b"], Headers.new(&1))
      assert digest.(%{}) == ""

      digests = [
        digest.(%{}),
        digest.(%{"a" => ""}),
        digest.(%{"b" => ""}),
        digest.(%{"a" => "1"})
      ]

      assert digests == Enum.uniq(digests)
      assert Rules.digest(["b", "a"], Headers.new(%{"a" => "1"})) == digest.(%{"a" => "1"})
    end
  end

  describe "the validation (section 4.3)" do
    defp freshen(item, fields, opts \\ []) do
      caller = Headers.new(opts[:caller] || [])
      times = %{requested: 90 * @second, received: 100 * @second, clock: @clock + 100}
      Rules.freshen(item, opts[:kind] || :private, caller, caller, fields, times)
    end

    test "sends the validators of the stored response" do
      fields = [{"etag", ~s(W/"a")}, {"last-modified", http_date(-5)}]
      item = store(fields)

      assert Rules.validators(item) == [
               {"If-None-Match", ~s(W/"a")},
               {"If-Modified-Since", http_date(-5)}
             ]

      assert Rules.validators(store(cache_control("max-age=1"))) == []
    end

    test "gives the stored response the new fields and a new age" do
      fields = [
        {"etag", "x"},
        {"x-old", "1"},
        {"x-new", "1"},
        {"age", "50"},
        {"date", http_date(-50)},
        {"content-length", "3"},
        {"cache-control", "max-age=60"}
      ]

      item = %{store(fields) | body: "abc", encoded_size: 3}
      assert Rules.current_age(item, 100 * @second) == 150_000

      new = [
        {"x-new", "2"},
        {"connection", "close"},
        {"content-length", "0"},
        {"content-encoding", "gzip"},
        {"cache-control", "max-age=70"}
      ]

      assert {:keep, fresh} = freshen(item, new)
      assert %{body: "abc", encoded_size: 3, lifetime: 70, status: 200} = fresh
      assert Rules.current_age(fresh, 100 * @second) == 10_000

      assert Enum.sort(fresh.headers) == [
               {"cache-control", "max-age=70"},
               {"content-length", "3"},
               {"etag", "x"},
               {"x-new", "2"},
               {"x-old", "1"}
             ]
    end

    test "drops a response with a different entity tag" do
      item = store([{"etag", ~s("a")} | cache_control("max-age=1")])
      assert {:keep, _item} = freshen(item, [])
      assert {:keep, _item} = freshen(item, [{"etag", ~s("a")}])
      assert {:keep, _item} = freshen(item, [{"etag", ~s(W/"a")}])
      assert {:drop, _item} = freshen(item, [{"etag", ~s("b")}])
      assert {:drop, _item} = freshen(item, [{"etag", ~s(W/"b")}])
      assert {:drop, _item} = freshen(item, [{"etag", ~s("a")}, {"etag", ~s("b")}])
    end

    test "drops a response that the cache must not store any more" do
      item = store([{"etag", "x"} | cache_control("max-age=1")])
      assert {:drop, %{headers: headers}} = freshen(item, cache_control("no-store"))
      assert {"cache-control", "no-store"} in headers
      assert {:drop, _item} = freshen(item, cache_control("private"), kind: :shared)
      assert {:drop, _item} = freshen(item, [{"vary", "*"}])
    end

    test "the answer to HEAD is for the same representation" do
      item = store([{"etag", "x"}, {"last-modified", http_date(-9)}, {"content-length", "3"}])
      assert Rules.same_representation?(item, [])
      assert Rules.same_representation?(item, [{"etag", "x"}, {"content-length", "3"}])
      refute Rules.same_representation?(item, [{"etag", "y"}])
      refute Rules.same_representation?(item, [{"last-modified", http_date(-8)}])
      refute Rules.same_representation?(item, [{"content-length", "4"}])
    end
  end

  # The rules in the words of the RFC: "a response is fresh if its age has not
  # yet exceeded its freshness lifetime".
  property "a request with no directive gets each fresh response and no stale one" do
    check all(
            lifetime <- integer(0..100),
            age <- integer(0..100),
            time <- integer(0..100),
            kind <- member_of([:shared, :private])
          ) do
      fields = [{"etag", "x"}, {"age", "#{age}"} | cache_control("max-age=#{lifetime}")]
      expected = if lifetime > age + time, do: :use, else: :validate
      assert decide(store(fields, kind: kind), time) == expected
    end
  end
end
