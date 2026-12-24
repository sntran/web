defmodule Web.CacheStorage do
  @moduledoc """
  The caches of the node by their names, as the interface `CacheStorage` of the
  Service Workers Standard. The functions are the methods of the attribute
  `caches` of the global object.

      iex> cache = Web.await(Web.CacheStorage.open("doc v1"))
      iex> Web.await(Web.Cache.put(cache, "https://example.com/", Web.Response.new("text")))
      iex> response = Web.await(Web.CacheStorage.match("https://example.com/", cache_name: "doc v1"))
      iex> Web.await(Web.Response.text(response))
      "text"
      iex> Web.await(Web.CacheStorage.delete("doc v1"))
      true

  In a browser, each origin has its caches. In the library, all the processes
  of the node share the caches. See `Web.Cache` for the items of a cache, the
  limit of the memory, and the options of a query.

  A cache does not expire. The Standard recommends a version in the name: a new
  version of the application opens a new cache, and deletes the old one.

  Each function returns a promise. A name becomes a string with `to_string/1`,
  as the Standard converts it to a `DOMString`: `nil` becomes `"null"`.
  """

  alias Web.Internal.CacheStore

  @typedoc """
  The options of `match/2`: the options of `t:Web.Cache.options/0`, and
  `:cache_name`.
  """
  @type options :: keyword() | map()

  @doc """
  Gives a promise of the first response that matches `request` in the caches,
  or `nil`, as `match(request, options)`. The function searches the caches in
  the sequence of their creation.

  ## Options

  The options of a query of `Web.Cache`, and `:cache_name`: the name of the only
  cache to search. The promise gives `nil` if that cache does not exist.
  """
  @spec match(Web.Cache.request_info(), options()) :: Web.Promise.t()
  def match(request, options \\ []) do
    Web.Cache.promise(fn ->
      # The check of the options comes before the search for the name.
      _options = Web.Cache.__options__(options)
      ids = options |> Web.Cache.__member__(:cache_name) |> ids()
      Web.Cache.first(ids, request, options)
    end)
  end

  defp ids(nil), do: for({_name, id} <- CacheStore.names(), do: id)
  defp ids(name), do: name |> name!() |> CacheStore.whereis() |> List.wrap()

  @doc """
  Gives a promise of `true` if the cache `name` exists, as `has(cacheName)`.
  """
  @spec has(String.t()) :: Web.Promise.t()
  def has(name), do: Web.Cache.promise(fn -> CacheStore.whereis(name!(name)) != nil end)

  @doc """
  Gives a promise of the `Web.Cache` with the name `name`, as `open(cacheName)`.
  The function makes the cache if it does not exist.

  The promise rejects with `Web.QuotaExceededError` when the caches have no
  space for a new name.
  """
  @spec open(String.t()) :: Web.Promise.t()
  def open(name) do
    Web.Cache.promise(fn ->
      case CacheStore.open(name!(name)) do
        {:ok, id} -> %Web.Cache{id: id}
        {:error, error} -> Web.Promise.reject(error)
      end
    end)
  end

  @doc """
  Deletes the cache `name`, as `delete(cacheName)`. Gives a promise of `true`,
  or of `false` if the cache does not exist.

  A `Web.Cache` of the deleted cache continues to work, as the Standard
  specifies: a request that uses it can end its work. No different process can
  open that cache, and `open/1` makes a new one. A `Web.Cache` is a value: the
  library cannot know when a process uses it for the last time. Thus the items
  stay for a time after the delete or after the last write: the setting
  `config :web, linger: ms`, 5000 ms by default. When the caches need the
  space, the items go away before that time. The object is then an empty cache.
  """
  @spec delete(String.t()) :: Web.Promise.t()
  def delete(name), do: Web.Cache.promise(fn -> CacheStore.delete(name!(name)) end)

  @doc """
  Gives a promise of the names of the caches, in the sequence of their creation,
  as `keys()`.

  ## Examples

      iex> Web.await(Web.CacheStorage.open("doc names"))
      iex> "doc names" in Web.await(Web.CacheStorage.keys())
      true
  """
  @spec keys() :: Web.Promise.t()
  def keys, do: Web.Cache.promise(fn -> for {name, _id} <- CacheStore.names(), do: name end)

  defp name!(nil), do: "null"

  defp name!(name) do
    to_string(name)
  rescue
    Protocol.UndefinedError ->
      reraise Web.TypeError,
              [message: "The name of a cache is not a string: #{inspect(name)}."],
              __STACKTRACE__
  end
end
