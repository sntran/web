defmodule Web.Internal.BlobURLStore do
  @moduledoc false

  # The blob URL store of the File API: a map from each blob URL to its
  # blob URL entry. `Web.URL.create_object_url/1` adds an entry, and
  # `Web.URL.revoke_object_url/1` removes it.
  #
  # The store is one process of the application for the node, with a
  # table that each process can read: the steps "resolve a blob URL" read
  # the table, and only this process writes to it.
  #
  # The lifetime of an entry: the File API removes the entries of a global
  # when the global goes away. On the BEAM, the global of an entry is the
  # process that made it. The store monitors each such process, and
  # removes its entries when it stops. Thus a URL that a process forgets to
  # revoke does not stay.
  #
  # A second table of the store keeps the URLs of each process, as keys
  # `{owner, url}` in sequence (`:ordered_set`). At the stop of a process,
  # the store reads only the keys of that process: the work is for its own
  # entries, not for each entry of the table. The state of the process
  # stays small: a crash report or a call of `:sys` copies it.
  #
  # The design has no race of two writers: only the store writes, and it
  # does the requests one at a time. A process that stops while its add
  # waits in the mailbox: the store then monitors a process that stopped,
  # and the monitor gives the stop at once. A process with a monitor that
  # stops after an add: the stop comes after the add, because the signals
  # from one process come in their sequence. A request that read the table
  # before a revoke keeps the blob, as the URL Standard specifies: see
  # `Web.Request`.
  #
  # Each process of the node can send a message to the store. The store
  # takes a `:DOWN` message only for a monitor that it made: a different
  # process cannot revoke the URLs of a process. It ignores an add with a
  # value of a wrong type, and a message, a call, or a cast that it does not
  # know.

  use GenServer

  @table __MODULE__

  @doc false
  def start_link(_init), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The steps "add an entry to the blob URL store": `url` gets `blob`, for
  the calling process.
  """
  @spec add(String.t(), Web.Blob.t() | Web.File.t()) :: :ok
  def add(url, blob), do: GenServer.call(__MODULE__, {:add, url, blob, self()})

  @doc """
  The steps "remove an entry from the blob URL store". A URL that is not
  in the store has no effect.
  """
  @spec remove(String.t()) :: :ok
  def remove(url), do: GenServer.call(__MODULE__, {:remove, url})

  @doc """
  The steps "resolve a blob URL": the object of the entry of `url`, or
  `nil`. `url` is the serialization of the URL with no fragment.
  """
  @spec resolve(String.t()) :: Web.Blob.t() | Web.File.t() | nil
  def resolve(url) do
    case :ets.lookup(@table, url) do
      [{^url, object, _owner}] -> object
      [] -> nil
    end
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    owners = :ets.new(:web_blob_url_owners, [:private, :ordered_set])
    {:ok, %{monitors: %{}, owners: owners}}
  end

  @impl true
  def handle_call({:add, url, %struct{} = blob, owner}, _from, state)
      when is_binary(url) and struct in [Web.Blob, Web.File] and is_pid(owner) do
    forget(state, url)
    true = :ets.insert(@table, {url, blob, owner})
    true = :ets.insert(state.owners, {{owner, url}})
    monitors = Map.put_new_lazy(state.monitors, owner, fn -> Process.monitor(owner) end)
    {:reply, :ok, %{state | monitors: monitors}}
  end

  def handle_call({:remove, url}, _from, state) do
    forget(state, url)
    true = :ets.delete(@table, url)
    {:reply, :ok, state}
  end

  # A call that the store does not know: the caller gets no answer.
  def handle_call(_request, _from, state), do: {:noreply, state}

  @impl true
  def handle_cast(_request, state), do: {:noreply, state}

  # The key of the second table is bound in part: the store reads only the
  # keys of `owner`.
  @impl true
  def handle_info({:DOWN, ref, :process, owner, _reason}, state) do
    case Map.fetch(state.monitors, owner) do
      {:ok, ^ref} ->
        urls = :ets.select(state.owners, [{{{owner, :"$1"}}, [], [:"$1"]}])
        Enum.each(urls, &:ets.delete(@table, &1))
        _count = :ets.select_delete(state.owners, [{{{owner, :_}}, [], [true]}])
        {:noreply, %{state | monitors: Map.delete(state.monitors, owner)}}

      _not_a_monitor ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Removes the key of the owner of the entry of `url`, before a revoke, or
  # before an add that replaces the entry.
  defp forget(state, url) do
    case :ets.lookup(@table, url) do
      [{^url, _object, owner}] -> true = :ets.delete(state.owners, {owner, url})
      [] -> true
    end
  end
end
