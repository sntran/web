# Changelog

All notable changes to this project are documented in this file.

## Unreleased

### Added

- `Web.HTMLRewriter` changes the HTML of a response while it goes through, as in
  Cloudflare Workers and Bun. A handler gets each element, text, and comment that
  a CSS selector finds, and it can return a promise. There is no new dependency:
  the parser is in Elixir.
  - The tokenizer follows the HTML Standard, and it passes the tests of
    html5lib-tests. Documents with SVG and MathML give the same elements as in
    Chromium.
  - The value of an attribute is as in the DOM. In Cloudflare Workers, `&amp;`
    stays `&amp;`, and a new value keeps its `&`.
- `Web.DOMParser` makes a `Web.Document` from HTML or XML, as in a browser: also
  from HTML that is not correct. `Web.Node`, `Web.Element`, and the other modules have
  the functions of the DOM to read it, for example
  `Web.Document.query_selector_all/2` and `Web.Element.closest/2`. See the new
  guide "HTML".
  - The parser passes the tests of web-platform-tests for the tree construction
    stage, also those for `<template for>` and `<selectedcontent>`.
  - The parser of XML is for XML 1.0 with namespaces. It reads no external entity,
    and it has a limit for the entities that expand. `Web.XMLSerializer` writes a
    node as XML.
  - A document is live, as in a browser. The functions of the DOM change it, for
    example `Web.Document.create_element/2`, `Web.Element.append/2`,
    `Web.Element.inner_html/2`, and `Web.Node.insert_before/3`, and each node sees the
    change. A document has a process only after its first change.
  - The selectors are those of Selectors Level 4, for example `:has()` and
    `:nth-child(2 of .a)`.
  - `use Web` gives an alias for each new module, for example `Document`,
    `Element`, `Text`, and `Comment`, but not for `Web.Node`. If your application
    has a module with such a name, use the option `:except`.
- An HTTP cache for `Web.fetch/2`, as the Fetch Standard and RFC 9111 specify.
  The setting `:http_cache` is `false` by default: `:private` is for a program
  with one user, and `:shared` is for a server that does requests for more than
  one user. The setting `:http_cache_quota` is the limit of its memory (64 MiB).
  See the new guide "The HTTP cache".
  - The response headers `Cache-Control`, `Expires`, `ETag`, `Last-Modified`,
    `Vary`, and `Age` control the cache, also `stale-while-revalidate` (RFC 5861).
  - The option `:cache` of a request is the cache mode of the Standard. With the
    mode `"only-if-cached"` and no stored response, the cause is `:not_cached`.
  - A write, such as `POST`, removes the stored responses of its URL before its
    promise fulfils. A response from before the write cannot come back.
  - A `Web.PerformanceResourceTiming` of a response of the cache has the
    `delivery_type` `"cache"`.
  - `tla/HTTPCache.tla` is the design. 107 of 120 tests of WPT for the cache
    pass, and also 24 tests of `fetch` and of Resource Timing that needed it.
- A handler can accept a WebSocket: `Web.WebSocket.new(request, protocols)` and
  `Web.WebSocketStream.new(request, options)` take the request of `c:Web.fetch/2`
  in the place of the URL, and the handler gives the object as its response. The
  functions, the events, and the streams are those of the client. The server must
  be Bandit or Cowboy (`Plug.Cowboy`), with HTTP/1.1; a different server gives a
  clear error. There is no new dependency.
  - The constructor checks the origin of the page: a page of a different origin
    gets the status 403. The setting `:web_socket_origins` permits more origins.
    A request that is not an opening handshake gets the status 426 or 400.
  - The server reads the connection only while at most 64 KiB of messages wait
    for the handler. The setting `:web_socket_max_message_size` is the limit of a
    message of the client also.
  - The setting `:web_socket_idle_timeout` closes a connection that gives no
    bytes: 60 seconds by default. The server sends pings.
  - The settings `:web_socket_idle_timeout`, `:web_socket_max_message_size`, and
    `:web_socket_origins` are also options of the plug `Web`, for the sockets of
    one handler.
  - When the process of the handler stops before the connection closed, the client
    gets the code 1011, or 1001 for a stop with the reason `:shutdown`.
  - With Cowboy, the library does the end of the closing handshake: it waits for
    the close frame of the client before the connection closes. Cowboy alone does
    not wait: the client can then lose the last messages.
  - `tla/WebSocketServer.tla` and `tla/WebSocketUpgrade.tla` are the design, with
    a `Bug` value for each rule.
- The guide "Interactive pages", with the example
  `examples/interactive_page.exs`: a page that shows each change at once, with
  forms, commands, and the `<template for>` and the Navigation API of the HTML
  Standard. Server-sent events or a WebSocket connect the page with its handler. The
  server sends only the places of the page that are different.

### Changed

- A string that is valid UTF-8 costs less at each place where the Standards
  convert it to a `USVString`: the check uses the function of the runtime. For a
  text of 10 KB, `Web.TextEncoder.encode/2` needs 5 µs in place of 127 µs, and
  `Web.TextDecoder.decode/3` needs 9 µs in place of 63 µs when the text is not
  ASCII. `Web.WebSocket.send/2`, `Web.FormData`, `Web.URLSearchParams`, `Web.URL`,
  and `Web.EventSource` use the same check. A server that sends a text of 2 KB to
  8 sockets needs less than half of the time and of the processor.
- A `Web.WebSocket` and a `Web.WebSocketStream` that wait give the memory of their
  last messages back. A connection of a handler that waits needs approximately
  18 KB for its four processes, in place of 42 KB.
- The documents: the topics of `README.md` are now guides, one page for each
  topic, in the directory `guides/` and on HexDocs. `README.md` has the first
  steps and the list of the guides. The new page "Settings" has the table of all
  the settings, and the new page "Security" has the limits that an application
  must set itself.
- The processes of an idle stream hibernate after one second with no message:
  the stream process, and the two processes that give the body of a response to
  the server. A handler with server-sent events needs approximately 64 KB less
  memory for each open connection that waits.
- A server needs less processor time for its handlers:
  - The process of the connection reads a stream body from the stream itself. The
    process of the handler does no work for a chunk.
  - A message to a `Web.BroadcastChannel` or a `Web.MessagePort` needs no call to
    the store of the listeners: a channel needs approximately 9 µs for each
    message in place of 24 µs. `tla/ListenerCopy.tla` is the design.
  - `Web.Headers.new/1` needs 4 µs in place of 17 µs for the headers of a request
    of a browser.
  - The process of a handler starts with a larger heap, thus a small request needs
    fewer garbage collections.

  For a program that sends a message through a channel to 200 open streams of
  server-sent events, the full work for each stream is approximately 15 % less.
  For 64 clients that send forms at the same time, it is approximately 20 % less.

### Fixed

- `Web.ReadableStream.pipe_to/3` ends as the Streams Standard specifies when the sink
  closes its stream during the pipe, such as the sink of a socket whose peer closes
  the connection. Before, the promise could reject with a `FunctionClauseError`, and
  the source got no cancel. An echo, which pipes the readable side of a socket to its
  writable side, now always fulfils when the peer closes.
- A `Web.WebSocket` answers the close frame of a server that closes its side of
  the TCP connection directly after it, such as Bandit (RFC 6455, section 5.5.1).
  Before, the client read the end of the connection before its own close frame
  went, and the server got no close frame.
- A request with `cache: "only-if-cached"` never goes to the network. Before, it
  went to the server, because the library had no cache. With the setting
  `:http_cache` off, each such request rejects with `Web.TypeError` and the cause
  `:not_cached`, and so does a request with this mode that has a different method
  than `GET` and `HEAD`, or the header field `Range`.
- `Web.SubtleCrypto.import_key/5` accepts a JSON Web Key with text keys, thus a
  key from `Web.Response.json/1` needs no change. Before, the import failed with
  the `DataError` "The JWK has no member k". A member with a text key and an atom
  key is a `Web.TypeError`: the library does not select one of the two values.
- A member of a JSON Web Key with the value `nil` is not present for
  `Web.SubtleCrypto.import_key/5`, as for `unwrap_key/7`. A member with the value
  `false` that must be a string is a `Web.TypeError`.
- A variable of `Web.AsyncContext` has its value in a snapshot of each process.
  Before, a snapshot had only the variables that its own process made: the value
  of a variable that an application made one time did not go to a promise, to a
  stream, or to a timer of a different process.
- The handler of the plug `Web` has the values of the variables of
  `Web.AsyncContext` of the process that calls the plug, for example the user that
  a plug of the application found.
- An attribute of a module can have a `Web.AsyncContext.Variable`. Before, the
  compiler refused the reference in it.
- A `Web.AsyncContext.Variable` leaves no data in the process that made it. Before,
  each new variable used memory until the process stopped. The cost of a snapshot
  does not grow with the number of the variables.
- For a host with an event loop, such as a runtime of JavaScript, the code in a
  `Web.Promise` has the event loop of its caller. Before, `Web.Cache.add/2` and
  `add_all/2` could fulfil before an abort that came directly after the call. In
  plain Elixir, nothing changes.

## [0.5.0] - 2026-12-27

### Added

- The setting `:service_worker`: the handler of the event `fetch` of the
  application, as a Service Worker. It is a module with the callback
  `c:Web.fetch/2`, or a function. It gets each request of `Web.fetch/2` before
  the network ("HTTP fetch" of the Fetch Standard): a `Web.Response` is the
  response of the fetch, and `nil` sends the request to the network. It also
  gets the requests of the plug `Web` with no handler in its options, such as
  `plug Web`: `nil` then sends the conn to the next plug. A `Web.fetch/2` of the
  handler goes to the network. `Web.PerformanceResourceTiming` has the field
  `worker_start`. `tla/ServerExchange.tla` is the design.
- The field `client_id` of `Web.ExtendableEvent`, as `clientId` of a
  `FetchEvent`: the process that made the request of `Web.fetch/2`, or `nil` for
  a request from outside. A `Task`, a promise, and a stream have the client of
  the process that started them. Thus a test can give the responses of its own
  requests, with no network.
- The options of the plug `Web` can be a keyword list with the options
  `:handler` and `:max_body_size`. The second one is the largest number of
  bytes of the body of a request that the handler can read. A larger body
  rejects the read, and gives the status 413 when the handler does not handle
  the error. The default is `:infinity`.
- `Web.EventTarget` is a behaviour, with the callbacks `add_event_listener/4`,
  `remove_event_listener/4`, and `dispatch_event/2`. The modules of the
  interfaces that inherit from `EventTarget` have it: `Web.AbortSignal`,
  `Web.BroadcastChannel`, `Web.EventSource`, `Web.MessagePort`, and
  `Web.WebSocket`. Thus `Web.AbortSignal` has these functions now. A callback
  that is `nil` adds no listener, as the DOM Standard specifies: before, the
  functions of these modules raised a `FunctionClauseError`.
- Handlers: `use Web` adds the behaviour `Web`, with the optional
  callbacks `fetch/2` for HTTP and `connect/2` for TCP, as the handlers
  `fetch` and `connect` of a WinterTC runtime. The second argument has the
  `SocketInfo` of the connection.
- `Web.ExtendableEvent`, the second argument of `fetch/2` and of `connect/2`
  of a handler, as `ExtendableEvent` of the Service Workers Standard. The
  work of a promise of `Web.ExtendableEvent.wait_until/2` continues after the
  response, or after the close of the socket, also when the client is gone,
  as `event.waitUntil()` and `ctx.waitUntil()` of Cloudflare Workers. The
  response and the close do not wait for it. A rejection that
  no code handled has its report. An abort listener that the handler adds to
  the signal of the request now always runs, and it can call
  `wait_until/2`. A read of the body of the request fails after the end of
  the response. The stop of the listener stops the work of its connections.
  `tla/ServerExchange.tla` and `tla/ServerListener.tla` have the design.
- `fetch/2` of a handler can give `nil`, or a promise of `nil`: the plug
  `Web` sends nothing, and the conn goes to the next plug, as the request of
  a `fetch` event of a Service Worker with no call of `respondWith()`.
  Before, `nil` was a failure of the handler. A `nil` after a read of bytes
  of the body is a failure: the next plug cannot get the complete body.
- The handler of the plug `Web` can be a function with the arguments of
  `fetch/2`, for example in a controller of Phoenix:
  `Web.call(conn, fn request, event -> ... end)`.
- The promise that `fetch/2` of a handler gives is a lifetime promise of the
  event, as the promise of `respondWith()`. It continues when the client is
  gone, and the plug then cancels the body of the late response. Before, the
  promise stopped, and a write to that body could wait with no end.
- The signal of a request of the plug `Web` aborts when the client goes away
  before the end of the response. After a complete response, the signal
  never reads as aborted.
- `Web` is a `Plug` when the application has the package `plug`, which is
  now an optional dependency: `{Bandit, plug: {Web, MyApp}}`, or
  `forward "/api", Web, MyApp` in Phoenix. The request has the full URL,
  immutable headers, a byte stream body that reads the conn, and a signal
  that aborts when the response is not complete. A stream body of the
  response goes in chunks. A failure of the handler is a failure of the
  plug, and after the head the response has no end. The setting
  `:read_body_options` gives the options of each read of the conn. A
  forbidden method gets the status 501, and a request with no host, or
  with a host that changes the URL or that the URL parser refuses, gets
  400: the handler gets no call, and the log gets no entry. A path or a
  query that the URL parser changes, such as `/x/../admin`, also gets 400:
  a guard for `/admin` before the plug would see a different path. The
  `:remote_address` of the info is `conn.remote_ip`, the fields `Cookie`
  are one field with "; " between the values, and a conn of `Plug.Test`
  with a body and no `Content-Length` gives its body. The body of the
  request has no process until a stream read needs one: a body function
  reads the conn in the process of its promise, with no stream process.
  `tla/ServerExchange.tla` is the design.
- `Web.child_spec/1`: a TCP or TLS listener for `connect/2`, on `:gen_tcp`
  and `:ssl` only, with the options `:handler`, `:port`, `:hostname`,
  `:tls`, `:allow_half_open`, `:acceptors`, and `:name`. Each connection
  is a `Web.Socket` in its own process. A failure of the handler goes to
  the report of an exception, and closes the connection. The stop of the
  listener closes each connection. `tla/ServerListener.tla` is the
  design.

- Resource Timing: each `Web.fetch/2` of an `http:` or `https:` URL adds a
  `Web.PerformanceResourceTiming` entry to the timeline of the global object
  of the process that calls it, at the end of the body or at the network
  error. The times come from the HTTP client, for HTTP/1.1 and HTTP/2: the
  redirects, the look-up of the addresses, the connect, the send of the
  request, the first interim response, the final response, and the end of
  the body. The entry also has the sizes of the body, the status, the
  minimized MIME type, the content coding, and the metrics of the header
  `Server-Timing` (`Web.PerformanceServerTiming`). A fetch of a different
  scheme (`data:` and `blob:`) adds no entry.
  `Web.PerformanceResourceTiming.to_json/1` and
  `Web.PerformanceServerTiming.to_json/1` give the JSON objects.
- `Web.Performance.clear_resource_timings/0`,
  `set_resource_timing_buffer_size/1`, the resource timing buffer (250
  entries at the start) with its secondary buffer, and the event
  `resourcetimingbufferfull`.
- `Web.Performance` is an event target, as `Performance` inherits
  `EventTarget`: `add_event_listener/3`, `remove_event_listener/3`,
  `dispatch_event/1`, and `onresourcetimingbufferfull/0,1` act on the
  `Performance` object of the global object of the calling process, and
  the functions of `Web.EventTarget` accept `%Web.Performance{}`.
- `Web.PerformanceObserver.supported_entry_types/0` gives `"resource"`. An
  observer of "resource" gets each entry, the buffered entries, and the
  dropped entries count.
- `tla/ResourceTiming.tla`: the resource timing buffer, the secondary
  buffer, the event, and the observer, with a conformance test.
  `tla/ResourceTimingBuffer.tla`: the ETS table of the buffer (a place
  that two processes cannot both take, the generation of a row at a
  clear, a read after the end of a body, the entries that the server
  queues one time each, and the rows that go away with the global
  object), with a conformance test.
- The WPT files of `resource-timing/` that run in each global run in the
  runner: `buffered-flag.any.js`, `cors-preflight.any.js`,
  `delivery-type.tentative.any.js`, `idlharness.any.js`,
  `sizes-cache.any.js`, `sizes-redirect.any.js`, and
  `supported_resource_type.any.js`.
  `performance-timeline/droppedentriescount.any.js` passes its 5 tests.
- The QuickJS runner of WPT has a server of WPT, as `wptserve`, in the test
  support: the host names of WPT, two HTTP ports, the files of WPT with
  their `.headers` files, the substitutions of a `.sub.` file, the pipes of
  the query, the stash, and the Python handlers of the tests written again
  in Elixir. A file of the suites of Fetch, the File API, Resource Timing,
  and the Performance Timeline starts a server for its run only when it
  needs one, and its `fetch` goes to `Web.fetch/2` over HTTP. The runner
  also runs the `idlharness.any.js` files of the File API, Resource Timing,
  the Performance Timeline, and User Timing. 20285 of 21065 WPT tests
  pass.
- `Web.Iterator`, the Iterator helpers of ES2025: `from/1`, `next/1`,
  `return/1`, the lazy helpers `map/2`, `filter/2`, `take/2`, `drop/2`, and
  `flat_map/2`, and `reduce/2,3`, `to_array/1`, `for_each/2`, `some/2`,
  `every/2`, and `find/2`. `to_async/1` gives a `Web.AsyncIterator`, as
  `toAsync()` of the proposal for async iterator helpers. An iterator keeps
  its state in a process of its owner, and `Web.Iterator` implements
  `Enumerable`. `Web.AsyncIterator.from/1` takes a `Web.Iterator`.
  `tla/SyncIterator.tla` gives the rules of the calls.
- `Web.AsyncIterator.buffered/2,3`, as `buffered(limit, prepopulate)` of the
  proposal for concurrency control. The proposal has no spec text: the
  rules come from the notes of the champions (the iterator starts at the
  first call, unless `prepopulate` is true, and a read that no call took
  yet counts in the limit). `tla/AsyncBuffered.tla` gives the rules.
- The WPT files of `performance-timeline/` and `user-timing/` run in the
  runner.
- `use Web` aliases `Web.Iterator`.
- `Web.AsyncIterator`, the async iterator helpers of TC39: `from/1`,
  `next/1`, `return/1`, the lazy helpers `map/2`, `filter/2`, `take/2`,
  `drop/2`, and `flat_map/2`, and the methods `reduce/2,3,4`, `to_array/1,2`,
  `for_each/2,3`, `some/2,3`, `every/2,3`, and `find/2,3`, which return a
  promise. The methods take the concurrency argument of the proposal for
  concurrency control (a governor or a number), and `limit/2` limits an
  iterator with a governor. Concurrent calls of `next/1` on a helper run at
  the same time, and give their results in their sequence. The helpers
  take each async iterator of the library, also the iterator of
  `Web.ReadableStream.values/2`, and `from/1` takes an enumerable.
  `Web.AsyncIterator` implements `Enumerable`. `tla/AsyncIteratorHelper.tla`
  and `tla/AsyncIteratorConsumer.tla` give the rules, with conformance
  tests.
- `Web.PerformanceObserver` (`new/1`, `observe/2`, `disconnect/1`,
  `take_records/1`, and `supported_entry_types/0`) and
  `Web.PerformanceObserverEntryList` (`get_entries/1`,
  `get_entries_by_type/2`, and `get_entries_by_name/3`), as the Performance
  Timeline specifies. An observer gets the marks and the measures of the
  process that calls `observe/2`, and its callback runs later, in a process
  of the observer. `tla/PerformanceObserver.tla` gives the rules, with a
  conformance test.
- `use Web` aliases `Web.AsyncIterator`, `Web.PerformanceObserver`, and
  `Web.PerformanceObserverEntryList`.
- The constants of the Standards, as functions with no argument:
  `Web.Event.none/0`, `capturing_phase/0`, `at_target/0`, and
  `bubbling_phase/0`, the 25 legacy codes of `Web.DOMException`
  (`index_size_err/0` to `data_clone_err/0`), and
  `Web.Uint8Array.bytes_per_element/0`.
- `tla/LazySignal.tla`: the process of the signal of a request, its start by
  one of the copies, and the sequence of the abort events, with a conformance
  test. `tla/EventTarget.tla` has the listener steps of each target, with
  the old behaviors as values of `Bug`.
- The WPT files `fetch/api/abort/general.any.js` and
  `fetch/api/abort/request.any.js` run in the runner.
- The WPT files of `fetch/api/basic/` and `fetch/api/redirect/` run in the
  runner, without the three files that need HTTP/2: 426 more tests pass.
  The server of the runner gives an `.asis` file as the whole response, and
  its hosts are in the variable `no_proxy`.
- The members of the Standards that were missing:
  - `for_each/2` of `Web.Headers`, `Web.URLSearchParams`, and
    `Web.FormData`, and `keys/1`, `values/1`, and `entries/1` where they
    were missing.
  - The constructors `Web.ReadableStreamDefaultReader.new/1`,
    `Web.ReadableStreamBYOBReader.new/1`, and
    `Web.WritableStreamDefaultWriter.new/1`, and `Web.Request.url/1`.
  - The default chunk `nil` of `enqueue/2` and `write/2`, as
    `optional any chunk`.
  - The option `:endings` of `Web.Blob.new/2` and `Web.File.new/3`
    (`"transparent"` or `"native"`).
  - `Web.Promise.then/3` with `onRejected`, and `Web.Promise.try/2`.
  - `Web.AsyncContext.Snapshot.wrap/1` and the arguments of
    `Snapshot.run/3` and `Variable.run/4`, as the proposal specifies.
  - `Web.Governor.wrap_iterator/2`, as `wrapIterator(it)` of the proposal
    for concurrency control.
  - `Web.MessageEvent.init_message_event/9`, `Web.Performance.Mark.new/2`,
    and `to_json/1` of the performance entries.
  - The field `cause` of `Web.RangeError`, and `message` and `cause` of
    `Web.AggregateError`.
- `tla/SocketClose.tla`: the close, the half close, and the upgrade of a
  socket, with a conformance test on a real TCP socket. Its `Bug` values
  are the old behaviors.
- The WPT files `fetch/data-urls/processing.any.js` and
  `fetch/data-urls/base64.any.js` run in the runner: 154 more tests pass.
- `Web.ReadableStream.values/2` and `Web.ReadableStreamAsyncIterator`, the
  async iterator of the Streams Standard: `next/1` and `return/2` return
  promises of `%{value: value, done: done}`. The option `prevent_cancel:`
  keeps the stream open after a `return/2`.
- `Web.ReadableStreamBYOBRequest.view/1`, and the option `min:` of
  `Web.ReadableStreamBYOBReader.read/3`.
- A queuing strategy can have its own `size` function: the option `:size`
  of `Web.ReadableStream.new/2`, `Web.WritableStream.new/2` with a
  strategy, and the strategies of `Web.TransformStream.new/2`. The size
  function runs in the process that enqueues or writes, thus it can call
  the controller again. A high water mark can be `:infinity`. New:
  `Web.CountQueuingStrategy.size/0`.
- `Web.TextDecoder` decodes the encodings of Chinese, Japanese, and Korean:
  gb18030, GBK, Big5, EUC-JP, ISO-2022-JP, Shift_JIS, and EUC-KR. The
  decoders follow the Encoding Standard, with the modes "replacement" and
  "fatal", and with `stream: true`. The index data comes from the index
  files of the Encoding Standard (CC BY 4.0), in
  `lib/web/encoding/multi_byte_indexes.txt`. The file names its source and
  the SHA-256 hash of each index file.
- `Web.TextDecoder.decode/1`, and `nil` as the input of `decode/2,3`: a
  call with no input ends a stream, as `decode()` in JavaScript.
- `Web.TextEncoder.encode_into/3`, the method `encodeInto()` of the
  Encoding Standard. A `Web.Uint8Array` is immutable, thus the function
  returns `{%{read: read, written: written}, destination}`, with the new
  destination.
- `Web.URL.parse/1,2`, `Web.URL.can_parse/1,2`, and `Web.URL.to_json/1`.
- `Web.URLSearchParams.has/3` and `Web.URLSearchParams.delete/3`, with a
  value, and `Web.URLSearchParams.size/1`.
- `Web.URLPattern.has_reg_exp_groups/1`, the attribute `hasRegExpGroups`.
  `Web.URLPattern.new/0`, `test/1`, and `exec/1` use the default input
  `{}` of the URL Pattern Standard.
- `Web.Request.text_stream/1`, `Web.Response.text_stream/1`, and
  `Web.Blob.text_stream/1`, the method `textStream()` of the Fetch Standard
  and of the File API: the bytes through a UTF-8 `Web.TextDecoderStream`.
- The attributes of a `Web.Request` of the Fetch Standard: the fields
  `destination`, `referrer`, `referrer_policy`, `mode`, `credentials`,
  `cache`, `integrity`, `keepalive`, `is_reload_navigation`,
  `is_history_navigation`, and `duplex`, and the options `:referrer`,
  `:referrer_policy`, `:mode`, `:credentials`, `:cache`, `:integrity`,
  `:keepalive`, `:priority`, and `:window` of `Web.Request.new/2`. The
  constructor raises `Web.TypeError` as the steps "new Request(input,
  init)" specify, for example for the mode "navigate", for "only-if-cached"
  with a mode that is not "same-origin", and for `keepalive` with a body
  from a stream.
- `Web.Headers` has the field `guard` of the Fetch Standard: `"none"` or
  `"immutable"`. See "Changed".
- `Web.URL.create_object_url/1` and `Web.URL.revoke_object_url/1`, with
  the blob URL store of the File API. A URL belongs to the process that
  made it: the store removes the URLs of a process that stops. A library
  has no document, thus a blob URL has an opaque origin:
  `blob:null/<UUID>`. `Web.fetch/2` of a blob URL gives the blob, with
  `Content-Length` and `Content-Type`, and a request with a `Range` header
  gets the status 206 and `Content-Range`. A method that is not GET, or a
  URL that is not in the store, gives a network error.
- `Web.EventTarget.new/0`. A dispatch runs the listeners in the process
  that dispatches, before `dispatch_event/2` returns, with the capture and
  bubble passes of the DOM Standard. The options `once`, `passive`, and
  `signal` work. `remove_event_listener/4` takes the options.
- The functions of `Web.Event` of the DOM Standard: `prevent_default/1`,
  `default_prevented/1`, `stop_propagation/1`,
  `stop_immediate_propagation/1`, `cancel_bubble/1`, `set_cancel_bubble/2`,
  `return_value/1`, `set_return_value/2`, `composed_path/1`,
  `current_target/1`, `src_element/1`, `event_phase/1`, and `init_event/4`,
  and `Web.CustomEvent.init_custom_event/5`. The new fields `composed`,
  `is_trusted`, and `time_stamp`. The flags of an event are in an
  `:atomics` array, thus all the copies of an event share them: a
  `prevent_default/1` in a listener changes the result of
  `dispatch_event/2`.
- A `Web.AbortSignal` is an event target, with `onabort/1` and
  `onabort/2`. The listeners of the event `abort` run in the process that
  aborts, before `Web.AbortController.abort/2` returns, as the steps
  "signal abort" specify. The signals of `Web.AbortSignal.any/1` that
  depend on it abort before the listeners run.
- `Web.File.last_modified` and the option `:last_modified` of
  `Web.File.new/3`. The default is the time of the construction, in
  milliseconds. `Web.Blob.slice/1..4` accept `nil` for the start and the
  end.
- The format `"brotli"` of `Web.CompressionStream` and
  `Web.DecompressionStream`, and the content coding `br` of `Web.fetch/2`.
  The decoder (RFC 7932) and the encoder are in Elixir, in
  `Web.Internal.Brotli`, with the static dictionary of the RFC in
  `lib/web/internal/brotli/dictionary.txt`. The decoder takes chunks of
  each size, and gives pieces of 64 KiB at most as the reader takes them.
  It decodes 30 to 42 MB of text each second, and 80 to 107 MB of map
  data, approximately 5 to 7 times slower than the C decoder. The encoder
  has the levels 0 to 11: a hash chain, a lazy parse, the last four
  distances, the contexts of the literals, and the words of the static
  dictionary. For text, the default level (5) gives a ratio near the quality
  5 of the reference encoder.
- The setting `config :web, brotli: :elixir | :native | :not_requested`
  selects the decoder of `br` and of the format `"brotli"`. `:native` uses
  the C decoder of the Hex package `brotli`, which the application adds:
  the library does not depend on it. `:not_requested` removes `br` from the
  default `accept-encoding` of a request. A value that is not valid, and
  `:native` with no package, raise `ArgumentError`.
- `tla/TransformStream.tla`: the backpressure of the two sides of a
  transform stream, and one call of the finish of the transformer.
- The TLA+ specifications `tla/PipeTo.tla` (the loop of a pipe),
  `tla/PriorityMessages.tla` (a priority message and the sequence of its
  sender), `tla/TransformLifetime.tla` (the lock of one side of a transform
  stream keeps the two sides), `tla/LazyStream.tla` (the state that the
  copies of a body in memory share), `tla/ByteTee.tla` (the tee of a byte
  stream), `tla/AbortSteps.tla` and `tla/AbortTimeouts.tla` (the steps
  "signal abort", and the timeouts of one process), `tla/EventTarget.tla`
  (the listeners, a dispatch, and the lifetime of a target), and
  `tla/FormDataParser.tla` (the live parser of a multipart form).
  `tla/AbortSignal.tla` has the listeners and the dependent signals, and
  `tla/SharedConnection.tla` has a socket that closed before the client
  knows it, and the limit of the refusals of a server. Each one has a conformance test or a property test on the real
  code, and each known defect is one value of its constant `Bug`.
- `Web.fetch/2` decodes a response body with the header
  `Content-Encoding`, as the Fetch Standard specifies: `gzip`, `x-gzip`,
  `deflate` (the zlib format, or raw deflate data), `br`, and `zstd`. A
  list of codings is decoded in the opposite sequence. A coding that the
  library does not know gives the body with no change. The body is
  decoded chunk by chunk, in pieces of 64 KiB at most, and the headers of
  the response do not change. Data that cannot be decoded, or that is
  cut, gives the reader `Web.TypeError` with the decoder error in `cause`.
- A request with no header `accept-encoding` sends
  `gzip, deflate, br, zstd`.
  A request with a header `range` sends `identity`. A value of the caller
  is kept.

- A cancel, an abort, and an error of a stream are priority messages of
  Erlang/OTP 28: the stream gets them before the messages of the other
  processes in its mailbox, and after the earlier messages of the same
  process. Thus `write/2` and then `abort/2` from one process writes first,
  as in JavaScript. The sender sends a usual fence message before the
  priority message, and the stream takes the messages of the sender up to
  the fence first. With 5000 requests in the mailbox, an abort took
  24.6 ms before. It now takes approximately 1.3 ms with 50000 requests of
  a different process.
- The package is tested on Elixir 1.20 with Erlang/OTP 29, and on
  Elixir 1.19 with Erlang/OTP 28. The code compiles with no warning on the
  two versions.
- `examples/README.md`, an index of the examples, and a new
  `examples/demo.exs`: a short tour that needs no network.
- `examples/handler.exs` and `examples/tcp_listener.exs`, the handlers of HTTP
  and of TCP; `examples/service_worker.exs`, the setting `:service_worker` with
  a `Web.Cache`; and `examples/web_locks.exs`. The HTTP servers of the other
  examples are handlers too, and `examples/stream/live_round_trip.exs` compares
  the compression formats and their levels.
- `bench/http_clients.exs`, which compares `Web.fetch/2` with Finch and
  Req on one server of the machine. The clients run in turns, in 8 rounds.
  Req and Finch are dependencies only in the environment `:dev`.
- `bench/operation_cost.exs`, which measures the cost of one element or one
  operation of a stream, of `text/1` of a body in memory, and of a promise.
- `bench/web_socket.exs`, which measures the round trip of a small message
  and of a message of 1 MiB on a `Web.WebSocket`: HTTP/1.1 with Bandit, and
  HTTP/1.1 and the tunnel of HTTP/2 with the server of Node.js of the tests.
- `bench/http_connections.exs`, which compares the connection of the HTTP
  client with Mint 1.11, with no other layer, on HTTP/1.1 and HTTP/2, with
  no TLS and with TLS. The connection of the library is faster for a small
  request, a response body, and concurrent requests, and it is equal for a
  request body: see `BENCHMARKS.md`. A frame of HTTP/2 that comes in two
  messages of the socket is made from its two parts, and the message of
  the socket is not copied: a response body of HTTP/2 with no TLS is 12 to
  31 % faster than with Mint.
- The HTTP client of `Web.fetch/2` is in the library, with its own
  connections of HTTP/1.1 and HTTP/2. Finch and Mint are not runtime
  dependencies now: the package has no necessary dependency. Each origin
  has a pool of 25 connections. The process of the request owns the socket
  while the response comes, thus no other process is between the network
  and the response. A small request takes approximately 10 µs less than
  with Finch. A stream read of a large body has approximately the same
  speed and memory, see `BENCHMARKS.md`.
- `tla/Http2Flow.tla`: the flow control of an HTTP/2 connection, with 9
  `Bug` values and a conformance test on the connection of the library. No
  DATA frame of the client is above a window, no window is above 2^31-1,
  and each byte that the client took goes back to the server as window.
- `tla/Http2Credit.tla`: the flow control by credit of the response
  bodies on a shared HTTP/2 connection, with 8 `Bug` values. A request
  holds no more bytes than the window of a stream, the windows of the two
  ends agree, the time limit does not apply while the server waits for
  the reader, and each reader that reads gets its body. A conformance test
  compares each step of the real connection with the specification, and a
  property test checks the properties on real requests.
- The option `:priority` of `Web.fetch/2` and of `Web.Request.new/2` has
  an effect on an `http:` or `https:` URL: it is the header field
  `priority` of RFC 9218, on HTTP/1.1 and on HTTP/2. `"high"` sends
  `priority: u=1`, `"low"` sends `priority: u=5`, and `"auto"` sends no
  field (the default urgency is 3). A header `priority` of the request
  stays, and the request has no second field. A request that is made from
  a request keeps the priority unless the options give one, and a redirect
  keeps it. The request keeps the value as the text `"high"`, `"low"`, or
  `"auto"` in `request.options[:priority]`.
- `tla/Http2Settings.tla`: the SETTINGS rules of an HTTP/2 connection, with
  8 `Bug` values, model-check tests, and a conformance test on the
  connection of the library. The specification has the time limit for the
  acknowledgement of SETTINGS with no timer, the first value of
  SETTINGS_NO_RFC7540_PRIORITIES, and PRIORITY_UPDATE as an error.
- Interoperation tests of `Web.fetch/2` over HTTP/2 with nghttp2. The
  server is the module `http2` of Node.js:
  `test/support/nghttp2/server.js`. The tests use the shared connection
  with no TLS and with TLS, and a connection of the pool that selects
  HTTP/2 with ALPN. They have the tag `:nghttp2`, and they run on a
  machine that has Node.js 14 or later. Run only these tests with
  `mix test --only nghttp2`.
- With `config :web, http_protocols: [:http2]`, the requests of an origin
  share one connection, and one process of the origin owns it. A request
  body goes in the window of HTTP/2: a part that is larger waits until the
  server makes the window larger. A request waits when the server allows
  no more streams.
- A request on an idle connection that the server closed, and a request
  that an HTTP/2 server did not process (`GOAWAY`, `REFUSED_STREAM`), go
  again on a new connection. A request with a body from a stream does not
  go again. A server that refuses a request gets it 3 times at most: a
  RST_STREAM frame with REFUSED_STREAM counts, and a connection that ends
  before the server accepted one of its streams counts. Then the fetch
  rejects with the cause `{:http2, {:server_closed_request,
  :refused_stream}}` or `{:http2, :refused}`. A connection that closes for
  new streams after the server accepted a stream does not count, thus a
  server that limits the requests of a connection causes no error. Before
  this limit, the interoperation tests found two loops with no end: a
  server that refused each stream, and a server that sent a GOAWAY frame
  for the first stream of each connection (6,403 connections in 3
  seconds).
- The second attempt of a refused request goes at once. The third attempt
  waits for the time of the setting `config :web, refused_retry_delay: ms`
  (1000 ms by default) and a random time of up to 10 % of that time, as
  the HTTP/2 client of Go. Thus a server that refuses for a short time,
  for example while it opens a new connection, can accept the request. The
  signal of the request and the end of the caller stop the wait. The
  receive timeout does not apply in the wait. The value `0` gives no wait.
  `tla/SharedConnection.tla` specifies the wait and an abort in it (the
  invariants `WaitBeforeAgain` and `AbortEndsRequest`).
- With `config :web, http_protocols: [:http1, :http2]`, the requests to a
  TLS origin whose server selects HTTP/2 (ALPN) share one HTTP/2
  connection, as in a browser. The first new connection of the pool that
  selects HTTP/2 becomes the shared connection of the origin, and the next
  requests use it. When two new connections select HTTP/2 at the same
  time, one becomes the shared connection, and the other closes. Before,
  each such connection had one request at a time, and parallel requests
  opened up to 25 connections. Through a proxy, the requests share one
  tunnel. An `http:` URL uses HTTP/1.1, as before.
  `tla/MixedSharing.tla` specifies the shared connection, with a property
  test.
- With `[:http1, :http2]`, a WebSocket of a `wss:` URL uses a tunnel of
  the extended `CONNECT` after a `fetch` of the origin made the shared
  connection, when the server permits the extended `CONNECT`.
- With `[:http2]`, the process of a shared connection that takes no new
  request leaves the registry of the connections before it tells the
  requests: a request that goes again does not find that connection.
- The content decoder gives its output only as the reader takes it: the
  process of the request keeps 64 KiB of decoded data at most, also for a
  small compressed body that expands much.
- With `[:http2]`, a request in the queue of a connection that closes did
  not go to the server: it goes again on a new connection. A new
  connection has one stream until the settings of the server come, thus
  the client does not open more streams than the server allows. After an
  error of a frame, the connection still sees the close of the server: a
  request does not wait until the receive timeout.
