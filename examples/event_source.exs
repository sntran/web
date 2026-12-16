# `Web.EventSource`: server-sent events, and the connection again after
# the server closes the stream.
#
# The script starts an HTTP server on this machine with Bandit, thus it
# needs no network.
#
# Usage: mix run examples/event_source.exs

use Web

defmodule EventSourceExample.Server do
  # A plug for Bandit. The first request gets two events, and then the end
  # of the body. The next request continues after the header
  # `Last-Event-ID`.
  import Plug.Conn

  def init(options), do: options

  def call(conn, _options) do
    last_id = conn |> get_req_header("last-event-id") |> List.first()
    IO.puts("server: a request with Last-Event-ID #{inspect(last_id)}")

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    case last_id do
      nil ->
        # `retry` sets the time before the next connection, in ms.
        {:ok, conn} = chunk(conn, "retry: 200\n\nid: 1\ndata: first\n\n")
        {:ok, conn} = chunk(conn, "event: price\nid: 2\ndata: 42.5\n\n")
        conn

      "2" ->
        {:ok, conn} = chunk(conn, "id: 3\ndata: line one\ndata: line two\n\n")
        # Keep the stream open until the client closes it.
        Process.sleep(1_000)
        conn
    end
  end
end

{:ok, server} =
  Bandit.start_link(plug: EventSourceExample.Server, ip: :loopback, port: 0, startup_log: false)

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
