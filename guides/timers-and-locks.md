# Timers, error reports, and locks

## Timers

`set_timeout/3` and `set_interval/3` are the timers of the HTML Standard, as
thin wrappers of the timers of Erlang, and the handle is an opaque term. The
callback runs in a new short process, with the `AsyncContext` and the group
leader of the caller. Two callbacks of one interval never run at the same time.
A timeout of less than 4 ms at a timer nesting level of more than 5 is 4 ms, as
the Standard specifies. With no event loop, one process for each caller keeps
the Erlang timers of the caller, and stops when the caller stops: the timers of
a process that stops go away, and do not fire.

```elixir
use Web

test = self()
handle = set_interval(fn -> send(test, :tick) end, 10)
receive do: (:tick -> clear_interval(handle))

set_timeout(fn name -> send(test, {:hello, name}) end, 0, ["web"])
receive do: (message -> message)
# => {:hello, "web"}
```

## Error reports

A process is a global object of the library, not an `EventTarget`. Thus, as the
WinterTC Minimum Common API permits, the events `error` and `unhandledrejection`
go to `Logger`, at the level `:error`, with the `Web.ErrorEvent` or the
`Web.PromiseRejectionEvent` in the metadata `:event`. The library has no
`onerror` and no other `on*` global property.

`report_error/2` reports an exception. An exception of Elixir has no stack, thus
`report_error(error, __STACKTRACE__)` in a `rescue` tells the place of the
error, and `report_error(error)` tells the place of the call. The Standard does
not have the second argument.

A listener, a timer callback, or an observer callback that raises is reported in
the same way. A rejected promise that no code handled is reported when its owner
stops. Until then, code can await it. A promise of `Promise.reject/1` is data,
and has no report.

## Microtasks

The library has no `queue_microtask/1`, although the WinterTC Minimum Common API
lists `queueMicrotask()`. In JavaScript, a microtask runs after the current
script, and before the event loop does other work. A BEAM process has no such
point: its code runs until it waits in a `receive`. A function that starts a new
process would have the name of the Standard, but not its sequence: the callback
could run before the next line of the caller. Use the tools of OTP:

- `{:continue, term}` and `handle_continue/2` of a `GenServer` run a step
  after the current callback, before the next message. This is the nearest
  equivalent of a microtask.
- `send(self(), message)` keeps a step until the next `receive` of the
  process.
- `Task.start/1` runs a step at the same time as the caller.

## Locks

The Web Locks API coordinates the processes of the node: all of them share one
lock manager. The callback runs in a new process, and the lock is held until the
result of the callback settles. The lock of a process that stops is released.

An add of a request to the queue of a name costs constant time, also for a long
queue. A grant, a release, an abort by a signal, and the stop of a client cost
constant time for each request that they change, also with many shared locks or
many other requests: they do not read the other locks.

The lock manager does not wait for the signal of a request, and it ignores a
message that it does not expect. When it stops, the new lock manager grants no
lock until each callback of the old lock manager released its lock or stopped.

```elixir
use Web

await(LockManager.request("report", fn lock -> {lock.name, lock.mode} end))
# => {"report", "exclusive"}

await(LockManager.request("report", [mode: "shared"], fn lock -> lock.mode end))
# => "shared"

Navigator.user_agent()
# => "web/0.5.0"
```
