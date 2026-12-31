defmodule Shop.LiveSocket do
  @moduledoc """
  The server side of `live_socket.js`: a WebSocket and a loop for each open page. The
  events of the page and the answers use the socket. See `Shop.Live`.
  """

  use Web

  alias Shop.Live

  @doc "Accepts the WebSocket of a page. The result is the response of the handler."
  def open(request, event, options) do
    stream = WebSocketStream.new(request)
    url = Request.url(request)
    work = Promise.then(stream.opened, &loop(&1, url, options))

    # The end of the loop, also with a fault, closes the socket: the page then
    # connects again.
    ExtendableEvent.wait_until(
      event,
      Promise.finally(work, fn -> WebSocketStream.close(stream) end)
    )

    stream
  end

  defp loop(%{readable: messages, writable: writable}, url, options) do
    socket = WritableStream.get_writer(writable)

    messages
    |> events(url, options.channel)
    |> Enum.reduce(nil, &handle(&1, &2, socket, options))
  end

  # The fragment of the URL has the version. The answer has the URL.
  defp handle({:show, url}, shown, socket, options) do
    version = String.trim_leading(URL.hash(url), "#")
    {message, shown} = Live.show(url, version, shown, options)
    send_json(socket, Map.put(message, :url, URL.pathname(url) <> URL.search(url)))
    shown
  end

  # A message of the channel before the first page.
  defp handle(_event, nil, _socket, _options), do: nil

  defp handle(event, shown, socket, options) do
    {message, shown} = Live.change(event, shown, options)
    if message, do: send_json(socket, message)
    shown
  end

  # The write rejects when the page went away. The stream of the messages then
  # ends, and the loop with it.
  defp send_json(socket, message) do
    socket
    |> WritableStreamDefaultWriter.write(JSON.encode!(message))
    |> Promise.catch(fn _closed -> nil end)
    |> await()
  end

  # One stream for the two sources. The next message of the page comes only after
  # the loop took the message before: a page that sends too fast waits.
  defp events(messages, url, name) do
    %{readable: events, writable: writable} = TransformStream.new()
    writer = WritableStream.get_writer(writable)
    add = &WritableStreamDefaultWriter.write(writer, &1)

    channel = BroadcastChannel.new(name)
    BroadcastChannel.onmessage(channel, fn event -> add.(event.data) end)

    Promise.resolve(nil)
    |> Promise.then(fn _ -> Enum.each(messages, &await(add.(message(&1, url)))) end)
    |> Promise.catch(fn _lost -> nil end)
    |> Promise.then(fn _ ->
      BroadcastChannel.close(channel)
      WritableStreamDefaultWriter.close(writer)
    end)

    events
  end

  # A form does not start with "/": its format has "%2F".
  defp message("/" <> _path = path, url), do: {:show, URL.new(path, url)}
  defp message(text, _url), do: Map.new(URLSearchParams.new(text))
end