- A response that comes before the end of a request body from a stream
  does not fail: the request stops to read the body stream only when it
  stops to send the body.
- The TLA+ specifications `tla/ConnectionPool.tla`, `tla/SocketFlow.tla`,
  and `tla/SharedConnection.tla`, with a conformance test of the pool, a
  conformance test of the reads of the socket, and property tests of the
  shared HTTP/2 connection and of the content decoder. A property test
  checks the properties of `tla/ResponseBody.tla` on the real body. A
  second conformance test compares `Web.CountingGovernor` with
  `tla/ConnectionPool.tla`: a governor and the pool count their slots with
  the same rules.
- The tests run 264 JavaScript files of web-platform-tests with no change,
  in the JavaScript engine QuickJS, against the library: `Headers`, `URL`,
  `URLSearchParams`, `URLPattern`, `TextEncoder`, `TextDecoder`,
  `TextEncoderStream`, `TextDecoderStream`, the streams of the Streams
  Standard with their readers, writers, and controllers, the queuing
  strategies, `CompressionStream`, `DecompressionStream`, `Request`,
  `Response`, `Blob`, `File`, `FormData`, `AbortController`, `AbortSignal`,
  `Event`, and `EventTarget`. A layer
  makes the JavaScript classes from the WebIDL files of WPT, and calls the
  library through a port. The library can call a JavaScript function, such
  as the `pull` of a source, and a promise of the library is a promise of
  JavaScript. The runner answers a call when the processes of the run are
  at rest, thus the result of each test is the same in each run. 19579 of
  20405 tests pass. The lists of the tests that do
  not pass, with the group of their cause, are in
  `test/wpt/quickjs/expectations/`. QuickJS is a tool of the tests only: the
  tests download a pinned release, and examine its SHA-256 hash.
- Ports of five files of web-platform-tests in `test/wpt/`: the default
  reader and the bad sources of the Streams tests, the basic headers and
  the header errors of the Fetch tests, and the abort event of the DOM
  tests. Each test has the name of its WPT test. 73 of the 86 tests pass.
  The 13 others show a difference of the library from a Standard, with the
  difference in a comment, and the tag `:wpt_failure`: the gate does not
  run them, and `mix test --only wpt_failure` does.
- The tests wait for other processes with a message, a monitor, or a
  promise, not with a sleep. A sleep stays only where it is a part of the
  scenario, such as a slow server or a time limit.
- `CONTRIBUTING.md`, with the rules for a change: the compliance with the
  Web Standards, the TLA+ specifications, the property tests, the tests
  that do not depend on time, the gate, and the benchmarks.
- The path of the URL goes to the server with no change, as in a browser:
  the HTTP client does not check it again. For example, a path can have
  `|`.
- A `Web.ReadableStream` of bytes in memory has no process until a stream
  read: the body of `Web.Response.new/1` and `Web.Request.new/2` for a
  binary, `ReadableStream.from/1` for a binary, a view, a buffer, or
  `Web.URLSearchParams`, and the body of a `fetch` response that ends 1 ms
  after its headers. The body functions, such as `Web.Response.text/1`,
  take the bytes with no process, and the promise of a body of 64 KiB or
  less is settled when the function returns. `get_reader/1`, a pipe, and
  `Enum` start the stream process at that time. All the copies of the
  struct have one state, in an `:atomics` array, and find the same stream
  process. A read examines the abort signal of the body. A copy on a
  different node does each operation on the node of the array. A stream
  with no process has no owner: a copy in a different process can read it
  after the process that made it stopped.

- Time limits for `Web.fetch/2`. `config :web, connect_timeout: ms` is the
  time to open a connection, also for `Web.connect/2`. The default is
  10000 ms. `config :web, receive_timeout: ms` is the time to wait for the
  response headers or for the next part of a body. The default is
  300000 ms. A request that fails for one of these limits rejects with
  `Web.TypeError`.
- `Web.TextDecoder` and `Web.TextDecoderStream` decode more encodings of
  the Encoding Standard: UTF-16LE, UTF-16BE, x-user-defined, and the 28
  single-byte encodings (IBM866, the ISO-8859 group, KOI8-R, KOI8-U,
  macintosh, windows-874, windows-1250 to windows-1258, and
  x-mac-cyrillic). Each label of the Standard for these encodings is
  accepted: for example, `latin1` and `ascii` are labels of windows-1252.
  The tables come from the index files of the Standard. The library has no
  decoder for the multi-byte encodings of Chinese, Japanese, and Korean.
- The setting `config :web, http_protocols: [...]` selects the HTTP versions
  of `Web.fetch/2`: `[:http1]` (the default), `[:http2]`, or
  `[:http1, :http2]`. With the two versions, the server of a TLS connection
  selects the version.
- The field `status_text` of a `Web.fetch/2` response is `""` for a
  response that comes from HTTP/2, as the Fetch Standard specifies:
  HTTP/2 has no reason phrase. For HTTP/1.1, the text stays the usual
  reason phrase of the status. The text follows the version of the
  connection of each response.
- A `Web.FormData` is a body of a request or a response. It is encoded as
  `multipart/form-data`, with the encoding algorithm of the HTML Standard:
  the line ends of a name and of a string become CR LF, and a line feed, a
  carriage return, and a quotation mark in a name or a file name become
  `%0A`, `%0D`, and `%22`. A file with no type has the type
  `application/octet-stream`. The bytes of a file are read from its stream
  chunk by chunk. A form with all its data in memory has a content length
  and can be sent again after a redirect. Before, the header `content-type`
  was set, but the body had the entries of the form, not bytes, and the
  request failed.
- The setting `config :web, tls_options: [...]` gives TLS options to
  `Web.fetch/2` and to the TLS sockets of `Web.connect/2`: a keyword list of
  options of the Erlang application `:ssl`. For example, `cacertfile`
  names a file of private certificate authorities.
- `Web.Uint8Array.from/1`, which makes a view with a new buffer from a
  binary, iodata, a `Web.ArrayBuffer`, or a `Web.Uint8Array`.
- A short form for `inspect/1` of a `Web.Uint8Array`:
  `#Web.Uint8Array<"hello">`.
- `Web.WritableStreamDefaultController.signal/1`, as the attribute `signal`:
  an abort signal that aborts when the stream is aborted.
- `Web.TransformStreamDefaultController`, the controller that the callbacks
  of a transform stream get.
- `closed/1` for `Web.ReadableStreamDefaultReader`,
  `Web.ReadableStreamBYOBReader`, and `Web.WritableStreamDefaultWriter`, as
  the attribute `closed`.
- `use Web` aliases `Web.CountQueuingStrategy` and
  `Web.ByteLengthQueuingStrategy`.
- `Web.RangeError` and `Web.SyntaxError`, as the errors of ECMAScript.
- `body_used?/1` for `Web.Request` and `Web.Response`, as the attribute
  `bodyUsed`.
- `Web.CountingGovernor.start_link/1`, `start/1`, and `get/1` for a governor
  that has no owner. Use `{Web.CountingGovernor, capacity: 4, name: MyName}`
  in a supervision tree for a governor that all the processes of an
  application use.
- `Web.Promise.finally/2`, `Web.Promise.await/1`, and `Web.Promise.wait/1`.
  `wait/1` returns the outcome as `{:fulfilled, value}` or
  `{:rejected, reason}`.
- The options `:linger` and `:detached` for `Web.Promise.new/2`, and the
  option `:linger` for `Web.Promise.with_resolvers/1`.
- The application setting `config :web, linger: ms` for the time that a
  settled promise or an ended stream stays available. The default is 5000 ms.
- Tests that count the processes of the VM, to find streams that stay after
  their work is complete.
- TLA+ specifications in the directory `tla/` for the promise, the lifetime
  of a stream, the abort signal, and the body of a `fetch` response.
  `mix test` examines each specification with the native checker of the
  package `accord`, which needs no Java. Each specification has a constant
  `Bug`. Each value of `Bug` removes one rule of the design, and a test
  makes sure that the checker then finds the violation.
- Conformance tests in `test/tla/`. They do random operations on the real
  promise, stream, and signal, do the same steps on the specification, and
  compare the two states after each step.
- Property tests for `Web.Promise`, `Web.ReadableStream`, `Web.URL`, and
  the redirect table of `Web.fetch/2`.
- A property test that compares `Web.CountingGovernor` with a model: a
  counter with a first-in, first-out queue.
- The application setting `config :web, unread_body_timeout: ms` for the
  body of a `Web.fetch/2` response that holds its connection. A body that no
  process starts to read in that time releases its connection, and a later
  read rejects. The default is 300000 ms. The value `:infinity` removes the
  limit. A body that ended 1 ms after its headers holds no connection, and
  has no limit.
- The option `:unread_timeout` for a stream that holds a resource.
- `use Web` aliases `Web.ReadableStreamDefaultReader`.
- Tests that count the processes of the VM, to find promises that a
  long-lived process keeps.
- `Web.Promise.with_resolvers/0` for externally settled promises with explicit
  `resolve` and `reject` functions, including creator-lifecycle cleanup when
  the owning process exits before settlement.
- `Web.ReadableByteStreamController`, `Web.ReadableStreamBYOBReader`, and
  `Web.ReadableStreamBYOBRequest` for WHATWG byte streams with BYOB reader
  support, capability-scoped pull fulfillment, and consumer-owned buffer
  reuse.
- `Web.Socket` plus `Web.connect/1-2` for capability-gated TCP/TLS sockets
  with WHATWG stream endpoints, lifecycle promises, and `STARTTLS` upgrade
  support.
- `examples/secure_byob_stream.exs`, demonstrating BYOB `ReadableStream`
  pulls, capability-scoped request fulfillment, and stable consumer buffer
  reuse across reads.
- `examples/smtp_client.exs`, demonstrating an SMTP `STARTTLS` login flow
  built on `Web.connect/2` and `Socket.start_tls/2`.
- `Web.Symbol` and `Web.Symbol.Protocol` for TC39-style well-known
  symbols, including disposable-resource support for `BroadcastChannel`
  and `Port`.
- `using ... do` in `Web`, with support for `<-`, `=`, and implicit
  bindings that guarantee `Symbol.dispose` runs in an `after` block.
- `Web.BroadcastChannel` for WHATWG-style same-name message fan-out across
  the BEAM, backed by `Web.BroadcastChannel.Dispatcher`,
  `Web.BroadcastChannel.Adapter`, and the default distributed
  `Web.BroadcastChannel.Adapter.PG`.
- `Web.MessagePort` and `Web.MessageChannel` for WHATWG-style capability
  messaging with transferable, process-backed port handles.
- `Web.MessageEvent` for message payload delivery with standard event fields,
  including `data`, `origin`, `source`, and `target`.
- `Web.Internal.EventTarget.Server` plus fixture coverage for registry-backed,
  process-local listener storage and abort-driven watcher cleanup.
- `examples/cluster_auth_sync.exs`, demonstrating cross-node
  `BroadcastChannel` delivery and structured-clone isolation.
- `examples/secure_worker.exs`, demonstrating capability handover with a
  private `MessagePort` and a secret-holding worker.
- `Web.structured_clone/1` and `Web.structured_clone/2`, backed by
  `Web.Internal.StructuredData`, with support for structured cloning of
  primitives, collections, `DateTime`, `Regex`, `Headers`,
  `URLSearchParams`, `Blob`, `File`, `ArrayBuffer`, and `Uint8Array`
  values.
- `Web.DOMException` with `DataCloneError` support for structured-clone
  validation failures.
- `Web.Platform.Test.JSHarvester` and JS-source loading in
  `Web.Platform.Test`, enabling structured-clone WPT subset coverage from
  upstream `structured-clone-battery-of-tests*.js` fixtures.
- Structured-clone regression/property suites and dedicated
  `Web.ArrayBuffer` coverage tests for transfer detachment,
  shared-reference preservation, and concurrent table startup races.

- `Web.MessagePort.start/1`, and the port message queue of the HTML
  Standard: a port keeps its messages until `start/1` or `onmessage/2`.
- The event `messageerror`, with `onmessageerror/1` and `onmessageerror/2`,
  for `Web.MessagePort` and `Web.BroadcastChannel`.
- The field `ports` of a `Web.MessageEvent` has the transferred message
  ports. The transfer list of `Web.MessagePort.post_message/3` can also be
  `[transfer: list]`.
- `Web.Event`, the event with no data of the DOM Standard.
- `Web.SuppressedError`, as the error of ECMAScript for a disposal that
  fails after a different error.
- `Web.Symbol.async_iterator/0` and `Web.Symbol.disposable?/1`. A
  `Web.Socket`, a `Web.ReadableStreamDefaultReader`, a
  `Web.ReadableStreamBYOBReader`, and a `Web.WritableStreamDefaultWriter`
  are disposable.
- `Web.Console`: the format of the Console Standard (`%s`, `%d`, `%i`,
  `%f`, `%o`, `%O`, `%c`, `%%`), `dir/2`, `dirxml/1`, `clear/0`, the
  columns of `table/2`, and the data of `trace/1`. Each message has the
  metadata `console_method`.
- `Web.Performance`: the options `:start_time` and `:detail` of `mark/2`,
  the options `:start`, `:end`, `:duration`, and `:detail` of `measure/3`,
  the type of `get_entries_by_name/2`, and `to_json/0`.
- TLA+ specifications for the message port, the broadcast channel, the
  disposal of `using`, the console, and the performance entries, with a
  model check and a conformance test for each one.
- A test with a second node for `Web.BroadcastChannel`. It has the tag
  `:cluster`, and it does not run on a machine that cannot start Erlang
  distribution.
- The setting `config :web, proxy: ...` gives an HTTP proxy to
  `Web.fetch/2` (`http:`, `https:`) and `Web.connect/2`. See "Proxy" in
  README.md.
  - The values are `:system` (the default; it reads the environment
    variables), `nil` (no proxy), a proxy URL, or a keyword list with
    `:http`, `:https`, `:tcp` (`Web.connect/2`), and `:no_proxy`.
  - `https:`, `Web.connect/2`, and `http:` with
    `http_protocols: [:http2]` use a `CONNECT` tunnel. The TLS handshake
    (with ALPN), `Socket.start_tls/1`, and `secure_transport: "on"` run in
    the tunnel.
  - `http:` with HTTP/1.1 sends each request to the proxy in the absolute
    form, with `Proxy-Authorization`.
  - A failure before the tunnel is open rejects with the cause
    `{:proxy, reason}`, for example `{:proxy, :econnrefused}` or
    `{:proxy, {:status, 407}}`.
  - `connect_timeout` is one time limit for the proxy, the answer, and the
    handshake. The Resource Timing connect times include the proxy.
- `Web.EventSource`, the client of server-sent events (HTML Standard,
  section 9.2): `new/1,2` (`with_credentials`), `url/1`,
  `with_credentials?/1`, `ready_state/1`, `connecting/0`, `open/0`,
  `closed/0`, `onopen/1,2`, `onmessage/1,2`, `onerror/1,2`, `close/1`,
  `add_event_listener/3,4`, `remove_event_listener/3,4`, and
  `dispatch_event/2`.
  - Each event source is one process. It reads the body with no stream
    process: the process of the request sends each piece in one message,
    and the event source gives the bytes back for each 32 KiB.
  - The ready state, the steps "announce the connection", "fail the
    connection", and "reestablish the connection", the field `retry`, the
    header `Last-Event-ID`, the origin of the final URL, and trusted
    events. The default reconnection time is 3000 ms.
  - An event source stays until `close/1`, or until the process that made
    it stops, as a `Web.BroadcastChannel`. `Web.using/2` closes it, and
    `use Web` aliases `EventSource`.
  - `tla/EventSource.tla`, its model checks with a `Bug` value for each
    rule, and a conformance test.
  - The WPT files of `eventsource/` run in QuickJS: 65 of 84 tests pass.
    1 more test passes when the machine is not busy: it measures the time
    of a reconnection with the clock.
- `Web.WebSocket`, a client of the WebSocket protocol (RFC 6455), as
  `WebSocket` of the WHATWG WebSockets Standard: `new/1,2` (one
  subprotocol or a list), `url/1`, `ready_state/1`, `buffered_amount/1`,
  `extensions/1`, `protocol/1`, `binary_type/1,2`, `connecting/0`,
  `open/0`, `closing/0`, `closed/0`, `onopen/1,2`, `onmessage/1,2`,
  `onerror/1,2`, `onclose/1,2`, `add_event_listener/3,4`,
  `remove_event_listener/3,4`, `dispatch_event/2`, `send/2` (a string, a
  `Web.Blob`, a `Web.ArrayBuffer`, or a view), and `close/1,2,3`.
  - Each socket has one process, and one linked process that connects and
    then writes the bytes. Thus a slow server does not stop the reads, and
    `close/3` works during the connect.
  - The socket reads the next bytes only after the listeners of the
    earlier message returned. The ready state, `buffered_amount/1`, and the
    binary type are `:atomics` cells: a read sends no message.
  - The opening handshake is a request of HTTP/1.1 on the TCP and TLS
    client of `fetch`, with the checks of RFC 6455. A TLS connection
    offers only `http/1.1` with ALPN. The closing handshake works in each
    order.
  - The opening handshake is a fetch. Thus a URL with a bad port of the
    Fetch Standard (for example `ws://host:6000/`) fails the connection
    with no connect, as `Web.fetch/2` does: `new/2` does not raise, the
    socket fires `error` and then `close` with the code 1006, and a
    `Web.WebSocketStream` rejects `opened` and `closed`. The check is for
    the port of the URL on HTTP/1.1, on a tunnel of HTTP/2, and through a
    proxy, not for the port of the proxy.
  - The user and the password of the URL (`wss://user:password@host/`)
    go in the "authentication fetch" of the Fetch Standard: the first
    request has no `Authorization`, and a response with the status 401
    gives one new request with `Authorization: Basic` and the
    percent-decoded user and password. A second 401 fails the connection.
    The setting `:receive_timeout` is one time limit for the two
    responses. No error and no log has the password.
  - On HTTP/1.1, the new request goes on the connection of the 401 when
    the connection can take it, as in a browser: the 401 is persistent,
    its body has a `Content-Length` or the chunked coding of 64 KiB at
    most, and all of the body comes with no byte after it. Else the new
    request goes on a new connection. If the server closes the kept
    connection before the first byte of the response, the request goes
    on a new connection one time. On HTTP/2, the new request goes on a
    new tunnel. `tla/WebSocketAuth.tla` specifies these rules.
  - A socket stays until its connection closed, or until the process that
    made it stops. Then an open socket starts the closing handshake with
    no status code. `Web.using/2` closes it, and `use Web` aliases
    `WebSocket`, `CloseEvent`, `WebSocketStream`, and `WebSocketError`.
- `Web.WebSocketStream` and `Web.WebSocketError`, from the pull request
  whatwg/websockets#48 of the WebSockets Standard. The pull request is not
  merged: the interface can change.
  - The promise `opened` gives the readable side, the writable side, the
    extensions, and the subprotocol. The promise `closed` gives the close
    code and the reason, or rejects with a `Web.WebSocketError`.
  - The readable side gives one chunk for each message: a string, or a
    `Web.Uint8Array`. The socket reads the next message only when the
    readable side wants a chunk.
  - The option `:signal` aborts the opening handshake. `close/1,2` takes
    `close_code:` and `reason:`.
- `Web.CloseEvent`: the event `close` of a WebSocket, with `was_clean`,
  `code`, and `reason`.
- The extension `permessage-deflate` (RFC 7692) for `Web.WebSocket` and
  `Web.WebSocketStream`, with `:zlib`. The client offers it with
  `client_max_window_bits`, and accepts each parameter of the RFC in the
  response.
- The settings `:proxy`, `:connect_timeout`, `:receive_timeout` (for the
  response of the opening handshake), and `:tls_options` apply to a
  WebSocket. Through a proxy, the connection always uses a `CONNECT`
  tunnel: a `ws:` URL uses the proxy of `http:`, and a `wss:` URL the
  proxy of `https:`.
- The setting `config :web, web_socket_max_message_size: bytes`: the
  largest message that a `Web.WebSocket` or a `Web.WebSocketStream`
  receives, after the reassembly of its fragments and after the
  decompression (a text counts its UTF-8 bytes). The default is 67108864
  (64 MiB), and `:infinity` gives no limit. A larger message fails the
  connection with the status code 1009. The socket refuses a frame at its
  header and stops the decompression at the limit: it never keeps the
  bytes of a larger message, thus a server cannot use all the memory of
  the node. `new/2` raises `ArgumentError` for a value that is not valid.
  The messages that the client sends have no limit.
- `Web.fetch/2` rejects with a `Web.WebSocketError` that a dispatcher gives
  as its error, with no change, as it does for each `Web.DOMException`.
- `tla/WebSocket.tla`, its model checks with a `Bug` value for each rule,
  and a conformance test that compares the process of a socket with the
  specification.
- `Web.WebSocket` and `Web.WebSocketStream` use HTTP/2 (RFC 8441) with the
  setting `:http_protocols`:
  - `[:http2]` opens a tunnel of the extended `CONNECT` on the shared
    HTTP/2 connection of the origin, with the requests of `fetch`. A `ws:`
    URL uses HTTP/2 with no TLS (prior knowledge), and a `wss:` URL uses
    TLS with ALPN `h2`. The settings `:proxy`, `:connect_timeout`, and
    `:tls_options` apply as for `fetch`.
  - `[:http1, :http2]` opens a tunnel only when the origin has a shared
    HTTP/2 connection already. Else it uses HTTP/1.1.
  - `[:http1]` (the default) uses HTTP/1.1.
  - On HTTP/2, the request has no `Sec-WebSocket-Key`. Only the status 200
    opens the socket. The checks of `Sec-WebSocket-Protocol` and
    `Sec-WebSocket-Extensions` stay.
  - A server that does not send SETTINGS_ENABLE_CONNECT_PROTOCOL with the
    value 1 gets the opening handshake of HTTP/1.1 on a new connection.
  - A tunnel that the server did not process (REFUSED_STREAM, a GOAWAY
    frame, or a connection that stops before the response) gets one new
    attempt. `:receive_timeout` limits the response for all the attempts.
  - The reads of the socket give the credit of the stream: a
    `Web.WebSocketStream` that is not read holds one window of the stream
    (4 MiB) at most.
  - `tla/WebSocketTunnel.tla`: the choice of the transport, the change to
    HTTP/1.1, the one new attempt, and the time limit, with model checks.
- The shared HTTP/2 connection opens the tunnels of the extended `CONNECT`
  for `Web.WebSocket` and `Web.WebSocketStream`.
  - The connection sends an extended `CONNECT` only after the server sent
    SETTINGS_ENABLE_CONNECT_PROTOCOL with the value 1.
  - A tunnel counts in the concurrent streams of the server, and uses the
    flow control of its stream and of the connection. An owner that does
    not read holds one window of 4 MiB at most, and the other streams
    continue.
  - `tla/Http2Tunnel.tla`, its model checks, and a conformance test. The
    tests also use the HTTP/2 server of Node.js.
- The WPT server of the QuickJS runner has the WebSocket ports of
  `wptserve`: `ports[ws][0]`, and `ports[wss][0]` with TLS and a
  certificate for each host name of WPT. The runner makes the certificate
  one time for each run. The ports do the opening handshake, the frames,
  the closing handshake, and `permessage-deflate`, as `pywebsocket3` at
  the pinned commit. 26 handlers of `websockets/handlers/*_wsh.py` are in
  Elixir.
- The WPT files of `websockets/` run in QuickJS: the `.any.js` files,
  `constructor/`, `interfaces/`, and `stream/tentative/`, in the variants
  `?default` and `?wss`. 308 of 427 tests pass (a test counts one time for
  each variant). The runner gives the variant of a file to its page as the
  query of the URL, and each variant has its own list of failures. The
  variants `?wpt_flags=h2` and `?wpt_flags=websocket-h3` do not run: the
  WPT server has no HTTP/2 port and no HTTP/3 port.
- The QuickJS runner of WPT reads `META: pac`. QuickJS runs the proxy
  auto-config (PAC) file of the test for each host name of WPT. For the
  time of the run, the setting `:proxy` sends the `http:` and `ws:` URLs of
  the hosts that do not get "DIRECT" to the server of the run. The server
  is a proxy, as `wptserve` is: it serves a request in the absolute form,
  and it answers `CONNECT` with the status 200. The server has the handler
  `websockets/resources/accept-handshake.py`. The test "Basic check" of
  `websockets/Create-blocked-port.any.js` passes. In the runner, the constructor of a socket whose process stopped before the call
  returned no longer throws `ArgumentError`.
- The QuickJS runner of WPT is the event loop of the global object of its
  run. Each event of a `Web.WebSocket` or a `Web.EventSource` is a
  JavaScript task after the script and its microtasks, as in a browser:
  the listeners that the script adds after the constructor get the events
  of a fetch that fails at once. 89 more WPT tests pass: the 83 tests of
  the bad ports in `websockets/Create-blocked-port.any.js`, 4 tests of
  `EventSource`, and `close-connecting-async.any.js` in its two variants.
  A plain Elixir caller has no event loop: its socket fires each event at
  once, as before. `tla/EventLoop.tla` specifies the tasks, with a model
  check and a conformance test.
- The QuickJS runner of WPT has `structuredClone()`, `MessageChannel`,
  `MessagePort`, `MessageEvent`, and `BroadcastChannel`. A value that a
  Standard serializes goes to the library as its parts, and the library
  makes each clone: a transfer detaches the JavaScript buffer. For a
  `.window.js` file, the global object is a window with `postMessage()` of
  the HTML Standard. The event `message` of a port, of a channel, or of the
  window comes to JavaScript as a task. The WPT files of `webmessaging/`,
  `html/infrastructure/safe-passing-of-structured-data/`, and
  `html/webappapis/structured-clone/` run: 472 of 555 tests pass. The
  15 tests of other suites that needed `MessageChannel` or
  `structuredClone()` pass.

- `Web.Navigator`: `user_agent/0` gives `navigator.userAgent`, the same
  value as the default header `User-Agent` of `Web.fetch/2`. `locks/0`
  gives the lock manager.
- The setting `config :web, user_agent: "MyApp/1.0"` gives the default
  `User-Agent` value of `Web.fetch/2`, of the opening handshake of a
  WebSocket, and of `navigator.userAgent`. The application reads the
  setting at its start. A value that does not follow the grammar of the
  header `User-Agent` (RFC 9110, section 10.1.5) stops the start with an
  `ArgumentError`, because the Minimum Common API of WinterTC requires that
  grammar.
- The Web Locks API: `Web.LockManager.request/2,3` with the options
  `:mode` (`"exclusive"` or `"shared"`), `:if_available`, `:steal`, and
  `:signal`, `Web.LockManager.query/0`, and `Web.Lock`. All the processes
  of the node share one lock manager. A process, or the event loop of a
  host, is a client. The callback runs in a new process, with the
  `Web.AsyncContext` values and the group leader of the caller, and the
  lock is held until the result of the callback settles. A request that
  waits has no process, and a request costs two messages. When a client
  stops, its requests that wait go away and its locks are released. When
  the process of a callback stops, its lock is released. The errors are
  those of the Standard. `tla/WebLocks.tla` specifies the lock manager,
  with a model check and a conformance test.
- `Web.report_error/2`: the steps "report an exception" of the HTML
  Standard, with `Web.ErrorEvent` and `Web.PromiseRejectionEvent`. The
  optional second argument is the stacktrace of the exception, because an
  exception of Elixir has no stack: the report then has the place of the
  error, and not the place of the call. A listener, a `PerformanceObserver`
  callback, a task of an event loop, and a timer callback that raise are
  reported in the same way. A process is a global object, not an `EventTarget`: as the WinterTC Minimum Common API
  permits, the report goes to `Logger` at the level `:error`, with the
  event in the metadata `:event` and the metadata `:crash_reason`. The
  library has no `on*` global property. A host with its own global object
  gets the event `error` before the call returns.
- Reports of the rejected promises that no code handled. A promise is
  handled when a process awaits it, or when a chained promise takes its
  outcome. A rejected promise that no code handled is reported when its
  process stops: at the stop of its owner, or at the end of the linger
  time. Until then, code can handle it, thus the library has no event
  `rejectionhandled`. The report goes to `Logger` at the level `:error`,
  with a `Web.PromiseRejectionEvent` in the metadata `:event`. A host gets
  the event `unhandledrejection` in a task. A promise of
  `Web.Promise.reject/1` is data, and has no report. The library marks its
  own promises as handled where the Standards do, for example the closed
  promise of a reader. A promise that the program handles gets no new
  message and no new process. `tla/Promise.tla` specifies the reports.
- `Web.set_timeout/3`, `Web.set_interval/3`, `Web.clear_timeout/1`, and
  `Web.clear_interval/1`: the timers of the HTML Standard, as thin
  wrappers of the timers of Erlang. The handle is an opaque term. The
  callback runs in a new short process, in the `Web.AsyncContext` snapshot
  of the call, for the same global object as the caller. Two callbacks of
  one interval never run at the same time, and the timers of a caller that
  stopped do not fire. An exception of a callback is reported as with
  `Web.report_error/1`. With the event loop of a host, the callback is a
  task of the event loop. A timeout of less than 4 ms at a timer nesting
  level of more than 5 is 4 ms. `tla/Timers.tla` specifies the timers.
- The base64 and the hex of ECMAScript 2026 for `Web.Uint8Array`:
  `to_base64/2` (`:alphabet`, `:omit_padding`), `to_hex/1`,
  `from_base64/2` (`:alphabet`, `:last_chunk_handling`), `from_hex/1`,
  `set_from_base64/3`, and `set_from_hex/2`. The `set_from_*` functions
  return `{%{read: read, written: written}, view}`, as
  `Web.TextEncoder.encode_into/3`.
- The resizable buffers of ECMAScript 2024: `Web.ArrayBuffer.new/2` with
  `:max_byte_length`, `resizable?/1`, `max_byte_length/1`, `resize/2`, and
  `transfer_to_fixed_length/2`. `transfer/2` keeps the resizable state.
  All the copies of a buffer on the node see the length of the last
  resize. A `Web.Uint8Array` of a resizable buffer with no length tracks
  the length of the buffer, and a view out of bounds has the length 0.
  `Web.structured_clone/2` clones and transfers a resizable buffer as a
  resizable buffer with the same maximum length.
- Transferable streams: a `Web.ReadableStream`, a `Web.WritableStream`, or
  a `Web.TransformStream` in the transfer list of `Web.structured_clone/2`
  or of `Web.MessagePort.post_message/3` moves, as the Streams Standard
  specifies. The clone has a new stream, and the stream of the list is
  locked. The chunks and the reasons go through the structured clone. The
  new stream belongs to the process that gets it, and sends its requests
  to the original stream: one process for each stream, with no message
  port and no pipe. When a stream of the list cannot move, no value of the
  list changes. `tla/StreamTransfer.tla` specifies the transfer, with a
  model check and a conformance test.
- The QuickJS runner of WPT has `navigator` with `userAgent` and `locks`,
  `reportError()`, a global object that is an `EventTarget`, a secure
  context for a file with `.https.` in its path, and resizable buffers and
  streams in the structured data. In the files of
  `html/webappapis/timers/`, `setTimeout()` and `setInterval()` are the
  timers of the library. The files of `web-locks/`, of
  `html/webappapis/timers/`, `navigator.any.js`, `reporterror.any.js`, and
  the files of `streams/transferable/` run, with copies of its four
  `.html` tests in `test/wpt/quickjs/local/`. With the event loop of the
  runner, the abort of `Web.AbortSignal.timeout/1` is a task: the tests of
  `AbortSignal.timeout()` give the same result in each run.
- The Web Cryptography API: `Web.Crypto` (`get_random_values/1`,
  `random_uuid/1`, and `subtle/0`), `Web.SubtleCrypto` (`encrypt/3`,
  `decrypt/3`, `sign/3`, `verify/4`, `digest/2`, `generate_key/3`,
  `derive_key/5`, `derive_bits/2,3`, `import_key/5`, `export_key/2`,
  `wrap_key/4`, and `unwrap_key/7`), and `Web.CryptoKey`. The algorithms
  are RSASSA-PKCS1-v1_5, RSA-PSS, RSA-OAEP, ECDSA, ECDH (P-256, P-384, and
  P-521), Ed25519, X25519, AES-CTR, AES-CBC, AES-GCM, AES-KW, HMAC, HKDF,
  PBKDF2, and SHA, and of the Modern Algorithms: Ed448, X448,
  ChaCha20-Poly1305, SHA-3, and the formats `"raw-public"` and
  `"raw-secret"`. The operations run in the calling process with `:crypto`
  and `:public_key` of Erlang/OTP, and return settled promises. A
  resizable buffer is refused, as WebIDL specifies with no
  `[AllowResizable]`.
- `Web.SubtleCrypto.get_public_key/2`, `getPublicKey()` of the Modern
  Algorithms in the Web Cryptography API: the public key of a private key
  of RSA, ECDSA, ECDH, Ed25519, Ed448, X25519, and X448, with
  `extractable` true.
- `Web.SubtleCrypto.supports/2,3`, the static method
  `SubtleCrypto.supports()`: `true` when the library can do an operation
  with an algorithm and its parameters. It returns a boolean, and it does
  the checks of the parameters that need no key and no data. It gives
  `false` for an algorithm that the library does not have.
- `Web.QuotaExceededError`, the interface `QuotaExceededError` of Web IDL:
  a `DOMException` with the code 22 and the fields `quota` and
  `requested`. A structured clone keeps the fields. `use Web` aliases it.
  `Web.Crypto.get_random_values/1` raises it for a view of more than 65536
  bytes, with `quota` and `requested` `nil`, as the Standard specifies.
- ML-KEM-512, ML-KEM-768, and ML-KEM-1024 of the Modern Algorithms in the
  Web Cryptography API, with `Web.SubtleCrypto.encapsulate_key/5`,
  `encapsulate_bits/2`, `decapsulate_key/6`, and `decapsulate_bits/3`, and
  ML-DSA-44, ML-DSA-65, and ML-DSA-87 for `sign/3` and `verify/4`. The key
  formats are `"raw-public"`, `"spki"`, and `"jwk"` (the key type `"AKP"`,
  with the members `:pub` and `:priv`), and for ML-DSA also `"raw-seed"`
  and `"pkcs8"`. `get_public_key/2` and `supports/3` accept them.
  `:crypto` has these algorithms only with OpenSSL 3.5 or later: the
  application reads `:crypto.supports/1` when it starts. On an older
  OpenSSL, their names give a `NotSupportedError`, and `supports/3` gives
  `false`. The limits of `:crypto` are limits of the library: the import of
  a private key of ML-KEM is a `NotSupportedError`, and the export of an
  ML-KEM private key that the library generated is an `OperationError`.
- ML-DSA uses the two functions of Crypto 5.11 (Erlang/OTP 29.2) where the
  node has them: the application probes for them when it starts (less than
  1 ms). Then `generate_key/3` makes the key pair from a random seed of 32
  bytes, thus the export of a generated private key works as `"raw-seed"`,
  `"pkcs8"`, and `"jwk"`. The import of a private key that has only the
  seed makes its public key, thus `get_public_key/2` and the export as
  `"jwk"` work. `sign/3` and `verify/4` take a `context` of 1 to 255 bytes,
  and `supports/3` gives `true` for it. With Crypto 5.10 and earlier, the
  export of a generated private key and the public key of a seed are an
  `OperationError`, and a `context` that is not empty is a
  `NotSupportedError`. The import of a JSON Web Key, and of a PKCS #8 key
  with the seed and the expanded key, checks that the parts match: with
  Crypto 5.11, the library compares them with the keys of the seed. `sign/3`
  signs with the expanded private key when the key has it: this takes less
  time than with the seed.
- The QuickJS runner of WPT runs the 137 files of `WebCryptoAPI/` in 12
  modules: 31141 of 35487 tests pass with Erlang/OTP 29.2 (with OpenSSL
  3.5.10, and in BEAM.com with OpenSSL 4.0.4), and 31075 with Crypto 5.9
  and 5.10. With an older OpenSSL, the files of ML-KEM and ML-DSA
  do not run. The bytes of a buffer go between QuickJS and the bridge as
  base64 text, and one process of the node makes the lists of processes
  for the rest checks of all the runs: the full test run takes half the
  time that it took with the files of the Web Cryptography API before
  these changes.
- `Web.ReadableStream.from/1` takes a `Web.ReadableStreamAsyncIterator`,
  as an async iterable of the Streams Standard. Before, it raised
  `Web.TypeError`.
- `Web.Uint8Array.new/3` takes each form of the constructor of ECMAScript:
  no argument, a length, a view, and an enumerable of numbers, for example
  `Web.Crypto.get_random_values(Web.Uint8Array.new(12))`. Before, it took
  only a `Web.ArrayBuffer`.
- The URI functions of ECMAScript: `Web.encode_uri_component/1`,
  `Web.decode_uri_component/1`, `Web.encode_uri/1`, and `Web.decode_uri/1`,
  and the exception `Web.URIError`.
- `Web.Headers` and `Web.URLSearchParams` are `Collectable`, as
  `Web.FormData`: `Enum.into/2` and `for` with `:into` append each pair.
- `Web.Headers.new/1` takes each enumerable of pairs, and a pair can be a
  list of two items, as the constructor of the Fetch Standard, for example
  `Web.Headers.new(form)`. Before, it took no `[name, value]` list, thus no
  `Web.FormData`, and no enumerable that is a function.
- The options `:only` and `:except` of `use Web` select its aliases and its
  imports. For example, `use Web, except: [File]` keeps the `File` of
  Elixir.
- The format `"zstd"` of `Web.CompressionStream` and
  `Web.DecompressionStream`, with the module `:zstd` of Erlang/OTP. It is a
  proposal for the Compression Standard (issue 54). The decompression takes
  a window of 128 MiB at most, as the program `zstd`.
- The option `:level` of `Web.CompressionStream.new/2`: 0 to 9 for `"gzip"`,
  `"deflate"`, and `"deflate-raw"`, 1 to 22 for `"zstd"`, and 0 to 11 for
  `"brotli"`. It is a proposal for the Compression Standard (issue 22).
