defmodule Web.Dispatcher.HTTP.Cache.Recorder do
  @moduledoc false

  # The exchange of a request whose response goes in the HTTP cache also: see
  # `Web.Dispatcher.HTTP.Cache`. The module gives the events of
  # `Web.Dispatcher.HTTP.Exchange`, and keeps a copy of the body.
  #
  # The store gets the response at the end of the body, before the caller gets
  # the end: a new fetch of a process that read the body finds the response. RFC
  # 9111 (section 3.3): a body that does not end is not a full response, thus
  # it does not go in the store.
  #
  # The body goes in the cache after the content decoding. When it becomes
  # larger than the largest item of the store, the copy goes away.

  @behaviour Web.Dispatcher.RequestProcess

  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Internal.HTTPCache.Rules
  alias Web.Internal.HTTPCache.Store
  alias Web.Internal.ResourceTiming

  @state {__MODULE__, :state}

  @doc "The response `item` of the exchange goes in the cache at the end of its body."
  @spec start(Store.key(), Rules.item(), pos_integer() | :infinity) :: :ok
  def start(key, item, quota) do
    Process.put(@state, {key, item, quota})
    :ok
  end

  @doc "FALSE when the body is too large for the store."
  @spec active?() :: boolean()
  def active?, do: Process.get(@state) != nil

  @doc "The parts of the fetch timing info: see `Web.Internal.ResourceTiming`."
  @spec timing() :: ResourceTiming.network()
  def timing, do: Exchange.timing()

  @impl true
  def next do
    event = Exchange.next()

    case {event, Process.get(@state)} do
      {{:ok, {:data, piece}}, {key, item, quota}} -> record(piece, key, item, quota)
      {{:ok, :done}, {key, item, quota}} -> store(key, item, quota)
      _no_part_of_the_body -> :ok
    end

    event
  end

  # The virtual machine appends to the same binary, thus a body in many small
  # pieces costs only its bytes.
  defp record(piece, key, item, quota) do
    body = <<item.body::binary, piece::binary>>
    fits? = byte_size(body) <= Store.item_limit(quota)
    Process.put(@state, if(fits?, do: {key, %{item | body: body}, quota}))
  end

  # The virtual machine removes the free space at the end of the binary when it
  # sends the binary to the store.
  defp store(key, item, quota) do
    Process.put(@state, nil)
    size = Exchange.timing().encoded_size
    Store.put(key, %{item | encoded_size: size}, quota)
  end

  @impl true
  def handle(message), do: Exchange.handle(message)

  @impl true
  def wait_time, do: Exchange.wait_time()

  @impl true
  def expire, do: Exchange.expire()

  @impl true
  def credit(bytes), do: Exchange.credit(bytes)

  @impl true
  def read, do: Exchange.read()

  @impl true
  def finish, do: Exchange.finish()

  @impl true
  def close, do: Exchange.close()
end
