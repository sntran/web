# Messages

## Structured clone

`structured_clone/2` is the structured clone of the HTML Standard. All data can
be cloned: numbers, atoms, binaries, lists, tuples, maps, and structs that have
only data. A value with an identity, such as an `ArrayBuffer` or a `Blob`, gets
a new identity. The option `:transfer` moves a buffer, a message port, or a
stream, and detaches or locks the source.

```elixir
use Web

buffer = ArrayBuffer.new("hello")

clone =
  structured_clone(%{payload: buffer, tags: [:a, :b]}, transfer: [buffer])

to_string(clone.payload)
# => "hello"

ArrayBuffer.detached?(buffer)
# => true
```

A `ReadableStream`, a `WritableStream`, or a `TransformStream` in the transfer
list moves: the clone has a new stream, and the stream of the list is locked.
The new stream gives a structured clone of each chunk, and belongs to the
process that gets it. A stream that is not in the transfer list cannot be
cloned.

```elixir
use Web

stream = ReadableStream.from(["a", "b"])
%{body: moved} = structured_clone(%{body: stream}, transfer: [stream])

ReadableStream.locked?(stream)
# => true

Enum.to_list(moved)
# => ["a", "b"]
```

A value that refers to something that runs cannot be cloned: a pid, a port, a
reference, a function, or a promise. A struct of an interface that the Standards
do not make serializable cannot be cloned, as in a browser: for example a
`Web.Headers`, a `Web.URL`, or a `Web.URLSearchParams`. The function then raises
`Web.DOMException` with the name `DataCloneError`, and changes nothing.

## Message channels

`Web.MessageChannel.new/0` makes a channel with two connected ports, in its
fields `port1` and `port2`. A message that one port sends arrives at the other
port as an event `message`. A port can move to the listener that gets a message:
put it in the transfer list.

```elixir
use Web

%{port1: port1, port2: port2} = MessageChannel.new()
test = self()

MessagePort.onmessage(port2, fn event ->
  # Answer on the port that got the message.
  MessagePort.post_message(event.target, String.upcase(event.data))
end)

MessagePort.onmessage(port1, fn event -> send(test, event.data) end)
MessagePort.post_message(port1, "hello")

# A closed port loses the messages that come later: wait for the answer.
receive do: (answer -> answer)
# => "HELLO"

MessagePort.close(port1)
```

The rules are those of a browser:

* A port keeps its messages until it starts. `onmessage/2` starts the port.
  After `add_event_listener/4`, call `MessagePort.start/1`.
* The queue of a port has no limit, and `post_message/3` does not wait,
  as in the HTML Standard: a fast sender, or a port that does not start,
  fills the memory. For backpressure, transfer a `ReadableStream` in a
  message (the receiver reads each chunk when it needs it), or send the
  next message after an answer of the receiver.
* A port gets no event when the other port closes. The other port
  delivers the messages that came before the close, and a later message
  to the closed port is lost. The ports close when the process that holds
  them stops.
* A function on a closed port has no effect and gives no error.
* A port fires its events in a process of that port, one at a time. A
  listener can call each function of its port, and a listener that raises
  does not stop the port.
* The listener steps are those of the DOM Standard, as for each event
  target of the library: `dispatch_event/2` runs the listeners in the
  calling process, before it returns, and the options `:capture`,
  `:passive`, `:once`, and `:signal` have their effect.
* A listener runs in the empty `AsyncContext`, as the AsyncContext
  proposal specifies for the events of `MessagePort` and of
  `BroadcastChannel`: the values of the variables of the sender, and the
  abort signal of its request, do not go with the message. The `Logger`
  metadata of a listener is the metadata of the process that made the
  channel, at the time that it made it. After a transfer, it is the
  metadata of the port that got the message, or of the process that
  transferred the port with `Web.structured_clone/2`. Put in the message the
  values that the receiver needs.

A port and a channel stay until `close/1`, or until the process that made them
stops. Close them, or use `using`.

For an example that gives a port to a worker, and keeps the secrets of the
worker behind that port, run:

```shell
mix run examples/secure_worker.exs
```

## Broadcast channels

`Web.BroadcastChannel` sends a message to each other open channel with the same
name, in this VM and on each connected node. The event has the node of the
sender in `origin` (`"node://name@host"`). The listeners run in the empty
`AsyncContext`, with the `Logger` metadata of the process that made the channel,
as for a port: put in the message the values that the receiver needs, for
example a request ID.

```elixir
use Web

sender = BroadcastChannel.new("auth-sync")

receiver =
  BroadcastChannel.new("auth-sync")
  |> BroadcastChannel.onmessage(fn event ->
    IO.inspect({event.origin, event.data.token, event.data.request_id})
  end)

BroadcastChannel.post_message(sender, %{token: "token-A", request_id: "req-42"})
# Prints {"node://nonode@nohost", "token-A", "req-42"}.

# The block closes `receiver` at its end.
using receiver do
  BroadcastChannel.close(sender)
end
```

Each channel sends to the other channels with no process between them. Thus a
slow listener delays only its channel, and the channels of a node continue when
a different node stops. The messages of one channel arrive in their sequence.
The setting `config :web, broadcast_governor: governor` limits the rate of
`post_message/2`: the sender waits for a token of the governor.

A channel trusts each connected node. Erlang distribution gives each node full
access to the other nodes, and a channel does not check a message from a node: a
process of a connected node can send each message, with each `origin`, and the
queue of a channel has no limit. Connect only the nodes that you trust.

For a full cross-node example, run:

```shell
mix run examples/cluster_auth_sync.exs
```
