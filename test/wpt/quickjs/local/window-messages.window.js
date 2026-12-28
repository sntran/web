// The tests of the window of a `.window.js` file in the runner: see
// `page_window/1` in `Web.Test.QuickJS.Bridge`. The global object is the
// window, with `postMessage()` of the HTML Standard. The library serializes
// the message at the call, and a process of the run fires the event
// `message` at the window when the bridge runs its task: after the script
// and its microtasks, in the sequence of the posts.

// The next event of a type at the window.
function nextEvent(type = "message") {
  return new Promise(resolve => window.addEventListener(type, resolve, { once: true }));
}

test(() => {
  assert_equals(window, globalThis);
  assert_equals(self, window);
  assert_equals(Object.getPrototypeOf(window), Window.prototype);
  assert_true(window instanceof EventTarget);
  assert_throws_js(TypeError, () => new Window());
}, "The global object is the window, an object of Window and of EventTarget");

test(() => {
  assert_equals(window.onmessage, null);
  assert_equals(window.onmessageerror, null);
  const handler = () => {};
  window.onmessageerror = handler;
  assert_equals(window.onmessageerror, handler);
  window.onmessageerror = null;
  assert_equals(window.onmessageerror, null);
}, "onmessage and onmessageerror are the event handlers of the window");

test(() => {
  assert_throws_dom("SyntaxError", () => window.postMessage("lost", "not a URL"));
  assert_throws_dom("SyntaxError", () => window.postMessage("lost", { targetOrigin: "" }));
}, "A target origin that is not a URL throws a SyntaxError");

test(() => {
  const { port1 } = new MessageChannel();
  assert_throws_dom("DataCloneError", () => window.postMessage(port1, "*"));
  const buffer = new ArrayBuffer(1);
  assert_throws_dom("DataCloneError", () => window.postMessage(null, "*", [buffer, buffer]));
  assert_false(buffer.detached);
}, "A message that cannot be serialized throws a DataCloneError at the call");

promise_test(async () => {
  const log = [];
  const done = new Promise(resolve => {
    window.onmessage = function (event) {
      log.push("message " + event.data + (this === window ? " at the window" : ""));
      if (event.data === 2) resolve();
    };
  });
  window.postMessage(1, "*");
  window.postMessage(2, "*");
  Promise.resolve().then(() => log.push("microtask"));
  log.push("script");
  await done;
  window.onmessage = null;
  assert_array_equals(log, ["script", "microtask", "message 1 at the window", "message 2 at the window"]);
}, "The event message comes in a task after the script and its microtasks");

promise_test(async () => {
  window.postMessage("first", "*");
  postMessage("second", "*");
  const first = await nextEvent();
  const second = await nextEvent();
  assert_array_equals([first.data, second.data], ["first", "second"]);
}, "A listener that the script adds after postMessage() gets the event");

promise_test(async () => {
  const value = { list: [1, 2] };
  const received = nextEvent();
  window.postMessage(value, "*");
  value.list.push(3);
  const event = await received;
  assert_true(event instanceof MessageEvent);
  assert_equals(event.type, "message");
  assert_true(event.isTrusted);
  assert_not_equals(event.data, value);
  assert_array_equals(event.data.list, [1, 2]);
  assert_equals(event.origin, location.origin);
  assert_equals(event.source, window);
  assert_equals(event.target, window);
  assert_equals(event.lastEventId, "");
  assert_array_equals(event.ports, []);
}, "The event has a clone of the message, the origin of the page, and the window as its source");

promise_test(async () => {
  const log = [];
  const done = new Promise(resolve => {
    window.onmessage = event => {
      log.push(event.data);
      if (event.data === "any") resolve();
    };
  });
  window.postMessage("slash", "/");
  window.postMessage("page", location.href);
  window.postMessage("other host", "http://example.com");
  window.postMessage("other port", location.protocol + "//" + location.hostname + ":1");
  window.postMessage("default");
  window.postMessage("options", { targetOrigin: "/" });
  window.postMessage("any", "*");
  await done;
  window.onmessage = null;
  assert_array_equals(log, ["slash", "page", "default", "options", "any"]);
}, "A message for a different origin is lost");

promise_test(async () => {
  const buffer = new Uint8Array([1, 2, 3]).buffer;
  const channel = new MessageChannel();
  const received = nextEvent();
  window.postMessage({ buffer }, "*", [buffer, channel.port1]);
  assert_true(buffer.detached);
  const event = await received;
  assert_array_equals(new Uint8Array(event.data.buffer), [1, 2, 3]);
  assert_equals(event.ports.length, 1);
  const reply = new Promise(resolve => { event.ports[0].onmessage = resolve; });
  channel.port2.postMessage("to the new port");
  assert_equals((await reply).data, "to the new port");
}, "postMessage() with a target origin and a transfer list moves a buffer and a port");

promise_test(async () => {
  const buffer = new Uint8Array([4]).buffer;
  const received = nextEvent();
  window.postMessage(buffer, { targetOrigin: "*", transfer: [buffer] });
  assert_true(buffer.detached);
  assert_array_equals(new Uint8Array((await received).data), [4]);
}, "postMessage() with WindowPostMessageOptions moves a buffer");

promise_test(async () => {
  const received = nextEvent();
  window.postMessage("no transfer", "*", undefined);
  assert_equals((await received).data, "no transfer");
}, "A transfer list that is undefined is the empty list");

promise_test(async () => {
  const { port1, port2 } = new MessageChannel();
  const log = [];
  const done = new Promise(resolve => {
    port2.onmessage = event => {
      log.push("port " + event.data);
      if (event.data === 3) resolve();
    };
  });
  window.onmessage = event => log.push("window " + event.data);
  port1.postMessage(1);
  window.postMessage(2, "*");
  port1.postMessage(3);
  await done;
  window.onmessage = null;
  assert_array_equals(log, ["port 1", "window 2", "port 3"]);
}, "The events of a port and of the window come in the sequence of the posts");
