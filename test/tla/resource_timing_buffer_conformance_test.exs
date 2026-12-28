defmodule Web.TLA.ResourceTimingBufferConformanceTest do
  # Compares the steps of `Web.Internal.ResourceTimingBuffer` on a real
  # table with the specification `tla/ResourceTimingBuffer.tla`.
  #
  # The test makes a random list of commands. It does each command on the
  # real table and on the specification, and then compares the states.
  #
  # The global object is a helper process: it owns the table. The test
  # process does the steps of the processes of the requests, one function
  # of the module for each step. It also plays the server: the processes
  # of the requests send their messages to it, and it does the steps of the
  # server when it takes a message.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.ResourceTimingBuffer, as: Buffer
  alias Web.Test.SpecModel

  @requests 3

  @constants [
    {"Requests = 2", "Requests = #{@requests}"},
    {"MaxLimit = 1", "MaxLimit = 2"},
    {"MaxCalls = 2", "MaxCalls = 6"}
  ]

  defp command do
    proc = integer(1..@requests)

    frequency([
      {6, tuple({constant(:reserve), proc})},
      {6, tuple({constant(:finish), proc})},
      {5, tuple({constant(:receive), proc})},
      {2, constant(:clear)},
      {2, tuple({constant(:limit), integer(0..2)})},
      {3, constant(:attach)},
      {2, tuple({constant(:pending), boolean()})},
      {3, constant(:observe)},
      {1, constant(:stop)}
    ])
  end

  property "the table does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 40), max_runs: 300) do
      system = start_system()

      try do
        Enum.reduce(commands, {SpecModel.start("ResourceTimingBuffer", @constants), system}, fn
          command, {model, system} ->
            {model, system} = run(command, model, system)
            assert_same_state(model, system, command)
            {model, system}
        end)
      after
        stop_global(system)
        flush_messages()
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  defp start_system do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:table, self(), Buffer.own(true)})
        receive do: (:stop -> :ok)
      end)

    table =
      receive do
        {:table, ^pid, table} -> table
      end

    # The size limit of the start of the specification.
    :ok = Buffer.set_limit(table, 1)
    %{global: pid, monitor: Process.monitor(pid), table: table, places: %{}}
  end

  # A command can have stopped the global object before.
  defp stop_global(system) do
    send(system.global, :stop)
    monitor = system.monitor

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    after
      if(Process.alive?(system.global), do: 5_000, else: 0) -> :ok
    end
  end

  defp flush_messages do
    receive do
      {:"$gen_cast", _message} -> flush_messages()
    after
      0 -> :ok
    end
  end

  # The data of the entry of a process of a request: the module does not
  # read it.
  defp data(proc), do: {:entry, proc}

  # A step on a table that is gone raises: the function of the module that
  # the HTTP client calls (`add/2`) rescues it.
  defp on_table(fun) do
    fun.()
  rescue
    ArgumentError -> :gone
  end

  defp run({:reserve, proc}, model, system) do
    if SpecModel.enabled?(model, "Reserve", [proc]) do
      place = on_table(fn -> Buffer.reserve(system.table) end)
      model = SpecModel.step!(model, "Reserve", [proc])
      assert_place(model, proc, place)
      {model, %{system | places: Map.put(system.places, proc, place)}}
    else
      {model, system}
    end
  end

  defp run({:finish, proc}, model, system) do
    cond do
      SpecModel.enabled?(model, "Write", [proc]) ->
        {:ok, generation, attached} = system.places[proc]
        on_table(fn -> Buffer.write(system.table, generation, attached, data(proc)) end)
        {SpecModel.step!(model, "Write", [proc]), system}

      SpecModel.enabled?(model, "Miss", [proc]) ->
        {:full, attached} = system.places[proc]
        on_table(fn -> Buffer.miss(system.table, attached, data(proc)) end)
        {SpecModel.step!(model, "Miss", [proc]), system}

      true ->
        {model, system}
    end
  end

  # The server takes the message of the process, when the global object
  # runs: a server that stopped gets no message.
  defp run({:receive, proc}, model, system) do
    if SpecModel.enabled?(model, "Receive", [proc]) do
      data = data(proc)

      message =
        receive do
          {:"$gen_cast", {:queue_resource, key, ^data}} -> {:queue, key}
          {:"$gen_cast", {:resource, ^data}} -> :add
        after
          0 -> flunk("no message of the process #{proc}")
        end

      if SpecModel.get(model, "alive"), do: serve(system.table, message, data)
      {SpecModel.step!(model, "Receive", [proc]), system}
    else
      {model, system}
    end
  end

  defp run(:clear, model, system), do: call(model, system, "Clear", [], &Buffer.clear/1)

  defp run({:limit, size}, model, system),
    do: call(model, system, "SetLimit", [size], &Buffer.set_limit(&1, size))

  defp run(:attach, model, system),
    do: call(model, system, "Attach", [], &Buffer.attach(&1, self()))

  defp run({:pending, flag}, model, system),
    do: call(model, system, "SetPending", [flag], &Buffer.set_pending(&1, flag))

  # The observer gets the rows of the buffer that the server has.
  defp run(:observe, model, system) do
    if SpecModel.enabled?(model, "Observe") do
      state = SpecModel.to_map(model)

      expected =
        for proc <- 1..@requests,
            at(state["row"], proc) == "taken",
            at(state["rowGen"], proc) == state["gen"],
            do: proc

      got = for {:entry, proc} <- Buffer.observe(system.table), do: proc
      assert Enum.sort(got) == expected
      {SpecModel.step!(model, "Observe"), system}
    else
      {model, system}
    end
  end

  defp run(:stop, model, system) do
    if SpecModel.enabled?(model, "Stop") do
      stop_global(system)
      {SpecModel.step!(model, "Stop"), system}
    else
      {model, system}
    end
  end

  defp call(model, system, action, args, fun) do
    if SpecModel.enabled?(model, action, args) do
      assert fun.(system.table) == :ok
      {SpecModel.step!(model, action, args), system}
    else
      {model, system}
    end
  end

  # The steps of the server for a message: the observers get the entry, and
  # an entry with no place goes to the buffer when the buffer has a place.
  # This model drops the other entries: the steps of the secondary buffer
  # are in `tla/ResourceTiming.tla`.
  defp serve(table, {:queue, key}, _data), do: :ok = Buffer.received(table, key)

  defp serve(table, :add, data) do
    if Buffer.add_server(table, data), do: :ok, else: :ok = Buffer.drop(table)
  end

  defp assert_place(model, proc, place) do
    state = SpecModel.to_map(model)
    step = at(state["pc"], proc)

    case place do
      :gone ->
        assert step == "done"

      {:ok, generation, attached} ->
        assert step == "placed"
        assert generation == at(state["placeGen"], proc)
        assert attached == 1 == at(state["sawServer"], proc)

      {:full, attached} ->
        assert step == "full"
        assert attached == 1 == at(state["sawServer"], proc)
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system, command) do
    state = SpecModel.to_map(model)
    message = "after #{inspect(command)}"

    if state["table"] do
      assert_table(state, system.table, message)
    else
      assert :ets.info(system.table) == :undefined, message
    end

    {:messages, messages} = Process.info(self(), :messages)
    wire = for proc <- 1..@requests, do: wire(messages, data(proc))
    assert wire == Enum.map(1..@requests, &at(state["wire"], &1)), "#{message}: the messages"
  end

  defp assert_table(state, table, message) do
    [{:state, generation, free, base, limit, pending, dropped, attached, server}] =
      :ets.lookup(table, :state)

    assert {generation, free, base, limit} ==
             {state["gen"], state["free"], state["base"], state["limit"]},
           message

    assert {pending, dropped} == {state["pending"], state["dropped"]}, message
    assert {attached == 1, server == self()} == {state["attached"], state["attached"]}, message

    rows =
      for {_key, row_generation, row_state, {:entry, proc}} <- :ets.tab2list(table),
          into: %{},
          do: {proc, {Atom.to_string(row_state), row_generation}}

    for proc <- 1..@requests do
      assert Map.get(rows, proc) == expected_row(state, proc), "#{message}: the row of #{proc}"
    end
  end

  defp expected_row(state, proc) do
    case at(state["row"], proc) do
      "none" -> nil
      row -> {row, at(state["rowGen"], proc)}
    end
  end

  # The message of a process to the server in the mailbox of the test.
  defp wire(messages, data) do
    cond do
      Enum.any?(messages, &match?({:"$gen_cast", {:queue_resource, _key, ^data}}, &1)) -> "queue"
      {:"$gen_cast", {:resource, data}} in messages -> "add"
      true -> "none"
    end
  end

  # The checker can give a function of 1..n as a map from its arguments, or
  # as a list.
  defp at(value, index) when is_map(value), do: Map.fetch!(value, index)
  defp at(value, index) when is_list(value), do: Enum.at(value, index - 1)
end
