defmodule Web.TLA.MisdirectedConformanceTest do
  # Compares the new attempt of `fetch` after the status 421 with the
  # specification `tla/Misdirected.tla`: with the pool of HTTP/1.1, and with
  # the shared connection of HTTP/2.
  #
  # Each request waits at the server until the test gives its status. The
  # test does each command on the real client and on the specification. The
  # server tells the port of the client, which names the connection. Then
  # the two states must be the same: the connection of each request, the
  # open connections, the idle connections of the pool, and the connection
  # that the registry has.
  #
  # The test changes the HTTP versions, thus it does not run at the same
  # time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.BanditServer
  alias Web.Test.Poll
  alias Web.Test.SpecModel

  @requests 1..5
  # The requests with a body from a stream.
  @streams [4, 5]
  @constants [
    {"Requests = {1, 2}", "Requests = {1, 2, 3, 4, 5}"},
    {"Streams = {}", "Streams = {4, 5}"},
    {"MaxConns = 6", "MaxConns = 12"},
    {"Idle = 2", "Idle = 0"},
    {"Limit = 2", "Limit = 12"}
  ]

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(test), do: test

    def call(conn, test) do
      {:ok, body, conn} = read_body(conn)
      %{port: port} = get_peer_data(conn)
      "/" <> name = conn.request_path
      send(test, {:request, String.to_integer(name), {conn.method, body}, port, self()})
      receive do: ({:answer, status} -> send_resp(conn, status, "status #{status}"))
    end
  end

  setup do
    on_exit(&restart_pools/0)
    set_env(:pool_idle_timeout, 600_000)
    :ok
  end

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  defp command do
    request = member_of(@requests)

    frequency([
      {3, tuple({constant(:start), request})},
      {4, tuple({constant(:answer), request, member_of([200, 421])})}
    ])
  end

  for {name, protocol, shared} <- [
        {"the pool of HTTP/1.1", :http1, "FALSE"},
        {"the shared connection of HTTP/2", :http2, "TRUE"}
      ] do
    describe "a request on " <> name do
      @protocol protocol
      @shared {"Shared = FALSE", "Shared = " <> shared}

      property "does each step as the specification permits" do
        check all(commands <- list_of(command(), min_length: 4, max_length: 24), max_runs: 40) do
          run_commands(@protocol, @shared, commands)
        end
      end

      # The random lists do not often give these lists.
      test "does the steps of known lists of commands as the specification permits" do
        for commands <- [
              # The new attempt gets the status 421 also.
              [{:start, 1}, {:answer, 1, 421}, {:answer, 1, 421}],
              # A body with a source goes again.
              [{:start, 2}, {:answer, 2, 421}, {:answer, 2, 200}],
              # A body from a stream does not go again, and the next request
              # can use the connection.
              [{:start, 4}, {:answer, 4, 421}, {:start, 1}, {:answer, 1, 200}],
              # The pool has two idle connections at the status 421.
              [
                {:start, 1},
                {:start, 2},
                {:start, 3},
                {:answer, 1, 200},
                {:answer, 2, 200},
                {:answer, 3, 421},
                {:answer, 3, 200}
              ],
              # The connection has a request that runs at the status 421.
              [
                {:start, 1},
                {:start, 2},
                {:answer, 1, 421},
                {:start, 3},
                {:answer, 2, 421},
                {:answer, 3, 200},
                {:answer, 1, 200},
                {:answer, 2, 200}
              ]
            ] do
          run_commands(@protocol, @shared, commands)
        end
      end
    end
  end

  defp run_commands(protocol, shared, commands) do
    set_env(:http_protocols, [protocol])
    restart_pools()
    {:ok, server} = BanditServer.start_link(plug: {Server, self()}, port: 0, startup_log: false)
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    system = %{
      server: server,
      protocol: protocol,
      origin: {:http, "127.0.0.1", port},
      base: "http://127.0.0.1:#{port}/",
      promises: %{},
      # The process of the server for each request that waits.
      waits: %{},
      # The number of each connection, by the port of the client.
      numbers: %{}
    }

    model = SpecModel.start("Misdirected", [shared | @constants])

    {model, system} =
      Enum.reduce(commands ++ last_commands(), {model, system}, fn command, {model, system} ->
        {model, system} = run(command, model, system)
        compare(model, system)
        {model, system}
      end)

    assert system.waits == %{}
    assert Enum.all?(@requests, &(at(model, "req", &1) in ["new", "done"]))
    Supervisor.stop(server)
  end

  # Each request that runs gets its response: two statuses at most.
  defp last_commands, do: for(_time <- 1..2, name <- @requests, do: {:answer, name, 200})

  # ---------------------------------------------------------------------------
  # The commands
  # ---------------------------------------------------------------------------

  defp run({:start, name}, model, system) do
    if at(model, "req", name) == "new" do
      promise = fetch(system.base <> "#{name}", options(name))
      send_step(name, model, put_in(system.promises[name], promise))
    else
      {model, system}
    end
  end

  defp run({:answer, name, status}, model, system) do
    case pop_in(system.waits[name]) do
      {nil, _system} ->
        {model, system}

      {pid, system} ->
        send(pid, {:answer, status})

        model =
          model |> SpecModel.step!("Answer", [name, status]) |> SpecModel.step!("Head", [name])

        case at(model, "req", name) do
          "again" ->
            send_step(name, model, system)

          "done" ->
            response = await(system.promises[name])
            assert response.status == status
            assert await(Response.text(response)) == "status #{status}"
            {stop_step(model), system}
        end
    end
  end

  # The request comes to the server. The connection tells the action of the
  # specification.
  defp send_step(name, model, system) do
    assert_receive {:request, ^name, request, port, pid}, 5_000
    assert request == expected(name)
    known? = is_map_key(system.numbers, port)
    numbers = Map.put_new(system.numbers, port, map_size(system.numbers) + 1)
    number = numbers[port]
    system = %{system | numbers: numbers, waits: Map.put(system.waits, name, pid)}

    model =
      cond do
        system.protocol == :http2 ->
          model
          |> SpecModel.step!("Find", [name])
          |> SpecModel.step!("Take", [name])
          |> stop_step()

        known? ->
          SpecModel.step!(model, "TakeIdle", [name, number])

        true ->
          # An idle connection that is not in the pool now closed for this
          # request.
          case idle(model) -- idle(system) do
            [] -> SpecModel.step!(model, "Connect", [name])
            [closed] -> SpecModel.step!(model, "Replace", [name, closed])
          end
      end

    assert at(model, "on", name) == number
    {model, system}
  end

  defp stop_step(model),
    do: SpecModel.settle(model, for(number <- 1..12, do: {"Stop", [number]}))

  defp options(1), do: []
  defp options(2), do: [method: "POST", body: "text"]
  defp options(3), do: [method: "PUT", body: Blob.new(["b", "lob"])]

  defp options(name) when name in @streams,
    do: [method: "POST", body: ReadableStream.from(["a", "stream"]), duplex: "half"]

  defp expected(1), do: {"GET", ""}
  defp expected(2), do: {"POST", "text"}
  defp expected(3), do: {"PUT", "blob"}
  defp expected(name) when name in @streams, do: {"POST", "astream"}

  # ---------------------------------------------------------------------------
  # The states
  # ---------------------------------------------------------------------------

  defp compare(model, system) do
    # A connection that closes tells the server some time after.
    open = Enum.count(1..12, &(at(model, "conn", &1) == "open"))

    Poll.eventually(fn ->
      {:ok, pids} = ThousandIsland.connection_pids(system.server)
      length(pids) == open
    end)

    case system.protocol do
      :http1 -> Poll.eventually(fn -> idle(system) == idle(model) end)
      :http2 -> assert registered(system) == SpecModel.get(model, "registry")
    end
  end

  defp at(model, name, index) do
    case SpecModel.get(model, name) do
      list when is_list(list) -> Enum.at(list, index - 1)
      map -> Map.fetch!(map, index)
    end
  end

  # The numbers of the idle connections of the pool.
  defp idle(%SpecModel{} = model) do
    used =
      for name <- @requests, at(model, "req", name) in ["sent", "head"], do: at(model, "on", name)

    for number <- 1..12, at(model, "conn", number) == "open", number not in used, do: number
  end

  defp idle(system) do
    system.origin
    |> Pool.get()
    |> :sys.get_state()
    |> Map.fetch!(:idle)
    |> Enum.map(&number(system, &1))
    |> Enum.sort()
  end

  defp registered(system) do
    case Multiplex.lookup(system.origin) do
      nil -> 0
      pid -> number(system, :sys.get_state(pid).conn)
    end
  end

  defp number(system, conn) do
    {:ok, {_address, port}} = :inet.sockname(Conn.get_socket(conn))
    Map.fetch!(system.numbers, port)
  end
end
