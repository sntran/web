defmodule Web.Internal.DOM.Server do
  @moduledoc false
  # The process that has the documents which changed, for one owner: see
  # `Web.Internal.DOM.Handle`, and `tla/LiveDocument.tla`.
  #
  # ## The life of a document
  #
  # `Web.DOMParser` gives a value with no process. The first change:
  #
  #   1. starts the process of the owner, or finds it. Its key in the registry of
  #      `LazyStream` is `{Web.Document, owner}`, so there is one for each owner;
  #   2. sends the tree with the change. The process registers
  #      `{Web.Document, tree id}`. When a different process was faster, the change
  #      has no effect, and the caller starts again with that process;
  #   3. sets the flag of the tree, and then does the change. From now on, each
  #      process that has a node of the value asks this process.
  #
  # All documents of an owner are in one process. Thus a node can go from one to
  # the other, and each other node sees the two documents before the move or
  # after it. The process stops with its owner. The flag stays, so a node then
  # gives an error, and never the document as it was before the changes.
  #
  # No function of a user runs here: a caller gives the name of a function of the
  # library. An error of a change goes to the caller.

  use GenServer

  alias Web.DOMException
  alias Web.Internal.DOM
  alias Web.Internal.DOM.{Changes, Mutation}
  alias Web.Internal.LazyStream

  @doc "The process of an owner."
  @spec start(pid()) :: pid()
  def start(owner) do
    case LazyStream.start_server(__MODULE__, owner, {Web.Document, owner}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @doc "The process of a document that changed. Raises when it stopped."
  @spec find!(reference()) :: pid()
  def find!(id), do: find(id) || stopped!()

  @doc "The process of a document that changed, or `nil`."
  @spec find(reference()) :: pid() | nil
  def find(id), do: LazyStream.whereis({Web.Document, id})

  @doc """
  Calls a function with a tree, an index, and more arguments. The result is a value,
  an index (`:one`), or a list of indexes (`:many`).
  """
  @spec read(pid(), :value | :one | :many, Mutation.place(), function(), [term()]) :: term()
  def read(pid, form, place, fun, args), do: call(pid, {:read, form, place, fun, args})

  @doc "The place that a node has now."
  @spec place(pid(), Mutation.place()) :: Mutation.place()
  def place(pid, place), do: call(pid, {:place, place})

  @doc """
  Takes the trees, and calls a function of `Web.Internal.DOM.Mutation`. The result
  is `:different` when a different process has one of the trees, and `:stopped` when
  the process stopped before the change.
  """
  @spec change(pid(), [DOM.t()], atom(), [term()]) ::
          {:value, term()} | {:node, tuple()} | :different | :stopped
  def change(pid, trees, name, args), do: request(pid, {:change, trees, name, args})

  defp call(pid, request) do
    with :stopped <- request(pid, request), do: stopped!()
  end

  defp request(pid, request) do
    case GenServer.call(pid, request, :infinity) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  catch
    :exit, _reason -> :stopped
  end

  @spec stopped!() :: no_return()
  def stopped! do
    raise DOMException,
      name: "InvalidStateError",
      message: "The document changed, and the process that owns its changes stopped."
  end

  @impl true
  def init(owner) do
    Process.monitor(owner)
    {:ok, owner}
  end

  @impl true
  def handle_call(request, _from, owner) do
    {:reply, {:ok, run(request)}, owner}
  rescue
    error -> {:reply, {:error, error}, owner}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, owner, _reason}, owner), do: {:stop, :normal, owner}
  def handle_info(_message, owner), do: {:noreply, owner}

  defp run({:place, place}), do: Mutation.resolve(place)

  defp run({:read, form, place, fun, args}) do
    {id, index} = Mutation.resolve(place)
    result = apply(fun, [Mutation.tree(id), index | args])

    case form do
      :value -> result
      :one -> result && given({id, result})
      :many -> Enum.map(result, &given({id, &1}))
    end
  end

  defp run({:change, trees, name, args}) do
    if Enum.all?(trees, &take/1) and known?(args) do
      case apply(Mutation, name, pointers(args)) do
        {:node, place} ->
          {:node, given(place)}

        {:content, content} ->
          true = take(content)
          {:node, given({content.id, 0})}

        result ->
          result
      end
    else
      :different
    end
  end

  # The tree stays here from now on. Returns `false` when it is in a different
  # process, or when it was in one that stopped after the caller read the flag: the
  # tree of the caller does not have its changes.
  defp take(%{host: {host, index}} = tree) when is_struct(host),
    do: take(host) and take(%{tree | host: {host.id, index}})

  defp take(%{id: id} = tree) do
    case Registry.register(LazyStream.registry(), {Web.Document, id}, nil) do
      {:ok, _pid} ->
        new = :atomics.get(tree.flag, 1) == 0

        if new do
          tree |> Changes.new() |> Mutation.put()
          :atomics.put(tree.flag, 1, 1)
        else
          Registry.unregister(LazyStream.registry(), {Web.Document, id})
        end

        new

      {:error, {:already_registered, pid}} ->
        pid == self()
    end
  end

  # A tree that changed while the caller prepared the call is not in `trees`.
  defp known?(args) do
    Enum.all?(args, fn
      {:node, id, _index} -> Mutation.tree(id) != nil
      list when is_list(list) -> known?(list)
      _other -> true
    end)
  end

  # A program gets this node.
  defp given({id, index}) do
    tree = id |> Mutation.tree() |> Changes.give(index)
    Mutation.put(tree)
    {id, DOM.kind(tree, index), index}
  end

  defp pointers(args) do
    Enum.map(args, fn
      {:node, id, index} -> Mutation.resolve({id, index})
      list when is_list(list) -> pointers(list)
      other -> other
    end)
  end
end
