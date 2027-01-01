defmodule Web.TLA.ListenerCopyConformanceTest do
  # Compares the copy of the listeners of `Web.Internal.EventTarget.Store` with
  # the specification `tla/ListenerCopy.tla`.
  #
  # The test makes a random list of operations. It does each operation on two
  # real stores and on the specification. The test process is the runner: it is
  # the owner of the store "own", it keeps a copy of the listeners of that
  # store, and it does the requests of a dispatch. A different process does the
  # changes, and the begin of a listener with `once` in a dispatch of its own.
  #
  # After each operation, the test compares the answers, the lists of the two
  # stores, the counter, and the copy.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.EventTarget.Listeners
  alias Web.Internal.EventTarget.Store
  alias Web.Test.SpecModel

  @config [{"MaxAdds = 1", "MaxAdds = 4"}]
  @listeners ["l1", "l2"]
  @stores ["own", "other"]

  defp command do
    frequency([
      {4, tuple({constant(:add), member_of(@stores), member_of(@listeners)})},
      {2, tuple({constant(:remove), member_of(@stores), member_of(@listeners)})},
      {1, tuple({constant(:other_begin), member_of(@stores)})},
      {4, tuple({constant(:clone), member_of(["own", "own", "other"])})},
      {6, constant(:begin)}
    ])
  end

  property "the runner gets the answers that the specification permits" do
    check all(commands <- list_of(command(), max_length: 40), max_runs: 300) do
      system = start_system()

      try do
        Enum.reduce(commands, {SpecModel.start("ListenerCopy", @config), system}, fn command,
                                                                                     at ->
          at = run(command, at)
          assert_same_state(at)
          at
        end)
      after
        stop_system(system)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The real system
  # ---------------------------------------------------------------------------

  # `ids` has the identifier of each entry of the specification.
  defp start_system do
    counter = :atomics.new(2, signed: false)
    own = Store.start(self(), {:with_owner, counter})
    other = Store.start(self(), {:with_owner, :atomics.new(2, signed: false)})
    :ok = Store.keep_copy(own, counter)
    %{"own" => own, "other" => other, counter: counter, ids: %{}}
  end

  defp stop_system(system) do
    for store <- @stores, do: Process.exit(system[store], :kill)
    Process.delete({Store, :copy})
  end

  @doc false
  def l1(_event), do: :ok
  @doc false
  def l2(_event), do: :ok

  defp callback("l1"), do: &__MODULE__.l1/1
  defp callback("l2"), do: &__MODULE__.l2/1
  defp options(name), do: %{once: name == "l2"}

  # A request of a different process: it has no copy.
  defp by_client(store, request),
    do: Task.await(Task.async(fn -> Store.request(store, request, :stopped) end))

  # ---------------------------------------------------------------------------
  # The operations
  # ---------------------------------------------------------------------------

  defp run({:add, store, name}, {model, system} = at) do
    if SpecModel.enabled?(model, "Add", [store, l(name)]) do
      request = {:add, "x", callback(name), options(name)}
      assert {:added, id} = by_client(system[store], request)
      model = SpecModel.step!(model, "Add", [store, l(name)])
      entry = SpecModel.get(model, "busy")["e"]
      {replied(model), put_in(system.ids[entry], id)}
    else
      at
    end
  end

  defp run({:remove, store, name}, {model, system} = at) do
    case listed(model, store, name) do
      nil ->
        at

      entry ->
        assert by_client(system[store], {:remove, "x", callback(name), false}) == :ok
        {model |> SpecModel.step!("Remove", [e(entry)]) |> replied(), system}
    end
  end

  defp run({:other_begin, store}, {model, system} = at) do
    case listed(model, store, "l2") do
      nil ->
        at

      entry ->
        assert by_client(system[store], {:begin, system.ids[entry]}) == {:ok, callback("l2")}
        {SpecModel.step!(model, "OtherBegin", [e(entry)]), system}
    end
  end

  defp run({:clone, store}, at) do
    {model, system} = ended(at)
    clone = Store.request(system[store], {:clone, "x"}, :stopped)
    model = SpecModel.step!(model, "Clone", [store])
    expected = MapSet.new(SpecModel.get(model, "rest"), &system.ids[&1])
    assert MapSet.new(clone, & &1.id) == expected
    {model, system}
  end

  defp run(:begin, {model, system} = at) do
    case Enum.sort(SpecModel.get(model, "rest")) do
      [] ->
        at

      [entry | _rest] ->
        once? = entry["l"] == "l2"
        listed? = entry in SpecModel.get(model, "list")[entry["s"]]
        reply = Store.request(system[entry["s"]], {:begin, system.ids[entry]}, :stopped)
        assert reply == if(listed?, do: {:ok, callback(entry["l"])}, else: :removed)

        {SpecModel.step!(model, if(once?, do: "BeginOnce", else: "BeginFromList"), [e(entry)]),
         system}
    end
  end

  # The steps of a change: the store increases the counter, and sends the reply.
  defp replied(model), do: model |> SpecModel.step!("Count") |> SpecModel.step!("Reply")

  # The end of the dispatch before a new one: it visits the other listeners of
  # its clone.
  defp ended({model, _system} = at) do
    cond do
      SpecModel.enabled?(model, "End") -> put_elem(at, 0, SpecModel.step!(model, "End"))
      SpecModel.get(model, "disp") == "none" -> at
      true -> ended(run(:begin, at))
    end
  end

  defp listed(model, store, name),
    do: Enum.find(SpecModel.get(model, "list")[store], &(&1["l"] == name))

  defp l("l1"), do: :l1
  defp l("l2"), do: :l2

  # The model value of an entry.
  defp e(entry), do: %{entry | "l" => l(entry["l"])}

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  defp entries(system, store), do: Listeners.entries(:sys.get_state(system[store]).listeners)

  defp assert_same_state({model, system}) do
    for store <- @stores do
      expected = MapSet.new(SpecModel.get(model, "list")[store], &system.ids[&1])
      assert MapSet.new(entries(system, store), & &1.id) == expected
    end

    # The counter of the specification starts at 1.
    assert :atomics.get(system.counter, 2) + 1 == SpecModel.get(model, "count")
    assert SpecModel.get(model, "errors") == MapSet.new()
  end
end
