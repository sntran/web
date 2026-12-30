# Web Platform Tests

The tests use the files of **web-platform-tests (WPT)**: the JavaScript files
run in QuickJS, and some files have a port to ExUnit, with the JSON data of WPT.
Property tests, and conformance tests against the TLA+ specifications, examine
the processes: see [Specifications](specifications.md). The line coverage is 100
%.

## The results

| Suite | WPT tests | Pass | The runner lacks a feature | The library differs | The Standard changed the test | Not in the scope of the library |
| --- | --- | --- | --- | --- | --- | --- |
| `Headers` | 287 | 153 | 0 | 0 | 0 | 134 |
| `TextEncoder`, `TextDecoder`, and their streams | 12101 | 11888 | 13 | 0 | 2 | 198 |
| `URL` and `URLSearchParams` | 4869 | 4869 | 0 | 0 | 0 | 0 |
| `URLPattern` | 373 | 373 | 0 | 0 | 0 | 0 |
| The streams, the readers, the writers, and the strategies | 1226 | 1188 | 20 | 1 | 0 | 17 |
| `CompressionStream` and `DecompressionStream` | 318 | 310 | 0 | 0 | 0 | 8 |
| `Request`, `Response`, the body, and `data:` URLs | 930 | 860 | 6 | 6 | 3 | 55 |
| `fetch` and its redirects | 755 | 438 | 2 | 0 | 8 | 307 |
| The HTTP cache of `fetch` | 120 | 107 | 0 | 0 | 0 | 13 |
| `CacheStorage` and `Cache` | 151 | 142 | 4 | 0 | 0 | 5 |
| `Blob`, `File`, and `FormData` | 647 | 508 | 0 | 0 | 0 | 139 |
| `AbortController`, `AbortSignal`, `Event`, and `EventTarget` | 76 | 76 | 0 | 0 | 0 | 0 |
| `performance`, its marks and measures, and `PerformanceObserver` | 218 | 208 | 10 | 0 | 0 | 0 |
| The "resource" entries of Resource Timing | 89 | 87 | 0 | 0 | 0 | 2 |
| `EventSource` | 84 | 69 | 2 | 0 | 0 | 13 |
| `WebSocket` | 306 | 286 | 1 | 0 | 4 | 15 |
| `CloseEvent` | 14 | 14 | 0 | 0 | 0 | 0 |
| `WebSocketStream` | 97 | 85 | 9 | 1 | 2 | 0 |
| `WebSocketError` | 10 | 10 | 0 | 0 | 0 | 0 |
| `structuredClone()`, `MessageChannel`, `MessagePort`, `MessageEvent`, and `BroadcastChannel` | 555 | 487 | 31 | 0 | 0 | 37 |
| `setTimeout()`, `setInterval()`, and `reportError()` | 18 | 16 | 1 | 0 | 0 | 1 |
| `navigator.userAgent` | 12 | 6 | 0 | 0 | 0 | 6 |
| `navigator.locks`: `LockManager` and `Lock` | 134 | 112 | 7 | 0 | 0 | 15 |
| `crypto`, `Crypto`, `SubtleCrypto`, and `CryptoKey` | 35487 | 31141 | 14 | 4329 | 0 | 3 |

53433 of 58877 tests pass. The tests that are not in the scope of the library
use `XMLHttpRequest` or `FileReader`, a typed array other than `Uint8Array` or a
`DataView`, the guard of the forbidden headers of a browser, a part of a response
or the response of a `POST` request in the HTTP cache, the `FileList` of HTML, the
shared memory of JavaScript, the conversion of JavaScript of a value to a string,
the origin of a document and the header `Origin`, the URL of a document in the
header `Referer`, the opaque response of a manual redirect, the CORS check, media
elements, Local Network Access (`targetAddressSpace`), the mixed content check of
a secure context, a cookie store, a canvas or an image of HTML, `Notification`,
IndexedDB, user activation, the members of `navigator` for a browser, other
windows, the back/forward cache, storage buckets, or a string of code as the
handler of a timer.

The library will not have them: `Web.fetch/2` and the functions of `Web.Blob`
replace `XMLHttpRequest` and `FileReader`, and a server runtime, such as Node.js
and Deno, sends each header that the caller gives.

A library has no document, thus a blob URL has an opaque origin:
`blob:null/<UUID>`. A view of the library is a `Web.Uint8Array`: the view of a
byte stream, of a chunk of a body, and of `Web.Crypto.get_random_values/1` (33
tests).

## The differences of the library

The differences of the library are:

* A body accepts a binary of Elixir as a chunk of bytes. The Standard
  accepts only a `Uint8Array` (5 tests).
* `json/1` of a body gives a JSON object as a map, and a map has no
  sequence of its keys. Thus the keys of the object do not stay in the
  sequence of the text (1 test).
* `TextEncoderStream` converts a chunk with `String.Chars`, not with the
  rules of JavaScript: `nil` becomes `""`, not `"undefined"`.
