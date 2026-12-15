defmodule Web.FetchCacheModeTest do
  # The headers that the cache mode of a request adds, as the steps of
  # "HTTP-network-or-cache fetch" of the Fetch Standard specify. The library
  # has no HTTP cache, but these steps come before the step "If httpCache is
  # null, then set httpRequest's cache mode to no-store". The server is
  # Bandit: it gives the headers of the request.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1, fetch: 2]

  alias Web.Response
  alias Web.Test.BanditServer

  defmodule Server do
    @moduledoc false
    use Plug.Builder

    plug(:respond)

    # Gives the headers of the request.
    def respond(conn, _options) do
      send_resp(conn, 200, JSON.encode!(Map.new(conn.req_headers)))
    end
  end

  @modes ["default", "no-store", "reload", "no-cache", "force-cache", "only-if-cached"]

  @conditional [
    {"if-modified-since", "Sat, 01 Jan 2000 00:00:00 GMT"},
    {"if-none-match", "\"tag\""},
    {"if-unmodified-since", "Sat, 01 Jan 2000 00:00:00 GMT"},
    {"if-match", "\"tag\""},
    {"if-range", "\"tag\""}
  ]

  setup_all do
    {:ok, server} =
      BanditServer.start_link(plug: Server, scheme: :http, port: 0, startup_log: false)

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{url: "http://localhost:#{port}/"}
  end

  # The headers `pragma` and `cache-control` that the server gets.
  defp sent(url, cache, headers) do
    # "only-if-cached" permits only the mode "same-origin".
    mode = if cache == "only-if-cached", do: "same-origin", else: "cors"
    response = await(fetch(url, cache: cache, mode: mode, headers: headers))
    Map.take(await(Response.json(response)), ["pragma", "cache-control"])
  end

  test "the cache mode \"no-store\" adds Pragma and Cache-Control", %{url: url} do
    assert sent(url, "no-store", []) == %{"pragma" => "no-cache", "cache-control" => "no-cache"}
  end

  test "the cache mode \"no-cache\" adds Cache-Control: max-age=0", %{url: url} do
    assert sent(url, "no-cache", []) == %{"cache-control" => "max-age=0"}
  end

  test "the cache mode \"default\" adds no header", %{url: url} do
    assert sent(url, "default", []) == %{}
  end

  test "a header of the caller stays", %{url: url} do
    assert sent(url, "reload", [{"cache-control", "max-age=5"}]) ==
             %{"pragma" => "no-cache", "cache-control" => "max-age=5"}
  end

  # The model: the steps of the Standard, in their sequence.
  defp expected(cache, headers) do
    given = Map.new(headers)

    cache =
      if cache == "default" and
           Enum.any?(@conditional, fn {name, _} -> Map.has_key?(given, name) end),
         do: "no-store",
         else: cache

    added =
      case cache do
        "no-cache" ->
          %{"cache-control" => "max-age=0"}

        mode when mode in ["no-store", "reload"] ->
          %{"pragma" => "no-cache", "cache-control" => "no-cache"}

        _mode ->
          %{}
      end

    added
    |> Map.merge(Map.take(given, ["pragma", "cache-control"]))
  end

  property "each cache mode adds the headers of the Fetch Standard", %{url: url} do
    check all(
            cache <- member_of(@modes),
            own <- sublist_of([{"pragma", "own-pragma"}, {"cache-control", "own-control"}]),
            conditional <- sublist_of(@conditional),
            max_runs: 60
          ) do
      headers = own ++ conditional
      assert sent(url, cache, headers) == expected(cache, headers)
    end
  end

  defp sublist_of(list) do
    gen all(flags <- list_of(boolean(), length: length(list))) do
      for {item, true} <- Enum.zip(list, flags), do: item
    end
  end
end
