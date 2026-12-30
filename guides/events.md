# Events and abort signals

## Abort signals

`AbortController` and `AbortSignal` of the DOM Standard stop a fetch, a pipe, a
lock request, the opening handshake of a `WebSocketStream`, and a listener.
`AbortSignal.timeout/1` aborts with a `TimeoutError`, and `AbortSignal.any/1`
aborts when one of its signals aborts. A signal is an `EventTarget`: the
listeners of its event `abort` run in the process that aborts it, before
`AbortController.abort/2` returns. `AbortSignal.aborted?/1`,
`AbortSignal.reason/1`, and `AbortSignal.throw_if_aborted/1` read a state and
wait for no process. The signal of `AbortSignal.any/1` has the reason of the
first abort.

A controller and a signal are values. A signal has a process only while
something waits for its abort, for example a request or a listener. Thus a
process that lives for a long time, such as a `GenServer` or a LiveView, can
make a controller, an `AbortSignal.timeout/1`, or an `AbortSignal.any/1` for
each request: after the request, nothing stays for the signal. A reason that you
give to `AbortController.abort/2` stays for the linger time (5000 ms by
default). Then `AbortSignal.reason/1` gives an `AbortError`.

```elixir
use Web

controller = AbortController.new()
signal = AbortSignal.any([controller.signal, AbortSignal.timeout(5_000)])

promise = fetch("https://example.com", signal: signal)
AbortController.abort(controller)

promise |> Promise.catch(fn error -> error.name end) |> await()
# => "AbortError"
```

## Event targets

`EventTarget.new/0` makes a target for your own events. `dispatch_event/2` runs
the listeners in the calling process, with the options `:capture`, `:passive`,
`:once`, and `:signal` of the DOM Standard:

```elixir
use Web

target =
  EventTarget.new()
  |> EventTarget.add_event_listener("ping", &IO.puts(&1.detail), once: true)

EventTarget.dispatch_event(target, CustomEvent.new("ping", detail: "pong"))
# => {target, true} (after it prints "pong")
```

## The signal of a listener

The abort of the `:signal` of a listener removes the listener. The signal keeps
the abort algorithm only while the listener is on its target: a remove of the
listener, or the stop of the target, removes the algorithm. Thus a signal that
lives for a long time can be the signal of many listeners. The target reads the
signal when it adds the listener, with no message to the signal: a signal that
aborted takes no listener, also when it aborts while a process adds the
listener.

## A process that lives for a long time

A `GenServer` or a LiveView does many pieces of work in one process. An object
that stays until the stop of its owner then adds up:

* `AbortController`, `AbortSignal`, and `CountingGovernor.new/1` give values.
  They have a process only while something waits for them, and they leave
  nothing after the work.
* A promise that no code awaits, a target of `EventTarget.new/0`, and a
  stream that is not read to its end have a process until their owner stops.
  Await each promise, and read or cancel each stream.
* A message port, a broadcast channel, a `WebSocket`, and an `EventSource`
  stay until you close them, or until their owner stops.

When you cannot do this, do the work in a `Task`: the task is then the owner,
and all its objects go away when it stops.

```elixir
use Web

Task.start(fn ->
  target = EventTarget.new()
  response = await fetch("https://example.com", signal: AbortSignal.timeout(5_000))
  # Use the target and the response here.
  {target, response.status}
end)
```