- `Web.CacheStorage` and `Web.Cache`, as `caches` and `Cache` of the Service
  Workers Standard: `open/1`, `has/1`, `delete/1`, `keys/0`, and `match/2` of
  the storage, and `match/3`, `match_all/3`, `add/2`, `add_all/2`, `put/3`,
  `delete/3`, and `keys/3` of a cache. The caches are in the memory of the
  node, and all its processes share them. A match of a URL reads a table and
  sends no message. Each write is atomic. The setting `:cache_quota` limits the
  size of all the caches: 64 MiB by default. `Web.fetch/2` does not use a
  cache, and `Cache-Control` has no effect, as the Standard specifies.
  `tla/CacheStore.tla` and `tla/CacheLifetime.tla` are the design. 142 of 151
  WPT tests of `service-workers/cache-storage/` pass.
- The option `:version` of `Web.Crypto.random_uuid/1`:
  `random_uuid(version: 7)` gives a UUID of version 7 (RFC 9562), whose first
  48 bits are the time. Each value of a node is larger than all the values
  before it, also in the same millisecond (section 6.2 of the RFC, method
  3). It is a proposal for the Web Cryptography API (issue 561), which has
  the name `randomUUIDv7()` at this time. `tla/UUIDTime.tla` is the design.

### Changed

- **Breaking:** an error of Erlang in a promise, in the callback of
  `Web.Governor.with/2`, or in the callback of `Web.LockManager.request/3`
  rejects the promise with the exception that `rescue` gives, as the callbacks
  of a stream do. For example, a `Map.fetch!/2` that fails gives a `KeyError`.
  The reason was `{:badkey, key}` before. The two errors of a
  `Web.SuppressedError`, and the cause of a `Web.fetch/2` whose service worker
  fails, are also these exceptions. A `throw` or an `exit` gives its value, as
  before.
- A read of the body of a request in a handler rejects with a
  `Web.TypeError` that names `Plug.Parsers`, when a plug before `Web` read
  the body. Before, the handler got an empty body: `Web.Request.json/1`
  told only that the text is not JSON.
- The package needs no other package at run time. The tables of the host
  names that are not ASCII are in the library, with the data of Unicode
  18.0.0: 57 KB in the place of the 750 KB of the package `idna`. The
  results are the same for each code point.
- `castore` is an optional dependency, as `plug` is. `Web.fetch/2` and
  `Web.connect/2` use the CA certificates of the system. On a system that
  has none, add the package `castore` to your application, or name a file
  in the setting `:tls_options`: with no certificates, the connection
  fails, and the message of the error tells this.
- The message of a network error tells a setting that is not correct, for
  example a value of `:tls_options` that is not a keyword list. Before, only
  the field `cause` had it.
- The message of a network error of `Web.fetch/2` and of `Web.connect/2`
  tells the failure, for example "fetch failed: the host refused the
  connection", or "fetch failed: the certificate of the server is not
  from a trusted certificate authority". Before, the message was only
  "fetch failed" (as in undici) or "SocketError: connection failed", and
  only the field `cause` had the reason. The field `cause` does not
  change.
- A promise keeps the stacktrace of an exception in its executor, or in a
  callback of `then/3`, `catch/2`, `finally/2`, or `try/2`. A rejection
  that passes through a chained promise, a resolve with the promise,
  `all/1`, or `race/1` keeps it also. `Web.await/1` exits with the same
  reason, and with the stacktrace of the exception and then the
  stacktrace of the await: the report of a crash tells the place of the
  exception. The report of a rejection that no code handled has the
  stacktrace also.
- The message of an error of a `Web.URLPattern` tells the component, the
  group, the character of the error, and the reason, for example
  `The regular expression "[^/]+" of the group "id" in the pathname
  pattern "/books/:id([^/]+)" is not valid at character 3: a "/" in a
  class needs a "\" before it.` Before, the message was only "The
  regular expression is not valid." or "The pattern string is not
  valid.". The message of a fixed text that is not valid tells the text.
- A `Web.URLPattern` can be a module attribute, and a value that a macro
  puts in code. The compiled regular expressions of Erlang/OTP 28 and
  later have a reference, which code cannot keep: the code makes the
  pattern again from the pattern string of each component, one time, and
  keeps it in `:persistent_term`. `Web.URLPattern.new/2` also works when
  the application does not run, as at the compile time of a module.
- A component `*` of a `Web.URLPattern` has no regular expression: it
  matches each input. Most components of most patterns are `*`. A new
  pattern with a `pathname` only costs 33 microseconds (before: 178), and a
  pattern of the cache 1.7 microseconds (before: 10). The process of the
  cache does not copy a pattern when a read uses it.
- `Web.TextDecoder` decodes the single-byte encodings and UTF-16 7 to 40
  times faster: 1 MiB of German text in windows-1252 takes 5 ms (before:
  147 ms), and in UTF-16 6 to 10 ms (before: 270 to 340 ms). The decoder
  uses only integers that are small in a VM with 32 bits, for example in
  WebAssembly: Russian text in KOI8-R takes 0.6 of the time of an integer
  with 56 bits there.
- A reader that holds the lock of an ended stream keeps the stream until
  that reader gets the end: `done`, or the error. Before, the stream
  stopped after the linger time also with a lock, and a slow reader, such
  as the plug `Web` with a slow client, got an error and not the end. A
  cancel is an end for the reader that cancelled. `tla/StreamLifetime.tla`
  has the rule.
- `Web.ReadableStream.from/1` with an enumerable makes no process until a
  read needs one. An enumeration of the stream (`Enum`), and a body
  function such as `Web.Response.text/1`, run the enumerable in the
  process of the read: each chunk costs no message. The stream is locked
  during that read, and closed after it. A halt stops the enumerable, and
  a failure of the enumerable is the error of the stream, as before. Each
  other read, such as `get_reader/2`, a pipe, or `tee/1`, starts the
  stream process, which runs the enumerable. Thus the code of the
  enumerable must not use `self()`. A process that stops during its
  enumeration leaves the stream locked. `tla/LazyStream.tla` has the
  enumeration.
- `Web.ReadableStream.pipe_through/3` starts no process for a source that
  has its chunks in memory: a body of bytes, or `ReadableStream.from/1` with
  a list. The process of the transform takes the chunks, and writes them
  itself. Before, the source, its enumerable, and the pipe had a process
  each. The gzip compression of a small body needs approximately 0.15 ms,
  and needed 0.35 ms. `tla/MemoryPipe.tla` is the design.
- A pipe starts and ends with fewer calls to its two streams: it sends its
  first requests together, and the streams examine their states.
- `Web.CompressionStream` gives the output of one chunk as one chunk, and
  not in pieces of 8 KB. The Compression Standard permits one or more
  pieces. Each piece did cost a read.
- The callbacks `c:Web.Stream.write/3` and `c:Web.Stream.flush/2` of a
  `:producer_consumer` can give one chunk for the readable side with their
  result: `{:ok, state, output}`.
- The QuickJS runner of WPT converts the WebIDL type
  `async_sequence<T>`, the argument of `ReadableStream.from()`. It calls
  the functions of a test with the `Reflect.apply` that it saves when it
  loads, and the size functions of the queuing strategies have the form of
  built-in functions. A raised error is the same JavaScript object as the
  same error in a promise. A callback with a promise type, and the
  function `start` of a stream, give their results to the library in a
  microtask, as WebIDL and the Streams Standard react to "a promise
  resolved with" the result. A stream dictionary with no `start`,
  `write`, `close`, `abort`, `flush`, or `cancel` gets a function that
  returns `undefined`. 1188 of 1226 stream tests pass (93 more).
- The QuickJS runner of WPT gives the global `crypto` to the files of
  compression, as a browser gives it to each global object:
  `compression-with-detach.any.js` makes its input with
  `crypto.getRandomValues()`.

- **Breaking:** `use Web` imports `report_error/1,2`, `set_timeout/1,2,3`,
  `set_interval/1,2,3`, `clear_timeout/1`, and `clear_interval/1`, and
  aliases `Web.ErrorEvent`, `Web.PromiseRejectionEvent`, `Web.Navigator`,
  `Web.LockManager`, `Web.Lock`, `Web.Crypto`, `Web.SubtleCrypto`, and
  `Web.CryptoKey`. A module that has a local function with one of these
  names does not compile: rename the local function. An alias hides a
  module of the application with the same short name, such as `Crypto`:
  use its full name, such as `Elixir.Crypto`.
- **Breaking:** an application can see new `:error` log lines for the
  rejected promises that no code handled.
- **Breaking:** `Web.structured_clone/2`, a message of a port or a
  channel, the detail of a mark or a measure, and a chunk of a tee with a
  clone raise `DataCloneError` for a struct of an interface that the HTML
  Standard does not make serializable: `Web.Headers`, `Web.FormData`,
  `Web.TextDecoder`, `Web.TextEncoder`, `Web.URL`, `Web.URLPattern`,
  `Web.URLSearchParams`, `Web.Performance` and its entries, and
  `Web.PerformanceObserverEntryList`. Before, the clone copied their data.
- **Breaking:** the default setting `proxy: :system` reads `http_proxy`,
  `https_proxy`, `all_proxy`, and `no_proxy`. An application that has
  these variables in its environment now sends its connections through
  that proxy. Hosts of the machine (localhost, 127.0.0.0/8, ::1) stay
  direct. To keep the old behavior, set `config :web, proxy: nil`.
- **Breaking:** a response with the status 407 is a network error with
  the cause `{:proxy, {:status, 407}}`, as the Fetch Standard specifies
  for a fetch that cannot ask a user for the credentials of a proxy.
  Before, it was a response. The connection of the response closes.
- `Web.PerformanceResourceTiming`: `initiator_type` is `"other"` for a
  fetch of a `Web.EventSource`, as the Resource Timing Standard specifies.
  It stays `"fetch"` for each other fetch.
- A request of `Web.fetch/2` with no header `User-Agent` gets the default
  value of the library, for HTTP/1.1 and HTTP/2: the name and the version
  of the package, with the versions of Elixir and Erlang/OTP in a comment,
  for example `web/0.5.0 (Elixir 1.20.5; OTP 29)`. The value was
  `mint/<version>`.
- A TLS connection of `Web.fetch/2` offers the default cipher suites of
  Erlang/OTP, which have only AEAD ciphers. Before, it offered each suite
  of TLS 1.3 and TLS 1.2 that Erlang/OTP has, also suites with a CBC
  cipher. For a server that has only such a suite, give the option
  `:ciphers` in `config :web, tls_options: [...]`.
- A TLS connection that can use HTTP/2 (the ALPN protocols have `h2`) does
  not offer the cipher suites that RFC 9113 prohibits for HTTP/2 (section
  9.2.2 and Appendix A). The default suites of Erlang/OTP have four such
  suites: the suites with the key exchanges ECDH_ECDSA and ECDH_RSA, which
  are not ephemeral. A server can refuse an HTTP/2 connection that has
  one, with the error INADEQUATE_SECURITY. This is for `Web.fetch/2` with
  the default protocols or with `http_protocols: [:http2]`, and for
  `Web.connect/2` with `alpn: ["h2"]`. A connection with only HTTP/1.1
  (`http_protocols: [:http1]`) offers each default suite. An option
  `:ciphers` of the setting `tls_options` stays as it is.
- The close of a TLS connection sends the close alert and then closes: it
  does not wait for the close alert of the peer. `:ssl.close/1` only waits
  5 seconds for a peer that does not answer the close. For example, the
  HTTP/2 server of Node.js does not answer after its GOAWAY frame: the end
  of that response body came 5 seconds late on a connection of the pool.
  The close leaves no message of the socket for its owner. This is for
  `Web.fetch/2` and for a socket of `Web.connect/2`.
- **Breaking:** the field `cause` of the `Web.TypeError` of a
  `Web.fetch/2` that fails on the network has a new form. An error of the
  socket is the reason of Erlang/OTP, as `Web.connect/2` gives it: for
  example `:econnrefused`, `:nxdomain`, `:timeout`, `:closed`, or
  `{:tls_alert, {alert, text}}`. Before, it was
  `%Mint.TransportError{reason: reason}`. An error of the HTTP protocol is
  `{:http1, reason}` or `{:http2, reason}`. Before, it was
  `%Mint.HTTPError{reason: reason}`. The cause is not an exception now:
  `Exception.message/1` does not apply to it.
- The HTTP client of `Web.fetch/2` has its own connection of HTTP/1.1 (RFC
  9112: a request encoder and a response parser) and of HTTP/2 (RFC 9113:
  a frame codec and a connection, with the header compression of RFC
  7541). The library also opens the socket itself, with the TCP and TLS
  client of the next entry, and selects the protocol with ALPN. The speed
  of a small `fetch` with HTTP/1.1 does not change. With HTTP/2, a small
  `fetch` takes approximately 215 µs (before: approximately 260 µs). With
  HTTP/1.1, a head of a response above 256 KiB gives the cause
  `{:http1, {:response_line_too_long, 262144}}` or
  `{:http1, {:max_header_list_size_exceeded, 262144}}`, and two
  `content-length` values that are not the same give
  `{:http1, {:invalid_content_length_header, value}}` (the same values are
  one value, as RFC 9112 permits).
- An HTTP/2 connection of `Web.fetch/2` follows RFC 9113 in these parts:
  - Each connection tells the server that it permits no server push
    (SETTINGS_ENABLE_PUSH 0). Before, only the shared connection of
    `http_protocols: [:http2]` did.
  - The header fields `authorization`, `proxy-authorization`, and `cookie`
    go in the "never indexed" form of HPACK (RFC 7541, section 7.1.3).
  - The connection-specific header fields of a request (`connection`,
    `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`, and
    `te` with a value that is not `trailers`) do not go, and `host` becomes
    the pseudo-header field `:authority`.
  - A response whose field name is not a token is an error of its request.
  - A RST_STREAM frame with the code NO_ERROR after the response head is
    the end of the response, as in a browser. Servers on nghttp2 can send
    it and no END_STREAM flag. A body that is shorter than its
    `content-length` stays an error.
  - The connection tells the server that it uses no priority signal of
    RFC 7540 (SETTINGS_NO_RFC7540_PRIORITIES 1; RFC 9113, section 5.3.2,
    and RFC 9218, section 2.1). A value of the server for this setting
    that is not 0 or 1 is a connection error of type PROTOCOL_ERROR. A
    PRIORITY_UPDATE frame of a server is a connection error of type
    PROTOCOL_ERROR also (RFC 9218, section 7.1): only a client sends that
    frame.
  - **Breaking** for a server that does not obey RFC 9113: a server must
    acknowledge the SETTINGS frame of the client in the connect time limit
    (the setting `:connect_timeout`; `:infinity` gives no limit). The
    first message of the server after the limit with no acknowledgement
    closes the connection with the error SETTINGS_TIMEOUT (section 6.5.3),
    and the fetch rejects with the cause
    `{:http2, {:settings_timeout, text}}`. The connection has no timer for
    this: it examines the limit when a message of the server comes.
  - Each request body of a known length has the header `content-length`,
    also a body that is larger than a window of flow control and goes in
    parts. A `content-length` of the caller stays, and the request has one
    such field at most. A body from a stream has no `content-length`.
  - With `config :web, http_protocols: [:http2]`, the window of a stream
    goes back to the server only for the bytes that a reader took, in
    steps of 2 MiB or more. A request with a slow reader holds one window
    of the stream (4 MiB) at most, and the 64 KiB of the decoded body. A
    stream of the body gets each piece that the request has at a pull,
    thus a stream reader that stops can keep one more window in the
    stream.
    Before, the data of the response collected in the process of the
    request with no limit: with a body of 64 MiB and a reader that did not
    read, the process held 67,108,864 bytes, and it holds 4,194,304 bytes
    now. The window of the connection goes back when the data comes, thus
    a slow reader does not stop the other requests of the connection. A
    response that is smaller than 2 MiB sends no message for this. The
    receive timeout (`config :web, receive_timeout: ms`) does not apply
    while the server waits for the reader of the body, as on a connection
    of the pool.
  - A server that sends more DATA than the window of a stream gets a
    stream error (RST_STREAM with FLOW_CONTROL_ERROR, section 6.9.1), and
    the body of the response rejects with the cause
    `{:http2, {:flow_control_error, text}}`. A server that sends more DATA
    than the window of the connection gets a connection error (GOAWAY
    with FLOW_CONTROL_ERROR). Before, the client accepted the data.
- `Web.connect/2` and `fetch` of an `http:` or `https:` URL open their
  connections with one internal TCP and TLS client. It is the client of
  `Web.connect/2`: the HTTP client is an HTTP codec on its sockets, with
  no stream and no process between. The two functions have the same
  look-up of a name, the same time limit (the
  setting `:connect_timeout` is for the look-ups, the connects, and the
  TLS handshake), and the same socket options. When no time stays for a
  connect, the client starts no connect, and the result is the timeout
  error. `Web.connect/2` and `fetch`
  have one set of TLS options and one set of checks of the certificate:
  the trust store, a chain of 4 certificates at most, the function for a
  partial chain (a root that another root signed), and the default
  versions (TLS 1.3 and TLS 1.2) and cipher suites of Erlang/OTP.
- The options `:sni` and `:alpn` of `Web.connect/2` come before the
  setting `:tls_options`. Before, the setting came first. The setting
  cannot change the mode of a socket (`packet`, `mode`, and `active`).
- A TLS handshake has no server name (SNI) for a host that is an IP
  address (RFC 6066, section 3). The certificate must have the address in
  an entry `iPAddress`. Before, the text of the address was the server
  name.
- Each socket of the library has a buffer of 64 KiB and the option
  `nodelay` of TCP: it sends each write at once. Before, only the sockets
  of `Web.connect/2` with no TLS and of `tcp:` had the buffer, and no
  socket had `nodelay`. To get the algorithm of Nagle again for TLS
  connections, put `nodelay: false` in the setting `:tls_options`.
- The setting `:tls_options` does not take the options `inet4` and `inet6`
  of Mint. The client connects to the IPv4 addresses of a name, and then
  to its IPv6 addresses.
- **Breaking:** `Web.fetch/2` blocks the bad ports of the Fetch Standard
  ("port blocking", step 7 of "main fetch"): a request to an `http:` or
  `https:` URL with a bad port, for example 25 or 6667, rejects with
  `Web.TypeError` (cause `:bad_port`) and makes no connection. Before, the
  library connected to each port. The check is also for the URL of each
  redirect. Node.js does the same. To speak to a service on such a port,
  use `Web.connect/2`: a custom dispatcher does not get the check.
- `Web.fetch/2` sends the headers of the cache mode, as the steps
  "HTTP-network-or-cache fetch" of the Fetch Standard specify before the
  step for no HTTP cache: `"no-store"` and `"reload"` add
  `Pragma: no-cache` and `Cache-Control: no-cache`, `"no-cache"` adds
  `Cache-Control: max-age=0`, and `"default"` with a conditional header,
  such as `If-None-Match`, acts as `"no-store"`. A header that the caller
  gives stays.
- The HTTP client looks up the addresses of a host itself
  (`:inet.getaddrs/3`) and connects to each address in turn, as
  `:gen_tcp` does, thus the entry has the time of the look-up. The errors
  are the same as before. With the transport options `:ip`, `:ifaddr`,
  `:tcp_module`, or `:inet_backend`, or with a different TCP module or
  backend of `:kernel`, `:gen_tcp` looks up the addresses. The
  connect timeout is for the look-up and the connect together: the TLS
  handshake gets the time that is left, not a full timeout.
- A fetch starts no process for its entry, and the end of a body waits
  for no message. The resource timing buffer of a global object is an ETS
  table that the global object owns: it makes it at its first fetch, and
  the table goes away with it. The process of the request writes the
  entry to the table before the reader gets the end of the body. The
  global object starts a server only for an observer, a listener, or the
  handler `onresourcetimingbufferfull`; the observers get an entry when
  that server gets it. The callback process of a global object starts
  with its first observer or its first task. With no server, or with no
  listener and no task, an entry of a full buffer goes away at once, with
  no task. The entry adds approximately 5 % to 14 % to the time of a small
  `fetch` from a server on the same machine.
- The streams follow more steps of the Streams Standard. In the WPT runner,
  1030 of 1157 stream tests pass, where 737 passed:
  - A byte stream transfers the buffer of a chunk, of a view that a BYOB
    read gives, and of a new view of a response. `respond/2` and
    `respond_with_new_view/2` raise `Web.TypeError` or `Web.RangeError` as
    the Standard specifies. A close with bytes in the queue waits until a
    read takes them. `autoAllocateChunkSize` and the tee of a byte stream
    follow the Standard.
  - A stream does not pull before `start` is complete, and pulls one time
    for each need. The `closed` promise of a reader is the same promise at
    each read. A cancel does not release the lock of the reader. A cancel
    of an errored stream rejects with its error.
  - A `WritableStream` has the state "erroring": an abort or an error waits
    for the write or the close that runs. A `write` fulfils when the sink
    calls `controller.error/2` and returns normally. All the callers of an
    abort get the same result.
  - A pipe propagates a close and an error forward and backward, also while
    a read or a write waits, and rejects with the reason of its signal. A
    pipe reads one chunk each time the destination is ready.
  - `Web.CountQueuingStrategy.new/1` and `Web.ByteLengthQueuingStrategy.new/1`
    keep the value: the stream checks it. They raise `Web.TypeError` for a
    value that is not a number. They raised `Web.RangeError` for a value
    below zero.
  - `Web.TextEncoderStream` converts a chunk that is not a string with
    `String.Chars`. `Web.TextDecoderStream` refuses `nil`. A detached
    buffer gives no bytes to `Web.TextDecoder.decode/3`.
- **Breaking:** `Web.URL.new/2` and the setter `Web.URL.href/2` raise
  `Web.TypeError` for a URL that is not valid, as the URL Standard
  specifies. They raised `ArgumentError`. Change a `rescue ArgumentError`
  for a URL to `rescue Web.TypeError`. `Web.Request.new/2`,
  `Web.Response.redirect/2`, and `Web.fetch/2` keep their messages.
- `Web.URL.search/1` and `Web.URL.hash/1` give `""` for an empty query and
  for an empty fragment, as the URL Standard specifies. They gave `"?"` and
  `"#"`. `Web.URL.href/1` keeps the `"?"` and the `"#"`. A request for
  `http://a/?` still asks for `/?`.
- `Web.URLSearchParams` follows the `application/x-www-form-urlencoded`
  rules of the URL Standard:
  - the parser makes no pair for an empty part between two `&`, and a
    sequence of bytes that is not valid UTF-8 becomes U+FFFD;
  - the serializer keeps `*`, `-`, `.`, `_`, and the ASCII letters and
    digits, and encodes `~` as `%7E`;
  - `sort/1` compares the UTF-16 code units of the names, as JavaScript
    does, and keeps the sequence of the pairs with the same name;
  - `new/1` accepts a pair as a list of two items, and raises
    `Web.TypeError` for an item that does not have two items.
- **Breaking:** `Web.URLPattern` follows the algorithms of the URL Pattern
  Standard: the tokenizer, the pattern parser, the constructor string
  parser, the steps "process a URLPatternInit", and the encoding callbacks.
  All the 373 URLPattern tests of WPT pass, where 252 passed.
  - A pattern that is not valid raises `Web.TypeError`. It raised
    `ArgumentError`. This includes a relative pattern string with no base
    URL, and a base URL as a separate argument of a map input.
  - The base URL gives each component that is less specific than the
    components of the input, and an empty base URL raises `Web.TypeError`.
  - The pattern string of a component is the canonical text of the
    Standard. For example, `/foo/(.*)` gives `/foo/*`.
  - A regular expression of a pattern has the syntax of ECMAScript with the
    flag `v`, and the library refuses the syntax that ECMAScript refuses.
  - `exec/3` gives `:inputs`, and a group that does not take part in the
    match is `nil`. An input that the URL parser refuses gives `nil`.
  - In `"https://user:pw@host"`, `:pw` is a named group of the username,
    as in the Standard. Write `user\:pw` for a password.
  - A map input gives its base URL in the key `:base_url`.
- **Breaking:** the body of a `Web.Request` and of a `Web.Response`
  follows the Fetch Standard. In the WPT runner, 521 of 697 fetch tests
  pass, where 457 passed.
  - A body function, such as `text/1`, takes the reader before it returns,
    and the lock stays: a later `get_reader/1` or `Enum` raises
    `Web.TypeError`.
  - `Web.Request.new/2` with a request as the input disturbs and locks the
    body of that request, also in `Web.fetch/2`. The option `body: nil`
    keeps the body of the input. A constructor that raises does not change
    the input.
  - A constructor refuses a stream that is disturbed or locked.
  - The headers of a response of `Web.fetch/2`, of `Web.Response.error/0`,
    and of `Web.Response.redirect/2` have the guard `"immutable"`:
    `Web.Headers.append/3`, `set/3`, and `delete/2` raise
    `Web.TypeError` for them. A new `Web.Headers`, `Web.Request`, or
    `Web.Response` from these headers has the guard `"none"`.
  - Each body that the library makes is a byte stream, and a `Web.Blob`
    body is one chunk. The clone of a body gives the second branch a
    structured clone of each chunk. A pipe disturbs the source at once.
- **Breaking:** `Web.File` follows the File API for its name. The field
  `name` is the name of the file, and the field `filename` is removed. The
  constructor is `Web.File.new(file_bits, file_name, options \\ [])`, as
  `new File(fileBits, fileName, options)`, with the options `:type` and
  `:last_modified`. Change `Web.File.new(parts, filename: name)` to
  `Web.File.new(parts, name)`. The name of a form field is the name of the
  entry of a `Web.FormData`, not a field of the file. A file part of a
  parsed form with no `Content-Type` has the type `text/plain`, as the
  steps of `formData()` specify.
- **Breaking:** `Web.AbortSignal.throw_if_aborted/1` gives the reason of
  the signal itself, as `throwIfAborted()` throws: it raises an exception, and
  it throws a value that is not an exception. It put such a value in an
  `AbortError` before.
- **Breaking:** two `Web.Event` structs of the same type are not equal: each
  one has its own flags.
- **Breaking:** a callback of a source, a sink, or a transformer has no
  time limit, as in the Streams Standard. A callback that returns a promise
  that stays pending keeps its read, write, close, or abort pending, and
  the stream stays in its state. Before, the stream failed with a
  `Web.TypeError` after 30 s. Use an `AbortSignal` (for example
  `AbortSignal.timeout/1`) in the callback, or a time limit of your own,
  to stop a callback that waits too long. A callback, and a pull that goes
  to the process of an enumerable, start no timer now: a read of
  `ReadableStream.from/1` costs approximately 1 µs less for each element.
  See `BENCHMARKS.md`.
- **Breaking:** the public API has only the names of the Web Standards and
  of TC39, also of the TC39 proposals. Each name has its Elixir form: snake
  case, a setter with the name of the attribute (`name/2`), and the suffix
  `?` only for a boolean attribute. `start_link/1`, `child_spec/1`, and the
  implementations of the Elixir protocols stay public. An extension point
  is internal. See `CONTRIBUTING.md`. The changes:
  - The bytes: `Web.Uint8Array.to_binary/1`, `Web.ArrayBuffer.data/1`, and
    `Web.ArrayBuffer.detach/1` are internal. Use `to_string/1`: the two
    structs implement `String.Chars`.
  - The streams:
    - `Web.ReadableStream.read/1` is removed, and `get_desired_size/1` and
      `release_lock/2` are internal. Read and release with a reader.
    - `Web.WritableStream.write/2`, `ready/1,2`, `desired_size/1`,
      `backpressure?/1`, `release_lock/1,2`, `close/2`, and `abort/3` are
      removed. Use a writer.
    - `Web.WritableStreamDefaultController.desired_size/1` and the
      `wait_for_capacity/1` of the controllers are removed.
    - The second argument of `Web.ReadableStream.new/2` and
      `Web.WritableStream.new/2` is the queuing strategy: a keyword list, a
      map, or a strategy struct. The options of the engine are internal. A
      source is a map with the members of `UnderlyingSource`. A pid, a
      function, or a tuple as a source goes to `start_link/1`.
    - `Web.TransformStream.new/3` takes `transformer`, `writable_strategy`,
      and `readable_strategy`, as the constructor of the Standard.
    - `Web.ReadableStream.from/1` takes only an enumerable, as
      `ReadableStream.from(asyncIterable)`. A binary, a `Web.Blob`, a
      `Web.ArrayBuffer`, a `Web.Uint8Array`, and `nil` give a
      `Web.TypeError`: for a stream of bytes, use the body of
      `Web.Response.new(binary)` or `Web.Blob.stream/1`. A
      `Web.URLSearchParams` gives its pairs, and a `Web.ReadableStream` gives
      a new stream that reads it.
    - `Web.CountQueuingStrategy.new/1` and `Web.ByteLengthQueuingStrategy.new/1`
      take the dictionary `QueuingStrategyInit`, for example
      `new(high_water_mark: 4)`. The field `size` holds the function of the
      Standard: `strategy.size.(chunk)`.
    - The functions of a stream take a stream struct, not a pid.
      `pipe_to/3` and `pipe_through/3` give a `Web.TypeError` for a value
      that is not a stream.
    - The pipe options `:preventClose`, `:preventAbort`, and
      `:preventCancel` are removed: use `:prevent_close`, `:prevent_abort`,
      and `:prevent_cancel`.
    - The default reason of `cancel` and `abort` is `nil` (undefined), and
      each controller has `error/1`.
    - `Web.Stream`, the engine and its behaviour, and `Web.DSL` are
      internal.
  - Fetch, URL, and files:
    - `Web.URL.set_hostname/2`, `set_password/2`, `set_pathname/2`,
      `set_port/2`, `set_protocol/2`, and `set_username/2` are
      `hostname/2`, `password/2`, `pathname/2`, `port/2`, `protocol/2`, and
      `username/2`. `Web.URL.rclone?/1` is internal.
    - `Web.Response.new/1` takes a body, as `new Response(body)`, and
      `new/2` takes a body and the members of `ResponseInit` (`:status`,
      `:status_text`, and `:headers`). Change
      `Response.new(body: body, status: 201)` to
      `Response.new(body, status: 201)`.
    - `Web.Headers.get/2` has no default argument, `getSetCookie/1` is
      removed (use `get_set_cookie/1`), and `to_list/1` is internal.
    - `Web.URLSearchParams.has?/2` is removed (use `has/2`), and `to_list/1`
      is internal (use `Enum.to_list/1`).
    - `Web.FormData.has?/2` is `has/2`, and `new/1` is `new/0`.
      `Web.FormData.cancel/2` is removed, and `content_type/1` and
      `parse/3` are internal.
    - `Web.URLPattern.match_context/3`, `params/0`, `compare_component/3`,
      and the option `:pinned` are removed. `has_reg_exp_groups/1` is
      `has_reg_exp_groups?/1`, and `new/3` takes the input, the base URL,
      and the options, as the first constructor of the Standard.
    - `Web.Blob.json/1` is removed. `Web.Blob.new/0` makes an empty blob.
    - `Web.Body`, `Web.Resolver`, and `Web.Dispatcher` are internal, and
      the option `:dispatcher` of `Web.Request.new/2` and `Web.fetch/2` is
      removed.
  - The events, the promises, and the other interfaces:
    - `Web.EventTarget.addEventListener/4`, `dispatchEvent/2`, and
      `removeEventListener/4` are removed: use the snake_case names.
      `Web.EventTarget.Protocol` and the callbacks of `use Web.EventTarget`
      are internal.
    - `Web.Event.set_cancel_bubble/2` and `set_return_value/2` are
      `cancel_bubble/2` and `return_value/2`. The options `:target` and
      `:current_target` of the event constructors are removed.
    - `Web.AbortSignal.receive_abort/3` and `start_link/0`, and
      `Web.DOMException.abort_error/0` and `timeout_error/0`, are internal.
      `Web.DOMException.new/2` is the constructor
      `new DOMException(message, name)`.
    - `Web.Promise.new/1` and `Web.Promise.with_resolvers/0` have no
      options. `Web.Promise.await/1` and `wait/1` are internal: use
      `Web.await/1`. `Web.Promise.AggregateError` is `Web.AggregateError`.
    - `Web.Symbol.disposable?/1` and `Web.Symbol.Protocol` are internal.
    - `Web.AsyncContext.Snapshot.take/0` is `new/0`, and
      `Web.AsyncContext.Variable.new/1` takes `:name` and `:default_value`,
      as `new AsyncContext.Variable({name, defaultValue})`.
    - `Web.Governor.Token` is `Web.GovernorToken`, and `Web.using/2`
      releases it, as `[Symbol.dispose]()`. `Web.Governor.with/2` calls its
      function with no argument. `Web.CountingGovernor.start/1` is removed.
      `Web.CountingGovernor.get/1` stays: it gives the governor that a
      supervisor started.
    - `Web.BroadcastChannel.Adapter` is internal.
    - The fields `entryType` and `startTime` of `Web.Performance.Mark` and
      `Web.Performance.Measure` are `entry_type` and `start_time`, and the
      camelCase copies of the functions of `Web.Performance` and
      `Web.Console` are removed.
    - `Web.connect/2` takes only the option `:secure_transport`. The other
      options are settings of the application (`config :web, tls_options:`
      and `connect_timeout:`). `Web.Socket.start_tls/1` has no argument, as
      `startTls()`. The keys of `opened` are `remote_address` and
      `local_address`.
    - The option `:ignoreBOM` of `Web.TextDecoder.new/2` is removed: use
      `:ignore_bom`.
- **Breaking:** the results and the inputs of the public functions follow
  the Standards. The changes:
  - `Web.Blob.text/1`, `array_buffer/1`, and `bytes/1` (also of a
    `Web.File`) return a promise, as the File API specifies. Change
    `{:ok, text} = Blob.text(blob)` to `text = Web.await(Blob.text(blob))`.
  - The option `:signal` of `Web.Request.new/2`, `Web.fetch/2`,
    `pipe_to/3`, and `pipe_through/3`, and the signals of
    `Web.AbortSignal.any/1`, accept only a `Web.AbortSignal` (or `nil` for
    the option). Each other value gives a `Web.TypeError`.
  - `Web.fetch/2` does "scheme fetch" of the Fetch Standard: a `data:` URL
    goes through the "data: URL processor", and `about:`, `file:`, and each
    scheme that the library does not know give a network error. Before, such
    a URL went to the HTTP client.
  - A setter that gets `nil` takes the string `"null"`, as Web IDL converts
    `null`: `Web.URL.port(url, nil)` makes no change, and a name or a value
    `nil` of `Web.URLSearchParams`, `Web.Headers`, or `Web.FormData` is
    `"null"`. Use `""` to clear a part of a URL. `Web.URL.port/2` with a
    number outside 0 to 65535 makes no change. `Web.FormData.append/4` and
    `set/4` with a file name and a value that is not a blob raise
    `Web.TypeError`.
  - The sockets follow the draft of the WinterTC Sockets API:
    - `Web.Socket.start_tls/1` returns the new socket at once, and its
      `opened` fulfils after the handshake. Remove the `await`. The first
      socket closes, and `Web.Socket.upgraded?/1` gives `true`. The field
      `upgraded` is removed.
    - `closed` and `Web.Socket.close/2` fulfil with `nil`. A failure
      rejects with a `Web.TypeError` whose message starts with
      "SocketError: ", and whose `cause` is the reason.
    - `close(reason)` cancels the readable side and aborts the writable
      side with the reason. The default reason is `nil`.
    - A cancel of the readable side, and a close or an abort of the
      writer, do not close the socket: a close of the writer sends a TCP
      half close. Call `Web.Socket.close/2` to close the socket.
    - The options `:allow_half_open`, `:sni`, and `:alpn` work. An option
      that is not valid raises at `Web.connect/2`. When the process that
      holds a socket stops, `closed` fulfils.
  - `Web.MessageChannel.new/0` returns a struct with `port1` and `port2`.
    Change `{port1, port2} = MessageChannel.new()` to
    `%{port1: port1, port2: port2} = MessageChannel.new()`.
  - A `Web.MessageEvent` is an `Event`, with the fields and the functions of
    `Web.Event`. The events `message` and `messageerror` of a port or a
    channel are trusted, and a listener sees the phase AT_TARGET.
  - The getters `Web.Event.default_prevented/1`, `cancel_bubble/1`, and
    `return_value/1` are `default_prevented?/1`, `cancel_bubble?/1`, and
    `return_value?/1`: they are boolean attributes.
  - `Web.Performance.mark/2` and `measure/3` ignore an option that they do
    not know. A number as a start or end mark is the name of a mark: give a
    time with `:start` and `:end`.
- **Breaking:** the callback of a `Web.PerformanceObserver` runs with the
  global object of the observer, as the Performance Timeline specifies. The
  global object is the process that makes the observer. In the callback,
  `Web.Performance.mark/2`, `measure/3`, `get_entries/0` and the other
  functions act on the timeline of that process, and its observers get the
  entries of the callback. `observe/2` registers the observer in its global
  object, also when a different process calls it: make the observer in the
  process that you want to observe. The callbacks of the observers of one
  global object run one at a time, in the sequence of registration. The
  count `dropped_entries_count` is 0: the Performance Timeline gives
  "mark" and "measure" no buffer limit.
- Concurrent calls of `next/1` on `Web.AsyncIterator.flat_map/2` read the
  inner iterator at the same time, and give the results of a sequential
  run. The helper reads its source only after the end of the inner
  iterator. `tla/AsyncFlatMap.tla` gives the rules. The result of the
  mapper becomes an iterator in the process of the helper: a stream from
  the mapper keeps its lock.
- **Breaking:** `Web.Governor.wrap_iterator/2` gives a `Web.AsyncIterator`,
  as the proposal for concurrency control says: use
  `Web.AsyncIterator.next/1` and `Web.AsyncIterator.return/1`. Its
  `return/1` gives `%{value: nil, done: true}`.
