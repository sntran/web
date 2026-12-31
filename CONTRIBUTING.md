# Contributing

This file gives the rules for each change to this library. The rules come
from problems that the project found. Each rule tells what to do, and why.

## Writing

Write all text in ASD-STE100 Simplified Technical English: the documents,
the comments in the code, the names, the log text, and the commit messages.

- Use short sentences, and one instruction in each sentence.
- Use the active voice, and the words of the STE dictionary where possible.
- Use the technical names of the Standards and of Erlang/OTP with no
  change, for example `ReadableStream`, `AbortSignal`, or `gen_tcp`.

## Web Standards compliance

The public API of this library is the API of the Web Standards (WHATWG, W3C,
WICG, and WinterTC) and of TC39, also of the TC39 proposals, for example
AsyncContext and the governors of the proposal for concurrency control. Its
users must find what a Standard specifies, and nothing that the Standard
does not specify.

- Do not add a public function, callback, option, or field that a Standard
  does not have. An option of a public function is also a public API.
- Give each name of a Standard its Elixir form:
  - functions and fields in snake_case, for example `get_set_cookie/1`
    and `entry_type`;
  - a getter is `name/1`, and its setter is `name/2`, with the name of the
    attribute, for example `Web.URL.hostname/1` and `Web.URL.hostname/2`.
    Do not use a prefix `set_`;
  - a method has the snake_case name of the Standard, for example
    `has/2`, not `has?/2`;
  - the suffix `?` is only for an attribute that is a boolean, for example
    `locked?/1` and `aborted?/1`;
  - a constructor is `new/n`, and a static method is a function of the
    module, for example `Web.Response.json/2`;
  - a constant is a function with no argument and the snake_case name of
    the constant, for example `Web.Event.at_target/0` for
    `Event.AT_TARGET`.
- The library has no extension that no Standard has. Add none unless the
  owner decides it. For example, `Web.fetch/2` has no scheme that the Fetch
  Standard does not have: a TCP connection is `Web.connect/2`.
- Two kinds of Elixir glue stay public: `start_link/1` and `child_spec/1`,
  so that a supervisor can own a process, and the implementations of the
  Elixir protocols, for example `Enumerable`, `Inspect`, and
  `String.Chars`. For example, `to_string/1` gives the bytes of a
  `Web.Uint8Array` as a binary.
- An extension point, for example a behaviour, or a protocol that only the
  library implements, is internal.
- Keep the calling signature of each public function.
- Put each internal need in a private function, in a function with a name
  that starts and ends with two underscores and `@doc false` (for example
  `__start__/3`), or in a module with `@moduledoc false`, for example the
  modules in `Web.Internal`.
- Follow the behavior of the Standard also where it is not the easy
  behavior. For example, `Response.text/1` decodes UTF-8 and replaces each
  byte that is not valid, and an HTTP/2 response has the status text `""`.
- A behavior that a Standard does not specify, for example a time limit or
  a pool of connections, is a setting of the application, not a public
  option.
- Before you push, compare the public API with the API before your change.
  This script prints each public function, callback, and type:

  ```elixir
  for module <- Enum.sort(Application.spec(:web, :modules)),
      {:docs_v1, _, _, _, doc, _, entries} <- [Code.fetch_docs(module)],
      doc != :hidden,
      {{kind, name, arity}, _, _, entry_doc, _} <- entries,
      entry_doc != :hidden,
      not String.starts_with?(to_string(name), "__") do
    IO.puts("#{inspect(module)} #{kind} #{name}/#{arity}")
  end
  ```

  Sort the two outputs before you compare them: the sequence of the entries
  is different on different versions of Elixir.

## Dependencies

- Do not add a runtime dependency for a feature that the library can have
  on Erlang/OTP. For example, the HTTP client of `Web.fetch/2` is in the
  library, with its own connections of HTTP/1.1 and HTTP/2.
- A library that only a benchmark or a test uses is a dependency of the
  environment `:dev` or `:test` only.

## Processes

- A process that owns a resource, for example a socket, must always answer
  its messages: an abort, a reader, and a time limit. It must not wait in a
  blocking call.
- A process asks its socket for one message at a time (`active: :once`),
  and asks for the next message only after it handled the message before.
  Do not let a library ask the socket for a message for you: two requests
  for a message can put two messages in the mailbox, and the mailbox then
  grows with no limit.
- Set a flag before the step that it tells about. For example, a process
  sets its flag "asked" before it asks the socket for a message: the
  message can come before the next line of the code. Thus the flag tells
  the truth at each time, also for a test that suspends the process.
- Each buffer has a limit: 64 KiB of data that no reader took, and one
  message or one decoded piece more. A decoder makes its next piece only
  when the reader has space for it. Thus a small compressed input that
  expands much does not fill the memory.
