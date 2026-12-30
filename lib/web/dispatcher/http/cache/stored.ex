defmodule Web.Dispatcher.HTTP.Cache.Stored do
  @moduledoc false

  # A stored response of the HTTP cache, in the place of
  # `Web.Dispatcher.HTTP.Exchange` in the process of a request: see
  # `Web.Dispatcher.HTTP.Cache`. All the events are ready at the start.

  @behaviour Web.Dispatcher.RequestProcess

  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Internal.ResourceTiming

  @events {__MODULE__, :events}
  @timing {__MODULE__, :timing}

  @doc """
  The response of `item` with the header fields `fields` is the answer to the
  request.
  """
  @spec start(Web.Request.t(), map(), [{String.t(), String.t()}], ResourceTiming.network()) ::
          :stored
  def start(request, %{status: status, protocol: protocol, body: body}, fields, timing) do
    {kind, location} = Exchange.response_kind(request, status, fields)
    head = {:head, kind, status, fields, location, protocol}
    data = if kind == :body and body != "", do: [{:data, body}], else: []
    Process.put(@events, [head | data] ++ [:done])
    Process.put(@timing, timing)
    :stored
  end

  @doc "The parts of the fetch timing info: see `Web.Internal.ResourceTiming`."
  @spec timing() :: ResourceTiming.network()
  def timing, do: Process.get(@timing)

  @impl true
  def next do
    case Process.get(@events) do
      [event | events] ->
        Process.put(@events, events)
        {:ok, event}

      [] ->
        :none
    end
  end

  @impl true
  def handle(_message), do: :unknown

  @impl true
  def wait_time, do: :infinity

  @impl true
  def credit(_bytes), do: :ok

  @impl true
  def read, do: :ok

  @impl true
  def finish, do: :ok

  @impl true
  def close do
    Process.put(@events, [])
    :ok
  end
end
