// The runner of one file of web-platform-tests in QuickJS.
//
// The runner talks with `Web.Test.QuickJS.Bridge` in lines of JSON on its
// standard input and output. The lines have only ASCII characters: the
// other characters are in the escapes of JSON. The first line from the
// bridge gives the files to load. The runner then loads `testharness.js` in
// its shell mode, the WebIDL layer, the helper scripts of the test, and the
// test file. It sends one line for each result, and one line at the end.
//
// A line from the bridge can come at each time:
//
//   * the answer to a request of the runner;
//   * `invoke`: the library calls a JavaScript function, for example the
//     `pull` of a source;
//   * `settle`: a promise of the library is settled;
//   * `task`: a task of the event loop of the library, such as an event of
//     a socket.
//
// While the runner waits for an answer, it does the other lines at once.
// While it waits for nothing, a handler of the standard input does them.
import * as std from "std";
import * as os from "os";

function send(message) {
  const text = JSON.stringify(message, (_key, value) =>
    typeof value === "string" ? value.toWellFormed() : value);
  std.out.puts(text.replace(/[\u007f-￿]/g,
    (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0")) + "\n");
  std.out.flush();
}

// ---------------------------------------------------------------------------
// The lines from the bridge
// ---------------------------------------------------------------------------

const buffer = new Uint8Array(65536);
let pending = "";

// The bridge closes the standard input at the end of the run: the runner
// then stops. An exception would not stop it, as the handler of the input
// would run again.
function readMore() {
  const count = os.read(0, buffer.buffer, 0, buffer.length);
  if (count <= 0) std.exit(0);
  // A call has at most 65535 arguments in QuickJS.
  for (let start = 0; start < count; start += 8192) {
    pending += String.fromCharCode.apply(null, buffer.subarray(start, Math.min(count, start + 8192)));
  }
}

function nextLine() {
  let end = pending.indexOf("\n");
  while (end < 0) {
    readMore();
    end = pending.indexOf("\n");
  }
  const line = pending.slice(0, end);
  pending = pending.slice(end + 1);
  return JSON.parse(line);
}

// The lines that came with an answer, and the lines of the standard input
// while the runner waits for nothing.
function dispatchPending() {
  while (pending.indexOf("\n") >= 0) dispatch(nextLine());
}

os.setReadHandler(0, () => {
  readMore();
  dispatchPending();
});

let dispatcher = null;

// The number of lines from the bridge and of timers that fired: see
// `watchdog`.
let activity = 0;

function dispatch(message) {
  if (dispatcher === null) throw new Error("A line came before the layer: " + JSON.stringify(message));
  activity++;
  // A task of the event loop of the library, such as an event of a
  // socket: the task asks the bridge to run it. See "The event loop of the
  // run" in the bridge.
  if (message.t === "task") task(() => request({ t: "task" }));
  else dispatcher(message);
}

let nextId = 1;

// A request to the bridge. The other lines that come before the answer are
// done at once: the library can call a JavaScript function while it does
// the request.
//
// A request can start while the runner does a line of the bridge, for
// example in a getter that a test puts on `Object.prototype`. The answer of
// an earlier request can then come first: the runner keeps it until its
// request asks for it.
const earlyAnswers = new Map();

function request(message) {
  const id = nextId++;
  send(Object.assign({ id }, message));
  for (;;) {
    if (earlyAnswers.has(id)) {
      const answer = earlyAnswers.get(id);
      earlyAnswers.delete(id);
      return answer;
    }
    const reply = nextLine();
    if (reply.id !== undefined && reply.id !== id) {
      earlyAnswers.set(reply.id, reply);
      continue;
    }
    if (reply.id === id) {
      // The lines after the answer go in a new task.
      if (pending.indexOf("\n") >= 0) os.setTimeout(dispatchPending, 0);
      // The server of the run holds the requests of the call until this
      // task ends: see `hold/1` of the server.
      if (reply.held) os.setTimeout(() => request({ t: "taskEnd" }), 0);
      return reply;
    }
    dispatch(reply);
  }
}

const start = nextLine();

// ---------------------------------------------------------------------------
// The host
// ---------------------------------------------------------------------------

globalThis.self = globalThis;
globalThis.queueMicrotask = (callback) => { Promise.resolve().then(callback); };

// The console of QuickJS has only `log`. A helper script such as
// `common/gc.js` writes a warning. The standard output has the lines of
// the bridge: a warning goes to the standard error, which the bridge reads
// as the output of QuickJS.
for (const level of ["warn", "error", "info", "debug"]) {
  if (typeof console[level] !== "function") {
    console[level] = (...args) => { std.err.puts(args.map(String).join(" ") + "\n"); };
  }
}

// A timer of a test fires after the library is idle. A test of WPT uses a
// timer to wait until the work of the platform is complete, for example
// with `flushAsyncEvents()`. The library does its work in other processes:
// the runner asks the bridge to wait until they are idle, and lets the
// promises that settle in that time react first.
let nextTimer = 1;
const timers = new Map();

function quiesce() {
  return request({ t: "quiesce" }).ok;
}

// The answer is false when the bridge sent lines while the library did its
// work: the reactions of their promises run after this task. Thus the timer
// tries again in the next task.
function fire(id) {
  const timer = timers.get(id);
  if (timer === undefined) return;
  if (quiesce()) {
    timers.delete(id);
    activity++;
    timer.callback(...timer.args);
  } else {
    os.setTimeout(() => fire(id), 0);
  }
}

globalThis.setTimeout = (callback, delay = 0, ...args) => {
  const id = nextTimer++;
  timers.set(id, { callback: typeof callback === "function" ? callback : () => {}, args });
  os.setTimeout(() => fire(id), Math.max(0, Number(delay) || 0));
  return id;
};
globalThis.clearTimeout = (id) => { timers.delete(id); };

// The page that WPT makes around an `.any.js` file defines `GLOBAL`, and
// the helper scripts read `location`. The runner is a shell: not a window,
// and not a worker.
globalThis.GLOBAL = {
  isWindow: () => false,
  isWorker: () => false,
  isShadowRealm: () => false,
};
// The URL of the page is on the server of WPT of the run, or, with no
// server, on the first HTTP port of WPT. The query of the URL is the
// variant of the file, such as `?wss`: see `variant/1` in the bridge.
const page = start.page;
const pageOrigin = page.match(/^[a-z]+:\/\/[^/]+/)[0];
const pageHost = pageOrigin.slice("http://".length);
const pagePath = page.slice(pageOrigin.length).split("?")[0];
const pageQuery = page.slice(pageOrigin.length + pagePath.length);
// The page has no headers COOP and COEP: it is not cross-origin isolated.
globalThis.crossOriginIsolated = false;
// A file with `.https.` in its name is in a secure context, as WPT serves
// it on HTTPS. In a context that is not secure, the layer has no
// definition with [SecureContext].
globalThis.isSecureContext = start.secure;
globalThis.location = {
  href: page, origin: pageOrigin, protocol: "http:",
  host: pageHost, hostname: pageHost.split(":")[0], port: pageHost.split(":")[1] || "",
  pathname: pagePath, search: pageQuery, hash: "",
  toString() { return this.href; },
};

// The helper `common/sab.js` gets the class of a shared buffer from a
// shared `WebAssembly.Memory`. QuickJS has `SharedArrayBuffer`, but no
// WebAssembly.
globalThis.WebAssembly = {
  Memory: class Memory {
    constructor() { this.buffer = new SharedArrayBuffer(0); }
  },
};

// `Array.fromAsync` of ECMAScript 2024: this QuickJS does not have it. The
// helper `compression/resources/decompress.js` uses it. This form takes
// only the first argument.
if (typeof Array.fromAsync !== "function") {
  Array.fromAsync = async function fromAsync(items) {
    const values = [];
    for await (const value of items) values.push(value);
    return values;
  };
}

// The UTF-8 bytes of a string, for the method `bytes` of the response of
// the runner.
function utf8Bytes(text) {
  const binary = unescape(encodeURIComponent(text));
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

// The `fetch` of a test of the suites of Fetch, the File API, Resource
// Timing, and the Performance Timeline is the `fetch` of the library: the
// library fetches from the server of WPT of the run (`start.server`).
//
// The other tests load their data files with a `fetch` of the runner: it
// reads a file of WPT next to the test, and gives a plain object. Their
// data can have text that a JSON parser of Elixir refuses, such as a lone
// surrogate. A blob URL, a data URL, and an about URL need no server: the
// `fetch` of the library reads them, as the steps "scheme fetch" specify.

// The path of a file of WPT for a URL of the page, or null for a URL that
// needs a server.
function localPath(input) {
  const text = String(input).split(/[?#]/)[0];
  const host = pageOrigin + "/";
  let path;
  if (text.startsWith(host)) path = text.slice(host.length);
  else if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(text)) return null;
  else if (text.startsWith("/")) path = text.slice(1);
  else path = start.dir + "/" + text;
  const segments = [];
  for (const segment of path.split("/")) {
    if (segment === "..") segments.pop();
    else if (segment !== "." && segment !== "") segments.push(segment);
  }
  return segments.join("/");
}

let libraryFetch = null;

globalThis.fetch = (input, init) => {
  const url = typeof input === "object" && input !== null && "url" in input ? input.url : input;
  if (start.server || /^\s*(blob|data|about):/i.test(String(url))) {
    libraryFetch = libraryFetch || globalThis.__webidl.globalOperation("WindowOrWorkerGlobalScope", "fetch");
    return libraryFetch(input, init);
  }
  const path = localPath(url);
  // A file that a server program makes, such as `inspect-headers.py`, and
  // each other host, need the server of WPT. The files of these tests do
  // not use them.
  if (path === null || /\.py$/.test(path)) {
    return Promise.reject(new TypeError("The runner has no server of WPT for " + String(input) + "."));
  }
  const reply = request({ t: "resource", p: path });
  if ("error" in reply) return Promise.reject(new TypeError(reply.error.$err.message));
  // A file that is not UTF-8 comes as its bytes.
  const body = typeof reply.ok === "string" ? reply.ok : Uint8Array.fromBase64(reply.ok.$b);
  const bytes = typeof body === "string" ? null : body;
  return Promise.resolve({
    ok: true,
    status: 200,
    text: () => Promise.resolve(bytes === null ? body : String.fromCharCode(...bytes)),
    json: () => Promise.resolve(JSON.parse(body)),
    arrayBuffer: () => Promise.resolve(bytes === null ? new ArrayBuffer(0) : bytes.buffer),
    bytes: () => Promise.resolve(bytes === null ? utf8Bytes(body) : bytes),
  });
};

// ---------------------------------------------------------------------------
// The test
// ---------------------------------------------------------------------------

std.loadScript(start.harness);

const statusNames = ["PASS", "FAIL", "TIMEOUT", "NOTRUN", "PRECONDITION_FAILED"];

add_result_callback((test) => {
  send({
    t: "result",
    name: test.name,
    status: statusNames[test.status],
    message: test.message === null ? null : String(test.message),
  });
});

// In a shell, a test has no timeout. A test that waits for a promise that
// nothing can settle stops the tests after it. When the library is idle,
// and the runner has no timer and gets no line, nothing can change: the
// tests that run then time out.
const startedTests = new Set();
let finished = false;

add_test_state_callback((test) => { startedTests.add(test); });

// With a server, the bridge also tells if the server has a request in
// progress: a handler that waits, such as `trickle.py`, gives no line, but
// its response is not complete. A request can be on its way between two
// processes of the system: thus the tests time out only when two checks,
// 250 ms apart, see no work.
function idle() {
  return start.server ? request({ t: "idle" }).ok : quiesce();
}

let idleChecks = 0;

function watchdog() {
  const seen = activity;
  os.setTimeout(() => {
    if (finished) return;
    if (activity === seen && timers.size === 0 && libraryTimers.size === 0 && idle() && activity === seen) {
      idleChecks++;
      if (!start.server || idleChecks >= 2) {
        idleChecks = 0;
        const running = [...startedTests].filter((test) => test.phase === test.phases.STARTED);
        // With no test that runs, a test that did not start times out: for
        // example an `async_test` whose step waits for an event that does
        // not come.
        const stuck = running.length > 0
          ? running
          : [...startedTests].filter((test) => test.phase === test.phases.INITIAL);
        for (const test of stuck) test.force_timeout();
      }
    } else {
      idleChecks = 0;
    }
    watchdog();
  }, 250);
}

watchdog();

add_completion_callback((_tests, harness) => {
  finished = true;
  send({
    t: "done",
    status: ["OK", "ERROR", "TIMEOUT", "PRECONDITION_FAILED"][harness.status],
    message: harness.message === null ? null : String(harness.message),
  });
});

std.loadScript(start.idlParser);
std.loadScript(start.layer);
// A task of the event loop, such as an event of a message port: it runs
// after the task that runs now, and after its microtasks.
function task(fn) {
  os.setTimeout(() => {
    activity++;
    fn();
  }, 0);
}

dispatcher = globalThis.__webidl.install(
  { request, send, task },
  // A file of WebIDL, or the text of some definitions of a large file.
  start.idls.map((idl) => (typeof idl === "string" ? std.loadFile(idl) : idl.text)),
  start.exposed,
);

// `idlharness.js` finds the kind of the global object from its class. For
// a file that loads `idlharness.js`, the global object of the runner is a
// dedicated worker: the harness then tests the interfaces that a worker
// has. The harness of the tests made its environment before this change.
if (start.idlGlobal) {
  function DedicatedWorkerGlobalScope() {
    throw new TypeError("Illegal constructor");
  }
  Object.setPrototypeOf(globalThis, DedicatedWorkerGlobalScope.prototype);
  Object.defineProperty(globalThis, "DedicatedWorkerGlobalScope", {
    value: DedicatedWorkerGlobalScope, writable: true, configurable: true,
  });
}

// A `.window.js` file runs in a window, and its tests read `document.title`:
// the title of `META: title`, which the page of WPT has. The runner has no
// other part of a document. `testharness.js` looks at `document` when it
// loads: thus the runner makes it after the harness.
//
// The global object is then the window of the bridge (`start.window` is its
// handle): an object of `Window` with `postMessage()` and the events of its
// messages. `window` is the global object, as `self` is.
if (start.window) {
  globalThis.document = {
    title: start.title,
    getElementsByTagName: (name) =>
      (name === "title" && start.title !== "" ? [{ firstChild: { data: start.title } }] : []),
  };
  globalThis.__webidl.adopt(globalThis, start.window, "Window");
  globalThis.window = globalThis;
}

// The global object of a different file is an `EventTarget` of the
// library (`start.global` is its handle): the library fires the event
// `error` of `reportError()` at it. The harness made its environment
// before this change: it has no listener of `error`.
if (start.global) globalThis.__webidl.adopt(globalThis, start.global, "EventTarget");

// The event `error` of `reportError()` has the place of the call: the
// first frame of the stack that is not in the runner. The bridge gives it
// to the library before the call.
const scriptUrl = pageOrigin + pagePath.replace(/\.html$/, ".js");

function callLocation() {
  for (const line of String(new Error().stack).split("\n")) {
    const frame = line.match(/\((.*):(\d+):(\d+)\)$/);
    if (frame && !frame[1].endsWith("/runner.js")) {
      return { file: frame[1] === start.test ? scriptUrl : frame[1], line: Number(frame[2]), col: Number(frame[3]) };
    }
  }
  return { file: scriptUrl, line: 0, col: 0 };
}

if (typeof globalThis.reportError === "function") {
  const libraryReportError = globalThis.reportError;
  globalThis.reportError = function reportError(e) {
    request(Object.assign({ t: "location" }, callLocation()));
    return libraryReportError.apply(this, arguments);
  };
}

// The timers of the library: the files of `html/webappapis/timers/` test
// them (`start.timers`). Each callback is a task of the event loop of the
// run. The handler gets the arguments from the library: a function of
// JavaScript with their number as its length, as the arity of the
// function of Elixir. The bridge gives the handle of the library a number.
// The watchdog waits while a timer of the library is active.
const libraryTimers = new Set();

if (start.timers) {
  const operation = (name) => globalThis.__webidl.globalOperation("WindowOrWorkerGlobalScope", name);

  const handler = (callback, count, done) => {
    if (typeof callback !== "function") return callback;
    const fn = function (...args) {
      done();
      return callback.apply(globalThis, args);
    };
    Object.defineProperty(fn, "length", { value: count });
    return fn;
  };

  for (const [name, repeat] of [["setTimeout", false], ["setInterval", true]]) {
    const set = operation(name);
    globalThis[name] = {
      [name](callback, ...rest) {
        let id = null;
        const done = () => { if (!repeat) libraryTimers.delete(id); };
        id = set(handler(callback, Math.max(0, rest.length - 1), done), ...rest);
        libraryTimers.add(id);
        return id;
      },
    }[name];
  }
  for (const name of ["clearTimeout", "clearInterval"]) {
    const clear = operation(name);
    globalThis[name] = {
      [name](...args) {
        libraryTimers.delete(args[0]);
        return clear(...args);
      },
    }[name];
  }
}

// A helper script that the server of WPT changes (`.sub.` in its name)
// comes as its text.
for (const script of start.scripts) {
  if (typeof script === "string") std.loadScript(script);
  else std.evalScript(script.source);
}
// An exception at the top level of the file stops the file. In a browser,
// the harness then has the status ERROR, and the tests that the file made
// before the exception run.
try {
  // A test file with a substitution (`.sub.`) comes as its text.
  if (start.testSource === null) std.loadScript(start.test);
  else std.evalScript(start.testSource);
} catch (error) {
  send({ t: "error", message: "The file threw: " + String(error) });
  // The file makes no more tests.
  done();
}
