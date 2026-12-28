# A governor limits the number of requests that run at the same time.
#
# The script starts a small HTTP server on this machine, thus it needs no
# network. Each request waits on the server for the time in its path.
#
# Usage: mix run examples/fetch_pool.exs

use Web

defmodule FetchPool.Server do
  # A handler: "/delay/MS" waits MS milliseconds, and then answers.
  use Web

  @delay URLPattern.new(%{pathname: "/delay/:ms(\\d+)"})

  @impl Web
  def fetch(request, _event) do
    ms = URLPattern.exec(@delay, Request.url(request)).pathname.groups["ms"]
    Process.sleep(String.to_integer(ms))
    Response.new("waited #{ms} ms")
  end
end

{:ok, server} =
  Bandit.start_link(plug: {Web, FetchPool.Server}, ip: :loopback, port: 0, startup_log: false)

{:ok, {_address, port}} = ThousandIsland.listener_info(server)
base = "http://127.0.0.1:#{port}"

start = System.monotonic_time(:millisecond)
elapsed = fn -> System.monotonic_time(:millisecond) - start end

# A governor with two tokens. `Governor.with/2` waits for a token, runs the
# function, and releases the token when the promise of the function
# settles. Thus only two requests run at the same time.
governor = CountingGovernor.new(2)

promises =
  for id <- 1..4 do
    Governor.with(governor, fn ->
      started = elapsed.()

      fetch("#{base}/delay/200")
      |> Promise.then(fn response -> {id, response.status, started, elapsed.()} end)
    end)
  end

# `Promise.all/1` keeps the sequence of the promises.
for {id, status, started, ended} <- await(Promise.all(promises)) do
  IO.puts("request #{id}: status #{status}, from #{started} ms to #{ended} ms")
end

IO.puts("total: #{elapsed.()} ms for 4 requests of 200 ms, two at a time")

# For a governor that all the processes of an application use, put it in a
# supervision tree with a name. `CountingGovernor.get/1` gives it by name.
{:ok, _supervisor} =
  Supervisor.start_link([{CountingGovernor, capacity: 1, name: FetchPool.Limit}],
    strategy: :one_for_one
  )

shared = CountingGovernor.get(FetchPool.Limit)

# Two processes share the governor with one token: their requests run one
# after the other.
shared_start = System.monotonic_time(:millisecond)

1..2
|> Enum.map(fn _index ->
  Task.async(fn -> await(Governor.with(shared, fn -> fetch("#{base}/delay/100") end)) end)
end)
|> Task.await_many()

duration = System.monotonic_time(:millisecond) - shared_start
IO.puts("shared governor: 2 requests of 100 ms in #{duration} ms")
