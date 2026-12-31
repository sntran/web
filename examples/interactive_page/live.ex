defmodule Shop.Live do
  @moduledoc """
  The page that a user sees, on the server. `live_socket.ex` and `live_events.ex`
  use it: a WebSocket, or server-sent events. The options are:

    * `state`: a function that gives the state of a page from its URL;
    * `change`: a function that gives the new state for an event and the state. An
      event is the map of a form or of a command, or a message of the channel;
    * `page`: a function that gives the page of a state, a `Shop.Place`;
    * `channel`: the name of a `BroadcastChannel`.

  After each event, `show/4` or `change/3` makes the page again. The message for the
  browser has only the places that are different.
  """

  alias Shop.Place

  @doc """
  The page of a URL: for a new connection, a link, a search, or the button Back.
  `shown` is the result of the last call. For a new connection, it is `nil`, and
  `version` is the version of the page that the browser has.
  """
  def show(url, version, shown, options) do
    state = options.state.(url)
    page = options.page.(state)

    html =
      if shown,
        do: Place.changes(shown.page, page),
        else: Place.changes_since(version, page)

    {message(html, page), %{state: state, page: page}}
  end

  @doc "The page after an event. The message is `nil` when no place is different."
  def change(event, shown, options) do
    state = options.change.(event, shown.state)
    page = options.page.(state)
    message = message(Place.changes(shown.page, page), page)
    {if(message.html != "", do: message), %{state: state, page: page}}
  end

  defp message(html, page),
    do: %{html: IO.iodata_to_binary(html), version: Place.version(page)}
end
