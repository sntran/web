defmodule Web.TLA.UUIDTimeConformanceTest do
  # Compares the real `Web.Internal.UUIDTime` with the specification
  # `tla/UUIDTime.tla`: the property does each step of the calls of three
  # processes on the two, in a random sequence, with a clock that can move
  # back. Then the test compares the cell and the times of the calls.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.UUIDTime
  alias Web.Test.SpecModel

  @procs ["a", "b", "c"]
  @constants [
    {~s(Procs = {"a", "b"}), ~s(Procs = {"a", "b", "c"})},
    {"MaxClock = 2", "MaxClock = 9"},
    {"MaxCalls = 4", "MaxCalls = 60"}
  ]

  defp command do
    proc = member_of(@procs)

    frequency([
      {2, tuple({constant("Tick"), integer(0..9)})},
      {3, tuple({constant("Call"), proc})},
      {3, tuple({constant("Look"), proc})},
      {4, tuple({constant("Swap"), proc})}
    ])
  end

  property "each step of a call is the step of the specification" do
    check all(commands <- list_of(command(), min_length: 20, max_length: 60), max_runs: 150) do
      model = SpecModel.start("UUIDTime", @constants)
      real = %{clock: 0, cell: :atomics.new(1, signed: false), calls: %{}, taken: []}

      Enum.reduce(commands, {model, real}, fn {action, argument} = command, {model, real} ->
        if SpecModel.enabled?(model, action, [argument]) do
          model = SpecModel.step!(model, action, [argument])
          real = step(command, real)

          assert :atomics.get(real.cell, 1) == SpecModel.get(model, "cell")
          assert Enum.reverse(real.taken) == model |> SpecModel.get("taken") |> times()
          {model, real}
        else
          {model, real}
        end
      end)
    end
  end

  defp times(taken), do: Enum.map(taken, & &1["time"])

  # The steps of `UUIDTime.take/2`.
  defp step({"Tick", time}, real), do: %{real | clock: time}

  defp step({"Call", proc}, real), do: put_in(real.calls[proc], {real.clock, nil})

  defp step({"Look", proc}, real) do
    {now, nil} = real.calls[proc]
    put_in(real.calls[proc], {now, :atomics.get(real.cell, 1)})
  end

  defp step({"Swap", proc}, real) do
    {now, last} = real.calls[proc]

    case UUIDTime.__swap__(real.cell, now, last) do
      {:ok, time} -> %{real | taken: [time | real.taken]}
      {:again, last} -> put_in(real.calls[proc], {now, last})
    end
  end

  test "a call takes the time of the system, or the next step" do
    cell = :atomics.new(1, signed: false)

    # The clock stays, moves back, and moves forward.
    assert for(now <- [100, 100, 50, 101, 200], do: UUIDTime.take(cell, now)) ==
             [100, 101, 102, 103, 200]
  end

  # The time of the node can be ahead only by the calls of the other tests:
  # each call takes 244 ns of it at most.
  test "the time is the milliseconds and 4096 parts of the next one" do
    before = System.system_time(:millisecond)
    {milliseconds, fraction} = UUIDTime.take()

    assert milliseconds in before..(System.system_time(:millisecond) + 1_000)
    assert fraction in 0..4095
  end

  test "the calls of different processes get different times, in their sequence" do
    cell = :atomics.new(1, signed: false)

    lists =
      1..8
      |> Enum.map(fn _index ->
        Task.async(fn -> for _index <- 1..5_000, do: UUIDTime.take(cell, 7) end)
      end)
      |> Task.await_many()

    for times <- lists, do: assert(times == Enum.sort(times))
    assert lists |> Enum.concat() |> Enum.sort() == Enum.to_list(7..40_006)
  end

  test "the second of two first calls keeps the cell of the first one" do
    {time, _fraction} = UUIDTime.take()
    assert UUIDTime.__put_cell__() == :ok
    {later, _fraction} = UUIDTime.take()
    assert later >= time
  end
end