- **Breaking:** each `Web.Request` has its own `Web.AbortSignal`, as the
  Fetch Standard specifies: a new signal that depends on the option
  `:signal` or on the signal of the input request, and a new dependent
  signal for `Web.Request.clone/1`. The option `signal: nil` is the member
  `signal: null`: the new request does not follow the signal of the input
  request, or the ambient signal. Thus `request.signal` is never `nil`,
  and it is not the signal of the option: use `aborted?/1`, `reason/1`, or
  a listener, not `==`. `Web.Request.new(request)` gives a new request.
  `form_data/1` of a request
  does not use the signal of the request, as "consume body" specifies. The
  abort events of the signals that depend on one signal come in the
  sequence in which the signals were made.
- **Breaking:** the listener steps of each event target follow the DOM
  Standard:
  - `dispatch_event/2` of a `Web.MessagePort` or a `Web.BroadcastChannel`
    runs the listeners in the calling process, waits for them, and returns
    `false` when a listener cancels the event.
  - `dispatch_event/2` raises a `Web.DOMException` with the name
    `InvalidStateError` for an event that is in a dispatch, or that is not
    initialized, for example a map `%{type: "x"}` or a struct literal. Make
    the event with `Web.Event.new/2`, `Web.CustomEvent.new/2`,
    `Web.MessageEvent.new/2`, or `init_event/4`.
  - On a port and a channel, `:capture` and `:passive` have their effect, a
    `once` listener is removed before its call, and a listener that an
    earlier listener removed does not run.
    `Web.MessagePort.remove_event_listener/4` and
    `Web.BroadcastChannel.remove_event_listener/4` take the options.
  - An option `:signal` that is not a `Web.AbortSignal` raises
    `Web.TypeError`, also with the callback `nil`.
- `Web.Blob` follows the File API: the type becomes ASCII lowercase, and a
  type with a character outside U+0020 to U+007E becomes `""`. The functions
  of `Web.Blob` accept a `Web.File`. `Web.Blob.stream/1` is a byte stream,
  with one chunk for each part, of 64 KiB at most. `Web.FormData` makes a
  `Web.File` with the name `"blob"` from a blob, as the steps "create an
  entry" specify.
- A `Web.TransformStream` has two processes, one for each side, as
  InitializeTransformStream specifies: the writable side can be "erroring"
  while the readable side is readable. A cancel, an abort, and a close call
  the transformer one time, and the others get its result. An abort during
  a transform waits for that transform. The two sides share
  [[backpressure]] in one `:atomics` cell, and a transform stream with no
  function `transform` runs no worker. A pipe through a transform stream
  takes 27.5 µs for each small chunk, where it took 41.3 µs, and gives
  approximately 2100 MiB of chunks of 64 KiB each second, where it gave
  1400. See `BENCHMARKS.md`.
- The abort of a pipe follows the sequence of ReadableStreamPipeTo: the
  sink `abort` of the destination starts, and returns, before the source
  gets its `cancel`. When the destination has a write or a close in flight,
  the cancel comes first, as in JavaScript. Before, the two callbacks ran
  at the same time, and on a busy machine the `cancel` could come first. A
  pipe now waits until the sink `abort` returns before the cancel. The
  priority messages of Erlang/OTP 28 cannot
  give this sequence: they change the sequence of the messages in one
  mailbox only, not the work of two processes.
- `Web.WritableStream.abort/2` and `Web.WritableStreamDefaultWriter.abort/2`
  run the listeners of the signal of the controller in the calling process,
  in the abort steps, as WritableStreamAbort specifies. A listener can call
  `abort/2` or `close/1` again, with the result of the Standard. A stream
  with no signal costs no more messages. An abort that the library starts,
  for example the abort of a pipe, runs the listeners in a new process. A
  listener that awaits a result of the same stream waits until the time
  limit of the callback.
- The TLA+ specifications `tla/PipeAbort.tla` and `tla/PublicAbort.tla`,
  with a property test of the abort of a pipe on the real code.
- A `Web.ReadableStreamBYOBReader` has its own lock, as the default reader
  has. A reader that released its lock gets a `Web.TypeError` for a read
  and a cancel, a second `release_lock/1` has no effect, and `closed/1`
  gives the same promise until a release rejects it. A BYOB reader struct
  that you make yourself is not a reader of the stream.
- `Web.TransformStream.new/2` returns when the two sides have the end of a
  `start` that gives a value or a settled promise. Before, a cancel just
  after the constructor could find the writable side "erroring".
- The tee of a byte stream takes the current BYOB request of a branch when
  it starts a read, as pull1Algorithm and pull2Algorithm specify.
- A `Web.WritableStreamDefaultWriter` has its own lock, as a reader has. A
  writer that released its lock gets `Web.TypeError` for each operation.
  `ready` and `closed` give the same promise until the Standard replaces
  it. A size function that raises errors the stream, and the write rejects.
- The readable side of `Web.CompressionStream` and of
  `Web.DecompressionStream` has the high water mark 0, as the Compression
  Standard specifies: a transform starts only when a reader asks for a
  chunk, thus a write fulfils only after a read. Await a write after you
  start a read, or use a pipe. A compression stream enqueues all the output
  of a chunk at once. A decompression stream keeps its limit of 64 KiB for
  each piece: a write whose output is larger completes when the reads took
  its pieces.
- A decompression stream gives the output of a chunk before the
  `Web.TypeError` for data after the end, for each format.
- `README.md` does not say that the library has 100 % WPT compliance for
  `URL`. The JSON data of WPT for the parse of a URL passes, but the
  JavaScript files of WPT show differences: see "Web Platform Tests in
  QuickJS".
- The readable side of a `Web.Socket` reads the connection one message for
  each pull of the stream. The stream sends its pull to the socket process
  directly, with no worker, and has one pull at a time, as the Streams
  Standard specifies. The socket process makes no call to the stream for
  each chunk. A message of the connection has 64 KiB at most. A read of
  64 MiB gives approximately 1700 MiB/s, where it gave 157 MiB/s. A socket
  has 6 processes, where it had 7. A write asks the socket for its
  transport one time.
- A connection to an IP address gives the address to Erlang as a tuple.
  Erlang looks up a host in text as a name, also when it is an IP address:
  each new connection to an IP address takes approximately 200 µs less.
  This applies to `Web.fetch/2` and to `Web.connect/2`.
- `Web.fetch/2` of a `tcp:` URL, and of an rclone remote, has one process:
  the process of the request, which is also the promise, as for HTTP. It
  opens the socket, writes the request body, and holds the response body.
  Before, a body used 15 processes: a bridge, the processes of a
  `Web.Socket`, a second stream, and a process that examined the abort
  signal each 25 ms. A small response takes approximately 600 µs, where it
  took 1450 µs, and a stream read gives approximately 1700 MiB/s, where it
  gave 120 MiB/s. See `BENCHMARKS.md`. The body follows the rules of an HTTP
  body: an abort puts it in the errored state with the reason of the
  signal, where it ended with no error before. A signal that is aborted
  before the fetch makes no connection. A request body that is not bytes
  gives `{:error, %Web.TypeError{}}` from `Web.Dispatcher.TCP.fetch/1`,
  where it raised before.
- The process of an HTTP request sets its flag before it asks the socket
  for a message. Before, a message could come between the request and the
  flag. The TLA+ specification `tla/SocketFlow.tla` has the new invariant
  `FlagMatchesSocket`, and its property test examines it on the real
  process of an HTTP request and of a `tcp:` request.
- `Response.json/1` keeps the last value of a key that is in an object two
  times with less work: the decoder reverses the pairs of an object only
  when a key is in it two times. A large text decodes approximately 8 %
  faster.
- `Web.CompressionStream` and `Web.DecompressionStream` keep their zlib
  handle in the worker of the stream, and close it in the callback
  `terminate`. Before, each stream started an `Agent` to keep the handle.
  `Web.DecompressionStream` uses the decoder of `Web.fetch/2`: it gives
  chunks of 64 KiB at most.
- The process of a request does not set the socket again before it gives
  the connection back to the pool: the socket is passive already after the
  end of the response.
- The callbacks of a stream run in one worker process, which stops after the
  last callback. Before, each callback started a new task through one
  supervisor of the application. The supervisor `Web.TaskSupervisor` is
  removed. A promise and a pipe also start with no supervisor.
- The pull of `Web.ReadableStream.from/1` goes from the stream process to
  the process of the enumerable, and back, with no worker between them. A
  source that is a process gets its message `{:pull, stream}` from the
  stream process directly. A read of `from/1` with `Enum` takes
  approximately 7 µs for each element, where it took 26 µs, and many
  streams use all the cores: 4 streams at the same time read 490000
  elements each second, where they read 53000.
- The internal readers of a stream (`Enum`, a pipe, and the body functions
  such as `Web.Response.text/1`) take all the chunks of the queue in one
  message, as reads one after the other do. Such a read does not change
  the pulls: the stream pulls only as the Streams Standard specifies. A
  source that enqueues many chunks for one pull, such as the body of a
  `fetch` response, thus gives many chunks in one message. A pipe reads no
  more chunks at once than the desired size of its destination.
- **Breaking:** `Web.ReadableStream.from/1` of an enumerable follows
  `ReadableStream.from()` of the Streams Standard: the high water mark is
  0, and each pull takes one element. Thus the enumerable advances only
  for a read, one element for each read. Before, the stream took one
  element before the first read. A cancel stops the enumerable after the
  element of the pull that runs.
- A pull that runs at a cancel is stopped, and the cancel runs in a new
  worker. A callback that fails writes no crash report of a task.
- The URL parser, the headers, and the MIME parser use binary pattern
  matching in place of regular expressions. On Erlang/OTP 28 and later,
  each run of a regular expression imports its pattern again.
  `Web.Request.new/2` takes approximately 3 µs, where it took 106 µs. A
  usual URL of a request takes a short path of the parser.
- A request of `Web.fetch/2` has two processes. The process of the request
  is also the promise of `fetch`. It follows the redirects, and it holds a
  body that does not end 1 ms after its headers. Its worker runs the HTTP
  client and sends each event to it, thus the process of the request
  always answers: the readers, the abort signal, and the time limits.
  - A body that ends 1 ms after its headers goes in the struct of the
    response, and the worker gives that response directly to the
    processes that await the promise. Then the two processes have no
    work, and `text/1` starts none.
  - A body that the process of the request holds gives all its bytes to a
    read such as `text/1` in one message, and gives each piece to a stream
    read when the stream pulls. The worker stops to read the connection
    while 64 KiB have no reader.
  - The stream of a body monitors the process of the request: a stop of
    that process before the end of the body is an error, as before. A
    cancel stops the two processes, thus the connection does not stay.
  - The dispatcher gives the parts of the parsed URL to Finch, thus Finch
    does not parse the URL again with regular expressions.
  - A small request with `fetch` and `Web.Response.text/1` takes
    approximately 135 µs, where it took 630 to 680 µs, and 50 processes do
    18000 requests each second, where they did 5200. Req takes
    approximately 110 µs, and does 22600 requests each second. See
    `BENCHMARKS.md`.
- **Breaking:** the JSON functions use the module `JSON` of Elixir and the
  module `:json` of Erlang/OTP. The package does not depend on Jason now.
  - `Web.Response.json/2` encodes with the protocol `JSON.Encoder`. A
    struct that has only an implementation of `Jason.Encoder` raises
    `Web.TypeError`: derive `JSON.Encoder` for it.
  - `json/1` of a request or a response does the algorithm "parse JSON
    from bytes" of the Fetch Standard: the UTF-8 decode of the bytes, then
    `JSON.parse`. A byte order mark at the start is permitted, and bytes
    that are not valid UTF-8 become U+FFFD. Before, the two gave a
    rejection.
  - An object with the same key two times keeps the last value, as in
    ECMAScript.
  - `Web.Blob.json/1` returns `{:error, %JSON.DecodeError{}}` for text that
    is not JSON.
  - Some differences with ECMAScript stay. A number that is too large for
    a float, such as `1e400`, and the escape of a lone surrogate, such as
    `"\uD800"`, give a rejection. `-0` is the integer 0.
  - `json/1` of a body of 8 MiB takes approximately 171 ms, where it took
    429 ms. For a large body, the process of the promise gets a large heap
    at the start.
- `text/1` of a request or a response makes no copy of a body that has one
  chunk, and does the fast check of `String.valid?/2` for valid UTF-8.
  Only text that is not valid gets the scan that replaces each invalid
  sequence. A body of 8 MiB in one chunk takes approximately 2.2 ms, where
  it took 87 ms, and a body of 8 MiB in chunks of 64 KiB takes 8 ms, where
  it took 70 ms.
- **Breaking:** `Web.Blob.text/1` does the UTF-8 decode of the File API: a
  byte order mark goes away, and each sequence that is not valid UTF-8
  becomes U+FFFD. Before, it gave the bytes with no change.
- The tests load the modules of the package, of Elixir, of Logger, and of
  ExUnit before they start. Thus the first use of a module does not wait
  for the code server on a busy machine. Before, a test of the event
  `messageerror` failed sometimes for this cause.
- **Breaking:** the promise `closed` of a `Web.Socket` rejects when the
  socket fails, as the Sockets API specifies. It fulfils for a close, for
  a close of the peer, and for a cancel of the readable side. Before, it
  always fulfilled.
- **Breaking:** `Web.Socket.close/2` ends the two streams of the socket. A
  function on a socket that is closed returns immediately. The field
  `address` of the struct is a pid, and the option `:request_timeout` is
  removed.
- **Breaking:** `Web.await/1` is a function, not a macro, and it returns a
  value that is not a promise with no change, as `await` of ECMAScript.
  Before, a call needed `require Web`, and a value that was not a promise
  raised.
- **Breaking:** a pipe to a destination, or from a source, that is closed
  or stopped rejects with `Web.TypeError`. Before, it rejected with an atom
  such as `:closed`. A pipe to an errored destination rejects with the
  error of the destination and cancels the source. Before, it did not
  settle.
- **Breaking:** a body read on a stream that stops rejects with
  `Web.TypeError` and the cause. Before, it rejected with the atom
  `:not_locked_by_reader`.
- The callback `error/2` of the behaviour `Web.Stream`,
  `Web.ReadableStream.force_unknown_error/1`, and the socket option
  `:ssl_start_fun` are removed: nothing used them. The functions
  `Web.Stream.call` and `control_call` have no time limit argument.
- The code has 3 lines that the coverage does not count, where it had 59,
  and the coverage is 100 % with no line that only some runs cover.
- The benchmark scripts in `bench/` use the functions of this version.
  `bench/selective_receive.exs` is removed: it measured the VM, not the
  library.
- **Breaking:** `Web.structured_clone/2` accepts all data: atoms, tuples,
  bitstrings, improper lists, and structs that have only data. Before, a
  map with an atom key raised `DataCloneError`. A `Web.Promise`, a
  `Web.AbortSignal`, a `Web.AbortController`, a `Web.Request`, a
  `Web.Response`, and a `Web.ReadableStream` cannot be cloned. A detached `Web.ArrayBuffer` raises
  `DataCloneError`, not `Web.TypeError`, and options that are not correct
  raise `Web.TypeError`, not `ArgumentError`.
- `Web.structured_clone/2` reads the value one time, and the clone of data
  with no `Web.ArrayBuffer` or `Web.Blob` is the same term. Before, the
  function made a binary of each part of the value: its time increased
  with the square of the depth.
- **Breaking:** a function on a `Web.MessagePort` that is closed or
  detached has no effect and gives no error, as in a browser. Before, each
  function waited 100 ms and raised `DataCloneError`. Only the transfer of
  such a port raises `DataCloneError`.
- **Breaking:** `Web.MessagePort.add_event_listener/4` does not start the
  port, as in a browser. Call `Web.MessagePort.start/1`.
- **Breaking:** `Web.MessagePort.post_message/3` with the port itself in
  the transfer list raises `DataCloneError`.
- **Breaking:** `Web.BroadcastChannel.post_message/2` on a closed channel
  raises `InvalidStateError`, as the HTML Standard specifies. Each other
  function on a closed channel has no effect.
- **Breaking:** the structs `Web.MessagePort` and `Web.BroadcastChannel`
  have no field `onmessage`, and their field `address` is a pid. The field
  `origin` of a `Web.MessageEvent` is `""` when there is no origin.
- **Breaking:** the modules `Web.BroadcastChannel.Dispatcher` and
  `Web.BroadcastChannel.DispatcherSupervisor` are removed. An adapter of
  `Web.BroadcastChannel` gets the pid of each channel, not the pid of a
  dispatcher, and the message is `{:broadcast_channel_message, payload}`.
- The setting `:broadcast_governor` limits `post_message/2` in the process
  that sends the message.
- **Breaking:** `Web.using/2` follows the rules of ECMAScript. A value that
  is not disposable, and not `nil`, raises `Web.TypeError` before the
  block. When the block and the disposal fail, the macro raises
  `Web.SuppressedError`.
- **Breaking:** `Web.Console.time/1` does not start a timer that runs: it
  writes a warning. `Web.Console.assert/2` starts its message with
  `Assertion failed`. `Web.Console.table/2` has the column `(index)`, a
  map gives one row for each pair, and each line of a message in a group
  has the indent.
- **Breaking:** `Web.Performance.time_origin/0` is the time origin in
  milliseconds of Unix time. Before, it was a value of the monotonic
  clock, usually below zero. A mark that does not exist raises
  `Web.DOMException` with the name `SyntaxError`, not `ArgumentError`. The
  entries are in the sequence of their start times.
- The packages `mint` (1.12.1), `hpax` (1.1.1), and `idna` (8.0.0) are
  updated, because `mix hex.audit` reported security advisories for the
  versions before. `idna` 8.0.0 has the tables of Unicode 18.0. Only the
  tests and the benchmarks use `mint` and `hpax` now.
- The fixtures of the Web Platform Tests are pinned to a newer commit, which
  agrees with Unicode 18.0.
- **Breaking:** `Web.URL` accepts each host that is all ASCII and has no
  forbidden code point, and changes it to lowercase, as the current URL
  Standard specifies. A label with the prefix `xn--` that is not valid is
  thus accepted in an ASCII host, as in browsers. Before, such a host was
  refused.
- **Breaking:** `Web.Request.new/2` does the checks of the `Request`
  constructor of the Fetch Standard, and raises `Web.TypeError` for input
  that the Standard refuses. Before, such input was accepted and sent.
  - The URL must be an absolute URL. A text with no scheme, such as
    `"example.com/path"` or `"/path"`, is refused. Before, such a text
    got the prefix `http://` or `http://localhost`.
  - A URL that includes credentials is refused.
  - The method must be an HTTP token, and must not be `CONNECT`, `TRACE`,
    or `TRACK`.
  - Only the methods `DELETE`, `GET`, `HEAD`, `OPTIONS`, `POST`, and `PUT`
    are changed to uppercase. Each other method keeps its case: `"patch"`
    stays `"patch"`. A method that is an atom is always changed to
    uppercase.
  - A body is refused with the methods `GET` and `HEAD`. This is also
    applicable to a `tcp:` request: give a method such as `"POST"`.
  - The redirect mode must be `"follow"`, `"error"`, or `"manual"`.
  - A body that is a stream needs the option `duplex: "half"`, as the Fetch
    Standard specifies. A stream is a `Web.ReadableStream`, or an enumerable
    that is not a list.
  - With a request as its input, `new/2` applies the members of `init`.
    Before, it ignored them.
- A request waits for a free connection with no time limit, as in a
  browser. Before, more than 25 requests to one origin at the same time
  could fail after 5000 ms.
- The default connect time of `Web.connect/2` changes from 5000 ms to
  10000 ms, which is the new setting `connect_timeout`.
- **Breaking:** a cancel and an abort settle after the callback of the
  source or sink, as the Streams Standard specifies.
  - The callback runs in a task. A promise that it returns is awaited, and
    a value that it throws is the rejection reason. Before, the callback
    ran in the process of the stream, and its promise was ignored.
  - A cancel of a closed stream, and a second cancel, call no callback.
  - A halt of an enumeration, such as `Enum.take/2`, cancels the stream and
    does not wait for the callback.
  - The promise of a cancel of one branch of `tee/1` stays pending until
    the second branch is cancelled or the stream ends. It rejects with the
    value that the cancel callback of the stream throws.
- **Breaking:** the constructors of the streams validate their input.
  - `Web.ReadableStream.new/2` raises `Web.TypeError` for an underlying
    source that is not valid, for a callback that is not a function, and
    for a type that is not `"bytes"`.
  - `Web.WritableStream.new/1` raises `Web.TypeError` for a sink that is not
    a map, and `Web.RangeError` for a sink with the key `:type`.
  - A limit that is not a number, or that is below zero, raises
    `Web.RangeError`.
  - `get_reader/2` accepts only the mode `"byob"`. The mode `"default"`
    raises `Web.TypeError`, as in the Standard.
  - `Web.ReadableStream.from/1` raises `Web.TypeError` for a value that is
    not enumerable. Before, it raised `ArgumentError`.
- **Breaking:** `pipe_to/3` and `pipe_through/3` have the two locks when they
  return. `pipe_through/3` raises `Web.TypeError` for a locked stream.
  Before, it returned and the pipe did nothing. A pipe releases its locks
  before its promise settles.
- The pipe options have Elixir names: `:prevent_close`, `:prevent_abort`, and
  `:prevent_cancel`. The names of the Standard are accepted also.
- `Web.URLPattern` accepts the class syntax of the regular expression flag
  `v` in a group: a nested class, a subtraction (`[[a-z]--[aeiou]]`), and an
  intersection (`[\\d&&[0-4]]`). Before, the library replaced two fixed
  texts of the conformance tests, and each other use of this syntax gave a
  result that was not correct.
- The response body of a `tcp:` request has the unread limit of
  `unread_body_timeout`, as an HTTP response body has.
- The control messages of a stream are usual messages. The code asked for
  priority messages, but that request had no effect, and it would put a
  `close` before the chunks that were enqueued before it.
- **Breaking:** `Web.TextDecoder.new/2` and `Web.TextDecoderStream.new/2`
  raise `Web.RangeError` for a label that is not valid, as the Encoding
  Standard specifies. Before, they raised `Web.TypeError`. A label can have
  ASCII whitespace at its two ends, and its ASCII letters can be uppercase;
  whitespace and letters that are not ASCII are not changed. The option
  `:ignore_bom` has its Elixir name; the name `:ignoreBOM` is accepted
  also.
- `Web.TextDecoder` starts again after a `decode/3` call with no `stream`
  option, as the Encoding Standard specifies. Thus it removes the byte
  order mark of the subsequent data also. Before, only the first data of a
  decoder lost its byte order mark.
- `Web.TextDecoderStream` has the fields `:encoding`, `:fatal`, and
  `:ignore_bom`, and `Web.TextEncoderStream` has the field `:encoding`.
- `Web.TextEncoderStream` gives no chunk for an empty string, joins a code
  point that is divided between two chunks, and gives U+FFFD for bytes that
  are not valid UTF-8. `Web.TextEncoder.encode/2` gives U+FFFD for such
  bytes also.
- The compression streams, and `Web.TextDecoder`, accept a
  `Web.ArrayBuffer` as a chunk of bytes.
- **Breaking:** `Web.TransformStream` follows the Streams Standard.
  - The transform of a chunk starts only when the readable side wants a
    chunk, and until then the write waits. Before, a transform stream gave
    no backpressure: each write was transformed immediately, and the chunks
    of a slow reader filled the memory.
  - The default limit of the readable side is 0. Thus a write to a
    transform stream that no process reads stays pending. Do not await a
    write before a process reads the readable side.
  - `new/2` gives a `%Web.TransformStream{}` struct. The option
    `:writable_strategy` is the strategy of the writable side. Before, it
    was a second name for `:readable_strategy`.
  - The callbacks get a `Web.TransformStreamDefaultController`, which has
    `enqueue/2`, `error/2`, `terminate/1`, and `desired_size/1`. The
    functions of `Web.ReadableStreamDefaultController` accept it also.
  - A cancel of the readable side errors the writable side with the reason
    of the cancel. An abort of the stream object gives its reason to the
    function `cancel` with no change.
  - `new/2` throws the value that the function `start` throws, raises
    `Web.TypeError` for a callback that is not a function, and raises
    `Web.RangeError` for the keys `:readable_type` and `:writable_type`.
  - `terminate/1` of the controller closes the readable side and puts the
    writable side in the errored state with a `Web.TypeError`. The writes
    that wait, a close that waits, and the promises `ready` and `closed` of
    the writer reject with that error. A `terminate/1` in the function
    `flush` does not prevent the close.
  - `new/2` does not wait for a promise that the function `start` returns.
    The writes wait until that promise fulfils. A rejection puts the two
    sides in the errored state.
- **Breaking:** each stream of bytes gives its chunks as `Web.Uint8Array`
  values, as the Web standards specify. Before, most of them gave binaries.
  This applies to:
  - the body of a `Web.Request` and of a `Web.Response`, for each form of
    the body and for each dispatcher;
  - `Web.Blob.stream/1` and `Web.File.stream/1`, and the file streams of
    `Web.FormData`;
  - the readable side of a `Web.Socket`, of `Web.CompressionStream`, and of
    `Web.DecompressionStream`;
  - a default read of a byte stream.

  `Web.ReadableStream.from/1` of an enumerable gives its elements with no
  change.

  Thus `Enum.join/1` on a body does not work. Use `Web.Response.text/1` or
  `Web.Response.bytes/1` for all the bytes, or `to_string/1` for one
  chunk. A stream that the caller made is not changed.
- Each consumer of bytes accepts a binary, a `Web.Uint8Array`, a
  `Web.ArrayBuffer`, or iodata: the functions of a body, the body of a
  request that a dispatcher sends, a write to a `Web.Socket`, a part of a
  `Web.Blob`, and a chunk for `Web.ReadableByteStreamController.enqueue/2`.
  The stream takes the buffer of a view that a byte source enqueues: that
  buffer becomes detached.
- **Breaking:** the function `start` of a source, a sink, or a transformer
  runs in the process that makes the stream, before the constructor
  returns, as in the Streams Standard. A value that it throws is thrown by
  `new`, and the stream process stops. The stream waits for a promise that
  it returns: until then the stream does not pull, and the writes wait.
  Before, the `start` of `Web.ReadableStream` and `Web.WritableStream` ran
  in a task: `new` returned before it, and a value that it threw put the
  stream in the errored state. A `start` that does not return stops its
  caller now.
- **Breaking:** `enqueue/2` and `close/1` of a controller raise
  `Web.TypeError` when the readable side is closed or errored, as the
  Streams Standard specifies. This applies to
  `Web.ReadableStreamDefaultController`, `Web.ReadableByteStreamController`,
  and `Web.TransformStreamDefaultController`. Before, the chunk was
  discarded with no message. A source that is a process, and that sends
  chunks to the stream process, is not changed.
- **Breaking:** `Web.WritableStream.close/1` of the stream object does the
  steps of the close of a writer: the writes that wait complete, the close
  callback of the sink runs, and the stream awaits a promise that the
  callback returns. A close of a stream that closes, is closed, or is
  errored rejects with a `Web.TypeError`. Before, the close stopped the
  write that was in progress, and did not await the promise.
- A callback that fails after it closed its stream has no effect on the
  stream. Before, the closed stream went to the errored state.
- **Breaking:** `Web.CountQueuingStrategy.new/1` and
  `Web.ByteLengthQueuingStrategy.new/1` raise `Web.RangeError` for a limit
  that is not a number or that is below zero.
- **Breaking:** the readers and writers of a stream follow the Streams
  Standard for these operations.
  - A stream gets the calls of one process in the sequence of the calls,
    also when the promises are not awaited. Before, a `write` and a `close`
    that were not awaited could change places, and the chunk was lost.
  - `read/1` of a reader returns a pending promise. Before, it stopped its
    caller until a chunk came. A reader has the field `:owner_pid`, thus
    each process that has the reader can read with it.
  - A release of the lock rejects the reads that are pending. A release of
    a lock that is released already has no effect. Before, it raised.
  - After an error, a `write` and the promise `ready` reject with the error
    of the stream. Before, they rejected with "This writer is no longer
    locked."
  - A second `close` of a writer rejects. An `abort` settles after the abort
    callback of the sink is complete, and rejects with the value that the
    callback throws.
  - `cancel/2`, `abort/2`, and `close/1` of a stream object reject with
    `Web.TypeError` when the stream is locked. Use the function of the
    reader or the writer.
  - The desired size of a closed stream is 0. Before, it was `nil`.
  - The two sides of a transform stream have separate locks. Before,
    `WritableStream.locked?/1` gave the lock of the readable side.
- **Breaking:** `Web.Response` follows the Fetch Standard.
  - `new/1` raises `Web.RangeError` for a status that is not from 200 to
    599, and `Web.TypeError` for a status text that is not a reason phrase,
    or for a body with the status 101, 103, 204, 205, or 304.
  - A response with no body has the body `nil`, and starts no stream. Before,
    each response had a stream. `Web.fetch/2` gives the body `nil` for a HEAD
    request and for a status that permits no body.
  - A body of no bytes, such as `Response.new(body: "")`, gives no chunk, as
    the Fetch Standard specifies. Before, it gave one empty chunk.
    `ReadableStream.from("")` still gives one empty chunk.
  - The default of `url` is `""`. The response of `Web.fetch/2` has the type
    `"basic"`.
  - `json/2` has an empty status text, keeps a `content-type` that `init`
    has, and raises `Web.TypeError` for a value that cannot be changed to
    JSON.
  - `redirect/2` has an empty status text, puts the serialized URL in the
    header `location`, raises `Web.TypeError` for a URL that is not valid,
    and raises `Web.RangeError` for a status that is not a redirect status.
  - `json/1` of a request or a response rejects with `Web.SyntaxError` when
    the body is not JSON. Before, the reason was `Jason.DecodeError`. The
    field `cause` has the `JSON.DecodeError` of the decoder, with the
    position of the error.
  - `blob/1` gets its type only from the header `content-type`. Before, it
    examined the bytes of the body when the header was absent or generic.
    Use `Web.MIME.sniff/1` to examine the bytes.
- **Breaking:** `Web.Headers` validates each name and each value, and
  raises `Web.TypeError` for a name that is not an HTTP token, or for a
  value that contains a NUL, CR, or LF character. It removes the HTTP
  whitespace at the two ends of a value.
- **Breaking:** `Web.fetch/2` does not raise. Input that
  `Web.Request.new/2` refuses, and a request whose body is already read or
  locked, give a rejection with `Web.TypeError`, and `fetch` makes no
  connection. `fetch` with a request as its input applies `init`.
- **Breaking:** a governor from `Web.CountingGovernor.new/1` has a process
  only while a token is in use or an acquisition waits. Thus the governors
  that a `GenServer` or a LiveView makes do not add up. Before, the process
  of a governor started in `new/1` and never stopped.
  `tla/GovernorLife.tla` is the design.
- **Breaking:** a token of `Web.CountingGovernor` belongs to the owner of the
  process that acquired it. When that owner stops, the governor takes the
  token back. If you give a token to a different process, keep the owner
  alive until the release.
- **Breaking:** an aborted acquisition of `Web.AbortableGovernor` rejects
  with `Web.DOMException` (`AbortError`), and an acquisition from a governor
  that stopped rejects with `Web.TypeError`. Before, the reasons were the
  atoms `:aborted` and `:closed`.
- **Breaking:** `Web.ReadableStream.tee/1` follows the algorithm of the
  Streams Standard.
  - When the two branches are cancelled, the stream is cancelled, and the
    reason is the list of the two reasons. Before, the stream was not
    cancelled, and a stream with no end continued until its owner stopped.
  - A branch that no process reads keeps each chunk in its queue, with no
    limit, and does not slow down the other branch. Before, the read of one
    branch stopped after 16 chunks until a process read the other branch.
    Thus `Response.clone/1` permits a full read of one of the two responses.
  - The branches of a byte stream are byte streams.
  - A pull of a branch that has its chunk already does not read the
    source, as the chunk steps of the Standard. Thus the source gives no
    chunk that no branch asked for.
  - `tee/1` accepts a stream that is disturbed and not locked, and raises
    only for a locked stream. The stream stays locked until it stops.
  - One difference stays: the promise of `cancel/2` on one branch fulfils
    immediately. In the Standard, it stays pending until the second branch
    is cancelled.
- **Breaking:** `Web.ArrayBuffer` is a struct around a binary. It uses no
  table and no process, and the VM collects a buffer as each other term.
  - The detached state is one flag in an `:atomics` array. `detach/1`, a
    transfer, and `detached?/1` operate as before for all the copies of
    the struct on one node.
  - `Web.ArrayBuffer.transfer/2` is new. It moves the bytes to a new
    buffer and detaches the first buffer, as `ArrayBuffer.prototype.transfer()`
    of ECMAScript.
  - `write_at/3` is removed. No function changes the bytes of a buffer.
  - `new/1` raises `Web.TypeError` for input that is not a binary or a byte
    length.
- **Breaking:** a read with `Web.ReadableStreamBYOBReader` moves the buffer
  of the view into the stream, as the Streams Standard specifies. The
  buffer that you gave becomes detached. The result has a new view in a
  buffer of the same length: use `value.buffer` for the subsequent read.
  - At the end of the stream, `value` is a view of zero bytes in that
    buffer. Before, it was the view that you gave.
  - A view of zero bytes, or a view of a detached buffer, gives a rejection
    with `Web.TypeError`.
- **Breaking:** `Web.Promise` has a new engine. A pending promise is a small
  process, not a `Task`. The struct has the fields `:pid` and `:state`, and
  the field `:task` is removed.
  - Any process can await a promise, and can await it more than one time.
  - The executor can call `resolve` or `reject` at a later time, from any
    process. A promise stays pending when its executor returns and does not
    settle it. Before, the promise resolved to `nil`.
  - `then/2` and `catch/2` return immediately. The callback runs in a
    different process, with the `Web.AsyncContext` values of the caller.
    Before, these functions blocked the caller.
  - `all/1`, `all_settled/1`, `any/1`, and `race/1` work with pending
    promises. `race/1` does not stop the other promises.
  - A rejection is a state. The combinators handle the value
    `{:error, reason}` as a usual value. Before, `all_settled/1`, `any/1`,
    and `race/1` handled it as a rejection.
  - `resolve/1` and `reject/1` return plain data and start no process.
    `resolve/1` does not accept a `Task`.
  - A pending promise stops when its owner stops, and the work of its
    executor stops at the same time. Commands to a stream or a socket
    (`cancel`, `close`, `abort`, `write`, `pipe_to`) continue to their end.
  - A settled promise keeps its outcome until its first delivery, and then
    for the linger time. An `await` after that time rejects with
    `Web.TypeError`. The `opened`, `closed`, and `upgraded` promises of
    `Web.Socket` do not expire.
- **Breaking:** rejections have the forms of the Web Standards.
  - `Web.fetch/2` rejects with the abort reason of the signal, or with
    `Web.TypeError` for each other failure. The new field `cause` of
    `Web.TypeError` has the failure of the dispatcher. Before, the reason
    was an atom such as `:redirect_error`, or a struct of the HTTP client.
  - A signal that aborts with no reason has the reason
    `Web.DOMException` `AbortError`. `Web.AbortSignal.timeout/1` gives
    `TimeoutError`. Before, the reasons were the atoms `:aborted` and
    `:timeout`.
  - `Web.AbortSignal.throw_if_aborted/1` raises the reason of the signal.
  - A read, a write, a body function, and a pipe reject with the error of
    the stream. Before, some of them rejected with `{:errored, reason}`,
    `{:aborted, reason}`, or a general `Web.TypeError`.
  - The error of a stream is the value that its callback raised or threw.
    Before, a thrown value was `{:throw, value}`. A callback that does not
    return in time gives a `Web.TypeError`.
- **Breaking:** `Web.fetch/2` follows the redirect rules of the Fetch
  Standard.
  - `301` and `302` change `POST` to `GET`. `303` changes each method to
    `GET`, but not `GET` and `HEAD`. The body and the headers that describe
    it are removed.
  - A redirect to a different origin does not get the headers
    `authorization`, `cookie`, and `proxy-authorization`.
  - The location is relative to the URL of the request, and `Web.URL` reads
    it.
  - A redirect that must send a stream body again rejects. A body from
    memory is sent again.
  - `Web.Response` has the field `redirected`.
- **Breaking:** `Web.fetch/2` sends a `Web.ReadableStream` body chunk by
  chunk. Before, it read the full stream into memory. A body from memory is
  sent as one block with a content length.
- **Breaking:** a `Web.Request` with no body has the body `nil` and starts
  no stream. `Web.Request` has the field `body_source`.
- **Breaking:** a response body that is not complete is an error. Before, a
  connection that closed too early, and an abort, gave a body that looked
  complete. The read now rejects with the error or the abort reason.
- **Breaking:** a stream goes to the errored state when its ambient
  `Web.AbortSignal` aborts. Before, it closed. An enumeration of an errored
  stream raises the error of the stream when that error is an exception.
- **Breaking:** a `Web.AbortController` and a `Web.AbortSignal` are values
  with no owner. A signal has a process only while something waits for its
  abort: a request, a listener, or a different operation. All the copies of
  the signal use this process. Thus the controllers and the signals of
  `Web.AbortSignal.timeout/1` and `Web.AbortSignal.any/1` that a `GenServer`
  or a LiveView makes do not add up: after the work, no process and no memory
  stay for them. The stop of the process that made a signal does not change
  the signal. Before, each signal was a process, and the process of a signal
  that did not abort stayed. `Web.AbortController.new/0` takes less than
  1 µs, and a `Web.fetch/2` with a signal that nothing else waits for takes
  approximately 50 to 100 µs more than before, for the start of that process.
  The struct of a signal has no field `pid` now.
  `tla/AbortSignal.tla`, `tla/LazySignal.tla`, and `tla/LazyAny.tla` are the
  design.
- **Breaking:** the reason of `Web.AbortController.abort/2` stays available
  while the steps of the abort run, and for the linger time (5000 ms by
  default). Then `Web.AbortSignal.reason/1` gives an `AbortError`, and the
  signal stays aborted. Before, each abort put one entry in
  `:persistent_term`, and nothing removed it.
