# Promises and concurrency

## Promises

An async function returns a `Web.Promise`. The executor of a promise runs in a
different process, with the `Web.AsyncContext` of the caller: the values of the
variables, and the `Logger` metadata.

```elixir
use Web

response = await fetch("https://api.github.com/zen")
text = await Response.text(response)

# Wait for two promises. The result is the list [:ok, text].
pair = await Promise.all([
  Promise.resolve(:ok),
  Promise.resolve(text)
])
```

A promise behaves as it does on the Web. Any process can `await` it, and can
`await` it more than one time. `Promise.then/3`, `Promise.catch/2`, and
`Promise.finally/2` return a new promise immediately. `Promise.then/3` takes the
callbacks `on_fulfilled` and `on_rejected`, and `nil` is `undefined`.
`Promise.try/2` calls a function now and gives a promise of its result.
`Promise.all/1`, `Promise.all_settled/1`, `Promise.any/1`, and `Promise.race/1`
accept pending promises.

The `await` of a promise that rejects exits with the reason. For a function that
raises, the reason is the exception that `rescue` gives, also for an error of
Erlang: `KeyError`, not `{:badkey, key}`. With two callbacks, the outcome is a
value:

```elixir
await(Promise.then(fetch(url), &{:ok, &1}, &{:error, &1}))
# => {:ok, %Response{}}, or {:error, %Web.TypeError{}}
```

`Promise.with_resolvers/0` gives a promise, and the functions `resolve` and
`reject` that settle it from any process.

```elixir
use Web

{promise, resolve, _reject} = Promise.with_resolvers()

Task.start(fn ->
  resolve.(%{status: :ready})
end)

await(promise)
# => %{status: :ready}
```

## The life of a promise

The BEAM has one rule that the Web does not have: a pending promise has an
owner, which is the process that made it. The promise stops when its owner
stops. After a promise settles, it keeps its outcome until the first `await` or
chained promise, and then for a linger time (5000 ms by default,
`config :web, linger: ms`). Keep the awaited value, not the promise, when you
need the value later. The promise of a read of a stream reader keeps its result
only until the first `await` or chained promise: a loop of reads keeps no chunk
that it took.

A settled promise that no process awaits has no time limit, as on the Web: it
stays until its owner stops. In a long process, fire-and-forget code such as
`Web.fetch(url) |> Promise.then(&log/1)` thus keeps one process for each call.
The setting limits that time:

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, unawaited_promise_timeout: ms` | `:infinity` (no limit) | The time that a settled promise keeps an outcome that no `await` or chained promise took. After that time, the promise stops: a rejection that no code handled has its report, and a later `await` exits with `Web.TypeError`. Use a time that is longer than the longest wait between a settlement and its first `await`. |

## Limit the work at the same time

`Web.fetch/2` has no option for the number of requests that run at the same
time, as in the Fetch Standard. To limit the work, use a governor of the TC39
proposal "concurrency control": `Web.Governor` and `Web.CountingGovernor`.

```elixir
use Web

# Two requests at the same time, at most.
governor = CountingGovernor.new(2)
urls = ["https://example.com", "https://example.net", "https://example.org"]

requests =
  for url <- urls do
    Governor.with(governor, fn ->
      fetch(url)
    end)
  end

responses = await(Promise.all(requests))
Enum.map(responses, & &1.status)
# => [200, 200, 200]
```

The calls of one process get their tokens in the sequence of the calls.
`Governor.wrap/2` gives a function that holds a token for each call, and
`Governor.wrap_iterator/2` gives a `Web.AsyncIterator` that holds a token for
each step of an iterator, as `wrapIterator(it)`: see [Iterators](iterators.md).
`AbortableGovernor.acquire_abortable/1` gives the promise of a token and a
function `abort`: an abort before the token comes rejects the promise with an
`AbortError`.

A token belongs to the process that acquired it. When that process stops, also
with a failure, the governor takes the token back. Thus the capacity cannot
decrease. An acquisition, a release, an abort, and the stop of a waiter cost
constant time, also with a long queue. The governor ignores a message that it
does not know.

## The life of a governor

A governor from `CountingGovernor.new/1` is a value. It has a process only while
a token is in use or an acquisition waits. Thus a process that lives for a long
time, such as a `GenServer` or a LiveView, can make as many governors as it
needs. For a governor that all the processes of an application use, put it in a
supervision tree:

```elixir
children = [
  {Web.CountingGovernor, capacity: 4, name: MyApp.FetchLimit}
]

governor = Web.CountingGovernor.get(MyApp.FetchLimit)
```

## The async context

A variable of `Web.AsyncContext` has a value while a function runs. The
callbacks of the promises and the streams that the function starts get the same
value, also in a different process.

```elixir
use Web

request_id = AsyncContext.Variable.new(name: "request_id")

AsyncContext.Variable.run(request_id, "req-42", fn ->
  # The executor runs in a different process, and gets the value.
  Promise.new(fn resolve, _reject ->
    resolve.(AsyncContext.Variable.get(request_id))
  end)
  |> await()
end)
# => "req-42"
```

A variable of an application is in an attribute of a module. Each process can use
it:

```elixir
defmodule MyApp.Context do
  @user Web.AsyncContext.Variable.new(name: "user")

  def run(user, fun), do: Web.AsyncContext.Variable.run(@user, user, fun)
  def user, do: Web.AsyncContext.Variable.get(@user)
end
```

A handler gets the values of the plug that calls it: see "The user of the
session" in [Handlers](handlers.md).

`AsyncContext.Snapshot.wrap/1` takes the context now, and gives a function that
runs in that context at a later time, also in a different process.