* `ByteLengthQueuingStrategy` gives the byte length of a binary of
  Elixir, and the runner gives a JavaScript string as a binary:
  `size("potato")` is 6, where the Standard gives `undefined`. A JavaScript
  object is not a map, thus the strategy does not read its property
  `byteLength` (1 test).
* With TLS, the `ssl` application of Erlang/OTP ends the connection when the
  peer closes it. Thus `allow_half_open: true` of `Web.connect/2` keeps the
  writable side open only for a TCP socket, not for a TLS socket.
* A write of a `WebSocketStream` is complete when the socket takes the
  bytes, and a socket of the VM takes a message of 8 MiB at once. Thus a
  write to a server that reads nothing does not wait (1 test).
* The library has no algorithm of the Modern Algorithms in the Web
  Cryptography API that `:crypto` of Erlang/OTP does not give: AES-OCB,
  KMAC, Argon2, cSHAKE, TurboSHAKE, and KangarooTwelve (2382 tests).
* `:crypto` has ML-KEM and ML-DSA only with OpenSSL 3.5 or later. The
  counts of the table for the Web Cryptography API are the counts of
  Erlang/OTP 29.2 with OpenSSL 3.5.10, and of
  [BEAM.com](https://github.com/sntran/BEAM.com), which uses Erlang/OTP
  29.2 with OpenSSL 4.0.4 by default. With an older OpenSSL, the files of
  ML-KEM and ML-DSA do not run. `:crypto` cannot make an ML-KEM key from a
  seed, and does not give the seed of an ML-KEM key that it generates. Thus
  the library cannot import a private key of ML-KEM, or export an ML-KEM
  private key that it generated, and it has no hybrid KEM (1947 tests).
  Crypto 5.9 and 5.10 (Erlang/OTP 29.0 and 29.1) also cannot make an
  ML-DSA key from a seed, and have no context string for ML-DSA. There, the
  library cannot export an ML-DSA private key that it generated, or sign
  with a context: 31075 tests pass (66 fewer).

## Tests that disagree with a Standard

The pinned commit of WPT has two tests of the body of an empty `FormData` that
disagree with a third test of WPT, with RFC 7578, and with each browser: the
library gives the close delimiter, as browsers do.

One test of `fetch/api/abort/general.any.js` expects the abort reason from a
second read of an aborted body. The first read disturbs the body, thus "consume
body" of the Fetch Standard rejects the second read with `TypeError`.

Some tests of `fetch` do not agree with the Standards. Six tests have a response
with no empty line after its headers, which is not complete (RFC 9112, section
8). One test expects the header `Accept-Language`, which the Fetch Standard adds
only for a test tool of a browser. One test expects no type for a blob URL of a
blob with the type `"invalid"`, but the Standard gives each type of a blob.

The pinned commit of WPT has two tests of `TextDecoder` that the current
Encoding Standard changed: after a fatal error, `decode()` starts a new decoder.
The library follows the current Standard.

Four tests of `WebSocket` give an option bag to the constructor, which the
WebSockets Standard does not have. Two tests of `WebSocketStream` expect that
`close()` of the writable side waits for the closing handshake: in
whatwg/websockets#48, it does not wait.

## The runner

The tests also run the JavaScript files of WPT with no change, in the JavaScript
engine QuickJS, against the library. QuickJS runs `testharness.js` and the test
file. A layer makes a JavaScript class for each interface from the WebIDL files
of WPT, and each method calls the Elixir function of the library through a port.
The layer converts the values as WebIDL specifies, and has no other logic: the
library does the work. See `test/support/quickjs/bridge.ex`.

The library can call a JavaScript function, for example the `pull` of a source,
and a promise of the library is a promise in JavaScript. JavaScript does the
steps of a Standard at once: `read()` calls `pull` before it returns. The
library does them in other processes. Thus the runner answers a call only when
all the processes of the run are at rest, and sends the settled promises in a
fixed sequence. The result of each test is the same in each run.

QuickJS is a tool of the tests only. The tests download a pinned release of its
Cosmopolitan build, one file for Linux, macOS, Windows, and the BSD systems, and
examine its SHA-256 hash.

A file with `META: variant` lines runs one time for each variant that the server
can run, with the variant as the query of the page: `?default` on the port `ws`,
and `?wss` on the port `wss`, with the authority of the test certificate in the
setting `:tls_options`. The variants `?wpt_flags=h2` and
`?wpt_flags=websocket-h3` do not run: the server has no HTTP/2 port and no
HTTP/3 port.

The host names of WPT (`web-platform.test` and `not-web-platform.test`, with the
subdomains `www`, `www1`, `www2`, and two IDN subdomains) resolve to 127.0.0.1:
the test support adds them to the host table of `inet_db`, and puts the lookup
in that table first. It also adds them to the variable `no_proxy` of the VM: a
proxy in the environment variables of the machine gets no request of a run.

A file with `META: pac` runs with a proxy. QuickJS runs the proxy auto-config
(PAC) file of the test for each host name of WPT, and the hosts that get
"DIRECT" are the `no_proxy` list. For the time of the run, the setting `:proxy`
sends the `http:` and `ws:` URLs of each other host to the first HTTP port of
the server. The server is a proxy, as `wptserve` is: it serves a request in the
absolute form, and it answers `CONNECT` with the status 200 and then reads the
next requests of the connection.

For a file that loads `idlharness.js`, the global object of the runner is a
dedicated worker. For a `.window.js` file, the global object is a window:
`window` and `self` are the global object, and `postMessage()` of the window
fires the event `message` at the window in a later task. The global object of
each run is an `EventTarget`: `reportError()`, and a listener that throws, fire
the event `error` at it. A file with `.https.` in its path runs in a secure
context. In the files of `html/webappapis/timers/`, `setTimeout()` and
`setInterval()` are the timers of the library, and each callback is a task of
the event loop of the run.

## The server of the runner

The runner has a server of WPT, as `wptserve`, in the test support. A file of
the suites of Fetch, `Cache`, the File API, Resource Timing, and the Performance
Timeline that calls `fetch`, or loads a `.sub.` script, starts a server for its
run, and the server stops at the end of the run.

The `fetch` of that file goes to `Web.fetch/2`, which sends each request over
HTTP to the server. The other files start no server: their `fetch` reads a file
of WPT next to the test. The files for the HTTP cache run with the setting
`http_cache: :private`, because the cache of a browser is a private cache.

A file of the suite of `EventSource` that makes an `EventSource` also starts a
server. The server holds the request of a new `EventSource` until the JavaScript
task that made it ends.

A file of the suite of WebSockets uses the WebSocket ports of the server. The
server holds the opening handshake of a new `WebSocket` or `WebSocketStream`
until the JavaScript task that made it ends.

The runner is also the event loop of the global object of the run: a `WebSocket`
or an `EventSource` gives each of its events to the runner as a task, and
`fetch` gives its response or its network error as a task. The runner gives each
task to JavaScript after the script and its microtasks, as a browser does. Thus
a listener that the script adds after the constructor gets the events of a fetch
that fails at once, and an abort after the call of `fetch` rejects its promise.

The server has two HTTP ports, two WebSocket ports (`ws`, and `wss` with TLS and
a certificate that the runner makes), and an HTTPS port that closes each
connection: it has no HTTPS and no HTTP/2. It gives the files of WPT with their
`.headers` files, does the substitutions of a `.sub.` file and the pipes of the
query (`sub`, `status`, `header`, `slice`, `trickle`, and `gzip`), gives an
`.asis` file as the whole response, and has the Python handlers that the tests
use, written again in Elixir, with the stash of `wptserve`. The watchdog of the
runner times out a test only when the server also has no request in progress.

## The limits of the runner

A structure of the library is a value, and an object of JavaScript is a
reference. Thus the runner keeps one object for a struct that is a field of its
parent, such as `request.headers` or `url.searchParams`: a change of it changes
the field of the parent, as in JavaScript. A relative URL of a test is relative
to the page of the test: the runner gives the URL of the page, as a browser
gives the base URL of a document.

A test that the runner cannot run needs a feature that the runner does not have
yet: a `Worker`, a `WorkerNavigator`, or the interface `WorkerGlobalScope`, the
elements and the frames of a document, or the event `load` and `window.stop()`
(1 test). A string of Elixir is UTF-8, thus a lone surrogate of JavaScript
cannot come to the library. The runner answers a call when the library is at
rest. Thus the library can do a step before the call returns, where JavaScript
does it in a later microtask (4 stream tests), or in a later task (2 tests of a
transferred stream), and the task of a `PerformanceObserver` runs before the
call that made the entry returns, where a browser runs it after the script (4
tests).

The layer calls an event listener or an event handler with the current target as
`this`, and each other callback with no `this` value, and makes a new array at
each read of a `FrozenArray`. The detail `nil` of an entry is `undefined` in
JavaScript, where the Standard gives `null`.

A value that a Standard serializes goes to the library as its parts, and the
library makes the clone: a transfer detaches the JavaScript buffer. The layer
reads a message, and runs its getters, before the library checks the transfer
list (2 tests).

The event `message` of a port or a channel is a task: the runner gives it to
JavaScript after the script and its microtasks, before a later timer. The
library fires the event of a `BroadcastChannel` before the call returns, thus a
close after the post comes too late (1 test).

A `DOMException` of the library has no stack of JavaScript (2 tests). The
executors of a run act for one global object, as the code of one page. An object
or a symbol of JavaScript is a reference in the library, thus its clone is the
same value (5 tests).

Each call of the runner takes some milliseconds: the result of a test that
allows 20 ms between two calls, of a test of `EventSource` that allows 250 ms
more than the reconnection time, and of a test of timers of 0, 1, and 2 ms (1
test) can change from run to run.

## The lists of the failures

`test/wpt/quickjs/expectations/` lists each test that does not pass, with the
group of its cause. A new failure fails the test, and a listed test that passes
also fails it: remove it from the list. To write the lists again after a change
of the library, run:

```shell
WPT_UPDATE=1 mix test test/wpt/quickjs
```
