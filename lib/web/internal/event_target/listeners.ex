defmodule Web.Internal.EventTarget.Listeners do
  @moduledoc false

  # The event listener list of an event target, as the DOM Standard
  # specifies it, and the event handlers of the HTML Standard. The list is a
  # value: the process of a target keeps it. See
  # `Web.Internal.EventTarget.Store` and `Web.AbortSignal`.
  #
  # Each listener belongs to each process that added it, its owners: a
  # process that adds a listener that is in the list does not add it again,
  # but the listener then also belongs to that process. The process of the
  # target monitors the owners: when an owner stops, each listener that
  # belongs to no other owner goes away. Thus a target with no owner and no
  # listener has no use, and its process can stop.
  #
  # An event handler, such as `onabort`, is a listener with the callback
  # `:handler`. It has its place in the list from the time when it gets a
  # callback, until it gets `nil`, as the HTML Standard specifies.
  #
  # A listener with the option `signal` has the handle of its abort
  # algorithm (see `Web.AbortSignal.__add_algorithm__/4`): the pid of the
  # process of the signal and a token. The algorithm removes the listener
  # with the token (`{:remove_watched, token}`), not with the id: a
  # different process cannot remove the listener with a number that it
  # guesses. Each remove of the listener removes its algorithm from the
  # signal with a cast, the one effect of this module on a different
  # process: the process of the target never waits for the process of a
  # signal. At the add, the list reads the signal with no message, and adds
  # no listener for a signal that aborted: see "The read of the signal at
  # the add". The specification is `tla/ListenerSignal.tla`.

  #
  # Each operation costs the same time for each size of the list, except
  # the clone of the listeners of a type, which is linear in their number.
  # The ids of the listeners grow: the sequence of the ids is the sequence
  # of the list.

  defstruct entries: %{},
            types: %{},
            index: %{},
            watched: %{},
            owned: %{},
            touched: [],
            handlers: %{},
            next_id: 0

  @type callback :: (term() -> any()) | (-> any())

  @type entry :: %{
          id: non_neg_integer(),
          type: String.t(),
          callback: callback() | :handler,
          capture: boolean(),
          passive: boolean(),
          once: boolean(),
          owners: MapSet.t(pid()),
          watch: Web.AbortSignal.algorithm_handle() | nil
        }

  # `entries` maps an id to its listener. `types` has the ids of each type,
  # in their sequence. `index` maps the type, the callback, and the capture
  # of a listener to its id. `watched` maps the token of the abort
  # algorithm of a listener to its id. `owned` has the ids of each owner.
  # `touched` has the owners whose listeners changed: see `take_touched/1`.
  @type t :: %__MODULE__{
          entries: %{optional(non_neg_integer()) => entry()},
          types: %{optional(String.t()) => :gb_sets.set(non_neg_integer())},
          index: %{optional({String.t(), callback() | :handler, boolean()}) => non_neg_integer()},
          watched: %{optional(reference()) => non_neg_integer()},
          owned: %{optional(pid()) => MapSet.t(non_neg_integer())},
          touched: [pid()],
          handlers: %{optional(String.t()) => callback()},
          next_id: non_neg_integer()
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  The steps "add an event listener", from step 5: a listener with the same
  type, callback, and capture is not added again, but it then also belongs
  to `owner`. A new listener keeps `watch`, the handle of the abort
  algorithm of its signal, or `nil`. Returns `{:added, id, list}` or
  `{:exists, list}`: the caller then removes the algorithm of `watch`.
  """
  @spec add(t(), String.t(), callback(), map(), pid(), Web.AbortSignal.algorithm_handle() | nil) ::
          {:added, non_neg_integer(), t()} | {:exists, t()}
  def add(%__MODULE__{} = list, type, callback, options, owner, watch \\ nil) do
    capture = Map.get(options, :capture, false) == true
    # Two functions are the same callback when they are equal: they come
    # from the same code, and they have the same values of the variables
    # that they use. A key of a map is equal only to an exactly equal term,
    # as `===/2`.
    key = {type, callback, capture}

    case Map.fetch(list.index, key) do
      {:ok, id} -> {:exists, add_owner(list, id, owner)}
      :error -> add_new(list, key, options, owner, watch)
    end
  end

  defp add_owner(list, id, owner) do
    entry = Map.fetch!(list.entries, id)

    if MapSet.member?(entry.owners, owner) do
      list
    else
      %{
        list
        | entries: Map.put(list.entries, id, %{entry | owners: MapSet.put(entry.owners, owner)}),
          owned: Map.update(list.owned, owner, MapSet.new([id]), &MapSet.put(&1, id)),
          touched: [owner | list.touched]
      }
    end
  end

  defp add_new(list, {type, callback, capture} = key, options, owner, watch) do
    id = list.next_id

    entry = %{
      id: id,
      type: type,
      callback: callback,
      capture: capture,
      passive: Map.get(options, :passive, false) == true,
      once: Map.get(options, :once, false) == true,
      owners: MapSet.new([owner]),
      watch: watch
    }

    ids = Map.get_lazy(list.types, type, &:gb_sets.empty/0)

    list = %{
      list
      | entries: Map.put(list.entries, id, entry),
        types: Map.put(list.types, type, :gb_sets.add_element(id, ids)),
        index: Map.put(list.index, key, id),
        watched: watch(list.watched, watch, id),
        owned: Map.update(list.owned, owner, MapSet.new([id]), &MapSet.put(&1, id)),
        touched: [owner | list.touched],
        next_id: id + 1
    }

    {:added, id, list}
  end

  defp watch(watched, nil, _id), do: watched
  defp watch(watched, {_pid, token}, id), do: Map.put(watched, token, id)

  @doc "The steps of `removeEventListener`: the listener with this type, callback, and capture."
  @spec remove(t(), String.t(), callback(), boolean()) :: t()
  def remove(%__MODULE__{} = list, type, callback, capture) do
    case Map.fetch(list.index, {type, callback, capture}) do
      {:ok, id} -> remove_id(list, id)
      :error -> list
    end
  end

  @doc """
  The abort steps of a listener with a signal: removes the listener whose
  abort algorithm has this token.
  """
  @spec remove_watched(t(), reference()) :: t()
  def remove_watched(%__MODULE__{} = list, token) do
    case Map.fetch(list.watched, token) do
      {:ok, id} -> remove_id(list, id)
      :error -> list
    end
  end

  @doc """
  Removes the listener with this id. The list must have the id: each
  caller finds it in `entries`, `index`, `watched`, or `owned` first. No
  request has an id: a different process cannot remove a listener with a
  number that it guesses. The signal of the listener then removes its
  abort algorithm: see `release/1`.
  """
  @spec remove_id(t(), non_neg_integer()) :: t()
  def remove_id(%__MODULE__{} = list, id) do
    {entry, entries} = Map.pop!(list.entries, id)
    :ok = release(entry.watch)
    ids = :gb_sets.delete(id, Map.fetch!(list.types, entry.type))
    list = Enum.reduce(entry.owners, list, &disown(&2, &1, id))

    %{
      list
      | entries: entries,
        types:
          if(:gb_sets.is_empty(ids),
            do: Map.delete(list.types, entry.type),
            else: Map.put(list.types, entry.type, ids)
          ),
        index: Map.delete(list.index, {entry.type, entry.callback, entry.capture}),
        watched: unwatch(list.watched, entry.watch)
    }
  end

  defp unwatch(watched, nil), do: watched
  defp unwatch(watched, {_pid, token}), do: Map.delete(watched, token)

  # The listener left its target: its abort algorithm leaves its signal.
  # The cast does not wait for the process of the signal.
  defp release(nil), do: :ok
  defp release(watch), do: Web.AbortSignal.__remove_algorithm__(watch)

  # The listener `id` does not belong to `owner` now.
  defp disown(list, owner, id) do
    owned = MapSet.delete(Map.fetch!(list.owned, owner), id)

    owned =
      if MapSet.size(owned) == 0,
        do: Map.delete(list.owned, owner),
        else: Map.put(list.owned, owner, owned)

    %{list | owned: owned, touched: [owner | list.touched]}
  end

  @doc """
  The steps for a process that stopped: its listeners and event handlers
  do not belong to it now. Removes each listener and event handler that
  belongs to no other process.
  """
  @spec remove_owner(t(), pid()) :: t()
  def remove_owner(%__MODULE__{} = list, owner) do
    list.owned
    |> Map.get(owner, MapSet.new())
    |> Enum.reduce(list, fn id, list ->
      entry = Map.fetch!(list.entries, id)
      owners = MapSet.delete(entry.owners, owner)

      cond do
        MapSet.size(owners) > 0 ->
          list = %{list | entries: Map.put(list.entries, id, %{entry | owners: owners})}
          disown(list, owner, id)

        entry.callback == :handler ->
          list = remove_id(list, id)
          %{list | handlers: Map.delete(list.handlers, entry.type)}

        true ->
          remove_id(list, id)
      end
    end)
  end

  @doc "The processes that own a listener."
  @spec owners(t()) :: MapSet.t(pid())
  def owners(%__MODULE__{owned: owned}), do: MapSet.new(Map.keys(owned))

  @doc "Tells if the process owns a listener."
  @spec owner?(t(), pid()) :: boolean()
  def owner?(%__MODULE__{owned: owned}, pid), do: Map.has_key?(owned, pid)

  @doc """
  Returns the owners whose listeners changed after the last call, and the
  list with no such owner. The process of a target uses them to change
  its monitors.
  """
  @spec take_touched(t()) :: {[pid()], t()}
  def take_touched(%__MODULE__{touched: touched} = list), do: {touched, %{list | touched: []}}

  @doc "The listeners, in their sequence."
  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: entries}),
    do: entries |> Map.values() |> Enum.sort_by(& &1.id)

  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{entries: entries}), do: entries == %{}

  @doc """
  The clone of the listeners of a type, for the steps "invoke". Each item
  has the id, the capture, and the passive of a listener.
  """
  @spec clone(t(), String.t()) :: [
          %{id: non_neg_integer(), capture: boolean(), passive: boolean()}
        ]
  def clone(%__MODULE__{} = list, type) do
    case Map.fetch(list.types, type) do
      {:ok, ids} ->
        for id <- :gb_sets.to_list(ids),
            do: Map.take(Map.fetch!(list.entries, id), [:id, :capture, :passive])

      :error ->
        []
    end
  end

  @doc """
  The start of the call of one listener of a clone, in the steps "inner
  invoke". Returns `:removed` for a listener that was removed after the
  clone. A listener with the option `once` is removed now. Returns
  `{:ok, callback, list}`: the callback of an event handler is its value
  now.
  """
  @spec begin(t(), non_neg_integer()) :: {:ok, callback() | nil, t()} | {:removed, t()}
  def begin(%__MODULE__{} = list, id) do
    case Map.fetch(list.entries, id) do
      :error ->
        {:removed, list}

      {:ok, entry} ->
        list = if entry.once, do: remove_id(list, id), else: list
        {:ok, callback(list, entry), list}
    end
  end

  @doc """
  Sets the event handler of a type. A callback that is `nil` removes it
  and its place in the list.
  """
  @spec set_handler(t(), String.t(), callback() | nil, pid()) :: t()
  def set_handler(%__MODULE__{} = list, type, nil, _owner) do
    list = remove(list, type, :handler, false)
    %{list | handlers: Map.delete(list.handlers, type)}
  end

  def set_handler(%__MODULE__{} = list, type, callback, owner) do
    list = %{list | handlers: Map.put(list.handlers, type, callback)}

    case add(list, type, :handler, %{}, owner) do
      {:added, _id, list} -> list
      {:exists, list} -> list
    end
  end

  @spec get_handler(t(), String.t()) :: callback() | nil
  def get_handler(%__MODULE__{handlers: handlers}, type), do: Map.get(handlers, type)

  @doc """
  Does a request of a client of the process of a target. The process
  calls this function with the pid of the client. Returns the answer and
  the new list. The add of a listener with the handle of an abort algorithm
  answers `:aborted` for a signal that aborted.
  """
  @spec handle(t(), term(), pid()) :: {term(), t()}
  def handle(list, {:add, type, callback, options}, client),
    do: add_reply(add(list, type, callback, options, client))

  # A token that the list has already is not a new handle: the request
  # changes nothing. A signal that aborted takes no listener: see "The read
  # of the signal at the add" below.
  def handle(list, {:add, type, callback, options, {pid, token} = watch}, client)
      when is_pid(pid) and is_reference(token) and not is_map_key(list.watched, token) do
    if Web.AbortSignal.__aborted_here__(Map.get(options, :signal)) == true,
      do: {:aborted, list},
      else: add_reply(add(list, type, callback, options, client, watch))
  end

  def handle(list, {:remove, type, callback, capture}, _client),
    do: {:ok, remove(list, type, callback, capture)}

  def handle(list, {:remove_watched, token}, _client), do: {:ok, remove_watched(list, token)}
  def handle(list, {:clone, type}, _client), do: {clone(list, type), list}

  def handle(list, {:begin, id}, _client) do
    case begin(list, id) do
      {:ok, callback, list} -> {{:ok, callback}, list}
      {:removed, list} -> {:removed, list}
    end
  end

  def handle(list, {:set_handler, type, callback}, client),
    do: {:ok, set_handler(list, type, callback, client)}

  def handle(list, {:get_handler, type}, _client), do: {get_handler(list, type), list}

  # A request that the list does not know changes nothing.
  def handle(list, _request, _client), do: {{:error, :unknown_request}, list}

  @doc """
  The answer of `handle/3` to a request of a dispatch that does not change the
  list. Returns `:change` for the begin of a listener with `once`, which changes
  the list.
  """
  @spec read(t(), {:clone, String.t()} | {:begin, term()}) :: {:ok, term()} | :change
  def read(list, {:clone, type}), do: {:ok, clone(list, type)}

  def read(list, {:begin, id}) do
    case list.entries do
      %{^id => %{once: true}} -> :change
      %{^id => entry} -> {:ok, {:ok, callback(list, entry)}}
      %{} -> {:ok, :removed}
    end
  end

  # ---------------------------------------------------------------------------
  # The read of the signal at the add
  #
  # Step 2 of "add an event listener": a listener whose signal aborted is
  # not added. The process that adds the listener reads the signal before
  # it adds the abort algorithm, and again after the add of the listener
  # (see `Web.EventTarget.__add__/4`). Between the two reads, the signal can
  # abort and run the algorithm before the add of the listener: the
  # algorithm then finds no listener. When the process that adds the
  # listener stops before its second read, no process removes the
  # listener.
  #
  # Thus the list reads the signal itself at the add of a listener with a
  # handle, with no message (see `Web.AbortSignal.__aborted_here__/1`), and
  # adds no listener for a signal that aborted. The answer `:aborted` tells
  # the process that adds the listener to remove the new algorithm.
  #
  # The read finds each abort that comes before the add, for a signal on
  # this node. The abort changes the state of the signal before the process
  # of the signal gives its algorithms to the process that runs them. The
  # algorithms of a signal that depends on others run after the state of its
  # source changed, and the read of such a signal reads its sources. The
  # algorithm of a listener removes the listener with a request to the
  # process of the target, and the read and the add are in one request of
  # that process. Thus:
  #
  #   * when the process of the target does the add before the change of the
  #     state, the request of the algorithm comes after that change, thus
  #     after the add, and removes the listener;
  #   * when the process of the target does the request of the algorithm
  #     first (the list has no listener with its token, and the request
  #     changes nothing), the state changed before the add: the read finds
  #     the abort, and the list adds no listener.
  #
  # A process of a signal that was killed runs no algorithm: a listener that
  # the list has at that time stays.
  #
  # A signal on a different node, and a signal with a source on a
  # different node, need a call for the read: the answer of the read is
  # `:unknown`, and the list adds the listener. Then only the second read
  # of the process that adds the listener removes it after an abort that
  # came before the add. When that process stops before its second read,
  # the listener can stay after the abort. The specification is
  # `tla/ListenerSignal.tla`, with the constant `Remote`.
  # ---------------------------------------------------------------------------

  @doc """
  Monitors each owner of a listener that is not monitored, and stops the
  monitor of each process that owns no listener now. `monitors` maps a pid
  to its monitor. Looks only at the owners whose listeners changed: see
  `take_touched/1`. Returns the list and the monitors.
  """
  @spec monitor_owners(t(), %{optional(pid()) => reference()}) ::
          {t(), %{optional(pid()) => reference()}}
  def monitor_owners(list, monitors) do
    {touched, list} = take_touched(list)
    {list, Enum.reduce(touched, monitors, &monitor_owner(&2, &1, owner?(list, &1)))}
  end

  @doc """
  Monitors `pid` when `owner?` is true, and stops its monitor when
  `owner?` is false.
  """
  @spec monitor_owner(%{optional(pid()) => reference()}, pid(), boolean()) ::
          %{optional(pid()) => reference()}
  def monitor_owner(monitors, pid, true),
    do: Map.put_new_lazy(monitors, pid, fn -> Process.monitor(pid) end)

  def monitor_owner(monitors, pid, false) do
    case Map.pop(monitors, pid) do
      {nil, monitors} ->
        monitors

      {ref, monitors} ->
        Process.demonitor(ref, [:flush])
        monitors
    end
  end

  defp add_reply({:added, id, list}), do: {{:added, id}, list}
  defp add_reply({:exists, list}), do: {:exists, list}

  defp callback(list, %{callback: :handler, type: type}), do: get_handler(list, type)
  defp callback(_list, %{callback: callback}), do: callback
end
