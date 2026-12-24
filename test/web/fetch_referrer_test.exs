defmodule Web.FetchReferrerTest do
  # The header `Referer` of a request: the options `:referrer` and
  # `:referrer_policy`, and the header `Referrer-Policy` of a redirect. The
  # expected values come from Referrer Policy (W3C), and the redirects from
  # `fetch/api/redirect/redirect-referrer.any.js` of WPT.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Internal.Referrer
  alias Web.Test.RequestServer

  @full "https://a.example/path/x?query=1"
  @origin "https://a.example/"

  # The referrer for a request to the same origin, to a different origin,
  # and to a URL that is not trustworthy from one that is.
  @table %{
    "no-referrer" => {nil, nil, nil},
    "no-referrer-when-downgrade" => {:full, :full, nil},
    "same-origin" => {:full, nil, nil},
    "origin" => {:origin, :origin, :origin},
    "strict-origin" => {:origin, :origin, nil},
    "origin-when-cross-origin" => {:full, :origin, :origin},
    "strict-origin-when-cross-origin" => {:full, :origin, nil},
    "unsafe-url" => {:full, :full, :full},
    # The default policy.
    "" => {:full, :origin, nil}
  }

  defp determine(url, referrer, policy) do
    url
    |> Request.new(referrer: referrer, referrer_policy: policy)
    |> Referrer.determine()
    |> Map.fetch!(:referrer)
  end

  defp text(nil, _full, _origin), do: ""
  defp text(:full, full, _origin), do: full
  defp text(:origin, _full, origin), do: origin

  describe "the referrer of a request" do
    test "is the referrer of the table for each policy" do
      assert @table |> Map.keys() |> Enum.sort() == Enum.sort(["" | Referrer.policies()])

      for {policy, {same, cross, downgrade}} <- @table do
        for {url, expected} <- [
              {"https://a.example/other", same},
              {"https://a.example:443/", same},
              {"https://b.example/", cross},
              {"https://a.example:444/", cross},
              # An address of the machine is trustworthy.
              {"http://127.1.2.3/", cross},
              {"http://[::1]/", cross},
              {"http://a.example/", downgrade},
              {"http://b.example/", downgrade},
              {"http://128.0.0.1/", downgrade},
              {"http://[::2]/", downgrade},
              # The system gives the address of the name.
              {"http://localhost/", downgrade}
            ] do
          assert {policy, url, determine(url, @full, policy)} ==
                   {policy, url, text(expected, @full, @origin)}
        end

        # A referrer that is not trustworthy has no downgrade, and an address
        # of the machine is trustworthy.
        for {referrer, url, expected} <- [
              {"http://a.example/path", "http://a.example/", same},
              {"http://a.example/path", "http://b.example/", cross},
              {"http://a.example/path", "https://a.example/", cross},
              {"http://127.0.0.1/path", "http://b.example/", downgrade}
            ] do
          origin = String.replace_suffix(referrer, "path", "")
          assert determine(url, referrer, policy) == text(expected, referrer, origin)
        end
      end
    end

    test "has no user name, no password, and no fragment" do
      for {policy, {same, cross, _downgrade}} <- @table do
        referrer = "https://user:secret@a.example/path/x?query=1#fragment"
        assert determine("https://a.example/", referrer, policy) == text(same, @full, @origin)
        assert determine("https://b.example/", referrer, policy) == text(cross, @full, @origin)
      end
    end

    test "is the origin for a URL that is longer than 4096" do
      at_limit = @origin <> String.duplicate("a", 4096 - byte_size(@origin))

      for {policy, {same, _cross, _downgrade}} <- @table do
        assert determine(@origin, at_limit, policy) == text(same, at_limit, @origin)
        assert determine(@origin, at_limit <> "a", policy) == text(same, @origin, @origin)
      end
    end

    # "client" is the URL of a document or of a worker, which a library does
    # not have. A URL with a different scheme does not go to a server.
    test "is no referrer for the client and for a URL that is not an HTTP(S) URL" do
      for policy <- Map.keys(@table),
          referrer <- [
            "",
            "about:client",
            "about:blank",
            "data:,a",
            "blob:https://a.example/x",
            "file:///home/user/a.html",
            "ws://a.example/"
          ] do
        assert determine(@origin, referrer, policy) == ""
      end
    end

    # A URL of the request list: the referrer comes from the referrer of the
    # URL before, thus it never gets longer.
    property "of a next URL comes from the referrer of the URL before" do
      check all(
              policies <- list_of(member_of(Map.keys(@table)), min_length: 1, max_length: 5),
              urls <-
                list_of(
                  member_of(["https://a.example/", "https://b.example/", "http://a.example/"]),
                  length: length(policies)
                )
            ) do
        policies
        |> Enum.zip(urls)
        |> Enum.reduce(@full, fn {policy, url}, referrer ->
          next = determine(url, referrer, policy)
          assert next in [@full, @origin, ""]
          assert byte_size(next) <= byte_size(referrer)
          next
        end)
      end
    end
  end

  describe "the policy of a redirect" do
    test "is the last policy of the header, or the policy of the request" do
      for {values, expected} <- [
            {[], "origin"},
            {[""], "origin"},
            {["unknown"], "origin"},
            {["unsafe-url"], "unsafe-url"},
            {["Unsafe-URL"], "unsafe-url"},
            {["no-referrer, unsafe-url"], "unsafe-url"},
            {["same-origin,\t unknown ,"], "same-origin"},
            {["no-referrer", "strict-origin"], "strict-origin"}
          ] do
        fields = [{"location", "/"} | Enum.map(values, &{"referrer-policy", &1})]
        assert Referrer.policy_on_redirect(fields, "origin") == expected
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The header on the network
  # ---------------------------------------------------------------------------

  # `/to?LOCATION` is a redirect to the location, and `/to?LOCATION&POLICY`
  # has the policy in its header `Referrer-Policy`.
  defp answer("/to?" <> query) do
    {location, policy} =
      case String.split(query, "&") do
        [location] -> {location, ""}
        [location, policy] -> {location, "referrer-policy: #{policy}\r\n"}
      end

    "HTTP/1.1 302 Found\r\nlocation: #{location}\r\n#{policy}content-length: 0\r\n\r\n"
  end

  defp answer(_target), do: "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"

  defp server, do: "http://127.0.0.1:#{RequestServer.start(&answer/1)}"

  # The values of `Referer` of each request of the fetch.
  defp referers(url, options, count \\ 1) do
    assert await(fetch(url, options)).status == 200

    for _request <- 1..count do
      assert_receive {:request, _number, %{fields: fields}}, 5_000
      for {"referer", value} <- fields, do: value
    end
  end

  describe "the header Referer" do
    test "has the referrer, and no header goes for no referrer" do
      url = server()
      referrer = url <> "/page?a=1"

      assert referers(url, referrer: referrer) == [[referrer]]
      assert referers(url, referrer: referrer <> "#fragment") == [[referrer]]
      assert referers(url, referrer: referrer, referrer_policy: "origin") == [[url <> "/"]]
      assert referers(url, referrer: "https://a.example/page") == [["https://a.example/"]]

      for options <- [
            [],
            [referrer: "about:client"],
            [referrer: ""],
            [referrer: referrer, referrer_policy: "no-referrer"],
            [referrer_policy: "unsafe-url"]
          ] do
        assert referers(url, options) == [[]]
      end

      assert referers(Request.new(url, referrer: referrer), []) == [[referrer]]
    end

    # The Standard forbids `Referer` in the headers of the caller. The library
    # permits it, and one request has one value (RFC 9110, section 10.1.3).
    test "of the caller stays" do
      url = server()
      options = [referrer: url <> "/page", headers: %{"Referer" => "https://b.example/x"}]
      assert referers(url, options) == [["https://b.example/x"]]
      assert referers(url, Keyword.delete(options, :referrer)) == [["https://b.example/x"]]

      assert referers(url <> "/to?#{server()}/end&no-referrer", options, 2) ==
               [["https://b.example/x"], ["https://b.example/x"]]
    end

    test "of a redirect has the policy of the request for each URL" do
      first = server()
      second = server()
      referrer = first <> "/page"

      for {policy, {same, cross, _downgrade}} <- @table do
        same = List.wrap(if same, do: text(same, referrer, first <> "/"))
        cross = List.wrap(if cross, do: text(cross, referrer, first <> "/"))
        options = [referrer: referrer, referrer_policy: policy]

        assert referers(first <> "/to?/end", options, 2) == [same, same]
        assert referers(first <> "/to?#{second}/end", options, 2) == [same, cross]
      end
    end

    test "of a redirect has the policy of the header Referrer-Policy" do
      first = server()
      second = server()
      referrer = first <> "/page"

      for {policy, {same, cross, _downgrade}} <- @table, policy != "" do
        same = List.wrap(if same, do: text(same, referrer, first <> "/"))
        cross = List.wrap(if cross, do: text(cross, referrer, first <> "/"))
        options = [referrer: referrer]

        assert referers(first <> "/to?/end&#{policy}", options, 2) == [[referrer], same]
        assert referers(first <> "/to?#{second}/end&#{policy}", options, 2) == [[referrer], cross]
      end
    end

    # "Main fetch" sets the referrer of the request for each URL.
    test "does not get longer after a redirect back to the first origin" do
      first = server()
      second = server()
      referrer = first <> "/page"
      back = "#{second}/to?#{first}/end"

      assert referers(first <> "/to?" <> back, [referrer: referrer], 3) ==
               [[referrer], [first <> "/"], [first <> "/"]]

      options = [referrer: referrer, referrer_policy: "same-origin"]
      assert referers(first <> "/to?" <> back, options, 3) == [[referrer], [], []]
    end

    # The policy of a redirect stays for the redirects after it.
    test "keeps the policy of a redirect" do
      url = server()
      options = [referrer: url <> "/page"]

      assert referers(url <> "/to?/to&origin", options, 2) == [[url <> "/page"], [url <> "/"]]

      second = server()
      location = "#{second}/to?/end"

      assert await(fetch(url <> "/to?#{location}&unsafe-url", options)).status == 200

      for expected <- 1..3 do
        assert_receive {:request, _number, %{fields: fields}}, 5_000

        assert {expected, {"referer", url <> "/page"}} ==
                 {expected, List.keyfind(fields, "referer", 0)}
      end
    end
  end
end
