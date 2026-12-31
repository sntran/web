defmodule Shop.Live do
  @moduledoc """
  The server side of `live.js`: a loop for each open page. The options are:

    * `state`: a function that gives the state of a page from its URL;
    * `change`: a function that gives the new state for an event and the state. An
      event is the map of a form or of a command, or a message of the channel;
    * `page`: a function that gives the page of a state, a `Shop.Place`;
    * `channel`: the name of a `BroadcastChannel`.

  After each event, the loop makes the page again, and sends only the places that
  are different.
  """

  use Web

  alias Shop.Place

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

  @doc "The fields of a form: a POST and a message of the page have the same format."
  def form(text), do: Map.new(URLSearchParams.new(text))

  defp loop(%{readable: messages, writable: writable}, url, options) do
    socket = WritableStream.get_writer(writable)

    messages
    |> events(url, options.channel)
    |> Enum.reduce(nil, &handle(&1, &2, socket, options))
  end

  # The page shows a URL: a new connection, a link, a search, or the button Back. A
  # new connection has the version of its page. The answer has the URL.
  defp handle({:show, url}, shown, socket, options) do
    state = options.state.(url)
    page = options.page.(state)

    html =
      if shown,
        do: Place.changes(shown.page, page),
        else: Place.changes_since(String.trim_leading(URL.hash(url), "#"), page)

    send_json(socket, %{
      url: URL.pathname(url) <> URL.search(url),
      version: Place.version(page),
      html: IO.iodata_to_binary(html)
    })

    %{state: state, page: page}
  end

  # A message of the channel before the first page.
  defp handle(_event, nil, _socket, _options), do: nil

  defp handle(event, shown, socket, options) do
    state = options.change.(event, shown.state)
    page = options.page.(state)
    html = IO.iodata_to_binary(Place.changes(shown.page, page))
    if html != "", do: send_json(socket, %{version: Place.version(page), html: html})
    %{state: state, page: page}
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
  defp message(text, _url), do: form(text)
end
