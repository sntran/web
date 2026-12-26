# `Web.Performance`: marks, measures, and the Resource Timing entry of each
# fetch. `Web.PerformanceObserver` gets the entries soon after the process
# makes them.
#
# The script starts an HTTP server on this machine with Bandit, thus it
# needs no network.
#
# Usage: mix run examples/performance_timing.exs

use Web

defmodule PerformanceExample.Server do
  # A plug for Bandit. It waits 50 ms, and tells the time of its database
  # in the header `Server-Timing`.
  import Plug.Conn

  def init(options), do: options

  def call(conn, _options) do
    Process.sleep(50)

    conn
    |> put_resp_header("server-timing", ~s(db;dur=42.5;desc="Database"))
    |> put_resp_content_type("application/json")
    |> send_resp(200, ~s({"books": []}))
  end
end

{:ok, server} =
  Bandit.start_link(plug: PerformanceExample.Server, ip: :loopback, port: 0, startup_log: false)

{:ok, {_address, port}} = ThousandIsland.listener_info(server)
parent = self()

# 1. An observer of the measures and of the Resource Timing entries. The
#    callback runs later, in a process of the observer, with the entries
#    that came before it ran.
observer =
  PerformanceObserver.new(fn list, _observer ->
    for entry <- PerformanceObserverEntryList.get_entries(list) do
      send(parent, {:entry, entry})
    end
  end)

PerformanceObserver.observe(observer, entry_types: ["measure", "resource"])

# 2. A mark, two fetches, and a measure. Each process has its own timeline.
#    The times are milliseconds from the time origin.
Performance.mark("start")

for _index <- 1..2 do
  response = await(fetch("http://127.0.0.1:#{port}/books"))
  # The entry comes at the end of the body.
  await(Response.json(response))
end

Performance.measure("two fetches", "start")

# 3. The entries that the observer got: the two fetches, and the measure.
for _index <- 1..3 do
  receive do
    {:entry, %{entry_type: "measure"} = entry} ->
      IO.puts("measure #{inspect(entry.name)}: #{Float.round(entry.duration, 1)} ms")

    {:entry, %{entry_type: "resource"} = entry} ->
      # A connection that an earlier request opened has no connect time.
      connect = entry.connect_end - entry.connect_start
      wait = entry.response_start - entry.request_start
      [db] = entry.server_timing

      IO.puts("""
      resource #{entry.name}
        status #{entry.response_status}, #{entry.next_hop_protocol}, #{entry.content_type}
        connect #{Float.round(connect, 1)} ms, wait for the response #{Float.round(wait, 1)} ms
        body #{entry.encoded_body_size} bytes, server timing #{db.name} #{db.duration} ms\
      """)
  after
    1_000 -> IO.puts("no more entries")
  end
end

# The timeline of this process keeps the entries too.
entries = Performance.get_entries_by_type("resource")
IO.puts("resource entries in the timeline of this process: #{length(entries)}")

PerformanceObserver.disconnect(observer)
