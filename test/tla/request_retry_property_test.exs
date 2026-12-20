defmodule Web.TLA.RequestRetryPropertyTest do
  # Compares the new attempts of a request of `fetch` after the failure of
  # a connection of the pool with the specification `tla/RequestRetry.tla`.
  #
  # Each run has a method, a number of idle connections in the pool, and a
  # failure point for each attempt:
  #
  #   * `:unsent` - the socket of an idle connection is closed before the
  #     write of the request, as when the server closed it and the client
  #     did not see the close yet. On a new connection, the test uses
  #     `:close`.
  #   * `:close` - the server reads the request, and closes the connection.
  #   * `:reset` - the server reads the request, and resets the connection.
  #   * `:respond` - the server answers.
  #
  # The test does the same steps on the specification. It compares the
  # connection of each attempt (idle or new), the decision after each
  # failure (a new attempt or a failure of the fetch), the requests that
  # the server got, and the outcome.
  #
  # The pool does not run while the request asks for a connection: the
  # test sees each request to the pool with a trace, and can close the
  # socket of the connection that the pool gives before the request uses
  # it.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Test.Pools
  alias Web.Test.SpecModel

  @methods ~w(GET get HEAD OPTIONS PUT DELETE POST PATCH patch PROPFIND)
  @points [:unsent, :close, :reset, :respond]
  @size 4

  defp scenario do
    gen all(
          method <- member_of(@methods),
          idle <- integer(0..3),
          points <- list_of(member_of(@points), min_length: 1, max_length: 4)
        ) do
      %{method: method, idle: idle, points: points}
    end
  end

  property "a request goes again after the failure of a connection as the specification permits" do
    check all(scenario <- scenario(), max_runs: 200) do
      run(scenario)
    end
  end

  # The Fetch Standard changes the methods DELETE, GET, HEAD, OPTIONS,
  # POST, and PUT to uppercase. RFC 9110, section 9.2.2: GET, HEAD,
  # OPTIONS, PUT, and DELETE are idempotent.
  defp idempotent?(method) do
    upcase = String.upcase(method)
    name = if upcase in ~w(DELETE GET HEAD OPTIONS POST PUT), do: upcase, else: method
    name in ~w(GET HEAD OPTIONS PUT DELETE)
  end

  defp run(scenario) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test = self()
    acceptor = spawn(fn -> accept(listener, test) end)
    {:ok, pool} = Pools.start_link({:http, "127.0.0.1", port}, @size, :infinity)
    url = "http://127.0.0.1:#{port}/"

    try do
      handlers = warm_up(url, pool, scenario.idle)

      model =
        "RequestRetry"
        |> SpecModel.start()
        |> SpecModel.step!("Prepare", [idempotent?(scenario.method), scenario.idle])

      :erlang.trace(pool, true, [:receive])
      :ok = :sys.suspend(pool)
      caller = start_caller(url, scenario.method)
      assert_receive {:trace, ^pool, :receive, {:checkout, request, _slot}}, 5_000

      state = %{
        pool: pool,
        caller: caller,
        request: request,
        handlers: MapSet.new(handlers),
        points: scenario.points,
        served: 0
      }

      {model, state, result} = attempt(model, state)
      assert state.served == SpecModel.get(model, "served")

      case SpecModel.get(model, "phase") do
        "done" -> assert {:fulfilled, 200, _text} = result
        "failed" -> assert {:rejected, %TypeError{}} = result
      end
    after
      :erlang.trace(pool, false, [:receive])
      :ok = :sys.resume(pool)
      GenServer.stop(pool)
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listener)
      flush()
    end
  end

  # One attempt: the request asked the pool for a connection.
  defp attempt(model, state) do
    model = SpecModel.step!(model, "Checkout")
    reused? = SpecModel.get(model, "conn") == "reused"
    {point, points} = next_point(state.points)
    state = %{state | points: points}

    case if(point == :unsent and not reused?, do: :close, else: point) do
      :unsent ->
        # The pool gives an idle connection while the request does not run.
        # The pool handled the request when it answers the call.
        request = state.request
        :erlang.suspend_process(request)
        :ok = :sys.resume(state.pool)
        _pool_state = :sys.get_state(state.pool)
        :erlang.port_close(port_of(request))
        :ok = :sys.suspend(state.pool)
        :erlang.resume_process(request)
        decide(SpecModel.step!(model, "Unsent"), state)

      point ->
        :ok = :sys.resume(state.pool)
        assert_receive {:got, handler, _method}, 5_000
        assert MapSet.member?(state.handlers, handler) == reused?
        model = SpecModel.step!(model, "Write")
        state = %{state | served: state.served + 1}

        if point == :respond do
          send(handler, :respond)
          {SpecModel.step!(model, "Respond"), state, settled(state)}
        else
          :ok = :sys.suspend(state.pool)
          send(handler, point)
          decide(SpecModel.step!(model, "Lost"), state)
        end
    end
  end

  # After a failure, the request asks the pool for a new connection, or
  # the fetch rejects. The specification makes the same decision.
  defp decide(model, %{pool: pool, request: request, caller: caller} = state) do
    receive do
      {:trace, ^pool, :receive, {:checkout, ^request, _slot}} ->
        assert SpecModel.get(model, "phase") == "checkout"
        attempt(model, state)

      {:settled, ^caller, result} ->
        assert SpecModel.get(model, "phase") == "failed"
        {model, state, result}
    after
      5_000 -> flunk("the request did not go again, and the fetch did not settle")
    end
  end

  defp settled(%{caller: caller}) do
    assert_receive {:settled, ^caller, result}, 5_000
    result
  end

  defp next_point([point | points]), do: {point, points}
  defp next_point([]), do: {:respond, []}

  # The caller of `fetch`: it reads the body, and gives the outcome to the
  # test.
  defp start_caller(url, method) do
    test = self()

    init =
      if String.upcase(method) in ~w(GET HEAD),
        do: [method: method],
        else: [method: method, body: "data"]

    spawn(fn ->
      result =
        try do
          response = await(fetch(url, init))
          {:fulfilled, response.status, await(Response.text(response))}
        catch
          :exit, reason -> {:rejected, reason}
        end

      send(test, {:settled, self(), result})
    end)
  end

  # Idle connections in the pool: the server answers the requests only
  # when it has all of them, thus each request has its own connection.
  # Each connection is idle when its request gave it back.
  defp warm_up(_url, _pool, 0), do: []

  defp warm_up(url, pool, count) do
    promises = for _index <- 1..count, do: fetch(url)

    handlers =
      for _index <- 1..count do
        assert_receive {:got, handler, "GET"}, 5_000
        handler
      end

    for promise <- promises, do: :erlang.trace(promise.pid, true, [:send])
    Enum.each(handlers, &send(&1, :respond))

    for %{pid: pid} = promise <- promises do
      assert await(Response.text(await(promise))) == "ok"
      assert_receive {:trace, ^pid, :send, {:checkin, _slot, _conn}, ^pool}, 5_000
      :erlang.trace(pid, false, [:send])
    end

    assert length(:sys.get_state(pool).idle) == count
    handlers
  end

  # The port of the socket that a process owns.
  defp port_of(pid) do
    Enum.find(:erlang.ports(), &(Port.info(&1, :connected) == {:connected, pid}))
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The server
  # ---------------------------------------------------------------------------

  # Each connection has a process, with a link to the acceptor: the test
  # kills the acceptor, and the connections stop with it.
  defp accept(listener, test) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        pid = spawn_link(fn -> receive(do: ({:socket, socket} -> serve(socket, "", test))) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, {:socket, socket})
        accept(listener, test)

      {:error, :closed} ->
        :ok
    end
  end

  # The server tells the test each request, and the test tells the answer.
  defp serve(socket, buffer, test) do
    case read_request(socket, buffer) do
      {:ok, method, rest} ->
        send(test, {:got, self(), method})

        receive do
          :respond ->
            body = if method == "HEAD", do: "", else: "ok"
            :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n" <> body)
            serve(socket, rest, test)

          :close ->
            :gen_tcp.close(socket)

          :reset ->
            :ok = :inet.setopts(socket, linger: {true, 0})
            :gen_tcp.close(socket)
        end

      :closed ->
        :ok
    end
  end

  defp read_request(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [request_line | fields] = String.split(head, "\r\n")
        [method | _rest] = String.split(request_line, " ")
        read_body(socket, method, rest, content_length(fields))

      [_part] ->
        with {:ok, data} <- recv(socket), do: read_request(socket, buffer <> data)
    end
  end

  defp read_body(_socket, method, rest, length) when byte_size(rest) >= length do
    <<_body::binary-size(^length), rest::binary>> = rest
    {:ok, method, rest}
  end

  defp read_body(socket, method, rest, length) do
    with {:ok, data} <- recv(socket), do: read_body(socket, method, rest <> data, length)
  end

  defp recv(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} -> {:ok, data}
      {:error, _reason} -> :closed
    end
  end

  defp content_length(fields) do
    Enum.find_value(fields, 0, fn field ->
      case String.split(field, ":", parts: 2) do
        [name, value] ->
          if String.downcase(name) == "content-length",
            do: value |> String.trim() |> String.to_integer()

        [_name] ->
          nil
      end
    end)
  end
end
