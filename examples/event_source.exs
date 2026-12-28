# `Web.EventSource`: server-sent events, and the connection again after
# the server closes the stream.
#
# The script starts an HTTP server on this machine with Bandit, thus it
# needs no network.
#
# Usage: mix run examples/event_source.exs

use Web

defmodule EventSourceExample.Server do
  # A handler. The first request gets two events, and then the end of the
  # body. The next request continues after the header `Last-Event-ID`.
  use Web

  alias Web.ReadableStreamDefaultController

  @impl Web
  def fetch(request, _event) do
    last_id = Headers.get(request.headers, "last-event-id")
    IO.puts("server: a request with Last-Event-ID #{inspect(last_id)}")
    Response.new(events(last_id), headers: %{"content-type" => "text/event-stream"})
  end

  # `retry` sets the time before the next connection, in ms.
  defp events(nil) do
    ReadableStream.from([
      "retry: 200\n\nid: 1\ndata: first\n\n",
      "event: price\nid: 2\ndata: 42.5\n\n"
    ])
  end

  # The stream has no end: it stays open until the client closes it.
  defp events("2") do
    ReadableStream.new(%{
      start: fn controller ->
        event = "id: 3\ndata: line one\ndata: line two\n\n"
        ReadableStreamDefaultController.enqueue(controller, event)
      end
    })
  end
end

{:ok, server} =
  Bandit.start_link(
    plug: {Web, EventSourceExample.Server},
    ip: :loopback,
    port: 0,
    startup_log: false
  )

{:ok, {_address, port}} = ThousandIsland.listener_info(server)
parent = self()

# The event source connects at once, and fires its events in its own
# process. Add the listeners just after `new/2`.
source = EventSource.new("http://127.0.0.1:#{port}/updates")

EventSource.onopen(source, fn _event -> send(parent, "open") end)

# An event with no field `event` is a `message` event.
EventSource.onmessage(source, fn event ->
  send(parent, "message #{event.last_event_id}: #{inspect(event.data)}")
end)

# An event with the field `event: price` is a `price` event.
EventSource.add_event_listener(source, "price", fn event ->
  send(parent, "price #{event.last_event_id}: #{inspect(event.data)}")
end)

# At the end of the body, the event source fires `error`, waits for the
# reconnection time, and connects again with the last event ID.
EventSource.onerror(source, fn _event ->
  connecting = EventSource.ready_state(source) == EventSource.connecting()
  send(parent, "error, connecting again: #{connecting}")
end)

Enum.each(1..6, fn _index ->
  receive do
    line -> IO.puts("client: #{line}")
  after
    2_000 -> IO.puts("client: no event")
  end
end)

EventSource.close(source)
IO.puts("client: closed: #{EventSource.ready_state(source) == EventSource.closed()}")