- The reason `nil` of `Web.AbortController.abort/2` and of
  `Web.AbortSignal.abort/1` is `undefined`: the reason is then an
  `AbortError`, as the DOM Standard specifies. Before, `abort/1` made a
  signal with the reason `nil`.
- **Breaking:** each stream has an owner, which is the process that made it,
  and each stream stops. Before, no stream process stopped, also after the
  stream was read to its end.
  - A stream that is ended, with all its chunks read, stops after the linger
    time.
  - When the owner stops, a stream that no process has locked waits for the
    linger time, then cancels (or aborts) and stops. In that time, a
    different process that got the stream in a message can lock it and
    continue.
  - A stream does not stop while it has work or unread chunks and a process
    holds its lock.
  - A function that uses a stopped stream does not exit. `locked?` gives
    `false`, `disturbed?` gives `true`, `cancel`, `close`, `abort`, and
    `release_lock` give `:ok`, and `get_reader`, `get_writer`, and `write`
    give `Web.TypeError`.
  - The promises and streams that a stream callback makes belong to the
    stream.
  - A stream has no link to the process that made it. An owner that stops
    with a failure or a shutdown gets no linger time: the stream cancels (or
    aborts) immediately, and its source gets the `cancel` call. A process
    that holds the lock continues to read. Before, the failure stopped the
    stream process immediately, with no `cancel` call, also while a
    different process read the stream. A failure of a stream process does
    not stop the process that made the stream.
  - The writer lock of a pipe does not keep the destination stream after
    the owner of the destination stopped. When the destination stops, the
    pipe ends and cancels its source. Await the promise of `pipe_to/3`, or
    keep the owner of the destination alive, until the pipe is complete.
- **Breaking:** a halt of an enumeration cancels the stream. `Enum.take/2`
  on a `Web.ReadableStream` stops its source. Before, the stream stayed
  open and the source continued.
- `Web.ReadableStream.pipe_through/3` and `tee/1` start their pipe without a
  promise, because no process awaits it.
- `Web.TextDecoder` keeps its state in a process that stops when its owner
  stops. `Web.Body` decodes text without a state process. Before, each
  decoder, and thus each `text/1` and `json/1` call, left one process.
- **Breaking:** `Web.URL` does the "domain to ASCII" operation in Elixir
  only. It follows Unicode Technical Standard #46 with the settings of the
  URL Standard. Before, the library read the expected results from the
  cached WPT fixture files in `tmp/wpt_cache`, and then called a Node.js
  process if `node` was installed. Both are removed, and the module
  `Web.URL.Idna` is removed. A host can give a different result now:
  - an empty label is permitted (`bücher..example`);
  - the IDNA2008 rules for U+00B7 and other CONTEXTO characters do not apply;
  - a label with the prefix `xn--` must decode to a valid label.
- The WPT fixtures are pinned to one commit of `web-platform-tests/wpt`
  (`@wpt_revision` in `test/support/wpt.ex`). A change upstream cannot change
  the test results.
- `Web.ReadableStream.new/2` now recognizes `%{type: "bytes"}` sources,
  provisions byte-length queueing defaults, supports `get_reader(..., mode:
  "byob")`, and surfaces pending BYOB requests through
  `ReadableByteStreamController.byob_request/1`. The default high water
  mark of a byte stream is 0, as the Streams Standard specifies.
- `Web.Socket` lifecycle promises now use `Web.Promise.with_resolvers/0`
  instead of ad hoc mailbox wiring for external settlement.
- `Web.ReadableStream.new/2` now accepts explicit queueing options and
  inherits high-water-mark and strategy metadata from the underlying source
  when present.
- `Web.Dispatcher.TCP` now routes all body streaming through a dedicated
  bridge built on `Web.Socket`, pulling exactly on downstream demand instead
  of autonomously pumping the transport.
- `Web.Dispatcher.TCP` now normalizes request bodies before connect-time
  writes, accepting `nil`, binaries, iodata, `ReadableStream` bodies, and
  enumerable iodata while rejecting unreadable payloads with `TypeError`.
- `Web.Socket` readable streams and `ReadableStream.from/1` enumerable-backed
  streams now opt into reader-owner revocation, so reader death cancels the
  underlying producer path automatically.
- `Web.ReadableStream.tee/1` now provisions branch `TransformStream`
  readable-side strategy metadata explicitly so branch backpressure matches
  the configured buffer size.
- `use Web` now imports `structured_clone/1`, `structured_clone/2`, and
  `using/2`, and now aliases `Web.Symbol`.
- `Web.EventTarget` now exposes a public, opaque-ref interface for
  process-backed evented structs, with listener state delegated to
  `Web.Internal.EventTarget.Server` through `Web.Registry`.
- `Web.BroadcastChannel` now stores opaque refs instead of public pids,
  implements `Web.EventTarget.Protocol`, routes listener operations through
  the shared event-target server, and resolves runtime metadata through
  `Web.Registry`.
- `Web.BroadcastChannel` and `Web.MessagePort` now authenticate internal
  calls through `%Web.Internal.Envelope{}` values that carry the bearer token
  and `AsyncContext` snapshot together.
- `Web.BroadcastChannel.Dispatcher` now uses the shared `Web.Registry`,
  keeps adapter and governor lookups local, and starts partitioned registries
  when it has to bootstrap itself.
- `Web.BroadcastChannel.t/0` and `Web.MessagePort.t/0` now carry explicit
  typedoc-backed public type exports for docs and LSP autocomplete.
- `Web.ArrayBuffer` now uses detachable backing storage with stable
  identities and a persistent named ETS owner process so transferred
  buffers detach safely and concurrent buffer creation cannot lose the
  shared table.
- `Web.Blob`, `Web.File`, and `Web.Uint8Array` now carry stable identities
  so structured cloning preserves shared references across repeated
  appearances in a serialized graph.
- `Web.Platform.Test` now loads either JSON or JS WPT resources, caches raw
  JS sources, and derives case names from richer fixture metadata such as
  `description`.

- A listener, a task, and a `PerformanceObserver` callback that raise are
  logged with the metadata `:event` (a `Web.ErrorEvent`) and
  `:crash_reason`.
- With the event loop of a host, `Web.AbortSignal.timeout/1` aborts in a
  task of the event loop.
- The application starts one more process: the lock manager of the Web
  Locks API.
- A stream that is not in the transfer list raises `DataCloneError` with
  the message "A Web.ReadableStream cannot be cloned. Put it in the
  transfer list.", and the same for the two other streams.
- The byte streams (enqueue, BYOB read, respond),
  `Web.TextEncoder.encode_into/3`, and the writes of `Web.WebSocket` and
  `Web.WebSocketStream` refuse a resizable buffer, as WebIDL specifies with
  no `[AllowResizable]`.
- `Web.Uint8Array.byte_length/1`, `byte_offset/1`, and `length/1` give the
  current bounds of a view.
- The library compiles with no warning on Elixir 1.21.0-rc.0, and the tests
  pass there, and on Erlang/OTP 29.0.6 and 29.1.3. `Web.connect/2` examines
  the type of its options in the function body: the type checker of Elixir
  1.21 found a clause that no call reaches.
- The documents: the first page of HexDocs is `README.md`, and the modules
  are in groups (Fetch, Streams, URLs and data, Events and abort signals,
  Messages, Network, Cryptography, Promises and iterators, Locks, times,
  and the console, Errors). `CHANGELOG.md`, `CONTRIBUTING.md`, and
  `BENCHMARKS.md` are also pages. The package has a new description, and a
  link to this file. `mix docs` gives no warning.
- The CI has a job that runs the tests on the release `v0.1.0-rc.8` of
  BEAM.com (Erlang/OTP 29.1.2, Elixir 1.20.5, OpenSSL 4.0.3), with a fixed
  SHA-256. Only that job runs the tests of ML-KEM and ML-DSA: the OpenSSL
  of the runner does not give them. The newest job of the matrix also
  builds the documents with `--warnings-as-errors`.
- `Web.CompressionStream` and `Web.DecompressionStream` do not log each
  write, each flush, and each zlib failure when the logger metadata of the
  process has `web_runtime_observe: true`. No Standard has this log, and no
  document told about it.
- `use Web` also gives an alias to `Web.AggregateError`, `Web.Event`,
  `Web.GovernorToken`, `Web.PerformanceResourceTiming`,
  `Web.PerformanceServerTiming`, `Web.RangeError`, `Web.SuppressedError`,
  `Web.TransformStreamDefaultController`, and `Web.URLPattern`.
  `Web.SyntaxError` has no alias: the alias would hide the `SyntaxError` of
  Elixir.

### Removed

- **Breaking:** `Web.fetch/2` does not accept a `tcp:` URL or a remote of
  rclone (`remote:path`) now, as the Fetch Standard has no such scheme.
  Such a URL gives a network error (`Web.TypeError` with the cause
  `{:scheme_not_supported, scheme}`), and makes no connection. A name
  with `_`, such as `my_remote:path`, is not a scheme: `Web.Request.new/2`
  refuses it as a URL that is not valid. For a TCP connection, use
  `Web.connect/2`, the Sockets API of WinterTC. `Web.Dispatcher.TCP`,
  `Web.URL.rclone?/1`, and the field `kind` of `Web.URL` are removed.
  The entries above of this release for `tcp:` URLs and rclone remotes
  are for the versions before this removal.

### Security

- The setting `:url_pattern_match_limit` is also the limit for a pattern of
  `Web.URLPattern` that needs no backtracking. The time of such a match grows
  with the length of the input and with the count of the states of the pattern:
  a pattern of 1,000 characters needed seconds, and one with nested quantifiers
  needed minutes, for a path of 8,000 characters. A match that needs more steps
  raises `Web.RangeError`. An input can always use 32 steps for each byte, thus
  a long input is no error for a usual pattern.
- `Web.URL` composes the Hangul of a domain itself. `:unicode` of Erlang/OTP 29
  removes U+11A7 after a syllable with no final consonant: the domain then
  had the ASCII form of a different domain, and a request could go to a
  different host than the host of the text. `:unicode` also keeps a syllable
  decomposed after some code points (the issue 11889 of `erlang/otp`): the
  ASCII form was then not the form of a browser.
- The default `User-Agent` of `Web.fetch/2` and `navigator.userAgent`
  is only the name and the version of the package, for example
  "web/0.5.0". Before, it also told the versions of Elixir and
  Erlang/OTP: a request to a server on the Internet gave them to an
  attacker. The setting `:user_agent` gives another value.

- The key material of a `Web.CryptoKey` never goes to `inspect`, to a
  log, or to the message of an exception. The verification of an HMAC
  compares in constant time. An error of a decryption is an
  `OperationError` with no detail of the cause.
- A server that sends SETTINGS_ENABLE_CONNECT_PROTOCOL with the value 0
  after the value 1 causes a connection error of the type PROTOCOL_ERROR,
  as RFC 8441 specifies.
- The password of a proxy is never in a cause, an `inspect`, or a log
  line.
- The crash report and `:sys.get_status/1` of the processes of the library
  do not show the password of a URL or the value of the header fields
  `Authorization`, `Proxy-Authorization`, `Cookie`, and `Set-Cookie`. The
  text `"[REDACTED]"` takes their place, and the user name stays. The
  processes are the engines of `Web.WebSocket`, `Web.WebSocketStream`,
  and `Web.EventSource`, the shared HTTP/2 connection of an origin (the
  header fields of its requests and tunnels, and `set-cookie` in its
  dynamic table of HPACK), and the connection pool of an origin.
  `Web.WebSocket.url/1` does not change: the URL serializer of the
  Standard keeps the password.
- The error for a URL that is not valid does not show its password:
  `Web.WebSocket.new/2`, `Web.WebSocketStream.new/2` (also the errors for
  a different scheme and for a fragment), `Web.EventSource.new/2`,
  `Web.Request.new/2`, and `Web.Response.redirect/2`.
- The library does not read `HTTP_PROXY` in upper case ("httpoxy").
- A proxy URL that is not valid, or that has a scheme that is not `http:`,
  makes the connection fail. The connection does not go direct.
- The check of the host name of a certificate follows RFC 9525 for
  `Web.connect/2` and `fetch`. The wildcard character is permitted only as
  the complete first label, for one label: `*.example.com` is for
  `a.example.com`. As Erlang/OTP 29.2 and the CA/Browser Forum, two or
  more labels come after the wildcard, and the label of the wildcard has
  only letters, digits, `-`, and `_`: `*.com` is for no name. Thus the
  check gives the same answer on each version of Erlang/OTP. Before,
  `Web.connect/2` accepted a partial wildcard,
  such as `f*.example.com` for `foo.example.com`. A host that is an IP
  address matches only an entry `iPAddress` with the same bytes. Before,
  `fetch` compared the text of the host, thus it also accepted a text
  such as `127.1` for the address 127.0.0.1.
- The HTTP/1.1 response parser refuses the responses of request smuggling
  and response splitting (RFC 9112, section 11): `transfer-encoding` with
  `content-length`, `content-length` values that are not the same, a bare
  CR, a NUL, and a chunk line that is not valid.
- The HTTP/2 connection has a limit for each part that a server controls:
  a header block of 256 KiB in CONTINUATION frames, a decoded header list
  of 256 KiB (a small block of index references cannot fill the memory), a
  dynamic table of 4,096 bytes, an integer of HPACK of 5 bytes after its
  prefix, and a frame of 16,384 bytes. The answers to a flood of SETTINGS
  or PING frames go in one write for each message of the socket. The data
  of a response body that no reader took is one window of its stream at
  most, and a server that sends more than a window gets the error
  FLOW_CONTROL_ERROR. A server that refuses a request gets it 3 times at
  most.
- The HTTP/1.1 response parser has a cost that is linear in the size of a
  line that comes in many small reads. Before, a status line copied all
  its bytes again for each read: a status line of 256 KiB that came one
  byte at a time used the processor for 1 second (now 0.08 seconds), and
  each interim response could start a new status line. Now the bytes of
  the reads stay in a list until the line can end. The header lines, the
  chunk lines, and the trailer lines also use this list: their cost does
  not depend on an optimization of the runtime for the append of a
  binary.
- The HTTP/1.1 response parser has a cost that is linear in the number of
  the field lines `Connection` and `Transfer-Encoding`. Before, each line
  copied the list of the tokens of the lines before it: a header section
  of 256 KiB with 20,000 such lines used the processor for 0.5 seconds
  (now 0.01 seconds), and each interim response could send a new section.
- The HTTP/1.1 response parser has a cost that is linear in the number of
  the obs-fold lines of a field. Before, each line copied the value: a
  header section of 256 KiB with 65,000 such lines used the processor for
  0.12 seconds (now 0.016 seconds). The value does not change.
- A header name or a header value of an HTTP/1.1 response that is longer
  than 64 bytes is a copy, as on HTTP/2. Before, it was a part of the
  message of the socket: a header that a program kept also kept all the
  bytes of that message in memory, for example a part of the body. The
  parse of a small response takes approximately 0.1 µs more.
- A `content-length` of more than 19 digits makes a response malformed,
  on HTTP/1.1 and on HTTP/2 (RFC 9113, section 8.1.1). Before, the client
  converted a number of any length to an integer, and the error for a body
  of a different length on HTTP/2 changed that integer back to text: a
  value of 256 KiB used the processor for approximately 0.13 seconds for
  each stream. The text of that error does not have the length now.
- The dynamic table of the HPACK encoder of an HTTP/2 connection keeps a
  copy of each name and value. Before, it kept the strings of the request
  headers with no copy: a value that was a part of a larger binary, for
  example a header of a response, kept that binary in memory as long as
  the connection.
- The pieces of a response body that `fetch` keeps for a reader do not
  keep much more memory than their size. The pieces of one message of the
  socket are parts of that message, with no copy. When they have less
  than 1/4 of the bytes of the message, they become copies now. Before, a
  server could send a small piece in each large message, for example
  HTTP/1.1 chunks with long chunk extensions or small HTTP/2 DATA frames
  with other frames: with a slow reader, the limit of 64 KiB of the body
  then kept approximately 1,000 messages. In a test with chunks of 65
  bytes and chunk extensions of 64 KiB, the request kept 70 MB before and
  4 MB after: the pieces, and the message of the line that did not end.
- **Breaking:** a TLS socket from `Web.connect/2` or
  `Web.Socket.start_tls/1` verifies the certificate of the server and its
  host name. Before, the default was `verify: :verify_none`: the socket
  accepted each certificate, and a process in the network path could read
  and change the data. The trust store is the store of the operating
  system, or `cacertfile` or `cacerts` in the setting
  `config :web, tls_options: [...]`. To stop the verification, put
  `verify: :verify_none` in that setting.
- `Server-Timing`: an exponent of more than 9 digits in the value of `dur`
  is not converted to an integer. A server could send a long exponent, and
  the conversion took time that grows faster than the length.
- An HTTP/1.1 request with a body of known length and a
  `Transfer-Encoding` whose last coding is `chunked` has no
  `Content-Length`, as RFC 9112 (section 6.2) specifies: the body has the
  framing of the caller. Before, the request had the two header fields,
  thus a server and a proxy could find a different end of the body. For a
  body from a stream, the codings of all the `Transfer-Encoding` fields are
  one list (RFC 9110, section 5.3), a coding can have parameters (RFC
  9110, section 10.1.4), and `chunked` goes after the codings of the last
  field. Before, only the first field counted. The rules are the rules of
  Mint 1.12.
- A certificate of the trust store is a trust anchor of a TLS connection
  only when it is a CA certificate (basicConstraints with cA true) or a
  self-signed certificate, and when it is valid now. The certificate of the
  server is never a trust anchor. Before, the function `partial_chain` of
  `fetch`, `Web.connect/2`, `Web.WebSocket`, `Web.WebSocketStream`, and
  `Web.EventSource` accepted an end-entity certificate of `cacerts` or
  `cacertfile` as a trust anchor, also when it was the certificate of the
  server. Thus a holder of the key of a trusted end-entity certificate could
  sign a certificate for a different host. Now a server whose end-entity
  certificate is in the trust store, with no trusted CA, fails the
  verification: put its CA in the trust store. An entry of the trust store
  that does not decode is not a trust anchor, and does not cause an error.
  This is the class of defect of CVE-2026-144982 in Mint.
- A send of the HTTP client has a time limit: the setting
  `config :web, send_timeout: ms`, 30000 ms by default. Before, a server
  that did not read stopped a send with no limit. For example, a server
  that sent PING frames and did not read the acknowledgements stopped the
  shared HTTP/2 connection of its origin: the process did not answer its
  messages, and its requests did not end. Now the send fails, the
  connection closes, and its requests reject with `Web.TypeError`, with
  the cause `:timeout`. The shared HTTP/2 connection leaves the registry
  of its origin, thus the next request opens a new connection. A request
  whose send failed for the limit does not go again: a part of it can be
  on the network. The limit applies to `fetch`, `Web.EventSource`,
  `Web.WebSocket`, and `Web.WebSocketStream`. A socket of `Web.connect/2`
  has no limit. This is the class of defect of CVE-2026-143856 in Mint.
- PBKDF2 of `Web.SubtleCrypto` with an `iterations` of more than
  2147483647 (2^31 - 1) rejects the promise with an `OperationError`.
  Before, `:crypto` refused the count with an error that went out of
  `derive_bits/3` and `derive_key/5` as a raise: an attacker who controls
  the parameters (for example the `p2c` of a JWE with PBES2) could put the
  password of the key in a crash report, because the stacktrace of the
  error has the arguments of the call. Now each error of `:crypto` or
  `:public_key` in an operation rejects the promise with an
  `OperationError` with the fixed message "The operation failed.": a key,
  a password, or the data does not go to a stacktrace or to a log.
- The documentation of `Web.SubtleCrypto` ("The work of PBKDF2") and the
  README tell the work of PBKDF2 with a large count of iterations. The
  behavior does not change, and the library adds no limit below the limit
  of `:crypto`. The work increases with the count: the largest count of
  SHA-256 takes approximately 9 minutes. The operation runs in the calling
  process, and `:crypto` does the work on a dirty CPU scheduler for more
  than 100 iterations: the normal schedulers continue, but an exit signal
  does not stop the work, and some such calls at the same time stop the
  other work of the dirty CPU schedulers (for example the garbage
  collection of a large heap). Before, the documentation told only the
  limit of the count. An application that takes the count from data that
  it does not trust, for example the `p2c` of a JWE with PBES2, must set
  its own limit.
- An RSA key has a modulus of at most 16384 bits and a public exponent of
  at most 64 bits, as in the browsers (Chrome and Firefox have the same
  limit for the modulus). The import of a larger key in each format is a
  `DataError`, and its generation is an `OperationError`. Each part of an
  RSA private key must be less than the modulus (RFC 8017). Before, the
  import had no limit: one public key of 350 KB from an attacker cost 5
  seconds of processor time for each verification (77,000 times a normal
  verification), and the application paid it again for each signature.
  Now the import of that key is a `DataError` after 4 ms.
- The DER reader of the key formats refuses an object identifier of more
  than 128 bytes before it decodes the arcs. Before, the decode of a long
  arc had a cost that grows as the square of its size: one SPKI or PKCS #8
  key of 512 KiB from an attacker kept one processor busy for 49 seconds.
  Now its import is a `DataError` after 1 ms. Each step of the reader has
  a cost that is linear in the size of the data.
- The `inspect` output of a `Web.URL`, `Web.WebSocket`,
  `Web.WebSocketStream`, and `Web.EventSource` shows `"[REDACTED]"` in the
  place of the password of the URL, as the crash reports of the library
  do. Before, a log, a crash report of a process of the application that
  kept such a value in its state, or an `IO.inspect/2` showed the
  password. `Web.URL.href/1`, `to_string/1`, and `url/1` keep the
  password, as the Standards specify.
- The message of an error does not show a header value with credentials
  or the password of a URL. Before, `Web.Headers` gave the value of
  `Authorization`, `Proxy-Authorization`, `Cookie`, or `Set-Cookie` in the
  error for a value that is not valid, for example a value with a
  newline. Also, `Web.Request.new/2`, `Web.Response.new/2`,
  `Web.Response.redirect/2`, and `Web.Headers.new/1` gave an input of a
  wrong type in their messages, such as a charlist or a `URI` with a
  password, or a map of headers. Now the message has `"[REDACTED]"` in the
  place of a value with credentials, and gives the type of an input of a
  wrong type. An invalid URL in the `referrer` of a request has
  `"[REDACTED]"` in the place of its password.
- The `inspect` output of a `Web.Request` shows `"[REDACTED]"` in the
  place of the password of its referrer (the field `referrer` and the
  option `:referrer`), and the `inspect` output of a `Web.Response` shows
  it in the place of the password of its `url`. The `inspect` output of a
  `Web.Headers` shows it in the place of the password of each URL in a
  value of `location`, `content-location`, and `referer`, also of a
  relative URL such as `//user:secret@example.com/`, before it joins the
  values of a name. Thus the `Location` of `Web.Response.redirect/2`
  shows no password. The crash reports of the library do the same for
  these values. Before, a log, a crash report, or an `IO.inspect/2` of a
  request, a response, or headers showed the password. The fields and
  the getters keep the password, as the Fetch Standard specifies.
- The message of an error for a URL that is not valid shows no password
  after a tab or a newline in the scheme or in the slashes (the URL parser
  removes them), and no password after a `\` in the authority of a scheme
  that is not special. Before, `"ht\ttp://user:secret@host:99999/"` and
  `"foo://a\\b:secret@host:99999/"` showed `secret`.
- The lock manager of the Web Locks API adds a request to the queue of a
  name in constant time: the queue is a list with links. Before, each add
  copied the queue: an attacker who could make many requests for one name
  (for example a lock for each user) kept the lock manager of the node
  busy, and each lock operation of the node waited. 20,000 requests cost
  1.4 seconds, now 0.11 seconds. The grant order and the other steps do
  not change: `tla/WebLocks.tla` shows the add in constant time.
- The lock manager of the Web Locks API grants and releases a shared lock
  in constant time: it keeps the count of the shared locks of each name,
  and a map of the held locks. It also keeps the requests of each signal
  and of each client: an abort by a signal and the stop of a client read
  only their own requests. Before, each grant of a shared lock read all
  the held locks of its name, each release found its lock in a list, and
  each abort and each stop of a client read all the queues of the node.
  Thus an attacker who could hold many shared locks of one name kept the
  lock manager busy, and each lock operation of the node waited. 10,000
  shared locks cost 1.2 seconds for their grants and 2.1 seconds for
  their releases, now 0.10 and 0.06 seconds. With 20,000 other locks, 100
  aborts cost 67 milliseconds, now 8 milliseconds, and the stop of a
  client with 10 requests cost 1.8 milliseconds, now 0.02 milliseconds.
  The grant order, `steal`, `if_available`, the result of `query/0`, the
  sequence of the rejections of a steal, and the steps of an abort do not
  change. `tla/WebLocks.tla` has the count and the requests of each
  client, with the invariants `SharedCount` and `ClientIndex`.
- The lock manager of the Web Locks API does not stop at the stop of a
  client whose request waits behind its other request: the lock manager
  removes all the requests of the client before the next grant. Before,
  the remove of the first request could grant the lock to the second, and
  the lock manager stopped with a `KeyError`. Also, the abort of two
  requests with one signal, where the abort of the first grants the lock
  to the second, has no effect on the second, as an abort after the
  grant. Before, the lock manager stopped with a `MatchError`. After each
  stop, the supervisor started a new lock manager that knew no lock and no
  request of the node.
- The blob URL store keeps the URLs of each process in a second table.
  At the stop of a process, the store reads only the URLs of that
  process. Before, the store read all its table for each process that
  stopped: with 40,000 other entries, 500 stops kept the store busy for
  1.2 seconds, and each `create_object_url/1` and `revoke_object_url/1` of
  the node waited. Now 500 stops cost the same with 10,000 or 40,000
  other entries.
- The CI workflow gives the token of each job only the permission to read
  the repository. Each action of the workflow has a full commit SHA, not a
  tag, because a tag can move to a different commit.
- `Web.EventSource`: the field `retry` of an event stream does not convert
  a value of more than 10 digits (after its leading zeros) to an integer.
  Such a value gives 4294967295 ms, the longest reconnection time, as a
  shorter value that is larger than 4294967295 ms. Before, a server could
  send a value of more than approximately 1,262,000 digits: the
  conversion stopped the event source with `SystemLimitError`, with no
  event `error`, and the ready state stayed OPEN. The cost of the
  conversion also grew faster than the length: 1,000,000 digits used the
  processor for approximately 0.2 seconds.
- `Web.EventSource` waits before each new connection for 500 ms at least,
  the setting `config :web, event_source_min_reconnection_time: ms`.
  After a network error before the response, each next failed attempt in
  a row doubles the wait, up to the setting
  `config :web, event_source_max_backoff: ms` (60000 ms by default), as
  the exponential backoff that the HTML Standard permits. Before, a
  server that sent `retry: 0` and ended each body at once, or a server
  that closed each connection, got a new request with no wait: the event
  source used the processor and the network with no stop. In a test with
  `retry: 0`, 4 new connections took 4 ms before, and 2 seconds now.
  `tla/EventSource.tla` has the backoff, and its
  model check finds a wait with no backoff, a backoff with no limit, and
  a count that an open connection does not start again.
- `Web.EventSource` has a setting for the size of an event:
  `config :web, event_source_max_event_size: bytes`. A line of the stream,
  or the data of one event, that is larger than the setting fails the
  connection: the ready state becomes CLOSED, the event `error` fires, the
  connection closes, and the event source keeps none of its bytes. The
  default is `:infinity`, thus the behavior does not change: a server can
  send a line with no end, or an event with no end, that fills the memory
  of the event source. The data buffer of the parser is now one binary,
  with no list of the values of the fields `data`.
- `Web.WebSocket` and `Web.WebSocketStream` keep one pong at most in the
  writer, as RFC 6455 permits (section 5.5.3): a ping that comes while
  the pong waits gets the pong of the last ping, when the writer sent the
  pong before it. Before, the client wrote one pong for each ping: a
  server that sent pings and did not read the pongs filled the mailbox of
  the writer. In a test, 100,000 pings of 2 bytes gave 63,228 pongs that
  waited, and a writer of 19 MB; now no pong waits, and the writer has
  3 KB. `tla/WebSocket.tla` has the pong, and its model check finds a
  pong in the writer for each ping, and a ping that waits and gets no
  pong.
- The data of a WebSocket message in fragments is one binary: each
  fragment appends a copy of its bytes. Before, the client kept the
  payload of each fragment as a part of the read of the socket: a server
  could send a small fragment in each large read, and the message then
  kept all the reads in memory, far more than the limit of
  `web_socket_max_message_size`. In a test with a fragment of 65 bytes in
  each read of 64 KiB, 32 reads kept 2,065,620 bytes before, and 2,129
  bytes now. A message in one frame is a copy when its payload is less
  than half of its read.
- An empty continuation frame does not add to the memory of a WebSocket
  message. Before, each empty fragment added to a list, with no limit,
  because the size of the message did not change: 100,000 empty
  fragments (200,000 bytes) gave 4 MB of memory to the process. Now they
  give no memory.
- The WebSocket client makes the deflate context of `permessage-deflate`
  (approximately 256 KiB of zlib outside the heap) when it sends its first
  message. Before, each connection with the extension made it at the
  open: a server that accepted the extension on many connections that
  send no message used 275,869 bytes for each one. Now a connection with
  the extension and no send uses approximately 8 KiB more than a
  connection without it.
- The decoder of the WebSocket frames keeps the bytes of a frame that is
  not complete in one binary. Before, it kept a list of the reads: 20,000
  bytes of a frame that came one byte at a time used 967,344 bytes of
  memory (48 bytes for each byte). Now they use no more memory than their
  bytes.
- `Web.fetch/2` applies the rules of undici, the `fetch` of Node.js, to
  the header fields of the caller that change the framing or the
  connection of a request. Before, an application that copied a header
  of its user to a request let the user change the framing of the
  request on a connection of the pool (request smuggling, RFC 9112,
  section 11.2): a `Content-Length` that was not the length of the body,
  or `Transfer-Encoding: chunked` with a body in memory, made the server
  read a part of the body as a second request, and the answer to that
  request went to the next request of the application. On HTTP/2, a
  `Content-Length` of the caller went with a body of a different length.
  Now:
  - A `Content-Length` must be a decimal number, with each value the
    same. A body of a known length must have that length, and the request
    has one field. A request with no body can have only `0`. Else the
    fetch rejects with `Web.TypeError` (cause `:content_length_mismatch`
    or `{:invalid_request_header, "content-length"}`), and makes no
    connection.
  - A body from a stream with a `Content-Length` goes with no chunked
    coding, and the request counts its bytes. When the stream gives more
    or fewer bytes, the request rejects with the cause
    `:content_length_mismatch`, and its connection closes: on HTTP/1.1,
    it does not go back to the pool, and on HTTP/2, the stream gets
    RST_STREAM (RFC 9113, section 8.1.1). See `tla/RequestFraming.tla`.
  - `Transfer-Encoding`, `Keep-Alive`, `Upgrade`, and `Expect` give a
    `Web.TypeError` with the cause `{:invalid_request_header, name}`.
    Before, these fields went to the server: `Connection: content-length`
    told an intermediary to remove the `Content-Length` of the request,
    `Upgrade` could change the protocol of the connection, and
    `Expect: 100-continue` went with the body at once.
  - `Connection` can be only `close` or `keep-alive`. With `close`, the
    connection closes at the end of the response, and does not go back
    to the pool.
  The opening handshake of a WebSocket and the `CONNECT` of a proxy keep
  their fields: the rules are in `fetch`, not in the encoders.
- The option `:integrity` of `Web.fetch/2` checks the response body, as
  the step "main fetch" of the Fetch Standard and W3C Subresource
  Integrity specify. Before, the option had no effect: a server or a
  network path that changed a script or a package that the application
  checked with its digest was not found. Now the fetch reads the full
  body, and the promise fulfils only when the body matches a digest of
  the strongest algorithm of the metadata (`sha256`, `sha384`, or
  `sha512`, in base64 or base64url). Else the fetch rejects with
  `Web.TypeError` (cause `:integrity_mismatch`). A response with no body
  also gives this error. Metadata with no known algorithm gives no check.
- `Web.fetch/2` does not accept a `tcp:` URL or a remote of rclone now.
  Before, an application that gave a URL of its user to `fetch`, as for a
  webhook, let the user open a TCP connection to each host and port, also
  a bad port of the Fetch Standard or a service of the internal network,
  and send the request body to it (server-side request forgery). Now
  such a URL gives a network error, and makes no connection.
- A redirect to a URL with a user name or a password gives a network
  error (`Web.TypeError` with the cause `:redirect_credentials`). Before,
  the process of the request raised an exception: a server could write a
  crash report to the log for each fetch, and the fetch rejected with the
  text "The promise is not available" and no cause, thus the application
  could not tell a network error from a fault of its own code. A remote
  of rclone with a port that is not a number had the same crash. The
  library has no remote of rclone now.
- A redirect to a different origin removes a `Host` header field of the
  caller, as undici does, with `Authorization`, `Cookie`, and
  `Proxy-Authorization`. Before, the request to the new origin had the
  `Host` of the first origin: the server of the redirect got the name of
  an internal virtual host, and a shared host at the new address could
  send the request to the virtual host of the first origin. A request to
  the same origin keeps the `Host` of the caller.
- A host with one dot at its end (a fully qualified name of DNS, such as
  `internal.example.` or `localhost.`) is the same host as the name with
  no dot for the proxy rules: `no_proxy` and the rule that a host of the
  machine never uses a proxy. An entry of `no_proxy` with a dot at its
  end also matches the name with no dot. Before, a URL of a user with
  such a host went through the proxy, also for a host of `no_proxy`: for
  `http:`, the proxy got the full request in clear text, with its
  `Authorization` and `Cookie` fields, and for `localhost.`, the proxy
  connected to its own services on the loopback address. The entry `.`
  alone matches no host.
- The headers of a response have a cost that is linear in the number of
  the field lines, also when many lines have the same name. Before, each
  line copied the list of the values of its name: the cost grew as the
  square of the number of lines of one name, on HTTP/1.1 and on HTTP/2.
  In a test, a header section with 32,000 lines of one name cost 15
  million reductions, 18 times the cost of 4,000 lines (now 1.5 million,
  7.5 times), and each response could send a new section.
  `Web.Headers.new/1` with a list or a map of pairs has the linear cost
  also.
- A request that an HTTP/2 server takes back with a GOAWAY frame (the
  error `:unprocessed`) goes again 2 times at most, as a request that the
  server refuses: the same count, and the same wait (the setting
  `:refused_retry_delay`). Then the fetch rejects with `Web.TypeError`.
  Before, these new attempts had no limit when the server accepted a
  stream of the connection. A server that sent a GOAWAY frame with the
  last stream identifier 1 and then one with 0 on each connection kept the
  request in a loop with no end and no wait: 2,000 connections in 1.1
  seconds.
- A server cannot make the body that `fetch` keeps for a reader use much
  more memory than the limit of its bytes: 64 KiB on HTTP/1.1, and one
  window of the stream on HTTP/2. Before, the limit counted only the bytes
  of the pieces, and each piece cost approximately 100 bytes more. A body
  in HTTP/1.1 chunks of one byte kept 6.7 MB for one request, and a body
  in HTTP/2 DATA frames of one byte kept 20 MB. A DATA frame with no data
  uses no window, thus a server could send such frames with no limit: each
  one was a piece of the body (11 MB in a test), and started the receive
  timeout again. Now the adjacent pieces that are smaller than 1 KiB join
  into one binary, also across the messages of the socket. A DATA frame
  with no data gives no piece, and does not start the receive timeout
  again.
- The buffer of a socket of `fetch` for its reads (the option `buffer` of
  `inet`) is as large as the receive buffer of the system, and 256 KiB at
  most. Before, it was also as large as the send buffer of the system,
  approximately 4 MB on the loopback interface. The inet driver keeps this
  buffer for each socket, thus each idle connection of a pool kept 3.5 MB.
- The connection pool of an origin closes an idle connection after the
  idle time, and it stops after the idle time when it has no connection in
  use and no request that waits: the setting
  `config :web, pool_idle_timeout: ms`, 4000 ms by default. Before, a pool
  and its idle connections stayed with no limit of time. A server that
  sent redirects to many origins made `fetch` keep a process, a socket,
  and its memory for each origin: 8 fetches with 20 redirects each kept
  168 pools and 168 idle connections. When the node had no more file
  descriptors, each socket of the node failed. A request that comes to a
  pool at its stop asks again, and the next pool answers.
- The shared HTTP/2 connection of an origin closes after the same idle
  time when it has no stream and no request in its queue: no request, no
  tunnel of a WebSocket, and no response body that waits for its reader.
  Its process leaves the registry of the origin first, then it sends
  GOAWAY with NO_ERROR and the last stream identifier 0, closes the
  socket, and stops. Before, the process and its socket stayed while the
  server kept the connection open: 20 fetches from 20 HTTP/2 origins kept
  20 processes, 20 Registry keys, and 20 sockets with no limit of time.
  `:infinity` keeps the connection as before. A request that found the
  connection before its stop and comes to it after the stop goes on a new
  connection, and this new attempt does not count for the limit of 2 new
  attempts after a refusal or a GOAWAY frame. A request with a body from a
  stream also goes again: it starts to read the body only when the process
  of the connection took the request, which costs one more message for
  each such request. Before, the body started at once.
- A value of the setting `pool_idle_timeout` that is not a non-negative
  integer or `:infinity` rejects `fetch` with a `Web.TypeError` whose
  `cause` is an `ArgumentError`, and `Web.WebSocket.new/2` and
  `Web.WebSocketStream.new/2` raise `ArgumentError`. Before, the pool used
  the value with no check.
- The pool of an origin does not give an idle connection to a request when
  the server sent bytes on it with no request, or closed it, and the pool
  did not handle the message of the socket yet. The connection closes, and
  the request uses a different one. Before, the next request could read
  these bytes as the start of its response, for example a body that the
  server sent late after the response to a HEAD request.
- The parse of an `application/x-www-form-urlencoded` body by
  `form_data/1` does work that grows linearly with the size of the body.
  Before, the parse copied the list of the entries for each pair: a body
  of 120 KB with 40,000 pairs used 4 seconds of CPU, and a body of 1 MB
  about 5 minutes. A client could thus stop a server that called
  `form_data/1` on its body. Now the form gets its entries in one step.
  `Web.URLSearchParams.new/1` and a body in many small chunks also do work
  that grows linearly.
- The live parser of a `multipart/form-data` body does work that grows
  linearly with the number of parts. Before, the parser copied the list of
  the entries for each part, and searched the list for each call. It also
  hibernated after each call, and each hibernation collected all the
  entries: an iteration of a form with many parts did work that grew as
  the square of their number. Now the parser keeps the entries in an
  index, and hibernates only after 1 second with no message. The search
  for the end of a header section does not go back to its start for each
  chunk: a body in chunks of one byte also does work that grows linearly.
- A file part of a multipart body starts no process when no caller gets
  the file. Before, the parser started a file stream, with two processes,
  at the headers of each file part. A get that went past many file parts
  kept two processes for each part, until the stop of the owner of the
  form: a body of 68 KB with 1,000 empty file parts kept 2,005 processes,
  and a body of about 36 MB could fill the process table of the node. An
  iteration kept the stream of each complete file part that it went past.
  Now the parser makes the stream of a file only when a caller gets the
  file before the end of its part. A file part that a get goes past, and that no caller
  has, keeps its bytes in memory, in the file, as a file of the File API.
  The iteration stops the stream that it made when it goes past the file,
  also when the part is complete. Thus a parse keeps a bounded number of
  processes. `tla/FormDataParser.tla` has the properties
  `StreamOnlyForCaller` and `IterationStopsItsStream`, and the `Bug`
  values `"eager_stream"` and `"iteration_keeps_stream"`.
- The multipart parser has limits. A boundary of more than 70 bytes
  rejects `form_data/1` with `Web.TypeError`, as RFC 2046 and RFC 7578
  specify. Before, the parser took a boundary of any size, and kept the
  bytes of one delimiter from each chunk to scan them again. The header
  section of a part has 256 KiB at most: the limit of the header section
  of an HTTP/1.1 response. Before, a header section with no end kept all
  the body in memory. Now a larger section rejects `form_data/1` with
  `Web.TypeError`, and the parser does not wait for its end. The setting
  `config :web, form_data_max_header_size: bytes` changes the limit, and
  `:infinity` removes it.
- A part header of a multipart body that is not UTF-8 rejects
  `form_data/1` with `Web.TypeError`. Before, the parser process failed:
  the call got an exit, and the log got a crash report.
- The value of a field of a multipart body is the UTF-8 decode without
  BOM of its bytes, as the Fetch Standard specifies: each sequence of
  bytes that is not valid UTF-8 becomes U+FFFD, and a byte order mark
  stays as U+FEFF, as in browsers. Before, the value kept the bytes: a
  value that was not a valid string went to the code that expects text.
- The entries of a multipart body do not change with its chunks. Before,
  a "\r\n--" and the boundary with other bytes after it, in the value of
  a part, could make the parse fail when the body ended in the same
  chunk, also when the body was valid. Now the parser scans the rest of
  the chunk after the false delimiter, before it reads more.
- The percent-decode of the user and the password of a URL costs time
  that is linear in their size. The proxy (`Proxy-Authorization`) and the
  opening handshake of a `Web.WebSocket` or a `Web.WebSocketStream`
  (`Authorization`, after a 401) use the decoded value. Before, each byte
  copied all the bytes after it: a password of 256 KiB used the processor
  for 55 seconds before the request went. Now the decode takes 3 ms for
  that password.
- `Enum.into/2` of a `Web.FormData` costs time that is linear in the
  number of entries. Before, the `Collectable` of the form called
  `append/4` for each entry, and each call copied the list of the entries:
  20,000 entries used the processor for 1.1 seconds, and 40,000 entries
  for 4.6 seconds. An application that copies the entries of a request
  body into a new form did work that grew as the square of a number that
  the client controls: an urlencoded body of 120 KB has 40,000 entries.
  Now `Enum.into/2` keeps the new entries in reverse, and adds them in one
  step at the end: 40,000 entries take 5 ms. The result does not change,
  and the errors do not change. A live form still reads the rest of its
  body at the first entry, as `append/4` does. Each call of
  `Web.FormData.append/4`, of `Web.URLSearchParams.append/3`, and of
  `Web.Headers.append/3` still copies a list, because the struct is a
  value: their documentation tells this now, and names the function that
  takes many entries in linear time (`Enum.into/2`,
  `Web.URLSearchParams.new/1`, and `Web.Headers.new/1`).
- The setting `config :web, max_body_size: bytes` also limits the entries
  that the live parser of a `multipart/form-data` body keeps in memory for
  a later call: the value of each field that no caller asked for yet, and
  the bytes of each file that no caller got. A get of the last entry
  first keeps all the body before that entry, and a call reads all the
  fields up to the next file part. The limit applies to
  `Web.Request.form_data/1` and `Web.Response.form_data/1`: the call that
  reads more than the limit rejects with `Web.TypeError`, and each process
  of the parse stops. The behavior does not change, and a new test makes
  sure of it. The default stays `:infinity`: with no setting, the parser
  can keep in memory up to the size of the body. Before, the documentation
  of `Web.FormData` and the README did not tell this.
- A response with more than 5 content codings is a network error: `fetch`
  rejects with `Web.TypeError`, and the cause is
  `:too_many_content_codings`. The count includes the codings of all the
  `Content-Encoding` fields, also codings that the library does not know.
  The setting `config :web, max_content_codings: count` changes the
  limit. Before, a server could send a head with thousands of codings: the
  client made a decoder for each coding, for example 199 MB for 2,000
  `zstd` decoders, and the work of each pull grew with the square of the
  number of codings. The parse of the header now stops at the first coding
  after the limit, thus its time is linear in the size of the header. This
  is the limit of curl (CVE-2023-23916).
- The decoder of `zstd` refuses a frame with a window larger than 8 MiB,
  as RFC 9659 (section 3) specifies for HTTP: a read of the body rejects
  with `Web.TypeError`. Before, the decoder accepted the window of 128 MiB
  of the module `:zstd`. A server could send a frame of a few bytes that
  made the client keep 135 MB, and 1 GB with 8 `zstd` codings.
- Each stage of the content decoder makes output only when the next stage
  or the reader takes it, and one pull of the decoder does a limited
  quantity of work, whatever the number of codings. A pull that did its
  work and has no output gives the next pull to a message of the process
  of the request. Thus the process answers an abort, a cancel, and the
  time limits between two pulls, and it does not read its socket, or give
  credit on a shared HTTP/2 connection, while the decoder has work. Before,
  a body of a few hundred bytes with the codings `gzip, br` could make the
  client decode 64 MiB that the coding `gzip` dropped in one pull, with no
  answer to an abort. `Web.DecompressionStream` has the same rules. The
  specification `tla/DecoderWork.tla` has the design.
- The brotli decoder in Elixir gives the error of data that is not valid
  for a meta-block with more commands than the block count of a category
  with one block type. Before, it raised `KeyError`: `fetch` gave the
  error to the reader with no clear cause, and a `Web.DecompressionStream`
  errored with `KeyError`. Now each exception of the decoder is data that
  is not valid: `fetch` and `Web.DecompressionStream` give `Web.TypeError`.
- The setting `config :web, max_body_size: bytes` limits the decoded body
  of a read of all the bytes: `array_buffer/1`, `blob/1`, `bytes/1`,
  `form_data/1`, `json/1`, and `text/1` of `Web.Request` and
  `Web.Response`. A larger body rejects the read with `Web.TypeError`, and
  the read cancels the body: the connection closes, and the decoder stops.
  The default is `:infinity` (no limit). A read of the body stream has no
  limit, because it has backpressure. A small compressed body can expand
  much: 75 bytes of brotli give 80 MiB. Before, the reads had no limit.
- The host parser of `Web.URL` costs O(n log n) time for a label of n code
  points. Before, the Punycode encoder of the dependency `idna` read all
  the label for each different code point: a host of one label of 16,000
  different code points used the processor for 1.2 seconds (now 0.1
  seconds), and a server could send such a host in the field `location` of
  a redirect. The library has its own Punycode encoder and decoder (RFC
  3492) now, with the same results. The URL Standard does not limit the
  length of a label, thus the parser does not refuse a long label. A label
  whose Punycode number is more than 2^32 - 1 makes the host not valid, as
  RFC 3492 specifies. Before, the parser stopped with an exit.
- The percent-encoding of a URL costs linear time. Before, each "%" with
  no two hex digits after it made a copy of the rest of the input: a URL
  with 256,000 "%" signs used the processor for 0.85 seconds (now 0.06
  seconds), and a server could send such a URL in a redirect. Also, a "%"
  and one hex digit before a code point that is not ASCII do not stop the
  encoding of that code point, in the path of a URL with an empty host and
  in an opaque host: `foo://%1é/` is `foo://%1%C3%A9/` now, as the URL
  Standard specifies.
