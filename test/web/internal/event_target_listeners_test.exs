defmodule Web.Internal.EventTargetListenersTest do
  # The event listener list of `Web.Internal.EventTarget.Listeners`,
  # compared with a model: a list in the sequence of the adds, with the
  # steps of the DOM Standard on each item. The model is the simple form of
  # the steps. The real list keeps maps and trees, so that each step costs
  # the same time for each size of the list (audit M-10). A listener
  # belongs to each process that added it (audit L-31). A listener with a
  # signal keeps the handle of its abort algorithm, and each remove of the
  # listener removes the algorithm with one cast (audit M-11): the handles
  # of the test have the pid of the test process, which gets the casts. The
  # add of a listener with a handle reads the signal of the options, and
  # adds no listener for a signal that aborted.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.Internal.EventTarget.Listeners
  alias Web.Test.Signals

  def first(_event), do: :first
  def second(_event), do: :second

  @callbacks [&__MODULE__.first/1, &__MODULE__.second/1]

  # The names of the signals of the adds with a handle: see `signals/0`.
  @signals [:none, :live, :lazy, :remote, :aborted, :stopped, :lazy_aborted]

  # ---------------------------------------------------------------------------
  # The model
  # ---------------------------------------------------------------------------

  defp model_add(model, type, callback, options, owner, watch \\ nil) do
    capture = Map.get(options, :capture, false) == true

    if Enum.any?(model.entries, &same?(&1, type, callback, capture)) do
      entries = Enum.map(model.entries, &add_owner(&1, type, callback, capture, owner))
      {:exists, %{model | entries: entries}}
    else
      entry = %{
        id: model.next_id,
        type: type,
        callback: callback,
        capture: capture,
        passive: Map.get(options, :passive, false) == true,
        once: Map.get(options, :once, false) == true,
        owners: MapSet.new([owner]),
        watch: watch
      }

      {{:added, entry.id},
       %{model | entries: model.entries ++ [entry], next_id: model.next_id + 1}}
    end
  end

  defp add_owner(entry, type, callback, capture, owner) do
    if same?(entry, type, callback, capture),
      do: %{entry | owners: MapSet.put(entry.owners, owner)},
      else: entry
  end

  defp same?(entry, type, callback, capture),
    do: entry.type == type and entry.callback === callback and entry.capture == capture

  defp model_run(model, {:add, type, callback, options}, client),
    do: model_add(model, type, callback, options, client)

  # The test gives each signal a name: see `signals/0`.
  defp model_run(model, {:add, type, callback, options, watch}, client) do
    if Map.get(options, :aborted, false),
      do: {:aborted, model},
      else: model_add(model, type, callback, options, client, watch)
  end

  defp model_run(model, {:remove, type, callback, capture}, _client),
    do: {:ok, %{model | entries: Enum.reject(model.entries, &same?(&1, type, callback, capture))}}

  defp model_run(model, {:remove_watched, token}, _client),
    do: {:ok, %{model | entries: Enum.reject(model.entries, &match?({_pid, ^token}, &1.watch))}}

  defp model_run(model, {:clone, type}, _client) do
    {for(%{type: ^type} = entry <- model.entries, do: Map.take(entry, [:id, :capture, :passive])),
     model}
  end

  defp model_run(model, {:begin, id}, _client) do
    case Enum.find(model.entries, &(&1.id == id)) do
      nil ->
        {:removed, model}

      entry ->
        model =
          if entry.once,
            do: %{model | entries: Enum.reject(model.entries, &(&1.id == id))},
            else: model

        callback =
          if entry.callback == :handler,
            do: Map.get(model.handlers, entry.type),
            else: entry.callback

        {{:ok, callback}, model}
    end
  end

  defp model_run(model, {:set_handler, type, nil}, _client) do
    entries = Enum.reject(model.entries, &(&1.type == type and &1.callback == :handler))
    {:ok, %{model | entries: entries, handlers: Map.delete(model.handlers, type)}}
  end

  defp model_run(model, {:set_handler, type, callback}, client) do
    model = %{model | handlers: Map.put(model.handlers, type, callback)}
    {_reply, model} = model_add(model, type, :handler, %{}, client)
    {:ok, model}
  end

  defp model_run(model, {:get_handler, type}, _client),
    do: {Map.get(model.handlers, type), model}

  defp model_remove_owner(model, owner) do
    entries = Enum.map(model.entries, &%{&1 | owners: MapSet.delete(&1.owners, owner)})
    {gone, kept} = Enum.split_with(entries, &(MapSet.size(&1.owners) == 0))
    types = for %{callback: :handler, type: type} <- gone, do: type
    %{model | entries: kept, handlers: Map.drop(model.handlers, types)}
  end

  # ---------------------------------------------------------------------------
  # The operations
  # ---------------------------------------------------------------------------

  defp operation do
    type = member_of(["a", "b"])
    callback = member_of(@callbacks)
    client = member_of([0, 1, 2])
    id = integer(0..12)

    options =
      fixed_map(%{capture: boolean(), passive: boolean(), once: boolean()})

    frequency([
      {6, tuple({constant(:request), tuple({constant(:add), type, callback, options}), client})},
      {3, tuple({constant(:add_watched), type, callback, options, member_of(@signals), client})},
      {2,
       tuple({constant(:request), tuple({constant(:remove), type, callback, boolean()}), client})},
      {2, tuple({constant(:remove_watched), integer(0..6), client})},
      {2, tuple({constant(:request), tuple({constant(:clone), type}), client})},
      {3, tuple({constant(:request), tuple({constant(:begin), id}), client})},
      {2,
       tuple(
         {constant(:request),
          tuple({constant(:set_handler), type, one_of([constant(nil), callback])}), client}
       )},
      {1, tuple({constant(:request), tuple({constant(:get_handler), type}), client})},
      {1, tuple({constant(:remove_owner), client})}
    ])
  end

  property "each step gives the list, the answer, and the owners of the model" do
    clients = for _ <- 1..3, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(clients, &Process.exit(&1, :kill)) end)
    Process.put(:signals, signals())

    check all(operations <- list_of(operation(), max_length: 30), max_runs: 300) do
      start = {Listeners.new(), %{entries: [], handlers: %{}, next_id: 0}, %{}}
      Process.put(:tokens, [])

      {_list, _model, monitors} =
        Enum.reduce(operations, start, fn operation, {list, model, monitors} ->
          before = Listeners.owners(list)
          watched = watches(model)
          {list, model} = run(operation, list, model, clients)

          # Each listener with a signal that left the list removed its
          # algorithm one time, with a cast.
          assert released() == MapSet.difference(watched, watches(model))

          # The owners whose listeners changed are in `touched`: the
          # monitors of the other processes do not change.
          {touched, _list} = Listeners.take_touched(list)
          after_step = Listeners.owners(list)
          changed = MapSet.symmetric_difference(before, after_step)
          assert MapSet.subset?(changed, MapSet.new(touched))

          {list, monitors} = Listeners.monitor_owners(list, monitors)
          assert list.touched == []
          assert MapSet.new(Map.keys(monitors)) == after_step

          assert Listeners.entries(list) == model.entries
          assert list.handlers == model.handlers
          assert Listeners.empty?(list) == (model.entries == [])

          assert after_step ==
                   model.entries
                   |> Enum.map(& &1.owners)
                   |> Enum.reduce(MapSet.new(), &MapSet.union/2)

          for owner <- clients, do: assert(Listeners.owner?(list, owner) == owner in after_step)
          {list, model, monitors}
        end)

      Enum.each(monitors, fn {_pid, ref} -> Process.demonitor(ref, [:flush]) end)
    end
  end

  defp run({:request, request, client}, list, model, clients) do
    client = Enum.at(clients, client)
    {reply, list} = Listeners.handle(list, request, client)
    {model_reply, model} = model_run(model, request, client)
    assert reply == model_reply
    {list, model}
  end

  # An add with the handle of an abort algorithm: a new token each time. The
  # options have a signal, and the model knows if it aborted.
  defp run({:add_watched, type, callback, options, name, client}, list, model, clients) do
    watch = {self(), make_ref()}
    Process.put(:tokens, [elem(watch, 1) | Process.get(:tokens, [])])
    {signal, aborted?} = Map.fetch!(Process.get(:signals), name)
    client = Enum.at(clients, client)

    {reply, list} =
      Listeners.handle(
        list,
        {:add, type, callback, Map.put(options, :signal, signal), watch},
        client
      )

    request = {:add, type, callback, Map.put(options, :aborted, aborted?), watch}
    {model_reply, model} = model_run(model, request, client)
    assert reply == model_reply, inspect(name)
    {list, model}
  end

  # A remove with the token of an add, or with a new token.
  defp run({:remove_watched, index, client}, list, model, clients) do
    token = Enum.at(Process.get(:tokens, []), index, make_ref())
    run({:request, {:remove_watched, token}, client}, list, model, clients)
  end

  defp run({:remove_owner, client}, list, model, clients) do
    client = Enum.at(clients, client)
    {Listeners.remove_owner(list, client), model_remove_owner(model, client)}
  end

  # The signals of the adds with a handle, by name, and if each one aborted.
  # A signal whose process stopped reads as aborted. A signal on a
  # different node cannot be read with no message: the list adds its
  # listener.
  defp signals do
    live = AbortController.new()
    source = AbortController.new()
    lazy_aborted = AbortSignal.any([live.signal, source.signal])
    :ok = AbortController.abort(source, :stop)
    stopped = AbortController.new().signal
    # `Process.alive?/1` returns after the exit signal of this process.
    true = Process.exit(stopped.pid, :kill)
    false = Process.alive?(stopped.pid)

    %{
      none: {nil, false},
      live: {live.signal, false},
      lazy: {AbortSignal.any([live.signal, AbortController.new().signal]), false},
      remote: {%AbortSignal{pid: Signals.remote_pid(), ref: make_ref()}, false},
      aborted: {AbortSignal.abort(:stop), true},
      stopped: {stopped, true},
      lazy_aborted: {lazy_aborted, true}
    }
  end

  defp watches(model),
    do: for(%{watch: {_pid, token}} <- model.entries, into: MapSet.new(), do: token)

  defp released do
    receive do
      {:"$gen_cast", {:remove_algorithm, token}} -> MapSet.put(released(), token)
    after
      0 -> MapSet.new()
    end
  end

  test "a request that the list does not know changes nothing" do
    list = Listeners.new()
    assert Listeners.handle(list, :unknown, self()) == {{:error, :unknown_request}, list}

    # An add with a handle that is not a pid and a token, or with a token
    # that the list has already.
    assert Listeners.handle(list, {:add, "x", &first/1, %{}, :handle}, self()) ==
             {{:error, :unknown_request}, list}

    token = make_ref()

    {{:added, 0}, list} =
      Listeners.handle(list, {:add, "x", &first/1, %{}, {self(), token}}, self())

    assert Listeners.handle(list, {:add, "y", &first/1, %{}, {self(), token}}, self()) ==
             {{:error, :unknown_request}, list}
  end
end