- A zlib handle belongs to the process that opens it. Open it in the
  process that uses it, for example the worker of a stream, and close it on
  each path to the end: the end of the data, a cancel, and an abort.
- Release each resource on each path to the end of a process: a return of
  a connection to its pool, a close, a stop of a helper process.
- Do a step again only when it cannot run two times. For example, a
  request goes again on a new connection only when the server did not
  process it, and never with a body from a stream.

## TLA+ specifications

Each design where processes work together has a TLA+ specification in
`tla/`, for example the lifetime of a stream, a promise, the pool of the
connections of an origin, and the reads of a socket.

- Write the specification before or with the code.
- Give the specification the constant `Bug`. The value `"none"` is the
  design. Each other value removes one rule of the design. In
  `test/tla/model_check/`, a test for each value makes sure that a
  property finds it. Thus a property that cannot fail is found. The tag
  `:model_check` selects these tests: `mix test --only model_check`.
- Add a conformance test in `test/tla/`: it does random operations on the
  real code and on the specification at the same time, and compares the
  two states after each step. Use `Web.Test.SpecModel`.
- Where a test cannot control each step of the real system, for example
  the frames of an HTTP/2 server, add a property test that checks the
  properties of the specification on the real code.
- Before you keep a new conformance or property test, put a known fault in
  the code for a moment, and make sure that the test fails. Then remove the
  fault.

## Web Platform Tests

- Run the files of WPT with no change where possible: see
  [Web Platform Tests](guides/web-platform-tests.md).
- Put no logic of a Standard in the WebIDL layer of the runner. The layer
  converts values as WebIDL specifies, and calls the library. Thus a test
  examines the library, not the layer.
- A test that fails because the runner has no feature is a `runner:` group.
  A test that fails because the library differs is a `library:` group. A
  test of the pinned WPT commit that the current Standard changed is a
  `standard:` group: name the step of the Standard in the rule. A test of an
  API that the library will not have, such as `XMLHttpRequest`, is a
  `scope:` group.
- The result of each test must be the same in each run. The bridge answers
  a call, and sends the settled promises, only when the processes of the
  run are at rest. A new kind of message to the bridge must keep this rule.
- A `runner:` group can be unstable only when the runner cannot control
  its cause, for example a timer of the library that runs in real time
  while JavaScript runs. Put such a group in `@unstable` of
  `test/support/quickjs/wpt.ex`, and tell the cause in its name. A test of
  an unstable group can pass or fail. Do not put a `library:` group there:
  find the race.
- A stream or a promise of the library stops when the linger time goes by
  after its end, and a page of JavaScript keeps each object. A suite with
  files that make their objects when the script loads, and use them in a
  later test, sets the linger time to the time limit of the run, with
  `async: false`. See `test/wpt/quickjs/fetch_test.exs`.
- When a change of the library corrects a difference, run
  `WPT_UPDATE=1 mix test test/wpt/quickjs`, and examine the change of the
  lists before you commit it.

## Tests

- Use property tests (`ExUnitProperties`) for each rule that applies to
  many inputs, for example each split of a compressed body.
- Do not use the generator `map_of/3`: with some seeds of ExUnit it always
  fails. Use `Web.Test.Generators.map_from/3`.
- A test must not depend on time. Do not use a sleep to wait for a step of
  a different process. Use a monitor, `:sys.get_state/1`,
  `:erlang.suspend_process/1`, `:erlang.trace_delivered/1`, or a helper
  that examines a condition until it is true.
- To put two messages in a known sequence, suspend the process that gets
  them, send the messages, and resume the process.
- To close a socket from the side of the client, with no message to its
  owner, use `:erlang.port_close/1`.
- To make a connect wait, connect to a listener with `backlog: 0` that has
  one connection in its queue: the kernel drops the next connect.
- To examine the state of a process, its mailbox, and its socket as one
  snapshot, suspend the process first.
- A test server must read the request until the client closes the
  connection. A socket that closes with bytes that it did not read sends a
  reset, and the reset can drop the end of the response.
- A test server listens only on the loopback address: give it
  `ip: {127, 0, 0, 1}`, or `ip: {0, 0, 0, 0, 0, 0, 0, 1}` for IPv6. With no
  `ip`, a server listens on each address of the machine, and a different
  host on the network can connect to it while the tests run.
  `Web.Test.BanditServer`, `Web.Test.CowboyServer`, and `Web.TestCluster` set
  the loopback address.
- A process that a test starts with a name must have a new name in each
  run: the operating system can give the same port to a later run.
