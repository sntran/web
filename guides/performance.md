# Console and performance

`Web.Console` has the functions of `console` for the `Logger` of Elixir: the
levels, the format of the Console Standard, tables, groups, timers, and
counters. `Web.Performance` has `now/0`, marks, and measures of the User Timing
Standard.

```elixir
use Web

Console.group("import")
Console.time("rows")
Performance.mark("start")

Console.log(["%s has %d rows", "users.csv", 1200])
Console.table([%{name: "Ada", score: 10}, %{name: "Linus", score: 8}])

Console.time_end("rows")
# Logs "rows: 3.214 ms" at the level :info.
Performance.measure("import", "start").duration
# => 3.305 (the time changes from run to run)
Console.group_end()
```

The groups, the timers, and the counters are the state of the process that calls
the functions. Each process is also a global object of the Standards: it has its
own timeline of marks and measures.

## Performance observers

A `PerformanceObserver` gets the marks and the measures of its global object
when they are made, as the Performance Timeline Standard specifies. The observer
belongs to the global object of the process that calls `new/1`. The callback
runs later, in a process of the observer, and gets the entries that came before
it ran:

```elixir
use Web

observer =
  PerformanceObserver.new(fn list, _observer, _options ->
    for entry <- PerformanceObserverEntryList.get_entries(list) do
      Console.log(["%s took %f ms", entry.name, entry.duration])
    end

    # The callback runs with the global object of the observer: this mark
    # is an entry of the process that made the observer.
    Performance.mark("reported")
  end)

PerformanceObserver.observe(observer, entry_types: ["measure"])

Performance.mark("start")
Process.sleep(3)
Performance.measure("import", "start")

# Give time to the task of the observer.
Process.sleep(100)
# The process of the observer logs "import took 3.305 ms".

# Takes the entries that no callback got. No callback gets them after this.
PerformanceObserver.take_records(observer)
# => [] (the callback got the measure)
PerformanceObserver.disconnect(observer)
```

In the callback, `Performance.mark/2`, `measure/3`, the functions `get_entries*`
and `clear_*`, and `now/0` act on the global object of the observer: its
timeline, and its time origin, which is the same for each process. The observers
of that global object get the entries that the callback makes. With
`type: "mark", buffered: true`, the observer also gets the marks that its global
object made before the call. A call of `observe/2` from a different process
registers the observer in the global object of the observer, not of the calling
process. The observer stops when its global object stops.

A process keeps its entries in its process dictionary. The callback runs in a
different process, thus the first observer also puts the timeline in an ETS
table of a server of the global object. Each process of the global object writes
its entries to the table itself, and the process of the global object keeps
reading its own copy: a counter tells it when the callback changed the table.

Thus `mark/2`, `measure/3`, `get_entries*`, and `clear_*` wait for no message,
and a read sees each earlier write of the same process. A new entry also goes to
the server, which gives it to the observers. The registry of the entry types
gives "mark" and "measure" no buffer limit: no mark or measure is dropped. The
"resource" entries have a limit: see "Resource Timing" below.

## Resource Timing

Each `fetch/2` of an `http:` or `https:` URL adds a
`Web.PerformanceResourceTiming` entry to the timeline of the global object of
the process that calls `fetch/2`, as the Resource Timing Standard specifies. The
entry comes at the end of the body, or at the network error, and the entries of
a process go away with the process. A fetch of a different scheme (`data:` and
`blob:`) adds no entry.

```elixir
use Web

# The server sends JSON and the header `Server-Timing: db;dur=12`.
url = "https://httpbin.org/response-headers?Server-Timing=db;dur=12"
_json = await(Response.json(await(fetch(url))))

[entry] = Performance.get_entries_by_type("resource")
{entry.next_hop_protocol, entry.response_status, entry.content_type}
# => {"http/1.1", 200, "application/json"}
entry.response_end - entry.request_start
# => 41.25 (the time changes from run to run)
for metric <- entry.server_timing, do: {metric.name, metric.duration}
# => [{"db", 12.0}]
```

The times come from the HTTP client, at the steps of the Fetch Standard: the
look-up of the addresses, the connect, the send of the request, the first byte
of the first interim response and of the final response, and the end of the
body. A connection that an earlier request opened gives the times of the start
of the fetch. HTTP/1.1 and HTTP/2 give the same fields.

The buffer of "resource" entries keeps 250 entries.
`Performance.set_resource_timing_buffer_size/1` changes the limit, and
`clear_resource_timings/0` removes the entries. When the buffer is full, the
event `resourcetimingbufferfull` fires at the `Performance` object, in the
callback process of the global object. A listener can make space. Else the
entries that came after the event go away: an observer of "resource" gets the
count in `dropped_entries_count`, and gets each entry all the same.

```elixir
Performance.add_event_listener("resourcetimingbufferfull", fn _event ->
  Performance.clear_resource_timings()
end)
```

A server library has no source for some values. The entry then has the value
that the Standard gives for a fetch with no such step:

| Value | In the entry | The cause |
| --- | --- | --- |
| `worker_start` | 0 | The response came from the network. For a response of the handler of the setting `:service_worker`, it is the start time of the handler. |
| `worker_router_evaluation_start`, `worker_cache_lookup_start` | 0 | The setting `:service_worker` has no static routes. |
| `worker_matched_router_source`, `worker_final_router_source` | `""` | The setting `:service_worker` has no static routes. |
| `delivery_type` | `""` | The HTTP cache is off by default. With the setting `:http_cache`, a response of the cache has `"cache"`: see [The HTTP cache](http-cache.md). |
| `render_blocking_status` | `"non-blocking"` | No document. |
| `initiator_type` | `"fetch"`, or `"other"` for an `EventSource` | No document. |
| `secure_connection_start` | `connect_start` with TLS | `:ssl.connect/4` does the TCP connect and the TLS handshake in one call. |
| `domain_lookup_start`, `domain_lookup_end` | `connect_start` for an IP address, or when the connect does the look-up | The connect does the look-up for the transport options `:ip`, `:ifaddr`, `:tcp_module`, and `:inet_backend`, and for a different TCP module or backend of `:kernel`. |
| `next_hop_protocol` of HTTP/2 with no TLS | `"h2c"` | No ALPN: the identifier of HTTP/2 over TCP. |
| The timing allow check | passes | No origin: each response is a "basic" response. |

The `transfer_size` is `encoded_body_size` plus 300, as the Standard specifies
for a response that did not come from a cache. For a response of the HTTP cache,
it is 0, or 300 after a validation.

A fetch starts no process for its entry. The resource timing buffer of a global
object is an ETS table that the global object owns: the process of the request
writes the entry to it at the end of the body, with no message that it waits
for, and the table goes away with the global object. The global object starts a
server only for an observer, a listener, or the handler
`onresourcetimingbufferfull`. The observers get an entry when that server gets
it.
