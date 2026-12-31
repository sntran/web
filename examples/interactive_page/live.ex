defmodule Shop.Live do
  @moduledoc """
  The server side of `live.js`: a loop for each open page.

  An event is `:open`, a form of the page, or a message of a `BroadcastChannel`.
  For each event, the function `change` gives the new state of the page, and the
  HTML of the places that changed.
  """

  use Web

  @doc "Accepts the WebSocket of a page. The result is the response of the handler."
  def open(request, event, channel, state, change) do
    stream = WebSocketStream.new(request)
    work = Promise.then(stream.opened, &loop(&1, channel, state, change))

    # The end of the loop, also with a fault, closes the socket: the page then
    # connects again.
    ExtendableEvent.wait_until(
      event,
      Promise.finally(work, fn -> WebSocketStream.close(stream) end)
    )

    stream
  end

  @doc "The fields of a form: the body of a POST and a message of the page have the same format."
  def form(text), do: Map.new(URLSearchParams.new(text))

  defp loop(%{readable: messages, writable: writable}, channel, state, change) do
    socket = WritableStream.get_writer(writable)

    Enum.reduce(events(messages, channel), state, fn event, state ->
      {state, html} = change.(event, state)
      if html != [], do: write(socket, html)
      state
    end)
  end

  # A write to a page that went away rejects. The stream of the messages then
  # ends, and the loop with it.
  defp write(socket, html) do
    socket
    |> WritableStreamDefaultWriter.write(html)
    |> Promise.catch(fn _closed -> nil end)
    |> await()
  end

  # One stream for the two sources. The next message of the page comes only after
  # the loop took the message before: a page that sends too fast waits.
  defp events(messages, name) do
    %{readable: events, writable: writable} = TransformStream.new()
    writer = WritableStream.get_writer(writable)
    add = &WritableStreamDefaultWriter.write(writer, &1)

    channel = BroadcastChannel.new(name)
    BroadcastChannel.onmessage(channel, fn event -> add.(event.data) end)
    add.(:open)

    Promise.resolve(nil)
    |> Promise.then(fn _ -> Enum.each(messages, &await(add.(form(&1)))) end)
    |> Promise.catch(fn _lost -> nil end)
    |> Promise.then(fn _ ->
      BroadcastChannel.close(channel)
      WritableStreamDefaultWriter.close(writer)
    end)

    events
  end
end
