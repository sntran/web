# The Web Locks API: processes of a node take turns at one resource.
#
# The script needs no network.
#
# Usage: mix run examples/web_locks.exs

use Web

parent = self()

# 1. An exclusive lock. Three processes ask for a new token at the same
#    time. The first one makes it, and the others find it.
{:ok, store} = Agent.start_link(fn -> nil end)

token = fn ->
  LockManager.request("token", fn _lock ->
    case Agent.get(store, & &1) do
      nil ->
        IO.puts("make a token")
        Process.sleep(50)
        value = Crypto.random_uuid()
        Agent.update(store, fn _old -> value end)
        value

      value ->
        value
    end
  end)
end

tokens =
  1..3 |> Enum.map(fn _index -> Task.async(fn -> await(token.()) end) end) |> Task.await_many()

IO.puts("one token for #{length(tokens)} processes: #{length(Enum.uniq(tokens)) == 1}")

# 2. The lock stays held until the promise of the callback settles.
held =
  LockManager.request("report", fn _lock ->
    Promise.new(fn resolve, _reject ->
      send(parent, {:held, self()})
      receive do: (:release -> resolve.("released"))
    end)
  end)

holder = receive do: ({:held, pid} -> pid)

# `if_available: true` does not wait: the callback gets `nil`.
free = await(LockManager.request("report", [if_available: true], fn lock -> lock != nil end))
IO.puts("the lock is available: #{free}")

# A signal stops the wait for a lock.
waiting = LockManager.request("report", [signal: AbortSignal.timeout(50)], fn _lock -> :ok end)
IO.puts("the wait: #{await(Promise.catch(waiting, fn error -> error.name end))}")

send(holder, :release)
IO.puts("the first request: #{await(held)}")

# 3. Shared locks: many readers hold the lock at the same time.
readers =
  for _index <- 1..3 do
    LockManager.request("file", [mode: "shared"], fn _lock ->
      %{held: held} = await(LockManager.query())
      Process.sleep(50)
      Enum.count(held, &(&1.name == "file"))
    end)
  end

IO.puts("readers at the same time: #{Enum.max(await(Promise.all(readers)))}")
