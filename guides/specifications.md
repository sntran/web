# Specifications

The directory `tla/` has TLA+ specifications of the parts where an error is easy
to make and hard to find with an example test:

| Specification        | Subject                                                    |
| -------------------- | ---------------------------------------------------------- |
| `Promise.tla`        | One promise: it settles one time, it stops, and a rejection that no code handled is reported one time, when it stops. |
| `StreamLifetime.tla` | When a stream process stops, and when it must stay.        |
| `CacheStore.tla`     | The table of the caches: a match with no message sees all of a write or nothing, and a write that fails changes nothing. |
| `CacheLifetime.tla`  | A cache with no name: it keeps its items for the full linger time after the last write, and then they go away. The quota counts each item, and a write fails only when the caches with a name have no space. |
| `HTTPCache.tla`      | The HTTP cache of `fetch`: a response from before a write never comes back, an older response does not replace a newer one, and one refresh of a response at a time, also when its process stops. |
| `StreamWorker.tla`   | The process of the callbacks of a stream: it stops after the last callback, a cancel of a closed stream with chunks finds the state of its source, and a callback that causes the error of its stream continues to its end. |
| `ReleasedLock.tla`   | The promises of a reader or a writer after the release of its lock: each request gives the same promise while that promise is alive, and the stream keeps no entry for it after its stop. |
| `TransformStream.tla` | The backpressure of the two sides, and one finish of the transformer. |
| `PipeAbort.tla`      | The sink `abort` of a pipe starts before the cancel of the source. |
| `AbortPromise.tla`   | The aborts of a writable stream: the aborts while one is pending give its promise, and the stream stops each promise that it does not use. |
| `EnqueueSize.tla`    | A read of a stream while its size function runs: the read waits until the size function ends, and the reads then go in their sequence. |
| `PublicAbort.tla`    | The listeners of an abort run in the caller, in the sequence of the Standard. |
| `PipeTo.tla`         | The loop of a pipe: the flow control, the propagation, the shutdown, and the locks. |
| `MemoryPipe.tla`     | A pipe with a source in memory, which the process of the destination does itself: one reader of the source, the flow control, the close after the last chunk, and the end of the two locks. |
| `PriorityMessages.tla` | A priority message goes before the messages of other senders, never before the messages of its sender. |
| `TransformLifetime.tla` | A lock of one side of a transform stream keeps the two sides: a side ends only after a handshake with the other side. |
| `LazyStream.tla`     | The copies of a body in memory share one state: the bytes go out one time, and a copy that stops does not take them. A look at the state changes nothing. |
| `ByteTee.tla`        | The tee of a byte stream: each read of a branch ends, and no buffer is lost. |
| `AbortSteps.tla`     | The steps "signal abort": the dependent signals, the algorithms, then the events. |
| `AbortTimeouts.tla`  | The timeouts of one process abort one at a time, in their sequence. |
| `EventTarget.tla`    | The listener steps of each event target, a dispatch, the owners of a listener, and the lifetime of a target of `EventTarget.new()`. |
| `FormDataParser.tla` | The live parser of a multipart form: each call gets an answer and does not wait for the reader of a file, each file keeps its bytes, a file part ends, and a file stream starts only for a caller of the file and stops when the iteration goes past it. |
| `TextDecoderState.tla` | The state process of a `Web.TextDecoder`: a decoder has a process only while its state is not the initial state. |
| `AbortSignal.tla`    | The signal of an `AbortController`: its state is a flag, it has a process only while something waits for its abort, and each process that waits gets the abort, also when the store of the aborts or the process that aborts stops. |
| `AbortOrder.tla`     | The order of the aborts: a signal of `AbortSignal.any/1` gives the reason of the source that aborted first, also when it reads its sources while they abort. |
| `LazySignal.tla`     | The process of a signal of a request: no process until a listener needs one, one process for all the copies, and the listener of each copy runs at the abort. |
| `LazyAny.tla`        | The process of a signal of `AbortSignal.any/1` with two sources: the sources have a process only while it needs them, it takes the reason of the source that aborted first, and two aborts at the same time end. |
| `LiveDocument.tla`   | The process of a document of `Web.DOMParser` that changed: one process for a document, a read after a change sees the change, a change uses only documents that its process has, no document comes back without its changes after the stop of its process, and the process stops with its owner. |
| `ListenerCopy.tla`   | The copy of the listeners in the process that fires the events of a message port or a broadcast channel. |
| `ListenerSignal.tla` | The abort algorithm of a listener with a signal: it stays only while the listener is on a live target, the abort removes the listener (also when the process that adds it stops in the add, for a signal on the node of the target), the process of a target never waits for a signal, and only the token of the algorithm removes the listener. |
| `ResponseBody.tla`   | The body that a request holds: all its chunks, or an error, and no read of the body after the stop of the process of a read of all the bytes. |
| `ConnectionPool.tla` | The connections of an origin, and the slots of a counting governor: the limit, the queue, the stops, the idle time, a request that comes after the stop of its pool, the time limit of a wait, and a pool that stops with a failure. |
| `Acquisition.tla`    | An acquisition of a counting governor, from its call to its promise: the tokens go to the calls of one process in the sequence of the calls, each promise settles when the governor stops, and no waiter stays after its owner. |
| `GovernorLife.tla`   | The process of a governor of `CountingGovernor.new/1`: one process for all the copies, only while a token is in use or an acquisition waits, no acquisition is lost at its stop, and one limit for all the callers. |
| `RequestRetry.tla`  | The new attempts of a request after the failure of an idle connection: a request with a method that is not idempotent goes to the server one time at most, one new attempt at most, and a failure only when a new attempt is not safe or is over the limit. |
| `Misdirected.tla`   | The new attempt of a request after the status 421: one time at most, on a new connection of the pool or on a newer shared HTTP/2 connection, not for a body from a stream, and a connection that gave the status to a request closes after its last request. |
| `RequestFraming.tla` | A request body from a stream with a `Content-Length` of the caller: no byte after the length, a request that fails closes its connection, a connection in the pool is at the end of a request, `Connection: close` is not used again, and each request ends. |
| `HeadersTimeout.tla` | The time limit of the head of a response, with the receive timeout: the request examines the limits before each wait, also with messages in its mailbox. |
| `SocketFlow.tla`     | A request reads its socket one message at a time, at the limit. |
| `DecoderWork.tla`    | The work of the content decoder of a request: one quantity of work for each message, also for the pulls of one message that each give output, one message `decode` at most in the mailbox, no read of the socket while the decoder has work, and an abort that waits for two messages at most. The work counts the steps of the decoder, not only the bytes of the input. While no reader waits, the work with no output has a limit, and the decode ends or waits for a read. |
| `SocketClose.tla`    | The close of a socket, the half close, and `startTls()`, as the Sockets API specifies. |
| `SharedConnection.tla` | HTTP/2 streams: one run of each request, the limit, GOAWAY, the limit of the new attempts after a refusal or a GOAWAY frame, the wait before the third attempt, which an abort stops, and the idle stop: it leaves the registry first, it does not occur while a stream is open, and a request that comes after it goes again with no count. |
| `Http2Flow.tla`      | The flow control of an HTTP/2 connection: no DATA frame of the client above a window, no window above 2^31-1, and each byte that the client took back to the server as window. |
| `Http2Credit.tla`    | The flow control by credit of a shared HTTP/2 connection: one window of data at most for a request, the windows of the two ends agree, no time limit while the server waits for the reader, and each reader gets its body. |
| `MixedSharing.tla`   | The shared HTTP/2 connection of the setting `[:http1, :http2]`: one shared connection for each origin, each request gets one answer, each slot goes back to the pool, a connection that loses the race does not stay open, and the registry has no connection after its idle stop. |
| `Http2Tunnel.tla`    | The tunnels of the extended `CONNECT` on the shared HTTP/2 connection: the setting, the windows in the two directions, the half closes, the cancel, the stop of the owner, GOAWAY, and the connection errors. |
| `WebSocketTunnel.tla` | The transport of a WebSocket handshake: the choice of HTTP/1.1 or a tunnel by the setting, the change to HTTP/1.1 when the server does not permit the extended `CONNECT`, one new attempt for a tunnel that the server did not process, and one time limit for all the attempts. |
| `WebSocketAuth.tla`  | The authentication fetch of a WebSocket handshake on HTTP/1.1: the request with `Authorization` goes on the connection of the 401 only when the 401 is persistent and its body is complete and small, and goes on a new connection one time when the server closes the kept connection before it answers. |
| `ServerExchange.tla` | One request of the plug `Web`, or of `Web.fetch/2` with the setting `:service_worker`: the response, the reads of the body, the abort of the signal, the next plug or the network, and the work of `wait_until/2` after the response. |
| `ServerListener.tla` | One connection of the listener of `connect/2`: the owner of the transport, the call of the handler, a failure, the work of `wait_until/2` after the close, and the stop of the listener. |
| `WebSocketServer.tla` | A WebSocket that a handler accepted, with the HTTP server: the messages in their sequence, no loss of a message that came before the close frame, the limit of the queue, the writes of a handler that reads nothing, one event `close`, and the stop of each process. |
| `WebSocketUpgrade.tla` | The upgrade of the connection of a request, with a server that runs the plug in the process of the connection (Bandit), or in a different process (Cowboy): the socket and the event of the handler continue after the stop of the process of the plug, and no process stays when the server refuses the upgrade. |
| `Http2Settings.tla`  | The SETTINGS rules of an HTTP/2 connection: the time limit for the acknowledgement with no timer, the first value of SETTINGS_NO_RFC7540_PRIORITIES, and PRIORITY_UPDATE as an error. |
| `MessagePort.tla`    | The port message queue, the start, the transfer, the close, and the answers of other processes to the server of a port. |
| `EventLoop.tla`      | The events of a `WebSocket` and an `EventSource` as tasks of the event loop of a host: one task at a time, in their sequence, each listener gets each event, and no event after the stop of the holder or of the event loop. |
| `Timers.tla`         | The timers of `set_timeout/3` and `set_interval/3`: no callback after a clear or after the stop of the caller, one callback of an interval at a time, the repeats of an interval, and the host of the timers of a caller, which cancels the timer of a clear and stops with the caller. |
| `StreamTransfer.tla` | The transfer of a stream: the chunks in their sequence, the close, the cancel, the abort, and the error on the two sides, a chunk that cannot be cloned, and the stop of each process. |
| `WebLocks.tla`       | The lock manager of the Web Locks API: one holder of an exclusive lock, no shared holder with an exclusive holder, the grant order, `steal`, `if_available`, the abort by a signal, the stops of a client and of a callback, an add to the queue in constant time, the count of the shared locks, the requests of each client, the messages of other processes, the subscription to a signal with no wait, and a stop of the lock manager. |
| `BroadcastChannel.tla` | The channels of one name, with a channel that is slow.   |
| `EventSource.tla`    | The processing model of an event source: one fetch at a time, the ready state, the last event ID in each request, no event or fetch after the close, no new connection after a failure, the backoff of the wait after failed attempts, the fail for an event that is too large, and the stop. |
| `WebSocket.tla`      | The life of a `WebSocket` and of a `WebSocketStream`: the ready state, one close frame from each side, no frame after the close frame, the answer to a close frame before the end of the connection, the closing timers, `bufferedAmount`, the events, the backpressure of the readable side, one pong in the writer with a pong for the last ping, the stop of the holder, and a send of a process with no handle. |
| `Disposal.tla`       | The blocks of `using`: each resource is released one time. |
| `Console.tla`        | The groups, the timers, and the counters of the console.   |
| `UUIDTime.tla`       | The time of the UUIDs of version 7: each call gets a time that is larger than all the times before it, in all the processes of the node. |
| `Performance.tla`    | The marks and the measures of a process.                   |
| `PerformanceObserver.tla` | The timeline of a global object and its observer: the entries of the callback in the same timeline, a read that sees each earlier write of its process, the copy of the global object, an entry that comes to the observer from a buffered `observe` or from its queue step but not from the two, one task at a time, `take_records`, `disconnect`, and the stop of the global object. |
| `ResourceTiming.tla` | The "resource" entries of a global object: the buffer and the secondary buffer, no entry in the buffer while an entry waits in the secondary buffer, one event `resourcetimingbufferfull` at a time while its listeners make space, the dropped entries count, and an observer that gets each entry. |
| `ResourceTimingBuffer.tla` | The ETS table of the resource timing buffer: a place that two processes of requests cannot both take, the generation of a row and a clear, an entry that is in the buffer before the read of the body ends, the entries that the server queues for the observers one time each, and the rows that go away with the global object. |
| `AsyncIteratorHelper.tla` | A helper such as `map` of an async iterator: the results of concurrent calls of `next` in their sequence, the end and the errors, the close of the source, and the permits of `limit`. |
| `AsyncIteratorConsumer.tla` | A method that consumes an async iterator, such as `find`, with a concurrency argument: the first result, the reads in their sequence, and one close before the promise settles. |
| `AsyncFlatMap.tla`   | Concurrent calls of `next` on `flat_map`: the reads of the inner iterator at the same time up to its window, the reads that give the end, the results of a sequential run, and the read of the source only after the end of the inner iterator. |
| `AsyncBuffered.tla`  | `buffered`: the reads ahead, the promises of the calls in the buffer, the reads for the calls with no read, and each permit back. |
| `SyncIterator.tla`   | The calls of a `Web.Iterator`: one step at a time, and a call of an iterator that runs in its own chain fails and does not wait for itself. |

`mix test` examines each specification with the checker of
[`accord`](https://github.com/sntran/accord), which is written in Elixir and
needs no Java. The tests in `test/tla/` also do random operations on the real
code and on the specification together, and compare the two states after each
step. Where the real system has steps that a test cannot control, such as the
frames of an HTTP/2 server, a property test checks the properties of the
specification on the real code.

Each specification has a constant `Bug`. Each of its values removes one rule of
the design, and a test makes sure that the checker finds it.

```shell
# Examine the specifications and run the conformance tests
mix test test/tla
```