- The removal of the dot segments of a URL path costs linear time. Before,
  each segment made a copy of the list of the segments: a relative URL of
  100,000 segments used the processor for 54 seconds (now 0.1 seconds).
  Also, a Windows drive letter `C|` that is the first segment of a file URL
  stays after `..`, as the URL Standard specifies: `file:///C|/..` is
  `file:///C:/` now (before `file:///`), and `file:///1:/..` is `file:///`
  (before `file:///1:/`).
- A number with very many digits in a URL or in a `Web.URLPattern` gives
  the failure of the Standard: a part of an IPv4 address (decimal, octal,
  or hexadecimal) or a port with more digits than a valid value has, after
  the leading zeros. Before, the parser converted all the digits to an
  integer: the cost grew faster than the length, and a number of 2,000,000
  digits raised `SystemLimitError` in the process of the caller. Also, the
  setters `port` and `host` of `Web.URL` remove the leading zeros of the
  port: `"0081"` is `"81"`, and `"0080"` for `http:` is the default port
  (`""`).
- A match of `Web.URLPattern` costs time that is linear in the length of
  the input: the regular expressions match with a Pike VM. Before, `:re`
  (PCRE2) backtracked: a usual pattern such as `"/:name.:ext"` cost
  quadratic time on a path of many dots, and a regular expression group
  with nested quantifiers such as `"/((?:a+)+)"` cost exponential time. At
  the step limit of PCRE2, `test/3` gave `false` and `exec/3` gave `nil`,
  also for an input that matched. Now a regular expression with a
  backreference, a lookaround, a string in a class, or a quantifier with a
  large count uses `:re` with the step limit of the setting
  `config :web, url_pattern_match_limit: steps` (1,000,000 by default),
  and a match that needs more steps raises `Web.RangeError`. The groups are
  the groups of ECMAScript: each iteration of a quantifier clears the
  groups in it (`(?:(a)|b)+` on `"ab"` gives no group 1, before `"a"`), and
  `^` and `$` with the modifier `m` find each line terminator of ECMAScript
  (before only the line feed).
- The compile of a `Web.URLPattern` costs linear time in the count of its
  groups. Before, each group looked for its name in the list of all the
  parts: a pattern of 4,000 groups used the processor for 0.26 seconds.
- A request of `fetch` has a time limit for its full response head: the
  new setting `config :web, headers_timeout: ms`, 300000 ms by default, as
  `headersTimeout` of undici. The time starts when the request (with its
  body) is on the network, and ends when the final head is complete. An
  interim response (1xx), a part of the head, a CONTINUATION frame of
  HTTP/2, and a new attempt of the request do not start it again. At the
  limit, `fetch` rejects with `Web.TypeError` and the cause
  `:headers_timeout`: the connection closes, or the stream of a shared
  HTTP/2 connection gets RST_STREAM CANCEL. Each request of a redirect has
  its own limit, as in undici. The body has the receive timeout only.
  `:infinity` removes the limit, and a value that is not a positive
  integer or `:infinity` rejects the fetch. Before, only the setting
  `:receive_timeout` applied, and each message of the network started it
  again: a server that sent an interim response (for example `102
  Processing`) or one byte of the head before each end of the time kept a
  request with no response for as long as it wanted. With a receive
  timeout of 300 ms, eight `102` responses gave a `200` after 1.7 s. Now
  the limit of the head also applies to the opening handshake of
  `Web.WebSocket` and `Web.WebSocketStream` (with the receive timeout, the
  shorter time is the limit), also on a tunnel of RFC 8441, to the answer
  of a proxy to `CONNECT` (`{:proxy, :headers_timeout}`, also with
  `connect_timeout: :infinity`), and to each fetch of `Web.EventSource`.
  The specification `tla/HeadersTimeout.tla` has the design.
- `Web.connect/2` parses the host of the address with the host parser of
  the URL Standard, in each form of the address: the text `"host:port"`,
  the map, and the keyword list. A host that the parser refuses raises a
  `SocketError`, and the socket connects to the host that the parser gives
  (`"Example.COM"` is `"example.com"`). Before, the map and the keyword
  list accepted each binary, and the text accepted each byte before the
  first `:`: with a proxy for `:tcp`, a host with CR and LF put header
  lines and a second request in the request `CONNECT`, before the header
  `Proxy-Authorization` with the credentials of the proxy. The request
  `CONNECT` of the proxy also refuses a host with CR, LF, NUL, or a space
  (`{:proxy, :invalid_host}`), as a second guard. (audit M-4)
- The setting `config :web, event_source_max_event_size: bytes` has the
  default 67108864 (64 MiB), the same as the default of
  `web_socket_max_message_size`. A line of the stream, or the data of one
  event, that is longer fails the connection, and the event source keeps
  none of its bytes. Before, the default was `:infinity`: a server that
  sent a line with no end grew the memory of the node with each byte (a
  line of 128 MiB took 138.6 MiB). `:infinity` stays a valid value. (audit
  M-2)
- `fetch` of an `http:` or `https:` URL refuses more than one field
  `Host`, and a value that is not a host with an optional port (RFC 9112,
  section 3.2, and RFC 9110, section 7.2): the fetch rejects with
  `Web.TypeError` and the cause `{:invalid_request_header, "host"}`, and
  makes no connection. Before, the server got each field as the caller
  gave it, for example `host: a.example` and `host: b.example`, or
  `host: a.com/x`: a proxy in front of the server and the server could
  route the request to different hosts. (audit L-4)
- `Web.URL.create_object_url/1` of a file of a live form reads the stream
  of the file one time, under the setting `max_body_size`, and the URL
  gets a file with these bytes, as a blob of the File API has bytes that
  do not change. Each fetch of the URL gives the same bytes, and
  `Content-Length` is their size. A stream that a reader read before, a
  stream that fails, and a larger file raise `Web.TypeError`. Before, the
  URL kept the stream: the first fetch gave `content-length: 0` with all
  the bytes of the file (300,000 bytes in the test), the second fetch gave
  no bytes, and the fetch read all the file into the memory of its caller,
  with no limit. (audit L-22)
- A value of a `Range` header of a `blob:` URL with more than 19 digits
  after its leading zeros counts as 10^19, which is larger than the size
  of each blob, as the limit of a `Content-Length` of HTTP/1.1. The
  response is the response of the Fetch Standard: only the text of
  `Content-Range` for such a suffix length has 10^19 in the place of the
  length. Before, a value of 2.1 million digits raised `SystemLimitError`
  out of `Web.fetch/2`. A suffix length larger than the blob, and
  `bytes=-0`, keep the result of the steps of the Standard (`bytes=-15` of
  10 bytes gives `bytes -5-9/10` and the last 5 bytes). (audit L-23)
- The integrity metadata of `fetch` makes one digest of the body for the
  items of the strongest algorithm, and compares each item with it. Before,
  each item made the digest again: 400 items against a body of 1 MB took
  523 ms, and now 2 ms. (audit L-25)
- The `inspect` output of a `Web.Request` and a `Web.Response`, and the
  report of a process that keeps one, show `"[REDACTED]"` in the place of
  the source of the body and of the bytes of a body in memory. Before, a
  body such as `password=...` showed in full, two times for a request.
  The values of the header fields `X-API-Key`, `API-Key`, and
  `X-Auth-Token` get the fixed text too, as the values of `Authorization`
  and `Cookie`, in the `inspect` output of `Web.Headers`, in the reports,
  and in the messages of errors. The error of
  `Web.URL.create_object_url/1` for an object that is not a blob gives the
  type of the object, not its value. (audit L-26)
- A redirect that is not 303, for a request with a body from a stream, is
  a network error with the cause `:redirect_stream_body`, as step 11 of
  "HTTP-redirect fetch" of the Fetch Standard specifies. Before, a 301 or
  a 302 for `POST` changed the method to `GET` first, and the redirect
  continued with no body. undici also checks the body first. (audit L-37)
