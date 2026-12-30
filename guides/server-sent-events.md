# Server-sent events

`Web.EventSource` reads server-sent events, as `EventSource` of the HTML
Standard. It fetches its URL with `Web.fetch/2`, fires an event for each event
of the stream, and connects again after the reconnection time (3000 ms, or the
field `retry`), with the header `Last-Event-ID`.

```elixir
use Web

source = EventSource.new("https://example.com/updates")

EventSource.onmessage(source, fn event ->
  IO.puts("#{event.last_event_id}: #{event.data} from #{event.origin}")
end)

EventSource.add_event_listener(source, "price", fn event ->
  IO.puts("price: #{event.data}")
end)

using source do
  # The work. The block closes the event source at its end.
  Process.sleep(1_000)
end
```

Each event source is one process. It reads the body with no stream process: the
process of the request sends each piece of the body in one message. The event
source fires the events in the sequence of the Standard. Add the listeners just
after `new/2`. A slow listener slows the stream, and the server waits for it. An
event source stays until `close/1`, or until the process that made it stops.
`receive_timeout` is the limit of each read of the stream: a server that sends
no event for a longer time must send a comment line (`:`). `headers_timeout` is
the limit of the response head of each connection. The setting `:proxy` applies
to the fetch of an event source.

## The new connection

The wait before a new connection is never shorter than a minimum, thus a server
that sends `retry: 0` and ends the body at once does not get a new request with
no wait. After a network error before the response, each next failed attempt in
a row doubles the wait, as the exponential backoff that the HTML Standard
permits. The Standard has no limit for the size of an event: a setting gives
one.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, event_source_min_reconnection_time: ms` | 500 ms | The shortest wait before a new connection. A smaller reconnection time (the field `retry`) gives this wait. `0` gives no minimum. |
| `config :web, event_source_max_backoff: ms` | 60000 ms | The longest wait of the backoff. The first failed attempt waits the reconnection time, and each next one in a row doubles it, but a wait is never shorter than the reconnection time. A response that opens the connection starts the count again. `0` gives no backoff. |
| `config :web, event_source_max_event_size: bytes` | 67108864 (64 MiB) | The largest line of the stream and the largest data of one event, in bytes, as the default of the largest message of a WebSocket. A larger one fails the connection (the ready state becomes `closed/0` and the event `error` fires), and the event source keeps none of its bytes. `:infinity` gives no limit: a server can then send a line that fills the memory. |
