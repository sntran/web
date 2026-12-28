// The tests of the events `message` of a `MessagePort` in the runner: see
// "Tasks" and "Structured data" in `Web.Test.QuickJS.Bridge`. The library
// fires each event in its own process. The bridge gives the call of the
// listener to JavaScript as a task, after the script and its microtasks.

async_test(t => {
  const { port1, port2 } = new MessageChannel();
  const log = [];
  port2.onmessage = t.step_func(event => {
    log.push("message " + event.data);
    if (event.data === 2) {
      assert_array_equals(log, ["script", "microtask", "message 1", "message 2"]);
      t.done();
    }
  });
  port1.postMessage(1);
  port1.postMessage(2);
  Promise.resolve().then(() => log.push("microtask"));
  log.push("script");
}, "The event message comes in a task after the script and its microtasks");

async_test(t => {
  const { port1, port2 } = new MessageChannel();
  const log = [];
  port2.onmessage = t.step_func(event => {
    log.push("message " + event.data);
    Promise.resolve().then(() => log.push("microtask " + event.data));
    if (event.data === 2) {
      t.step_timeout(() => {
        assert_array_equals(log, ["message 1", "microtask 1", "message 2", "microtask 2"]);
        t.done();
      }, 0);
    }
  });
  port1.postMessage(1);
  port1.postMessage(2);
}, "The microtasks of a listener run before the next event message");

async_test(t => {
  const { port1, port2 } = new MessageChannel();
  const value = { list: [1, 2] };
  port2.onmessage = t.step_func_done(event => {
    assert_equals(event.data, event.data);
    assert_not_equals(event.data, value);
    assert_array_equals(event.data.list, [1, 2]);
    assert_true(event.isTrusted);
    assert_equals(event.target, port2);
  });
  port1.postMessage(value);
  value.list.push(3);
}, "The attribute data gives the same clone at each read, and the clone is made at the post");

async_test(t => {
  const { port1, port2 } = new MessageChannel();
  const buffer = new Uint8Array([1, 2, 3]).buffer;
  port2.onmessage = t.step_func_done(event => {
    assert_true(event.data instanceof ArrayBuffer);
    assert_array_equals(new Uint8Array(event.data), [1, 2, 3]);
  });
  port1.postMessage(buffer, [buffer]);
  assert_true(buffer.detached);
}, "postMessage() with a transfer list detaches the buffer in JavaScript");

async_test(t => {
  const first = new MessageChannel();
  const second = new MessageChannel();
  first.port2.onmessage = t.unreached_func("A port that is transferred posted a message.");
  second.port2.onmessage = t.step_func(event => {
    assert_equals(event.ports.length, 1);
    const [port] = event.ports;
    assert_not_equals(port, first.port1);
    assert_true(Object.isFrozen(event.ports));
    port.onmessage = t.step_func_done(reply => assert_equals(reply.data, "after"));
    first.port2.onmessage = null;
    first.port2.postMessage("after");
  });
  second.port1.postMessage(null, { transfer: [first.port1] });
  first.port1.postMessage("lost");
}, "A port that is transferred stops in its source, and the new port gets the messages");

// The events of the posts come before a timer that starts after the posts:
// see "Tasks" in the bridge. The events of the tests before this one can
// also wait in the bridge when this test starts.
async_test(t => {
  const { port1, port2 } = new MessageChannel();
  const log = [];
  port2.onmessage = event => log.push("message " + event.data);
  port1.postMessage(1);
  port1.postMessage(2);
  t.step_timeout(() => {
    assert_array_equals(log, ["message 1", "message 2"]);
    t.done();
  }, 0);
}, "The tasks of the events message come before a timer that starts after the posts");