- A redirect response with two `Location` fields or more is a network
  error with the cause `:redirect_invalid_location` in the mode
  `"follow"`, and `:redirect_error` in the mode `"error"`, as before.
  Before, `fetch` followed the first field. The Fetch Standard gives
  failure for two values of a field that has one value ("extract header
  list values"). The mode `"manual"` gives the response, as before.
  (audit Informational 1)
- The documentation of `Web.fetch/2`, `Web.connect/2`, `Web.Socket`, and
  the README tells the limits for an untrusted URL or address: a redirect
  to a different origin keeps the header fields of the caller (but
  `Authorization`, `Cookie`, `Host`, and `Proxy-Authorization`) and the
  body of a 307 or a 308; `redirect: "manual"` gives the redirect response
  as it comes, not an opaque-redirect response; there is no guard against
  SSRF, and a look-up at the connect permits DNS rebinding; with
  `proxy: :system`, a loopback host does not use the proxy, but a proxy URL
  in the setting sends a loopback host through the proxy; `Web.connect/2`
  has no limit of ports or addresses, as the Sockets API of WinterTC.
  (audit L-15, Informational 2, 3, and 6, and second-pass Informational 4)
- The import of an RSA key with a modulus of less than 512 bits is a
  `DataError` in each format (`"spki"`, `"pkcs8"`, and `"jwk"`), as in
  Chrome (BoringSSL). The generation had this limit already. Before, the
  import took each size: a 12-bit key (n = 3233) was a valid key. This is
  a hardening against weak keys, not a fix of an attack: the audit told
  that a party that gives a JWK or an SPKI with a small modulus can forge
  signatures, but such a party has the private key already, and can sign
  with a strong key too. The limit stops an application that takes a key
  from a different party from the use of a key that each party can
  factor. (audit L-9)
- `Web.SubtleCrypto.unwrap_key/7` with the format `"jwk"` reads the JSON
  text as `JSON.parse` does, as the steps "parse a JWK" of the Standard
  specify: when an object has a member two times, the last member wins,
  as in Node.js. Before, the first member won: the text
  `"ext":true,"ext":false` unwrapped as an extractable key, where a
  browser refuses it, and a repeated `key_ops` or `k` gave other usages
  or another key than a browser gives. `import_key/5` takes a map, thus
  it has no repeated members. Text after the JSON value is a `DataError`,
  as before. (audit L-20)
- A base64url member of a JSON Web Key with the padding `=` is a
  `DataError`, as in Chrome and Firefox (RFC 7515, section 2). Before,
  the padding was optional: one key had two texts, and a check that
  compares the texts of the members (a list of refused keys, or a cache
  key) did not find the second text. The unused bits of the last
  character can still be other than zero, as RFC 4648, section 3.5,
  permits and as Node.js accepts: the export gives the text with zero
  bits. (audit L-21)
- The documentation of `Web.SubtleCrypto` and the README tell two more
  costs that have no limit. The length of a result of PBKDF2 (at most
  2^32 - 8 bits, approximately 512 MiB) multiplies the work of the
  iterations: 1,000 iterations of SHA-256 for 512 MiB take approximately
  one hour. `generate_key/3` of HMAC with a large `length`, and
  `derive_key/5` with PBKDF2, make a key of up to approximately 512 MiB.
  The behavior does not change: the Standard gives no limit. Before, the
  documentation told only the cost of the count of iterations. An
  application that takes the count or a length from data that it does not
  trust must set its own limit. (audit L-10)
- The documentation of `Web.CryptoKey` and the README tell that
  `extractable` and `usages` are checks of the API only: each process of
  the node that has a key can read its field `material`, and
  `inspect(key, structs: false)` shows it. Before, the documentation told
  only that the material does not go to `inspect`. The examples of
  `Web.SubtleCrypto.encrypt/3` and `supports/3` use a random IV, and the
  documentation of `encrypt/3` tells to use a new IV for each encryption.
  Before, the examples had an IV of zero bytes, which a reader can copy.
  (audit, informational 8 and 9)
- A length argument of `Web.ArrayBuffer` that is larger than the new
  setting `config :web, max_array_buffer_length: bytes` (4294967296, 4
  GiB, by default) raises `Web.RangeError`, as the step
  CreateByteDataBlock of ECMAScript specifies for an allocation that is
  not possible: `new/1` and `new/2` with a length, `resize/2`, and
  `transfer/2` and `transfer_to_fixed_length/2` with a new length. The
  buffer does not change. Before, each length up to 2^53 - 1 went to
  `:binary.copy/2`, and a failed allocation stopped the node with "Cannot
  allocate N bytes of memory" (`erts_alloc_enomem`): one untrusted length
  stopped all the processes of the node. A buffer from a binary and the
  maximum length of a resizable buffer have no such limit. Also,
  `transfer/2` and `transfer_to_fixed_length/2` do ToIndex of the new
  length first, as ECMAScript specifies: a negative length or a length
  above 2^53 - 1 raises `Web.RangeError`, also for a detached buffer.
  Before, a negative length raised `Web.TypeError`, and a length of 2^64
  raised `SystemLimitError`. `new/2` also does ToIndex of the length
  before the check of the maximum length: `new(2 ** 60, max_byte_length:
  1)` gives the RangeError of ToIndex. (audit L-14)
- With `verify: :verify_peer` (the default) and
  `server_name_indication: :disable` in `config :web, tls_options: [...]`,
  a TLS connection (`Web.fetch/2`, `wss:` of `Web.WebSocket`, and
  `Web.connect/2`) now checks the host name in the certificate of the
  server. Before, `:ssl` did not check the
  host name without a server name, and the connection accepted each
  trusted certificate for each host: a man in the middle with a valid
  certificate for a different name could read the traffic. Now the library
  does the check of `:ssl` (`:public_key.pkix_verify_hostname/3`, with the
  option `:customize_hostname_check`) in a function of the option
  `:verify_fun`. A function `{fun, state}` of the setting gets the result
  of the check, as `:ssl` gives it. The handshake still has no server
  name. The library does not raise a `Web.TypeError` for the two options
  together: the error would stop the process of the request. The docs of
  `Web.Socket` and the README now tell this. (audit L-19)
- The HTTP server of `examples/demo.exs` and the servers of three tests
  (`test/tla/decoder_work_conformance_test.exs`,
  `test/web/fetch_content_encoding_test.exs`, and
  `test/security/decoding_test.exs`) now listen only on 127.0.0.1, as
  the other servers of the repository. Before, they listened on all the
  network interfaces: a host of the same network could connect while
  the demo or the tests ran, and the path `/slow` of the demo sends
  bytes with no end. (audit L-16)
- The cache of `deps/` in CI has no `restore-keys`, and its key has the
  job, and the versions of Erlang/OTP and Elixir (or the release of
  BEAM.com). Before, a run without a cache of its `mix.lock` restored the
  newest `deps/` of each `mix.lock`, from each job: a bad cache from one
  run on a trusted branch went to the later runs of all the jobs. Now
  only the same `mix.lock`, job and versions restore a cache. Also, each
  step `actions/checkout` has `persist-credentials: false`: the token of
  the job is not in `.git/config` for the later steps. No later step
  needs it: `mix deps.get` gets a public repository, and
  `mix coveralls.github` reads the variable `GITHUB_TOKEN`. (audit L-17,
  and Informational 12)
- The docs tell two limits of trust. The moduledoc of `Web.Performance`
  says that the table of the resource timing entries is public: each
  process of the node can read the entries, and an entry has the full URL
  of the request, also its query (audit, Informational 4). The moduledoc
  of `Web.BroadcastChannel`, the README, and
  `examples/cluster_auth_sync.exs` say that a channel trusts each
  connected node: a process of a connected node can send each message,
  with each `origin`, and the queue of a channel has no limit (audit,
  Informational 7). The behavior does not change.
- `examples/streaming_upload_proxy.exs` encodes the field `destination`
  of the client as one path segment, as `encodeURIComponent`, and refuses
  `""`, `"."`, and `".."`. Before, the field went into the path of the
  upstream request with no encoding: a value such as `"../admin?x=1"`
  changed the path and the query (audit, Informational 11).
  `examples/smtp_client.exs` now says that `SMTP_VERIFY=none` stops the
  verification of the certificate for each new TLS connection of the
  node, not only for its socket: the setting `:tls_options` is for the
  node, and `Web.connect/2` has no option for one connection (audit,
  Informational 10).
- The test dependency `accord` has a fixed commit (`ref:`) in `mix.exs`,
  in the place of the branch `feat/native-tla-checker`. Before,
  `mix deps.update accord` got each new commit of the branch. Now only a
  change of `:ref` in `mix.exs` changes the code. The commit is the same
  as before: 8de06a28c098800ccb57e203b8e199c9dec106d6. (audit,
  Informational 13)
- A form from `Web.Request.form_data/1` or `Web.Response.form_data/1` of a
  `multipart/form-data` body gets a new random boundary, as a form from
  `Web.FormData.new/0`. Only the parser uses the boundary of the body.
  Before, the form kept the boundary of the sender, and the encoder used
  it again when a server sent the form on (`fetch`, `Web.Request.new/2`,
  or `Web.Response.new/2`). The encoder writes each line end of a value as
  CR LF: thus a value with the line `--` and the boundary became a
  delimiter, and the next server got a field that the sender added, for
  example `role=admin`. Now the value stays one value. (audit M-1)
- `Web.Request` and `Web.Response`: a byte above 0x7F that is not UTF-8
  in the header `Content-Type` does not raise. RFC 9110 permits these
  bytes (obs-text), and the MIME Sniffing Standard parses each byte as one
  code point. Before, `Web.MIME` raised `ArgumentError`, and `blob/1`,
  `form_data/1`, and the other body methods raised it in the caller for a
  body of 64 KiB or less: one byte from a server or a client stopped the
  process. Now the parser takes each binary, and the serialization gives
  the same bytes. A parameter with such a byte stays, and the type of
  `blob/1` is then `""`, as the constructor of `Web.Blob` gives. An
  exception of the conversion of a body in the caller now rejects the
  promise, as in the process of a promise. (audit M-18, L-5)
- `form_data/1` of a `multipart/form-data` body takes the boundary from
  the parameters of the MIME type: the first parameter `boundary`, as the
  Fetch Standard specifies. Before, a regular expression on the
  serialized type found `boundary=` also in the quoted value of an other
  parameter: `x="a;boundary=EVIL"; boundary=REAL` gave the boundary
  `EVIL"`, but Node.js and the Standard use `REAL`. The boundary is also
  the value of the parameter with no change: a space at the start of a
  quoted value stays (before, the parser removed it), and a boundary that
  ends with a space rejects with `Web.TypeError`, as RFC 2046 specifies.
  (audit L-1)
- The MIME type parser treats a backslash as an escape only in a value in
  quotation marks, as MIME Sniffing, section 4.4, specifies. Before,
  `multipart/form-data; x=a\;boundary=EVIL` had no boundary here, but
  Node.js reads `boundary=EVIL`: a filter in front of the server and this
  library read two different boundaries. (audit L-28)
- `form_data/1` compares the essence of the MIME type, as the steps
  "package data" of the Fetch Standard specify. Before, each type that
  started with `multipart/form-data` or
  `application/x-www-form-urlencoded` was a form, for example
  `multipart/form-dataX` and `application/x-www-form-urlencodedjunk`. Now
  these reject with `Web.TypeError`. (audit L-29)
- The parser of `multipart/form-data` ignores the parameter `filename*`
  (RFC 8187), as RFC 7578, section 4.2, and the Fetch Standard specify. A
  part with only `filename*` is a field. Before, `filename*` won over
  `filename`, and its percent-decoded bytes became the name of the file
  with no check: a filter that examined `filename="cat.jpg"` passed, and
  the application got `../../app/shell.php`, a NUL, or bytes that are not
  UTF-8. The documentation of `Web.FormData` now says that a file name
  comes from the sender, and that the parser does not examine it. It also
  gives three rules of the parser that are different from some other
  parsers: the last copy of a part header wins, transport padding after a
  boundary in the middle of the body is data, and a name decodes only
  `%0A`, `%0D`, and `%22`. (audit L-2, first pass Informational 18)
- `Headers.append/3`, `URLSearchParams.append/3`, and `FormData.append/4`
  have a constant time. Before, each call copied the list of the values,
  the pairs, or the entries: a loop of 40,000 calls with one name took
  about 4 s, and four times the calls took about twelve times the work.
  Now a loop of 40,000 calls takes less than 40 ms, and its work is linear
  in the number of calls. The sequence of the entries, the results of the
  other functions, and the output of `inspect/2` do not change. (audit
  L-24)
- `Web.URLSearchParams` converts each name, value, and query string to a
  `USVString`, as Web IDL specifies: bytes that are not UTF-8 become
  U+FFFD. Before, `append(params, "a", <<0xFF>>)` kept the byte, and
  `to_string/1` gave `a=%FF`, but `new(<<"a=", 0xFF>>)` gave U+FFFD: two
  parts of an application read different values from the same input. Now
  the two give `a=%EF%BF%BD`. The conversion of a query string occurs
  before the parse, as in the constructor of the URL Standard.
- A read of all the bytes of a `fetch` response (`text/1`, `json/1`,
  `bytes/1`, `array_buffer/1`, `blob/1`, and a fetch with `:integrity`)
  stops the body when the process of the read stops, for example because
  its caller stopped: the connection closes. Before, the process of the
  request did not monitor the process of the read, and read the full body
  into its memory with no backpressure for no reader: a server that sent
  quickly put 37.6 MB in the process 6 seconds after the stop of the
  caller, and a server that sent a byte now and then kept the process and
  its socket for as long as it wanted. Now the process of the request
  reads one message of its socket at most after that stop. The
  specification `tla/ResponseBody.tla` has the design (audit H-4).
- A request of `fetch` that waits for a connection of the pool of its
  origin has a time limit, the new setting `config :web, pool_timeout: ms`
  (300000 ms by default, `:infinity` for no limit). At the limit, the
  fetch rejects with `Web.TypeError` and the cause `:pool_timeout`. Before,
  the wait had no limit: a server that kept the 25 connections of its
  origin with slow bodies kept each other request of the origin, and the
  26th fetch still waited after 8 s. Now, with `pool_timeout: 3000`, it
  rejects after 3 s. The specification `tla/ConnectionPool.tla` has the
  design (audit L-3).
- A request of `fetch` that waits for a connection of a pool that stops
  with a failure, for example at the stop of the application, rejects with
  `Web.TypeError` and the cause `{:connection_process_stopped, reason}`.
  Before, the process of the request failed with `ArgumentError` when it
  stopped its wait, and the caller got an error that told that the promise
  is not available. The specification `tla/ConnectionPool.tla` has the
  design (found in the check of audit L-3).
- A request of `fetch` on an idle connection of the pool that the server
  closed goes again one time at most, and a request with a method that is
  not idempotent (RFC 9110, section 9.2.2: not GET, HEAD, OPTIONS, PUT, or
  DELETE) goes again only when no byte of it went on the network. Before,
  each method went again after each such failure, also after the server
  read the request: with 25 idle connections that the server closed after
  it read the request, one POST came to the server 26 times. Now it comes
  one time, and the fetch rejects with `Web.TypeError`. A GET comes 2
  times at most. A request that an HTTP/2 server did not process (RFC
  9113, section 8.7) goes again as before. The specification
  `tla/RequestRetry.tla` has the design (audit M-3).
- An HTTP/2 connection uses a SETTINGS frame with many values of
  SETTINGS_INITIAL_WINDOW_SIZE in a time that grows with the values plus
  the streams. Before, each value changed the window of each stream: one
  frame of 16 KB has 2,730 values, and 4 such frames on a connection with
  400 streams took 611 ms of the process and 87.8 million reductions. Now
  they take 14 ms and 0.3 million reductions. The client still checks
  each value in its sequence (RFC 9113, sections 6.5.3 and 6.9.2), and
  changes the windows one time (audit L-13).
- `fetch` with `redirect: "error"` rejects for each response with a
  redirect status (301, 302, 303, 307, or 308), also when the response has
  no `Location`, as "HTTP fetch" of the Fetch Standard and undici do.
  Before, such a response with no `Location` fulfilled the promise (found
  in the check of audit Informational 1).
- `Web.FormData.append/4` and `Web.FormData.set/4` convert the name, a
  value that is not a blob, and the file name to a USVString, as Web IDL
  specifies: a sequence of bytes that is not valid UTF-8 becomes U+FFFD.
  Before, the form kept the bytes, and its encoding sent bytes that are
  not UTF-8, which a parse of the body changed to U+FFFD. Now `append/4`
  and a parse give the same entries, as `Web.URLSearchParams` does (found
  in the check of the audit item about non-UTF-8 text).
- Only the controller can abort a signal of `Web.AbortController.new/0`,
  and only a source can abort a signal of `Web.AbortSignal.any/1`. Before,
  each process with the signal could abort it with a message to its
  process, with a reason that it selected. Now each message that changes
  the state of a signal, or of the store of an event target, has a
  reference that only the right process knows, or comes from a monitor of
  that process: an abort, the end of an abort, an unsubscribe, and a message
  `:DOWN`. Before, a wrong message `:DOWN` removed the listeners of a live
  process, a wrong message `:abort_done` stopped a signal before its
  listeners ran, and a stray message stopped the store of an event target.
  Now the signal and the store ignore each message that they do not know,
  and a message `:timeout` from a different process does not stop the store
  before the end of the linger time. The node has no trust boundary between its
  processes: these rules make the processes robust against a wrong
  message, not against a process that wants to do harm (audit second-pass
  Informational 3).
- `Web.AbortSignal.timeout/1` costs the same time and memory for each
  signal. Before, each new signal kept the list of the earlier timeouts of
  its process, and the process looked at each earlier timeout: 4,000
  timeouts of one process took 570 ms and 174 MiB. Now the signal is a value
  with its end time, and has no timer while nothing waits for its abort. One
  server for each process keeps the timeouts of the other signals in a tree,
  in the sequence of their end times, with one Erlang timer for each timeout:
  4,000 timeouts take 1 ms and no process, and 4,000 timeouts with a listener
  take 150 ms. The server aborts the
  signals one at a time, as the tasks of one event loop: a signal aborts
  after each signal that the process made before it with the same or a
  shorter time, as "run steps after a timeout" of the HTML Standard
  specifies.
  A listener that does not return now also delays the later timeouts of
  that process with a longer time. The server stops when no timeout waits.
  Before, a message `{:abort_signal_timeout, reason}` from each process
  aborted the signal of a timeout with that reason; now only the timer of
  the server ends a timeout. `tla/AbortTimeouts.tla` specifies the server
  (audit M-9).
- An add, a remove, and the call of each listener in a dispatch cost the
  same time for each number of listeners of an event target or a signal.
  Before, the process of the target looked at each listener for each of
  these steps, and at each owner for each request: 4,000 listeners of
  `Web.EventTarget.new/0` took 528 ms to add and 721 ms to dispatch, and
  4,000 listeners and abort algorithms of a signal had the same quadratic
  cost. Now the list keeps its listeners in maps and in a tree for each
  type, and the process changes only the monitors of the owners whose
  listeners changed: 4,000 listeners take 20 ms to add and 9 ms to
  dispatch. The sequence of the listeners and the rules of the DOM
  Standard do not change: a listener that a dispatch adds does not run in
  that dispatch, and a listener that it removes does not run (audit M-10).
- `Web.AbortSignal.any/1` costs the same time for each number of signals
  that depend on a source. Before, the source put each new signal in its
  list in the sequence in which the signals were made: 8,000 calls on one
  source took 3.2 s, 19.8 times the time of 2,000 calls. Now a source has
  only the signals that have a process, in a tree with that sequence: 8,000
  signals with a listener take 380 ms, 4.6 times the time of 2,000 signals.
  A source also refuses a second add of the same signal (audit M-11).
- A listener of a target of `Web.EventTarget.new/0` or of a signal belongs
  to each process that added it. Before, a process that added a listener
  with the same type, callback, and capture as a listener of a different
  process did not add it, and the listener went away when that different
  process stopped. Now the listener also belongs to the second process,
  and goes away only when each process that it belongs to stopped. An
  event handler, such as `onabort`, has the same rule.
  `tla/EventTarget.tla` has the owners of each listener, and the bug
  value "first_owner" (audit L-31).
- One process of each node, the store of the aborts, changes the state of the
  signals, and keeps their reasons in a protected table: a different process
  cannot change the reason of a signal. Before, the table was public, and
  each process could change the reason that `Web.AbortSignal.reason/1` gives
  for each signal. A reason has an end time: with the linger time
  `:infinity`, the reason stays for 5000 ms, as a signal with no use did.
  Before, each abort with that linger time added a row that stayed: 10,000
  aborts left 10,001 rows. The store ignores each message that it does not
  know, and only its own timer starts a sweep. Each process can still read
  the table: the BEAM has no boundary for a read in one node (audit L-32).
- The timers of `Web.set_timeout/3` and `Web.set_interval/3` have the
  timer nesting level of the HTML Standard: a timeout of less than 4 ms at
  a nesting level of more than 5 is 4 ms. Before, `set_interval(f, 0)` ran
  344,465 callbacks in a second. Now it runs approximately 200. With no
  event loop, one process for each caller, the host, keeps the Erlang
  timers of the caller. The host stops when the caller stops, and when it
  has no timer. Before, the timers of a process that stopped stayed in the
  timer server of the node until their end: 20,000 timers grew its heap
  from 3 KiB to 4,972 KiB, for up to 24.8 days. Now these timers go away
  with the host, and the timer server does not grow. A clear also cancels
  the next timer of an interval, and the host ignores each message that it
  does not know. With an event loop, the timers stay in the event loop, as
  before. `tla/Timers.tla` has the host, and the bug values "no_cancel",
  "no_monitor", "stays_idle", and "drop_running" (audit L-33).
- The host parser of `Web.URL` follows the URL Standard. Only a host that
  starts with `[` is an IPv6 address. After the percent-decode, a host
  with `:`, `[`, or `]` is a failure. Thus `http://%3A%3A1/`,
  `http://%5B%3A%3A1%5D/`, and `https://%3A%3Affff%3A127.0.0.1/x` are
  failures, and the setters `host` and `hostname` do not change the URL
  for the value `%3A%3A1`, or for `::1`. The hostname of `Web.URLPattern`
  has the same rules. Before, these hosts were `[::1]` and
  `[::ffff:7f00:1]`: a filter that looked for `[` or `::1` in the text did
  not find the loopback address, and a parser that follows the Standard
  refused the URL. (audit H-3)
- A host in brackets must be an IPv6 address: `foo://[evil.com]/` is a
  failure. Before, it gave the host `evil.com`. The host of a `file:` URL
  is all the authority, as the "file host state" specifies: thus
  `file://https://evil/` is a failure, where before it gave
  `file://https//evil/`. (audit L-27)
- A host that ends in a number after the mapping of UTS #46 must be an
  IPv4 address: `http://１.２.３.４.５/` is a failure. Before, it gave the
  host `1.2.3.4.5`, because the check for a number was before the
  mapping. (audit L-11)
- A URL that starts with the scheme of its base, with no two slashes
  after the scheme, is relative to the base, as the "special relative or
  authority state" and the "relative state" of the URL Standard specify. A
  second scheme in it is a part of the path. With the base
  `http://good.example/dir/page`, `http:https://evil.example/x` gives
  `http://good.example/dir/https://evil.example/x`. Before, it gave
  `https://evil.example/x`, `http:file:///etc/passwd` gave a `file:` URL,
  and `file:http://evil.example/` with a `file:` base gave an `http:` URL:
  a part of a system that examined a link with a parser of the Standard,
  and this library, went to different hosts and schemes. Also,
  `http:///x` with no base gives `http://x/`, as the Standard specifies.
  Before, it was a failure. (audit H-2)
- A reference that starts with two slashes has an authority, also with a
  base: `//@`, `//:`, `//::1`, and `//a@` with a special base are
  failures, and `//@/C|/x` with a `file:` base is a failure. Before, the
  first four gave the base URL, and the last gave `file:///C:/x`. (audit
  L-27)
- The path of a URL with an empty host, such as `foo:///x/../y/./z`, gets
  the steps of each other path: the dot segments go away, and the path
  percent-encode set applies. `foo:///x/../y/./z` gives the path `/y/z`,
  and `foo:///<script>` gives `foo:///%3Cscript%3E`. Before, the path did
  not change: the `Web.URLPattern` with the protocol `app` and the
  pathname `/public/*` matched `app:///public/../admin/secret`. (audit
  M-5)
- The setter `search` of `Web.URL` removes only the byte `?` at the start
  of the value. Before, it removed the first grapheme: thus `"?\u0301x"`
  gave the query `x`, with no combining mark. Now it gives `%CC%81x`, as
  the URL Standard specifies. (audit second pass, item 8)
- Each setter of `Web.URL` converts its value as Web IDL converts a value
  to a `USVString`: each sequence of bytes that is not valid UTF-8 becomes
  U+FFFD, as the module documentation tells. Before, the setters
  `username` and `password` percent-encoded the bytes
  (`http://%FF@a.example/`), and the other setters raised
  `Web.TypeError`. `Web.URL.new/2` still raises `Web.TypeError` for such
  text. (audit review, text that is not UTF-8)
- `Web.URLPattern.test/3` and `exec/3` give no match for a map with a
  string that is not valid UTF-8, and `Web.URLPattern.new/2` raises
  `Web.TypeError` for such a string, as `Web.URL.new/2` does. Before,
  `test/3` and `exec/3` raised `FunctionClauseError` for a hostname, a
  pathname, a search, or a hash, and matched a username or a password
  with the bytes, and `new/2` raised `UnicodeConversionError`. (audit L-6)

- The brotli decoder in Elixir has a budget of steps for each run, and
  the content decoder of `fetch` counts these steps in the work of a
  pull. A loop of a header of a meta-block costs one step for each entry:
  the values of a context map, the inverse move-to-front transform, the
  code lengths, and the entries of the tables. The transform uses a binary
  of 256 bytes, not a list. The pulls of one message of the process of a
  request share one budget, also when each pull gives a small piece.
  Before, a meta-block of 462 bytes with a context map of 16,384 values
  used 4.6 million reductions for one byte of output, and one pull did the
  work of all the meta-blocks of its input: a body of 265 KB used 2.6
  billion reductions (49 s) in one pull, and an abort with
  `AbortSignal.timeout(1_000)` settled after 9.9 s. Now one pull of this
  body uses 0.9 million reductions (29 ms) at most, approximately as a
  pull of a normal body (0.7 million), and the abort settles 26 ms after
  the signal. The promise of `fetch` also settles at the end of its wait
  for the body when small pieces of the body continue to come: before, it
  waited for the end of the decode. The specification
  `tla/DecoderWork.tla` counts the steps of the decoder, and the pulls of
  one message. (audit H-1)

- With the setting `brotli: :native`, the first piece after a call of
  the C decoder counts all the output of the call in the work of the pull.
  Before, a call that gave the output of its window (16 MiB at most)
  counted as one piece of 64 KiB, and the pull continued after it. Now a
  call with more output than the rest of the budget ends the pull after
  its first piece, and the process answers its other messages, for
  example an abort. One call stays one unit of work of 16 MiB at most:
  the C library cannot stop in a call. (audit Informational 16)

- The content decoder of `fetch` does not use the processor for a body
  that no reader reads. While no reader waits, the process of the request
  counts the pulls with no output: after four (approximately 1 MiB of
  data that a later coding drops), the decoder waits for the next read.
  When a later coding of `br` ends, the earlier codings stop, and do not
  decode the data that it drops: an error in that data is not an error of
  the body, as the data after the end of one coding. Before, a body of 981
  bytes with the codings `gzip, br` used 6.9 s of the processor after its
  first chunk, also with no reader. Now the process comes to rest after its
  first chunk with the same work (in reductions) as the same text with no
  dropped data. The specification `tla/DecoderWork.tla` has the new rule:
  the decode ends, or it waits for a read. (audit Informational 15)

- The new setting `:max_brotli_windows` limits the sum of the windows of
  the `br` codings of a response: 32 MiB by default, thus two codings with
  the largest window of RFC 7932 (16 MiB). The first byte of each brotli
  stream gives the size of its window, and the decoder checks the sum
  before it decodes the stream. A larger sum is a network error: a read of
  the body rejects with `Web.TypeError`. A value that is not a positive
  integer or `:infinity` rejects the request with `ArgumentError` as the
  cause. A `DecompressionStream` has no such limit. The brotli decoder in
  Elixir also copies its window to a new binary after a quarter of the
  window, not after a half: it keeps 1.25 windows at most, not 1.5. Before,
  a body of 184 bytes with five `br` codings made the decoders keep 72 MiB
  for the first read, which gave 5 bytes. Now the third coding is a
  network error, and the client keeps 16 MiB. The client keeps
  approximately 40 MiB at most for the `br` codings of a response. Text
  with long copies decodes up to 25% slower (450 to 340 MB/s); usual text
  (55 MB/s) decodes at the same speed. (audit L-12)
- The lock manager of the Web Locks API ignores a message that it does
  not expect: a `:DOWN` message of a monitor that it did not make, an
  abort message that its signal did not send, a cast that it does not
  know, and a request, a release, or another message with the wrong form.
  A call that it does not know gets an error: see the entry about
  `{:error, :unknown_request}`. Before, one such message
  stopped the lock manager. Its supervisor started a new lock manager,
  which did not know the held locks: a callback of the old lock manager
  held a lock, and a callback of the new lock manager got the same
  exclusive lock. After 4 such messages in 1 s, `Web.Supervisor` stopped.
  Now the lock manager stays with its state. Also, the process of each
  callback has a link to the lock manager and records its lock: when the
  lock manager stops, a callback that does not trap exits stops, and a
  new lock manager grants no lock until each callback of the old lock
  manager released its lock or stopped. Thus two callbacks never hold the
  same exclusive lock. A request that waited in the old lock manager
  stays pending. The specification `tla/WebLocks.tla` has the design
  (audit M-6).
- The lock manager does not wait for the process of the signal of a
  request. Before, it made a call to the signal process for each request
  with a signal: a signal process that did not answer stopped all the
  lock requests of the node for 9.95 s, and then the request rejected
  with an `"AbortError"`, but the signal did not abort. Now the lock
  manager sends the subscription and gets the answer later as a message:
  the other requests do not wait, and a signal that does not answer stops
  only its own request. The calling process checks if the signal aborted,
  as the steps of `request()` in the Standard specify, and the promise
  rejects at once (audit M-8).
- A `Web.CountingGovernor` removes a waiter that aborts or stops in
  constant time. Before, each removal read the full queue: the stop of
  20,000 waiters cost 24.9 times the time of 5,000. Now the cost grows as
  the count: the abort of 20,000 waiters costs 1.34 million reductions of
  the governor, and of 5,000, 0.33 million (4.0 times). The queue keeps
  the reference of a waiter that went away until a grant comes to it, or
  until the queue has more such references than waiters. Also, the
  governor ignores a cast, a call, or an acquisition that it does not
  know. Before, one such cast stopped the governor: its waiters rejected,
  and its tokens went away (audit M-12).
- The process of a `Web.WebSocket`, of a `Web.WebSocketStream`, and of a
  `Web.EventSource` takes a request only with the cells of its handle,
  or from its own streams and event loop. Before, each process that had
  its pid (for example from the children of `Web.HandleSupervisor`) could
  send frames with any opcode and with RSV bits, send a close frame with
  the code 1006 and a payload of 302 bytes, close an event source, steal
  the end of a pull of the readable stream, and stop the process with the
  message of an event loop. Forged sends made `bufferedAmount`
  18446744073709551570. Now the process ignores such messages and each
  call that it does not know, and the writer subtracts from
  `bufferedAmount` at most its value: it never goes below 0. The
  specification `tla/WebSocket.tla` has the forged send. The listeners of
  each event target of the library are still open to each process that
  has the pid of the target (audit L-18).
- The store of the URLs of `URL.create_object_url/1` removes the URLs of
  a process only for the `:DOWN` message of its own monitor of that
  process, and ignores each other message, call, or cast that it does not
  know. Before, a forged `:DOWN` message revoked all the URLs of a
  process that was alive, and an unknown message or call stopped the
  store: all the URLs of the node went away. The scope of `:pg` of
  `Web.BroadcastChannel` ignores a message, a call, or a cast that it
  does not know, and a `:DOWN` message of a monitor that it did not make.
  Before, one such message stopped the scope: the channels of the node
  got no more messages. For the two processes, 4 such messages in 5
  seconds stopped `Web.Supervisor` (audit check, new problem 4).
- The promises `opened` and `closed` of a `Web.WebSocketStream` and of a
  socket of `Web.connect/2` stop after the linger time of each promise
  (`config :web, linger: ms`), as the other promises. Before, they kept
  their outcome until the holder stopped: after the linger time, each
  closed socket left 2 processes, and 300 sockets left 600 processes.
  Now no process stays. Keep the awaited value, not the promise, when
  you need the value later (audit M-14).
- A `Web.MessagePort` gives each message to its listeners one time, also
  when a different process sends messages to the process of the port.
  Before, the answer of the listener process had the number of the item,
  from a counter: a process with no handle sent each number, and one
  posted message came 42 times. Now each item has a new reference as its
  tag, and the port takes an answer only with the tag of the item that
  the listener process has. The specification `tla/MessagePort.tla` has
  the answers of other processes (audit M-13).
- The listeners of a `Web.MessagePort` and of a `Web.BroadcastChannel` run
  in the empty `Web.AsyncContext`, as the section "Web integration" of the
  AsyncContext proposal specifies for the events of `MessagePort` and of
  `BroadcastChannel`. Before, a message took the snapshot of the sender:
  each listener got the values of the variables of the sender, its abort
  signal (a `Web.Request` that a listener made had the aborted signal of
  the sender), and its `Logger` metadata in the place of the metadata of
  the receiver. Now the metadata of `Logger` in a listener is the metadata
  of the process that made the port or the channel, and a message does not
  carry a snapshot. Code that read a variable of the sender in a listener
  must put the value in the message: see the README and
  `examples/cluster_auth_sync.exs` (audit L-8).
- The documentation of `Web.WebSocket` and the README tell that on a
  `ws:` URL the user and the password of the URL go as cleartext in the
  authentication fetch after a 401. The behavior does not change: the
  WebSockets Standard changes `ws:` to `http:`, and the steps of the Fetch
  Standard for the credentials do not examine the scheme. Put credentials
  only in a `wss:` URL. Node.js 22 (undici) never sends the credentials
  of the URL (audit first pass Informational 5).
- The documentation of `Web.MessagePort` and the README tell that the
  queue of a port has no limit, and that `post_message/3` does not wait,
  as in the HTML Standard. The library adds no setting for a limit: a
  limit that drops or refuses a message is not in the Standard, and a
  sender that waits for the other port can wait with no end (two
  listeners that send to each other, or a port that does not start). The
  documentation gives two ways to get backpressure: a transferred
  `Web.ReadableStream`, or an answer for each message (audit second pass
  Informational 1).

- A read of a stream reader keeps no chunk after the reader took it. The
  promise of `Web.ReadableStreamDefaultReader.read/1`,
  `Web.ReadableStreamBYOBReader.read/3`, and
  `Web.ReadableStreamAsyncIterator.next/1` stops at its first delivery.
  Before, it kept the chunk and its process for the linger time (5000 ms):
  a loop of reads used the read rate × 5 s × (3.5 KB + the chunk size) of
  memory, and a fast source of 100-byte chunks filled 530 MiB in 3 s. Now
  the loop keeps no process and no chunk that it took. A second await of
  the same read promise exits with `Web.TypeError` (found in the check of
  the audit, new item 1).

- A stream keeps no promise of a released reader or writer. Before, the
  promise `closed` of each released reader, and the promises `ready` and
  `closed` of each released writer, stayed in the stream for its lifetime:
  10,000 cycles of a lock, a request of `closed`, and a release left
  10,000 entries and 10,000 processes. After the linger time, a later
  request gave a promise that had stopped. Now the release starts the
  linger time of each promise that it rejects, and the stream drops the
  entry when the promise stops: the same cycles leave no entry, and a
  later request gets a new promise that is rejected with `Web.TypeError`.
  The promise keeps its identity while it lives, as the Streams Standard
  specifies. The specification `tla/ReleasedLock.tla` has the design
  (audit M-17).
- A stream identifies the lock of a reader by a reference, not by a pid.
  Before, the stream compared the pid in a request with the pid of the
  reader: a process that knew that pid could read chunks from the stream,
  or release the lock, with a direct message. Now each request has the
  reference of the lock, which only the reader struct has: a request with
  a different value gets `{:error, :not_locked_by_reader}` and takes no
  chunk (audit second-pass Informational 2).
- A promise ignores an exit signal and a message that it did not cause.
  Before, a pending promise stopped at each exit signal that it could trap,
  from each process: a call of `Process.exit(pid, :normal)`, or the stop of
  a process that linked to the promise, rejected each `Web.await/1` with
  `Web.TypeError`. A message `{:subscribe, value}` or `{:peek, value}` with
  a value that is not a reference stopped the promise with an exception,
  and a message with an unknown reference to the executor of
  `Web.Promise.all/1`, `any/1`, `race/1` or `all_settled/1` rejected the
  combined promise. Now the promise stops only at the stop of its executor
  or of its owner, and the combinator takes only the answers to its own
  subscriptions. The step StrayExit of `tla/Promise.tla` has the design
  (found in the check of the audit, new item 4).
- A `Web.TextDecoder` starts no process for a call with no stream state.
  Before, `Web.TextDecoder.new/2` started a process that stayed until the
  owner stopped: 20,000 decoders in one process added 20,000 processes and
  67 MiB. Now a decoder is data. A call with `stream: true` that keeps a
  state starts one process, and the call that gives the initial state
  again (a call with no `stream` option, for example) stops it. The same
  20,000 decoders add no process. The decoder keeps the behavior of the
  Encoding Standard, also when copies of the decoder in two processes
  decode at the same time. After the stop of the owner, a call raises
  `Web.TypeError`, as before. The specification
  `tla/TextDecoderState.tla` has the design (audit M-15).
- A BYOB read with a large `min` costs the size of its bytes. Before, each
  fill of the read copied all the bytes of the buffer, in the stream
  process for an enqueue, and in the source for `respond/2` with a binary:
  a read of 1 MB in chunks of 1,000 bytes took 177 ms, and 4 MB took 2.0 s.
  Now the stream keeps the bytes of the fills, and writes them into the
  buffer one time when the read is complete: 1 MB takes 15 ms, and 4 MB
  takes 66 ms. `Web.ReadableStreamBYOBRequest.view/1` gives the buffer with
  the bytes of the earlier fills, as before; the process that calls it
  makes that copy (audit M-16).
- The pending BYOB reads of a byte stream are a queue. Before, each read
  appended its descriptor to a list: 20,000 pending reads took 4.2 s. Now
  each read costs one step. The async iterator helpers of
  `Web.AsyncIterator` keep their calls in a queue and their jobs in a tree
  by sequence number. Before, each call of `next/1` and each result walked
  the lists of the calls and of the jobs: `map` with 16,000 calls that
  waited took 45 s, and `buffered(16_000)` took 55 s. Now they take 0.7 s
  and 1.0 s, and 4 times the calls cost approximately 4 times the work
  (audit L-34).
- The total size of a queue is a double, as the Streams Standard
  specifies. Before, a total above the range of a double stopped the
  stream process: two chunks of size `1.0e308`, a size or a high water
  mark of `10 ** 400`, or a byte stream with the high water mark
  `:infinity`. Now such a total is Infinity, and the desired size is
  `:neg_infinity` (`:nan` with a high water mark of Infinity). A size above
  the range of a double is Infinity: the enqueue raises `Web.RangeError`,
  and the stream is errored. A high water mark above that range is
  `:infinity` (audit L-35).
- `Web.ReadableStream.pipe_to/3` and `Web.ReadableStream.pipe_through/3`
  take the options as a keyword list or a map, as the dictionary
  `StreamPipeOptions` of the Streams Standard. Before, a map of options
  stopped the process of the pipe, and the call did not return: no stream
  closed, and the two streams stayed locked. Now a map gives the same pipe
  as a keyword list. Options that are not a keyword list or a map give
  `Web.TypeError` and lock no stream: `pipe_to/3` rejects, and
  `pipe_through/3` raises (audit L-36).
- The new setting `config :web, unawaited_promise_timeout: ms` limits the
  time that a settled `Web.Promise` keeps an outcome that no process took.
  The default is `:infinity`, as before: ECMAScript gives a promise no time
  limit. Before, fire-and-forget code in a long process kept each promise
  until the process stopped: 20,000 calls of `Web.Promise.then/3` that no
  process awaited kept 20,000 processes and 55 MiB, and a rejection that no
  code handled had no report while the process lived. With a time, such a promise stops after that
  time, and a rejection that no code handled has its report then. A
  promise that a process got keeps its linger time. The specification
  `tla/Promise.tla` has the step UnawaitedExpire (audit L-30).
- The documentation of `Web.TextEncoder.encode_into/3`,
  `Web.Uint8Array.set_from_base64/3`, and `Web.Uint8Array.set_from_hex/2`
  tells their cost. A `Web.ArrayBuffer` is an immutable binary, thus each
  call copies all the bytes of the buffer of the view, also when it writes
  few bytes. A loop that writes small parts into one large buffer costs
  the size of the buffer for each part. The behavior does not change
  (audit second-pass Informational 7).
- The documentation of `Web.ReadableStream.tee/1` and of the transfer of a
  stream tells their cost. A branch of a tee that no process reads keeps
  each chunk, as the Streams Standard specifies, with approximately 100
  bytes for each chunk in addition to the chunk. Each transfer of a stream
  adds one process to a chain, as the cross-realm streams of the Standard
  do. The behavior does not change (audit second-pass Informational 10).
- The lock manager of the Web Locks API stops each subscription to the
  process of a signal with the token that the answer of that process
  gives. When a request stops to wait before the answer, the lock manager
  sends the cast with the token when the answer comes: each subscription
  of the lock manager ends at the process of the signal. An abort message
  ends a request that waits only when the state of the signal of that request
  is "aborted": a wrong message aborts no request. When the process of a signal stops before its answer, the lock
  manager removes the subscription from the subscriptions that wait for
  an answer: before, each one stayed in the state of the lock manager.
  `tla/WebLocks.tla` has the token, the property
  SubscriptionEnds, and the bug value "drop_answer" (audit M-6, M-8, and
  second-pass Informational 3).
- `Web.AbortSignal.throw_if_aborted/1`, `Web.AbortSignal.aborted?/1`, and
  `Web.AbortSignal.reason/1` do not wait for the process of the signal, as
  the getters of the DOM Standard read a flag. Before, `throw_if_aborted/1`
  made two calls to the process: a process that did not answer stopped
  the caller for 10,001 ms, for example the caller of
  `Web.LockManager.request/3`, and then the call raised an "AbortError",
  but the signal did not abort. `aborted?/1` and `reason/1` waited
  5,000 ms, and gave `true` and an "AbortError". Now each one reads a flag,
  in less than 1 ms: 10,000 reads of a signal cost 0.7 ms, not 17 ms. A
  signal of a different node gets one call. Also, an abort message of the signal in the mailbox of
  the caller does not change the result, and stays there: before, the
  read took it, and a signal that did not abort gave the reason of the
  message (audit M-8).
- The listener process of a `Web.MessagePort` and of a
  `Web.BroadcastChannel`, and the callback process of the
  `Web.PerformanceObserver` callbacks, run a task, and stop, only with the
  key of their owner. Before, each process
  that knew the pid could give it a task: the process ran the function of
  the task, and fired its event as a trusted event. A cast `:stop` from
  each process stopped the events of the port. Now a task and a stop
  without the key have no effect. The key is the gate of the target, that
  only the owner has (audit second-pass Informational 3).
- Concurrent calls of `next/1` on `Web.AsyncIterator.flat_map/2` read the
  inner iterator up to a window: max(1, the values that the inner iterator
  gave). Before, each call with no read got a read of the inner iterator at
  once: each inner iterator got one read for each call that waited, and the
  reads after its last value gave `done: true`. The count of the reads was
  (the calls) * (the inner iterators). With W calls at the same time and
  inner iterators of one value each, 100 calls made 5,050 reads in 46 ms,
  1,000 calls made approximately 499,700 reads in 6.4 s, and 4,000 calls
  made approximately 7,995,500 reads in 110 to 127 s. Now each such inner
  iterator gets two reads: 199 reads in 6 ms, 1,999 reads in 61 ms, and
  7,999 reads in 0.23 s (the medians of 9 runs in turns). The reads of an
  inner iterator that give the end are at most max(1, its values), and the
  reads of a long inner iterator double in each round, up to one read for
  each call. The results do not change. `tla/AsyncFlatMap.tla` has the
  window, the constant First, the invariant FewEnds, and the bug values
  "no_slow_start" and "no_growth" (audit L-34).
- The TLS option `:verify_fun` (of the setting `:tls_options` or of the
  options of the caller) must now be `{fun, state}`, with a function of
  arity 3 or 4. Before, the library kept a value of a different form: for
  example, a function of arity 1, the form of old releases of `:ssl`,
  which `:ssl` still takes with no documentation. With
  `server_name_indication: :disable`, the library could not add the check
  of the host name to that form, and the connection accepted each trusted
  certificate for each host. Now the connect fails with an
  `ArgumentError`: the promise of `Web.fetch/2` rejects with a
  `Web.TypeError` that has the `ArgumentError` as its cause, and
  `Web.connect/2` fails with a `SocketError`. The message does not show
  the value: the state of a function can have secrets. The TLS options
  now also keep only the last value of each key, as `:ssl` does. Before,
  the checks of the library read the first value of `:verify_fun`,
  `:server_name_indication`, `:verify`, and `:cacerts`, and `:ssl` used
  the last value: for example, the check of a first `:verify_fun` let a
  second value of a different form go to `:ssl`, and the partial chain
  used a different trust store. An error of the TLS options (a refused
  option, options of the caller that are not a keyword list, or a setting
  `:tls_options` that is not a keyword list) is now the error of the
  connect. Before, the error stopped the process of the request of
  `Web.fetch/2` with a crash report, and the promise rejected with "The
  promise is not available" (audit L-19).
- The signal of `Web.AbortSignal.any/1` leaves nothing in a process that
  lives for a long time. Before, each signal of `any/1` was a process that
  stayed while the process that called `any/1` was alive, in the list of
  each source. In one process that stays, 2,000 requests (each with
  `Web.fetch/2`, a lock request, a listener that it added and removed, and
  the reads) left 2,000 processes, 2,001 dependent signals of the shared
  source, and 146,952 bytes in that process (38,952 bytes after 500
  requests). Now they leave no process and no dependent signal, and the
  memory of that process does not grow. The signal depends on the sources of
  the signals of the list, each one time: a signal of `any/1` or of a request
  in the list gives its own sources. The signal has the reason of the first
  abort, as the steps "signal abort" specify. Before, with two aborts at the
  same time, it could get the reason of the later abort. Now each abort has
  an order. The lock manager watches each source of a signal, and does not
  wait for a process. `tla/AbortOrder.tla` and `tla/LazyAny.tla` are the
  design (audit M-11).
- The abort algorithm of the option `:signal` of a listener stays on the
  signal only while the listener is on a target that is alive. Before, the
  algorithm stayed until the abort, or until the process that added the
  listener stopped. In one process that stays, after 1, 501, and 2,001
  listeners that left their targets (with `remove_event_listener/4`, with
  the option `:once`, with the close of a message port, with a new signal
  of `Web.AbortSignal.any/1`, and with the stop of the process that added
  the listener), a signal that stays had 0, 100, and 400 algorithms, a
  signal of a request had 1, 101, and 401 algorithms, and 1, 101, and 401
  more processes stayed: the processes of this signal and of the signals of
  `any/1`. At 2,001 listeners, the process of the signal that stays used
  401,248 bytes. Now the signals have no algorithm and no process after 1,
  501, and 2,001 listeners. The process that adds the listener adds the
  algorithm first, with the process of the target as its owner and a new
  token, and gives the handle of the algorithm to the target with the add.
  Each remove of the listener removes the algorithm with a cast: the
  process of a target never waits for the process of a signal. Before, the
  process of a message port, of a broadcast channel, of an `EventSource`,
  or of a `WebSocket` added the algorithm itself, with a call to the
  signal, also to a signal on a different node. Now it does not call a
  signal. The signal monitors the target, and removes the algorithms of a
  target that stops. A listener that the target has already keeps its
  first algorithm, and the new algorithm goes. When the signal aborts
  between the add of the algorithm and the add of the listener, the caller
  reads the signal after the add and removes the listener. Only the token
  of the algorithm removes the listener at the abort. Before, the request
  of the abort steps had the number of the listener: a different process
  could remove the listener with a number that it guessed. The behavior
  changes: the stop of the process that added the listener does not remove
  the algorithm. Thus the abort removes a listener that a different
  process keeps on the target after the first process stopped, as the DOM
  Standard specifies. Before, that listener stayed after the abort. The
  signal of `Web.WebSocketStream.new/2` keeps its algorithm only until the
  connection is established: the engine of the stream owns the algorithm,
  and removes it at the open. `tla/ListenerSignal.tla` has the design,
  with the bug values "adder_owner", "drop_at_adder_stop",
  "no_target_monitor", "no_remove_on_exists", "no_post_check",
  "handle_after_add", "no_cast", "no_demonitor", and "guessable"
  (audit M-11).
- The lock manager of the Web Locks API answers a call that it does not
  know with `{:error, :unknown_request}`, and does not change its state.
  The listener store of `Web.EventTarget` gives the same answer. Before,
  the lock manager gave no answer: a process that made such a call with
  the time limit `:infinity` waited forever. The held locks and the
  requests that wait do not change (found in the check of audit M-6).
- The target of a listener with the option `:signal` reads the signal
  when it adds the listener, and adds no listener of a signal that
  aborted. Before, a signal that aborted after the add of the abort
  algorithm, and before the target added the listener, ran the algorithm
  while the target had no listener: the algorithm had no effect. Only the
  process that added the listener read the signal after the add, and
  removed the listener. When that process stopped before its read, the
  listener stayed after the abort: on a message port until the port
  closed, and on a target of `Web.EventTarget.new/0` or a signal while a
  different process kept the listener. Now the abort removes each
  listener of a signal on the node of the target, as the DOM Standard
  specifies. The read sends no message to the process of the signal. Thus the
  process of a target still never waits for a signal (audit M-8). The abort
  changes the state of the signal before an abort algorithm runs: thus the
  read finds each abort that comes before the add. A signal on a different
  node, or a signal with a source on a different node, needs a call for the
  read: for it, only the read of the process that added the listener
  removes the listener, as before. `tla/ListenerSignal.tla` has the read,
  the constant `Remote`, and the bug value "no_store_check" (follow-up of
  audit M-11).
- The time limit of a response head (`config :web, headers_timeout: ms`)
  holds also when the server sends with no gap. The process of a request
  examines the limit before each wait for a message of the network. Before,
  a `receive` took a message that was in the mailbox before it examined
  its time: a server that sent interim responses (1xx) as fast as the
  process took them always put a message in the mailbox, and the limit did
  not end the request. With a limit of 300 ms on HTTP/1.1, a server that
  sent `103` responses with no gap for 3 s and then a `200` response gave
  a fulfilled `fetch` after 3.1 to 3.3 s and 1.1 to 1.5 million interim
  responses. The opening handshake of `Web.WebSocket` and the answer of a
  proxy to `CONNECT` had the same problem in their reads of the socket: a
  read with the time 0 gives the bytes that the socket has. The handshake
  opened after 3.1 s and 2.3 million interim responses, and the `CONNECT`
  completed after 3.4 to 3.8 s, with interim answers or with header lines
  that did not end. Now each of these ends after 300 to 307 ms with the
  cause `:headers_timeout` (`{:proxy, :headers_timeout}` for the proxy,
  and the close code 1006 for the WebSocket). On HTTP/1.1 the connection
  closes. On HTTP/2 the stream gets RST_STREAM CANCEL, and the connection
  stays open. HTTP/2 ended at the limit also before, but only because the
  process of the connection sends the frames in batches, with gaps. The
  process of a request keeps nothing for an interim response: it uses
  34,804 bytes after 1,000 and after 100,000 interim responses on
  HTTP/1.1, and 34,813 bytes on HTTP/2 (the process of the connection uses
  9,055 bytes). A head that comes one byte at a time with no end ends at
  the time limit, before the limit of 256 KiB for a header section: with a
  limit of 300 ms, approximately 80,000 bytes came. The specification
  `tla/HeadersTimeout.tla` now has a server that sends with no gap, and the
  bug value "check_only_when_idle" (audit L-3).

### Fixed

- A promise does not keep the function of its executor, and the values that the
  function uses, after the end of the executor. Before, these stayed for the
  linger time (5 seconds), or until the stop of the owner. The process of a
  settled promise now needs approximately 1 KB, not 2.7 KB, and its outcome.
- A response of a handler with a status that Plug does not know, such as 522,
  gives the status 500 to a client of HTTP/1.1, also when its body is a stream.
  Before, Bandit closed the connection of a stream body with no response. The
  error tells the setting `:statuses` of `:plug`, which adds the status.
- A `Task` that starts in a promise, a stream, or a timer has the process that
  made the promise, the stream, or the timer in its list of callers, as a `Task`
  in a `Task`. Thus Mox and the SQL sandbox of Ecto find the test there.
- The code of the enumerable of `Web.ReadableStream.from/1` runs in the async
  context of the caller, as the callbacks of `Web.ReadableStream.new/2`: the
  values of `Web.AsyncContext.Variable`, the metadata of `Logger`, and the list
  `$callers`. Before, it ran in the empty context. An enumeration of the
  stream with `Enum` or `for` runs it in the context of its own process.
- The process of a closed stream stops after a cancel of the reader that took
  the last chunk, but not the end. Before, it stayed while the reader was
  alive. `tla/StreamLifetime.tla` has the rule.
- The options `:referrer` and `:referrer_policy` of `Web.fetch/2` and
  `Web.Request.new/2` give the header `Referer`, as the Fetch Standard and
  Referrer Policy specify, also for each URL of a redirect and with the
  header `Referrer-Policy` of a redirect. Before, they had no effect. The
  header never has the credentials or the fragment of the URL.
- `Web.fetch/2` sends a request again one time, on a new connection, after
  the status 421 (Misdirected Request), as the Fetch Standard specifies.
  Before, the caller got the 421. A body from a stream cannot go again: the
  caller gets the 421. `tla/Misdirected.tla` is the design.
- A request of `Web.fetch/2` on HTTP/1.1 has the names of its header fields
  in the case of the caller, and the names of the library in the case of the
  Standard, for example `Content-Type`. Before, each name was in lower case:
  some old servers do not read such names. The values of one name go in
  one field, as in the browsers. The requests of `Web.WebSocket`,
  `Web.WebSocketStream`, and `Web.EventSource` have the case of the
  Standard also.
- `Web.fetch/2` follows a redirect to a `Location` that is not UTF-8: each
  byte that is not ASCII gets its percent-encoding, as in the browsers.
  Before, the fetch gave a network error.
- The `url` of a response of `Web.fetch/2` has no fragment, as the Fetch
  Standard specifies: a fetch of `http://example.com/a#b` gives the URL
  `http://example.com/a`. Before, it had the fragment of the request, or of
  the location of a redirect.
- A request of `Web.fetch/2` with no header `Accept` gets the value `*/*`,
  as the Fetch Standard specifies. Before, the server got no `Accept`: some
  servers and firewalls refuse such a request.
- A `POST` or a `PUT` of `Web.fetch/2` with no body sends
  `Content-Length: 0`, as the Fetch Standard specifies. Before, it sent no
  length: some servers answer such a request with the status 411.
- `then/3`, `catch/2`, `finally/2`, and the combinators of `Web.Promise`
  handle a promise in the call, as ECMAScript specifies. Before, the
  process of the new promise did it a short time later. When the owner
  stopped before that time, the library reported a rejection that the code
  handled.
- Before the start of the application `:web`, for example in a module
  attribute, the methods of `Web.SubtleCrypto`, `Web.Navigator.user_agent/0`,
  `Web.TextDecoder.decode/3`, and the read of a body in memory work. Before,
  `Web.SubtleCrypto` rejected with "The operation failed.", and the others
  raised an error of a table or of a registry. An operation of a stream that
  needs the processes of the application raises an error that tells it.
  Before, `pipe_to/3` and `pipe_through/3` of `Web.ReadableStream` waited
  with no end, and a stream tried again and again to start its process
  during the stop of the application.
- The worker of a stream, which runs the callbacks, stops when no more
  callback can come: after a cancel, an abort, an error, or a close whose
  chunks are read. The stream also drops the functions of the user at that
  time, and the garbage of its chunks a short time later. These are the
  steps ClearAlgorithms of the Streams Standard: the state of a transformer
  goes away, also when a process has the stream. Before, all that memory
  stayed for the linger time (5 s). A pipe through two transform streams
  leaves 21 KB for that time, where it left 161 KB and the state of its
  transformers. The document of `Web.TransformStream` shows how a
  transformer keeps a state. `tla/StreamWorker.tla` is the design.
- A `pull` that closes its stream with chunks in the queue, and then fails,
  puts the stream in the errored state, as
  ReadableStreamDefaultControllerError specifies. Before, the stream gave
  the chunks and `done`. The stop of the process of a callback after the
  close of a stream with no chunks does not change that stream. Before, the
  stream went to the errored state.
- The acquisitions of a `Web.CountingGovernor` that one process starts get
  their tokens in the sequence of the calls, as `acquire()` and `with()` do
  in JavaScript: `Web.Governor.acquire/1`, `with/2`, `wrap/2`, and
  `Web.AbortableGovernor.acquire_abortable/1`. Before, the process of each
  promise sent its acquisition, and a later call could come first. An
  acquisition of a governor whose name no process has rejects with
  `Web.TypeError`. `tla/Acquisition.tla` is the design.
- With the event loop of a host, the promise of `Web.fetch/2` settles in a
  task of that event loop, as the steps "processResponse" of the Fetch
  Standard specify. An abort after the call of `fetch` and before that task
  rejects the promise with the abort reason, and a connection that the body
  still uses closes. The stop of the owner or of the event loop while the
  task waits stops the request. The response of the fetch of a
  `Web.EventSource` also comes in a task, before the task that fires
  `open`. The QuickJS runner of WPT is such a host: the test "Aborting
  rejects with abort reason when aborted after fetch() called" now passes
  in each run. A process with no event loop gets the promise as before.
- After an abort, a body function (`text/1`, `json/1`, `array_buffer/1`,
  `blob/1`, `bytes/1`, and `form_data/1`) of a response whose body the
  process of the request still holds gives a promise that is already
  rejected with the abort reason, as for a complete body: the Streams
  Standard rejects a read of an errored stream at once. Before, the promise
  was pending and rejected later.
- `Web.WritableStream`: a second `abort()` of the stream or of its writer
  while an abort is pending gives the same promise, as WritableStreamAbort
  specifies. Before, each call gave a new promise. The caller makes its
  promise and gives it to the stream with the abort: the stream keeps it,
  or gives the promise of the pending abort and stops the unused one.
  `tla/AbortPromise.tla` is the specification.
- `Web.WritableStream`: the total size of the queue keeps the floats of the
  sizes, as EnqueueValueWithSize, DequeueValue, and ResetQueue specify: a
  total less than 0 becomes 0, and the total of an empty queue can be a
  small number that is not 0. Thus the desired size is the value of
  JavaScript. Before, an empty queue gave the high water mark.
- `Web.ReadableStream`: a `tee()` in the size function of the stream gets
  the chunk. A read of the reader that holds the lock waits until the size
  function ends, and then the stream does the reads in their sequence.
  `tla/EnqueueSize.tla` is the specification.
- A `Web.Request` keeps the blob of its blob URL, because the URL parser
  of the URL Standard resolves the blob URL entry. A revoke of the URL
  after `Web.Request.new/2`, or the stop of the process that made the URL,
  does not change the fetch of the request, of its clone, or of a request
  that is made from it. Before, the fetch read the blob URL store when it
  started.
- `Web.SubtleCrypto.generate_key/3` of RSA with a public exponent of more
  than 32 bits gave a key whose signatures did not verify: with OpenSSL 3,
  `:crypto` of Crypto 5.10 (Erlang/OTP 29.1) and of Crypto 5.8.3.3 and
  earlier (Erlang/OTP 28) makes a key with a different exponent
  (OTP-20515). The library now compares the exponent of the key with the
  exponent of the request, and gives an `OperationError` when they differ.
- `Web.ReadableStream.from/1` of a `Web.AsyncIterator` does the steps of
  ReadableStreamFromIterable: each pull calls `next/1` one time, and a
  result of `next/1` that is not a map puts the stream in the errored
  state with `Web.TypeError`. A cancel calls `return/2` with the reason of
  the cancel and waits for it: the cancel rejects with the reason of a
  `return/2` that rejects, and with `Web.TypeError` for a result that is
  not a map. Before, a cancel called `return/2` with `nil`.
- `Web.Blob.new/2` and `Web.File.new/3`: a detached `Web.ArrayBuffer`, or a
  view of it, gives no bytes, as WebIDL specifies. Before, they raised
  `Web.TypeError`.
- A `Web.File` as the body of `Web.Response.new/2` or `Web.Request.new/2`
  gives the bytes of the file, or its stream. The header `content-type` is
  the type of the file, as for a `Web.Blob`.
- After a GOAWAY frame, a request in the queue of a shared HTTP/2
  connection (`http_protocols: [:http2]`) gets its error at once and goes
  again on a new connection. Before, it waited until the streams that ran
  on the old connection ended.
- A request on a shared HTTP/2 connection (`http_protocols: [:http2]`)
  that the connection refuses, for example for a header list above the
  limit of the server, rejects with its cause, and the connection stays
  open. Before, the process of the connection stopped, and each request on
  it failed.
- A name with only IPv6 addresses connects, in `Web.connect/2` and in
  `fetch`. Before, the connect gave `:nxdomain`. A name with an IPv4
  address that refuses the connection gets a connect to its IPv6
  addresses also, for example a server that listens only on `::1` for
  `localhost`.
- A request of `Web.fetch/2` with a body from a stream, and each new
  HTTPS connection of HTTP/1.1, waited approximately 40 ms for an
  acknowledgement of the server (the algorithm of Nagle with a delayed
  acknowledgement). A stream body of 2 chunks took 44 ms, and takes
  0.5 ms. The first request on a new HTTPS connection took 48 ms, and
  takes 5.5 ms. Two writes and then a read on a `Web.connect/2` socket
  took 44 ms, and take 0.2 ms.
- A new HTTPS connection of `Web.fetch/2` decoded each certificate of the
  trust store for each handshake (approximately 1.5 ms). The check now
  compares the bytes first.
- A host with a dot at its end, such as `example.com.`, passes the check
  of the certificate: the server name has no dot at its end (RFC 6066).
- `Web.fetch/2` sends each byte of a header value that the Fetch Standard
  permits (each byte except 0x00, 0x0A, and 0x0D) over HTTP/1.1, also a
  control character and a byte above 0x7E. Mint refused these values.
- A response header value keeps its control characters (except 0x00, 0x0A,
  and 0x0D) and its bytes above 0x7E. An obs-fold becomes a space, as RFC
  9112 specifies for a user agent.
- An HTTP/1.1 response with the status 101 closes its connection: the
  connection does not go back to the pool. A failed ALPN closes the socket.
- The option `partial_chain` of a TLS connection finds a trusted CA in the
  CA certificates of the system. A UTCTime year from 50 to 99 of a
  certificate is 1950 to 1999, as RFC 5280 specifies.
- `Web.fetch/2` with a signal that is aborted before the fetch cancels a
  stream body of the request with the abort reason, as the steps "abort
  the fetch() call" specify.
- After `error/2` of the controller of a writable stream, a write does not
  call the size function of the strategy, also while the stream is
  erroring, for example before the end of `start`. The stream removes the
  function at once, as WritableStreamDefaultControllerClearAlgorithms
  does. Before, it removed the function only when the stream was errored.
- A writer whose process stopped gets the outcome of `ready` and `closed`
  that the stream keeps, also when the old promise did not stop yet. The
  stop of the owner comes to its promise some time after the stop. Before,
  on a busy machine, the writer could get the old promise, which then
  stopped before its read. The stream now also examines the owner of the
  promise.
- A body in memory gives its bytes to the next reader when a copy of the
  body stops during a stream read, or when its stream process stops before
  its first read: no reader took the bytes. Before, the other copies
  waited 5 s, and then got "not available". A copy that asked for the
  stream process keeps it until it takes its lock. The steps "consume
  body" disturb the stream and take the bytes in one step. A second start
  of a stream process ends with no crash report. When a different process
  kills the stream process before its first read, the lock step of a copy
  asks for a new stream process, and gets the bytes: each path that takes a
  lock uses this step. A stream process that the shared state does not
  give, for example after a start that continued, stops. `tla/LazyStream.tla`
  has each of these cases as a value of `Bug`, also a claim that could take
  the bytes of a new stream process (ABA), which the model check found.
- A look at the state of a body in memory (`disturbed?`, `locked?`, and
  `body_used`) changes nothing, and starts no process. Before, a look
  during a start that stopped started a new starter. A start gives
  "not disturbed" until its stream process has a read, and a start of a
  closed stream gives "disturbed". `tla/LazyStream.tla` has the old
  behavior as a value of `Bug`, and a new invariant finds it. Tests do
  the steps of a claim and of a starter in the sequence of the model
  counterexamples (the ABA of the claim, and a stream process that
  starts during the rollback of a starter). Each test fails with the old
  behavior.
- A lock of a process that stopped does not refuse a new lock, and
  `locked?` is false for it. A process that saw that stop, for example
  with its own monitor, can call the stream before the stream gets the
  `:DOWN` message of the holder: Erlang keeps the order of the signals of
  one sender only. Before, the call got "already locked". Now the stream
  finds that the holder is not alive, takes its `:DOWN` message, does the
  usual steps of the stop with the true reason, and then does the call.
- When the owner of a transform stream fails, a side ends only when no
  lock of the two sides exists: the side asks the other side, which
  decides in its own process. Before, a lock that a process took at the
  same moment on the other side could be missed. `tla/TransformLifetime.tla`
  has the handshake, with the old behavior as a value of `Bug`.
- Each message to a stream that can wait before a priority message of the
  same process names its sender: the calls with no wait of the pipe, of
  the tees, and of the `Web.FormData` parser, the end of a pull of a
  source that is a process, the error of an enumerable, and the messages
  between the two sides of a transform stream.
- The tee of a byte stream ends its two branches when its source stopped
  before the tee handled a pull. Before, the tee process failed with a
  `MatchError`.
- A BYOB read that comes between the last chunk of a body and its close
  ends at the close. Before, it could wait forever.
- The live parser of a multipart `Web.FormData`, with the defects that
  `tla/FormDataParser.tla` found:
  - A `get` that waits for a field gets its answer when an iteration or a
    freeze goes past a file part. Before, it waited forever.
  - `Web.FormData.cancel/2`, an abort of the signal, and a stop of the
    owner stop the parser at once, also while the source gives no data.
  - The stream of a file part gets an error when the parse stops before
    the end of the part: the reason of the abort, or a `Web.TypeError`.
    Before, a reader could get the end of a short file. A file part that
    an iteration or a freeze goes past gets a `Web.TypeError`.
  - A stop of the owner runs the end of the parser: the file stream ends,
    and a call raises `Web.TypeError`, not an exit.
- With `[:http2]`, a request whose write fails because the server closed
  the socket, before the client read the close, goes again on a new
  connection: the server did not get it. Before, it failed with the error
  of the write (for example `:enotconn`), and the next requests went to the
  same connection and failed too. The connection now closes at such a
  write, and its other requests get their errors.
- A BYOB read of a branch of a tee of a byte stream ends when the source
  is canceled during the read of the tee, for example when the owner of the
  source stops. The cancel drops the buffer of the read, thus the read ends
  with a view of 0 bytes in a new buffer of the same size. Before, the read
  waited forever.
- A parsed `Web.FormData` whose parser stopped, for example after an abort
  of its body, raises `Web.TypeError` for a field that the parser did not
  read, as a stream that is gone does. It exited with `:noproc` before.
- A change of a `Web.URLSearchParams` of a URL runs the "update steps" of
  the URL Standard: a change that gives an empty serialization removes the
  `?` of the URL, and a change on a URL with no query gives the URL a
  query. Before, the URL kept its old query in these two cases. The request
  target of `Web.fetch/2` also has the changed query.
- A pipe to a stream that is closed or errored cancels the source. Before,
  the promise of the pipe did not settle.
- The last chunk of a pipe is not lost when the source closes during a
  read.
- An iteration of `Web.Headers` gives each value of `set-cookie` as a pair
  of its own, as the steps "sort and combine" of the Fetch Standard
  specify. `Enum.count/1` counts the pairs.
- `Web.Response.form_data/1` of an `application/x-www-form-urlencoded` body
  keeps a `"?"` at the start of the body as a part of the first name. Only
  the constructor of `URLSearchParams` removes it.
- `Web.fetch/2` and `Web.connect/2` connect to an IPv6 address, such as
  `http://[::1]:8080/`, `tcp://[::1]:8080`, `Web.connect("[::1]:8080")`, and
  `Web.connect(%{hostname: "::1", port: 8080})`. Before, Erlang did not try
  the address, and the result was `:nxdomain`. The text of an address for
  `Web.connect/2` takes an IPv6 address in brackets, as a URL does.
- `Web.DecompressionStream` decodes only as the reader takes the chunks.
  Before, one write decoded all its data at once: a gzip write of 20 KiB
  that expands to 20 MB put 20 MB in the queue of the stream. Now the
  stream keeps less than 200 KB, and the write waits for the reader.
- A cancel of a stream that closed with chunks in its queue discards the
  chunks and calls the cancel callback of the source, as the Streams
  Standard specifies: such a stream is readable until a read takes the last
  chunk. Before, the cancel had no effect, and a read got the chunks.
- A stream that closes with chunks in its queue stays readable until a
  read takes the last chunk, as the Streams Standard specifies. An error,
  or the abort of the signal of a fetch, at that time puts it in the
  errored state and discards the chunks. Before, the error had no effect:
  the abort of a fetch did not error a complete body that no process
  read.
- A URL with an upper-case scheme, such as `HTTPS://example.com/a`, keeps
  its host. Before, the host was `https` and the path was
  `//example.com/a`.
- `Web.MIME.parse/1` refuses a type with a line feed, such as
  `"text\n/html"`, as the MIME Sniffing Standard specifies.
- The enumerator of `Web.ReadableStream.from/1` stops when its stream
  process stops. Before, it stayed.
- The HTTP worker stops when the process that called `fetch` stops before
  the body. Before, the bridge and the worker stayed.
- A stream that a process reads with `Enum`, with `for`, or with a body
  function such as `Web.Response.text/1` keeps no chunk. Before, each read
  made a promise, and the promise kept its chunk for the linger time of
  5 seconds: a read of 256 MiB left 4235 processes and 268 MB in memory.
  The memory of a stream is now flat for each speed. A parse of a 1 GiB
  form upload added 1156 MB at its peak, and now adds 2.8 MB.
- `Web.fetch/2` ignores an informational response, such as 103 Early Hints
  or 100 Continue, that comes before the response. Before, it became the
  response, with no body.
- `Web.TransformStreamDefaultController.wait_for_capacity/1` continues
  when a read waits. Before, it had no end with the default limit of the
  readable side.
- A reducer of `Enum` that throws or exits releases the lock of the
  stream.
- A write to a `Web.Socket` that waits for a slow peer does not stop the
  reads of the socket. Before, the process of the socket sent the bytes:
  while a write waited, the socket did not read, and the two sides could
  wait for each other with no end.
- A write to a `Web.Socket` has no time limit. Before, a write that took
  more than 5 seconds failed with `:closed`, while the socket was open.
- The time of the write requests that wait in a writable stream does not
  increase with the square of their number.
- A message to a `Web.MessagePort` that has no listener at that time is not
  lost: it stays in the port message queue.
- A listener of a `Web.MessagePort` or a `Web.BroadcastChannel` can call
  each function of its port or channel. Before, a listener that sent a
  message on its port stopped the port.
- A listener that raises does not stop its port, its channel, or its event
  target. The error goes to the log.
- A slow listener of a `Web.BroadcastChannel` delays only its channel.
  Before, one process for each channel name, with a name in `:global`,
  delivered each message to one channel at a time and waited for it. A
  listener that did not return stopped all the channels of that name in
  the cluster, and the queue of that process had no limit.
- The application starts when an application of the user has started the
  default scope of `:pg`. The broadcast channels now have their own scope.
- `Web.structured_clone/2` accepts an improper list. Before, it raised
  `FunctionClauseError`.
- Two listeners from the same code with different values of their
  variables are two listeners of an event target. Before, the second one
  was ignored, and the removal of one removed the two.
- `Web.Console.assert/2` writes nothing for a value that is not `false` and
  not `nil`. Before, it wrote an error for a value such as `1`.
- `Web.Console.table/2` accepts a list of values that are not maps.
  Before, it raised `FunctionClauseError`.
- `Web.Performance.measure/2` finds a mark when a measure has the same
  name.
- The parser of `multipart/form-data` keeps each backslash of a field name
  and of a file name. Before, it removed them: the file name
  `C:\dir\file.txt` became `C:dirfile.txt`. Only a backslash before a
  quotation mark inside the text is an escape. The parser also reads the
  escapes `%0A`, `%0D`, and `%22` of a name, which a browser writes.
- A write to a `Web.Socket` of a chunk that is not bytes rejects with the
  `Web.TypeError`, and the writable side has that error. Before, the error
  had the form `{:transport_error, error}`, but the transport did not fail.
- `Web.AbortSignal.unsubscribe/1` removes the subscription from the signal.
  Before, the signal kept each subscribed process until that process
  stopped.
- The helper processes of `Web.AbortSignal.any/1` stop when the new signal
  stops.
- An errored stream stops after the linger time, also with chunks in its
  queue. No process can read those chunks.
- `Web.ArrayBuffer.new/1` does not leave data behind. Before, each buffer
  left one row with all its bytes in a table, and nothing removed the row.
  Thus each `array_buffer/1` of a body kept its bytes until the VM stopped.
  Each read of a buffer also called one process.
- A BYOB read with a view of a detached buffer gives a rejection. Before,
  it raised in the stream process.
- The example `examples/secure_byob_stream.exs` operates again. It used the
  field `:task` of the old promise.
- `Web.DecompressionStream` gives `Web.TypeError` when the stream closes
  before the end of the compressed data, and when data comes after that
  end. Before, it accepted such data and gave a part of the result, or
  ignored the remaining data, with no error.
- A readable stream does not call `pull` again and again when `pull` gives
  no chunk immediately. Before, the stream called such a `pull` without a
  pause: 36,725 calls in 300 ms in a measurement, each one in a new process.
  A socket that waited for data used the processor continuously.
- A readable stream with the limit 0 calls `pull` when a read waits, as the
  Streams Standard specifies. Before, it did not pull.
- `Web.Socket` settles its promises `opened` and `closed` when one of its
  streams stops with a failure. Before, a process that awaited `closed`
  waited without end.
- A write or a close of the writer of a `Web.Socket` that waits for the
  connect rejects with the error of the failure when the connect fails, as
  `closed`. Before, it could reject with "the socket is closed": the
  server answered the write before the rejection of `closed` came to the
  process of the promise, and the write read `closed` when it was still
  pending. `tla/SocketClose.tla` has the properties `WriteError` and
  `WriteSettled`, and the `Bug` value `"write_reads_closed"`.
- A write to a `Web.Socket` that is in flight when the peer closes the
  connection gets the result of its send. When its bytes are at the peer,
  the write fulfils. When the close of the transport stops the send, the
  write rejects with that `SocketError`. Before, the write rejected with
  "The stream is closed.", also when the peer had its bytes and answered
  them. The writable side still closes, after that write.
  `tla/SocketClose.tla` has the property `FlightResult`, and the `Bug`
  value `"close_rejects_flight"`.
- `Web.ReadableStream.tee/1` gives an error of the stream to the two
  branches immediately, as the Streams Standard specifies.
- `Web.fetch/2` rejects when the server gives no response headers, or stops
  in the body, for the receive time. Before, such a request waited without
  end unless it had a signal.
- `Web.fetch/2` rejects when the body of the request is already read.
  Before, it sent the request with an empty body and gave no error.
- `Web.CountingGovernor` does not lose capacity when a process stops with
  a token. Before, the token of a process that stopped was never released.
  With the new promise engine, this also occurred when the owner of
  `Web.Governor.with/2` stopped during the work, and each subsequent
  acquisition then waited without end.
- An acquisition waits no longer when the governor stops during the wait.
  It rejects.
- An abort after the grant keeps no data in the governor. Before, each such
  abort left one reference in the governor.
- An ended stream with the linger time `:infinity` stops after its owner
  stopped. Before, a lock on such a stream kept it without end.
- A pipe with a source that has no end stops after the processes that use
  it stopped. Before, such a pipe continued without end when its owner
  stopped normally.
- A `cancel` callback of a readable stream, or a `close` callback of a
  writable stream, that raises does not stop the stream process. The
  promise of `cancel` or `close` rejects with the thrown value, as the
  Streams Standard specifies. After a `close` callback that raises, the
  stream is in the errored state.
- A stream that is ended and empty stays for the linger time after its
  owner stopped normally. Before, it stopped immediately, and a process
  that got the stream in a message could get `Web.TypeError` from
  `get_reader`. `Web.Dispatcher.TCP` had this failure when the peer closed
  the connection immediately.
- `Web.URL` does not keep each host in a table. The table had no limit, and
  it was necessary only for the Node.js call that is now removed.
- A stream subscribes to its ambient `Web.AbortSignal` in its own process.
  Before, each such stream started one more process that did not stop.
- A read from an errored stream gives the error of the stream. Before, a
  reader could get "This reader is no longer locked."
- `Web.ReadableStream.from/1` accepts an enumerable that halts itself, such
  as `Stream.take/2`. Before, the stream raised `CaseClauseError`. The
  chunks `nil` and `:done` are usual chunks.
- `Web.ReadableStream.from/1` puts the stream in the errored state with the
  exception of an enumerable that raises. Before, the read waited for the
  task timeout.
- `Web.WritableStream.ready/2` returns when the stream stops. Before, it
  waited with no limit.
- `Web.URLPattern` uses the Unicode properties `ID_Start` and `ID_Continue`
  for the name of a group. Before, it accepted each character below U+1F000.
  A name with a variation selector after its first letter does not raise
  `MatchError`.
- The WPT fixture loader keeps each surrogate pair. Before, it removed a
  combining mark above U+FFFF that came first in a string, and the tests
  did not get the real input.
- `Web.Promise` inspect coverage no longer relies on a sleep-driven race for
  the in-progress pending-state assertion in `test/web/promise_test.exs`.
- `Web.Dispatcher.TCP` now seals end-to-end TCP backpressure by reading from
  the socket only inside the proxy stream's `pull` callback, allowing the
  socket transport to enter passive mode once its internal readable high-water
  mark is saturated.
- `Web.Dispatcher.TCP` cancellation, abort, reader-owner exit, and mid-pull
  socket failures now all converge on prompt bridge shutdown, socket close,
  and capability revocation without leaking reader locks.
- `Web.ReadableStream.from/1` now halts suspended enumerable continuations on
  cancellation, ensuring `Stream.resource/3` finalizers run even when the
  stream is cancelled before exhaustion.
- `Web.Stream` now supports optional `cancel_on_reader_exit` handling for
  readable producers, allowing transports and enumerable helpers to revoke
  themselves as soon as the locked reader disappears.
- `Web.Socket` write failures now close the readable side cleanly while
  surfacing the write error through the writable side, instead of reporting a
  generic transport teardown across both directions.
- Added targeted dispatcher and compression termination coverage, restoring
  the full suite to stable `100.0%` coverage with empirical TCP saturation
  proof and strict Credo compliance for the refactor.
- `Web.TransformStream` readable queue accounting now falls back to the
  writable-side high-water mark when a supplied readable strategy reports an
  invalid watermark, keeping readiness and desired-size tracking stable.
- `Web.BroadcastChannel` close and `onmessage` control paths now treat missing
  runtime registrations defensively, raising clear argument errors for unknown
  refs and returning safe no-op behavior where appropriate.
- `Web.EventTarget` listener cleanup now remains stable across nested
  dispatches, self-cast add/remove flows, pre-aborted signals, token signals,
  pid signals, and abrupt watcher-owner shutdown.
- `Web.Stream` now replies to writable-stream abort callers before draining
  queued failures, restoring low-latency priority signaling under mailbox
  pressure.
- Expected negative-path tests for governors, multipart parser startup, and
  IDNA node restarts now capture their logs locally so the full suite stays
  quiet without muting real failures.
- Added targeted `TextDecoder` and `ArrayBuffer` coverage cases, bringing
  the full `mix precommit` gate back to stable `100.0%` coverage.
- `Web.structured_clone/2` and `Web.MessagePort.post_message/3`: a message
  port after a buffer in the transfer list became the wrong port, or no
  port, in the clone.
- `Web.Response.json/1` with a map that has the key `:body` read the map as
  a response, and rejected with `Web.SyntaxError`. It now makes a JSON
  response, as `Response.json(data)`.
- `Web.Uint8Array.new/3` raises `Web.RangeError`, not `ArgumentError`, for
  an offset or a length out of the buffer, as ECMAScript specifies.
- `Web.atob/1` and `Web.btoa/1` raise a `Web.DOMException` with the name
  `"InvalidCharacterError"`, not `Web.TypeError`, as the HTML Standard
  specifies.
- `Web.AbortSignal.timeout/1` converts the time as an `unsigned long long`
  with `[EnforceRange]`: a float is truncated, and a value out of the range
  raises `Web.TypeError` before a process starts. Before, such a value
  raised `ArgumentError` after the signal process started. A time of more
  than 2^42 ms gives a signal that does not abort.
- `Web.ArrayBuffer.new/1` raises `Web.RangeError`, not `Web.TypeError`, for
  a negative length, as ToIndex of ECMAScript specifies.
- `Web.LockManager.request/2,3` converts the name `nil` to `"null"`, as
  Web IDL converts `null` to a `DOMString`. Before, it became `""`.
- `Web.FormData.set/4` moved the entry to the end of the form. The new
  entry now replaces the first entry with the name, at its position, and
  the function removes the other entries with the name, as the
  XMLHttpRequest Standard specifies.
- `Web.FormData.append/4`, `set/4`, `delete/2`, and `Enum.into/2` on a live
  form discarded the bytes of each file: the files of the new form kept
  their `size`, but `Web.Blob.text/1` gave `""`. Each file of the new form
  now keeps the bytes that no reader took. A file that the change finds
  has its bytes in memory, and a file that has a stream keeps its stream,
  with the rest of its bytes in the queue. The process that called
  `form_data/1` gets these streams. A file that a reader read, or that the
  enumeration discarded, rejects a read with `Web.TypeError`.
  `tla/FormDataParser.tla` has the property `KeepsFileBytes` and the `Bug`
  value `"freeze_discards"`.
- `Web.FormData.get/2`, `get_all/2`, and `has/2` on a live form waited
  with no end when the answer came after a file part that no reader read.
  The parser went past a file part only for the pulls of its stream. Thus
  a process that held the file, and that did not read it, waited for
  itself. The parser now puts the rest of the bytes of the file part in
  the queue of the file stream, in memory, and reads the body until it has
  the answer. The functions wait for the body, but not for a reader of a
  file. The file keeps its bytes. A pull that a file stream sent before a
  change of the form, and that came after the stop of the parser, put the
  stream in the errored state, and the stream discarded its bytes. A
  stream that has its end now stays closed. `tla/FormDataParser.tla` has
  the property `ClosedStaysClosed` and the `Bug` values
  `"wait_for_reader"`, `"no_buffer"`, and `"late_pull_errors"`.
- The parse of a `multipart/form-data` body accepts a part with an empty
  name (`name=""`), as "parse multipart/form-data headers" of the Fetch
  Standard specifies: only a part with no name is a failure. Before, the
  parse rejected the body with `Web.TypeError`, thus `Web.FormData.append/4`
  with the name `""` gave a form that `Web.Response.form_data/1` could not
  read again.
- `Web.URL.new/2`, `parse/2`, and `can_parse/2` parse the text of the
  base first, as the URL Standard specifies: a base that is not a valid
  URL is a failure, and the base gets the serialization of its URL. Before,
  the parser used the text of the base with no parse: `"x"` with the base
  `"  http://a.example/\t"` or `"http:a.example/x"` was a failure, and
  `"//b.example/"` with the base `"file://h:1/c"`, which is not a valid
  URL, gave `file://b.example/`.
- The empty input with a base that has an opaque path, such as `""` with
  the base `"about:blank"`, is a failure, as the "no scheme state" of the
  URL Standard specifies. Before, it gave the base.
- A ":" with no digits after the host, as in `"foo://h:/"`,
  `"http://[::1]:/"`, or `"//h:/x"` with the base `"foo://a/b"`, is valid,
  and the port stays null, as the "port state" of the URL Standard
  specifies. Before, the parser refused an empty port in a URL that is not
  special, and after a host in brackets.
- A reference with a file base whose first path segment is a Windows
  drive letter keeps that drive letter, as the "file slash state" and the
  "shorten" step of the URL Standard specify. `"/b"` or `"file:/b"` with
  the base `"file://h/c:/x"` gives `file://h/c:/b`, and `".."` with the
  base `"file:///c:/x"` gives `file:///c:/`. Before, the result had no
  drive letter.
- A `file:` input uses the base only when the base is a file URL, as the
  "file state" of the URL Standard specifies. `"file:.//b"` with the base
  `"file:///x/y"` gives `file:///x//b`. With no file base, the rest of the
  input is the path: `"file:..//b"` and `"file:%2e//b"` give `file:////b`.
  Before, the parser did not use the file base for `"file:.//b"`, and the
  empty segment after `".."` or `"%2e"` was lost.
- A dot written as `%2e` or `%2E` in a path segment of a reference with a
  base is a dot, as the "path state" of the URL Standard specifies:
  `"/b/%2e/../c"` with the base `"http://h/x"` gives `http://h/c`. Before,
  the merge with the base did not see `%2e`, `.%2e`, `%2e.` or `%2e%2e`
  as a dot segment before a `".."`, and the result was `http://h/b/c`.

## [0.4.0] - 2026-04-17

### Added

- `Web.Governor`, `Web.AbortableGovernor`, `Web.Governor.Token`, and
  `Web.CountingGovernor` for TC39 concurrency-control proposal-aligned
  concurrency limiting, including FIFO acquisition, abortable acquisition,
  token release helpers, and `Governor.with/2` / `Governor.wrap/2`
  ergonomics.
- `examples/fetch_pool.exs`, demonstrating pooled `Web.fetch` usage with
  `CountingGovernor`.
- `Web.File`.
- `Web.FormData` struct and streaming multipart parser.
- `Web.MIME` for MIME parsing, normalization, and signature-based sniffing
  used by response body helpers.
- `Web.URLPattern` with WHATWG-style pattern parsing, compilation, matching,
  generation, component comparison, and ambient route param injection via
  `match_context/3`.
- `Web.URLPattern.Cache`, `Web.URLPattern.Parser`, and
  `Web.URLPattern.Compiler`.
- `Web.AsyncContext` for BEAM-native async context propagation.
- `Web.AsyncContext.Variable` for scoped context values that participate in
  snapshot capture and restoration.
- `Web.AsyncContext.Snapshot` for capturing registered variables, logger
  metadata, `$callers`, and ambient abort signals.
- `Web.CustomEvent` for lightweight event payload construction.
- `Web.EventTarget` with listener registration, `once` handling, callback
  deduplication, and `AbortSignal`-driven listener cleanup.
- `Web.Performance` User Timing support with `mark/1`, `measure/1-3`,
  `getEntries*`, `clearMarks*`, and `clearMeasures*`.
- `Web.Console` helpers backed by Erlang `:logger`, including `assert`,
  `count`, `countReset`, `time`, `timeLog`, `timeEnd`, `trace`, grouping,
  and ASCII `table` rendering.
- `examples/streaming_upload_proxy.exs` demonstrating a WHATWG-only multipart
	ingestion flow (`Response.form_data/1` + `FormData.get/2`) that streams a
	simulated `1 GiB` file to a writable sink while reporting memory checkpoints.
- `examples/async_runtime_power.exs`, a runtime-focused demo showing ambient
  aborts, logger metadata, console grouping, multipart file parsing, and
  `CompressionStream` working together across process boundaries.

### Changed

- `README.md` now documents governor-based concurrency limiting and notes
  that `web` keeps `Web.fetch/2` unchanged instead of adding a custom
  `fetch(..., governor: ...)` option, matching the Stage 1 TC39
  concurrency-control proposal (`tc39/proposal-concurrency-control`,
  advanced to Stage 1 in July 2024).
- `use Web` now aliases `Web.Governor`, `Web.AbortableGovernor`, and
  `Web.CountingGovernor`.
- `use Web` now aliases `Web.AsyncContext`.
- `Web.URL` now aligns its internal state and serialization around WHATWG
  `search` and `hash` semantics, with improved special/non-special setter
  behavior, `file:` path normalization, IDNA handling, and rclone URL
  serialization.
- `Web.URLPattern` now reuses `Web.URL.Punycode` for host ASCII
  normalization and preserves the leading slash for malformed
  scheme-looking pathname inputs.
- `Web.Request.new/2`, `Web.Resolver.resolve/1`, and
  `Web.Dispatcher.TCP` now handle malformed, path-only, and remote-like
  targets more defensively.
- `Web.Response.blob/1` and response content-type resolution now parse
  explicit MIME types and sniff bodies when headers are absent or fall back
  to generic binary types.
- `Web.Promise.new/1` and `Web.Stream` task callbacks now capture and restore
  `Web.AsyncContext` snapshots, preserving logger metadata, scoped variables,
  `$callers`, and ambient abort signals across spawned tasks.
- Streams created inside `Web.AsyncContext.with_signal/2` now auto-bind to the
  ambient signal and cancel themselves when it aborts.
- `Web.ReadableStreamDefaultReader.read/1` now returns WHATWG-style
  `%{value: term(), done: boolean()}` results inside `%Web.Promise{}` values
  and rejects with the stored stream error reason when reads fail.
- `Web.ReadableStreamDefaultReader.cancel/2` now returns the underlying
  cancellation promise so callers can await stream shutdown.
- `Web.ReadableStream.pipe_to/3` now consumes WHATWG-shaped read results from
  default readers.
- `Web.TransformStream.new/2` now accepts `:readable_strategy` as the primary
  readable-side queue option and keeps `:writable_strategy` as a legacy alias.
- `Web.FormData.Parser` now captures and restores `Web.AsyncContext`
  snapshots, auto-binds to ambient abort signals, and propagates that context
  into live file streams it creates on demand.
- `Web.Application` now eagerly initializes the singleton
  `Web.URLPattern.params/0` variable during boot so route-param context stays
  stable across processes in async workloads and tests.
- `Web.Console.group/1` now keeps `group_depth` in logger metadata so grouped
  output survives async-context snapshot restore across task boundaries.
- `Web.CompressionStream` and `Web.DecompressionStream` now emit context-aware
  zlib observability logs from restored task contexts, including ambient
  metadata such as `request_id`, `user`, and console grouping depth.
- URL and MIME compliance coverage is now split into focused WPT-backed test
  suites, and `mix precommit` now uses exported coverage data so the full
  gate reports stable `100.0%` coverage summaries.

## [0.3.0] - 2026-04-10

### Added

- `Web.Stream` behaviour that abstracts streaming state machine.
- `use Web.Stream` macro.
- `Web.TransformStream` that uses `use Web.Stream`
- `Web.ReadableStream.pipe_to/3` and `Web.ReadableStream.pipe_through/3` for composable, backpressure-aware stream pipelines with optional `AbortSignal` interruption.
- `Web.Promise` with `resolve/1`, `reject/1`, `then/2`, `catch/2`, `all/1`, `all_settled/1`, `any/1`, and `race/1` helpers for composing async workflows.
- `examples/stream/byte_counter_stream.exs` demo showing a custom `use Web.Stream` byte counter and a `Web.TransformStream` byte counter producing the same byte total.
- WHATWG-style text encoding APIs: `Web.TextEncoder`, `Web.TextDecoder`,
  `Web.TextEncoderStream`, and `Web.TextDecoderStream`.
- `Web.ByteLengthQueuingStrategy` and `Web.CountQueuingStrategy` for
  strategy-aware stream buffering.
- `Web.CompressionStream` and `Web.DecompressionStream` for
  WHATWG-style gzip, deflate, and deflate-raw stream transforms.
- `BENCHMARKS.md` draft with selective-receive, abort-latency, GC-isolation,
  and throughput measurements for the responsive-core changes.

## Changed

- `Web.ReadableStream`, `Web.WritableStream` now use `use Web.Stream`.
- `Web.TransformStream` now follows WHATWG-style transformer callbacks:
  `start/1`, `transform/2`, and `flush/1`, with support for `:ok` or
  `%Web.Promise{}` returns.
- `examples/stream/byte_counter_stream.exs` now uses `ReadableStream.pipe_to/3` and `ReadableStream.pipe_through/3` instead of manual pump logic.
- `Web.fetch/2` now returns `%Web.Promise{}` and `await/1` now unwraps fulfilled values or exits with the rejection reason.
- Body readers such as `Response.text/1`, `Response.json/1`, `Request.array_buffer/1`, and writer operations such as `WritableStreamDefaultWriter.write/2` now return `%Web.Promise{}` values.
- `Web.Body.clone/1` now returns `{original, clone}` directly instead of an `{:ok, ...}` tuple.
- `Web.Body.text/1` now decodes through `Web.TextDecoder`, preserving UTF-8
  correctness across streamed chunk boundaries and honoring replacement or
  fatal decoding semantics.
- `Web.ReadableStream.tee/1` now uses bounded branch buffering so a fast branch
  can progress independently of a slower branch up to the configured queue
  size.
- `Web.Stream` now parks transform writes on readable backpressure instead of
  over-buffering producer-consumer queues.
- `Web.Stream` now routes internal control signals through ref-tagged receives,
  uses local priority messaging when available, and sets stream message queues
  to `:off_heap`.
- `README.md` now includes benchmark highlights for the responsive-core
  changes.

## [0.2.0] - 2026-04-03

### Added

- `use Web` macro for easier API usage and module aliasing.
- `await` macro in `Web`.
- `Web.Stream.__using__/1` macro for reusable stream module setup (`@behaviour` + `start_link/1`).
- Spec-compliant `Web.ReadableStream` built on `:gen_statem`.
- Constructor-style `new/2` DSL macro.
- `ReadableStream.new/1`, `ReadableStream.tee/1`, and `ReadableStream.from/1`.
- Body mixin (`Web.Body`) now shared by `Web.Request` and `Web.Response` with these helpers:
	- `text/1`
	- `json/1`
	- `array_buffer/1`
	- `bytes/1`
	- `blob/1`
	- `clone/1` (via `ReadableStream.tee/1`)
- Body mixin behavior details implemented:
	- Disturbed-body guard (`body already used`) for repeated reads.
	- Shared content-type inference in constructors when header is not provided.
- Typed Web data types implemented:
	- `Web.ArrayBuffer`
	- `Web.Uint8Array`
	- `Web.Blob`
- Typed body normalization implemented in `Request.new/2` and `Response.new/1` for:
	- `nil`
	- binary/string body
	- `%Web.URLSearchParams{}`
	- `%Web.Blob{}`
	- `%Web.ArrayBuffer{}`
	- `%Web.Uint8Array{}`
	- generic enumerables via `ReadableStream.from/1`
- Content-type inference implemented for:
	- `%Web.URLSearchParams{}` -> `application/x-www-form-urlencoded;charset=UTF-8`
	- binary/string body -> `text/plain;charset=UTF-8`
	- `%Web.Blob{type: type}` when `type` is non-empty
- Response factories implemented:
	- `Response.error/0`
	- `Response.json/2`
	- `Response.redirect/2`
- Protocol-agnostic HTTP status code mapping moved to `Web.Dispatcher.HTTP`.
- `Web.Headers` now implements `Enumerable` protocol (count, member?, reduce).
- `Web.Headers` now implements `Inspect` protocol with automatic redaction of sensitive headers (authorization, cookie, set-cookie, proxy-authorization).
- Request method normalization to uppercase via `String.upcase()`.
- Lazy Blob part traversal in `ReadableStream.from/1` ensures no eager flattening.
- Verified all body-reading methods honor the `[[disturbed]]` state via guard checks.
- Verified stream cloning via `tee/1` maintains branch independence and isolation.

### Changed

- `ReadableStream` refactored so the stream is the process itself.
- `Response.new/1` now accepts optional `:status_text` parameter (defaults to `""`).
- Additional module and examples documentation.

## [0.1.0] - 2026-03-29

### Added

- Core Fetch API surface: `fetch`, `Request`, `Response`, and `Headers`.
- Core URL and cancellation APIs: `URL`, `URLSearchParams`, `AbortController`, and `AbortSignal`.
