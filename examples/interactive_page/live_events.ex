defmodule Shop.LiveEvents do
  @moduledoc """
  The server side of `live_events.js`: server-sent events for each open page. The
  page sends its own events as a `POST`: thus its state is only in its URL. See
  `Shop.Live`.
  """

  use Web

  alias Shop.Live

  # A comment finds a page that went away with no message, and tells a proxy that the
  # connection is in use. The HTML Standard recommends one each 15 seconds.
  @ping 15_000

  @doc "Gives the response with the events of a page."
  def open(request, options) do
    url = URL.new(Request.url(request))

    # The browser connects again by itself, with the `id` of the last event.
    version =
      Headers.get(request.headers, "last-event-id") ||
        URLSearchParams.get(URL.search_params(url), "version") || ""

    events =
      Stream.transform(messages(options), nil, fn
        :open, nil ->
          {message, shown} = Live.show(url, version, nil, options)
          {[event(message)], shown}

        :ping, shown ->
          {[": ping\n\n"], shown}

        {:message, message}, shown ->
          {message, shown} = Live.change(message, shown, options)
          {if(message, do: [event(message)], else: []), shown}
      end)

    Response.new(ReadableStream.from(events),
      headers: %{"content-type" => "text/event-stream", "cache-control" => "no-store"}
    )
  end

  # JSON has no line feed: the message is one line.
  defp event(message), do: "id: #{message.version}\ndata: #{JSON.encode!(message)}\n\n"

  # The messages of the channel start before the first page: the page then misses no
  # change.
  defp messages(options) do
    channel = BroadcastChannel.new(options.channel)

    ReadableStream.new(%{
      start: fn controller ->
        enqueue(controller, :open)
        BroadcastChannel.onmessage(channel, &enqueue(controller, {:message, &1.data}))
        # The interval stops with this stream.
        Web.set_interval(fn -> enqueue(controller, :ping) end, Map.get(options, :ping, @ping))
      end,
      cancel: fn _reason -> BroadcastChannel.close(channel) end
    })
  end

  # The page can go away at the same time.
  defp enqueue(controller, chunk) do
    ReadableStreamDefaultController.enqueue(controller, chunk)
  rescue
    TypeError -> :ok
  end
end
