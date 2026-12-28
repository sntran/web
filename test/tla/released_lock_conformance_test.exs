defmodule Web.TLA.ReleasedLockConformanceTest do
  # Compares the promises `closed` of the readers of a real
  # `Web.ReadableStream` with the specification `tla/ReleasedLock.tla`.
  #
  # Three readers take the lock one after the other. Each reader is a
  # process: its promise `closed` stops when that process stops. The test
  # makes a random list of operations. It does each operation on the real
  # stream and on the specification, and it compares the answers of the
  # requests and the entries of the stream.
  #
  # The test sets the linger time to `:infinity`: a promise stops only at
  # the stop of its owner, at a step of the test. The step Expire of the
  # specification is the same stop at the end of a linger time: see
  # `Web.Security.StreamsTest` for that time.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.SpecModel

  @locks [:l1, :l2, :l3]

  setup do
    previous = Application.fetch_env(:web, :linger)
    Application.put_env(:web, :linger, :infinity)

    on_exit(fn ->
      case previous do
        {:ok, linger} -> Application.put_env(:web, :linger, linger)
        :error -> Application.delete_env(:web, :linger)
      end
    end)
  end

  defp command do
    frequency([
      {3, constant(:acquire)},
      {5, tuple({constant(:ask), member_of(@locks)})},
      {3, constant(:release)},
      {2, tuple({constant(:owner_stop), member_of(@locks)})}
    ])
  end

  property "the promises of the locks follow the specification" do
    check all(commands <- list_of(command(), max_length: 16), max_runs: 100) do
      stream = ReadableStream.new(%{})
      system = %{pid: stream.controller_pid, stream: stream, readers: %{}, first: %{}}

      try do
        Enum.reduce(commands, {SpecModel.start("ReleasedLock"), system}, fn command,
                                                                            {model, system} ->
          {model, system} = run(command, model, system)
          assert_same_entries(model, system)
          {model, system}
        end)
      after
        Process.exit(system.pid, :kill)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # One operation, on the real stream and on the specification
  # ---------------------------------------------------------------------------

  defp run(:acquire, model, system) do
    case Enum.find(@locks, &SpecModel.enabled?(model, "Acquire", [&1])) do
      nil ->
        {model, system}

      lock ->
        holder = start_holder(system.stream)
        {SpecModel.step!(model, "Acquire", [lock]), put_in(system.readers[lock], holder)}
    end
  end

  defp run({:ask, lock}, model, system) do
    if SpecModel.enabled?(model, "Ask", [lock]) do
      promise = Reader.closed(system.readers[lock].reader)
      model = SpecModel.step!(model, "Ask", [lock])
      first = Map.get(system.first, lock, promise)
      assert answer(promise, first) == SpecModel.get(model, "last")["result"]
      {model, put_in(system.first[lock], first)}
    else
      {model, system}
    end
  end

  defp run(:release, model, system) do
    if SpecModel.enabled?(model, "Release") do
      lock = SpecModel.get(model, "holder") |> String.to_existing_atom()
      :ok = Reader.release_lock(system.readers[lock].reader)
      {SpecModel.step!(model, "Release"), system}
    else
      {model, system}
    end
  end

  # The owner of the promise stops. The stream gets the DOWN of the promise
  # at a later time: the test waits until the stream has no monitor of it.
  defp run({:owner_stop, lock}, model, system) do
    if SpecModel.enabled?(model, "OwnerStop", [lock]) do
      %{pid: holder} = system.readers[lock]
      %Web.Promise{pid: promise} = Map.fetch!(system.first, lock)
      monitor = Process.monitor(promise)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^promise, _reason}, 1_000
      model = SpecModel.step!(model, "OwnerStop", [lock])

      if SpecModel.enabled?(model, "Down", [lock]) do
        wait_for_no_monitor(system.pid, promise)
        {SpecModel.step!(model, "Down", [lock]), system}
      else
        {model, system}
      end
    else
      {model, system}
    end
  end

  # A reader in its own process: the owner of its promise `closed`.
  defp start_holder(stream) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:reader, self(), ReadableStream.get_reader(stream)})
        receive do: (:never -> :ok)
      end)

    assert_receive {:reader, ^pid, reader}
    %{pid: pid, reader: reader}
  end

  # The answer of a request, in the words of the specification.
  defp answer(%Web.Promise{pid: nil} = promise, _first) do
    assert {:rejected, %Web.TypeError{}} = Web.Promise.peek(promise)
    "fresh"
  end

  defp answer(%Web.Promise{pid: pid} = promise, first) do
    cond do
      not Process.alive?(pid) -> "dead"
      promise == first -> "same"
    end
  end

  # ---------------------------------------------------------------------------
  # The state of the stream
  # ---------------------------------------------------------------------------

  defp assert_same_entries(model, system) do
    {_state, data} = :sys.get_state(system.pid)
    refs = Map.new(system.readers, fn {lock, %{reader: reader}} -> {reader.lock, lock} end)

    entries =
      data.closed_promises
      |> Map.keys()
      |> Enum.map(&to_string(Map.fetch!(refs, &1)))
      |> Enum.sort()

    expected = for {lock, true} <- SpecModel.get(model, "entry"), do: lock
    assert entries == Enum.sort(expected)

    monitored =
      data.released_monitors
      |> Map.values()
      |> Enum.map(fn {:reader, ref} -> to_string(refs[ref]) end)

    expected = for {lock, true} <- SpecModel.get(model, "monitored"), do: lock
    assert Enum.sort(monitored) == Enum.sort(expected)
  end

  # The stream handles the DOWN of a promise after the test got its own
  # DOWN. Each call of `:sys.get_state/1` waits for the stream to handle the
  # messages before it.
  defp wait_for_no_monitor(pid, promise, attempts \\ 1_000) do
    {_state, data} = :sys.get_state(pid)

    monitored? =
      Enum.any?(data.closed_promises, fn {_lock, entry} -> elem(entry, 1).pid == promise end)

    cond do
      not monitored? -> :ok
      attempts == 0 -> flunk("the stream keeps the promise #{inspect(promise)}")
      true -> wait_for_no_monitor(pid, promise, attempts - 1)
    end
  end
end
