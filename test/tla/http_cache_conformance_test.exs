defmodule Web.TLA.HTTPCacheConformanceTest do
  # Compares the HTTP cache of `fetch` with the specification
  # `tla/HTTPCache.tla`.
  #
  # The test is the resource: it has the version, and a server that waits for
  # its commands. The test does each command on the real client and on the
  # specification. Then the stored response, its freshness, its date, and the
  # claim of its refresh must be the same, and each fetch must give the version
  # that the specification gives.
  #
  # One second of the header `Date` is one step of the clock of the
  # specification. The dates are 10000 seconds in the past, thus the age of each
  # response is not 0.
  #
  # The test uses the full store, and the setting of the cache: it does not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Internal.HTTPCache.Store
  alias Web.Internal.HTTPDate
  alias Web.Test.BanditServer
  alias Web.Test.Poll
  alias Web.Test.SpecModel

  @slots 1..3
  @refreshers 1..2
  @constants [
    {"Slots = {1, 2}", "Slots = {1, 2, 3}"},
    {"MaxFetches = 2", "MaxFetches = 100"},
    {"MaxWrites = 1", "MaxWrites = 100"},
    {"MaxChanges = 1", "MaxChanges = 100"},
    {"MaxRefresh = 1", "MaxRefresh = 100"}
  ]
  @fresh "max-age=1000000"

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(test), do: test

    def call(conn, test) do
      slot = conn |> get_req_header("x-slot") |> List.first("0") |> String.to_integer()
      send(test, {:request, slot, conn.method, get_req_header(conn, "if-none-match"), self()})

      receive do
        {:answer, 200, fields, body} ->
          conn = %{conn | resp_headers: fields} |> send_chunked(200)
          receive do: (:finish -> elem(chunk(conn, body), 1))

        {:answer, status, fields, ""} ->
          send_resp(%{conn | resp_headers: fields}, status, "")
      end
    end
  end

  setup_all do
    previous = Application.get_env(:web, :http_cache)
    Application.put_env(:web, :http_cache, :private)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:web, :http_cache, previous),
        else: Application.delete_env(:web, :http_cache)
    end)
  end

  defp command do
    slot = member_of(@slots)
    refresher = member_of(@refreshers)

    frequency([
      {4, tuple({constant(:fetch), slot, member_of([false, false, true])})},
      {5, tuple({constant(:answer), slot})},
      {5, tuple({constant(:receive), slot})},
      {5, tuple({constant(:store), slot})},
      {1, tuple({constant(:fail), slot})},
      {1, constant({:write})},
      {2, constant({:written})},
      {1, constant({:change})},
      {2, constant({:expire})},
      {1, constant({:evict})},
      {2, tuple({constant(:claim), refresher})},
      {2, tuple({constant(:refreshed), refresher})},
      {1, tuple({constant(:dies), refresher})}
    ])
  end

  property "does each step as the specification permits" do
    check all(commands <- list_of(command(), min_length: 5, max_length: 40), max_runs: 60) do
      run_commands(commands)
    end
  end

  # The random lists do not often give these lists.
  test "does the steps of known lists of commands as the specification permits" do
    fetch = fn slot -> [{:fetch, slot, false}] end
    answer = fn slot -> [{:answer, slot}, {:receive, slot}, {:store, slot}] end

    for commands <- [
          # The oldest answer comes last.
          [
            fetch.(1),
            {:answer, 1},
            {:change},
            fetch.(2),
            answer.(2),
            {:receive, 1},
            {:store, 1},
            fetch.(3)
          ],
          # The store removes the item before the oldest answer comes.
          [
            fetch.(1),
            {:answer, 1},
            {:change},
            fetch.(2),
            answer.(2),
            {:evict},
            {:receive, 1},
            {:store, 1},
            fetch.(3)
          ],
          # A write comes between the answer and its receipt.
          [
            fetch.(1),
            {:answer, 1},
            {:write},
            {:written},
            {:receive, 1},
            {:store, 1},
            fetch.(3)
          ],
          # The item goes away while a request validates it.
          [
            fetch.(1),
            answer.(1),
            {:expire},
            fetch.(2),
            {:answer, 2},
            {:write},
            {:written},
            {:receive, 2},
            fetch.(3)
          ],
          # The first refresher stops, and the second one does its work.
          [
            fetch.(1),
            answer.(1),
            {:expire},
            {:claim, 1},
            {:claim, 2},
            {:dies, 1},
            {:claim, 2},
            {:refreshed, 2},
            fetch.(3)
          ]
        ],
        do: commands |> List.flatten() |> run_commands()
  end

  # ---------------------------------------------------------------------------
  # The commands
  # ---------------------------------------------------------------------------

  defp run_commands(commands) do
    {:ok, server} = BanditServer.start_link(plug: {Server, self()}, port: 0, startup_log: false)
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    test = %{
      model: SpecModel.start("HTTPCache", @constants),
      url: "http://127.0.0.1:#{port}/",
      # The Unix time of the time 0 of the specification.
      epoch: System.os_time(:second) - 10_000,
      version: 1,
      # Each fetch: its promise, its controller, the server, and the answer.
      fetches: %{},
      write: nil,
      refreshers: %{}
    }

    test = Enum.reduce(commands, test, fn command, test -> test |> run(command) |> compare() end)
    for {_slot, fetch} <- test.fetches, do: stop(fetch)
    for {_refresher, {pid, _id}} <- test.refreshers, do: Process.exit(pid, :kill)
    if test.write, do: run(test, {:written})
    Supervisor.stop(server, :normal)
  end

  # The process of the server ends also: it waits for its next message.
  defp stop(%{server: server, response: _response} = fetch) do
    AbortController.abort(fetch.controller)
    send(server, :finish)
  end

  defp stop(%{server: server} = fetch) do
    AbortController.abort(fetch.controller)
    assert catch_exit(await(fetch.promise))
    send(server, {:answer, 204, [], ""})
  end

  # The specification does not permit each command in each state: such a command
  # does nothing.
  defp run(test, {:fetch, slot, reload?}) do
    if enabled?(test, "Start", [slot]) do
      test = step(test, "Start", [slot])
      controller = AbortController.new()

      promise =
        fetch(test.url,
          headers: %{"x-slot" => "#{slot}"},
          signal: controller.signal,
          cache: if(reload?, do: "reload", else: "default")
        )

      if not reload? and enabled?(test, "Use", [slot]) do
        version = SpecModel.get(test.model, "item")["version"]
        assert version(await(promise)) == version
        step(test, "Use", [slot])
      else
        assert_receive {:request, ^slot, "GET", tags, server}, 5_000
        fetch = %{promise: promise, controller: controller, server: server, tags: tags}
        test = step(test, "Send", [slot, reload?])
        assert tags == tags(test, slot)
        put_in(test.fetches[slot], fetch)
      end
    else
      test
    end
  end

  # The server makes the answer: it has the version of this time.
  defp run(test, {:answer, slot}) do
    if enabled?(test, "Answer", [slot]) do
      test = step(test, "Answer", [slot])
      date = test.epoch + SpecModel.get(test.model, "clock")

      fields = [
        {"date", http_date(date)},
        {"etag", tag(test.version)},
        {"cache-control", @fresh}
      ]

      status = if test.fetches[slot].tags == [tag(test.version)], do: 304, else: 200
      body = if status == 200, do: "#{test.version}", else: ""
      put_in(test.fetches[slot][:answer], {:answer, status, fields, body})
    else
      test
    end
  end

  # An answer 304 has no body: its receipt is its end.
  defp run(test, {:receive, slot}) do
    if enabled?(test, "Receive", [slot]) do
      %{server: server, answer: answer, promise: promise} = test.fetches[slot]
      send(server, answer)
      response = await(promise)
      test = step(test, "Receive", [slot])
      test = put_in(test.fetches[slot][:response], response)
      if elem(answer, 1) == 304, do: run(test, {:store, slot}), else: test
    else
      test
    end
  end

  defp run(test, {:store, slot}) do
    if enabled?(test, "Store", [slot]) do
      {%{server: server, response: response}, test} = pop_in(test.fetches[slot])
      send(server, :finish)
      assert version(response) == value(test, "got", slot)
      step(test, "Store", [slot])
    else
      test
    end
  end

  defp run(test, {:fail, slot}) do
    if enabled?(test, "Fail", [slot]) do
      {fetch, test} = pop_in(test.fetches[slot])
      stop(fetch)
      step(test, "Fail", [slot])
    else
      test
    end
  end

  defp run(test, {:write}) do
    if enabled?(test, "Write") do
      promise = fetch(test.url, method: "POST")
      assert_receive {:request, 0, "POST", [], server}, 5_000
      step(%{test | version: test.version + 1, write: {promise, server}}, "Write")
    else
      test
    end
  end

  defp run(test, {:written}) do
    if enabled?(test, "Written") do
      {promise, server} = test.write
      send(server, {:answer, 204, [], ""})
      assert await(promise).status == 204
      step(%{test | write: nil}, "Written")
    else
      test
    end
  end

  defp run(test, {:change}) do
    if enabled?(test, "Change"),
      do: step(%{test | version: test.version + 1}, "Change"),
      else: test
  end

  # The end of the freshness lifetime, with no wait.
  defp run(test, {:expire}) do
    if enabled?(test, "Expire") do
      {id, item} = stored(test)
      :ets.update_element(Store, id, {2, %{item | lifetime: 0}})
      step(test, "Expire")
    else
      test
    end
  end

  # A new item for a very small quota removes each item.
  defp run(test, {:evict}) do
    if enabled?(test, "Evict") do
      time = System.monotonic_time()
      item = %{body: "x", vary: {[], ""}, date: 0, requested: time, received: time}
      Store.put({"http://evict.test/", {:private, ""}}, item, 1)
      step(test, "Evict")
    else
      test
    end
  end

  defp run(test, {:claim, refresher}) do
    with {id, %{lifetime: 0}} <- stored(test), nil <- test.refreshers[refresher] do
      {:ok, pid} = Agent.start(fn -> nil end)
      claimed? = Agent.get(pid, fn _state -> Store.claim(id) end)
      assert claimed? == enabled?(test, "Claim", [refresher])

      if claimed? do
        test = put_in(test.refreshers[refresher], {pid, id})
        step(test, "Claim", [refresher])
      else
        Agent.stop(pid)
        test
      end
    else
      _not_possible -> test
    end
  end

  defp run(test, {:refreshed, refresher}) do
    case pop_in(test.refreshers[refresher]) do
      {nil, _test} ->
        test

      {{pid, id}, test} ->
        refresh(test, pid, id, stored(test))
        Agent.stop(pid)
        test |> step("Refreshed", [refresher]) |> step("Down", [refresher])
    end
  end

  defp run(test, {:dies, refresher}) do
    case pop_in(test.refreshers[refresher]) do
      {nil, _test} ->
        test

      {{pid, _id}, test} ->
        Process.exit(pid, :kill)
        test |> step("Dies", [refresher]) |> step("Down", [refresher])
    end
  end

  # The server gives the answer 304 only for its version.
  defp refresh(test, pid, id, {_id, item}) do
    if item.body == "#{test.version}",
      do: Agent.get(pid, fn _ -> Store.update(id, %{item | lifetime: 1_000_000}, 1_000_000) end)
  end

  defp refresh(_test, _pid, _id, nil), do: :ok

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  # The end of a refresher comes to the store as a message.
  defp compare(test) do
    assert SpecModel.get(test.model, "version") == test.version
    refute SpecModel.get(test.model, "back")
    expected = expected_item(SpecModel.get(test.model, "item"), test)
    if real_item(test) != expected, do: wait_for_store(test, expected)
    test
  end

  defp wait_for_store(test, expected) do
    until = System.monotonic_time(:millisecond) + 2_000

    Poll.eventually(fn ->
      real_item(test) == expected or System.monotonic_time(:millisecond) > until
    end)

    assert real_item(test) == expected
  end

  defp expected_item(%{"id" => 0}, _test), do: nil

  defp expected_item(item, test) do
    %{
      version: item["version"],
      fresh?: item["fresh"],
      date: item["date"],
      claimed?: SpecModel.get(test.model, "claim") != 0
    }
  end

  defp real_item(test) do
    with {id, item} <- stored(test) do
      %{
        version: String.to_integer(item.body),
        fresh?: item.lifetime > 0,
        date: item.date - test.epoch,
        claimed?: Map.has_key?(:sys.get_state(Store).claims, id)
      }
    end
  end

  # The header `Vary` of Bandit has the same value for each request.
  defp stored(test) do
    with [{_key, [{id, _vary}]}] <- :ets.lookup(Store, {test.url, {:private, ""}}),
         [{^id, item, _used, _size, _key}] <- :ets.lookup(Store, id),
         do: {id, item},
         else: (_ -> nil)
  end

  defp enabled?(test, action, args \\ []), do: SpecModel.enabled?(test.model, action, args)

  defp step(test, action, args \\ []),
    do: %{test | model: SpecModel.step!(test.model, action, args)}

  # The validator of a request is the one of the item that the request had.
  defp tags(test, slot),
    do: if(value(test, "base", slot) == 0, do: [], else: [tag(value(test, "got", slot))])

  # A function of the specification with the domain 1..n is a tuple.
  defp value(test, name, slot) do
    case SpecModel.get(test.model, name) do
      tuple when is_tuple(tuple) -> elem(tuple, slot - 1)
      list when is_list(list) -> Enum.at(list, slot - 1)
      map -> Map.fetch!(map, slot)
    end
  end

  defp tag(version), do: ~s("#{version}")
  defp version(response), do: response |> Response.text() |> await() |> String.to_integer()

  defp http_date(seconds) do
    date = Calendar.strftime(DateTime.from_unix!(seconds), "%a, %d %b %Y %H:%M:%S GMT")
    ^seconds = HTTPDate.parse(date, seconds)
    date
  end
end