- A test does not add a handler of `:logger`: Erlang/OTP 28 can lose a handler
  that one process adds while a different process removes one. Use
  `Web.Test.LogTable`, which has one handler for all tests.
- A test that measures the memory of the VM must not run at the same time
  as other tests: use `async: false`.
- To stop the calling process at once, for example in a listener, use
  `Web.Test.Signals.kill_self/0`. From Elixir 1.21,
  `Process.exit(self(), :kill)` returns before the process gets the signal,
  and the process can do more steps.
- A test that gives an argument of a wrong type, or that makes a call that
  always raises, gives that argument through `Web.Test.Dynamic.dynamic/1`.
  Elixir 1.21 finds many of these calls, and its warnings stop
  `mix test --warnings-as-errors`.
- The coverage is 100 %. Mark a line with `coveralls-ignore` only for a
  branch that a test cannot reach at a known time, for example a race of
  two processes, and write a comment that tells why.
- The tests with the tag `:nghttp2` are interoperation tests of
  `Web.fetch/2` over HTTP/2. Their server is nghttp2, in the module `http2`
  of Node.js: see `test/support/nghttp2/server.js`. They need the program
  `node` of Node.js 14 or later. On a machine that does not have it, the
  test helper prints one line, and these tests do not run. To run only
  these tests, use `mix test --only nghttp2`.

## The gate

Run the full gate on Elixir 1.20 with Erlang/OTP 29, on Elixir 1.19 with
Erlang/OTP 28, and on the latest release of Elixir. Run the tests of the Web
Cryptography API also on Erlang/OTP 29.0 and 29.1: Crypto 5.9 and 5.10 have
fewer functions, and Crypto 5.9 changes a public RSA exponent of more than
32 bits (OTP-20515).

```shell
mix format --check-formatted
MIX_ENV=test mix compile --warnings-as-errors
mix credo --strict
mix test --warnings-as-errors
MIX_ENV=test mix coveralls
MIX_ENV=dev mix docs --warnings-as-errors
```

The CI runs these steps on Elixir 1.19 with Erlang/OTP 28, and on Elixir
1.20 with Erlang/OTP 29. It also runs the tests on a release of BEAM.com
with a fixed SHA-256: only that job has an OpenSSL with ML-KEM and ML-DSA.
To use a different release, change the tag and the SHA-256 in
`.github/workflows/ci.yml` together.

To get other versions of Erlang/OTP, Elixir, or OpenSSL, use a build of
[BEAM.com](https://github.com/sntran/BEAM.com) from its builder at
<https://mkfifo.com/BEAM.com>. The query of the URL selects the versions,
for example:

```shell
curl --retry 80 -fo beam.com 'https://mkfifo.com/beam.com?otp_version=29.0.6'
```

The builder answers `503` while it makes a new build, and `curl --retry`
waits for it. A new build of Erlang/OTP takes about 20 minutes. Make links
to the file with the names `elixir`, `erl`, `iex`, `mix`, and `epmd`, put
their directory first in `PATH`, and set `MIX_BUILD_ROOT` to a different
directory for each build.

Run the coverage more than one time. A test that fails only when the
machine is busy has a race: find the race, and do not make a time limit
larger without a reason.

Examine the output of each run for a crash report of a process of the
library (`[error] GenServer ... terminating`, or an exception of a
process). Such a crash can fail no test, for example at the end of a test
when the processes stop in a different sequence. It is a defect: find its
sequence, and write a test that makes that sequence. A test that makes a
process fail on purpose captures the report with `capture_log/1`, and waits
in the capture until the logger has it. The emulator keeps the report of a
plain process in its own queue, and gives it to the logger later: a call to
`logger_proxy` does not tell when it comes. Attach
`Web.TestSupport.CrashReport` before the capture, and wait for the message
`{:crash_report, event}` in it.

## Benchmarks

- Measure before you write that a change is faster.
- Run the clients in turns in the same benchmark, and compare the medians
  of many rounds: the numbers of one machine change much between runs. See
  `bench/http_clients.exs`.
- Write the ranges of the numbers in `BENCHMARKS.md`, and the reason of
  each result that you can explain.

## Commits and documents

- Write each commit message as `type(scope): text`, for example
  `fix(stream): ...`, `perf(fetch): ...`, `test(fetch): ...`, or `docs: ...`.
- Record each change that a user can see in `CHANGELOG.md`.
- Update the guide of the topic in `guides/` when a setting or a behavior
  changes. A new setting also has a row in `guides/settings.md`. `README.md`
  has only the first steps and the list of the guides: add a new guide to
  that list and to `mix.exs`.
- Give a heading of a guide letters, digits, and spaces only: GitHub and
  HexDocs then make the same anchor.
