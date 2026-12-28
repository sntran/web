defmodule Web.GovernorPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortableGovernor
  alias Web.CountingGovernor
  alias Web.GovernorToken
  alias Web.Promise
  alias Web.Test.LazyProcess
  alias Web.Test.Poll

  @clients [:a, :b, :c]

  # ---------------------------------------------------------------------------
  # The model: a counter and a queue
  # ---------------------------------------------------------------------------

  defp new_model(capacity) do
    %{
      capacity: capacity,
      in_use: 0,
      # The clients that wait, the oldest first. A client can be in the queue
      # more than one time.
      queue: [],
      clients: Map.new(@clients, &{&1, %{alive: true, held: 0, waiting: 0}})
    }
  end

  defp apply_command(model, {command, client}) do
    if model.clients[client].alive do
      model |> apply_alive(command, client) |> grant_next()
    else
      model
    end
  end

  defp apply_alive(model, :acquire, client) do
    model
    |> Map.update!(:queue, &(&1 ++ [client]))
    |> update_in([:clients, client, :waiting], &(&1 + 1))
  end

  defp apply_alive(model, :release, client) do
    if model.clients[client].held > 0 do
      model
      |> Map.update!(:in_use, &(&1 - 1))
      |> update_in([:clients, client, :held], &(&1 - 1))
    else
      model
    end
  end

  # The client aborts its oldest acquisition that waits.
  defp apply_alive(model, :abort, client) do
    if model.clients[client].waiting > 0 do
      model
      |> Map.update!(:queue, &List.delete(&1, client))
      |> update_in([:clients, client, :waiting], &(&1 - 1))
    else
      model
    end
  end

  # The governor takes back the tokens of the client, and removes the client
  # from the queue.
  defp apply_alive(model, :stop, client) do
    model
    |> Map.update!(:in_use, &(&1 - model.clients[client].held))
    |> Map.update!(:queue, &Enum.reject(&1, fn waiting -> waiting == client end))
    |> put_in([:clients, client], %{alive: false, held: 0, waiting: 0})
  end

  defp grant_next(%{in_use: in_use, capacity: capacity, queue: [client | queue]} = model)
       when in_use < capacity do
    model
    |> Map.merge(%{in_use: in_use + 1, queue: queue})
    |> update_in([:clients, client, :waiting], &(&1 - 1))
    |> update_in([:clients, client, :held], &(&1 + 1))
    |> grant_next()
  end

  defp grant_next(model), do: model

  # ---------------------------------------------------------------------------
  # The real system: one governor, and one process for each client
  # ---------------------------------------------------------------------------

  defp client_loop(governor, pending, held) do
    {pending, held} = refresh(pending, held)

    receive do
      :acquire ->
        client_loop(governor, pending ++ [AbortableGovernor.acquire_abortable(governor)], held)

      :release ->
        case held do
          [token | rest] ->
            :ok = GovernorToken.release(token)
            client_loop(governor, pending, rest)

          [] ->
            client_loop(governor, pending, held)
        end

      :abort ->
        case pending do
          [acquisition | rest] ->
            :ok = acquisition.abort.()
            {:rejected, %Web.DOMException{name: "AbortError"}} = Promise.wait(acquisition.promise)
            client_loop(governor, rest, held)

          [] ->
            client_loop(governor, pending, held)
        end

      {:status, from, ref} ->
        send(from, {ref, %{held: length(held), waiting: length(pending)}})
        client_loop(governor, pending, held)
    end
  end

  # Moves each acquisition that has its token to the list of the tokens.
  defp refresh(pending, held) do
    Enum.reduce(pending, {[], held}, fn acquisition, {still_pending, held} ->
      case Promise.peek(acquisition.promise) do
        {:fulfilled, %GovernorToken{} = token} -> {still_pending, held ++ [token]}
        :pending -> {still_pending ++ [acquisition], held}
      end
    end)
  end

  defp status(pid) do
    ref = make_ref()
    send(pid, {:status, self(), ref})

    # A client that waits with no end gives no status. A machine that is
    # busy can make a client slow, thus the limit is large.
    receive do
      {^ref, status} -> status
    after
      5_000 -> flunk("a client gave no status")
    end
  end

  defp run_command(clients, {:stop, client}) do
    pid = clients[client]

    if Process.alive?(pid) do
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
    end
  end

  defp run_command(clients, {command, client}) do
    if Process.alive?(clients[client]), do: send(clients[client], command)
  end

  # The real state, in the form of the model.
  defp real_state(governor, clients, model) do
    state = governor_state(governor)

    %{
      model
      | in_use: state.in_use,
        # The queue also keeps the references of the waiters that went
        # away: the waiters are the acquisitions that wait.
        queue: map_size(state.waiting),
        clients:
          Map.new(clients, fn {name, pid} ->
            if Process.alive?(pid) do
              {name, Map.put(status(pid), :alive, true)}
            else
              {name, %{alive: false, held: 0, waiting: 0}}
            end
          end)
    }
  end

  # A governor of `new/1` has a process only for a token in use or an
  # acquisition that waits: with no process, it has the state of a new one.
  defp governor_state(%{pid: nil} = governor), do: LazyProcess.state(governor) || new_state()
  defp governor_state(%{pid: pid}), do: :sys.get_state(pid)

  defp new_state do
    {:ok, state} = CountingGovernor.init({:named, 0})
    state
  end

  defp new_governor(:new, capacity), do: CountingGovernor.new(capacity)

  defp new_governor(:start_link, capacity) do
    {:ok, pid} = CountingGovernor.start_link(capacity: capacity)
    CountingGovernor.get(pid)
  end

  defp stop_governor(%{pid: nil} = governor), do: LazyProcess.await_stop(governor)
  defp stop_governor(%{pid: pid}), do: GenServer.stop(pid)

  # The grants and the stops come to the clients after some time: the
  # comparison waits for them. The clients then did their commands: a governor
  # of `new/1` with no use stops now, and no client starts its process again.
  defp assert_same(governor, clients, model) do
    expected = %{model | queue: length(model.queue)}

    Poll.eventually(fn -> real_state(governor, clients, model) == expected end,
      message: fn ->
        "the governor has #{inspect(real_state(governor, clients, model))}, " <>
          "but the model has #{inspect(expected)}"
      end
    )

    if governor.pid == nil and model.in_use == 0 and model.queue == [],
      do: assert(LazyProcess.await_stop(governor) == :ok)
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  defp command do
    tuple({
      frequency([
        {5, constant(:acquire)},
        {4, constant(:release)},
        {2, constant(:abort)},
        {1, constant(:stop)}
      ]),
      member_of(@clients)
    })
  end

  property "the governor gives its tokens as a counter with a first-in, first-out queue" do
    check all(
            form <- member_of([:new, :start_link]),
            capacity <- integer(0..3),
            commands <- list_of(command(), max_length: 40),
            max_runs: 100
          ) do
      governor = new_governor(form, capacity)
      clients = Map.new(@clients, &{&1, spawn(fn -> client_loop(governor, [], []) end)})

      try do
        final =
          Enum.reduce(commands, new_model(capacity), fn command, model ->
            run_command(clients, command)
            model = apply_command(model, command)

            # The number of the tokens in use is never more than the capacity.
            assert model.in_use <= capacity
            assert_same(governor, clients, model)
            model
          end)

        # When all the clients stop, the governor has all its capacity, and
        # keeps no data about them.
        for client <- @clients, do: run_command(clients, {:stop, client})
        stopped = Enum.reduce(@clients, final, &apply_command(&2, {:stop, &1}))
        assert stopped.in_use == 0
        assert_same(governor, clients, stopped)

        state = governor_state(governor)
        assert state.active_tokens == %{}
        assert state.holder_monitors == %{}
        assert state.waiting == %{}
        assert state.waiter_monitors == %{}
      after
        for {_name, pid} <- clients, do: Process.exit(pid, :kill)
        stop_governor(governor)
      end
    end
  end

  property "Governor.with/2 never runs more work at one time than the capacity" do
    check all(
            capacity <- integer(1..4),
            durations <- list_of(integer(0..5), min_length: 1, max_length: 20),
            max_runs: 30
          ) do
      governor = CountingGovernor.new(capacity)
      counter = :counters.new(2, [])

      work = fn duration ->
        Web.Governor.with(governor, fn ->
          :counters.add(counter, 1, 1)
          now = :counters.get(counter, 1)
          if now > :counters.get(counter, 2), do: :counters.put(counter, 2, now)
          Process.sleep(duration)
          :counters.sub(counter, 1, 1)
          duration
        end)
      end

      results = durations |> Enum.map(work) |> Promise.all() |> Promise.await()

      assert results == durations
      assert :counters.get(counter, 2) <= capacity
      assert :counters.get(counter, 1) == 0

      # The promise settles before the work releases its token.
      assert LazyProcess.await_stop(governor) == :ok
    end
  end

  # M-12: the governor removes the reference of a waiter that went away from
  # its queue later. The queue keeps at most as many such references as
  # waiters, and the grants keep the sequence of the acquisitions.
  property "the queue of the governor has at most two times its waiters, in their sequence" do
    check all(
            capacity <- integer(0..2),
            steps <-
              list_of(
                tuple({member_of([:acquire, :abort, :stop, :release]), integer(0..30)}),
                max_length: 80
              ),
            max_runs: 100
          ) do
      {:ok, state} = CountingGovernor.init({:named, capacity})

      Enum.reduce(steps, {state, %{capacity: capacity, queue: [], tokens: []}}, fn step,
                                                                                   {state, model} ->
        {state, model} = queue_step(step, state, model)
        assert_queue(state, model)
        {state, model}
      end)
    end
  end

  # One step on the state of the governor and on the model. This process is
  # the waiter and the holder of each acquisition.
  defp queue_step({:acquire, _index}, state, model) do
    ref = make_ref()
    request = {:acquire, {self(), ref, self()}}

    {:reply, {:ok, _pid}, state} =
      CountingGovernor.handle_call(request, {self(), make_ref()}, state)

    if model.capacity == length(model.tokens),
      do: assert_received({:governor_queued, ^ref, _pid})

    {state, grant(%{model | queue: model.queue ++ [ref]})}
  end

  defp queue_step({:release, index}, state, %{tokens: [_ | _] = tokens} = model) do
    {_ref, {_pid, token_ref} = token} = Enum.at(tokens, rem(index, length(tokens)))
    {:noreply, state} = CountingGovernor.handle_cast({:release, token_ref}, state)
    {state, grant(%{model | tokens: List.keydelete(tokens, token, 1)})}
  end

  defp queue_step({removal, index}, state, %{queue: [_ | _] = queue} = model)
       when removal in [:abort, :stop] do
    ref = Enum.at(queue, rem(index, length(queue)))
    {:noreply, state} = remove_waiter(removal, ref, state)
    {state, %{model | queue: List.delete(queue, ref)}}
  end

  # A release with no token, and a removal with no waiter.
  defp queue_step(_step, state, model), do: {state, model}

  defp remove_waiter(:abort, ref, state) do
    result = CountingGovernor.handle_cast({:abort_waiter, ref}, state)
    assert_received {:governor_rejected, ^ref, _reason}
    result
  end

  defp remove_waiter(:stop, ref, state) do
    monitor = state.waiting[ref].monitor_ref
    CountingGovernor.handle_info({:DOWN, monitor, :process, self(), :killed}, state)
  end

  # The model grants the oldest acquisitions while a token is free. The
  # governor sends each grant to this process, in the same sequence.
  defp grant(%{queue: [ref | queue], tokens: tokens} = model)
       when length(tokens) < model.capacity do
    assert_received {:governor_granted, granted, token}
    assert granted == ref
    grant(%{model | queue: queue, tokens: [{ref, token} | tokens]})
  end

  defp grant(model) do
    refute_received {:governor_granted, _ref, _token}
    model
  end

  defp assert_queue(state, model) do
    queue = :queue.to_list(state.queue)
    assert Enum.filter(queue, &is_map_key(state.waiting, &1)) == model.queue
    assert state.stale == length(queue) - length(model.queue)
    assert length(queue) <= 2 * length(model.queue)
    assert state.in_use == length(model.tokens)
  end
end
